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
}
