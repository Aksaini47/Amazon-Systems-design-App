// Stand-ins for the phone hardware, so the real screens can be driven in a
// widget test: a camera that behaves like the CameraX plugin the app ships with
// (one shared native recording for the whole process, a start that silently does
// nothing while an older recording is still open), a label scanner, a video
// player and the app's own method channels.
//
// ignore_for_file: depend_on_referenced_packages, invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:io';
import 'dart:math' show Point;

import 'package:camera_android_camerax/camera_android_camerax.dart';
import 'package:camera_android_camerax/src/camerax_library.dart'
    show
        CameraState,
        CameraStateErrorCode,
        CameraStateStateError,
        CameraStateType,
        LiveData,
        Recording,
        VideoRecordEventFinalize;
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:mobile_scanner/src/mobile_scanner_view_attributes.dart';
import 'package:mobile_scanner/src/objects/start_options.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:repairfully_camera/services/analytics_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/services/phone_camera.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

/// Everything a screen test needs, wired to one throw-away folder.
class FakePhone {
  FakePhone._(this.root)
      : cache = Directory('${root.path}/cache')..createSync(recursive: true),
        docs = Directory('${root.path}/docs')..createSync(recursive: true),
        storage = Directory('${root.path}/RepairFully')..createSync(recursive: true);

  final Directory root;
  final Directory cache;
  final Directory docs;
  final Directory storage;

  late final FakeCameraPlatform camera = FakeCameraPlatform(cache);
  late final FakeScannerPlatform scanner = FakeScannerPlatform();
  late final FakeVideoPlayerPlatform player = FakeVideoPlayerPlatform();
  final FakeWakelock wakelock = FakeWakelock();

  /// Every call the app made on its own method channels, as `channel.method`.
  final List<String> calls = [];

  bool cameraAllowed = true;

  /// "All files access". Looked at only after [android14].
  bool filesAllowed = true;
  bool dndGranted = true;
  int dndFilter = 1;
  int freeBytes = 40 * 1024 * 1024 * 1024;

  /// Android takes this long to list a new file.
  Duration scanDelay = Duration.zero;

  /// What arrived in the cloud tracker since [connectTracker].
  final List<Map<String, Object?>> tracked = [];

  /// Switches the cloud tracker on. [arrival]: how long an entry is on its way,
  /// or an error when the server refuses it.
  void connectTracker([Future<void> Function()? arrival]) {
    AnalyticsService.testServer = (entry) async {
      await arrival?.call();
      tracked.add(entry);
    };
  }

  /// The tracker's entries of one [event].
  List<Map<String, Object?>> trackedAs(String event) => [
        for (final e in tracked)
          if (e['event'] == event) e,
      ];

  Directory get orders => Directory('${storage.path}/orders');
  Directory get drafts => Directory('${storage.path}/drafts');

