import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/screens/settings_screen.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('sections are General, Packing (PK), Returns (RT), Storage & log, About', (tester) async {
    await open(tester);
    for (final t in ['General', 'Packing (PK)', 'Returns (RT)', 'Storage & log', 'About & Updates']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Capture & QC'), findsNothing);
    expect(find.text('Camera'), findsNothing);
  });

  testWidgets('Packing has its own countdown + start-video rows, not the RT save rule', (tester) async {
    await open(tester);
    await openSection(tester, 'Packing (PK)');
    for (final t in ['Frame ratio', 'Default zoom', 'Microphone', 'Photo countdown', 'Start video after photos',
        'Label scanner', 'Auto scan', 'Auto scan delay', 'Auto save after scan']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Save needs'), findsNothing);
    expect(find.text('Return images by QC'), findsNothing);
  });

  testWidgets('Returns has its own countdown + the save rule', (tester) async {
    await open(tester);
    await openSection(tester, 'Returns (RT)');
    for (final t in ['Frame ratio', 'Default zoom', 'Microphone', 'Photo countdown', 'Return images by QC',
        'Save needs', 'Label scanner', 'Auto scan', 'Auto scan delay', 'Auto save after scan']) {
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
    expect(find.textContaining('photos 5s'), findsOneWidget);
    expect(find.textContaining('photos manual'), findsOneWidget);
  });
}
