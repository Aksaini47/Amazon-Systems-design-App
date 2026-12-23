import 'dart:io';

import 'package:camera/camera.dart' show XFile;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/screens/photo_capture_screen.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/widgets/capture_chrome.dart';

import '../support/fake_platforms.dart';

/// The one-photo camera of the Gallery: "add photo" and "replace photo".
void main() {
  late FakePhone phone;
  XFile? taken;
  var closed = false;

  Future<void> openScreen(WidgetTester t) async {
    taken = null;
    closed = false;
    await t.tap(find.text('open'));
    await t.run(const Duration(milliseconds: 1500));
    await t.settle(phone);
  }

  void screen(String name, Future<void> Function(WidgetTester t) body) {
    testWidgets(name, (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(392, 850);
      addTearDown(t.view.reset);
      phone = FakePhone.install();
      await t.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              taken = await Navigator.of(context).push<XFile>(
                MaterialPageRoute(builder: (_) => const PhotoCaptureScreen(title: 'Product front')),
              );
              closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ));
      await openScreen(t);
      await body(t);
      await t.pumpWidget(const SizedBox());
      await t.run();
      expect(phone.camera.open, isEmpty, reason: 'the camera must be let go of');
    });
  }

  List<String> cached() => [for (final f in phone.cache.listSync()) f.path.replaceAll(r'\', '/')];
  final shutter = find.byType(RfShutterButton);
  Future<void> shoot(WidgetTester t, [Duration wait = const Duration(seconds: 1)]) async {
    await t.tap(shutter);
    await t.run(wait);
    await t.settle(phone);
  }

  screen('take, look, take again, use: only the photo that is used stays', (t) async {
    expect(find.text('Product front'), findsOneWidget);
    await shoot(t);
    expect(find.text('Is it sharp and complete?'), findsOneWidget);
    expect(cached(), hasLength(1));

    await t.tap(find.text('Retake'));
    await t.run();
    expect(cached(), isEmpty);
    expect(shutter, findsOneWidget);
    await shoot(t);
    await t.tap(find.text('Use photo'));
    await t.run();
    expect(closed, isTrue);
    expect(File(taken!.path).existsSync(), isTrue);
    expect(cached(), hasLength(1));
  });

  screen('closing without a choice throws the photo away', (t) async {
    await shoot(t);
    await t.binding.handlePopRoute();
    await t.run();
    expect(closed, isTrue);
    expect(taken, isNull);
    expect(cached(), isEmpty);
  });

  screen('a double tap or both volume keys take one photo', (t) async {
    phone.camera.photoDelay = const Duration(milliseconds: 400);
    await t.tap(shutter);
    await t.tap(shutter);
    await FakePhone.pressVolume(1);
    await FakePhone.pressVolume(2);
    await t.run(const Duration(seconds: 2));
    await t.settle(phone);
    expect(phone.camera.log.where((l) => l == 'photo'), hasLength(1));
    expect(find.text('Use photo'), findsOneWidget);
  });

  screen('leaving while the photo is still being taken', (t) async {
    phone.camera.photoDelay = const Duration(seconds: 1);
    await t.tap(shutter);
    await t.run(const Duration(milliseconds: 200));
    await t.tap(find.byTooltip('Cancel'));
    await t.run(const Duration(seconds: 2));
    expect(closed, isTrue);
    expect(cached(), isEmpty);
  });

  screen('a photo that fails can be taken again', (t) async {
    phone.camera.failPhotos = 1;
    await shoot(t);
    expect(find.textContaining('did not work'), findsOneWidget);
    await shoot(t);
    expect(find.text('Use photo'), findsOneWidget);
  });

  screen('a camera that does not answer is opened afresh, with the zoom and light that were on', (t) async {
    await t.tap(find.bySemanticsLabel('Zoom 3x'));
    for (final label in ['Flash off', 'Auto flash']) {
      await t.tap(find.text(label));
      await t.run(const Duration(milliseconds: 200));
    }
    phone.camera.hangPhoto = true;
    await shoot(t, const Duration(seconds: 12));
    expect(find.textContaining('did not work'), findsOneWidget);
    expect(phone.camera.log, containsAllInOrder(['create:1', 'dispose:1', 'create:2', 'flash:off', 'zoom:3.0', 'flash:torch']));
    phone.camera.hangPhoto = false;
    await shoot(t);
    expect(find.text('Use photo'), findsOneWidget);
  });

  screen('camera not allowed: it opens by itself after it was allowed in the settings', (t) async {
    Navigator.of(t.element(find.byType(PhotoCaptureScreen))).pop();
    await t.run();
    phone.cameraAllowed = false;
    phone.camera.failInitOnce = PlatformException(code: 'CameraAccessDenied', message: 'no');
    await openScreen(t);
    expect(find.text('Camera is not allowed'), findsOneWidget);
    await t.tap(find.text('Open settings'));
    await t.run(const Duration(milliseconds: 300));
    expect(phone.calls, contains('flutter.baseflow.com/permissions/methods.openAppSettings'));

    void app(AppLifecycleState s) => t.binding.handleAppLifecycleStateChanged(s);
    app(AppLifecycleState.inactive);
    app(AppLifecycleState.resumed);
    await t.run();
    expect(find.text('Camera is not allowed'), findsOneWidget, reason: 'nothing was changed there');

    phone.cameraAllowed = true;
    app(AppLifecycleState.inactive);
    app(AppLifecycleState.resumed);
    await t.run();
    expect(shutter, findsOneWidget);
    expect(find.text('Camera is not allowed'), findsNothing);
  });

  screen('the flash button goes round off, auto and light', (t) async {
    phone.camera.log.clear();
    for (final label in ['Auto flash', 'Light on', 'Flash off']) {
      await t.tap(find.byType(CameraPillButton));
      await t.run(const Duration(milliseconds: 200));
      expect(find.text(label), findsOneWidget);
    }
    expect(phone.camera.log, ['flash:auto', 'flash:torch', 'flash:off']);
  });
}