  /// Installs every fake. Call inside a test (or setUp); undone by tearDown.
  static FakePhone install({Map<String, Object> prefs = const {}}) {
    // Forward slashes, as on the phone.
    final root = Directory.systemTemp.createTempSync('rf_phone_').path.replaceAll(r'\', '/');
    final phone = FakePhone._(Directory(root));
    SharedPreferences.setMockInitialValues({
      'storage_path': phone.storage.path,
      'sound': false,
      ...prefs,
    });
    LocalStorageService.reset();
    CameraPlatform.instance = phone.camera;
    PhoneCamera.reset();
    MobileScannerPlatform.instance = phone.scanner;
    VideoPlayerPlatform.instance = phone.player;
    wakelockPlusPlatformInstance = phone.wakelock;
    PathProviderPlatform.instance = _FakePathProvider(phone);
    phone._mockChannels();
    addTearDown(() {
      AnalyticsService.testServer = null;
      phone._unmockChannels();
      try {
        phone.root.deleteSync(recursive: true);
      } catch (_) {}
    });
    return phone;
  }

  static const _channels = [
    'com.repairfully.camera/media_scanner',
    'com.repairfully.camera/dnd',
    'com.repairfully.camera/storage',
    'com.repairfully.camera/device_id',
    'dev.fluttercommunity.plus/package_info',
    'native_camera_sound',
    'flutter.baseflow.com/permissions/methods',
  ];

  void _mockChannels() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in _channels) {
      m.setMockMethodCallHandler(MethodChannel(name), (call) async {
        calls.add('$name.${call.method}');
        switch (call.method) {
          case 'isPermissionGranted':
            return dndGranted;
          case 'getFilter':
            return dndFilter;
          case 'setFilter':
            dndFilter = (call.arguments as Map)['level'] as int;
            return true;
          case 'openSettings':
            return true;
          case 'freeBytes':
            return freeBytes;
          case 'getAndroidId':
            return 'fake-phone';
          case 'scanFile':
            if (scanDelay > Duration.zero) await Future<void>.delayed(scanDelay);
            return true;
          case 'getAll':
            return {
              'appName': 'RF Logger',
              'packageName': 'com.repairfully.camera',
              'version': '2.1.0',
              'buildNumber': '14',
              'buildSignature': '',
              'installerStore': null,
            };
          case 'deleteFile':
            final path = (call.arguments as Map)['path'] as String?;
            if (path != null && File(path).existsSync()) File(path).deleteSync();
            return true;
          case 'checkPermissionStatus':
            return switch (call.arguments) {
              1 when !cameraAllowed => 0, // Permission.camera
              22 when !filesAllowed => 0, // Permission.manageExternalStorage
              _ => 1,
            };
          case 'openAppSettings':
            return true;
          case 'requestPermissions':
            return {for (final p in call.arguments as List) p: 1};
        }
        return null;
      });
    }
  }

  void _unmockChannels() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in _channels) {
      m.setMockMethodCallHandler(MethodChannel(name), null);
    }
  }

  /// For tests of fields and buttons only: every camera fails right away, and
  /// there is nothing else either.
  static void withoutCamera() {
    PhoneCamera.reset();
    CameraPlatform.instance = _NoCamera();
  }

  /// Without this the app cannot find out which Android it runs on.
  static void android14() {
    const channel = MethodChannel('dev.fluttercommunity.plus/device_info');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (call) async => {
              'version': {'sdkInt': 34, 'release': '14', 'codename': 'REL', 'incremental': '1'},
              for (final name in const [
                'board', 'bootloader', 'brand', 'device', 'display', 'fingerprint', 'hardware', 'host', 'id',
                'manufacturer', 'model', 'product', 'tags', 'type', 'serialNumber', //
              ])
                name: name,
              'isPhysicalDevice': true,
              'isLowRamDevice': false,
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  /// A hardware volume press: 1 = up, 2 = down.
  static Future<void> pressVolume(int button) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'volume_channel',
      const StandardMethodCodec().encodeMethodCall(MethodCall('volume_button_pressed', button)),
      (_) {},
    );
  }
}

/// Lets real file work and the test's fake clock both move on. File reads and
/// writes only finish inside `runAsync`; the app's own delays only pass inside
/// `pump` - so the two are taken in turns.
extension PhonePump on WidgetTester {
  Future<void> run([Duration total = const Duration(seconds: 1)]) async {
    const step = Duration(milliseconds: 100);
    for (var t = Duration.zero; t < total; t += step) {
      await runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
      await pump(step);
    }
  }

  /// Until [finder] finds something, see [waitUntil].
  Future<void> waitFor(Finder finder) => waitUntil(() => finder.evaluate().isNotEmpty);

