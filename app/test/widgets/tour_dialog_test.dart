import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/screens/tour_dialog.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';

void main() {
  testWidgets('tour: Next, Back, Skip and Start, also on a small phone with large text', (t) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MaterialApp(
      theme: buildRfTheme(),
      home: Builder(
        builder: (context) => TextButton(onPressed: () => TourDialog.show(context), child: const Text('open')),
      ),
    ));
    final open = find.text('open');
    await t.tap(open);
    await t.pumpAndSettle();

    expect(find.text('Welcome to RF Logger'), findsOneWidget);
    expect(find.text('Back'), findsNothing);
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.text('Welcome to RF Logger'), findsNothing);
    await t.tap(find.text('Back'));
    await t.pumpAndSettle();
    expect(find.text('Welcome to RF Logger'), findsOneWidget);
    await t.tap(find.text('Skip'));
    await t.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);

    await t.tap(open);
    await t.pumpAndSettle();
    while (find.text('Start').evaluate().isEmpty) {
      await t.tap(find.text('Next'));
      await t.pumpAndSettle();
    }
    expect(find.text('Skip').hitTestable(), findsNothing);
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });
}
