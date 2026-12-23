import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/settings_screen.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

class _FakePicker extends FilePicker {
  String? answer;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async =>
      answer;
}

/// Sir, 2026-12-04: settings arranged by mode, every choice adjustable.
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2800);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const SettingsScreen()));
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> openSection(WidgetTester tester, String title) async {
    await tester.tap(find.text(title));
    // Two frames: one starts the unfolding, one ends it.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('sections are General, Packing (PK), Returns (RT), Storage & log, About', (tester) async {
    await open(tester);
    for (final t in ['General', 'Packing (PK)', 'Returns (RT)', 'Storage & log', 'About & updates']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Capture & QC'), findsNothing);
    expect(find.text('Camera'), findsNothing);
  });

  testWidgets('Packing has its own countdown + start-video rows, not the RT save rule', (tester) async {
    await open(tester);
    await openSection(tester, 'Packing (PK)');
    for (final t in ['Frame ratio', 'Default zoom', 'Microphone', 'Photo countdown', 'Start video after photos',
        'Label scanner', 'Auto scan', 'Auto save after scan']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Auto scan delay'), findsNothing, reason: 'auto scan is off');
    expect(find.text('Save needs'), findsNothing);
    expect(find.text('Return images by QC'), findsNothing);
  });

  testWidgets('Returns has its own countdown + the save rule', (tester) async {
    await open(tester);
    await openSection(tester, 'Returns (RT)');
    for (final t in ['Frame ratio', 'Default zoom', 'Microphone', 'Photo countdown', 'Return images by QC',
        'Save needs', 'Label scanner', 'Auto scan', 'Auto save after scan']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Start video after photos'), findsNothing);
    expect(find.text('Either one'), findsOneWidget, reason: 'default rule: Order ID or AWB');
  });

  testWidgets('General holds what is shared by both modes', (tester) async {
    await open(tester);
    await openSection(tester, 'General');
    for (final t in ['Resolution', 'Frame rate', 'Shutter sounds', 'Photo timestamp', 'Do Not Disturb while recording']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
  });

  testWidgets('the header summary shows each mode\'s countdown', (tester) async {
    SharedPreferences.setMockInitialValues({'capture_countdown_pk': 5, 'capture_countdown_rt': 0});
    await open(tester);
    expect(find.textContaining('Photos after 5 s'), findsOneWidget);
    expect(find.textContaining('Photos by tap'), findsOneWidget);
  });

  testWidgets('the delay row shows only with auto scan on', (tester) async {
    SharedPreferences.setMockInitialValues({'auto_label_scan_pk': true});
    await open(tester);
    await openSection(tester, 'Packing (PK)');
    expect(find.text('Auto scan delay'), findsOneWidget);
  });

  testWidgets('a tap anywhere on a switch row toggles it', (tester) async {
    FakePhone.install(); // sounds off
    await open(tester);
    await tester.run();
    await openSection(tester, 'General');

    await tester.tap(find.text('Shutter sounds'));
    await tester.run();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('sound'), isTrue);
  });

  testWidgets('Do Not Disturb shows off until allowed, and a tap asks for access', (tester) async {
    final phone = FakePhone.install(prefs: {'dnd_prompt_skipped': true})..dndGranted = false;
    await open(tester);
    await tester.run();
    await openSection(tester, 'General');
    bool shown() => tester
        .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Do Not Disturb while recording'))
        .value;
    expect(find.text('Not allowed yet. Tap to allow.'), findsOneWidget);
    expect(shown(), isFalse);

    await tester.tap(find.text('Do Not Disturb while recording'));
    await tester.run();
    expect(phone.calls, contains('com.repairfully.camera/dnd.openSettings'));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('dnd_prompt_skipped'), isNull);

    phone.dndGranted = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.run();
    expect(find.text('Not allowed yet. Tap to allow.'), findsNothing);
    expect(shown(), isTrue);
  });

  testWidgets('Restore defaults asks first and keeps the storage folder', (tester) async {
    final phone = FakePhone.install(prefs: {'capture_countdown_pk': 10});
    await open(tester);
    await tester.run();
    final prefs = await SharedPreferences.getInstance();

    await tester.tap(find.text('Restore defaults'));
    await tester.run();
    expect(find.text('Restore defaults?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.run();
    expect(prefs.getInt('capture_countdown_pk'), 10);

    await tester.tap(find.text('Restore defaults'));
    await tester.run();
    await tester.tap(find.text('Restore'));
    await tester.run(const Duration(seconds: 2));
    expect(prefs.getInt('capture_countdown_pk'), isNull);
    expect(prefs.getString('storage_path'), phone.storage.path);
  });

  group('storage folder', () {
    late _FakePicker picker;
    late FakePhone phone;

    Future<void> openStorage(WidgetTester tester) async {
      phone = FakePhone.install();
      picker = _FakePicker();
      FilePicker.platform = picker;
      await open(tester);
      await tester.run();
      await openSection(tester, 'Storage & log');
    }

    Future<void> pick(WidgetTester tester, String path, {int seconds = 10}) async {
      picker.answer = path;
      await tester.tap(find.text('Storage location'));
      // Several real file operations, one per pumped step.
      await tester.run(Duration(seconds: seconds));
    }

    Future<String?> stored() async => (await SharedPreferences.getInstance()).getString('storage_path');

    testWidgets('"/" and a folder that cannot be written are refused', (tester) async {
      await openStorage(tester);
      final blocker = File('${phone.root.path}/not_a_folder')..writeAsStringSync('x');

      for (final path in ['/', blocker.path]) {
        await pick(tester, path, seconds: 2); // while the message is up
        expect(find.textContaining('Orders cannot be saved in that folder'), findsOneWidget, reason: path);
        expect(await stored(), phone.storage.path, reason: path);
      }
    });

    testWidgets('warns how much stays in the old folder before changing', (tester) async {
      await openStorage(tester);
      Directory('${phone.orders.path}/402-1111111-1111111-PK').createSync(recursive: true);
      File('${phone.orders.path}/402-1111111-1111111-PK/video.mp4').writeAsBytesSync(sampleVideo(70000));
      phone.drafts.createSync(recursive: true);
      File('${phone.drafts.path}/${FileNamingService.draftVideoName(CaptureMode.rt, DateTime(2026, 12, 20), 'sdraft0001')}')
          .writeAsBytesSync(sampleVideo(70000));
      final next = '${phone.root.path}/Other';

      await pick(tester, next);
      expect(find.textContaining('1 order and 1 draft stay in the old folder'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.run();
      expect(await stored(), phone.storage.path);

      await pick(tester, next);
      await tester.tap(find.text('Change'));
      await tester.run();
      expect(await stored(), next);
    });

    testWidgets('an empty old folder changes without a question', (tester) async {
      await openStorage(tester);
      final next = '${phone.root.path}/Other';

      await pick(tester, next);

      expect(find.text('Change storage folder?'), findsNothing);
      expect(await stored(), next);
    });
  });
}
