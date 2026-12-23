import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../screens/activity_log_screen.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../models/capture_session.dart';
import '../services/camera_settings_service.dart';
import '../services/dnd_service.dart';
import '../services/local_storage_service.dart';
import '../services/update_service.dart';
import '../utils/draft_sessions.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';
import '../widgets/rf_logo.dart';
import 'tour_dialog.dart';

class SettingsScreen extends StatefulWidget {
  /// Opens with "Storage & log" already unfolded (Home, when the storage
  /// folder cannot be written).
  final bool openStorage;

  const SettingsScreen({super.key, this.openStorage = false});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

/// One mode's (PK or RT) settings, loaded together and edited in place.
class _ModePrefs {
  double aspect = CameraSettingsService.aspectFull;
  int zoom = 0;
  bool mic = false;
  int countdown = 3;
  LabelScanMethod scanMethod = LabelScanMethod.barcode;
  bool autoScan = false;
  int autoScanDelayMs = 900;
  bool autoSave = true;
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  // Shared by both modes
  ResolutionPreset _resolution = ResolutionPreset.veryHigh;
  int _fps = 60;
  bool _sound = true;
  bool _timestampImage = false;
  bool _dndWhileRecording = true;

  /// Whether Android lets the app switch Do Not Disturb on.
  bool _dndAllowed = false;

  // Per mode - Packing (PK) and Returns (RT)
  final Map<CaptureMode, _ModePrefs> _mode = {
    CaptureMode.pk: _ModePrefs(),
    CaptureMode.rt: _ModePrefs(),
  };
  bool _pkAutoStartVideo = true;
  RtSaveRule _rtSaveRule = RtSaveRule.either;

  // Storage path settings
  String _selectedStoragePath = CameraSettingsService.storageDefault;
  bool _changingFolder = false;
  bool _restoring = false;

  // Accordion state — one section open at a time; null = all collapsed, which
  // is how the page opens (a readable index of summaries).
  String? _openSection;

  static const _general = 'General';
  static const _packing = 'Packing (PK)';
  static const _returns = 'Returns (RT)';
  static const _storage = 'Storage & log';
  static const _about = 'About & updates';

  static const _rowLabel = TextStyle(color: RfColors.textPrimary, fontSize: 14, fontWeight: FontWeight.w600);
  static const _rowHelp = TextStyle(color: RfColors.textSecondary, fontSize: 12, height: 1.35);
  static const _rowPadding = EdgeInsets.symmetric(horizontal: RfSpace.lg);

  @override
  void initState() {
    super.initState();
    if (widget.openStorage) _openSection = _storage;
    WidgetsBinding.instance.addObserver(this);
    _loadCameraSettings();
    // On its own: a slow answer from Android must not hold up the page.
    unawaited(_checkDndAllowed());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the phone's Do Not Disturb page.
    if (state == AppLifecycleState.resumed) unawaited(_checkDndAllowed());
  }

  Future<void> _checkDndAllowed() async {
    final allowed = await DndService.isPermissionGranted();
    if (mounted && allowed != _dndAllowed) setState(() => _dndAllowed = allowed);
  }

  Future<void> _setDnd(bool on) async {
    setState(() => _dndWhileRecording = on);
    await CameraSettingsService.setDndWhileRecording(on);
    if (!on) return;
    // Turning it on is a fresh "yes": the first-recording question may be
    // asked again if access is still missing then.
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('dnd_prompt_skipped');
    final allowed = await DndService.isPermissionGranted();
    if (!mounted) return;
    setState(() => _dndAllowed = allowed);
    if (allowed) return;
    final opened = await DndService.openSettings();
    if (!opened && mounted) {
      showRfSnack(context, 'Could not open the Do Not Disturb page of the phone.', tone: RfTone.error);
    }
  }

