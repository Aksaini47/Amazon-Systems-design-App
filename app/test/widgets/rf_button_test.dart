import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/widgets/rf_button.dart';

/// The buttons are used one-handed, with a parcel in the other hand: every one
/// must be easy to hit and must not act twice or while it is off.
void main() {
  Future<void> show(WidgetTester t, Widget child, {double textScale = 1}) => t.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(body: Center(child: child)),
        ),
      ));

  testWidgets('every control is at least 48 dp to touch, however small it looks', (t) async {
    var taps = 0;
    void tap() => taps++;
    await show(
      t,
      Column(mainAxisSize: MainAxisSize.min, children: [
        RfButton.secondary(label: 'Small', size: RfButtonSize.small, onPressed: tap),
        RfButton.primary(label: 'Medium', onPressed: tap),
        RfChip(label: '1x', active: false, onPressed: tap),
        RfIconButton(icon: Icons.close_rounded, tooltip: 'Close', onPressed: tap),
      ]),
    );
    for (final f in [
      find.widgetWithText(RfButton, 'Small'),
      find.widgetWithText(RfButton, 'Medium'),
      find.byType(RfChip),
      find.byType(RfIconButton),
    ]) {
      final box = t.getRect(f);
      expect(box.height, greaterThanOrEqualTo(48), reason: '$f');
      expect(box.width, greaterThanOrEqualTo(48), reason: '$f');
      await t.tapAt(box.topCenter + const Offset(0, 1)); // the edge counts too
      await t.pump();
    }
    expect(taps, 4);
  });

  testWidgets('off or busy: takes no taps; busy says so with a spinner', (t) async {
    await show(t, const RfButton.primary(label: 'Save'));
    await t.tap(find.text('Save'));
    expect(find.byType(CircularProgressIndicator), findsNothing);

    var taps = 0;
    await show(t, RfButton.primary(label: 'Save', busy: true, onPressed: () => taps++));
    await t.tap(find.text('Save'));
    expect(taps, 0);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('a button that is switched off under the finger does not stay pressed', (t) async {
    double scale() => t.widget<AnimatedScale>(find.byType(AnimatedScale)).scale;
    await show(t, RfButton.primary(label: 'Save', onPressed: () {}));
    final finger = await t.startGesture(t.getCenter(find.text('Save')));
    await t.pump(const Duration(milliseconds: 200));
    expect(scale(), lessThan(1));
    await show(t, const RfButton.primary(label: 'Save'));
    expect(scale(), 1);
    await finger.up();
  });

  testWidgets('segments: equal halves, the chosen one is not chosen again', (t) async {
    final chosen = <String>[];
    Widget segments(String selected) => SizedBox(
          width: 300,
          child: RfSegments(
            options: const [
              (value: 'a', label: 'Orders', icon: null),
              (value: 'b', label: 'Raw log with a very long name', icon: Icons.notes_rounded),
            ],
            selected: selected,
            onChanged: chosen.add,
          ),
        );
    await show(t, segments('a'), textScale: 1.6);
    expect(t.takeException(), isNull);
    await t.tap(find.text('Orders'));
    expect(chosen, isEmpty);
    await t.tapAt(t.getRect(find.byType(RfSegments<String>)).topRight - const Offset(40, -1));
    expect(chosen, ['b']);

    final handle = t.ensureSemantics();
    expect(t.getSemantics(find.text('Orders')), isSemantics(isSelected: true, isButton: true));
    expect(t.getSemantics(find.textContaining('Raw log')), isSemantics(isSelected: false, isButton: true));
    handle.dispose();
  });
}
