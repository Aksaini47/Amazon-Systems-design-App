import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/screens/home_screen.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Home screen: just the two mode buttons. There is no account choice here -
/// the account is a placeholder in meta.json for the office-PC script.
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('two buttons: PK Mode and RT Mode, no account buttons', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const HomeScreen()));
    // Let the screen's 800 ms start-up timers (changelog / tour) run out.
    await tester.pump(const Duration(seconds: 2));

    expect(find.text('PK Mode'), findsOneWidget);
    expect(find.text('RT Mode'), findsOneWidget);
    expect(find.textContaining('Badeja'), findsNothing);
    expect(find.textContaining('MobiFix'), findsNothing);
  });
}