  Future<void> _loadCameraSettings() async {
    _resolution = await CameraSettingsService.getResolution();
    _fps = await CameraSettingsService.getFps();
    _sound = await CameraSettingsService.getSound();
    _timestampImage = await CameraSettingsService.getTimestampImage();
    _dndWhileRecording = await CameraSettingsService.getDndWhileRecording();
    for (final entry in _mode.entries) {
      final m = entry.key;
      final p = entry.value;
      p.aspect = await CameraSettingsService.getAspectDefaultForMode(m);
      p.zoom = await CameraSettingsService.getZoomDefaultForMode(m);
      p.mic = await CameraSettingsService.getMicDefaultForMode(m);
      p.countdown = await CameraSettingsService.getCaptureCountdownForMode(m);
      p.scanMethod = await CameraSettingsService.getDefaultScanMethodForMode(m);
      p.autoScan = await CameraSettingsService.getAutoLabelScanForMode(m);
      p.autoScanDelayMs = await CameraSettingsService.getAutoScanDelayMsForMode(m);
      p.autoSave = await CameraSettingsService.getAutoLabelSaveForMode(m);
    }
    _pkAutoStartVideo = await CameraSettingsService.getPkAutoStartVideo();
    _rtSaveRule = await CameraSettingsService.getRtSaveRule();
    _selectedStoragePath = await CameraSettingsService.getStoragePath();
    if (mounted) setState(() {});
  }

  Future<void> _restoreDefaults() async {
    if (_restoring) return;
    _restoring = true;
    try {
      final ok = await showRfConfirm(
        context,
        title: 'Restore defaults?',
        message: 'All settings go back to how they were at the start. '
            'Your storage folder and saved orders stay.',
        confirmLabel: 'Restore',
      );
      if (!ok) return;
      await CameraSettingsService.restoreDefaults();
      await _loadCameraSettings();
      if (mounted) showRfSnack(context, 'Settings restored', tone: RfTone.success);
    } finally {
      _restoring = false;
    }
  }

  Future<void> _pickFolder() => _folderChange(() => FilePicker.platform.getDirectoryPath());

  Future<void> _useDefaultFolder() => _folderChange(() async => CameraSettingsService.storageDefault);

  /// One folder change at a time; [choose] gives null when the operator backs
  /// out.
  Future<void> _folderChange(Future<String?> Function() choose) async {
    if (_changingFolder) return;
    _changingFolder = true;
    try {
      final path = await choose();
      if (path != null && mounted) await _changeFolder(path);
    } catch (e) {
      debugPrint('Settings: storage folder not changed: $e');
      if (mounted) showRfSnack(context, 'Could not change the folder. Please try again.', tone: RfTone.error);
    } finally {
      _changingFolder = false;
    }
  }

  /// Stores [path] only when orders can really be written there, and says what
  /// stays behind in the old folder.
  Future<void> _changeFolder(String path) async {
    final old = await CameraSettingsService.getStoragePath();
    if (path == old) return;
    // "/" is what the picker gives for a card or cloud folder it cannot read.
    final usable = path.trim().isNotEmpty && path != '/' && await LocalStorageService().canWrite(path);
    if (!mounted) return;
    if (!usable) {
      showRfSnack(context, 'Orders cannot be saved in that folder. Pick another one.', tone: RfTone.error);
      return;
    }

    var orders = 0;
    var drafts = 0;
    try {
      final storage = LocalStorageService();
      orders = (await storage.listOrderKeys()).length;
      drafts = groupDraftSessions(await storage.listDrafts()).length;
    } catch (e) {
      // An old folder that cannot be read must not stop the way out of it.
      debugPrint('Settings: old folder not counted: $e');
    }
    if (!mounted) return;
    if (orders + drafts > 0) {
      final ok = await showRfConfirm(
        context,
        title: 'Change storage folder?',
        message: '${_count(orders, 'order')} and ${_count(drafts, 'draft')} stay in the old folder '
            'and will not show in the app.\n\nOld folder: $old',
        confirmLabel: 'Change',
      );
      if (!ok) return;
    }

    await CameraSettingsService.setStoragePath(path);
    LocalStorageService.clearCache();
    if (!mounted) return;
    setState(() => _selectedStoragePath = path);
    showRfSnack(context, 'Storage folder changed', tone: RfTone.success);
  }

  static String _count(int n, String word) => '$n $word${n == 1 ? '' : 's'}';

  void _toggleSection(String key) {
    HapticFeedback.selectionClick();
    setState(() => _openSection = _openSection == key ? null : key);
  }

  /// The line under a section title — so the index is still informative
  /// without unfolding anything.
  String _summaryFor(String key) {
    switch (key) {
      case _general:
        return '${_resolutionLabel(_resolution)}, $_fps fps, sounds ${_sound ? 'on' : 'off'}';
      case _packing:
        return _modeSummary(_mode[CaptureMode.pk]!);
      case _returns:
        return _modeSummary(_mode[CaptureMode.rt]!);
      case _storage:
        final folder = _selectedStoragePath.split('/').where((part) => part.isNotEmpty);
        return 'Folder: ${folder.isEmpty ? 'not set' : folder.last}';
      default:
        return 'Version, updates and tour';
    }
  }

