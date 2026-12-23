// The plugin's own fields are read here on purpose, see [PhoneCamera].
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
// Comes with `camera`, in the version pinned in pubspec.yaml. Listing it there
// as a dependency would change the lock file, which an OTA patch may not do.
// ignore: depend_on_referenced_packages
import 'package:camera_android_camerax/camera_android_camerax.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:camera_android_camerax/src/camerax_library.dart'
    show CameraState, CameraStateType, VideoRecordEventFinalize;
// ignore: depend_on_referenced_packages
import 'package:camera_platform_interface/camera_platform_interface.dart' show CameraErrorEvent, CameraPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../models/capture_session.dart';
import '../utils/safe_file.dart';
import 'activity_log_service.dart';
import 'local_storage_service.dart';

/// A camera that is ready to use.
typedef OpenCamera = ({
  CameraController controller,

  /// Off although it was asked for when the microphone is not allowed.
  bool withSound,
  double minZoom,
  double maxZoom,
});

/// The phone's camera, handed from one screen to the next without losing a
/// video.
///
/// camera_android_camerax (0.6.30) keeps ONE recording and ONE set of camera
/// objects for the whole app, outside every [CameraController]. When a screen
/// goes away without stopping its recording, the next start silently records
/// nothing, and the next stop never comes back — or hands over the PREVIOUS
/// parcel's file. Three packing videos were lost that way on 2026-10-21. So:
///
///  - [open] waits until the screen before has let go of the camera, and
///    replaces a plugin that is stuck in an old recording;
///  - [startVideo] makes sure a new file was really begun;
///  - [stopVideo] stops waiting after [stopTimeout] and falls back on that file;
///  - [putAway] when a screen closes while it is recording.
class PhoneCamera {
  PhoneCamera._();

  /// Longest wait for a recording to begin.
  static const startTimeout = Duration(seconds: 8);

  /// Longest wait for it to end. Generous: this is when the camera writes the
  /// index of a long video.
  static const stopTimeout = Duration(seconds: 20);

  /// Android closes a camera in the background after `dispose()`. Opened too
  /// early, the next one gets an old camera list, an error or a black picture.
  static const _settleTime = Duration(milliseconds: 300);

  /// Longest wait for a camera that was refused, usually because another app
  /// has it. That app may be about to let go of it.
  static const _busyTimeout = Duration(seconds: 4);

  /// Longest wait for one that is on its way: on a slow phone the first start
  /// of the day takes seconds.
  static const _startTimeout = Duration(seconds: 10);

  /// Longest wait for a camera to close. It takes well under a second; one that
  /// hangs must not keep a parcel from being filed.
  static const _closeTimeout = Duration(seconds: 8);

  static Future<void>? _held;
  static bool _puttingAway = false;
  static (CameraController, Future<XFile?>)? _stopping;
  static StreamSubscription<CameraErrorEvent>? _errors;

  /// The recording of a screen that was closed is still being saved.
  static bool get isPuttingAway => _puttingAway;

  /// Forgets a camera of an earlier test that never finished.
  @visibleForTesting
  static void reset() {
    _held = null;
    _stopping = null;
    _puttingAway = false;
  }

  static AndroidCameraCameraX? get _plugin {
    final platform = CameraPlatform.instance;
    return platform is AndroidCameraCameraX ? platform : null;
  }

  // ─── Open and close ────────────────────────────────────────────────────

  /// Opens the back camera, upright. Throws a [CameraException].
  ///
  /// [settle] is for a camera that needs longer to come free than another
  /// screen of ours: the label scanner's.
  static Future<OpenCamera> open({
    required ResolutionPreset resolution,
    int? fps,
    bool sound = false,
    Duration settle = _settleTime,
  }) async {
    await _comeFree(settle);
    final opening = _open(resolution, fps, sound);
    _hold(opening);
    return opening;
  }

