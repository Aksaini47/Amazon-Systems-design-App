import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:mobile_scanner/src/mobile_scanner_view_attributes.dart';
import 'package:mobile_scanner/src/objects/start_options.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/barcode_save_popup.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/widgets/rf_button.dart';

import '../support/fake_platforms.dart';

const _id = '407-1234567-1234567';
const _otherId = '408-7654321-7654321';
const _awb = '420615738294';

/// The label popup with a working scanner, camera and storage: what a scan may
/// fill in, when the popup saves by itself, and every way out of it.
void main() {
  late FakePhone phone;
  late _LabelScanner scanner;
  late _LabelText labelText;
  final results = <Map<String, String?>?>[];

  /// Opens the popup over two other screens, so that one pop too many shows.
  Future<void> open(
    WidgetTester t,
    CaptureMode mode, {
    bool barcode = true,
    bool readOrders = true,
    Map<String, Map<String, String>> saved = const {},
    Map<String, Object> prefs = const {},
  }) async {
    t.view.physicalSize = const Size(1080, 2340);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    LocalStorageService.clearCache();
    phone = FakePhone.install(prefs: prefs);
    MobileScannerPlatform.instance = scanner = _LabelScanner();
    labelText = _LabelText();
    results.clear();
    for (final MapEntry(key: folder, value: meta) in saved.entries) {
      final dir = Directory('${phone.orders.path}/$folder')..createSync(recursive: true);
      File('${dir.path}/${folder.substring(0, folder.length - 3)}_meta.json').writeAsStringSync(jsonEncode(meta));
    }
    await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const Scaffold(body: Text('Home'))));
    unawaited(t.state<NavigatorState>(find.byType(Navigator)).push(MaterialPageRoute<void>(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => results.add(await Navigator.of(context).push<Map<String, String?>>(
                MaterialPageRoute(builder: (_) => BarcodeSavePopup(mode: mode, startInBarcodeMode: barcode)),
              )),
              child: const Text('Capture'),
            ),
          ),
        )));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.text('Capture'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    if (readOrders) await _readOrders(t);
  }

  Finder orderField() => find.byType(TextField).at(0);
  Finder awbField() => find.byType(TextField).at(1);
  Finder remarksField() => find.byKey(const ValueKey('remarks_field'));
  String textOf(WidgetTester t, Finder field) => t.widget<TextField>(field).controller!.text;
  bool canSave(WidgetTester t) => t.widget<RfButton>(find.widgetWithText(RfButton, 'Save')).onPressed != null;

  Future<void> show(WidgetTester t, List<String> values, {int times = 1}) async {
    for (var i = 0; i < times; i++) {
      scanner.emit(values);
      await t.run(const Duration(milliseconds: 100));
    }
  }

  Future<void> type(WidgetTester t, Finder field, String text) async {
    await t.enterText(field, text);
    await t.pump();
  }

  Future<void> leaveFields(WidgetTester t) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pump();
    await t.pump();
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.tap(f);
    await t.run();
  }

  void expectOpen() {
    expect(results, isEmpty);
    expect(find.byType(BarcodeSavePopup), findsOneWidget);
  }

  void expectClosedOnce() {
    expect(results, hasLength(1));
    expect(find.byType(BarcodeSavePopup), findsNothing);
    expect(find.text('Capture'), findsOneWidget, reason: 'only the popup was closed');
  }

  group('auto-save', () {
    testWidgets('PK: both barcodes read, saved once', (t) async {
      await open(t, CaptureMode.pk);
      await show(t, [_id]);
      expect(find.text('Order ID found. Looking for the AWB…'), findsOneWidget);
      expect(find.text('from barcode'), findsOneWidget);
      await show(t, [_id, _awb], times: 5);
      await t.run();
      expectClosedOnce();
      expect(results.single, {'orderId': _id, 'awb': _awb});
      expect(scanner.log, containsAllInOrder(['start', 'stop', 'dispose']));
    });

    testWidgets('RT: one id is enough after a short wait', (t) async {
      await open(t, CaptureMode.rt);
      await show(t, [_awb]);
      expect(find.text('AWB found. Saving…'), findsOneWidget);
      expectOpen();
      await t.run(const Duration(seconds: 3));
      expectClosedOnce();
      expect(results.single, {'orderId': _awb, 'awb': _awb, 'idSource': 'awb'});
    });

    testWidgets('never saves over an order that is there already', (t) async {
      await open(t, CaptureMode.pk, saved: {'$_id-PK': {}});
      await show(t, [_id, _awb], times: 3);
      await t.run(const Duration(seconds: 4));
      expectOpen();
      expect(find.text('This order is already saved.'), findsOneWidget);
    });

    testWidgets('the same Order ID in the other mode is no duplicate', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {}});
      await show(t, [_id, _awb]);
      await t.run();
      expectClosedOnce();
    });

    testWidgets('waits for the saved orders, then goes on by itself', (t) async {
      await open(t, CaptureMode.pk, readOrders: false);
      scanner.emit([_id, _awb]);
      await t.pump(const Duration(milliseconds: 100));
      expect(find.text('Checking the saved orders…'), findsOneWidget);
      expectOpen();
      await _readOrders(t);
      await t.run();
      expectClosedOnce();
    });

    testWidgets('a label read before the saved orders are known is still a duplicate', (t) async {
      await open(t, CaptureMode.pk, readOrders: false, saved: {'$_id-PK': {}});
      scanner.emit([_id, _awb]);
      await t.pump(const Duration(milliseconds: 100));
      await _readOrders(t);
      await t.run();
      expectOpen();
      expect(find.text('This order is already saved.'), findsOneWidget);
    });

    testWidgets('saved orders that take too long leave saving to the operator', (t) async {
      await open(t, CaptureMode.pk, readOrders: false);
      scanner.emit([_id, _awb]);
      await t.pump(const Duration(seconds: 4));
      expect(find.text('Ready. Tap Save.'), findsOneWidget);
      await _readOrders(t);
      await t.run();
      expectOpen();
      await tap(t, find.text('Save'));
      expectClosedOnce();
    });

    testWidgets('waits while a field is in use, and goes on when it is left', (t) async {
      await open(t, CaptureMode.rt);
      await show(t, [_awb]);
      await t.tap(remarksField());
      await t.run(const Duration(seconds: 4));
      expectOpen();
      expect(find.text('Ready. Tap Save.'), findsNothing, reason: 'the Order ID may still be typed');
      expect(find.text('AWB found. Tap Save, or add the Order ID.'), findsOneWidget);
      await leaveFields(t);
      await t.run();
      expectClosedOnce();
    });

    testWidgets('remarks typed: saving is a tap', (t) async {
      await open(t, CaptureMode.rt);
      await show(t, [_awb]);
      await type(t, remarksField(), 'box was empty');
      await leaveFields(t);
      await t.run(const Duration(seconds: 4));
      expectOpen();
      await tap(t, find.text('Save'));
      expectClosedOnce();
      expect(results.single!['remarks'], 'box was empty');
    });

    testWidgets('typing takes over from a scan that was about to save', (t) async {
      await open(t, CaptureMode.rt);
      await show(t, [_awb]);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await t.run(const Duration(seconds: 4));
      expectOpen();
    });

    testWidgets('an AWB another return already has stops it', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_otherId-RT': {'awb': _awb}});
      await show(t, [_awb]);
      await t.run(const Duration(seconds: 4));
      expectOpen();
      expect(find.text('This AWB is already saved with $_otherId.'), findsOneWidget);
    });
  });

  group('the packing record of a return', () {
    testWidgets('gives an AWB-only label its Order ID', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {'awb': _awb}});
      await show(t, [_awb]);
      await t.run(const Duration(seconds: 3));
      expectClosedOnce();
      expect(results.single, {'orderId': _id, 'awb': _awb});
    });

    testWidgets('is shown as such, and goes again with its AWB', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {'awb': _awb}});
      await type(t, awbField(), _awb);
      expect(textOf(t, orderField()), _id);
      expect(find.text('from packing record'), findsOneWidget);
      await type(t, awbField(), '${_awb}1');
      expect(textOf(t, orderField()), '');
    });

    testWidgets('does not come back once it was cleared', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {'awb': _awb}});
      await type(t, awbField(), _awb);
      await type(t, orderField(), '');
      await leaveFields(t);
      await t.run();
      expect(textOf(t, orderField()), '');
      expect(canSave(t), isTrue, reason: 'the AWB names the order then');
    });

    testWidgets('is not used when two orders were packed with that AWB', (t) async {
      await open(t, CaptureMode.rt, saved: {
        '$_id-PK': {'awb': _awb},
        '$_otherId-PK': {'awb': _awb},
      });
      await type(t, awbField(), _awb);
      expect(textOf(t, orderField()), '');
    });

    testWidgets('is waited for, however long reading the orders takes', (t) async {
      await open(t, CaptureMode.rt, readOrders: false, saved: {'$_id-PK': {'awb': _awb}});
      scanner.emit([_awb]);
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(seconds: 2));
      await t.pump(const Duration(seconds: 6));
      expect(find.text('Checking the saved orders…'), findsOneWidget);
      expectOpen();
      await _readOrders(t);
      await t.run();
      expectClosedOnce();
      expect(results.single, {'orderId': _id, 'awb': _awb});
    });

    testWidgets('is used too when Save is tapped before the orders are read', (t) async {
      await open(t, CaptureMode.rt,
          readOrders: false, saved: {'$_id-PK': {'awb': _awb}}, prefs: {'auto_label_save_rt': false});
      scanner.emit([_awb]);
      await t.pump(const Duration(milliseconds: 100));
      await t.tap(find.text('Save'));
      await t.pump();
      expectOpen();
      await _readOrders(t);
      await t.run();
      expectClosedOnce();
      expect(results.single, {'orderId': _id, 'awb': _awb});
    });
  });

  group('what the live reader may change', () {
    testWidgets('a typed Order ID stays; another one on the label is a question', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId]);
      expect(find.text('Use $_otherId'), findsNothing, reason: 'one read may be the label beside it');
      await show(t, [_otherId, _awb]);
      expect(textOf(t, orderField()), _id);
      expect(find.text('The label shows another Order ID. Which one is right?'), findsOneWidget);
      expect(canSave(t), isFalse);
      await t.run(const Duration(seconds: 3));
      expectOpen();

      await tap(t, find.text('Keep $_id'));
      expect(canSave(t), isTrue);
      await show(t, [_otherId], times: 3);
      expect(find.text('Use $_otherId'), findsNothing, reason: 'asked once');
      expect(textOf(t, orderField()), _id);
    });

    testWidgets('one read of another Order ID already holds up the auto-save', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId, _awb]); // the first frame has both
      await t.run();
      expectOpen();
      expect(find.text('Another Order ID is on the label. Hold the strip over it again.'), findsOneWidget);
      await show(t, [_otherId]);
      expect(find.text('Use $_otherId'), findsOneWidget);
      await t.run(); // the long vibration runs out
    });

    testWidgets('Save during that doubt asks first', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId, _awb]);
      await tap(t, find.text('Save'));
      expectOpen();
      expect(find.text('Use $_otherId'), findsOneWidget);
      await tap(t, find.text('Keep $_id'));
      await tap(t, find.text('Save'));
      expectClosedOnce();
      expect(results.single!['orderId'], _id);
    });

    testWidgets('a single stray read is forgotten when the label shows the typed one', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId]);
      await show(t, [_id, _awb]);
      await t.run();
      expectClosedOnce();
      expect(results.single!['orderId'], _id);
    });

    testWidgets('an auto-save held up by one stray read goes on when the label agrees again', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId, _awb]);
      expectOpen();
      await show(t, [_id]);
      await t.run();
      expectClosedOnce();
      expect(results.single!['orderId'], _id);
    });

    testWidgets('a scanned Order ID the operator cleared is not put back', (t) async {
      await open(t, CaptureMode.pk);
      await show(t, [_id]);
      await type(t, orderField(), '');
      await leaveFields(t);
      await show(t, [_id, _awb], times: 3);
      await t.run(const Duration(seconds: 2));
      expectOpen();
      expect(textOf(t, orderField()), '');
      await show(t, [_otherId], times: 2);
      await t.run();
      expectClosedOnce();
      expect(results.single!['orderId'], _otherId, reason: 'another label is read as usual');
    });

    testWidgets('a scanned AWB the operator cleared comes back only when a new scan is asked for', (t) async {
      await open(t, CaptureMode.rt, prefs: {'auto_label_save_rt': false});
      await show(t, [_awb]);
      await type(t, awbField(), '');
      await leaveFields(t);
      await show(t, [_awb], times: 3);
      expect(textOf(t, awbField()), '');
      expect(find.text('Cleared. To scan it again, tap the round arrow at the top.'), findsOneWidget);
      await tap(t, find.byTooltip('Clear and scan again'));
      await show(t, [_awb]);
      expect(textOf(t, awbField()), _awb);
    });

    testWidgets('the operator can take the one on the label', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '40712345671234567');
      await leaveFields(t);
      await show(t, [_otherId], times: 2);
      await tap(t, find.text('Use $_otherId'));
      expect(textOf(t, orderField()), _otherId);
      expect(canSave(t), isTrue);
    });

    testWidgets('a half-typed Order ID is not overwritten either', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '4071');
      await leaveFields(t);
      await show(t, [_otherId]);
      expect(textOf(t, orderField()), '407-1');
    });

    testWidgets('a typed AWB stays', (t) async {
      await open(t, CaptureMode.pk, prefs: {'auto_label_save_pk': false});
      await type(t, awbField(), '123456789012');
      await leaveFields(t);
      await show(t, [_awb], times: 3);
      expect(textOf(t, awbField()), '123456789012');
    });

    testWidgets('nothing is read while the keyboard covers the camera', (t) async {
      await open(t, CaptureMode.rt);
      await t.tap(orderField());
      t.view.viewInsets = const FakeViewPadding(bottom: 900);
      await t.pump();
      expect(find.byType(MobileScanner), findsNothing);
      await show(t, [_awb], times: 3);
      expect(textOf(t, awbField()), '');
      t.view.viewInsets = FakeViewPadding.zero;
      await t.pump();
      expect(scanner.log, ['start'], reason: 'the camera itself stayed on');
      await show(t, [_awb]);
      expect(textOf(t, awbField()), _awb);
    });

    testWidgets('a wrong prefix is not taken', (t) async {
      await open(t, CaptureMode.pk);
      await show(t, ['999-1234567-1234567'], times: 2);
      expect(textOf(t, orderField()), '');
    });

    testWidgets('PK: the product code is no AWB, a sort code is not saved unseen', (t) async {
      await open(t, CaptureMode.pk);
      await show(t, [_id, 'X001ABCDEF'], times: 3);
      expect(textOf(t, awbField()), '');
      await show(t, ['DELR0R1C01A']);
      expect(textOf(t, awbField()), 'DELR0R1C01A');
      expect(find.text('Check the AWB with the label, then tap Save.'), findsOneWidget);
      await t.run(const Duration(seconds: 3));
      expectOpen();
      await show(t, [_awb], times: 2);
      await t.run();
      expectClosedOnce();
      expect(results.single!['awb'], _awb);
    });
  });

  group('TEXT scan', () {
    testWidgets('an Order ID from the text gives way to the barcode', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      labelText.text = 'Order ID: 407-1234567-1234561';
      await tap(t, find.text('Scan'));
      expect(textOf(t, orderField()), '407-1234567-1234561');
      expect(find.text('from label text'), findsOneWidget);

      await tap(t, find.text('Barcode'));
      await show(t, [_id]);
      expect(textOf(t, orderField()), '407-1234567-1234561', reason: 'read once so far');
      await show(t, [_id]);
      expect(textOf(t, orderField()), _id);
      expect(find.text('from barcode'), findsOneWidget);
    });

    testWidgets('one barcode read against an AWB from the text does not save the text one', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      labelText.text = 'AWB 420615738290';
      await tap(t, find.text('Scan'));
      await tap(t, find.text('Barcode'));
      await show(t, [_id, _awb]);
      await t.run();
      expectOpen();
      await show(t, [_id, _awb]);
      await t.run();
      expectClosedOnce();
      expect(results.single!['awb'], _awb);
    });

    testWidgets('no "clear and scan again" while a photo is being read', (t) async {
      await open(t, CaptureMode.pk, barcode: false, prefs: {'auto_label_save_pk': false});
      scanner.onPhoto = [_id, _awb];
      await tap(t, find.text('Scan'));
      phone.camera.photoDelay = const Duration(seconds: 2);
      await t.tap(find.text('Scan'));
      await t.run(const Duration(milliseconds: 300));
      await t.tap(find.byTooltip('Clear and scan again'), warnIfMissed: false);
      await t.pump();
      expect(textOf(t, orderField()), _id, reason: 'not cleared under the running scan');
      await t.run(const Duration(seconds: 4));
    });

    testWidgets('barcode and text of one photo disagree: the operator decides', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      scanner.onPhoto = [_id, _awb];
      labelText.text = 'Order ID: $_otherId';
      await tap(t, find.text('Scan'));
      await t.run(const Duration(seconds: 3));
      expectOpen();
      expect(find.text('Two different Order IDs found. Which one is right?'), findsOneWidget);
      expect(canSave(t), isFalse);
    });

    testWidgets('PK: a phone number read from the text is not saved unseen', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      labelText.text = 'DELHIVERY\nOrder ID: $_id\nMobile 9876543210';
      await tap(t, find.text('Scan'));
      await t.run(const Duration(seconds: 2));
      expectOpen();
      expect(textOf(t, awbField()), '9876543210', reason: 'a number, not the word DELHIVERY');
      expect(find.text('Check the AWB with the label, then tap Save.'), findsOneWidget);
    });

    testWidgets('nothing on the photo says so, and the photo is not kept', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      await tap(t, find.text('Scan'));
      expect(find.text('Nothing found. Move closer, hold still and scan again.'), findsOneWidget);
      expect(phone.camera.log, contains('photo'));
      expect(phone.cache.listSync(), isEmpty);
    });

    testWidgets('a photo that never comes: says so, and the camera is opened anew', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      phone.camera.hangPhoto = true;
      await tap(t, find.text('Scan'));
      expect(find.text('Reading the label…'), findsOneWidget);
      await t.run(const Duration(seconds: 11));
      expect(find.text('The photo did not work. Scan again.'), findsOneWidget);
      expect(phone.camera.log.where((l) => l.startsWith('create')), hasLength(2));
      expect(phone.camera.open, hasLength(1));

      phone.camera.hangPhoto = false;
      scanner.onPhoto = [_id, _awb];
      await tap(t, find.text('Scan'));
      await t.run();
      expectClosedOnce();
    });

    testWidgets('a camera that does not open: message, Retry, and typing goes on', (t) async {
      await open(t, CaptureMode.pk);
      phone.camera.failInitOnce = StateError('busy');
      await tap(t, find.text('Text'));
      expect(find.text('Camera not available'), findsOneWidget);
      expect(phone.camera.open, isEmpty);
      await type(t, orderField(), '40712345671234567');
      expect(canSave(t), isTrue);
      await tap(t, find.text('Retry'));
      expect(find.text('Camera not available'), findsNothing);
      expect(phone.camera.open, hasLength(1));
    });

    testWidgets('a camera another app has: Retry, and it opens once that app is closed', (t) async {
      await open(t, CaptureMode.pk);
      phone.camera.running = false;
      await tap(t, find.text('Text'));
      await t.run(const Duration(seconds: 6));
      expect(find.text('Camera not available'), findsOneWidget);
      expect(phone.camera.open, isEmpty);
      phone.camera.running = true;
      await tap(t, find.text('Retry'));
      await t.run();
      expect(find.text('Camera not available'), findsNothing);
      expect(phone.camera.open, hasLength(1));
    });

    testWidgets('closing during a scan neither saves nor closes twice', (t) async {
      await open(t, CaptureMode.pk, barcode: false);
      scanner.onPhoto = [_id, _awb];
      phone.camera.photoDelay = const Duration(seconds: 2);
      await t.tap(find.text('Scan'));
      await t.run(const Duration(milliseconds: 300));
      await t.tap(find.byTooltip('Close'));
      await t.run(const Duration(seconds: 4));
      expectClosedOnce();
      expect(results.single, isNull);
    });
  });

  group('typed ids', () {
    testWidgets('too many digits: an error, nothing cut off, no save', (t) async {
      await open(t, CaptureMode.pk);
      await type(t, orderField(), '407123456712345678');
      expect(find.text('Too many digits: 18 instead of 17'), findsOneWidget);
      expect(canSave(t), isFalse);
      await leaveFields(t);
      expect(textOf(t, orderField()), '407123456712345678');
      await type(t, orderField(), 'RF-26110400041');
      expect(find.text('Too many digits: 11 instead of 10'), findsOneWidget);
      await type(t, orderField(), 'RF-2611040004');
      expect(find.textContaining('Too many digits'), findsNothing);
      expect(canSave(t), isTrue);
    });

    testWidgets('RF- is offered only for an empty field and opens the keyboard', (t) async {
      final spoken = t.ensureSemantics();
      await open(t, CaptureMode.pk);
      expect(t.getSize(find.widgetWithText(RfChip, 'RF-')).height, greaterThanOrEqualTo(48));
      expect(
        t.getSemantics(find.bySemanticsLabel('Website order, start with RF-')),
        isSemantics(isButton: true, hasTapAction: true),
      );
      spoken.dispose();
      await t.tap(find.text('RF-'));
      await t.pump();
      expect(textOf(t, orderField()), 'RF-');
      expect(t.testTextInput.isVisible, isTrue);
      expect(find.widgetWithText(RfChip, 'RF-'), findsNothing);
    });

    testWidgets('a tap on the name of a field opens the field', (t) async {
      await open(t, CaptureMode.pk);
      expect(t.testTextInput.isVisible, isFalse);
      await t.tap(find.text('Order ID'));
      await t.pump();
      expect(t.testTextInput.isVisible, isTrue);
    });
  });

  group('saving by hand', () {
    testWidgets('a saved order: asked once, with its time; Keep both saves', (t) async {
      await open(t, CaptureMode.pk, saved: {'$_id-PK': {'session_started_at': '2026-12-12T14:05:00'}});
      await show(t, [_id]);
      await tap(t, find.text('Save'));
      expect(find.text('Already saved'), findsOneWidget);
      expect(find.textContaining('12 Dec, 14:05'), findsOneWidget);
      await tap(t, find.text('Keep both'));
      expectClosedOnce();
      expect(results.single!['orderId'], _id);
    });

    testWidgets('Rescan empties the ids; after that the label no longer saves by itself', (t) async {
      await open(t, CaptureMode.pk, saved: {'$_id-PK': {}});
      await show(t, [_id]);
      await tap(t, find.text('Save'));
      await tap(t, find.text('Rescan'));
      expect(textOf(t, orderField()), '');
      expect(find.text('Scan the label again.'), findsOneWidget);
      await show(t, [_otherId, _awb], times: 2);
      await t.run(const Duration(seconds: 3));
      expectOpen();
      expect(find.text('Ready. Tap Save.'), findsOneWidget);
    });

    testWidgets('RT: the near-match question first, then the duplicate one for the id that was chosen', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {}, '$_id-RT': {}});
      await type(t, orderField(), '40712345671234568');
      await leaveFields(t);
      await tap(t, find.text('Save'));
      expect(find.text('Which Order ID is right?'), findsOneWidget);
      expect(find.text('You entered'), findsOneWidget);
      await tap(t, find.text('Use packed order'));
      expect(find.text('Already saved'), findsOneWidget);
      await tap(t, find.text('Keep both'));
      expectClosedOnce();
      expect(results.single!['orderId'], _id);
    });

    testWidgets('RT: an exact packed order is not questioned because of a similar one', (t) async {
      await open(t, CaptureMode.rt, saved: {'$_id-PK': {}, '407-1234567-1234568-PK': {}});
      await show(t, [_id]);
      await tap(t, find.text('Save'));
      expectClosedOnce();
    });

    testWidgets('two quick taps close it once', (t) async {
      await open(t, CaptureMode.pk);
      await show(t, [_id]);
      await t.tap(find.text('Save'));
      await t.tap(find.text('Save'), warnIfMissed: false);
      await t.tap(find.byTooltip('Close'), warnIfMissed: false);
      await t.run(const Duration(seconds: 3));
      expectClosedOnce();
      expect(results.single, isNotNull);
    });

    testWidgets('Volume Up saves in barcode mode, Volume Down does not', (t) async {
      await open(t, CaptureMode.pk);
      await FakePhone.pressVolume(1);
      await t.run();
      expectOpen(); // nothing to save yet
      await show(t, [_id]);
      await FakePhone.pressVolume(2);
      await t.run();
      expectOpen();
      await FakePhone.pressVolume(1);
      await t.run();
      expectClosedOnce();
    });
  });

  group('closing', () {
    testWidgets('nothing entered: closes at once, without a result', (t) async {
      await open(t, CaptureMode.rt);
      await t.tap(find.byTooltip('Close'));
      await t.run();
      expectClosedOnce();
      expect(results.single, isNull);
      expect(scanner.log, containsAllInOrder(['start', 'stop', 'dispose']));
    });

    testWidgets('typed remarks: asks first, and does not save meanwhile', (t) async {
      await open(t, CaptureMode.rt);
      await type(t, remarksField(), 'back panel cracked');
      await leaveFields(t);
      await t.binding.handlePopRoute(); // the system back gesture
      await t.run(const Duration(milliseconds: 500));
      expect(find.text('Close without saving?'), findsOneWidget);
      await tap(t, find.text('Keep editing'));
      expectOpen();
      expect(textOf(t, remarksField()), 'back panel cracked');
      await tap(t, find.byTooltip('Close'));
      await tap(t, find.text('Discard'));
      expectClosedOnce();
      expect(results.single, isNull);
    });

    testWidgets('waits for a scanner that is still starting, or it would stay on', (t) async {
      final gate = Completer<void>();
      _LabelScanner.startGate = gate;
      addTearDown(() => _LabelScanner.startGate = null);
      await open(t, CaptureMode.rt);
      await t.tap(find.byTooltip('Close'));
      await t.run(const Duration(milliseconds: 500));
      expectOpen();
      gate.complete();
      await t.run();
      expectClosedOnce();
      expect(scanner.log, containsAllInOrder(['start', 'stop', 'dispose']));
    });

    testWidgets('a scanner that never starts holds it up for 2 seconds at most', (t) async {
      _LabelScanner.startGate = Completer<void>();
      addTearDown(() => _LabelScanner.startGate = null);
      await open(t, CaptureMode.rt);
      await t.run(const Duration(seconds: 6));
      expect(find.text('Camera not available'), findsOneWidget);
      await t.tap(find.byTooltip('Close'));
      await t.run(const Duration(seconds: 3));
      expectClosedOnce();
      await t.run(const Duration(seconds: 5)); // it is still waited for in the background
    });
  });

  testWidgets('the light works on both readers, and is off again for the next camera', (t) async {
    await open(t, CaptureMode.pk);
    await tap(t, find.byTooltip('Light on'));
    expect(scanner.log, contains('torch'));
    expect(find.byTooltip('Light off'), findsOneWidget);
    await tap(t, find.text('Text'));
    await tap(t, find.byTooltip('Light on'));
    await tap(t, find.text('Barcode'));
    expect(phone.camera.log.where((e) => e.startsWith('flash') || e.startsWith('dispose')),
        ['flash:off', 'flash:torch', 'flash:off', 'dispose:1']);
    expect(find.byTooltip('Light on'), findsOneWidget);
  });

  testWidgets('two quick taps on the light leave the button and the light in step', (t) async {
    await open(t, CaptureMode.pk, barcode: false);
    await t.tap(find.byTooltip('Light on'));
    await t.tap(find.byTooltip('Light on'));
    await t.run();
    // On, then off again: the icon says what was sent last.
    expect(find.byTooltip('Light on'), findsOneWidget);
    expect(phone.camera.log.where((e) => e.startsWith('flash')), ['flash:off', 'flash:torch', 'flash:off']);
  });

  testWidgets('360x640 with large text and keyboard: the field and Save stay in view', (t) async {
    await open(t, CaptureMode.rt);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 640);
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pump();
    for (final field in [orderField(), awbField(), remarksField()]) {
      await t.ensureVisible(field);
      await t.tap(field);
      t.view.viewInsets = const FakeViewPadding(bottom: 260);
      await t.run(const Duration(milliseconds: 600));
      final save = t.getRect(find.widgetWithText(RfButton, 'Save'));
      expect(save.bottom, lessThanOrEqualTo(640 - 260));
      final box = t.getRect(field);
      expect(box.top, greaterThan(56));
      expect(box.center.dy, lessThan(save.top));
      t.view.viewInsets = FakeViewPadding.zero;
      await t.run(const Duration(milliseconds: 300));
    }
    // A layout that does not fit would have failed the test by itself.
  });
}

