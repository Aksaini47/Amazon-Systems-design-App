import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/barcode_save_popup.dart';
import 'package:repairfully_camera/screens/live_capture_screen.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/services/phone_camera.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/utils/safe_file.dart';
import 'package:repairfully_camera/widgets/capture_chrome.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

/// The recording screen, driven the way it is used at the packing table: with
/// double taps, volume keys, Back at the wrong moment and a camera that fails.
/// Whatever happens, a video must end up in Drafts or in its own order.
void main() {
  const id = '171-4207358-0619420';
  late FakePhone phone;

  /// Names of the lines written to the activity log.
  final logged = <String>[];

  void screen(
    String name,
    CaptureMode mode,
    Future<void> Function(WidgetTester t) body, {
    Map<String, Object> prefs = const {},
  }) {
    testWidgets(name, (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(392, 850);
      addTearDown(t.view.reset);
      LocalStorageService.clearCache();
      LocalStorageService.recordingEnded(); // of an earlier test that failed
      phone = FakePhone.install(prefs: {
        'capture_countdown_pk': 0,
        'capture_countdown_rt': 0,
        'dnd_prompt_skipped': true,
        ...prefs,
      });
      await t.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => LiveCaptureScreen(mode: mode)),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      logged.clear();
      final log = ActivityLogService.written.listen(logged.add);
      await openScreen(t);
      await t.settle(phone);
      await body(t);
      // The screen closes; whatever it still has to put away finishes.
      await t.pumpWidget(const SizedBox());
      await t.run(const Duration(seconds: 5));
      await t.waitUntil(() => !LocalStorageService.recordingInFlight);
      unawaited(log.cancel()); // awaited it would never return under the fake clock
      expect(LocalStorageService.recordingInFlight, isFalse);
      expect(phone.camera.open, isEmpty, reason: 'every camera must be let go of');
      expect(phone.wakelock.on, isFalse);
    });
  }

  final shutter = find.byType(RfShutterButton);
  Future<void> tapShutter(WidgetTester t, [Duration wait = const Duration(seconds: 1)]) async {
    await t.tap(shutter);
    await t.run(wait);
    await t.settle(phone);
  }

  /// Starts and stops a video, from "ready to record".
  Future<void> record(WidgetTester t) async {
    await tapShutter(t, const Duration(seconds: 2));
    expect(phone.camera.isRecording, isTrue);
    await tapShutter(t, const Duration(seconds: 2));
  }

  /// Answers the label scan.
  Future<void> label(WidgetTester t, Map<String, String?>? result) async {
    await waitFor(t, find.byType(BarcodeSavePopup));
    Navigator.of(t.element(find.byType(BarcodeSavePopup))).pop(result);
    await t.run(const Duration(seconds: 3));
  }

  List<String> drafts() =>
      [if (phone.drafts.existsSync()) for (final f in phone.drafts.listSync()) baseName(f.path)]..sort();
  List<String> videos() => [for (final f in drafts()) if (f.endsWith('.mp4')) f];
  List<String> photos() => [for (final f in drafts()) if (f.endsWith('.jpg')) f];
  Finder says(String text) => find.textContaining(text);

  // ─── Packing ───────────────────────────────────────────────────────────

  group('PK', () {
    screen('two photos, video, label: saved under the order, and the next parcel starts empty', CaptureMode.pk,
        (t) async {
      expect(says('1 of 3'), findsOneWidget);
      await tapShutter(t);
      expect(says('2 of 3'), findsOneWidget);
      // The video begins by itself after the second photo.
      await tapShutter(t, const Duration(seconds: 2));
      expect(phone.camera.isRecording, isTrue);
      expect(says('Pack the parcel'), findsOneWidget);
      await tapShutter(t, const Duration(seconds: 2));
      await label(t, {'orderId': id, 'awb': null, 'remarks': 'two units'});

      await waitFor(t, says('Saved $id'));
      final folder = Directory('${phone.orders.path}/$id-PK');
      final names = [for (final f in folder.listSync()) baseName(f.path)]..sort();
      expect(names, ['${id}_PK.mp4', '${id}_PK_back.jpg', '${id}_PK_front.jpg', '${id}_meta.json']);
      final meta = jsonDecode(File('${folder.path}/${id}_meta.json').readAsStringSync()) as Map<String, dynamic>;
      expect(meta['remarks'], 'two units');
      expect(drafts(), isEmpty);

      await waitFor(t, says('1 of 3'));
      expect(find.byType(RetakePill), findsNothing);
      expect(phone.camera.open, hasLength(1));
    });

    screen('leaving the label scan keeps everything in Drafts and carries nothing over', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      await tapShutter(t, const Duration(seconds: 2));
      await label(t, null);

      await waitFor(t, says('Kept in Drafts'));
      expect(videos(), hasLength(1));
      expect(photos(), hasLength(2));
      await waitFor(t, says('1 of 3'));
      expect(find.byType(RetakePill), findsNothing);
    });

    screen('without auto-start the last photo can be taken again', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t);
      expect(phone.camera.isRecording, isFalse);
      expect(says('3 of 3'), findsOneWidget);
      List<int> bytesOf(String side) =>
          File('${phone.drafts.path}/${photos().singleWhere((f) => f.contains(side))}').readAsBytesSync();
      final front = bytesOf('front');
      final back = bytesOf('back');

      await t.tap(find.byType(RetakePill));
      await t.run();
      expect(says('2 of 3'), findsOneWidget);
      await tapShutter(t);
      expect(says('3 of 3'), findsOneWidget);
      expect(photos(), hasLength(2), reason: 'the photo it replaces is gone');
      expect(bytesOf('front'), front);
      expect(bytesOf('back'), isNot(back));
    }, prefs: {'pk_auto_start_video': false});

    screen('Retake keeps the photo from before until there is a new one', CaptureMode.pk, (t) async {
      await tapShutter(t);
      final front = photos().single;
      await t.tap(find.byType(RetakePill));
      await t.run();
      expect(says('1 of 3'), findsOneWidget);
      expect(find.byType(RetakePill), findsNothing);
      expect(photos(), [front]);

      // A mistake: back to it.
      await t.tap(find.text('Keep old'));
      await t.run();
      expect(says('2 of 3'), findsOneWidget);
      expect(find.byType(RetakePill), findsOneWidget);
      expect(photos(), [front]);

      // The camera takes no new one: it is still there.
      await t.tap(find.byType(RetakePill));
      await t.run();
      phone.camera.failPhotos = 2;
      await tapShutter(t);
      await tapShutter(t);
      expect(says('The photo from before is kept'), findsOneWidget);
      expect(says('2 of 3'), findsOneWidget);
      expect(photos(), [front]);

      // And when the screen is left in between.
      await t.tap(find.byType(RetakePill));
      await t.run();
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      await t.run();
      expect(photos(), [front]);
      expect(logged, contains('draft_retained'));
    });

    screen('screen locked during a photo: no timer and no video behind it, both when it is back', CaptureMode.pk,
        (t) async {
      phone.camera.photoDelay = const Duration(milliseconds: 800);
      await tapShutter(t, const Duration(milliseconds: 300)); // the timer
      await t.tap(shutter); // at once
      await t.run(const Duration(milliseconds: 300));
      t.toBackground();
      await t.run(const Duration(seconds: 12));
      expect(phone.camera.log.where((l) => l == 'photo'), hasLength(1));

      phone.camera.photoDelay = Duration.zero;
      t.toFront();
      await t.run();
      expect(find.byType(CountdownNumber), findsOneWidget);
      await t.run(const Duration(seconds: 3));
      await t.settle(phone);
      expect(photos(), hasLength(2));
      expect(phone.camera.isRecording, isTrue);
    }, prefs: {'capture_countdown_pk': 3});

    screen('screen locked right after the last photo: the video waits', CaptureMode.pk, (t) async {
      await tapShutter(t);
      phone.camera.photoDelay = const Duration(milliseconds: 600);
      await t.tap(shutter);
      await t.run(const Duration(milliseconds: 200));
      t.toBackground();
      await t.run(const Duration(seconds: 5));
      expect(phone.camera.isRecording, isFalse);
      t.toFront();
      await t.run(const Duration(seconds: 2));
      expect(phone.camera.isRecording, isTrue);
    });

    screen('a photo that fails because the screen was locked does not count', CaptureMode.pk, (t) async {
      for (var i = 0; i < 3; i++) {
        phone.camera
          ..photoDelay = const Duration(milliseconds: 600)
          ..failPhotos = 1;
        await t.tap(shutter);
        await t.run(const Duration(milliseconds: 200));
        t.toBackground();
        await t.run(const Duration(seconds: 2));
        t.toFront();
        await t.run();
        expect(says('1 of 3'), findsOneWidget, reason: 'asked for again, time ${i + 1}');
      }
    });

    screen('a volume key pressed twice takes one photo', CaptureMode.pk, (t) async {
      phone.camera.photoDelay = const Duration(milliseconds: 500);
      await FakePhone.pressVolume(1);
      await FakePhone.pressVolume(1);
      await t.run(const Duration(seconds: 2));
      await t.settle(phone);
      expect(phone.camera.log.where((l) => l == 'photo'), hasLength(1));
      expect(says('2 of 3'), findsOneWidget);
    });

    screen('a photo that fails is asked for again, and given up after the second time', CaptureMode.pk, (t) async {
      phone.camera.failPhotos = 1;
      await tapShutter(t);
      expect(says('did not work'), findsOneWidget);
      expect(says('1 of 3'), findsOneWidget);
      await tapShutter(t);
      expect(says('2 of 3'), findsOneWidget);

      phone.camera.failPhotos = 2;
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      expect(says('could not be taken'), findsOneWidget);
      expect(phone.camera.isRecording, isTrue, reason: 'the video does not wait for a broken photo');
    });

    screen('a camera that does not answer is opened afresh and the photo asked for again', CaptureMode.pk, (t) async {
      phone.camera.hangPhoto = true;
      await tapShutter(t, const Duration(seconds: 12));
      expect(says('did not work'), findsOneWidget);
      expect(phone.camera.log, containsAllInOrder(['create:1', 'dispose:1', 'create:2']));
      phone.camera.hangPhoto = false;
      expect(says('1 of 3'), findsOneWidget);
      await tapShutter(t);
      expect(says('2 of 3'), findsOneWidget);
    });

    screen('the timer takes both photos, a tap takes one at once', CaptureMode.pk, (t) async {
      await tapShutter(t, const Duration(milliseconds: 500));
      expect(find.byType(CountdownNumber), findsOneWidget);
      expect(photos(), isEmpty);
      await tapShutter(t); // at once
      expect(photos(), hasLength(1));
      expect(find.byType(CountdownNumber), findsOneWidget);
      await t.run(const Duration(seconds: 5));
      await t.settle(phone);
      expect(photos(), hasLength(2));
      expect(phone.camera.isRecording, isTrue);
    }, prefs: {'capture_countdown_pk': 3});
  });

  // ─── Returns ───────────────────────────────────────────────────────────

  Future<void> pickDamaged(WidgetTester t) async {
    await waitFor(t, find.text('DAMAGED'));
    await t.tap(find.text('DAMAGED'));
    await t.run(const Duration(milliseconds: 600));
    await t.tap(find.text('HEAVILY DAMAGED'));
    await t.run();
  }

  group('RT', () {
    screen('claim photos in Sir\'s order, serial skipped with one tap, a required one with two', CaptureMode.rt,
        (t) async {
      await record(t);
      await pickDamaged(t);
      expect(says('1 of 5'), findsOneWidget);
      expect(says('Package contents'), findsOneWidget);
      await tapShutter(t);
      expect(says('Product front'), findsOneWidget);

      await t.tap(find.text('Skip'));
      await t.run(const Duration(milliseconds: 500));
      expect(says('Tap Skip again'), findsOneWidget);
      await t.run(const Duration(seconds: 4));
      expect(says('2 of 5'), findsOneWidget, reason: 'one tap alone skips nothing');
      await t.tap(find.text('Skip'));
      await t.run(const Duration(milliseconds: 600));
      await t.tap(find.text('Skip it'));
      await t.run();

      expect(says('Product back'), findsOneWidget);
      await tapShutter(t);
      expect(says('(optional)'), findsOneWidget);
      await t.tap(find.text('Skip'));
      await t.run();
      expect(says('5 of 5'), findsOneWidget);
      expect(says('Return label'), findsOneWidget);
      await tapShutter(t, const Duration(seconds: 2));

      await label(t, {'orderId': id, 'awb': '420615738294', 'remarks': null});
      await waitFor(t, says('but without: Product front. Open it in Gallery to add it.'));
      final names = [
        for (final f in Directory('${phone.orders.path}/$id-RT').listSync())
          if (f.path.endsWith('.jpg')) baseName(f.path)
      ]..sort();
      expect(names, ['${id}_RT_back.jpg', '${id}_RT_contents.jpg', '${id}_RT_label.jpg']);
    });

    screen('the last photo cannot be taken at all: on to the label scan, not into a second video', CaptureMode.rt,
        (t) async {
      await record(t);
      await pickDamaged(t);
      for (var i = 0; i < 4; i++) {
        await tapShutter(t);
      }
      expect(says('5 of 5'), findsOneWidget);
      phone.camera.hangPhoto = true;
      await tapShutter(t, const Duration(seconds: 12));
      expect(says('5 of 5'), findsOneWidget, reason: 'one more try');
      await tapShutter(t, const Duration(seconds: 12));
      phone.camera.hangPhoto = false;
      await label(t, {'orderId': id, 'awb': null, 'remarks': null});
      await waitFor(t, says('but without: Return label'));
      expect(phone.camera.log.where((l) => l == 'start'), hasLength(1));
    });

    screen('a double tap on Skip does not leave out a photo a claim needs', CaptureMode.rt, (t) async {
      await record(t);
      await pickDamaged(t);
      final at = t.getCenter(find.text('Skip'));
      await t.tapAt(at);
      await t.pump(const Duration(milliseconds: 120));
      await t.tapAt(at);
      await t.run();
      expect(says('leave out: package contents'), findsOneWidget);
      await t.tap(find.text('Skip it'));
      await t.run();
      expect(says('Product front'), findsOneWidget);
    });

    screen('taps meant for STOP do not choose a reason', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      final stop = t.getCenter(shutter);
      await t.tapAt(stop);
      while (find.text('QC verdict').evaluate().isEmpty) {
        await t.run(const Duration(milliseconds: 100));
      }
      for (var i = 0; i < 4; i++) {
        await t.tapAt(stop);
        await t.pump(const Duration(milliseconds: 100));
      }
      await t.run();
      expect(find.text('QC verdict'), findsOneWidget);
      expect(find.byType(BarcodeSavePopup), findsNothing);
    });

    screen('OK goes straight to the label scan', CaptureMode.rt, (t) async {
      await record(t);
      await waitFor(t, find.text('OK'));
      await t.tap(find.text('OK'));
      await waitFor(t, find.byType(BarcodeSavePopup));
      expect(phone.camera.log, isNot(contains('photo')));
    });

    screen('leaving in the middle of the claim photos asks first and keeps them', CaptureMode.rt, (t) async {
      await record(t);
      await pickDamaged(t);
      await tapShutter(t);
      await t.tap(find.byTooltip('Close'));
      await t.run(const Duration(milliseconds: 500));
      expect(find.text('Leave the claim photos?'), findsOneWidget);
      await t.tap(find.text('Leave'));
      await t.run();
      expect(find.byType(LiveCaptureScreen), findsNothing);
      expect(videos(), hasLength(1));
      expect(photos(), hasLength(1));
    });
  });

  // ─── Leaving while recording ───────────────────────────────────────────

  screen('leaving brings the clock and the navigation bar of the phone back', CaptureMode.rt, (t) async {
    final calls = <Object?>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('SystemChrome.setEnabledSystemUI')) calls.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.binding.handlePopRoute();
    await t.run(const Duration(seconds: 2));
    // Edge to edge alone leaves them hidden, see showSystemBars.
    expect(calls, [
      ['SystemUiOverlay.top', 'SystemUiOverlay.bottom'],
      'SystemUiMode.edgeToEdge',
    ]);
  });

  group('Back while recording', () {
    screen('a stop that hangs: Leave is offered, and the video still comes to Drafts', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      phone.camera.hangStop = true;
      await tapShutter(t, const Duration(seconds: 14));
      expect(find.text('Leave'), findsNothing);
      await t.run(const Duration(seconds: 2));
      await t.tap(find.text('Leave'));
      await t.run();
      expect(find.byType(LiveCaptureScreen), findsNothing);
      await t.run(const Duration(seconds: 4));
      await waitFor(t, find.text('Video kept in Drafts.'));
      expect(videos(), hasLength(1));
      phone.camera.hangStop = false;
    });

    screen('a video lost after leaving is still reported', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).deleteSync();
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      await waitFor(t, says('could not be saved. Record that parcel again'));
    });

    screen('asks, goes on if told to, and keeps the video if not', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      await t.binding.handlePopRoute();
      await t.run(const Duration(milliseconds: 500));
      expect(find.text('Stop recording?'), findsOneWidget);
      await t.tap(find.text('Keep recording'));
      await t.run(const Duration(milliseconds: 500));
      expect(phone.camera.isRecording, isTrue);

      await t.binding.handlePopRoute();
      await t.run(const Duration(milliseconds: 500));
      await t.tap(find.text('Stop and leave'));
      await waitFor(t, find.text('Video kept in Drafts.'));
      expect(find.byType(LiveCaptureScreen), findsNothing);
      expect(phone.camera.isRecording, isFalse);
      expect(videos(), hasLength(1));

      // The poisoned recording of 2026-10-21: the next one must be a new file.
      await openScreen(t);
      await t.settle(phone);
      await record(t);
      await waitFor(t, find.text('DAMAGED'));
      expect(videos(), hasLength(2));
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).popUntil((r) => r.isFirst);
      await t.run();
    });

    screen('a screen that is torn away still saves its video before the next one starts', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      // At once, not when it has slid out: the next screen may come sooner.
      expect(PhoneCamera.isPuttingAway, isTrue);
      expect(LocalStorageService.recordingInFlight, isTrue);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      await openScreen(t);
      await t.settle(phone);
      await waitFor(t, says('Tap to record'));
      expect(PhoneCamera.isPuttingAway, isFalse);
      expect(phone.camera.log, containsAllInOrder(['create:1', 'start', 'stop', 'dispose:1', 'create:2']));
      expect(videos(), hasLength(1));

      await record(t);
      await waitFor(t, find.text('DAMAGED'));
      expect(videos(), hasLength(2));
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).popUntil((r) => r.isFirst);
      await t.run();
    });

    screen('a video that takes long to copy: its camera is closed before the next one opens', CaptureMode.rt,
        (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      phone.scanDelay = const Duration(seconds: 60);
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      await t.run();
      await t.tap(find.text('open'));
      await t.run(const Duration(seconds: 75));
      expect(phone.camera.log.where((l) => l.startsWith(RegExp('create|dispose'))), ['create:1', 'dispose:1', 'create:2']);
      phone.scanDelay = Duration.zero;
    });

    screen('nothing recorded yet: closes without a question', CaptureMode.pk, (t) async {
      await t.binding.handlePopRoute();
      await t.run();
      expect(find.byType(LiveCaptureScreen), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(logged, isNot(contains('draft_retained')));
    });
  });

  // ─── A camera or phone that misbehaves ─────────────────────────────────

  group('Trouble', () {
    screen('STOP in the first second is the second half of a double tap', CaptureMode.rt, (t) async {
      await t.tap(shutter);
      await t.run(const Duration(milliseconds: 600));
      expect(phone.camera.isRecording, isTrue);
      await t.tap(shutter);
      await t.run(const Duration(milliseconds: 300));
      expect(phone.camera.isRecording, isTrue);
      await t.run();
      await tapShutter(t, const Duration(seconds: 2));
      expect(phone.camera.isRecording, isFalse);
    });

    screen('a stop that never comes back does not lose the video', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      phone.camera.hangStop = true;
      await tapShutter(t, const Duration(seconds: 2));
      expect(says('Saving video'), findsOneWidget);
      await t.run(const Duration(seconds: 19));
      await waitFor(t, find.byType(BarcodeSavePopup));
      expect(videos(), hasLength(1));
      phone.camera.hangStop = false;
    });

    screen('a recording the camera ends by itself: says so at once, and the video can be used', CaptureMode.rt,
        (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      FakeCameraPlatform.endRecording();
      await waitFor(t, find.text('Recording ended early'));
      expect(videos(), hasLength(1));
      expect(logged.where((event) => event == 'video_stop'), hasLength(1));
      await t.tap(find.text('Use this video'));
      await waitFor(t, find.text('DAMAGED'));
    });

    screen('a recording that stops growing without a word: the same, and Record again starts over', CaptureMode.rt,
        (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      final file = File(phone.camera.recordingPath!);
      Future<void> grow(int seconds) async {
        for (var i = 0; i < seconds; i++) {
          file.writeAsBytesSync(sampleVideo(60000 + i), mode: FileMode.append);
          await t.run();
        }
      }

      await grow(33);
      expect(phone.camera.isRecording, isTrue);
      await t.run(const Duration(seconds: 31));
      await waitFor(t, find.text('Recording ended early'));
      await t.tap(find.text('Record again'));
      await t.run(const Duration(seconds: 2));
      expect(says('Tap to record'), findsOneWidget);
      expect(videos(), hasLength(1));
    });

    screen('one that stands still from the first seconds on, also after a locked screen: the same', CaptureMode.rt,
        (t) async {
      Future<void> tenSeconds() async {
        await tapShutter(t, const Duration(seconds: 2));
        final file = File(phone.camera.recordingPath!);
        for (var i = 0; i < 8; i++) {
          file.writeAsBytesSync(List.filled(1000000, 7), mode: FileMode.append);
          await t.run();
        }
      }

      await tenSeconds();
      await t.run(const Duration(seconds: 21));
      await waitFor(t, find.text('Recording ended early'));
      await t.tap(find.text('Record again'));
      await t.run(const Duration(seconds: 2));

      await tenSeconds();
      t.toBackground();
      await t.run(const Duration(seconds: 5));
      t.toFront();
      await t.run(const Duration(seconds: 31));
      await waitFor(t, find.text('Recording ended early'));
    });

    screen('the camera is taken away while the sound goes on: noticed too', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      final file = File(phone.camera.recordingPath!);
      Future<void> soundOnly(int seconds) async {
        for (var i = 0; i < seconds; i++) {
          file.writeAsBytesSync(List.filled(500, 7), mode: FileMode.append);
          await t.run();
        }
      }

      await soundOnly(14);
      phone.camera.running = false; // for a moment: that alone is nothing
      await soundOnly(2);
      phone.camera.running = true;
      await soundOnly(16);
      expect(phone.camera.isRecording, isTrue);
      phone.camera.running = false;
      await soundOnly(11);
      await waitFor(t, find.text('Recording ended early'));
      phone.camera.running = true;
    });

    screen('another app has the camera: said before the parcel is opened', CaptureMode.rt, (t) async {
      phone.camera.running = false;
      await tapShutter(t, const Duration(seconds: 5));
      await waitFor(t, find.text('Recording did not start'));
      expect(phone.camera.isRecording, isFalse);
      await t.tap(find.text('Try again'));
      await t.run(const Duration(seconds: 5));
      await waitFor(t, find.text('Camera is busy'));
      phone.camera.running = true;
      await t.tap(find.text('Try again'));
      await waitFor(t, find.text('Tap to record the return'));
      await tapShutter(t, const Duration(seconds: 2));
      expect(phone.camera.isRecording, isTrue);
    });

    screen('not one byte recorded: said after seconds, not at the end of the parcel', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).writeAsBytesSync(const []);
      await t.run(const Duration(seconds: 14));
      await waitFor(t, find.text('The video was not saved'));
      expect(says('did not record anything'), findsOneWidget);
      expect(drafts(), isEmpty);
    });

    screen('a video shorter than the clock on the screen is not taken for the whole parcel', CaptureMode.rt,
        (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).writeAsBytesSync(sampleVideo(60000, seconds: 1));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 6200)));
      await tapShutter(t, const Duration(seconds: 2));
      await waitFor(t, find.text('Recording ended early'));
      expect(says('after 00:01'), findsOneWidget);
      expect(videos(), hasLength(1));
      await t.tap(find.text('Use this video'));
      await waitFor(t, find.text('DAMAGED'));
    });

    screen('what the background has cost was said already', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).writeAsBytesSync(sampleVideo(60000, seconds: 1));
      t.toBackground();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 6200)));
      t.toFront();
      await t.run();
      expect(says('in the background for 6 s'), findsOneWidget);
      await tapShutter(t, const Duration(seconds: 2));
      await waitFor(t, find.text('DAMAGED'));
    });

    screen('locked between the tap and the start: the missing beginning is mentioned', CaptureMode.rt, (t) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('com.repairfully.camera/storage'), (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        return phone.freeBytes;
      });
      await t.tap(shutter);
      await t.run(const Duration(milliseconds: 200));
      expect(phone.camera.isRecording, isFalse);
      t.toBackground();
      await t.run(const Duration(seconds: 2));
      expect(phone.camera.isRecording, isTrue);
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1500)));
      t.toFront();
      await t.run(const Duration(milliseconds: 500));
      expect(says('in the background for'), findsOneWidget);
    });

    screen('left while the camera hangs: a video that does not play is not called kept', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).writeAsBytesSync(sampleVideo(60000, cutOff: true));
      phone.camera.hangStop = true;
      await tapShutter(t, const Duration(seconds: 16));
      await t.tap(find.text('Leave'));
      await waitFor(t, says('kept in Drafts, but it may not play'));
      phone.camera.hangStop = false;
    });

    for (final (what, slow) in [
      ('closes', () => phone.camera.disposeDelay = const Duration(seconds: 4)),
      ('opens', () => phone.camera.initDelay = const Duration(milliseconds: 4500)),
    ]) {
      screen('the Text camera of the label screen $what late: it cannot switch off the next one', CaptureMode.rt,
          (t) async {
        await record(t);
        await waitFor(t, find.text('OK'));
        await t.tap(find.text('OK'));
        await waitFor(t, find.byType(BarcodeSavePopup));
        if (what == 'opens') slow();
        await t.tap(find.text('Text'));
        await t.run(Duration(milliseconds: what == 'opens' ? 700 : 2000));
        expect(phone.camera.open, {2});
        if (what == 'closes') slow();
        await t.tap(find.byTooltip('Close'));
        await t.run(const Duration(seconds: 4));
        expect(find.byType(BarcodeSavePopup), findsNothing, reason: 'the operator does not wait for it');
        phone.camera
          ..initDelay = Duration.zero
          ..disposeDelay = Duration.zero;
        await t.run(const Duration(seconds: 6));
        expect([for (final l in phone.camera.log) if (l.startsWith(RegExp('create|dispose'))) l],
            ['create:1', 'dispose:1', 'create:2', 'dispose:2', 'create:3']);
      });
    }

    screen('a late word about an older recording does not end the one that runs', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      final file = File(phone.camera.recordingPath!);
      FakeCameraPlatform.endRecording();
      for (var i = 0; i < 4; i++) {
        file.writeAsBytesSync(sampleVideo(60000), mode: FileMode.append);
        await t.run();
      }
      expect(phone.camera.isRecording, isTrue);
      expect(says('Open and check the return'), findsOneWidget);
    });

    screen('time in the background is not taken for a recording that ended', CaptureMode.rt, (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      final file = File(phone.camera.recordingPath!);
      for (var i = 0; i < 33; i++) {
        file.writeAsBytesSync(sampleVideo(60000), mode: FileMode.append);
        await t.run();
      }
      t.toBackground();
      await t.run(const Duration(seconds: 40));
      t.toFront();
      await t.run(const Duration(seconds: 14));
      expect(phone.camera.isRecording, isTrue);
      // But one that does not go on afterwards is.
      await t.run(const Duration(seconds: 17));
      await waitFor(t, find.text('Recording ended early'));
    });

    screen('a camera that does not close before the label scan does not hold up the parcel', CaptureMode.pk,
        (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      phone.camera.disposeDelay = const Duration(seconds: 30);
      await t.tap(shutter);
      await t.run(const Duration(seconds: 4));
      expect(says('Opening the label scan'), findsOneWidget);
      await t.run(const Duration(seconds: 8));
      await waitFor(t, find.byType(BarcodeSavePopup));
      phone.camera.disposeDelay = Duration.zero;
      await t.run(const Duration(seconds: 25));
      await label(t, {'orderId': id, 'awb': null, 'remarks': null});
      await waitFor(t, says('Saved $id'));
    });

    screen('a lost video is reported, and its photos do not go to the next parcel', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).deleteSync();
      await tapShutter(t, const Duration(seconds: 3));
      await waitFor(t, find.text('The video was not saved'));
      expect(photos(), hasLength(2), reason: 'evidence is never deleted');

      await t.tap(find.text('Start again'));
      await t.run();
      expect(says('1 of 3'), findsOneWidget);
      expect(find.byType(RetakePill), findsNothing);
    });

    screen('a video the camera did not finish is kept, but the parcel has to be recorded again', CaptureMode.rt,
        (t) async {
      await tapShutter(t, const Duration(seconds: 2));
      File(phone.camera.recordingPath!).writeAsBytesSync(sampleVideo(60000, cutOff: true));
      await tapShutter(t, const Duration(seconds: 3));
      await waitFor(t, find.text('Record this parcel again'));
      expect(videos(), hasLength(1));
    });

    screen('a save that fails leaves everything in Drafts', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      await tapShutter(t, const Duration(seconds: 2));
      final video = File('${phone.drafts.path}/${videos().single}');
      final away = video.renameSync('${phone.root.path}/away.mp4');
      await label(t, {'orderId': id, 'awb': null, 'remarks': null});
      await waitFor(t, find.text('This parcel was not saved'));
      expect(find.text('Try again'), findsNothing, reason: 'nothing left to save');
      away.renameSync(video.path);
      expect(photos(), hasLength(2));

      await t.tap(find.text('Next parcel'));
      await t.run();
      expect(find.byType(RetakePill), findsNothing);
    });

    screen('a save that fails can be tried again, without another label scan', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      await tapShutter(t, const Duration(seconds: 2));
      // A file sits where the order folder has to go.
      final blocker = File('${phone.orders.path}/$id-PK');
      blocker.parent.createSync(recursive: true);
      blocker.writeAsStringSync('x');
      await label(t, {'orderId': id, 'awb': null, 'remarks': null});
      await waitFor(t, find.text('This parcel was not saved'));
      expect(says('stays in Drafts'), findsOneWidget);
      expect(videos(), hasLength(1));
      expect(photos(), hasLength(2));

      await t.tap(find.text('Try again'));
      await waitFor(t, find.text('This parcel was not saved'));
      blocker.deleteSync();
      await t.tap(find.text('Try again'));
      await waitFor(t, says('Saved $id'));
      expect(File('${phone.orders.path}/$id-PK/${id}_PK.mp4').existsSync(), isTrue);
      expect(videos(), isEmpty);
      expect(photos(), isEmpty);
      await waitFor(t, says('1 of 3'));
    });

    screen('file access switched off: the save goes on by itself once it is back', CaptureMode.pk, (t) async {
      await tapShutter(t);
      await tapShutter(t, const Duration(seconds: 2));
      await tapShutter(t, const Duration(seconds: 2));
      FakePhone.android14();
      phone.filesAllowed = false;
      final blocker = File('${phone.orders.path}/$id-PK');
      blocker.parent.createSync(recursive: true);
      blocker.writeAsStringSync('x');
      await label(t, {'orderId': id, 'awb': null, 'remarks': null});
      await waitFor(t, says('All files access'));
      expect(find.text('Open settings'), findsOneWidget);

      t.toBackground();
      await t.run();
      t.toFront();
      await t.run();
      expect(says('All files access'), findsOneWidget, reason: 'nothing was changed there');

      t.toBackground();
      phone.filesAllowed = true;
      blocker.deleteSync();
      t.toFront();
      await waitFor(t, says('Saved $id'));
    });

    screen('too little space: recording is refused; running out of it: stopped and saved', CaptureMode.rt, (t) async {
      phone.freeBytes = 1024 * 1024 * 1024;
      await tapShutter(t);
      expect(phone.camera.isRecording, isFalse);
      expect(says('Make room'), findsOneWidget);

      phone.freeBytes = 40 * 1024 * 1024 * 1024;
      await tapShutter(t);
      expect(phone.camera.isRecording, isTrue);
      phone.freeBytes = 1024 * 1024 * 1024;
      await t.run(const Duration(seconds: 17));
      expect(phone.camera.isRecording, isFalse);
      expect(videos(), hasLength(1));
    });

    screen('an automatic stop also closes the question on screen', CaptureMode.rt, (t) async {
      await tapShutter(t);
      await t.binding.handlePopRoute();
      await t.run(const Duration(milliseconds: 500));
      expect(find.text('Stop recording?'), findsOneWidget);
      phone.freeBytes = 1024 * 1024 * 1024;
      await t.run(const Duration(seconds: 17));
      expect(find.text('Stop recording?'), findsNothing);
      expect(find.byType(LiveCaptureScreen), findsOneWidget);
      expect(videos(), hasLength(1));
      await waitFor(t, find.text('DAMAGED')); // the return goes on with its reason
    });

    screen('camera busy, then free again', CaptureMode.pk, (t) async {
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      await t.run();
      phone.camera.failInitOnce = PlatformException(code: 'cameraNotReadable', message: 'busy');
      await openScreen(t);
      await t.settle(phone);
      expect(find.text('Camera is busy'), findsOneWidget);
      await t.tap(find.text('Try again'));
      await t.run();
      expect(says('1 of 3'), findsOneWidget);
    });

    screen('microphone refused: records without sound and says so', CaptureMode.rt, (t) async {
      Navigator.of(t.element(find.byType(LiveCaptureScreen))).pop();
      await t.run();
      phone.camera.failInitOnce = PlatformException(code: 'AudioAccessDenied', message: 'no');
      await openScreen(t);
      await t.settle(phone);
      expect(says('no sound'), findsOneWidget);
      expect(find.text('Mic off'), findsOneWidget);
      await tapShutter(t);
      expect(phone.camera.isRecording, isTrue);
    }, prefs: {'mic_default_rt': true});
  });

  // ─── Controls ──────────────────────────────────────────────────────────

  screen('one finger does not zoom, two do, and a step is remembered', CaptureMode.rt, (t) async {
    phone.camera.log.clear();
    await t.dragFrom(const Offset(196, 400), const Offset(0, -120));
    await t.run(const Duration(milliseconds: 300));
    expect(phone.camera.log.where((l) => l.startsWith('zoom')), isEmpty);

    final a = await t.startGesture(const Offset(180, 400));
    final b = await t.startGesture(const Offset(220, 400));
    await a.moveBy(const Offset(-20, 0));
    await b.moveBy(const Offset(20, 0));
    await a.moveBy(const Offset(-10, 0));
    await b.moveBy(const Offset(10, 0));
    await a.up();
    await b.up();
    await t.run(const Duration(milliseconds: 300));
    expect(phone.camera.log.where((l) => l.startsWith('zoom')), isNotEmpty);
    expect(find.textContaining(RegExp(r'^\d\.\d×$')), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.get('zoom_default_rt'), isNull);

    await t.tap(find.bySemanticsLabel('Zoom 3x'));
    await t.run(const Duration(milliseconds: 300));
    expect(phone.camera.log.last, 'zoom:3.0');
    expect(prefs.getInt('zoom_default_rt'), 2);
  });

  screen('the phone is silent while recording and set back afterwards', CaptureMode.rt, (t) async {
    phone.dndFilter = 2;
    await tapShutter(t, const Duration(seconds: 2));
    expect(phone.dndFilter, 3);
    await tapShutter(t, const Duration(seconds: 2));
    expect(phone.dndFilter, 2);
  });

  screen('the display stays on while recording; idle for five minutes it may go off', CaptureMode.rt, (t) async {
    expect(phone.wakelock.on, isTrue);
    await t.pump(const Duration(minutes: 5, seconds: 1));
    expect(phone.wakelock.on, isFalse);
    await tapShutter(t, const Duration(seconds: 2));
    expect(phone.wakelock.on, isTrue);
    await t.pump(const Duration(minutes: 6));
    expect(phone.wakelock.on, isTrue);
  });

  screen('going to the background and back is told apart from a whole video', CaptureMode.rt, (t) async {
    await tapShutter(t, const Duration(seconds: 2));
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1100)));
    for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await t.run(const Duration(milliseconds: 500));
    expect(says('in the background'), findsOneWidget);
    expect(phone.camera.isRecording, isTrue);
  });
}

/// Files are really written, so how long something takes is not fixed.
Future<void> waitFor(WidgetTester t, Finder finder) async {
  await t.waitFor(finder);
  // A message shows on two screens while one slides out.
  expect(finder, findsWidgets);
  // Let it slide in; the QC sheet does not answer at once either.
  await t.run(const Duration(milliseconds: 700));
}

Future<void> openScreen(WidgetTester t) async {
  await t.tap(find.text('open'));
  await t.run(const Duration(seconds: 2));
}
