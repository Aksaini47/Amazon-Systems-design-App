import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/home_screen.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Home screen: one block per seller account (Badeja Enterprises, MobiFix
/// Traders), each with its own Pack (PK) and Unpack (RT) button — four in all
/// (Sir, 2026-12-10).
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const HomeScreen()));
    // Let the screen's 800 ms start-up timers (changelog / tour) run out.
    await tester.pump(const Duration(seconds: 2));
  }

  testWidgets('four buttons: both accounts, each with Pack and Unpack', (tester) async {
    await open(tester);
    for (final a in SellerAccount.values) {
      expect(find.text(a.label), findsOneWidget);
      expect(find.byKey(ValueKey('home_${a.name}_pk')), findsOneWidget);
      expect(find.byKey(ValueKey('home_${a.name}_rt')), findsOneWidget);
    }
    expect(find.text('PK Mode · Pack'), findsNWidgets(2));
    expect(find.text('RT Mode · Unpack'), findsNWidgets(2));
  });

  testWidgets('the account name sits above its own two buttons', (tester) async {
    await open(tester);
    final badeja = tester.getTopLeft(find.text('Badeja Enterprises')).dy;
    final mobifix = tester.getTopLeft(find.text('MobiFix Traders')).dy;
    final badejaPk = tester.getTopLeft(find.byKey(const ValueKey('home_badeja_pk'))).dy;
    final badejaRt = tester.getTopLeft(find.byKey(const ValueKey('home_badeja_rt'))).dy;
    final mobifixPk = tester.getTopLeft(find.byKey(const ValueKey('home_mobifix_pk'))).dy;
    expect(badeja, lessThan(badejaPk));
    expect(badejaRt, lessThan(mobifix), reason: 'Badeja block ends before MobiFix starts');
    expect(mobifix, lessThan(mobifixPk));
  });

  testWidgets('the last account used is remembered for the volume keys', (tester) async {
    SharedPreferences.setMockInitialValues({'last_seller_account': 'mobifix'});
    await open(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('volume keys'), findsOneWidget);
    // The marker sits in MobiFix's header row, not Badeja's.
    final marker = tester.getTopLeft(find.text('volume keys')).dy;
    final mobifix = tester.getTopLeft(find.text('MobiFix Traders')).dy;
    final badeja = tester.getTopLeft(find.text('Badeja Enterprises')).dy;
    expect((marker - mobifix).abs(), lessThan((marker - badeja).abs()));
  });
}
