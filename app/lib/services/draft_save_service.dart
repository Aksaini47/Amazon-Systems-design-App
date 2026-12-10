import 'dart:io';

import 'package:image_picker/image_picker.dart';

import '../models/capture_session.dart';
import '../utils/image_processing.dart';
import 'activity_log_service.dart';
import 'camera_settings_service.dart';
import 'local_storage_service.dart';

/// Promote a grouped draft session (video + photos) into a saved order.
class DraftSaveService {
  DraftSaveService._();

  static PhotoSide? photoSideFromDraftName(String fileName) {
    for (final side in PhotoSide.values) {
      if (fileName.contains('_${side.name}_')) return side;
    }
    return null;
  }

  static Map<PhotoSide, String> mapDraftPhotos(List<String> paths) {
    final map = <PhotoSide, String>{};
    for (final path in paths) {
      final name = path.split(Platform.pathSeparator).last;
      final side = photoSideFromDraftName(name);
      if (side != null) map[side] = path;
    }
    return map;
  }

  static List<PhotoSide> missingRequiredPhotos(
    CaptureMode mode, {
    required Map<PhotoSide, String> photos,
    QCVerdict? verdict,
  }) {
    if (mode == CaptureMode.pk) {
      return [
        if (!photos.containsKey(PhotoSide.front)) PhotoSide.front,
        if (!photos.containsKey(PhotoSide.back)) PhotoSide.back,
      ];
    }
    // RT QC OK needs no photos (see CaptureSession.isPhotoComplete).
    if (verdict == null || verdict == QCVerdict.ok) return const [];
    // Same order the capture flow shoots them in: label last.
    return [
      if (!photos.containsKey(PhotoSide.contents)) PhotoSide.contents,
      if (!photos.containsKey(PhotoSide.front)) PhotoSide.front,
      if (!photos.containsKey(PhotoSide.back)) PhotoSide.back,
      if (!photos.containsKey(PhotoSide.label)) PhotoSide.label,
    ];
  }

  static String labelForSide(PhotoSide side) {
    switch (side) {
      case PhotoSide.label:
        return 'Return label';
      case PhotoSide.contents:
        return 'Package contents';
      case PhotoSide.front:
        return 'Product front';
      case PhotoSide.back:
        return 'Product back';
      case PhotoSide.serial:
        return 'Serial / FPC';
    }
  }

  /// Stores a photo just taken with the in-app camera
  /// (`captureInAppPhoto`) as a draft photo and returns its path. The camera's
  /// own temp file is removed once copied.
  static Future<String> saveCapturedPhoto(
    XFile shot,
    CaptureMode mode,
    PhotoSide side,
    LocalStorageService storage,
  ) async {
    try {
      return await storage.saveDraftPhoto(File(shot.path), mode, side);
    } finally {
      try {
        await File(shot.path).delete();
      } catch (_) {}
    }
  }

  static Future<CaptureSession> promoteDraftSession({
    required String orderId,
    String? awb,
    required CaptureMode mode,
    required String videoPath,
    required Map<PhotoSide, String> photosBySide,
    QCVerdict? verdict,
    List<QCSubReason> subReasons = const [],
    SellerAccount? account,
    String? remarks,
    LocalStorageService? storage,
  }) async {
    final local = storage ?? LocalStorageService();
    final timestampOnPhotos = await CameraSettingsService.getTimestampImage();

    final videoFile = File(videoPath);
    if (!await videoFile.exists()) {
      throw Exception('Draft video missing');
    }
    if (await videoFile.length() < 50000) {
      throw Exception('Draft video is too short or empty');
    }

    final savedVideoPath = await local.promoteDraftVideo(videoPath, orderId, mode);

    final Map<PhotoSide, String> finalPaths = {};
    for (final entry in photosBySide.entries) {
      final draftPath = entry.value;
      if (!await File(draftPath).exists()) continue;
      try {
        if (timestampOnPhotos) {
          await ImageProcessingUtils.processPhoto(
            File(draftPath),
            orientation: CustomOrientation.portraitUp,
            addTimestamp: true,
          );
        }
        finalPaths[entry.key] = await local.promoteDraftPhoto(
          draftPath,
          orderId,
          mode,
          entry.key,
        );
      } catch (e) {
        throw Exception('Failed to save ${entry.key.name} photo: $e');
      }
    }

    final session = CaptureSession(
      orderId: orderId,
      awb: awb,
      mode: mode,
      sessionStartedAt: DateTime.now(),
      videoPath: savedVideoPath,
      frontPhotoPath: finalPaths[PhotoSide.front],
      backPhotoPath: finalPaths[PhotoSide.back],
      labelPhotoPath: finalPaths[PhotoSide.label],
      contentsPhotoPath: finalPaths[PhotoSide.contents],
      serialPhotoPath: finalPaths[PhotoSide.serial],
      verdict: verdict,
      subReasons: subReasons,
      account: account,
      remarks: remarks,
    );

    if (!session.isReadyToSave) {
      throw Exception('Missing required photos for this ${mode.name.toUpperCase()} session');
    }

    await local.writeMetaJson(session);

    final orderFolder = await local.getOrderFolder(orderId, mode: mode);
    await ActivityLogService.log(
      event: 'draft_promoted',
      mode: mode,
      orderId: orderId,
      awb: awb,
      qc: verdict?.name,
      qcSub: verdict?.logSubReasons(subReasons),
      extra: {
        'folder': orderFolder.path,
        if (account != null) 'account': account.name,
      },
    );

    return session;
  }
}
