import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/barcode_save_popup.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/widgets/rf_button.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

/// The popup's SAVE gate: an RT save needs a valid Order ID AND an AWB of at
/// least 12 digits, no maximum (a faded return label once got an AWB two
/// characters short saved); PK keeps
/// the open rule. The camera, scanner and storage plugins are absent in a test
/// — the popup shrugs that off and still renders its fields, which is all this
/// needs.
void main() {
  const orderId = '40712345671234567'; // typed as digits → 407-1234567-1234567

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FakePhone.withoutCamera();
  });

  Future<void> open(WidgetTester tester, CaptureMode mode) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildRfTheme(),
      // TEXT mode: the barcode reader's plugin does not exist in a test.
      home: BarcodeSavePopup(mode: mode, startInBarcodeMode: false),
    ));
    // The app gives the camera before this one a moment to close, and only then
    // finds out that there is none here.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  Finder orderField() => find.byType(TextField).at(0);
  Finder awbField() => find.byType(TextField).at(1);

  bool saveEnabled(WidgetTester tester) =>
      tester.widget<RfButton>(find.widgetWithText(RfButton, 'Save')).onPressed != null;

  Future<void> type(WidgetTester tester, Finder field, String text) async {
    await tester.enterText(field, text);
    await tester.pump();
  }

  /// Lets a tapped SAVE close the popup: it waits up to 3 s for the names of
  /// the saved orders (they never come here, there is no storage), then takes a
  /// few frames.
  Future<void> closed(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
  }

  /// Moves focus out of whichever field is being typed in.
  Future<void> leaveField(WidgetTester tester) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.pump();
  }

  group('RT', () {
    testWidgets('a blank tracking ID can be saved - an Order ID is all it takes', (tester) async {
      await open(tester, CaptureMode.rt);
      expect(saveEnabled(tester), isFalse, reason: 'no Order ID yet');
      await type(tester, orderField(), orderId);
      expect(tester.widget<TextField>(orderField()).controller!.text, '407-1234567-1234567');
      expect(saveEnabled(tester), isTrue);
      expect(find.textContaining('at least 12 needed'), findsNothing);
    });

    testWidgets('typing in the tracking ID brings the digit rule in; clearing it lifts it',
        (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      await type(tester, awbField(), '12345');
      expect(saveEnabled(tester), isFalse);
      expect(find.text('AWB: 5 digits, at least 12 needed.'), findsOneWidget);
      await type(tester, awbField(), '');
      expect(saveEnabled(tester), isTrue);
      expect(find.textContaining('at least 12 needed'), findsNothing);
    });

    testWidgets('an AWB under 12 digits blocks SAVE and says how many were entered', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);

      await type(tester, awbField(), '1234567890'); // the incident: 2 digits short
      expect(saveEnabled(tester), isFalse);
      expect(find.text('AWB: 10 digits, at least 12 needed.'), findsOneWidget);

      await type(tester, awbField(), '12345678901');
      expect(saveEnabled(tester), isFalse);
      expect(find.textContaining('At least 12 digits needed'), findsNothing,
          reason: 'no red text under a field that is still being typed in');
      await leaveField(tester);
      expect(find.text('At least 12 digits needed (11 now)'), findsOneWidget);
    });

    testWidgets('12 digits unlock SAVE; losing a digit locks it again', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);

      await type(tester, awbField(), '123456789012');
      expect(saveEnabled(tester), isTrue);
      expect(find.textContaining('at least 12 needed'), findsNothing);

      await type(tester, awbField(), '12345678901');
      expect(saveEnabled(tester), isFalse);
    });

    testWidgets('a valid AWB does not save a bad Order ID', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, awbField(), '123456789012');
      await type(tester, orderField(), '99912345671234567'); // prefix 999 is not Amazon's
      expect(saveEnabled(tester), isFalse);
      expect(find.text('No Order ID starts with 999'), findsOneWidget);
    });

    testWidgets('the AWB field keeps letters + digits in CAPITALS and drops the rest - once you leave it', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, awbField(), 'ek-123 456 789in');
      await leaveField(tester);
      expect(tester.widget<TextField>(awbField()).controller!.text, 'EK123456789IN');
    });

    // Voice typing (Sir, 2026-12-12): Android restarts the keyboard when the app
    // changes text the keyboard just sent, and that switches Gboard's mic off. So
    // while a field is in use its text is left exactly as typed / dictated.
    testWidgets('dictation-safe: the AWB is not rewritten while it is being typed', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, awbField(), 'ek 1234 5678');
      expect(tester.widget<TextField>(awbField()).controller!.text, 'ek 1234 5678',
          reason: 'spaces and lower case stay until the field is left');
    });

    testWidgets('dictation-safe: no hyphens are inserted into an unfinished Order ID', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), '4071');
      expect(tester.widget<TextField>(orderField()).controller!.text, '4071');
      await type(tester, orderField(), '407 1234 567');
      expect(tester.widget<TextField>(orderField()).controller!.text, '407 1234 567');
    });

    testWidgets('leaving the Order ID field tidies it', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), '407 1234 567');
      await leaveField(tester);
      expect(tester.widget<TextField>(orderField()).controller!.text, '407-1234567');
    });

    testWidgets('a finished Order ID gets its hyphens by itself', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), '407 1234567 1234567');
      await tester.pump();
      expect(tester.widget<TextField>(orderField()).controller!.text, '407-1234567-1234567');
    });

    testWidgets('spoken AWB digits (spaces, lower case) already count: SAVE is on without leaving the field',
        (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      await type(tester, awbField(), '1234 5678 9012');
      expect(saveEnabled(tester), isTrue);
      await type(tester, awbField(), 'ek 123456789 in');
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('SAVE hands back the tidy Order ID and AWB, whatever the fields showed', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      Map<String, String?>? result;
      await tester.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push<Map<String, String?>>(
              MaterialPageRoute(builder: (_) => const BarcodeSavePopup(mode: CaptureMode.rt, startInBarcodeMode: false)),
            ),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await type(tester, orderField(), '407 1234567 1234567');
      await type(tester, awbField(), 'ek 123456789 in');
      await tester.tap(find.widgetWithText(RfButton, 'Save'));
      await closed(tester);
      expect(result, isNotNull);
      expect(result!['orderId'], '407-1234567-1234567');
      expect(result!['awb'], 'EK123456789IN');
    });

    testWidgets('the 5 lettered courier formats save, an unknown lettered code does not', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      for (final awb in ['EK123456789IN', 'X12345678', 'SF12345678AB', 'FMPC1234567890', 'XB123456789012']) {
        await type(tester, awbField(), awb);
        expect(saveEnabled(tester), isTrue, reason: awb);
      }
      await type(tester, awbField(), 'ABC12345');
      expect(saveEnabled(tester), isFalse);
      await leaveField(tester);
      expect(find.textContaining('12 or more digits, or an India Post'), findsOneWidget);
    });

    testWidgets('13, 14 and 20 digit AWBs save too - only a short one is blocked', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      for (final awb in ['1234567890123', '12345678901234', '12345678901234567890']) {
        await type(tester, awbField(), awb);
        expect(saveEnabled(tester), isTrue, reason: '${awb.length} digits');
        expect(find.textContaining('at least 12 needed'), findsNothing);
      }
    });
  });

  group('RT: Order ID or AWB, either one (Sir, 2026-12-04)', () {
    testWidgets('a valid AWB alone saves, with the Order ID left blank', (tester) async {
      await open(tester, CaptureMode.rt);
      expect(saveEnabled(tester), isFalse, reason: 'nothing yet');
      await type(tester, awbField(), '123456789012');
      expect(saveEnabled(tester), isTrue);
      expect(find.text('Order ID (or AWB)'), findsOneWidget);
    });

    testWidgets('a lettered courier AWB alone saves too; a short one does not', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, awbField(), 'EK123456789IN');
      expect(saveEnabled(tester), isTrue);
      await type(tester, awbField(), '12345');
      expect(saveEnabled(tester), isFalse);
    });

    testWidgets('a half-typed or wrong Order ID still blocks, even beside a valid AWB', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, awbField(), '123456789012');
      await type(tester, orderField(), '4071234');
      expect(saveEnabled(tester), isFalse);
      await type(tester, orderField(), '');
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('the Order ID alone still saves', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('SAVE with only the AWB hands back the AWB as the order name', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      Map<String, String?>? result;
      await tester.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push<Map<String, String?>>(
              MaterialPageRoute(builder: (_) => const BarcodeSavePopup(mode: CaptureMode.rt, startInBarcodeMode: false)),
            ),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await type(tester, awbField(), '123456789012');
      await tester.tap(find.widgetWithText(RfButton, 'Save'));
      await closed(tester);
      expect(result, isNotNull, reason: 'the popup closed with a result');
      expect(result!['orderId'], '123456789012');
      expect(result!['awb'], '123456789012');
      expect(result!['idSource'], 'awb');
    });

    testWidgets('a remarks box sits right under the AWB field, RT only', (tester) async {
      await open(tester, CaptureMode.rt);
      final remarks = find.byKey(const ValueKey('remarks_field'));
      expect(remarks, findsOneWidget);
      final awbBottom = tester.getBottomLeft(awbField()).dy;
      final remarksTop = tester.getTopLeft(remarks).dy;
      expect(remarksTop, greaterThan(awbBottom), reason: 'below the AWB field');
      expect(remarksTop - awbBottom, lessThan(80), reason: 'right under it, nothing between');
      expect(find.text('Remarks (optional)'), findsOneWidget);
    });

    testWidgets('the remarks box does not exist in PK', (tester) async {
      await open(tester, CaptureMode.pk);
      expect(find.byKey(const ValueKey('remarks_field')), findsNothing);
    });

    testWidgets('remarks are optional and never block SAVE', (tester) async {
      await open(tester, CaptureMode.rt);
      await type(tester, orderField(), orderId);
      expect(saveEnabled(tester), isTrue);
      await type(tester, find.byKey(const ValueKey('remarks_field')), 'box was empty');
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('all three fields open the full Gboard (suggestions + voice), not the restricted one',
        (tester) async {
      await open(tester, CaptureMode.rt);
      for (final f in [orderField(), awbField(), find.byKey(const ValueKey('remarks_field'))]) {
        final tf = tester.widget<TextField>(f);
        expect(tf.keyboardType, isNot(TextInputType.visiblePassword));
        expect(tf.enableSuggestions, isTrue, reason: 'suggestions off = no mic strip');
      }
      expect(tester.widget<TextField>(find.byKey(const ValueKey('remarks_field'))).keyboardType,
          TextInputType.multiline);
      // A tracking number must not be "corrected" into a word.
      expect(tester.widget<TextField>(orderField()).autocorrect, isFalse);
      expect(tester.widget<TextField>(awbField()).autocorrect, isFalse);
    });

    testWidgets('PK fields also get the full keyboard', (tester) async {
      await open(tester, CaptureMode.pk);
      for (final f in [orderField(), awbField()]) {
        final tf = tester.widget<TextField>(f);
        expect(tf.keyboardType, isNot(TextInputType.visiblePassword));
        expect(tf.enableSuggestions, isTrue);
      }
    });

    testWidgets('SAVE hands the remarks back with the order (whitespace squeezed)', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      Map<String, String?>? result;
      await tester.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push<Map<String, String?>>(
              MaterialPageRoute(builder: (_) => const BarcodeSavePopup(mode: CaptureMode.rt, startInBarcodeMode: false)),
            ),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await type(tester, orderField(), orderId);
      await type(tester, find.byKey(const ValueKey('remarks_field')), '  screen is  a different\nmodel  ');
      await tester.tap(find.widgetWithText(RfButton, 'Save'));
      await closed(tester);
      expect(result, isNotNull);
      expect(result!['remarks'], 'screen is a different model');
    });

    testWidgets('no remarks typed: the result has no remarks key', (tester) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      Map<String, String?>? result;
      await tester.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push<Map<String, String?>>(
              MaterialPageRoute(builder: (_) => const BarcodeSavePopup(mode: CaptureMode.rt, startInBarcodeMode: false)),
            ),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await type(tester, orderField(), orderId);
      await tester.tap(find.widgetWithText(RfButton, 'Save'));
      await closed(tester);
      expect(result, isNotNull);
      expect(result!.containsKey('remarks'), isFalse);
    });

    testWidgets('the setting "Order ID" brings the old rule back: an AWB alone does not save', (tester) async {
      SharedPreferences.setMockInitialValues({'rt_save_rule': 'orderIdRequired'});
      await open(tester, CaptureMode.rt);
      await tester.pump(const Duration(milliseconds: 100));
      await type(tester, awbField(), '123456789012');
      expect(saveEnabled(tester), isFalse);
      expect(find.text('Order ID'), findsOneWidget);
      await type(tester, orderField(), orderId);
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('PK never takes an AWB alone', (tester) async {
      await open(tester, CaptureMode.pk);
      await type(tester, awbField(), '123456789012');
      expect(saveEnabled(tester), isFalse);
    });
  });

  group('website order id RF-YYMMDD-NNNN', () {
    testWidgets('typed digits after the RF- shortcut make a saveable order id (RT, blank tracking)',
        (tester) async {
      await open(tester, CaptureMode.rt);
      await tester.tap(find.text('RF-'));
      await tester.pump();
      expect(tester.widget<TextField>(orderField()).controller!.text, 'RF-');
      expect(saveEnabled(tester), isFalse);

      await type(tester, orderField(), 'RF-2611040004');
      expect(tester.widget<TextField>(orderField()).controller!.text, 'RF-261104-0004');
      expect(saveEnabled(tester), isTrue, reason: 'no Amazon prefix gate for the website id');
      expect(find.textContaining('No Order ID starts with'), findsNothing);
    });

    testWidgets('a full id with an impossible date stays unsaveable and says why', (tester) async {
      await open(tester, CaptureMode.pk);
      await type(tester, orderField(), 'RF-2613040004');
      expect(saveEnabled(tester), isFalse);
      expect(find.textContaining('real date'), findsOneWidget);
    });

    testWidgets('Amazon ids keep their prefix gate next to it', (tester) async {
      await open(tester, CaptureMode.pk);
      await type(tester, orderField(), '99912345671234567');
      expect(saveEnabled(tester), isFalse);
      expect(find.text('No Order ID starts with 999'), findsOneWidget);
      await type(tester, orderField(), '40712345671234567');
      expect(saveEnabled(tester), isTrue);
    });
  });

  group('PK', () {
    testWidgets('keeps the open rule: SAVE needs only a valid Order ID', (tester) async {
      await open(tester, CaptureMode.pk);
      expect(saveEnabled(tester), isFalse);
      await type(tester, orderField(), orderId);
      expect(saveEnabled(tester), isTrue, reason: 'no AWB needed');

      await type(tester, awbField(), '12345678901234'); // a 14-digit carrier AWB
      expect(saveEnabled(tester), isTrue);
      expect(find.textContaining('at least 12 needed'), findsNothing);
    });
  });

  // Sir, 2026-11-09 / 2026-12-02: Settings > Capture & QC > Label scanner,
  // chosen separately for PK and RT. Only the OCR side can be opened here -
  // the barcode reader's plugin is absent in a test - which is the side that
  // proves the setting is read at all (the built-in default is barcode).
  group('default label scanner setting', () {
    Future<void> openWith(WidgetTester tester, CaptureMode mode, Map<String, Object> prefs) async {
      SharedPreferences.setMockInitialValues(prefs);
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: BarcodeSavePopup(mode: mode),
      ));
      await tester.pump(const Duration(milliseconds: 200));
    }

    Future<void> expectOcr(WidgetTester tester) async {
      expect(find.text('Scan'), findsOneWidget, reason: 'the controls of the TEXT reader are up');
      await tester.pump(const Duration(milliseconds: 400)); // its camera has failed by then
    }

    testWidgets('PK follows its own setting', (tester) async {
      await openWith(tester, CaptureMode.pk, {'default_scan_method_pk': 'text'});
      await expectOcr(tester);
    });

    testWidgets('RT follows its own setting', (tester) async {
      await openWith(tester, CaptureMode.rt, {'default_scan_method_rt': 'text'});
      await expectOcr(tester);
    });

    testWidgets('the earlier single setting still opens both modes on OCR', (tester) async {
      for (final mode in CaptureMode.values) {
        await openWith(tester, mode, {'default_scan_method': 'text'});
        await expectOcr(tester);
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  // Sir, 2026-12-07: "auto save after scan in RT not working" - every RT label
  // that day carried only the AWB, and the gate still demanded an Order ID.
  group('auto-save rule (labelAutoSaveBlocker)', () {
    String? rule({
      bool settingOn = true,
      bool rt = true,
      bool orderIdValid = false,
      bool awbIsId = false,
      bool awbEmpty = true,
      bool awbNeedsReview = false,
      bool awbOk = true,
      bool conflict = false,
      bool duplicate = false,
      bool graceOver = false,
      bool fieldInUse = false,
      bool remarksTyped = false,
      bool askedToRescan = false,
      bool ordersLoading = false,
      bool ordersUnknown = false,
    }) =>
        labelAutoSaveBlocker(
          settingOn: settingOn,
          rt: rt,
          orderIdValid: orderIdValid,
          awbIsId: awbIsId,
          awbEmpty: awbEmpty,
          awbNeedsReview: awbNeedsReview,
          awbOk: awbOk,
          conflict: conflict,
          duplicate: duplicate,
          graceOver: graceOver,
          fieldInUse: fieldInUse,
          remarksTyped: remarksTyped,
          askedToRescan: askedToRescan,
          ordersLoading: ordersLoading,
          ordersUnknown: ordersUnknown,
        );

    test('the operator goes first: in a field, with remarks or after a rescan it never saves by itself', () {
      expect(rule(orderIdValid: true, awbEmpty: false, fieldInUse: true), 'field_in_use');
      expect(rule(orderIdValid: true, awbEmpty: false, remarksTyped: true), 'remarks_typed');
      expect(rule(orderIdValid: true, awbEmpty: false, askedToRescan: true), 'after_rescan');
      expect(rule(awbIsId: true, awbEmpty: false, graceOver: true, fieldInUse: true), 'field_in_use',
          reason: 'also when the wait for the second id runs out');
    });

    test('nothing is saved before it is known which orders exist', () {
      expect(rule(rt: false, orderIdValid: true, awbEmpty: false, ordersLoading: true), 'orders_loading');
      expect(rule(rt: false, orderIdValid: true, awbEmpty: false, ordersUnknown: true), 'orders_unknown');
    });

    test('RT, AWB only: waits for the Order ID, then saves', () {
      expect(rule(awbIsId: true, awbEmpty: false), 'waiting_second_id');
      expect(rule(awbIsId: true, awbEmpty: false, graceOver: true), isNull);
    });

    test('RT, Order ID only: waits for the AWB, then saves', () {
      expect(rule(orderIdValid: true), 'waiting_second_id');
      expect(rule(orderIdValid: true, graceOver: true), isNull);
    });

    test('RT, both read: saves at once', () {
      expect(rule(orderIdValid: true, awbEmpty: false), isNull);
    });

    test('RT, AWB only still stops for a duplicate, an OCR AWB to check, or the setting off', () {
      expect(rule(awbIsId: true, awbEmpty: false, graceOver: true, duplicate: true), 'duplicate');
      expect(rule(awbIsId: true, awbEmpty: false, graceOver: true, awbNeedsReview: true), 'awb_needs_review');
      expect(rule(settingOn: false, awbIsId: true, awbEmpty: false), 'setting_off');
    });

    test('RT, a short or bad AWB beside a valid Order ID never saves', () {
      expect(rule(orderIdValid: true, awbEmpty: false, awbOk: false), 'awb_not_12_digits');
    });

    test('RT, nothing usable read: no save', () {
      expect(rule(), 'order_id_invalid');
      expect(rule(awbEmpty: false), 'order_id_invalid', reason: 'AWB that cannot name the order');
    });

    test('PK is unchanged: needs both, no waiting', () {
      expect(rule(rt: false, orderIdValid: true), 'awb_missing');
      expect(rule(rt: false, orderIdValid: true, graceOver: true), 'awb_missing');
      expect(rule(rt: false, orderIdValid: true, awbEmpty: false), isNull);
    });
  });
}
