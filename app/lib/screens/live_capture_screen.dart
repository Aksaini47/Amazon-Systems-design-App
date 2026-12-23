import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:native_camera_sound/native_camera_sound.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/capture_session.dart';
import '../services/activity_log_service.dart';
import '../services/camera_settings_service.dart';
import '../services/crash_reporting.dart';
import '../services/dnd_service.dart';
import '../services/draft_save_service.dart';
import '../services/file_naming_service.dart';
import '../services/local_storage_service.dart';
import '../services/permission_service.dart';
import '../services/phone_camera.dart';
import '../services/storage_space_service.dart';
import '../theme/rf_colors.dart';
import '../utils/image_processing.dart';
import '../utils/order_id_input_formatter.dart';
import '../utils/safe_file.dart';
import '../utils/system_bars.dart';
import '../utils/volume_button_service.dart';
import '../widgets/capture_chrome.dart';
import '../widgets/capture_preview.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';
import 'barcode_save_popup.dart';
import 'verdict_bottom_sheet.dart';

/// Records one parcel after the other.
///
///  - PK: photo of the front, photo of the back, packing video, label scan.
///  - RT: unpacking video, QC reason, claim photos (not for QC OK), label scan.
///
/// Every file goes to Drafts the moment it exists and moves to its order once
/// the label is scanned, so whatever happens in between can be finished from
/// Gallery > Drafts.
///
/// Home asks for the permissions and tries the storage folder before it opens
/// this screen.
class LiveCaptureScreen extends StatefulWidget {
  final CaptureMode mode;

  const LiveCaptureScreen({super.key, required this.mode});

  @override
  State<LiveCaptureScreen> createState() => _LiveCaptureScreenState();
}

/// What the screen is doing. Exactly one thing at a time, so that a tap, a
/// volume key or Back can be judged by looking at one value.
enum _Step {
  /// The camera is being opened.
  opening,

  /// Waiting for the shutter: it takes the next photo, or starts the video
  /// when there is no photo to take.
  ready,

  /// The photo timer is running; the shutter takes the photo at once.
  countdown,

  /// A photo is being taken.
  shooting,

  starting,
  recording,

  /// The recording is being ended and copied to Drafts.
  stopping,

  /// The QC reason or the label scan is on top, or about to be.
  handover,

  saving,

  /// Cannot go on; [CameraProblem] says why.
  problem,
}

class _LiveCaptureScreenState extends State<LiveCaptureScreen> with WidgetsBindingObserver {
  static const _zoomLevels = [1.0, 2.0, 3.0];
  static const _pkPhotos = [PhotoSide.front, PhotoSide.back];

  /// Order (Sir, 2026-11-09): contents, front, back, serial, LABEL LAST. When
  /// the reason is picked the product is already in hand, so the photos start
  /// from the product; the return label is the last thing shot.
  static const _claimPhotos = [
    PhotoSide.contents,
    PhotoSide.front,
    PhotoSide.back,
    PhotoSide.serial,
    PhotoSide.label,
  ];

  /// A STOP earlier than this is the second half of a double tap on START.
  static const _shortestVideo = Duration(milliseconds: 1200);

  /// After this a wait is not normal any more and Leave is offered.
  static const _slowAfter = Duration(seconds: 15);

  /// A phone left lying on the packing table may go to sleep again.
  static const _idleLimit = Duration(minutes: 5);

  /// Capture screens in existence: the next one can be opened while the last
  /// one is still sliding out, and must not have its portrait lock undone.
  static int _alive = 0;

  bool get _isPk => widget.mode == CaptureMode.pk;
  Color get _accent => _isPk ? RfColors.pkAccent : RfColors.rtAccent;

  _Step _step = _Step.opening;
  _Parcel _parcel = _Parcel();
  CameraProblem? _problem;
  bool _slow = false;
  Timer? _slowTimer;
  Timer? _idleTimer;

  /// Set when the operator has left. The closing animation still runs for a
  /// moment with this State mounted, and nothing may start during it.
  bool _left = false;
  bool get _here => mounted && !_left;

  /// The app's own, so it outlives this screen.
  late ScaffoldMessengerState _messenger;

  /// Non-null while "Stop recording?" and the like is on screen.
  Completer<void>? _askingToLeave;

  // ─── Settings ──────────────────────────────────────────────────────────
  ResolutionPreset _resolution = ResolutionPreset.veryHigh;
  int _fps = 30;
  bool _micEnabled = false;
  bool _soundEnabled = true;

  /// Seconds before a photo takes itself; 0 = only on a tap.
  int _countdownSec = 0;
  bool _pkAutoStartVideo = true;
  bool _dndWhileRecording = true;
  double _frame = CameraSettingsService.aspectFull;
  bool _choosingFrame = false;

  // ─── Camera ────────────────────────────────────────────────────────────
  CameraController? _camera;
  Future<void>? _openingCamera;

  /// The open camera records sound. Off although [_micEnabled] when Android
  /// refuses the microphone.
  bool _withSound = false;
  double _zoom = 1;
  double _minZoom = 1;
  double _maxZoom = 1;
  DateTime? _scannerClosedAt;

  // ─── Photos ────────────────────────────────────────────────────────────
  Timer? _countdownTimer;
  int _secondsLeft = 0;

  /// Skip was tapped once on a photo a claim needs; a second tap does it, but
  /// not the second half of a double tap ([_skipTooSoon]).
  Timer? _skipArmed;
  Timer? _skipTooSoon;

  // ─── Recording ─────────────────────────────────────────────────────────
  final _stopwatch = Stopwatch();

  /// The plugin holds a recording of ours: from the start until its stop has
  /// come back. If the screen closes meanwhile, [PhoneCamera.putAway] ends it.
  bool _recorderBusy = false;
  Future<String?>? _starting;
  String? _recordingPath;
  bool _canStop = false;
  Timer? _canStopTimer;
  Timer? _recordingWatch;
  StreamSubscription<void>? _videoEnds;

  /// Size of the video at the last look (null = not looked yet), and whether it
  /// is known to grow: not every phone may tell.
  int? _seenBytes;
  bool _seenGrowing = false;

  /// The camera was not running at the last look.
  bool _seenIdle = false;

  // ─── In the background ─────────────────────────────────────────────────
  DateTime? _awaySince;

  /// How much of the running video that has cost.
  Duration _awayFor = Duration.zero;
  int _timesAway = 0;
  Completer<void>? _backInFront;

  final _storage = LocalStorageService();