  static String _modeSummary(_ModePrefs p) {
    final photos = p.countdown == 0 ? 'Photos by tap' : 'Photos after ${p.countdown} s';
    final scanner = p.scanMethod == LabelScanMethod.barcode ? 'barcode' : 'text scan';
    return '$photos, $scanner, auto-save ${p.autoSave ? 'on' : 'off'}';
  }

  static String _resolutionLabel(ResolutionPreset p) => switch (p) {
        ResolutionPreset.low => '240p',
        ResolutionPreset.medium => '480p',
        ResolutionPreset.high => '720p',
        ResolutionPreset.veryHigh => '1080p',
        ResolutionPreset.ultraHigh => '4K',
        ResolutionPreset.max => 'Max',
      };

  List<Widget> _generalRows() {
    final dndBlocked = _dndWhileRecording && !_dndAllowed;
    return [
      _choiceRow<ResolutionPreset>(
        label: 'Resolution',
        help: 'Video quality in both modes',
        value: _resolution,
        options: {
          for (final p in const [
            ResolutionPreset.low,
            ResolutionPreset.medium,
            ResolutionPreset.high,
            ResolutionPreset.veryHigh,
            ResolutionPreset.ultraHigh,
          ])
            p: _resolutionLabel(p),
        },
        onChanged: (v) {
          setState(() => _resolution = v);
          CameraSettingsService.setResolution(v);
        },
        isFirst: true,
      ),
      _choiceRow<int>(
        label: 'Frame rate',
        value: _fps,
        options: const {30: '30 fps', 60: '60 fps'},
        onChanged: (v) {
          setState(() => _fps = v);
          CameraSettingsService.setFps(v);
        },
      ),
      _switchRow(
        label: 'Shutter sounds',
        help: 'Sound for a photo and for recording',
        value: _sound,
        onChanged: (v) {
          setState(() => _sound = v);
          CameraSettingsService.setSound(v);
        },
      ),
      _switchRow(
        label: 'Photo timestamp',
        help: 'Print date and time on saved photos',
        value: _timestampImage,
        onChanged: (v) {
          setState(() => _timestampImage = v);
          CameraSettingsService.setTimestampImage(v);
        },
      ),
      _switchRow(
        label: 'Do Not Disturb while recording',
        help: dndBlocked ? 'Not allowed yet. Tap to allow.' : 'No calls or alerts while recording',
        warning: dndBlocked,
        // Shows what will really happen, not only what was chosen.
        value: _dndWhileRecording && _dndAllowed,
        onChanged: _setDnd,
      ),
    ];
  }

