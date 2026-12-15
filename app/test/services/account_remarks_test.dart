import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';

/// meta.json carries an `account` section that says "To be checked/verified":
/// the app does not know the seller account, and the office-PC script that
/// files the folders fills in the real one (Sir, 2026-12-15). An RT shipment
/// can also carry free-text `remarks` on what is actually different.
void main() {
  group('meta.json merge', () {
    final storage = LocalStorageService();

    CaptureSession session({String? remarks}) => CaptureSession(
          orderId: '402-1234567-1234567',
          mode: CaptureMode.rt,
          sessionStartedAt: DateTime(2026, 12, 10),
          remarks: remarks,
        );

    test('every order gets an account section that says it is still to be checked', () {
      final m = storage.mergeSession({}, session());
      expect(m['account'], {'name': 'To be checked/verified'});
    });

    test('an account the office script already wrote is never overwritten', () {
      final scripted = {
        'order_id': '402-1234567-1234567',
        'account': {'name': 'Badeja Enterprises'},
      };
      expect(storage.mergeSession(scripted, session())['account'], {'name': 'Badeja Enterprises'});
      // ...also when the script wrote a plain string.
      final plain = {'account': 'MobiFix Traders'};
      expect(storage.mergeSession(plain, session())['account'], 'MobiFix Traders');
    });

    test('an account that is present but empty is filled with the placeholder', () {
      expect(storage.mergeSession({'account': null}, session())['account'], {'name': 'To be checked/verified'});
    });

    test('remarks are written trimmed; blank removes them; absent leaves them', () {
      final m = storage.mergeSession({}, session(remarks: '  screen is a different model  '));
      expect(m['remarks'], 'screen is a different model');
      expect(storage.mergeSession(m, session())['remarks'], 'screen is a different model');
      expect(storage.mergeSession(m, session(remarks: '   ')).containsKey('remarks'), isFalse);
    });
  });

  group('CaptureSession', () {
    test('toJson has the account placeholder and the remarks', () {
      final j = CaptureSession(
        orderId: 'X1',
        mode: CaptureMode.rt,
        sessionStartedAt: DateTime(2026, 12, 10),
        remarks: ' back glass cracked ',
      ).toJson();
      expect(j['account'], {'name': 'To be checked/verified'});
      expect(j['remarks'], 'back glass cracked');
    });

    test('remarks can be cleared with copyWith', () {
      final s = CaptureSession(
        orderId: 'X1',
        mode: CaptureMode.rt,
        sessionStartedAt: DateTime(2026, 12, 10),
        remarks: 'note',
      );
      expect(s.copyWith(orderId: 'X2').remarks, 'note');
      expect(s.copyWith(remarks: null).remarks, isNull);
    });
  });
}
