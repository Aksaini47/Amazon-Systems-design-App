import 'dart:async';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';
import '../config/app_config.dart';
import 'settings_screen.dart';
import 'live_capture_screen.dart';
import 'local_gallery_screen.dart';
import 'tour_dialog.dart';
import '../models/capture_session.dart';
import '../services/activity_log_service.dart';
import '../services/analytics_service.dart';
import '../services/local_storage_service.dart';
import '../services/parcel_backfill.dart';
import '../services/permission_service.dart';
import '../services/update_service.dart';
import '../utils/draft_sessions.dart';
import '../utils/volume_button_service.dart';

const _kHasSeenTourKey = 'has_seen_tour_v1';

/// The app can stay alive in Recents for days, so it looks for updates again
/// when it comes back, this far apart at least (a permission page also counts
/// as coming back).
const _updateCheckEvery = Duration(minutes: 30);

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  PackageInfo? _appInfo;
  int? _currentPatch;
  bool _shorebirdAvailable = false;

  int _drafts = 0;
  int _packedToday = 0;
  int _returnedToday = 0;
  int _countRun = 0;

  /// Set from the first tap until the screen it opened is closed again. Two
  /// quick taps (or volume presses) used to stack two camera screens.
  bool _opening = false;

  /// Clean-up of what a crash left behind; drafts are counted after it.
  late final Future<({int recovered, int failed})> _startSweep;
  DateTime _lastUpdateCheck = DateTime.now();

  /// A save can end after its camera screen was left: count that as well.
  late final StreamSubscription<String> _filed;

  /// Until all parcels from before [ParcelBackfill] are sent.
  Timer? _backfill;
  bool _sendingParcels = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startSweep = _sweepAtStart();
    unawaited(_loadAppInfo());
    unawaited(_refreshCounts());
    unawaited(_announce());
    unawaited(_maybeShowTour());
    _filed = ActivityLogService.written
        .where(const {'draft_saved', 'shipment_saved', 'draft_promoted'}.contains)
        .listen((_) {
      if (mounted && _isCurrent) unawaited(_refreshCounts());
    });
    VolumeButtonService().registerListener('home_screen', (event) {
      if (!mounted || !_isCurrent) return;
      if (event == 1) unawaited(_openCapture(CaptureMode.pk));
      if (event == 2) unawaited(_openCapture(CaptureMode.rt));
    });
    if (AnalyticsService.isOn) {
      _backfill = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(_sendOlderParcels()));
    }
  }

  @override
  void dispose() {
    _backfill?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_filed.cancel());
    VolumeButtonService().unregisterListener('home_screen');
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    if (_isCurrent) unawaited(_refreshCounts());
    if (DateTime.now().difference(_lastUpdateCheck) >= _updateCheckEvery) {
      _lastUpdateCheck = DateTime.now();
      unawaited(_checkForUpdate());
    }
  }

  /// True when nothing is on top of Home (no screen, no dialog).
  bool get _isCurrent => ModalRoute.of(context)?.isCurrent ?? true;

  // ─── Start-up ───────────────────────────────────────────────────────────

  Future<void> _loadAppInfo() async {
    try {
      _appInfo = await PackageInfo.fromPlatform();
    } catch (_) {}
    _shorebirdAvailable = await UpdateService.isAvailable;
    _currentPatch = await UpdateService.currentPatchNumber();
    if (mounted) setState(() {});
  }

  Future<({int recovered, int failed})> _sweepAtStart() async {
    final storage = LocalStorageService();
    try {
      await storage.sweepJunkDrafts();
    } catch (e) {
      debugPrint('Small drafts not cleared (non-fatal): $e');
    }
    final swept = await storage.recoverOrphanVideos();
    unawaited(storage.clearOldShots());
    return swept;
  }

  /// Only while Home is in front: never next to a running camera.
  Future<void> _sendOlderParcels() async {
    if (_sendingParcels || !_isCurrent) return;
    _sendingParcels = true;
    try {
      if (!await ParcelBackfill.sendNext()) _backfill?.cancel();
    } catch (e) {
      debugPrint('Older parcels not sent (non-fatal): $e');
      _backfill?.cancel();
    } finally {
      _sendingParcels = false;
    }
  }

  /// What became of recordings a crash left behind. False = nothing to say.
  bool _tellSwept(({int recovered, int failed}) swept) {
    final (:recovered, :failed) = swept;
    if (failed > 0) {
      showRfSnack(
        context,
        'A video from before a crash could not be copied to Drafts. Make room on the phone, then close RF Logger and open it again.',
        tone: RfTone.error,
        duration: const Duration(seconds: 10),
      );
    } else if (recovered > 0) {
      showRfSnack(
        context,
        'Recovered $recovered video${recovered == 1 ? '' : 's'} after a crash. Find ${recovered == 1 ? 'it' : 'them'} in Drafts.',
        tone: RfTone.warning,
      );
    }
    return failed > 0 || recovered > 0;
  }

  /// The one message after start: a video that is still in danger, else what
  /// an update changed, else what was recovered after a crash, else that an
  /// update waits for a restart. Nothing is shown (or marked as seen) once the
  /// operator has moved on from Home.
  Future<void> _announce() async {
    final pause = Future<void>.delayed(const Duration(milliseconds: 800));
    final swept = await _startSweep;
    await pause;
    // Not while a mode is opening: the camera would clear the message at once
    // and the update notes would count as read.
    if (!mounted || !_isCurrent || _opening) return;
    if (swept.failed > 0) {
      _tellSwept(swept);
      return;
    }
    final notes = await UpdateService.consumePendingChangelog();
    if (!mounted || !_isCurrent) return;
    if (notes != null) {
      showRfSnack(context, 'App updated\n${_short(notes)}', tone: RfTone.success, duration: const Duration(seconds: 8));
    } else if (!_tellSwept(swept)) {
      // The check started with the app may still be downloading.
      await UpdateService.pendingCheck;
      await _maybeShowUpdatePending();
    }
  }

  /// The message sits over the mode buttons, so it carries only the start of
  /// the notes. All of them are in Settings, under "What's new".
  static String _short(String notes) {
    final start = notes.split('\n').take(4).join('\n').characters.take(140).toString();
    return start.length == notes.length ? notes : '${start.trimRight()}…';
  }

  Future<void> _checkForUpdate() async {
    await UpdateService.checkAndDownloadSilently();
    if (mounted) await _maybeShowUpdatePending();
  }

  /// A downloaded patch applies only on the next cold start; switching apps
  /// keeps the process alive, so without this it can wait for days unseen.
  Future<void> _maybeShowUpdatePending() async {
    if (!await UpdateService.isAvailable) return;
    final current = await UpdateService.currentPatchNumber();
    final next = await UpdateService.nextPatchNumber();
    if (next == null || next == current || !mounted || !_isCurrent) return;
    showRfSnack(
      context,
      'Update ready. Close the app from Recents and open it again.',
      tone: RfTone.warning,
      duration: const Duration(seconds: 7),
    );
  }

  /// Auto-popup is demo-flavor only — prod (Sir's own phone) never needs
  /// it. Manual replay (Settings, AppBar "?" icon) works on both flavors so
  /// Sir can preview exactly what a prospect sees without installing the
  /// demo build separately.
  Future<void> _maybeShowTour() async {
    if (!AppConfig.isDemo) return;
    await Future<void>.delayed(const Duration(milliseconds: 800));
    if (!mounted) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_kHasSeenTourKey) == true) return;
      // Never over a screen being opened: then it waits for the next start.
      if (!mounted || _opening || !_isCurrent) return;
      await prefs.setBool(_kHasSeenTourKey, true);
      if (!mounted) return;
      await TourDialog.show(context);
    } catch (e) {
      debugPrint('_maybeShowTour failed (non-fatal): $e');
    }
  }

  // ─── Counts ─────────────────────────────────────────────────────────────

  /// Waiting drafts and today's saved parcels. A newer run wins over an older
  /// one that finishes late.
  Future<void> _refreshCounts() async {
    final run = ++_countRun;
    await _startSweep;
    // The first sweep may have met a recording, or a file only moments old.
    if (run > 1 && LocalStorageService.sweepPending) {
      final swept = await LocalStorageService().recoverOrphanVideos();
      if (mounted && _isCurrent && !_opening) _tellSwept(swept);
    }
    final drafts = await _countDrafts();
    final today = await _countToday();
    if (!mounted || run != _countRun) return;
    setState(() {
      _drafts = drafts;
      _packedToday = today.pk;
      _returnedToday = today.rt;
    });
  }

  Future<int> _countDrafts() async {
    try {
      return groupDraftSessions(await LocalStorageService().listDrafts()).length;
    } catch (e) {
      debugPrint('Home: drafts not counted: $e');
      return 0;
    }
  }

  /// Parcels saved today, from the activity log: each order once per mode,
  /// whether it was saved on the camera or finished later from Drafts.
  Future<({int pk, int rt})> _countToday() async {
    final pk = <String>{};
    final rt = <String>{};
    try {
      final log = await ActivityLogService.readDay(DateTime.now());
      for (final line in log.split('\n')) {
        final parts = line.trim().split(' | ');
        if (!parts.contains('event=shipment_saved') && !parts.contains('event=draft_promoted')) continue;
        final order = parts.firstWhere((p) => p.startsWith('order='), orElse: () => line);
        if (parts.contains('PK')) pk.add(order);
        if (parts.contains('RT')) rt.add(order);
      }
    } catch (e) {
      debugPrint('Home: today not counted: $e');
    }
    return (pk: pk.length, rt: rt.length);
  }

  // ─── Opening screens ────────────────────────────────────────────────────

  /// Runs [open] unless something is already opening. The latch is released on
  /// every way out, a failure included.
  Future<void> _guarded(Future<void> Function() open) async {
    if (_opening) return;
    _opening = true;
    try {
      await open();
    } catch (e, st) {
      debugPrint('Home: could not open: $e\n$st');
      if (mounted) showRfSnack(context, 'Could not open. Please try again.', tone: RfTone.error);
    } finally {
      _opening = false;
    }
  }

  /// Opens a screen and counts again when it is closed.
  Future<void> _push(Widget screen) async {
    ScaffoldMessenger.of(context).clearSnackBars();
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => screen));
    if (mounted) unawaited(_refreshCounts());
  }

  Future<void> _openGallery({required bool drafts}) =>
      _guarded(() => _push(LocalGalleryScreen(startOnDrafts: drafts)));

  Future<void> _openSettings() => _guarded(() => _push(const SettingsScreen()));

  Future<void> _openTour() => _guarded(() => TourDialog.show(context));

  Future<void> _openCapture(CaptureMode mode) => _guarded(() async {
        if (!await PermissionService.isCameraGranted()) {
          final results = await PermissionService.requestCameraPermissions();
          if (!(results[Permission.camera]?.isGranted ?? false)) {
            _showPermissionNeeded('Allow the camera to record.', PermissionService.openSettings);
            return;
          }
        }
        // A refusal only counts when the folder cannot be written either.
        if (!await PermissionService.isStorageGranted() &&
            !await PermissionService.requestStoragePermission() &&
            !await LocalStorageService().canWrite()) {
          _showPermissionNeeded('Allow file access so videos can be saved.', PermissionService.openStorageSettings);
          return;
        }
        if (!await _storageReady()) return;

        // A dialog may have come up meanwhile: never put the camera over it.
        if (!mounted || !_isCurrent) return;
        await _push(LiveCaptureScreen(mode: mode));
      });

  /// [open] leads to the page where it is allowed.
  void _showPermissionNeeded(String message, Future<void> Function() open) {
    if (!mounted) return;
    showRfSnack(
      context,
      message,
      tone: RfTone.error,
      actionLabel: 'Open settings',
      onAction: () => unawaited(open()),
    );
  }

  /// False when the operator should not go to the camera now. The storage
  /// folder is tried before filming, not after; "Open anyway" always records.
  Future<bool> _storageReady() async {
    if (await LocalStorageService().canWrite()) return true;
    if (!mounted || !_isCurrent) return false;
    final openAnyway = await showRfDialog<bool>(
      context,
      icon: Icons.warning_amber_rounded,
      iconColor: RfColors.amber,
      title: 'Orders cannot be saved',
      message: 'The app cannot write to the storage folder. A video you record now may not be saved.',
      // The padding keeps the two apart when large text stacks them.
      actions: (ctx) => [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: RfSpace.xs),
          child: RfButton.secondary(label: 'Open anyway', onPressed: () => Navigator.pop(ctx, true)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: RfSpace.xs),
          child: RfButton.primary(label: 'Open settings', onPressed: () => Navigator.pop(ctx, false)),
        ),
      ],
    );
    if (openAnyway == false && mounted) await _push(const SettingsScreen(openStorage: true));
    return openAnyway == true;
  }

  // ─── Layout ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final today = [
      if (_packedToday > 0) '$_packedToday packed',
      if (_returnedToday > 0) '$_returnedToday returned',
    ].join(', ');

    return RfGlassScaffold(
      showGrid: true,
      appBar: RfGlassAppBar(
        titleWidget: _buildTitle(),
        actions: [
          RfIconButton(
            icon: Icons.photo_library_outlined,
            tooltip: _drafts == 0 ? 'Gallery' : 'Gallery, ${_draftsLabel(_drafts)}',
            badge: _drafts,
            // Always the orders; the card below goes to the drafts.
            onPressed: () => _openGallery(drafts: false),
          ),
          RfIconButton(
            icon: Icons.settings_outlined,
            tooltip: 'Settings',
            onPressed: _openSettings,
          ),
          RfIconButton(
            icon: Icons.help_outline_rounded,
            tooltip: 'How to use RF Logger',
            onPressed: _openTour,
          ),
          const SizedBox(width: RfSpace.md),
        ],
      ),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.xxl, RfSpace.page, RfSpace.xxl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Record a video', style: RfType.title.copyWith(fontSize: 22)),
              const SizedBox(height: RfSpace.xs),
              Text(
                'Scan the label at the end.',
                style: RfType.body.copyWith(color: RfColors.textSecondary),
              ),
              const SizedBox(height: RfSpace.xl),
              _ModeCard(
                icon: Icons.inventory_2_outlined,
                title: 'PK Mode',
                volumeKey: 'Vol +',
                subtitle: 'Packing: front and back photo, then video',
                color: RfColors.pkAccent,
                onTap: () => _openCapture(CaptureMode.pk),
              ),
              const SizedBox(height: RfSpace.md),
              _ModeCard(
                icon: Icons.assignment_return_outlined,
                title: 'RT Mode',
                volumeKey: 'Vol −',
                subtitle: 'Return: video, then QC. Photos only if not OK',
                color: RfColors.rtAccent,
                onTap: () => _openCapture(CaptureMode.rt),
              ),
              if (_drafts > 0) ...[
                const SizedBox(height: RfSpace.lg),
                _buildDraftsCard(),
              ],
              if (today.isNotEmpty) ...[
                const SizedBox(height: RfSpace.lg),
                Text(
                  'Today: $today',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: RfColors.textMuted, fontSize: 13),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static String _draftsLabel(int n) => n == 1 ? '1 draft to finish' : '$n drafts to finish';

  Widget _buildDraftsCard() {
    return RfGlassContainer(
      radius: RfRadius.lg,
      padding: const EdgeInsets.all(RfSpace.lg),
      onTap: () => _openGallery(drafts: true),
      child: Row(
        children: [
          const Icon(Icons.pending_actions_rounded, color: RfColors.amber, size: 24),
          const SizedBox(width: RfSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_draftsLabel(_drafts), style: RfType.label),
                const SizedBox(height: 2),
                const Text('Not saved under an Order ID yet', style: RfType.caption),
              ],
            ),
          ),
          const Icon(Icons.chevron_right_rounded, color: RfColors.textSecondary),
        ],
      ),
    );
  }

  /// App name + version, with the active Shorebird patch number appended
  /// once one exists — mirrors the same source (`PackageInfo`,
  /// `UpdateService`) Settings' About card reads, so the two never disagree.
  Widget _buildTitle() {
    final name = _appInfo?.appName ?? 'RF Logger';
    String? subtitle;
    if (_appInfo != null) {
      subtitle = 'v${_appInfo!.version} (${_appInfo!.buildNumber})';
      if (_shorebirdAvailable && _currentPatch != null) {
        subtitle = '$subtitle · Patch #$_currentPatch';
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: RfColors.textPrimary,
            fontWeight: FontWeight.w700,
            fontSize: 16,
          ),
        ),
        if (subtitle != null)
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: RfColors.textSecondary,
              fontSize: 11,
              fontFamily: 'monospace',
            ),
          ),
      ],
    );
  }
}