  // ─── Lifecycle ─────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _alive++;
    WidgetsBinding.instance.addObserver(this);
    // ROOT-CAUSE FIX (2026-05-17): Lock device to portraitUp BEFORE camera
    // init. Without this, the camera plugin records videos using the sensor's
    // landscape orientation + missing/wrong rotation metadata, which makes
    // the saved MP4 play back stretched in the gallery.
    unawaited(SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]));
    // For the whole screen, not only while recording: hiding the bars at the
    // moment of recording made the picture jump.
    hideSystemBars();
    VolumeButtonService().registerListener(_volumeKey, _onVolumeKey);
    _keepAwake();
    unawaited(_begin());
  }

  String get _volumeKey => 'live_capture_${identityHashCode(this)}';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _messenger = ScaffoldMessenger.of(context);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    VolumeButtonService().unregisterListener(_volumeKey);
    for (final t in [
      _slowTimer,
      _idleTimer,
      _countdownTimer,
      _skipArmed,
      _skipTooSoon,
      _canStopTimer,
      _recordingWatch,
    ]) {
      t?.cancel();
    }
    unawaited(_videoEnds?.cancel());
    _backInFront?.complete();
    _letGoOfCamera();
    unawaited(DndService.restore());
    if (--_alive == 0) {
      unawaited(_quietly(WakelockPlus.disable));
      // The other screens may rotate and show the system bars again.
      unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
      showSystemBars();
    }
    super.dispose();
  }

  /// Called as soon as the screen starts to close, not when it is gone: that is
  /// up to a second later, and a capture screen opened meanwhile would get its
  /// camera switched off by ours. A recording still running is saved first.
  void _letGoOfCamera() {
    final cam = _camera;
    if (cam == null) return;
    _camera = null;
    if (_recorderBusy) {
      PhoneCamera.putAway(
        cam,
        mode: widget.mode,
        tag: _parcel.tag,
        startedAt: _parcel.videoStartedAt!,
        starting: _starting,
        path: _recordingPath,
        onDone: (draft) async =>
            draft == null ? _reportLost() : _reportKept(playable: await isUsableVideo(draft)),
      );
    } else {
      unawaited(PhoneCamera.close(cam));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_inBackground) {
      if (state == AppLifecycleState.paused) _timesAway++;
      if (_step == _Step.recording) _awaySince ??= DateTime.now();
      _countdownTimer?.cancel();
    } else if (state == AppLifecycleState.resumed) {
      _backInFront?.complete();
      _backInFront = null;
      _cameBack();
    }
  }

  /// The screen is locked or another app is in front: Android has closed the
  /// camera, and nobody is there to be photographed for.
  static bool get _inBackground => switch (WidgetsBinding.instance.lifecycleState) {
        AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => true,
        _ => false,
      };

  /// For whatever starts by itself: not before the operator is back.
  Future<void> _untilInFront() async {
    while (_here && _inBackground) {
      await (_backInFront ??= Completer<void>()).future;
    }
  }

  void _cameBack() {
    if (!_here) return;
    final since = _awaySince;
    _awaySince = null;
    // Nothing was recorded meanwhile, and that is fine.
    _seenBytes = null;
    _seenIdle = false;
    if (_step == _Step.recording && since != null) {
      // Android takes the camera away from an app in the background. The
      // recording goes on afterwards, with that part missing.
      final gap = DateTime.now().difference(since);
      _awayFor += gap;
      if (gap.inSeconds < 1) return;
      _log('recording_interrupted', extra: {'seconds': '${gap.inSeconds}'});
      _tell('The app was in the background for ${gap.inSeconds} s. That part is missing in the video.',
          tone: RfTone.warning);
    } else if (_step == _Step.countdown && _askingToLeave == null && _skipArmed == null) {
      _startCountdown();
    } else if (_step == _Step.problem && _problem?.openSettings != null) {
      final problem = _problem!;
      unawaited(() async {
        final allowed =
            _parcel.orderId == null ? await PermissionService.isCameraGranted() : await _filesAllowed();
        if (allowed && _here && _step == _Step.problem && identical(_problem, problem)) problem.onRetry();
      }());
    }
  }

  static Future<bool> _filesAllowed() async {
    try {
      return await PermissionService.isStorageGranted();
    } catch (_) {
      return true; // unknown: then it is not what went wrong
    }
  }

  Future<void> _begin() async {
    _resolution = await CameraSettingsService.getResolution();
    _fps = await CameraSettingsService.getFps();
    _micEnabled = await CameraSettingsService.getMicDefaultForMode(widget.mode);
    _soundEnabled = await CameraSettingsService.getSound();
    _countdownSec = await CameraSettingsService.getCaptureCountdownForMode(widget.mode);
    _pkAutoStartVideo = await CameraSettingsService.getPkAutoStartVideo();
    _dndWhileRecording = await CameraSettingsService.getDndWhileRecording();
    _frame = await CameraSettingsService.getAspectDefaultForMode(widget.mode);
    final zoom = await CameraSettingsService.getZoomDefaultForMode(widget.mode);
    _zoom = _zoomLevels[zoom.clamp(0, _zoomLevels.length - 1)];
    if (!_here) return;
    await _openCamera();
  }

  /// The one place [_step] changes.
  void _go(_Step step) {
    if (!_here) return;
    _step = step;
    if (step != _Step.ready && step != _Step.countdown) _choosingFrame = false;
    _slow = false;
    _slowTimer?.cancel();
    if (step == _Step.stopping || step == _Step.saving) {
      _slowTimer = Timer(_slowAfter, () {
        if (mounted) setState(() => _slow = true);
      });
    }
    _keepAwake();
    setState(() {});
  }

  void _keepAwake() {
    _idleTimer?.cancel();
    unawaited(_quietly(WakelockPlus.enable));
    if (_step == _Step.ready || _step == _Step.problem) {
      _idleTimer = Timer(_idleLimit, () => unawaited(_quietly(WakelockPlus.disable)));
    }
  }

  // ─── Helpers ───────────────────────────────────────────────────────────

  void _log(String event, {Map<String, String>? extra}) {
    final verdict = _parcel.verdict;
    unawaited(ActivityLogService.log(
      event: event,
      mode: widget.mode,
      orderId: _parcel.orderId,
      awb: _parcel.awb,
      qc: verdict?.name,
      qcSub: verdict?.logSubReasons(_parcel.subReasons),
      extra: extra,
    ));
  }

  void _tell(String text, {RfTone tone = RfTone.info, Duration? duration}) {
    if (_here) _report(text, tone: tone, duration: duration);
  }

  /// Said wherever the operator is by then: what became of a parcel.
  void _report(String text, {required RfTone tone, Duration? duration}) => showRfSnackOn(
        _messenger,
        text,
        tone: tone,
        duration: duration,
        bottom: _here ? rfSnackAboveShutter : null,
      );

  void _reportKept({required bool playable}) => playable
      ? _report('Video kept in Drafts.', tone: RfTone.success)
      : _report('Video kept in Drafts, but it may not play.', tone: RfTone.warning);

  void _reportLost() =>
      _report('The last video could not be saved. Record that parcel again.', tone: RfTone.error);

  /// For the nice-to-haves that must never stop a recording.
  static Future<void> _quietly(Future<void> Function() work) async {
    try {
      await work();
    } catch (e) {
      debugPrint('Skipped (non-fatal): $e');
    }
  }

  void _sound(Future<void> Function() play) {
    if (_soundEnabled) unawaited(_quietly(play));
  }

  static Future<void> _deleteQuietly(String path) => _quietly(() async => File(path).delete());

  // ─── Camera ────────────────────────────────────────────────────────────

  /// Opens the camera (again) and leaves the screen [_Step.ready].
  Future<void> _openCamera({String ctx = 'initial'}) {
    final running = _openingCamera;
    if (running != null) {
      _log('camera_init_blocked', extra: {'ctx': ctx});
      return running;
    }
    return _openingCamera = _doOpenCamera(ctx).whenComplete(() => _openingCamera = null);
  }

  Future<void> _doOpenCamera(String ctx) async {
    final startedAt = DateTime.now();
    _problem = null;
    _go(_Step.opening);
    await _closeCamera();
    if (!_here) return;

    // The label scanner lets go of the camera slowest of all.
    var settle = const Duration(milliseconds: 300);
    final scannerClosed = _scannerClosedAt;
    if (scannerClosed != null) {
      final rest = const Duration(milliseconds: 900) - DateTime.now().difference(scannerClosed);
      if (rest > Duration.zero) settle += rest;
    }
    try {
      final open = await PhoneCamera.open(resolution: _resolution, fps: _fps, sound: _micEnabled, settle: settle);
      if (!_here) {
        await PhoneCamera.close(open.controller);
        return;
      }
      _camera = open.controller;
      _withSound = open.withSound;
      _minZoom = open.minZoom;
      _maxZoom = open.maxZoom;
      _zoom = _zoom.clamp(_minZoom, _maxZoom);
      unawaited(_quietly(() => open.controller.setZoomLevel(_zoom)));
      _go(_Step.ready);
      _log('camera_ready', extra: {
        'ctx': ctx,
        'init_ms': '${DateTime.now().difference(startedAt).inMilliseconds}',
        if (scannerClosed != null) 'since_modal_ms': '${DateTime.now().difference(scannerClosed).inMilliseconds}',
      });
      if (_micEnabled && !_withSound) {
        _tell('No access to the microphone: this video will have no sound. Allow it in the phone settings.',
            tone: RfTone.warning);
      }
    } catch (e) {
      debugPrint('Camera did not open: $e');
      _log('camera_init_failed', extra: {'ctx': ctx, 'error': '$e'});
      _fail(CameraProblem.opening(e, onRetry: _reopen, onClose: _leave));
    }
  }

  void _reopen() => unawaited(_openCamera(ctx: 'retry'));

  Future<void> _closeCamera() async {
    final cam = _camera;
    if (cam == null) return;
    // Take the controller out of the widget tree BEFORE awaiting its end:
    // CameraController flags itself disposed straight away, and any frame
    // built while the await was pending ran CameraPreview on a dead
    // controller — the "buildPreview() was called on a disposed
    // CameraController" fatal Crashlytics recorded on PK stops.
    _camera = null;
    if (mounted) setState(() {});
    await PhoneCamera.close(cam);
  }

  void _fail(CameraProblem problem) {
    if (!_here) return;
    _problem = problem;
    _go(_Step.problem);
  }

  void _zoomTo(double zoom) {
    final cam = _camera;
    if (cam == null) return;
    final target = zoom.clamp(_minZoom, _maxZoom);
    if ((target - _zoom).abs() < 0.01) return;
    setState(() => _zoom = target);
    unawaited(_quietly(() => cam.setZoomLevel(target)));
  }

  /// A tap on 1× / 2× / 3× is also remembered for this mode; a pinch is not.
  void _chooseZoom(double level) {
    _zoomTo(level);
    unawaited(CameraSettingsService.setZoomDefaultForMode(widget.mode, _zoomLevels.indexOf(level)));
  }

  void _chooseFrame(double frame) {
    setState(() {
      _frame = frame;
      _choosingFrame = false;
    });
    unawaited(CameraSettingsService.setAspectDefaultForMode(widget.mode, frame));
  }

  /// Sound is fixed when the camera is opened, so this opens it again.
  Future<void> _toggleMic() async {
    if (_step != _Step.ready || _inClaim) return;
    _micEnabled = !_withSound;
    _go(_Step.opening);
    await CameraSettingsService.setMicDefaultForMode(widget.mode, _micEnabled);
    if (_here) await _openCamera(ctx: 'mic');
  }

  // ─── Shutter ───────────────────────────────────────────────────────────

  void _onShutter() {
    switch (_step) {
      case _Step.ready:
        if (_nextPhoto == null) {
          unawaited(_inClaim ? _afterPhoto() : _startRecording());
        } else if (_countdownSec > 0 && !_inClaim) {
          _startCountdown();
        } else {
          unawaited(_takePhoto());
        }
      case _Step.countdown:
        unawaited(_takePhoto());
      case _Step.recording:
        if (_canStop) unawaited(_stopRecording());
      default: // busy; the screen says with what
    }
  }

  /// Volume up = shutter, volume down = mic. Only while this screen is in
  /// front: the label scan has its own use for them.
  void _onVolumeKey(int key) {
    if (!_here || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    unawaited(HapticFeedback.selectionClick());
    if (key == 1) _onShutter();
    if (key == 2) unawaited(_toggleMic());
  }

  // ─── Photos ────────────────────────────────────────────────────────────

  bool get _inClaim => _parcel.claimTodo != null;

  /// The photo the shutter takes next; null when it starts the video.
  PhotoSide? get _nextPhoto {
    final claim = _parcel.claimTodo;
    if (claim != null) return claim.firstOrNull;
    if (!_isPk) return null;
    for (final side in _pkPhotos) {
      if (!_parcel.photos.containsKey(side) && !_parcel.givenUp.contains(side)) return side;
    }
    return null;
  }

  void _startCountdown() {
    _countdownTimer?.cancel();
    _secondsLeft = _countdownSec;
    _go(_Step.countdown);
    if (_inBackground) return; // begins when the app comes back, see [_cameBack]
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_secondsLeft > 1) {
        setState(() => _secondsLeft--);
        unawaited(HapticFeedback.selectionClick());
      } else {
        unawaited(_takePhoto());
      }
    });
  }

  Future<void> _takePhoto() async {
    final cam = _camera;
    final side = _nextPhoto;
    if (cam == null || side == null) return;
    final parcel = _parcel;
    final name = DraftSaveService.labelForSide(side);
    final timesAway = _timesAway;
    _countdownTimer?.cancel();
    _disarmSkip();
    parcel.startedAt ??= DateTime.now();
    _go(_Step.shooting);
    unawaited(HapticFeedback.mediumImpact());
    _sound(NativeCameraSound.playShutter);

    try {
      final shot = await cam.takePicture().timeout(const Duration(seconds: 10));
      // Straight to Drafts, not kept in the cache: a photo taken before the
      // order is known has to survive a crash and Android's cache clean-up.
      final path = await _storage.saveDraftPhoto(File(shot.path), widget.mode, side, tag: parcel.tag);
      unawaited(_deleteQuietly(shot.path));
      parcel.photos[side] = path;
      parcel.claimTodo?.remove(side);
      final before = parcel.replaced.remove(side);
      if (before != null) unawaited(parcel.finishing.then((_) => _storage.deleteDraft(before)));
      // Cut to the frame in the background, one photo at a time, while the
      // next one is being lined up. [_save] waits for it.
      final frame = _isCropped ? _frame : null;
      parcel.finishing = parcel.finishing.then((_) => _quietly(() async {
            await ImageProcessingUtils.processPhoto(File(path), aspectRatio: frame);
          }));
      _log('photo_saved', extra: {'type': side.name});
    } catch (e) {
      debugPrint('Photo of ${side.name} failed: $e');
      _log('photo_failed', extra: {'type': side.name, 'error': '$e'});
      // Not the camera's fault when the screen was locked meanwhile.
      if (timesAway != _timesAway || parcel.failedOnce.add(side)) {
        _tell('That photo did not work. Take it again: ${name.toLowerCase()}.', tone: RfTone.error);
      } else {
        // A camera that takes no photos must not hold up the video.
        final before = parcel.replaced.remove(side);
        if (before != null) {
          parcel.photos[side] = before;
        } else {
          parcel.givenUp.add(side);
        }
        parcel.claimTodo?.remove(side);
        _tell(
          before != null
              ? '$name could not be taken again. The photo from before is kept.'
              : '$name could not be taken. Going on without it.',
          tone: RfTone.error,
        );
      }
      if (e is TimeoutException && _here) {
        // Stuck: it would refuse the next photo, and the video, as well.
        await _openCamera(ctx: 'photo_timeout');
        if (_step != _Step.ready || _nextPhoto != null) return;
      }
    }
    await _afterPhoto();
  }

  /// What follows a photo that was taken, skipped or given up.
  Future<void> _afterPhoto() async {
    _go(_Step.shooting);
    // A moment to read what comes next before it happens by itself.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _untilInFront();
    await _askingToLeave?.future;
    if (!_here || _step != _Step.shooting) return;
    if (_nextPhoto != null) {
      if (_countdownSec > 0) {
        _startCountdown();
      } else {
        _go(_Step.ready);
      }
    } else if (_inClaim) {
      _parcel.claimTodo = null;
      await _openLabelScan();
    } else if (_pkAutoStartVideo) {
      await _startRecording();
    } else {
      _go(_Step.ready);
    }
  }

  bool get _isCropped => (_frame - CameraSettingsService.aspectFull).abs() > 0.001;

  /// Takes the last photo again. The one that is there goes only when the new
  /// one is saved.
  void _retake() {
    if (_step != _Step.ready && _step != _Step.countdown) return;
    final parcel = _parcel;
    final side = parcel.photos.keys.lastOrNull;
    if (side == null) return;
    _disarmSkip();
    parcel.replaced[side] = parcel.photos.remove(side)!;
    parcel.failedOnce.remove(side);
    parcel.claimTodo?.insert(0, side);
    _log('photo_changed', extra: {'side': side.name, 'action': 'retake'});
    if (_countdownSec > 0) {
      _startCountdown();
    } else {
      _go(_Step.ready);
    }
  }

  /// Retake was a mistake: back to the photo from before.
  void _keepOld() {
    if (_step != _Step.ready && _step != _Step.countdown) return;
    final side = _nextPhoto;
    final before = _parcel.replaced.remove(side);
    if (side == null || before == null) return;
    _countdownTimer?.cancel();
    _parcel.photos[side] = before;
    _parcel.claimTodo?.remove(side);
    _log('photo_changed', extra: {'side': side.name, 'action': 'retake_undone'});
    unawaited(_afterPhoto());
  }

  /// Leaves out a claim photo. The ones Amazon asks for need a second tap: the
  /// button sits next to the shutter.
  void _skip() {
    if (_step != _Step.ready && _step != _Step.countdown) return;
    final side = _nextPhoto;
    if (side == null || !_inClaim) return;
    if (_skipArmed != null && (_skipTooSoon?.isActive ?? false)) return;
    if (side != PhotoSide.serial && _skipArmed == null) {
      _countdownTimer?.cancel();
      _skipTooSoon = Timer(const Duration(milliseconds: 500), () {});
      setState(() {
        _skipArmed = Timer(const Duration(seconds: 3), () {
          _disarmSkip();
          if (_step == _Step.countdown && _askingToLeave == null) _startCountdown();
        });
      });
      return;
    }
    _disarmSkip();
    _countdownTimer?.cancel();
    _parcel.claimTodo?.remove(side);
    unawaited(_afterPhoto());
  }

  void _disarmSkip() {
    final armed = _skipArmed;
    if (armed == null) return;
    armed.cancel();
    _skipArmed = null;
    if (mounted) setState(() {});
  }

  // ─── Recording ─────────────────────────────────────────────────────────

  Future<void> _startRecording() async {
    final cam = _camera;
    if (cam == null) {
      // A tap that silently did nothing is exactly what "the record button is
      // dead" looks like from outside: leave a trace of why.
      _log('record_start_blocked', extra: {'reason': 'camera_not_ready', 'phase': _step.name});
      return;
    }
    _go(_Step.starting);
    if (!await _hasRoom() || !await _askedAboutCalls()) {
      if (_here) _go(_Step.ready);
      return;
    }
    if (!_here) return;

    final parcel = _parcel;
    final now = DateTime.now();
    parcel.startedAt ??= now;
    parcel.videoStartedAt = now;
    _sound(NativeCameraSound.playStartRecord);
    // Fence the cache-dir sweepers off this recording BEFORE the plugin creates
    // its temp file there: a sweep would copy and delete a file that is still
    // being written, and the loss would only show at STOP.
    LocalStorageService.recordingBegan();
    _recorderBusy = true;
    final starting = _starting = PhoneCamera.startVideo(cam);
    try {
      _recordingPath = await starting;
    } catch (e, st) {
      if (!identical(cam, _camera)) return; // see _letGoOfCamera
      _starting = null;
      _recorderBusy = false;
      LocalStorageService.recordingEnded();
      _log('record_start_failed', extra: {'error': '$e'});
      unawaited(CrashReporting.recordNonFatal(e, st, reason: 'start_recording'));
      _fail(CameraProblem(
        icon: Icons.videocam_off_outlined,
        title: 'Recording did not start',
        message: 'Nothing has been recorded yet. Try again before you go on with the parcel.',
        onRetry: _reopen,
        onClose: _leave,
      ));
      return;
    }
    if (!identical(cam, _camera)) return; // see _letGoOfCamera
    _starting = null;
    final began = parcel.videoStartedAt = DateTime.now();
    final path = _recordingPath;
    if (path != null) unawaited(LocalStorageService.markRecording(path, widget.mode, parcel.tag));

    _stopwatch
      ..reset()
      ..start();
    _canStop = false;
    _canStopTimer = Timer(_shortestVideo, () {
      if (mounted) setState(() => _canStop = true);
    });
    _seenBytes = null;
    _seenGrowing = false;
    _seenIdle = false;
    _awayFor = Duration.zero;
    // Locked right after the tap: the beginning is missing already.
    _awaySince = _inBackground ? began : null;
    _recordingWatch?.cancel();
    _recordingWatch = Timer.periodic(const Duration(seconds: 5), (timer) => unawaited(_watchRecording(timer.tick)));
    unawaited(_videoEnds?.cancel());
    _videoEnds = PhoneCamera.videoEnds.listen((_) => unawaited(_onVideoEnd(parcel)));
    _log('video_start');
    unawaited(_silencePhone());
    _go(_Step.recording);
  }

  /// Free-space gate, run before every recording. Refusing to start is the
  /// only reliable protection: the plugin records into a cache directory
  /// Android is free to reclaim meanwhile (see [StorageSpaceService]).
  ///
  /// Unknown free space (-1) counts as enough: a broken probe must not stop a
  /// shipment from being recorded.
  Future<bool> _hasRoom() async {
    final free = await StorageSpaceService.freeBytes();
    if (!_here) return false;
    if (StorageSpaceService.isCritical(free)) {
      _log('record_blocked_low_storage', extra: {'free_bytes': '$free'});
      _tell('Only ${StorageSpaceService.format(free)} free. Make room on the phone first, '
          'or the video can be lost while it is saved.', tone: RfTone.error);
      return false;
    }
    if (StorageSpaceService.isLow(free)) {
      _tell('Storage is getting low: ${StorageSpaceService.format(free)} free.', tone: RfTone.warning);
    }
    return true;
  }

  /// What the camera has written of the running video.
  Future<int> _recordedBytes() async {
    final path = _recordingPath;
    return path == null ? 0 : await fileSize(path);
  }

  /// The camera says a recording is over although nobody stopped it: it could
  /// not write any more. A late word about an older recording is not that; ours
  /// goes on growing then.
  Future<void> _onVideoEnd(_Parcel parcel) async {
    if (_step != _Step.recording) return;
    final before = await _recordedBytes();
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!_here || _step != _Step.recording || !identical(parcel, _parcel)) return;
    if (await _recordedBytes() <= before) await _endedByItself();
  }

  /// Without this the screen said "recording" to the end of the parcel, and
  /// the video turned out to stop in the middle.
  Future<void> _endedByItself() async {
    _parcel.endedByItself = true;
    unawaited(HapticFeedback.vibrate());
    await _stopRecording();
  }

  /// Mid-recording watchdog, run every 5 seconds. Notices a camera that is gone
  /// at two looks in a row: the size of the file does not tell, because the
  /// sound, also a muted one, goes on without it.
  ///
  /// Every third time it looks at the file as well. It notices a video nothing
  /// is added to any more, and stops while it can still be saved: it is in the
  /// cache now and has to be copied out, so it needs its own size once more — a
  /// full phone would otherwise lose it at the very end.
  Future<void> _watchRecording(int run) async {
    final idle = !await PhoneCamera.isRunning();
    if (!_here || _step != _Step.recording || _inBackground) return;
    if (idle && _seenIdle) return _endedByItself();
    _seenIdle = idle;
    if (run % 3 != 0) return;

    final free = await StorageSpaceService.freeBytes();
    final recorded = await _recordedBytes();
    if (!_here || _step != _Step.recording || _inBackground) return;
    final before = _seenBytes;
    _seenBytes = recorded;
    // More than a phone sets aside for an empty video proves it as well.
    _seenGrowing = _seenGrowing || recorded > (before ?? 1024 * 1024);
    final stands = _seenGrowing && before != null && recorded <= before;
    final empty = recorded == 0 && _recordingPath != null;
    if (stands || empty) return _endedByItself();
    if (free < 0) return;
    if (!StorageSpaceService.isCritical(free) && free > recorded + 300 * 1024 * 1024) return;
    _log('record_autostop_low_storage', extra: {'free_bytes': '$free'});
    _tell('The phone is almost full. Recording was stopped to save what is there.',
        tone: RfTone.error, duration: const Duration(seconds: 8));
    await _stopRecording();
  }

  /// One-time question about Do Not Disturb. False when the operator went to
  /// the phone settings: recording cannot begin while the app is in the
  /// background, so it takes another tap.
  Future<bool> _askedAboutCalls() async {
    if (!_dndWhileRecording) return true;
    try {
      if (await DndService.isPermissionGranted()) return true;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('dnd_prompt_skipped') ?? false) return true;
      if (!mounted) return false;
      final allow = await showRfConfirm(
        context,
        icon: Icons.do_not_disturb_on_outlined,
        title: 'Silence calls while recording?',
        message: 'A call can interrupt the video. RF Logger can keep the phone silent while it '
            'records and put it back afterwards. Android asks you to allow this once.',
        cancelLabel: 'Not now',
        confirmLabel: 'Allow',
        dismissible: false,
      );
      if (allow) {
        _tell('Turn on RF Logger in the list, then come back and tap record.', duration: const Duration(seconds: 6));
        await DndService.openSettings();
        return false;
      }
      await prefs.setBool('dnd_prompt_skipped', true);
      _log('dnd_prompt_skipped');
      return true;
    } catch (e) {
      debugPrint('Do Not Disturb question skipped (non-fatal): $e');
      return true;
    }
  }

  Future<void> _silencePhone() async {
    if (!_dndWhileRecording) return;
    await _quietly(() async {
      final granted = await DndService.silence();
      // "DND doesn't work" is either "never allowed" or "too weak a level";
      // this line tells the two apart afterwards.
      _log('dnd_engage', extra: {'granted': '$granted'});
    });
  }

  /// Ends the recording, brings it to Drafts and goes on with the parcel, or
  /// [leave]s the screen.
  Future<void> _stopRecording({bool leave = false}) async {
    final cam = _camera;
    if (_step != _Step.recording || cam == null) return;
    final parcel = _parcel;
    final startedAt = parcel.videoStartedAt!;
    _go(_Step.stopping);
    _canStopTimer?.cancel();
    _recordingWatch?.cancel();
    unawaited(_videoEnds?.cancel());
    _stopwatch.stop();
    // Stopped by the watchdog with "Stop recording?" still on screen.
    if (_askingToLeave != null) Navigator.of(context).pop(false);
    _sound(NativeCameraSound.playStopRecord);

    XFile? video;
    Object? error;
    StackTrace? stack;
    try {
      video = await PhoneCamera.stopVideo(cam, path: _recordingPath, mode: widget.mode);
    } catch (e, st) {
      error = e;
      stack = st;
    }
    if (!identical(cam, _camera)) return; // see _letGoOfCamera
    _recorderBusy = false;
    unawaited(DndService.restore());
    // One that ended by itself is noted further down, with its real length.
    if (!parcel.endedByItself) _noteEnd(parcel, _stopwatch.elapsed);

    // CRITICAL: get the evidence OUT of Android's cache directory before
    // anything else. The plugin records into getCacheDir() and offers no way
    // to change that (flutter/flutter#91680); Android reclaims cache whenever
    // the phone runs low, also from the app in front, and CameraX deletes its
    // own output when the disk is full without the plugin ever saying so. That
    // cost two videos on 2026-08-19. So: copy first, judge the copy second.
    String? draft;
    if (video != null && await fileSize(video.path) > 0) {
      final finished = await PhoneCamera.isFinished(video.path);
      try {
        draft = await _storage.saveDraftVideo(video, widget.mode, tag: parcel.tag, finished: finished);
      } catch (e, st) {
        error ??= e;
        stack ??= st;
      }
    }
    final salvaged = draft == null;
    // Bound to this recording: an older file belongs to another shipment, and
    // filing that under this order would be worse than reporting a loss.
    draft ??= await _storage.salvageOrphanRecording(widget.mode, notBefore: startedAt, tag: parcel.tag);
    LocalStorageService.recordingEnded();

    if (draft == null) {
      await _videoLost(
        error ?? FileSystemException('recording file missing', video?.path),
        stack ?? StackTrace.current,
        video?.path,
      );
      return;
    }
    parcel.videoPath = draft;
    final size = await fileSize(draft);
    final playable = await isUsableVideo(draft);
    final filmed = playable ? await videoLength(draft) : null;
    // The name ties this recording to the order it is filed under later on.
    _log('draft_saved', extra: {
      'draft': baseName(draft),
      'size': '$size',
      'salvaged': '$salvaged',
      if (filmed != null) 'filmed_sec': '${filmed.inSeconds}',
    });
    // The clock on the screen goes on when the camera has stopped delivering:
    // how much was filmed is known only now.
    final missing = filmed == null ? Duration.zero : _stopwatch.elapsed - _awayFor - filmed;
    if (parcel.endedByItself || missing >= const Duration(seconds: 5)) {
      parcel.endedByItself = true;
      _noteEnd(parcel, filmed ?? _stopwatch.elapsed);
    }
    if (!playable) {
      unawaited(CrashReporting.recordNonFatal(
        Exception('recording_not_playable'),
        StackTrace.current,
        reason: 'size=$size ms=${_stopwatch.elapsedMilliseconds}',
      ));
    }
    if (leave) _pop();
    if (!_here) {
      _log('draft_retained');
      _reportKept(playable: playable);
    } else if (!playable) {
      // Say so while the parcel is still open on the table.
      _fail(CameraProblem(
        icon: Icons.broken_image_outlined,
        title: 'Record this parcel again',
        message: 'The camera did not finish the video, so it may not play. What there is of it is kept in Drafts.',
        retryLabel: 'Start again',
        onRetry: _nextParcel,
        onClose: _leave,
      ));
    } else if (parcel.endedByItself) {
      _fail(CameraProblem(
        icon: Icons.videocam_off_outlined,
        title: 'Recording ended early',
        message: 'The camera stopped by itself after ${RecPill.label(Duration(seconds: parcel.videoSeconds!))}. '
            'The video up to there is in Drafts.\n\nIs the whole parcel on it? If not, record it again.',
        retryLabel: 'Record again',
        onRetry: _nextParcel,
        otherLabel: 'Use this video',
        onOther: () => unawaited(_afterVideo()),
        onClose: _leave,
      ));
    } else {
      await _afterVideo();
    }
  }

  /// Writes down how long the video is, and who ended it.
  void _noteEnd(_Parcel parcel, Duration length) {
    parcel.videoStoppedAt = parcel.endedByItself ? parcel.videoStartedAt!.add(length) : DateTime.now();
    parcel.videoSeconds = length.inSeconds;
    _log('video_stop', extra: {
      'duration_sec': '${parcel.videoSeconds}',
      if (parcel.endedByItself) 'by': 'camera',
    });
  }

  /// Nothing could be saved and nothing found again: say so while the parcel
  /// is still open, and start over clean. The photos stay in Drafts.
  Future<void> _videoLost(Object error, StackTrace stack, String? path) async {
    final inCache = path != null && await File(path).exists();
    final empty = inCache && await fileSize(path) == 0;
    await CrashReporting.setCaptureContext(mode: widget.mode, phase: 'stop_failed');
    await CrashReporting.recordNonFatal(
      error,
      stack,
      reason: 'stop_recording_failed in_cache=$inCache ms=${_stopwatch.elapsedMilliseconds} path=$path',
    );
    // The activity log is the only diagnosis Sir can reach (Settings).
    _log('video_stop_failed', extra: {
      'temp_missing': '${!inCache}',
      'duration_sec': '${_stopwatch.elapsed.inSeconds}',
      'error': '$error',
    });
    if (!_here) return _reportLost();
    _fail(CameraProblem(
      icon: Icons.videocam_off_outlined,
      title: 'The video was not saved',
      message: empty
          ? 'The camera did not record anything. Record this parcel again.'
          : inCache
              ? 'It could not be copied to Drafts, the phone may be full. Make room and restart RF Logger: '
                  'it then looks for the video again. If you can, record this parcel once more.'
              : 'Android removed it before it could be saved, which happens when the phone is full. '
                  'Make room, then record this parcel again.',
      retryLabel: 'Start again',
      onRetry: _nextParcel,
      onClose: _leave,
    ));
  }

  // ─── After the video ───────────────────────────────────────────────────

  Future<void> _afterVideo() => _isPk ? _openLabelScan() : _askReason();

  /// RT only: QC reason, claim photos, label scan — in that order (Sir,
  /// 2026-10-16). Photos need no Order ID, and coming before the scan they are
  /// taken with the camera that is already open.
  Future<void> _askReason() async {
    _go(_Step.handover);
    final picked = await VerdictBottomSheet.show(context, leaveLabel: 'Keep in Drafts');
    if (!_here) return;
    if (picked == null) {
      await _keepInDrafts();
      return;
    }
    final verdict = picked.verdict;
    _parcel.verdict = verdict;
    _parcel.subReasons = picked.subReasons;
    // Reason and sub-reason ride on every line as qc= / qc_sub= (see [_log]);
    // this one adds the readable wording of both.
    _log('qc_verdict', extra: {
      'qc_label': verdict.label,
      if (verdict.logSubReasons(picked.subReasons).isNotEmpty)
        'qc_sub_label': picked.subReasons.map((r) => r.label).join(' + '),
    });
    if (verdict == QCVerdict.ok) {
      // The video is the record, there is nothing to claim.
      await _openLabelScan();
      return;
    }
    _parcel.claimTodo = [..._claimPhotos];
    if (_countdownSec > 0) {
      _startCountdown();
    } else {
      _go(_Step.ready);
    }
  }

  Future<void> _openLabelScan() async {
    _go(_Step.handover);
    await _closeCamera();
    // CRITICAL: the scanner wants the same camera Android is still closing.
    // Without this wait it froze right on opening.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await _untilInFront();
    if (!mounted || _left) return;
    final label = await Navigator.of(context).push<Map<String, String?>>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => BarcodeSavePopup(mode: widget.mode),
      ),
    );
    _scannerClosedAt = DateTime.now();
    if (!_here) return;
    if (label == null || label['orderId'] == null) {
      await _keepInDrafts();
      return;
    }
    _parcel.orderId = label['orderId'];
    _parcel.awb = label['awb'];
    _parcel.remarks = label['remarks'];
    await _save();
  }

  /// The operator stopped before the label: everything is in Drafts already.
  Future<void> _keepInDrafts() async {
    _log('draft_retained');
    _tell('Kept in Drafts. Finish it from Gallery.');
    _parcel = _Parcel();
    await _openCamera(ctx: 'after_cancel');
  }

  Future<void> _save() async {
    _go(_Step.saving);
    final parcel = _parcel; // leaving meanwhile does not stop the save
    try {
      await parcel.finishing;
      if (!await File(parcel.videoPath!).exists()) throw StateError('The video is no longer in Drafts.');
      final saved = await DraftSaveService.saveParcel(
        orderId: OrderIdFormat.clean(parcel.orderId!),
        awb: parcel.awb,
        mode: widget.mode,
        videoPath: parcel.videoPath!,
        photos: Map.of(parcel.photos),
        verdict: parcel.verdict,
        subReasons: parcel.subReasons,
        remarks: parcel.remarks,
        sessionStartedAt: parcel.startedAt!,
        videoStartedAt: parcel.videoStartedAt,
        videoStoppedAt: parcel.videoStoppedAt,
        videoDurationSeconds: parcel.videoSeconds,
        storage: _storage,
      );
      _log('shipment_saved', extra: {'path': saved.session.videoPath!});
      _report(saved.message, tone: saved.isComplete ? RfTone.success : RfTone.warning);
      if (_here) _nextParcel();
    } catch (e, st) {
      _log('shipment_save_failed', extra: {'error': '$e'});
      debugPrint('Save failed: $e\n$st');
      await CrashReporting.setCaptureContext(mode: widget.mode, orderId: parcel.orderId, phase: 'save_failed');
      await CrashReporting.recordNonFatal(e, st, reason: 'save_session');
      final gone = e is StateError; // nothing left to save
      final blocked = e is FileSystemException && !await _filesAllowed();
      final reason = switch (e) {
        StateError(:final message) => message,
        _ when blocked => 'RF Logger may not use the storage. Turn on "All files access" for it in the phone settings.',
        FileSystemException() => 'The files could not be moved. The phone may be full.',
        _ => 'Something went wrong while saving.',
      };
      if (!_here) {
        _report(gone ? 'Not saved: $reason' : 'Not saved: $reason Finish it from Gallery > Drafts.', tone: RfTone.error);
        return;
      }
      _fail(CameraProblem(
        icon: Icons.error_outline_rounded,
        title: 'This parcel was not saved',
        message: gone
            ? '$reason\n\nIf you can, record this parcel again.'
            : '$reason\n\nWhat was recorded stays in Drafts. You can also finish it later from Gallery.',
        openSettings: blocked ? PermissionService.openStorageSettings : null,
        retryLabel: gone ? 'Next parcel' : 'Try again',
        onRetry: gone
            ? _nextParcel
            : () {
                if (_step == _Step.problem) unawaited(_save());
              },
        otherLabel: gone ? null : 'Next parcel',
        onOther: gone ? null : _nextParcel,
        onClose: _leave,
      ));
    }
  }

  void _nextParcel() {
    _parcel = _Parcel();
    _log('capture_reset');
    unawaited(_openCamera(ctx: 'after_save'));
  }

  // ─── Leaving ───────────────────────────────────────────────────────────

  void _pop() {
    if (_here) Navigator.of(context).pop();
  }

  void _onPopped() {
    _left = true;
    final parcel = _parcel;
    final busy = _recorderBusy || _step == _Step.stopping || _step == _Step.saving; // these report later
    if (!busy && (parcel.videoPath != null || parcel.photos.isNotEmpty || parcel.replaced.isNotEmpty)) {
      unawaited(parcel.finishing.then((_) => _log('draft_retained')));
    }
    _letGoOfCamera();
    if (mounted) setState(() {});
  }

  /// Back and X. Asks only when something would be cut short; nothing that was
  /// recorded is ever thrown away.
  Future<void> _leave() async {
    if (!_here || _askingToLeave != null) return;
    final (title, message, stay, go) = switch (_step) {
      // Goes on by itself in a moment; the veil offers a way out if not.
      _Step.stopping || _Step.saving || _Step.handover => (null, '', '', ''),
      _Step.starting || _Step.recording => (
          'Stop recording?',
          'The video so far is kept in Drafts.',
          'Keep recording',
          'Stop and leave',
        ),
      _ when _inClaim => (
          'Leave the claim photos?',
          'The video and the photos taken so far stay in Drafts. You can finish this return from Gallery.',
          'Stay',
          'Leave',
        ),
      _ when _step != _Step.problem && _parcel.photos.isNotEmpty => (
          'Leave this parcel?',
          'It has no video yet. The photos stay in Drafts.',
          'Stay',
          'Leave',
        ),
      _ => ('', '', '', ''),
    };
    if (title == null) return;
    if (title.isEmpty) return _pop();

    final asking = _askingToLeave = Completer<void>();
    _countdownTimer?.cancel();
    final leave = await showRfConfirm(context, title: title, message: message, cancelLabel: stay, confirmLabel: go);
    if (leave && _here) {
      // Things may have moved on while the question was on screen.
      if (_step == _Step.recording) {
        _askingToLeave = null;
        unawaited(_stopRecording(leave: true));
      } else if (_step != _Step.stopping && _step != _Step.handover) {
        _pop();
      }
    }
    _askingToLeave = null;
    asking.complete();
    if (_here && _step == _Step.countdown) _startCountdown();
  }

  // ─── UI ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) => didPop ? _onPopped() : unawaited(_leave()),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(child: _buildBody()),
      ),
    );
  }

  /// Room for header and hint above, and for zoom, shutter and its label below.
  static const _controls = EdgeInsets.only(top: 112, bottom: 184);

  Widget _buildBody() {
    if (_left) return const SizedBox.expand(); // sliding out, without a camera
    final problem = _problem;
    if (_step == _Step.problem && problem != null) return problem;
    final cam = _camera;
    final slow = _slow ? _pop : null;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (cam != null)
          CapturePreview(
            camera: cam,
            frame: _isCropped ? _frame : null,
            controls: _controls,
            zoom: _zoom,
            onZoom: _zoomTo,
          ),
        // Dims for as long as the photo takes: hold still.
        if (_step == _Step.shooting) const IgnorePointer(child: ColoredBox(color: RfColors.dim)),
        switch (_step) {
          _Step.opening when PhoneCamera.isPuttingAway => const CameraVeil('Saving the last video…', strength: 1),
          _Step.opening => const CameraVeil('Starting camera…', strength: 1),
          _Step.stopping => CameraVeil('Saving video…', onLeave: slow),
          _Step.saving => CameraVeil('Saving parcel…', strength: 1, onLeave: slow),
          _Step.handover when cam == null => CameraVeil(
              _isPk ? 'Packing video saved.\nOpening the label scan…' : 'Return video saved.\nOpening the label scan…',
              icon: Icons.check_circle_outline_rounded,
              strength: 1,
            ),
          _Step.countdown when _skipArmed == null => Padding(
              padding: _controls,
              child: Center(child: CountdownNumber(_secondsLeft)),
            ),
          _ => const SizedBox.shrink(),
        },
        if (_step != _Step.stopping && _step != _Step.saving && _step != _Step.handover) _buildControls(),
      ],
    );
  }

  /// Header and hint at the top; zoom, shutter and the two side buttons at the
  /// bottom. Each kind of thing always sits in the same place.
  Widget _buildControls() {
    final hint = _hint;
    final open = _step != _Step.opening;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Column(children: [
        const SizedBox(height: 4),
        _buildHeader(),
        const SizedBox(height: 4),
        if (open)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: CameraHint(step: hint.step, text: hint.text, accent: _accent, alert: _skipArmed != null),
          ),
        const Spacer(),
        if (open) ...[
          CameraZoomStrip(levels: _zoomLevels, zoom: _zoom, max: _maxZoom, onChanged: _chooseZoom),
          const SizedBox(height: 10),
          _buildShutterRow(),
          SizedBox(height: 34, child: _step == _Step.recording && _canStop ? const _StopLabel() : null),
        ],
      ]),
    );
  }

  Widget _buildHeader() {
    return SizedBox(
      height: 48,
      child: Row(children: [
        RfIconButton(icon: Icons.close_rounded, tooltip: 'Close', size: 48, onCamera: true, onPressed: _leave),
        const SizedBox(width: 8),
        _isPk ? const RfTag.pk(solid: true) : const RfTag.rt(solid: true),
        const SizedBox(width: 8),
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_step != _Step.opening) _buildFrameControl(),
                if (_step == _Step.recording) ...[
                  const SizedBox(width: 6),
                  RecPill(stopwatch: _stopwatch, withSound: _withSound),
                ],
              ]),
            ),
          ),
        ),
      ]),
    );
  }

  static const _frames = [
    (label: '3:4', ratio: CameraSettingsService.aspect34),
    (label: '1:1', ratio: CameraSettingsService.aspect11),
    (label: '16:9', ratio: CameraSettingsService.aspectFull),
  ];

  /// Photo frame. Locked while recording, and shown so: when it disappeared
  /// instead, it looked broken.
  Widget _buildFrameControl() {
    final canChange = _step == _Step.ready || _step == _Step.countdown;
    if (_choosingFrame && canChange) {
      return CameraOptionStrip(options: [
        for (final f in _frames)
          (
            label: f.label,
            name: 'Photo frame ${f.label}',
            active: (f.ratio - _frame).abs() < 0.001,
            onTap: () => _chooseFrame(f.ratio),
          ),
      ]);
    }
    final label = _frames.firstWhere((f) => (f.ratio - _frame).abs() < 0.001, orElse: () => _frames.last).label;
    return CameraPillButton(
      icon: canChange ? Icons.crop_free_rounded : Icons.lock_outline_rounded,
      label: label,
      semanticLabel: 'Photo frame $label',
      dimmed: !canChange,
      onTap: canChange ? () => setState(() => _choosingFrame = true) : null,
    );
  }

  /// Right of the shutter: the other thing to do instead of the next photo, or
  /// the microphone.
  Widget _buildSideButton() {
    final next = _nextPhoto;
    final name = next == null ? '' : DraftSaveService.labelForSide(next);
    if (_parcel.replaced.containsKey(next)) {
      return CameraPillButton(
        icon: Icons.undo_rounded,
        label: 'Keep old',
        semanticLabel: 'Keep the photo from before: $name',
        onTap: _keepOld,
      );
    }
    if (_inClaim) {
      return CameraPillButton(
        icon: Icons.skip_next_rounded,
        label: _skipArmed == null ? 'Skip' : 'Skip it',
        semanticLabel: 'Skip: $name',
        on: _skipArmed != null,
        onTap: _skip,
      );
    }
    return CameraPillButton(
      icon: _withSound ? Icons.mic_rounded : Icons.mic_off_rounded,
      label: _withSound ? 'Mic on' : 'Mic off',
      on: _withSound,
      onTap: _step == _Step.ready ? _toggleMic : null,
    );
  }

  Widget _buildShutterRow() {
    final waiting = _step == _Step.ready || _step == _Step.countdown;
    final recording = _step == _Step.recording;
    final next = _nextPhoto;
    final last = _parcel.photos.entries.lastOrNull;
    return ShutterRow(
      left: waiting && last != null
          ? RetakePill(path: last.value, name: DraftSaveService.labelForSide(last.key), onTap: _retake)
          : null,
      shutter: RfShutterButton(
        look: recording ? ShutterLook.stop : (next == null ? ShutterLook.video : ShutterLook.photo),
        label: recording
            ? 'Stop recording'
            : next == null
                ? 'Start recording'
                : 'Take photo: ${DraftSaveService.labelForSide(next)}',
        busy: _step == _Step.shooting || _step == _Step.starting || (recording && !_canStop),
        onTap: _onShutter,
      ),
      right: waiting ? _buildSideButton() : null,
    );
  }

  /// What the operator has to do now.
  ({String? step, String text}) get _hint {
    final next = _nextPhoto;
    if (_step == _Step.recording) {
      return (step: null, text: _isPk ? 'Pack the parcel, then tap stop' : 'Open and check the return, then tap stop');
    }
    if (_inClaim) {
      if (next == null) return (step: null, text: 'All photos taken');
      final name = DraftSaveService.labelForSide(next);
      if (_skipArmed != null) return (step: null, text: 'Tap Skip again to leave out: ${name.toLowerCase()}');
      return (
        step: '${_claimPhotos.length - _parcel.claimTodo!.length + 1} of ${_claimPhotos.length}',
        text: next == PhotoSide.serial ? '$name (optional)' : name,
      );
    }
    if (!_isPk) return (step: null, text: 'Tap to record the return');
    if (next == null) return (step: '3 of 3', text: 'Tap to record the packing');
    return (step: '${_pkPhotos.indexOf(next) + 1} of 3', text: '${DraftSaveService.labelForSide(next)} photo');
  }
}

