import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';

/// Sir, 2026-12-10: every saved shipment records its seller account (an
/// `account` section in meta.json + on the activity-log line), and an RT
/// shipment can carry free-text `remarks` on what is actually different.
void main() {
  group('SellerAccount', () {
    test('two accounts, with the names Sir uses', () {
      expect(SellerAccount.values.map((a) => a.label), ['Badeja Enterprises', 'MobiFix Traders']);
    });

    test('reads back by enum name, full name, or the meta.json section', () {
      expect(SellerAccount.fromName('mobifix'), SellerAccount.mobifix);
      expect(SellerAccount.fromName('Badeja Enterprises'), SellerAccount.badeja);
      expect(SellerAccount.fromName('nobody'), isNull);
      expect(SellerAccount.fromName(null), isNull);
      expect(SellerAccount.fromJson(SellerAccount.mobifix.toJson()), SellerAccount.mobifix);
      expect(SellerAccount.fromJson({'name': 'Badeja Enterprises'}), SellerAccount.badeja);
      expect(SellerAccount.fromJson('mobifix'), SellerAccount.mobifix);
      expect(SellerAccount.fromJson(42), isNull);
    });

    test('meta.json section carries the account name', () {
      expect(SellerAccount.badeja.toJson(), {'name': 'Badeja Enterprises', 'code': 'badeja'});
    });

    test('a draft file name carries the account before the extension', () {
      expect(SellerAccount.fromDraftFileName('PK_DRAFT_2026-12-10_10-00-00_ab12cd-MF.mp4'),
          SellerAccount.mobifix);
      expect(SellerAccount.fromDraftFileName('RT_DRAFT_front_2026-12-10_10-00-00_ab12cd-BD.jpg'),
          SellerAccount.badeja);
      // Older drafts, recovered videos: no tag, no account.
      expect(SellerAccount.fromDraftFileName('PK_DRAFT_2026-12-10_10-00-00_ab12cd.mp4'), isNull);
      expect(SellerAccount.fromDraftFileName('RECOVERED_2026-12-10.mp4'), isNull);
    });
  });

  group('meta.json merge', () {
    final storage = LocalStorageService();

    CaptureSession session({SellerAccount? account, String? remarks}) => CaptureSession(
          orderId: '402-1234567-1234567',
          mode: CaptureMode.rt,
          sessionStartedAt: DateTime(2026, 12, 10),
          account: account,
          remarks: remarks,
        );

    test('writes an account section with the account name', () {
      final m = storage.mergeSession({}, session(account: SellerAccount.mobifix));
      expect(m['account'], {'name': 'MobiFix Traders', 'code': 'mobifix'});
    });

    test('an order saved before accounts existed keeps having none; an edit without one keeps it', () {
      expect(storage.mergeSession({}, session()).containsKey('account'), isFalse);
      final existing = storage.mergeSession({}, session(account: SellerAccount.badeja));
      expect(storage.mergeSession(existing, session())['account'], SellerAccount.badeja.toJson());
    });

    test('a changed account replaces the old one', () {
      final existing = storage.mergeSession({}, session(account: SellerAccount.badeja));
      final m = storage.mergeSession(existing, session(account: SellerAccount.mobifix));
      expect(m['account'], SellerAccount.mobifix.toJson());
    });

    test('remarks are written trimmed; blank removes them; absent leaves them', () {
      final m = storage.mergeSession({}, session(remarks: '  screen is a different model  '));
      expect(m['remarks'], 'screen is a different model');
      expect(storage.mergeSession(m, session())['remarks'], 'screen is a different model');
      expect(storage.mergeSession(m, session(remarks: '   ')).containsKey('remarks'), isFalse);
    });
  });

  group('CaptureSession', () {
    test('toJson has the account and the remarks', () {
      final j = CaptureSession(
        orderId: 'X1',
        mode: CaptureMode.rt,
        sessionStartedAt: DateTime(2026, 12, 10),
        account: SellerAccount.mobifix,
        remarks: ' back glass cracked ',
      ).toJson();
      expect(j['account'], SellerAccount.mobifix.toJson());
      expect(j['remarks'], 'back glass cracked');
    });

    test('copyWith keeps the account; remarks can be cleared with an empty string', () {
      final s = CaptureSession(
        orderId: 'X1',
        mode: CaptureMode.rt,
        sessionStartedAt: DateTime(2026, 12, 10),
        account: SellerAccount.badeja,
        remarks: 'note',
      );
      expect(s.copyWith(orderId: 'X2').account, SellerAccount.badeja);
      expect(s.copyWith(orderId: 'X2').remarks, 'note');
      expect(s.copyWith(remarks: null).remarks, isNull);
    });
  });

  group('activity log line', () {
    test('carries the account after the event', () {
      final line = ActivityLogService.formatLine(
        now: DateTime(2026, 12, 10, 9, 30),
        event: 'shipment_saved',
        mode: CaptureMode.pk,
        orderId: '402-1234567-1234567',
        extra: {'account': SellerAccount.mobifix.name},
      );
      expect(line, contains('account=mobifix'));
    });
  });
}
