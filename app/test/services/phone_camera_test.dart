// ignore_for_file: depend_on_referenced_packages, invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:camera_android_camerax/camera_android_camerax.dart';
import 'package:camera_android_camerax/src/camerax_library.dart' show Recording, VideoRecordEvent;
import 'package:camera_platform_interface/camera_platform_interface.dart' show CameraPlatform;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/services/phone_camera.dart';
import 'package:repairfully_camera/utils/safe_file.dart';

import '../support/fake_platforms.dart';

/// The camera plugin has one recording for the whole app. These are the ways
/// it lost videos on 2026-10-21.
void main() {
  Future<OpenCamera> open() => PhoneCamera.open(resolution: ResolutionPreset.veryHigh);

  testWidgets('a camera is opened only after the one before it has closed', (t) async {
    final phone = FakePhone.install();
    final first = open();
    await t.run();
    phone.camera.disposeDelay = const Duration(seconds: 2);
    unawaited(PhoneCamera.close((await first).controller));
    final second = open();
    await t.run();
    expect(phone.camera.log, isNot(contains('create:2')));
    await t.run(const Duration(seconds: 2));
    expect(phone.camera.log.where((l) => l.startsWith(RegExp('create|dispose'))), ['create:1', 'dispose:1', 'create:2']);
    phone.camera.disposeDelay = Duration.zero;
    await PhoneCamera.close((await second).controller);
    await t.run();
  });

  testWidgets('two screens that ask for the camera at once get it one after the other', (t) async {
    final phone = FakePhone.install();
    OpenCamera? a, b;
    unawaited(open().then((c) => a = c));
    unawaited(open().then((c) => b = c));
    await t.run();
    expect(a, isNotNull);
    expect(b, isNotNull);
    unawaited(PhoneCamera.close(a!.controller));
    unawaited(PhoneCamera.close(b!.controller));
    await t.run();
    expect(phone.camera.open, isEmpty);
  });

  testWidgets('a stop is asked of the camera once, however often the app asks', (t) async {
    final phone = FakePhone.install();
    final opening = open();
    await t.run();
    final cam = (await opening).controller;
    unawaited(PhoneCamera.startVideo(cam));
    await t.run(const Duration(milliseconds: 300));
    final path = phone.camera.recordingPath;
    final answers = <String?>[];
    unawaited(PhoneCamera.stopVideo(cam).then((v) => answers.add(v?.path)));
    unawaited(PhoneCamera.stopVideo(cam).then((v) => answers.add(v?.path)));
    await t.run(const Duration(milliseconds: 300));
    expect(answers, [path, path]);
    expect(phone.camera.log.where((l) => l == 'stop'), hasLength(1));
    unawaited(PhoneCamera.close(cam));
    await t.run();
  });

  testWidgets('a stop that never comes back ends in the file that was being written', (t) async {
    final phone = FakePhone.install();
    final opening = open();
    await t.run();
    final cam = (await opening).controller;
    unawaited(PhoneCamera.startVideo(cam));
    await t.run(const Duration(milliseconds: 300));
    final path = phone.camera.recordingPath!;
    phone.camera.hangStop = true;
    XFile? video;
    unawaited(PhoneCamera.stopVideo(cam, path: path).then((v) => video = v));
    await t.run(PhoneCamera.stopTimeout + const Duration(seconds: 1));
    expect(video?.path, path);
    unawaited(PhoneCamera.close(cam));
    await t.run();
  });

  testWidgets('put away while the camera is still writing: its own file stays, and is fetched when it is whole',
      (t) async {
    final phone = FakePhone.install();
    final opening = open();
    await t.run();
    final cam = (await opening).controller;
    unawaited(PhoneCamera.startVideo(cam));
    await t.run(const Duration(milliseconds: 300));
    final path = phone.camera.recordingPath!;
    File(path).writeAsBytesSync(sampleVideo(60000, cutOff: true)); // the index is still to come
    phone.camera.hangStop = true;
    LocalStorageService.recordingBegan();
    PhoneCamera.putAway(cam, mode: CaptureMode.rt, tag: 'sabcdefgh1', startedAt: DateTime.now(), path: path);
    for (var i = 0; i < 120 && PhoneCamera.isPuttingAway; i++) {
      await t.run();
    }
    List<String> drafts() => [for (final f in phone.drafts.listSync()) baseName(f.path)];
    expect(drafts().single, startsWith('RT_DRAFT_'));
    expect(File(path).existsSync(), isTrue);
    expect(phone.camera.open, isEmpty);
    expect(LocalStorageService.sweepPending, isTrue);

    File(path)
      ..writeAsBytesSync(sampleVideo(61000))
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 3)));
    await t.runAsync(LocalStorageService().recoverOrphanVideos);
    expect(drafts().single, startsWith('RT_RECOVERED_'), reason: 'the whole one takes the place of the cut-off copy');
    expect(drafts().single, contains('sabcdefgh1'));
    expect(File(path).existsSync(), isFalse);
    expect(LocalStorageService.sweepPending, isFalse);
  });

  testWidgets('a camera another app has is not called ready: waited for, then said', (t) async {
    final phone = FakePhone.install();
    phone.camera.running = false;
    OpenCamera? ready;
    Object? error;
    unawaited(open().then<void>((o) => ready = o));
    await t.run(const Duration(seconds: 2));
    expect(ready, isNull);
    phone.camera.running = true;
    await t.run();
    expect(ready, isNotNull);
    unawaited(PhoneCamera.close(ready!.controller));
    await t.run();

    phone.camera.running = false;
    unawaited(open().then<void>((_) {}, onError: (Object e) => error = e));
    await t.run(const Duration(seconds: 6));
    expect(error, isA<CameraException>().having((e) => e.code, 'code', 'cameraBusy'));
    expect(phone.camera.open, isEmpty);
  });

  testWidgets('a camera that only takes its time is not called busy', (t) async {
    final phone = FakePhone.install();
    phone.camera
      ..running = false
      ..starting = true;
    OpenCamera? ready;
    unawaited(open().then<void>((o) => ready = o));
    await t.run(const Duration(seconds: 8));
    expect(ready, isNull);
    phone.camera.running = true;
    await t.run();
    expect(ready, isNotNull);
    unawaited(PhoneCamera.close(ready!.controller));
    await t.run();
  });

  testWidgets('every camera starts with the flash off, whatever the last photo used', (t) async {
    final phone = FakePhone.install();
    final opening = open();
    await t.run();
    expect(phone.camera.log.last, 'flash:off');
    unawaited(PhoneCamera.close((await opening).controller));
    await t.run();
  });

  group('the CameraX plugin itself', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    testWidgets('stuck in an old recording: it is ended, and the plugin replaced', (t) async {
      FakePhone.install();
      final old = _OldRecording();
      final plugin = AndroidCameraCameraX()..recording = old;
      CameraPlatform.instance = plugin;
      Object? error;
      unawaited(open().then((_) {}, onError: (Object e) => error = e));
      await t.run(const Duration(seconds: 5));
      expect(old.closed, isTrue);
      expect(CameraPlatform.instance, isNot(same(plugin)));
      expect(CameraPlatform.instance, isA<AndroidCameraCameraX>());
      expect(error, isNotNull, reason: 'there is no real camera behind the new one here');
    });

    testWidgets('the end of the old recording is waited for, not just any word about it', (t) async {
      FakePhone.install();
      final old = _OldRecording(ends: const Duration(milliseconds: 1500));
      final plugin = AndroidCameraCameraX()..recording = old;
      CameraPlatform.instance = plugin;
      unawaited(open().then((_) {}, onError: (_) {}));
      var early = false;
      for (var i = 0; i < 50; i++) {
        await t.run(const Duration(milliseconds: 100));
        if (!identical(CameraPlatform.instance, plugin) && !old.ended) early = true;
      }
      expect(early, isFalse);
      expect(CameraPlatform.instance, isNot(same(plugin)));
    });

    testWidgets('left and opened again while it is replaced: still one camera at a time', (t) async {
      FakePhone.install();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = 'dev.flutter.pigeon.camera_android_camerax.ProcessCameraProvider.getInstance';
      var opening = 0;
      messenger.setMockMessageHandler(channel, (_) {
        opening++;
        return Completer<ByteData?>().future; // the first one is still being opened
      });
      CameraPlatform.instance = AndroidCameraCameraX()
        ..recording = _OldRecording(ends: const Duration(milliseconds: 1500));
      unawaited(open().then((_) {}, onError: (_) {}));
      await t.run(const Duration(milliseconds: 800));
      unawaited(open().then((_) {}, onError: (_) {}));
      await t.run(const Duration(seconds: 8));
      expect(opening, 1);
      messenger.setMockMessageHandler(channel, null);
      await t.run(const Duration(seconds: 45)); // the second one gives up waiting
    });

    testWidgets('not recording: left alone', (t) async {
      FakePhone.install();
      final plugin = AndroidCameraCameraX();
      CameraPlatform.instance = plugin;
      unawaited(open().then((_) {}, onError: (_) {}));
      await t.run();
      expect(CameraPlatform.instance, same(plugin));
    });
  });

  testWidgets('a video counts as finished only once its index is written', (t) async {
    final phone = FakePhone.install();
    final f = File('${phone.cache.path}/REC.mp4')..writeAsBytesSync(sampleVideo(60000, cutOff: true));
    bool? finished;
    unawaited(PhoneCamera.isFinished(f.path).then((v) => finished = v));
    await t.run(const Duration(seconds: 3));
    expect(finished, isNull);
    for (var i = 0; i < 40 && finished == null; i++) {
      await t.run();
    }
    expect(finished, isFalse, reason: 'nothing was written any more');

    // As long as the camera is at work it is given more time.
    finished = null;
    unawaited(PhoneCamera.isFinished(f.path).then((v) => finished = v));
    for (var i = 1; i < 7; i++) {
      f.writeAsBytesSync(sampleVideo(60000 + i, cutOff: true));
      await t.run();
    }
    expect(finished, isNull);
    f.writeAsBytesSync(sampleVideo(60000));
    await t.run();
    expect(finished, isTrue);
  });
}

// ignore: must_be_immutable
class _OldRecording implements Recording {
  _OldRecording({this.ends = Duration.zero});

  /// How long the camera takes to finish its file.
  final Duration ends;
  bool closed = false;
  bool ended = false;

  @override
  Future<void> close() async {
    closed = true;
    AndroidCameraCameraX.videoRecordingEventStreamController.add(_Status());
    Timer(ends, () {
      ended = true;
      FakeCameraPlatform.endRecording();
    });
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Status implements VideoRecordEvent {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