  /// Until [done], for 10 s at most: how long the app's file work takes is up
  /// to the PC.
  Future<void> waitUntil(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 10)) {
      await run(const Duration(milliseconds: 100));
      if (waited.elapsedMilliseconds > 500) {
        await runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      }
    }
  }

  /// Until the screen is no longer busy (a spinner says so). How long real file
  /// work takes is not fixed, and it is long on a busy PC. Not for a camera
  /// that was told to hang.
  Future<void> settle(FakePhone phone) async {
    final waited = Stopwatch()..start();
    while (find.byType(CircularProgressIndicator).evaluate().isNotEmpty &&
        !phone.camera.hangPhoto &&
        !phone.camera.hangStop &&
        waited.elapsed < const Duration(seconds: 10)) {
      await runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await pump(const Duration(milliseconds: 10));
    }
  }

  /// Screen locked, or another app opened. Undo it with [toFront], also for
  /// the next test.
  void toBackground() => [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ].forEach(binding.handleAppLifecycleStateChanged);

  void toFront() => [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ].forEach(binding.handleAppLifecycleStateChanged);
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.phone);
  final FakePhone phone;

  @override
  Future<String?> getTemporaryPath() async => phone.cache.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => phone.docs.path;
  @override
  Future<String?> getApplicationSupportPath() async => phone.docs.path;
  @override
  Future<String?> getApplicationCachePath() async => phone.cache.path;
  @override
  Future<String?> getExternalStoragePath() async => phone.storage.path;
}

class _NoCamera extends CameraPlatform {
  @override
  Future<List<CameraDescription>> availableCameras() async => const [];
}

/// Mirrors camera_android_camerax 0.6.30 where it matters to the app: the
/// recording belongs to the PLUGIN, not to a controller. Disposing the
/// controller does not end it, a start while one is open returns at once and
/// records nothing, and a stop then never comes back.
class FakeCameraPlatform extends CameraPlatform implements AndroidCameraCameraX {
  FakeCameraPlatform(this.cache);

  /// Known to the app as soon as the recording has begun, as on the phone.
  @override
  String? videoOutputPath;

  /// A plugin stuck in an old recording is replaced by the real one, which can
  /// do nothing here: see phone_camera_test.dart for that.
  @override
  Recording? get recording => null;

  /// The camera delivers pictures; off when another app has it.
  bool running = true;

  /// With [running] off: nobody else has it, it only takes its time.
  bool starting = false;
  @override
  LiveData<CameraState>? get liveCameraState => _LiveState(this);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final Directory cache;
  final _events = StreamController<CameraEvent>.broadcast(sync: true);

  int _nextId = 1;
  int _file = 0;

  /// What the app asked for, in order: `create:1`, `start`, `stop`, `photo`...
  final List<String> log = [];

  /// Cameras created and not disposed yet.
  final Set<int> open = {};

  String? _recordingPath;
  int? _recordingCamera;
  bool _poisoned = false;

  bool get isRecording => _recordingPath != null;
  String? get recordingPath => _recordingPath;

  /// The next N photos fail.
  int failPhotos = 0;

  /// Photos take this long to come back.
  Duration photoDelay = Duration.zero;

  /// Photos never come back.
  bool hangPhoto = false;

  /// Every stop hangs, the way a poisoned plugin does.
  bool hangStop = false;

  /// The phone takes this long to let go of a camera.
  Duration disposeDelay = Duration.zero;

  /// The phone takes this long to open a camera.
  Duration initDelay = Duration.zero;

  /// initialize() throws this once.
  Object? failInitOnce;

  int videoBytes = 60000;

  /// What CameraX sends when a recording is over, also when it gave up writing.
  static void endRecording() => AndroidCameraCameraX.videoRecordingEventStreamController.add(_Finalized());

  /// The picture behind the controls.
  Widget Function() scene = () => const DeskScene();

  @override
  Future<List<CameraDescription>> availableCameras() async => const [
        CameraDescription(name: '0', lensDirection: CameraLensDirection.back, sensorOrientation: 90),
      ];

  @override
  Future<int> createCameraWithSettings(CameraDescription description, MediaSettings? settings) async {
    final id = _nextId++;
    open.add(id);
    log.add('create:$id');
    return id;
  }