/// One of the two big mode buttons.
class _ModeCard extends StatelessWidget {
  final IconData icon;
  final String title;

  /// The volume button that opens this mode from Home.
  final String volumeKey;
  final String subtitle;
  final Color color;
  final VoidCallback onTap;

  const _ModeCard({
    required this.icon,
    required this.title,
    required this.volumeKey,
    required this.subtitle,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return RfPressCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: RfSpace.lg, vertical: 28),
      borderColor: color.withValues(alpha: 0.45),
      child: Row(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(RfRadius.card),
              border: Border.all(color: color.withValues(alpha: 0.35)),
            ),
            child: Icon(icon, color: color, size: 30),
          ),
          const SizedBox(width: RfSpace.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: RfSpace.sm,
                  runSpacing: RfSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(title, style: RfType.heading.copyWith(fontSize: 18)),
                    RfTag(volumeKey, color: RfColors.textSecondary),
                  ],
                ),
                const SizedBox(height: 6),
                Text(subtitle, style: const TextStyle(color: RfColors.textSecondary, fontSize: 14, height: 1.3)),
              ],
            ),
          ),
          const SizedBox(width: RfSpace.sm),
          const Icon(Icons.chevron_right_rounded, color: RfColors.textSecondary),
        ],
      ),
    );
  }
}