/// The saved orders come from real folders, partly read in an isolate: that
/// needs real time, which the test's own clock does not give it.
Future<void> _readOrders(WidgetTester t) async {
  for (var i = 0; i < 12; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await t.pump();
  }
}

/// A scanner that also reads photos and has a light.
class _LabelScanner extends FakeScannerPlatform {
  static Completer<void>? startGate;

  /// The barcodes on the next photo.
  List<String> onPhoto = [];

  final _light = StreamController<TorchState>.broadcast();
  bool _lightOn = false;

  @override
  Stream<TorchState> get torchStateStream => _light.stream;

  @override
  Future<MobileScannerViewAttributes> start(StartOptions startOptions) async {
    final started = await super.start(startOptions);
    await startGate?.future;
    return started;
  }

  @override
  Future<void> stop() async {
    _lightOn = false;
    await super.stop();
  }

  @override
  Future<void> toggleTorch() async {
    await super.toggleTorch();
    _lightOn = !_lightOn;
    _light.add(_lightOn ? TorchState.on : TorchState.off);
  }

  @override
  Future<BarcodeCapture?> analyzeImage(String path) async =>
      BarcodeCapture(barcodes: [for (final v in onPhoto) Barcode(rawValue: v)]);
}

/// The printed text ML Kit reads on a photo.
class _LabelText {
  _LabelText() {
    const channel = MethodChannel('google_mlkit_text_recognizer');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {'text': text, 'blocks': <Object>[]});
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  String text = '';
}