/// Under the red square while recording.
class _StopLabel extends StatelessWidget {
  const _StopLabel();

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: Center(
          child: Text(
            'Tap to stop',
            style: RfType.label.copyWith(
              color: Colors.white,
              shadows: const [Shadow(color: Colors.black87, blurRadius: 4, offset: Offset(0, 1))],
            ),
          ),
        ),
      );
}

/// Everything known about the parcel being recorded. A new one is made for the
/// next parcel, so nothing — a photo above all — can be carried over.
class _Parcel {
  /// In the name of every draft file of this parcel, see [FileNamingService].
  final String tag = FileNamingService.newParcelTag();

  /// Photos taken, as draft paths, in the order they were taken.
  final Map<PhotoSide, String> photos = {};

  /// Photos being taken again: kept until the new one is there.
  final Map<PhotoSide, String> replaced = {};

  /// Sides whose photo failed once / twice.
  final Set<PhotoSide> failedOnce = {};
  final Set<PhotoSide> givenUp = {};

  /// Claim photos still to take; null outside the claim photos.
  List<PhotoSide>? claimTodo;

  /// Photos still being cut to the frame.
  Future<void> finishing = Future.value();

  String? orderId;
  String? awb;
  String? remarks;
  QCVerdict? verdict;
  List<QCSubReason> subReasons = const [];
  String? videoPath;

  /// First photo, or start of the video.
  DateTime? startedAt;
  DateTime? videoStartedAt;
  DateTime? videoStoppedAt;
  int? videoSeconds;

  /// The camera ended the video, not the operator.
  bool endedByItself = false;
}