  /// The rows both modes have, in the same order, each stored under its own
  /// mode.
  List<Widget> _modeRows(CaptureMode mode) {
    final p = _mode[mode]!;
    final isPk = mode == CaptureMode.pk;
    final either = _rtSaveRule == RtSaveRule.either;
    return [
      _choiceRow<double>(
        label: 'Frame ratio',
        value: CameraSettingsService.normalizeAspect(p.aspect),
        options: {
          CameraSettingsService.aspectFull: '16:9',
          CameraSettingsService.aspect34: '3:4',
          CameraSettingsService.aspect11: '1:1',
        },
        onChanged: (v) {
          setState(() => p.aspect = v);
          CameraSettingsService.setAspectDefaultForMode(mode, v);
        },
        isFirst: true,
      ),
      _choiceRow<int>(
        label: 'Default zoom',
        value: p.zoom,
        options: const {0: '1×', 1: '2×', 2: '3×'},
        onChanged: (v) {
          setState(() => p.zoom = v);
          CameraSettingsService.setZoomDefaultForMode(mode, v);
        },
      ),
      _switchRow(
        label: 'Microphone',
        help: 'Start with the mic on',
        value: p.mic,
        onChanged: (v) {
          setState(() => p.mic = v);
          CameraSettingsService.setMicDefaultForMode(mode, v);
        },
      ),
      _choiceRow<int>(
        label: 'Photo countdown',
        help: isPk
            ? 'For the front and back photo. Off: you tap for each photo'
            : 'For each return photo. Off: you tap for each photo',
        value: CameraSettingsService.countdownChoices.contains(p.countdown) ? p.countdown : 3,
        options: {
          for (final s in CameraSettingsService.countdownChoices) s: s == 0 ? 'Off' : '$s s',
        },
        onChanged: (v) {
          setState(() => p.countdown = v);
          CameraSettingsService.setCaptureCountdownForMode(mode, v);
        },
      ),
      if (isPk)
        _switchRow(
          label: 'Start video after photos',
          help: 'Off: you tap to start the video',
          value: _pkAutoStartVideo,
          onChanged: (v) {
            setState(() => _pkAutoStartVideo = v);
            CameraSettingsService.setPkAutoStartVideo(v);
          },
        )
      else ...[
        _linkRow(
          label: 'Return images by QC',
          help: 'QC OK: no photos. Not OK: contents, front, back, serial (optional), then the return label.',
          icon: Icons.lock_outline_rounded,
        ),
        _choiceRow<RtSaveRule>(
          label: 'Save needs',
          help: either
              ? 'One is enough. The folder gets the Order ID, or else the AWB.'
              : 'A valid Order ID. The AWB is optional.',
          value: _rtSaveRule,
          options: const {
            RtSaveRule.either: 'Either one',
            RtSaveRule.orderIdRequired: 'Order ID',
          },
          onChanged: (v) {
            setState(() => _rtSaveRule = v);
            CameraSettingsService.setRtSaveRule(v);
          },
        ),
      ],
      _choiceRow<LabelScanMethod>(
        label: 'Label scanner',
        help: 'The label screen opens with this. You can switch there.',
        value: p.scanMethod,
        options: const {
          LabelScanMethod.barcode: 'Barcode',
          LabelScanMethod.text: 'Text',
        },
        onChanged: (v) {
          setState(() => p.scanMethod = v);
          CameraSettingsService.setDefaultScanMethodForMode(mode, v);
        },
      ),
      _switchRow(
        label: 'Auto scan',
        help: 'Text scanner only: scans once by itself',
        value: p.autoScan,
        onChanged: (v) {
          setState(() => p.autoScan = v);
          CameraSettingsService.setAutoLabelScanForMode(mode, v);
        },
      ),
      if (p.autoScan)
        _choiceRow<int>(
          label: 'Auto scan delay',
          help: 'Wait before it scans',
          value: const [500, 900, 1200, 1500, 2000].contains(p.autoScanDelayMs) ? p.autoScanDelayMs : 900,
          options: const {500: '0.5 s', 900: '0.9 s', 1200: '1.2 s', 1500: '1.5 s', 2000: '2 s'},
          onChanged: (v) {
            setState(() => p.autoScanDelayMs = v);
            CameraSettingsService.setAutoScanDelayMsForMode(mode, v);
          },
        ),
      _switchRow(
        label: 'Auto save after scan',
        help: isPk
            ? 'Saves when Order ID and AWB are both read'
            : either
                ? 'Saves when both are read, or 1.5 s after only one'
                : 'Saves when both are read, or 1.5 s after only the Order ID',
        value: p.autoSave,
        onChanged: (v) {
          setState(() => p.autoSave = v);
          CameraSettingsService.setAutoLabelSaveForMode(mode, v);
        },
      ),
    ];
  }

