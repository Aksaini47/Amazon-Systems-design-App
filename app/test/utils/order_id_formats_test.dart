import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/awb_classifier.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/utils/order_id_input_formatter.dart';
import 'package:repairfully_camera/utils/order_id_matcher.dart';

/// Two order id shapes live side by side (Sir, 2026-11-04): Amazon
/// `407-1234567-1234567` and the website's `RF-YYMMDD-NNNN`. They must never
/// clash - in validation, in typing, or in the scanner's AWB picking.
void main() {
  group('website order id RF-YYMMDD-NNNN', () {
    test('accepts the real example and other valid dates', () {
      expect(isWebsiteOrderId('RF-261104-0004'), isTrue);
      expect(isWebsiteOrderId('  RF-261104-0004 '), isTrue);
      expect(isWebsiteOrderId('RF-240229-1234'), isTrue, reason: '2024 is a leap year');
      expect(isWebsiteOrderId('RF-261231-9999'), isTrue);
    });

    test('rejects impossible dates, wrong lengths and look-alikes', () {
      expect(isWebsiteOrderId('RF-261304-0004'), isFalse, reason: 'month 13');
      expect(isWebsiteOrderId('RF-261100-0004'), isFalse, reason: 'day 00');
      expect(isWebsiteOrderId('RF-261131-0004'), isFalse, reason: '31 Nov');
      expect(isWebsiteOrderId('RF-250229-0004'), isFalse, reason: '2025 is not a leap year');
      expect(isWebsiteOrderId('RF-261104-004'), isFalse);
      expect(isWebsiteOrderId('RF-261104-00045'), isFalse);
      expect(isWebsiteOrderId('RF-26110-0004'), isFalse);
      expect(isWebsiteOrderId('rf-261104-0004'), isFalse, reason: 'stored upper-case');
      expect(isWebsiteOrderId('RF261104-0004'), isFalse);
      expect(isWebsiteOrderId('RF-261104-0004-PK'), isFalse);
    });

    test('never overlaps with the Amazon shape or its prefix rule', () {
      expect(isPlausibleOrderId('RF-261104-0004'), isFalse);
      expect(isWebsiteOrderId('407-1234567-1234567'), isFalse);
      expect(isOrderIdShape('RF-261104-0004'), isTrue);
      expect(isOrderIdShape('407-1234567-1234567'), isTrue);
      expect(isOrderIdShape('999-1234567-1234567'), isTrue, reason: 'shape only; prefix gate is separate');
      expect(isValidOrderId('999-1234567-1234567'), isFalse);
      expect(isValidOrderId('407-1234567-1234567'), isTrue);
      expect(isValidOrderId('RF-261104-0004'), isTrue);
      expect(isValidOrderId('RF-269999-0004'), isFalse);
    });

    test('is never picked as an AWB by the scanner', () {
      expect(CarrierPatterns.pickAwbFromBarcodes(['RF-261104-0004']), isNull);
      expect(CarrierPatterns.pickAwbFromBarcodes(['RF-261104-0004', '123456789012'])?.value, '123456789012');
      expect(CarrierPatterns.findAwbInText('order RF-261104-0004 awb 123456789012')?.value, '123456789012');
    });

    test('no PK/RT near-match against it (that check is Amazon digits only)', () {
      expect(findNearMatch('RF-261104-0004', {'RF-261104-0005', '407-1234567-1234567'}), isNull);
      expect(findNearMatch('407-1234567-1234567', {'RF-261104-0005'}), isNull);
    });
  });

  group('OrderIdFormat.canonical', () {
    String type(String text) => OrderIdFormat.canonical(text);

    test('Amazon: digits only, hyphens after 3 and 10, 17 max', () {
      expect(type('407'), '407');
      expect(type('4071'), '407-1');
      expect(type('40712345671'), '407-1234567-1');
      expect(type('407123456712345678999'), '407-1234567-1234567');
      expect(type('40a7-1'), '407-1');
      expect(type('407 1234 567 1234567'), '407-1234567-1234567', reason: 'spoken digits come with spaces');
    });

    test('website: RF- prefix, hyphen after the 6th digit, 10 digits max', () {
      expect(type('R'), 'RF-');
      expect(type('rf'), 'RF-');
      expect(type('RF-2'), 'RF-2');
      expect(type('RF-261104'), 'RF-261104');
      expect(type('RF-2611040'), 'RF-261104-0');
      expect(type('RF-2611040004'), 'RF-261104-0004');
      expect(type('rf2611040004999'), 'RF-261104-0004');
      expect(type('RF-26-11-04-0004'), 'RF-261104-0004', reason: 'a pasted, oddly punctuated id');
    });

    test('a blank field stays blank', () {
      expect(type(''), '');
      expect(type('   '), '');
    });
  });

  // 2026-12-21: a spoken Order ID ("17190 8611 505 15510") was stored with
  // underscores - folder 17190_8611_505_15510-RT - so no other system matched
  // it, the dashboard said "not received" and the claim was missed.
  group('OrderIdFormat.clean - the Order ID as it is stored', () {
    test('the incident: spaces / underscores between the digits become the real shape', () {
      expect(OrderIdFormat.clean('17190 8611 505 15510'), '171-9086115-0515510');
      expect(OrderIdFormat.clean('17190_8611_505_15510'), '171-9086115-0515510',
          reason: 'also repairs an id that was already stored the wrong way');
      expect(OrderIdFormat.clean('  171 9086115 0515510 '), '171-9086115-0515510');
      expect(OrderIdFormat.clean('171.9086115.0515510'), '171-9086115-0515510');
      expect(OrderIdFormat.clean('171-9086115-0515510'), '171-9086115-0515510');
      expect(OrderIdFormat.clean('17190861150515510'), '171-9086115-0515510');
    });

    test('the folder name is then the Order ID, never underscores', () {
      expect(FileNamingService.orderFolderName(OrderIdFormat.clean('17190 8611 505 15510'), CaptureMode.rt),
          '171-9086115-0515510-RT');
    });

    test('the website id, spaced or lower case, comes back as RF-YYMMDD-NNNN', () {
      expect(OrderIdFormat.clean('RF 261104 0004'), 'RF-261104-0004');
      expect(OrderIdFormat.clean('rf-261104-0004'), 'RF-261104-0004');
      expect(OrderIdFormat.clean('RF2611040004'), 'RF-261104-0004');
    });

    test('nothing else is guessed: AWBs and odd ids stay as typed (trimmed)', () {
      expect(OrderIdFormat.clean('515338122916'), '515338122916', reason: 'a 12-digit AWB');
      expect(OrderIdFormat.clean('EK123456789IN'), 'EK123456789IN');
      expect(OrderIdFormat.clean('1719086115051551'), '1719086115051551', reason: '16 digits');
      expect(OrderIdFormat.clean('171 9086115 0515510 1'), '171 9086115 0515510 1', reason: '18 digits');
      expect(OrderIdFormat.clean('RF 2611'), 'RF 2611');
      expect(OrderIdFormat.clean('  '), '');
    });
  });

  group('scannedOrderId - the website id as a barcode / QR (Sir, 2026-11-23)', () {
    test('the printed form and its look-alikes all come back as RF-YYMMDD-NNNN', () {
      for (final raw in [
        'RF-261104-0004',
        'rf-261104-0004',
        ' RF-261104-0004 ',
        'RF2611040004',
        'RF 261104 0004',
        'RF_261104_0004',
        'Order: RF-261104-0004',
        'https://repairfully.in/order/RF-261104-0004?x=1',
      ]) {
        expect(scannedOrderId(raw), 'RF-261104-0004', reason: raw);
      }
    });

    test('Amazon ids must already be exact 3-7-7 - nothing is guessed', () {
      expect(scannedOrderId('407-1234567-1234567'), '407-1234567-1234567');
      expect(scannedOrderId('40712345671234567'), isNull);
      expect(scannedOrderId('407 1234567 1234567'), isNull);
    });

    test('a fake date, a wrong length or a longer code is not an order id', () {
      expect(scannedOrderId('RF-261304-0004'), isNull, reason: 'month 13');
      expect(scannedOrderId('RF-261131-0004'), isNull, reason: '31 Nov');
      expect(scannedOrderId('RF-261104-004'), isNull);
      expect(scannedOrderId('RF-261104-00041'), isNull);
      expect(scannedOrderId('XRF-261104-0004'), isNull, reason: 'letter glued in front');
    });

    test('courier AWBs are not taken for it, and are still read as AWBs', () {
      for (final awb in ['EK123456789IN', 'X12345678', '123456789012', 'SF12345678AB']) {
        expect(scannedOrderId(awb), isNull, reason: awb);
      }
      final pick = CarrierPatterns.pickAwbFromBarcodes(['RF2611040004', '123456789012']);
      expect(pick?.value, '123456789012', reason: 'the RF barcode is skipped as an AWB');
    });
  });
}