  @override
  Future<void> initializeCamera(int cameraId, {ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown}) async {
    if (initDelay > Duration.zero) await Future<void>.delayed(initDelay);
    final fail = failInitOnce;
    if (fail != null) {
      failInitOnce = null;
      throw fail;
    }
    _events.add(CameraInitializedEvent(cameraId, 1920, 1080, ExposureMode.auto, true, FocusMode.auto, true));
  }

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      _events.stream.where((e) => e.cameraId == cameraId && e is CameraInitializedEvent).cast();

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => const Stream.empty();

  @override
  Stream<CameraClosingEvent> onCameraClosing(int cameraId) => const Stream.empty();

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() => const Stream.empty();

  @override
  Future<void> lockCaptureOrientation(int cameraId, DeviceOrientation orientation) async {}

  @override
  Future<void> unlockCaptureOrientation(int cameraId) async {}

  @override
  Future<double> getMinZoomLevel(int cameraId) async => 1;

  @override
  Future<double> getMaxZoomLevel(int cameraId) async => 8;

  @override
  Future<void> setZoomLevel(int cameraId, double zoom) async => log.add('zoom:$zoom');

  @override
  Future<void> setFlashMode(int cameraId, FlashMode mode) async => log.add('flash:${mode.name}');

  @override
  Future<void> setFocusMode(int cameraId, FocusMode mode) async {}

  @override
  Future<void> setExposureMode(int cameraId, ExposureMode mode) async {}

  @override
  Future<void> setFocusPoint(int cameraId, Point<double>? point) async {
    if (point != null) log.add('focus:${point.x.toStringAsFixed(2)},${point.y.toStringAsFixed(2)}');
  }

  @override
  Future<void> setExposurePoint(int cameraId, Point<double>? point) async {}

  @override
  Future<void> prepareForVideoRecording() async {}

  @override
  Future<XFile> takePicture(int cameraId) async {
    log.add('photo');
    if (hangPhoto) return Completer<XFile>().future;
    if (photoDelay > Duration.zero) await Future<void>.delayed(photoDelay);
    if (!open.contains(cameraId)) {
      throw PlatformException(code: 'captureFailure', message: 'Camera is closed.');
    }
    if (failPhotos > 0) {
      failPhotos--;
      throw PlatformException(code: 'captureFailure', message: 'The camera did not answer');
    }
    final f = File('${cache.path}/CAP${_file++}.jpg')..writeAsBytesSync(sampleJpeg(_file));
    return XFile(f.path);
  }

  @override
  Future<void> startVideoCapturing(VideoCaptureOptions options) async {
    log.add('start');
    if (_recordingPath != null) return; // an older recording is still open
    // With the separator that Directory.listSync() uses: the app keeps this
    // path and looks for it in the cache later.
    final f = File('${cache.path}${Platform.pathSeparator}REC${_file++}.mp4')..writeAsBytesSync(sampleVideo(videoBytes));
    _recordingPath = videoOutputPath = f.path;
    _recordingCamera = options.cameraId;
  }

  @override
  Future<XFile> stopVideoRecording(int cameraId) async {
    log.add('stop');
    if (_recordingPath == null) {
      throw PlatformException(code: 'videoRecordingFailed', message: 'no recording is in progress');
    }
    // Written to until the end (Windows only keeps full seconds).
    final written = File(_recordingPath!);
    if (written.existsSync()) written.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 1)));
    if (hangStop || _poisoned) return Completer<XFile>().future;
    final path = _recordingPath!;
    _recordingPath = null;
    _recordingCamera = null;
    return XFile(path);
  }

  @override
  Widget buildPreview(int cameraId) => scene();

  @override
  Future<void> dispose(int cameraId) async {
    if (disposeDelay > Duration.zero) await Future<void>.delayed(disposeDelay);
    log.add('dispose:$cameraId');
    open.remove(cameraId);
    // The camera under a live recording is gone: the plugin keeps the
    // recording object, but its "finished" event will never arrive.
    if (_recordingPath != null && _recordingCamera == cameraId) _poisoned = true;
  }
}

class _LiveState implements LiveData<CameraState> {
  _LiveState(this.camera);
  final FakeCameraPlatform camera;