  List<Widget> _storageRows() => [
        _linkRow(
          label: 'Storage location',
          help: _selectedStoragePath.isNotEmpty ? _selectedStoragePath : 'Tap to select a folder',
          onTap: _pickFolder,
          isFirst: true,
        ),
        if (_selectedStoragePath != CameraSettingsService.storageDefault)
          _linkRow(
            label: 'Use default folder',
            help: CameraSettingsService.storageDefault,
            icon: Icons.restart_alt_rounded,
            onTap: _useDefaultFolder,
          ),
        _linkRow(
          label: 'Activity log',
          help: 'What was done, day by day (last 60 days)',
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const ActivityLogScreen()),
            );
          },
        ),
      ];

  @override
  Widget build(BuildContext context) {
    return RfGlassScaffold(
      appBar: const RfGlassAppBar(title: 'Settings'),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.lg, RfSpace.page, RfSpace.xxl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildAccordionSection(
                icon: Icons.tune_rounded,
                label: _general,
                children: _generalRows(),
              ),
              const SizedBox(height: RfSpace.md),
              _buildAccordionSection(
                icon: Icons.inventory_2_outlined,
                label: _packing,
                children: _modeRows(CaptureMode.pk),
              ),
              const SizedBox(height: RfSpace.md),
              _buildAccordionSection(
                icon: Icons.assignment_return_outlined,
                label: _returns,
                children: _modeRows(CaptureMode.rt),
              ),
              const SizedBox(height: RfSpace.md),
              _buildAccordionSection(
                icon: Icons.folder_outlined,
                label: _storage,
                children: _storageRows(),
              ),
              const SizedBox(height: RfSpace.md),
              _buildAccordionSection(
                icon: Icons.info_outline_rounded,
                label: _about,
                children: const [_AboutCard()],
              ),
              const SizedBox(height: RfSpace.lg),
              Center(
                child: RfButton.ghost(
                  icon: Icons.restore_rounded,
                  label: 'Restore defaults',
                  onPressed: _restoreDefaults,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ─── Widget Builders ─────────────────────────────────────────────────────

  /// One accordion section, rendered as a self-contained card: tappable
  /// header (icon badge + title over its summary + rotating chevron) over a
  /// collapsing body. Single-open — opening one closes the previous
  /// (state lives in [_openSection]).
  Widget _buildAccordionSection({
    required IconData icon,
    required String label,
    required List<Widget> children,
  }) {
    final isOpen = _openSection == label;

    return RfGlassContainer(
      radius: RfRadius.lg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: isOpen,
            child: InkWell(
              onTap: () => _toggleSection(label),
              borderRadius: BorderRadius.circular(RfRadius.lg),
              child: Padding(
                padding: const EdgeInsets.all(RfSpace.lg),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(icon, size: 18, color: RfColors.textSecondary),
                    ),
                    const SizedBox(width: RfSpace.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(label, style: RfType.label.copyWith(fontSize: 16)),
                          const SizedBox(height: 2),
                          Text(_summaryFor(label), style: const TextStyle(color: RfColors.textMuted, fontSize: 13)),
                        ],
                      ),
                    ),
                    const SizedBox(width: RfSpace.sm),
                    AnimatedRotation(
                      turns: isOpen ? 0.25 : 0,
                      duration: RfDuration.fade,
                      child: const Icon(Icons.chevron_right_rounded, size: 20, color: RfColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: RfDuration.controlsFade,
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: isOpen
                ? Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _hairline(),
                        ...children,
                      ],
                    ),
                  )
                : const SizedBox(width: double.infinity, height: 0),
          ),
        ],
      ),
    );
  }

  static Widget _hairline({double indent = 0}) => Divider(
        height: 1,
        thickness: 1,
        indent: indent,
        color: Colors.white.withValues(alpha: 0.09),
      );

  /// A row with a hairline above it unless it is the first of its section.
  static Widget _separated(Widget row, {required bool isFirst}) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!isFirst) _hairline(indent: RfSpace.lg),
          row,
        ],
      );

  /// Label and one line of help; the whole row toggles the switch.
  Widget _switchRow({
    required String label,
    required String help,
    required bool value,
    required ValueChanged<bool> onChanged,
    bool warning = false,
  }) {
    return _separated(
      SwitchListTile(
        value: value,
        onChanged: onChanged,
        contentPadding: _rowPadding,
        title: Text(label, style: _rowLabel),
        subtitle: Text(help, style: warning ? _rowHelp.copyWith(color: RfColors.amber) : _rowHelp),
      ),
      isFirst: false,
    );
  }

  /// A row that opens something ([onTap]), or only states a fact.
  static Widget _linkRow({
    required String label,
    required String help,
    VoidCallback? onTap,
    IconData icon = Icons.chevron_right_rounded,
    bool busy = false,
    bool isFirst = false,
  }) {
    return _separated(
      ListTile(
        onTap: onTap,
        contentPadding: _rowPadding,
        title: Text(label, style: _rowLabel),
        subtitle: Text(help, style: _rowHelp),
        trailing: busy
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2, color: RfColors.textSecondary),
              )
            : Icon(icon, size: 20, color: RfColors.textSecondary),
      ),
      isFirst: isFirst,
    );
  }

  /// A fact with its value at the right end.
  static Widget _factRow(String label, String value, {Color color = RfColors.textSecondary}) {
    return _separated(
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: RfSpace.lg, vertical: RfSpace.md),
        child: Row(children: [
          Text(label, style: _rowLabel),
          const SizedBox(width: RfSpace.md),
          Expanded(child: Text(value, textAlign: TextAlign.right, style: TextStyle(color: color, fontSize: 13))),
        ]),
      ),
      isFirst: false,
    );
  }

  /// Label and help, with every choice as a chip below them.
  Widget _choiceRow<T>({
    required String label,
    String? help,
    required T value,
    required Map<T, String> options,
    required ValueChanged<T> onChanged,
    bool isFirst = false,
  }) {
    return _separated(
      Padding(
        padding: const EdgeInsets.fromLTRB(RfSpace.lg, RfSpace.md, RfSpace.lg, RfSpace.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: _rowLabel),
            if (help != null) ...[
              const SizedBox(height: 2),
              Text(help, style: _rowHelp),
            ],
            const SizedBox(height: RfSpace.xs),
            Wrap(
              spacing: RfSpace.sm,
              children: [
                for (final option in options.entries)
                  RfChip(
                    label: option.value,
                    active: option.key == value,
                    minWidth: RfButtonHeight.standard,
                    onPressed: () => onChanged(option.key),
                  ),
              ],
            ),
          ],
        ),
      ),
      isFirst: isFirst,
    );
  }
}

