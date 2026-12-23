import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/camera_settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('claim photo countdown round-trips', () async {
    final initial = await CameraSettingsService.getClaimPhotoCountdown();
    await CameraSettingsService.setClaimPhotoCountdown(!initial);
    expect(await CameraSettingsService.getClaimPhotoCountdown(), !initial);
  });

  group('default label scanner, per mode (Sir, 2026-12-02)', () {
    test('is the barcode reader for both modes until Sir changes it', () async {
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.barcode);
    });

    test('PK and RT are chosen independently', () async {
      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.pk, LabelScanMethod.text);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.text);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.barcode);

      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.rt, LabelScanMethod.text);
      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.pk, LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.text);
    });

    test('the earlier single setting still applies to a mode that was never set', () async {
      SharedPreferences.setMockInitialValues({'default_scan_method': 'text'});
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.text);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.text);

      // ...until that mode is chosen: then its own value wins.
      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.rt, LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.text);
    });

    test('an unknown stored value falls back to barcode', () async {
      SharedPreferences.setMockInitialValues({'default_scan_method_pk': 'something_else'});
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.barcode);
    });

    test('restore defaults puts both back to barcode, old single value included', () async {
      SharedPreferences.setMockInitialValues({'default_scan_method': 'text'});
      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.pk, LabelScanMethod.text);
      await CameraSettingsService.setDefaultScanMethodForMode(CaptureMode.rt, LabelScanMethod.text);
      await CameraSettingsService.restoreDefaults();
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.pk), LabelScanMethod.barcode);
      expect(await CameraSettingsService.getDefaultScanMethodForMode(CaptureMode.rt), LabelScanMethod.barcode);
    });
  });

  test('timestamp watermark flag round-trips', () async {
    final initial = await CameraSettingsService.getTimestampImage();
    await CameraSettingsService.setTimestampImage(!initial);
    expect(await CameraSettingsService.getTimestampImage(), !initial);
  });

  group('per-mode settings (Sir, 2026-12-04)', () {
    const pk = CaptureMode.pk;
    const rt = CaptureMode.rt;

    test('photo countdown: PK keeps the old shared value, RT stays manual unless its old switch was on', () async {
      expect(await CameraSettingsService.getCaptureCountdownForMode(pk), 3);
      expect(await CameraSettingsService.getCaptureCountdownForMode(rt), 0, reason: 'claim countdown switch was off');

      SharedPreferences.setMockInitialValues({'capture_countdown': 5, 'claim_photo_countdown': true});
      expect(await CameraSettingsService.getCaptureCountdownForMode(pk), 5);
      expect(await CameraSettingsService.getCaptureCountdownForMode(rt), 5);
    });

    test('photo countdown is chosen separately for PK and RT', () async {
      await CameraSettingsService.setCaptureCountdownForMode(rt, 10);
      expect(await CameraSettingsService.getCaptureCountdownForMode(rt), 10);
      expect(await CameraSettingsService.getCaptureCountdownForMode(pk), 3);
      await CameraSettingsService.setCaptureCountdownForMode(pk, 0);
      expect(await CameraSettingsService.getCaptureCountdownForMode(pk), 0);
      expect(await CameraSettingsService.getCaptureCountdownForMode(rt), 10);
    });

    test('mic, auto scan delay and auto save follow the old value until a mode is set', () async {
      SharedPreferences.setMockInitialValues({
        'mic_default': true,
        'auto_scan_delay_ms': 1500,
        'auto_label_save': false,
      });
      for (final m in [pk, rt]) {
        expect(await CameraSettingsService.getMicDefaultForMode(m), isTrue);
        expect(await CameraSettingsService.getAutoScanDelayMsForMode(m), 1500);
        expect(await CameraSettingsService.getAutoLabelSaveForMode(m), isFalse);
      }
      await CameraSettingsService.setMicDefaultForMode(rt, false);
      await CameraSettingsService.setAutoScanDelayMsForMode(pk, 500);
      await CameraSettingsService.setAutoLabelSaveForMode(rt, true);
      expect(await CameraSettingsService.getMicDefaultForMode(rt), isFalse);
      expect(await CameraSettingsService.getMicDefaultForMode(pk), isTrue);
      expect(await CameraSettingsService.getAutoScanDelayMsForMode(pk), 500);
      expect(await CameraSettingsService.getAutoScanDelayMsForMode(rt), 1500);
      expect(await CameraSettingsService.getAutoLabelSaveForMode(rt), isTrue);
      expect(await CameraSettingsService.getAutoLabelSaveForMode(pk), isFalse);
    });

    test('defaults: video starts after the photos, RT needs either id, DND on', () async {
      expect(await CameraSettingsService.getPkAutoStartVideo(), isTrue);
      expect(await CameraSettingsService.getRtSaveRule(), RtSaveRule.either);
      expect(await CameraSettingsService.getDndWhileRecording(), isTrue);
    });

    test('the new choices round-trip and restore defaults clears them all', () async {
      await CameraSettingsService.setPkAutoStartVideo(false);
      await CameraSettingsService.setRtSaveRule(RtSaveRule.orderIdRequired);
      await CameraSettingsService.setDndWhileRecording(false);
      await CameraSettingsService.setCaptureCountdownForMode(pk, 10);
      await CameraSettingsService.setMicDefaultForMode(rt, true);
      expect(await CameraSettingsService.getPkAutoStartVideo(), isFalse);
      expect(await CameraSettingsService.getRtSaveRule(), RtSaveRule.orderIdRequired);
      expect(await CameraSettingsService.getDndWhileRecording(), isFalse);

      await CameraSettingsService.restoreDefaults();
      expect(await CameraSettingsService.getPkAutoStartVideo(), isTrue);
      expect(await CameraSettingsService.getRtSaveRule(), RtSaveRule.either);
      expect(await CameraSettingsService.getDndWhileRecording(), isTrue);
      expect(await CameraSettingsService.getCaptureCountdownForMode(pk), 3);
      expect(await CameraSettingsService.getMicDefaultForMode(rt), isFalse);
    });

    test('restore defaults keeps the storage folder and asks about Do Not Disturb again', () async {
      SharedPreferences.setMockInitialValues({'storage_path': '/sdcard/Mine', 'dnd_prompt_skipped': true});
      await CameraSettingsService.restoreDefaults();
      final prefs = await SharedPreferences.getInstance();
      expect(await CameraSettingsService.getStoragePath(), '/sdcard/Mine');
      expect(prefs.getBool('dnd_prompt_skipped'), isNull);
    });
  });
}