  @override
  Future<CameraState?> getValue() async => CameraState.pigeon_detached(
        type: camera.running ? CameraStateType.open : CameraStateType.opening,
        error: camera.running || camera.starting
            ? null
            : CameraStateStateError.pigeon_detached(code: CameraStateErrorCode.cameraInUse),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Finalized implements VideoRecordEventFinalize {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWakelock extends WakelockPlusPlatformInterface {
  /// The screen is kept on.
  bool on = false;

  @override
  bool get isMock => true;
  @override
  Future<void> toggle({required bool enable}) async => on = enable;
  @override
  Future<bool> get enabled async => on;
}

/// Label scanner: [emit] plays the part of a barcode in front of the lens.
class FakeScannerPlatform extends MobileScannerPlatform {
  final _barcodes = StreamController<BarcodeCapture?>.broadcast();
  final _torch = StreamController<TorchState>.broadcast();
  final List<String> log = [];

  void emit(List<String> values, {BarcodeFormat format = BarcodeFormat.code128}) {
    _barcodes.add(BarcodeCapture(
      barcodes: [
        for (final v in values)
          Barcode(rawValue: v, displayValue: v, format: format, corners: const [
            Offset(200, 900),
            Offset(880, 900),
            Offset(880, 1020),
            Offset(200, 1020),
          ]),
      ],
      size: const Size(1080, 1920),
    ));
  }

  @override
  Stream<BarcodeCapture?> get barcodesStream => _barcodes.stream;
  @override
  Stream<TorchState> get torchStateStream => _torch.stream;
  @override
  Stream<double> get zoomScaleStateStream => const Stream.empty();
  @override
  Widget buildCameraView() => const LabelScene();
  @override
  Future<MobileScannerViewAttributes> start(StartOptions startOptions) async {
    log.add('start');
    return const MobileScannerViewAttributes(
      currentTorchMode: TorchState.off,
      numberOfCameras: 1,
      size: Size(1080, 1920),
    );
  }

  @override
  Future<void> stop() async => log.add('stop');
  @override
  Future<void> dispose() async => log.add('dispose');
  @override
  Future<void> toggleTorch() async => log.add('torch');
  @override
  Future<void> resetZoomScale() async {}
  @override
  Future<void> setZoomScale(double zoomScale) async => log.add('zoom:$zoomScale');
  @override
  Future<void> updateScanWindow(Rect? window) async {}
}

class FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _next = 1;
  Duration position = const Duration(seconds: 41);
  final Map<int, StreamController<VideoEvent>> _streams = {};

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = _next++;
    final c = StreamController<VideoEvent>();
    _streams[id] = c;
    c.add(VideoEvent(
      eventType: VideoEventType.initialized,
      duration: const Duration(minutes: 2, seconds: 34),
      size: const Size(1080, 1920),
    ));
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _streams[playerId]!.stream;
  @override
  Future<void> dispose(int playerId) async => _streams.remove(playerId)?.close();
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async => this.position = position;
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<Duration> getPosition(int playerId) async => position;
  @override
  Widget buildView(int playerId) => const DeskScene();
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
}

// ─── Pictures ────────────────────────────────────────────────────────────

/// A bright packing desk with a phone screen part on it - the hard case for
/// white text over the preview.
class DeskScene extends StatelessWidget {
  const DeskScene({super.key});
  @override
  Widget build(BuildContext context) => const CustomPaint(painter: _DeskPainter(), size: Size.infinite);
}

class _DeskPainter extends CustomPainter {
  const _DeskPainter();
  @override
  void paint(Canvas canvas, Size s) {
    final r = Offset.zero & s;
    canvas.drawRect(
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF1E9DC), Color(0xFFD9C6A8), Color(0xFFB99B72)],
        ).createShader(r),
    );
    final box = Rect.fromLTWH(s.width * .10, s.height * .22, s.width * .80, s.height * .50);
    canvas.drawRRect(RRect.fromRectAndRadius(box, const Radius.circular(8)), Paint()..color = const Color(0xFFC79A63));
    canvas.drawRect(Rect.fromLTWH(box.left, box.center.dy - 14, box.width, 28), Paint()..color = const Color(0xFFE3C894));
    final screen = Rect.fromCenter(center: box.center, width: s.width * .34, height: s.height * .34);
    canvas.drawRRect(RRect.fromRectAndRadius(screen, const Radius.circular(18)), Paint()..color = const Color(0xFF17181A));
    canvas.drawRRect(
      RRect.fromRectAndRadius(screen.deflate(6), const Radius.circular(13)),
      Paint()..color = const Color(0xFF2B3440),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A white shipping label with a barcode.
class LabelScene extends StatelessWidget {
  const LabelScene({super.key});
  @override
  Widget build(BuildContext context) => const CustomPaint(painter: _LabelPainter(), size: Size.infinite);
}

class _LabelPainter extends CustomPainter {
  const _LabelPainter();
  @override
  void paint(Canvas canvas, Size s) {
    canvas.drawRect(Offset.zero & s, Paint()..color = const Color(0xFF8B7355));
    final label = Rect.fromCenter(center: s.center(Offset.zero), width: s.width * .86, height: s.height * .74);
    canvas.drawRect(label, Paint()..color = const Color(0xFFF7F6F2));
    final ink = Paint()..color = const Color(0xFF1A1A1A);
    var x = label.left + 24;
    var i = 0;
    while (x < label.right - 24) {
      final w = 1.0 + (i * 7 % 4);
      canvas.drawRect(Rect.fromLTWH(x, label.center.dy - 24, w, 48), ink);
      x += w + 2 + (i * 5 % 3);
      i++;
    }
    for (var l = 0; l < 4; l++) {
      canvas.drawRect(Rect.fromLTWH(label.left + 24, label.top + 14.0 + l * 11, label.width * (.55 - l * .08), 4),
          Paint()..color = const Color(0xFF6B6B6B));
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A small real JPEG; [seed] changes its colour so two photos never look alike.
List<int> sampleJpeg(int seed, {int w = 300, int h = 400}) {
  const palette = [
    [214, 196, 168],
    [168, 196, 214],
    [196, 214, 168],
    [214, 168, 180],
    [186, 176, 214],
  ];
  final c = palette[seed % palette.length];
  final im = img.Image(width: w, height: h);
  img.fill(im, color: img.ColorRgb8(c[0], c[1], c[2]));
  img.fillRect(im, x1: w ~/ 4, y1: h ~/ 5, x2: w * 3 ~/ 4, y2: h * 4 ~/ 5, color: img.ColorRgb8(30, 32, 36), radius: 14);
  img.fillRect(im, x1: w ~/ 4 + 8, y1: h ~/ 5 + 8, x2: w * 3 ~/ 4 - 8, y2: h * 4 ~/ 5 - 8, color: img.ColorRgb8(58, 72, 90), radius: 10);
  return img.encodeJpg(im, quality: 85);
}

/// Bytes that pass for a finished MP4 of [length] bytes, with a picture of
/// [seconds] if given and an hour of sound; with [cutOff] for one whose
/// recording was never finished.
List<int> sampleVideo(int length, {bool cutOff = false, int? seconds}) {
  List<int> u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];
  List<int> box(String type, List<int> content) => [...u32(content.length + 8), ...type.codeUnits, ...content];
  List<int> track(String kind, int seconds) => box('trak', [
        ...box('tkhd', List.filled(84, 0)),
        ...box('mdia', [
          ...box('mdhd', [...u32(0), ...u32(0), ...u32(0), ...u32(9000), ...u32(seconds * 9000), ...u32(0)]),
          ...box('hdlr', [...u32(0), ...u32(0), ...kind.codeUnits, ...List.filled(12, 0)]),
        ]),
      ]);
  final head = cutOff
      ? [0, 0, 0, 0, ...'mdat'.codeUnits]
      : box('moov', seconds == null ? const [] : [...track('soun', 3600), ...track('vide', seconds)]);
  return [...head, ...List.filled(length - head.length, 7)];
}