// ─── About card ──────────────────────────────────────────────────────────
//
// App version, the update that is running (Shorebird), whether errors are
// reported (Firebase Crashlytics), and the update / what's new / tour actions.
// Lives inside the "About & updates" section, so it has no card of its own.

class _AboutCard extends StatefulWidget {
  const _AboutCard();

  @override
  State<_AboutCard> createState() => _AboutCardState();
}

class _AboutCardState extends State<_AboutCard> {
  PackageInfo? _info;
  int? _currentPatch;
  int? _nextPatch;
  bool _shorebirdAvailable = false;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      _info = await PackageInfo.fromPlatform();
    } catch (_) {}
    _shorebirdAvailable = await UpdateService.isAvailable;
    _currentPatch = await UpdateService.currentPatchNumber();
    _nextPatch = await UpdateService.nextPatchNumber();
    if (mounted) setState(() {});
  }

  Future<void> _checkUpdates() async {
    if (_checking) return;
    setState(() => _checking = true);
    final r = await UpdateService.checkManually();
    if (_shorebirdAvailable) await _load();
    if (!mounted) return;
    setState(() => _checking = false);
    showRfSnack(
      context,
      r.message,
      tone: switch (r.outcome) {
        UpdateOutcome.failed => RfTone.error,
        UpdateOutcome.unavailable => RfTone.warning,
        UpdateOutcome.upToDate || UpdateOutcome.downloaded || UpdateOutcome.restartRequired => RfTone.success,
      },
      duration: const Duration(seconds: 5),
    );
  }

  void _showChangelog() {
    unawaited(showRfDialog<void>(
      context,
      icon: Icons.history_rounded,
      title: 'What\'s new',
      message: UpdateService.latestChangelog,
      actions: (ctx) => [RfButton.secondary(label: 'Close', onPressed: () => Navigator.pop(ctx))],
    ));
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final reports = Firebase.apps.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(RfSpace.lg),
          child: Row(children: [
            const RfLogo(),
            const SizedBox(width: RfSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(info?.appName ?? 'RF Logger', style: RfType.heading),
                  const SizedBox(height: 2),
                  Text(
                    info == null ? 'Version —' : 'Version ${info.version} (build ${info.buildNumber})',
                    style: _SettingsScreenState._rowHelp,
                  ),
                ],
              ),
            ),
          ]),
        ),
        _SettingsScreenState._factRow(
          'Installed update',
          !_shorebirdAvailable
              ? 'Not in this build'
              : _currentPatch == null
                  ? 'None yet'
                  : 'Patch $_currentPatch',
        ),
        // The updater reports the running patch as "next" too.
        if (_nextPatch != null && _nextPatch != _currentPatch)
          _SettingsScreenState._factRow('Waiting for restart', 'Patch $_nextPatch', color: RfColors.amber),
        _SettingsScreenState._factRow(
          'Error reports',
          reports ? 'On' : 'Off',
          color: reports ? RfColors.successLight : RfColors.textSecondary,
        ),
        _SettingsScreenState._factRow('App ID', info?.packageName ?? '—'),
        _SettingsScreenState._linkRow(
          label: 'Check for updates',
          help: _checking ? 'Checking…' : 'New versions also download by themselves',
          icon: Icons.refresh_rounded,
          busy: _checking,
          onTap: _checking ? null : _checkUpdates,
        ),
        _SettingsScreenState._linkRow(
          label: 'What\'s new',
          help: 'What the last update changed',
          onTap: _showChangelog,
        ),
        _SettingsScreenState._linkRow(
          label: 'Replay tour',
          help: 'How the app works, page by page',
          onTap: () => TourDialog.show(context),
        ),
      ],
    );
  }
}