  static Future<OpenCamera> _open(ResolutionPreset resolution, int? fps, bool sound) async {
    final cameras = await availableCameras();
    if (cameras.isEmpty) throw CameraException('noCamera', 'This phone reports no camera.');
    final back = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    final controller = CameraController(back, resolution, enableAudio: sound, fps: fps);
    try {
      await controller.initialize();
      _reportErrors(controller);
      // Pin the camera's capture orientation to portraitUp. This guarantees
      // recorded video files get the correct rotation flag + portrait
      // dimensions in their MP4 header.
      try {
        await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);
      } catch (e) {
        debugPrint('lockCaptureOrientation skipped (non-fatal): $e');
      }
      // The plugin remembers the flash for the whole app: "auto" chosen for one
      // photo in the Gallery would flash at every label from then on.
      try {
        await controller.setFlashMode(FlashMode.off);
      } catch (e) {
        debugPrint('Flash not switched off (non-fatal): $e');
      }
      final minZoom = await controller.getMinZoomLevel();
      final maxZoom = await controller.getMaxZoomLevel();
      await _untilRunning();
      return (
        controller: controller,
        withSound: sound,
        minZoom: minZoom,
        maxZoom: maxZoom < minZoom ? minZoom : maxZoom,
      );
    } catch (e) {
      await _dispose(controller);
      // The microphone is not allowed: a video without sound beats none.
      if (sound && e is CameraException && e.code.startsWith('AudioAccess')) {
        return _open(resolution, fps, false);
      }
      rethrow;
    }
  }

  /// Lets go of the camera. Never throws, and the next [open] waits for it: a
  /// `dispose()` that comes late switches off the camera of the NEXT screen.
  static Future<void> close(CameraController controller) {
    final closing = _dispose(controller);
    _hold(closing);
    return closing.timeout(_closeTimeout, onTimeout: () {
      unawaited(ActivityLogService.log(event: 'camera_dispose_failed', extra: {'error': 'timeout'}));
    });
  }

  /// False when the camera delivers no pictures: another app has it, or Android
  /// took it away and it did not come back. True when that cannot be told.
  static Future<bool> isRunning() async => _delivers(await _state());

  static Future<CameraState?> _state() async {
    try {
      return await _plugin?.liveCameraState?.getValue().timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  static bool _delivers(CameraState? state) =>
      state == null || state.type == CameraStateType.open || state.type == CameraStateType.unknown;

  /// A camera that another app has opens without an error and stays black, and
  /// so does everything recorded with it. Throws when it does not come free in
  /// a moment. In the background it is closed anyway, and comes back by itself.
  static Future<void> _untilRunning() async {
    const step = Duration(milliseconds: 100);
    for (var waited = Duration.zero;; waited += step) {
      final state = await _state();
      if (_delivers(state)) return;
      final app = WidgetsBinding.instance.lifecycleState;
      if (app != null && app != AppLifecycleState.resumed && app != AppLifecycleState.inactive) return;
      final onItsWay = state!.type == CameraStateType.opening && state.error == null;
      if (waited >= (onItsWay ? _startTimeout : _busyTimeout)) {
        throw CameraException('cameraBusy', 'The camera delivers no pictures.');
      }
      await Future<void>.delayed(step);
    }
  }

  /// What the camera complains about while it is open ("in use by another
  /// app"): often the only trace a black picture leaves. Only written down —
  /// CameraX recovers from most of it by itself.
  static void _reportErrors(CameraController controller) {
    unawaited(_errors?.cancel());
    _errors = CameraPlatform.instance
        .onCameraError(controller.cameraId)
        .distinct((a, b) => a.description == b.description)
        .listen((e) => unawaited(ActivityLogService.log(event: 'camera_error', extra: {'error': e.description})));
  }

  static Future<void> _dispose(CameraController controller) async {
    unawaited(_errors?.cancel());
    try {
      await controller.dispose();
    } catch (e) {
      // CameraX may already have released the preview surface.
      debugPrint('Camera dispose failed (non-fatal): $e');
      unawaited(ActivityLogService.log(event: 'camera_dispose_failed', extra: {'error': '$e'}));
    }
  }

  /// For the camera of the label scanner, which is another plugin's: the next
  /// [open] waits until [closing] is over.
  static Future<void> hold(Future<void> closing) {
    _hold(closing);
    return closing;
  }

  /// Done once every camera of ours is closed.
  static Future<void> get untilFree async => _held;

  /// The camera is not free before [work] is done, however it ends.
  static void _hold(Future<Object?> work) {
    final before = _held;
    late final Future<void> all;
    Future<void> waitForBoth() async {
      try {
        await work;
      } catch (_) {/* whoever asked for it hears about it */}
      await before;
      if (identical(_held, all)) _held = null;
    }

    _held = all = waitForBoth();
  }

  static Future<void> _comeFree(Duration settle) async {
    while (true) {
      do {
        for (var busy = _held; busy != null; busy = _held) {
          await busy.timeout(stopTimeout * 2, onTimeout: () => _held = null);
        }
        await Future<void>.delayed(settle);
      } while (_held != null);

      final stuck = _plugin?.recording;
      if (stuck == null) return;
      // Held as well: a screen opened meanwhile must not get past this. Then
      // round again, for whoever is first in line.
      final replacing = _replacePlugin(stuck.close);
      _hold(replacing);
      await replacing;
    }
  }

  static Future<void> _replacePlugin(Future<void> Function() endOldRecording) async {
    // Let the old file end first: its "finished" event arriving in the middle
    // of the next recording would be taken for the end of that one.
    final ended = videoEnds.first..ignore();
    try {
      await endOldRecording().timeout(const Duration(seconds: 2));
      await ended.timeout(const Duration(seconds: 3));
    } catch (_) {/* it had ended before, or is out of reach */}
    // Clearing its `recording` field is not enough: a start or stop that never
    // came back still waits in its event queue and would take the next event.
    AndroidCameraCameraX.registerWith();
    debugPrint('Camera plugin replaced: it was stuck in an old recording');
    unawaited(ActivityLogService.log(event: 'camera_plugin_healed'));
  }

  // ─── Video ─────────────────────────────────────────────────────────────

  /// One event whenever a recording has ended: on a stop, but also when the
  /// camera gives up by itself, because it cannot write any more.
  static Stream<void> get videoEnds => AndroidCameraCameraX.videoRecordingEventStreamController.stream
      .where((e) => e is VideoRecordEventFinalize);

  /// Begins to record and returns the file being written (null when the
  /// platform does not tell). Throws when no new recording came about.
  static Future<String?> startVideo(CameraController controller) async {
    await _untilRunning();
    final plugin = _plugin;
    final before = plugin?.videoOutputPath;
    final starting = controller.startVideoRecording();
    try {
      await starting.timeout(startTimeout);
    } on TimeoutException {
      // Should it begin after all, nobody is there to stop it.
      unawaited(starting.then((_) async => plugin?.recording?.close()).catchError((_) {}));
      throw CameraException('startTimeout', 'The camera did not start recording.');
    }
    final path = plugin?.videoOutputPath;
    if (plugin != null && (path == null || path == before)) {
      throw CameraException('notStarted', 'The camera did not start recording.');
    }
    return path;
  }

  /// Ends the recording and returns its video, or null when there is none.
  /// [path] is what [startVideo] returned for this recording, [mode] is for
  /// the activity log. Asking twice gives the same answer: the plugin can only
  /// be asked once.
  static Future<XFile?> stopVideo(CameraController controller, {String? path, CaptureMode? mode}) {
    final running = _stopping;
    if (running != null && identical(running.$1, controller)) return running.$2;
    final ending = _stopVideo(controller, path, mode).whenComplete(() {
      if (identical(_stopping?.$1, controller)) _stopping = null;
    });
    _stopping = (controller, ending);
    return ending;
  }

  static Future<XFile?> _stopVideo(CameraController controller, String? path, CaptureMode? mode) async {
    try {
      final file = await controller.stopVideoRecording().timeout(stopTimeout);
      return path == null || file.path == path ? file : XFile(path);
    } on TimeoutException {
      unawaited(ActivityLogService.log(event: 'video_stop_timeout', mode: mode));
      return path != null && await File(path).exists() ? XFile(path) : null;
    }
  }

  /// Waits until the camera has finished writing [path]. False when it has not
  /// touched the file for 3 seconds, or is still at it after 15.
  static Future<bool> isFinished(String path) async {
    const step = Duration(milliseconds: 200);
    var size = -1;
    var still = Duration.zero;
    for (var waited = Duration.zero; waited < const Duration(seconds: 15); waited += step) {
      if (await isPlayableVideo(path)) return true;
      if (still >= const Duration(seconds: 3)) return false;
      final before = size;
      size = await fileSize(path);
      still = size == before ? still + step : Duration.zero;
      await Future<void>.delayed(step);
    }
    return false;
  }

  /// For a screen that goes away while [controller] is recording: ends the
  /// recording in the background, keeps the video in Drafts and lets go of the
  /// camera. [starting] is the [startVideo] call still under way.
  ///
  /// Also makes the [LocalStorageService.recordingEnded] call for it.
  /// [onDone] is told where the video is now, or null when it is lost.
  static void putAway(
    CameraController controller, {
    required CaptureMode mode,
    required String tag,
    required DateTime startedAt,
    Future<String?>? starting,
    String? path,
    void Function(String? draft)? onDone,
  }) {
    Future<void> work() async {
      String? draft;
      try {
        draft = await _putAway(controller, mode, tag, startedAt, starting, path);
      } finally {
        _puttingAway = false;
        LocalStorageService.recordingEnded();
        onDone?.call(draft);
      }
    }

    _puttingAway = true;
    _hold(work());
  }

  static Future<String?> _putAway(
    CameraController controller,
    CaptureMode mode,
    String tag,
    DateTime startedAt,
    Future<String?>? starting,
    String? path,
  ) async {
    final storage = LocalStorageService();
    String? draft;
    Object? error;
    try {
      final written = starting == null ? path : await starting;
      final video = await stopVideo(controller, path: written, mode: mode);
      final finished = video != null && await isFinished(video.path);
      // Before the copying, which can take long: the next screen may have the
      // camera open by the time that is over.
      await close(controller);
      if (video != null) draft = await storage.saveDraftVideo(video, mode, tag: tag, finished: finished);
    } catch (e) {
      debugPrint('Putting the recording away failed: $e');
      error = e;
      await close(controller);
    }
    draft ??= await storage.salvageOrphanRecording(mode, notBefore: startedAt, tag: tag);
    unawaited(ActivityLogService.log(
      event: 'video_abandoned',
      mode: mode,
      extra: {
        'kept': '${draft != null}',
        if (draft != null) 'draft': baseName(draft),
        if (error != null) 'error': '$error',
      },
    ));
    return draft;
  }
}
