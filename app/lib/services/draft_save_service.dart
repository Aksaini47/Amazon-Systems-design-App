import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';

import '../config/app_config.dart';
import '../models/capture_session.dart';
import '../utils/image_processing.dart';
import '../utils/order_id_input_formatter.dart';
import '../utils/safe_file.dart';
import 'activity_log_service.dart';
import 'camera_settings_service.dart';
import 'file_naming_service.dart';
import 'local_storage_service.dart';

/// What [DraftSaveService.saveParcel] did.
class SavedParcel {
  final CaptureSession session;

  /// Photos that could not be moved into the order; they are still in Drafts.
  final List<PhotoSide> missingPhotos;

  /// Photos a claim (or the packing record) needs that were never taken:
  /// skipped, or the camera did not manage them.
  final List<PhotoSide> notTaken;

  /// False when meta.json (AWB, verdict, remarks) could not be written.
  final bool detailsSaved;

  /// Folder an earlier save of the same order was set aside in, if any.
  final String? previousTake;

  const SavedParcel({
    required this.session,
    this.missingPhotos = const [],
    this.notTaken = const [],
    this.detailsSaved = true,
    this.previousTake,
  });

  bool get isComplete => missingPhotos.isEmpty && notTaken.isEmpty && detailsSaved;

  /// What to tell the operator, in one sentence.
  String get message {
    final id = session.orderId;
    if (isComplete && previousTake == null) return 'Saved $id';
    final without = [...missingPhotos, ...notTaken];
    final names = without.map(DraftSaveService.labelForSide).join(', ');
    return [
      if (!detailsSaved)
        'Video saved for $id, but not its details. Open it in Gallery and tap Edit to enter them.'
            '${without.isEmpty ? '' : ' Also add: $names.'}'
      else if (without.isEmpty)
        'Saved $id.'
      else
        'Saved $id, but without: $names. Open it in Gallery to add ${without.length > 1 ? 'them' : 'it'}.',
      if (previousTake != null) 'The earlier save of this order is kept too.',
    ].join(' ');
  }
}

/// Files one parcel (video + photos) from Drafts under its Order ID — the same
/// way for a parcel that was just recorded and for a draft finished later.
class DraftSaveService {
  DraftSaveService._();

  static PhotoSide? photoSideFromDraftName(String fileName) =>
      FileNamingService.draftPhotoSide(fileName);

  /// The photo to use for each side. When a side was shot twice the newest one
  /// wins: the older belongs to an attempt that was given up.
  static Map<PhotoSide, String> mapDraftPhotos(List<String> paths) {
    final map = <PhotoSide, String>{};
    for (final path in paths) {
      final side = photoSideFromDraftName(baseName(path));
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

  /// Stores a photo just taken with the in-app camera (`PhotoCaptureScreen`) as
  /// a photo of the draft whose files are [draftPaths], and returns its path.
  /// [replaces]: the photo it takes the place of, if any.
  ///
  /// The camera's own temp file is removed once copied; if the copy fails it
  /// is kept, so the shot is not lost.
  static Future<String> saveCapturedPhoto(
    XFile shot,
    CaptureMode mode,
    PhotoSide side,
    LocalStorageService storage, {
    required List<String> draftPaths,
    String? replaces,
  }) async {
    String? tag;
    for (final path in draftPaths) {
      tag ??= FileNamingService.parcelTagOf(baseName(path));
    }
    // A draft from before the parcel tags is held together by file times only.
    DateTime? groupAt;
    if (tag == null) {
      final anchor = replaces ??
          draftPaths.where((p) => p.toLowerCase().endsWith('.mp4')).firstOrNull ??
          draftPaths.firstOrNull;
      try {
        if (anchor != null) groupAt = await File(anchor).lastModified();
        // PK photos are taken before their video, RT photos after it.
        if (replaces == null) {
          groupAt = groupAt?.add(Duration(seconds: mode == CaptureMode.pk ? -1 : 1));
        }
      } catch (_) {/* then it groups by its own time */}
    }

    final saved = await storage.saveDraftPhoto(
      File(shot.path),
      mode,
      side,
      // An untagged draft must stay untagged as a whole.
      tag: tag ?? (DateTime.now().millisecondsSinceEpoch & 0xFFFFFF).toRadixString(16),
      groupAt: groupAt,
    );
    try {
      await File(shot.path).delete();
    } catch (_) {/* temp file */}
    return saved;
  }

  /// Finishes a draft from the Gallery: checks that everything required is
  /// there — before anything is touched — and files it.
  static Future<SavedParcel> promoteDraftSession({
    required String orderId,
    String? awb,
    required CaptureMode mode,
    required String videoPath,
    required Map<PhotoSide, String> photosBySide,
    QCVerdict? verdict,
    List<QCSubReason> subReasons = const [],
    String? remarks,
    LocalStorageService? storage,
  }) async {
    final video = File(videoPath);
    if (!await video.exists()) throw StateError('The video of this draft is no longer there.');
    if (await video.length() < 50000) {
      throw StateError('The video of this draft is empty or only a moment long.');
    }
    final photos = <PhotoSide, String>{};
    for (final MapEntry(:key, :value) in photosBySide.entries) {
      final f = File(value);
      if (await f.exists() && await f.length() > 0) photos[key] = value;
    }
    final missing = missingRequiredPhotos(mode, photos: photos, verdict: verdict);
    if (missing.isNotEmpty) {
      throw StateError('Missing: ${missing.map(labelForSide).join(', ')}. Add it and save again.');
    }

    // The draft's name says when the recording was stopped. Its start and
    // length are not on record, so they stay empty rather than wrong.
    final stoppedAt = FileNamingService.stampOf(baseName(videoPath)) ?? await video.lastModified();
    final saved = await saveParcel(
      orderId: orderId,
      awb: awb,
      mode: mode,
      videoPath: videoPath,
      photos: photos,
      verdict: verdict,
      subReasons: subReasons,
      remarks: remarks,
      sessionStartedAt: stoppedAt,
      videoStoppedAt: stoppedAt,
      storage: storage,
    );
    unawaited(ActivityLogService.log(
      event: 'draft_promoted',
      mode: mode,
      orderId: saved.session.orderId,
      awb: awb,
      qc: verdict?.name,
      qcSub: verdict?.logSubReasons(subReasons),
      extra: {'draft': baseName(videoPath)},
    ));
    return saved;
  }

  /// Moves a parcel's draft files into its order folder and writes meta.json.
  ///
  /// Throws only when the VIDEO could not be moved; then everything is still
  /// in Drafts. Anything less is reported in the result: a photo or a details
  /// file that fails must never cost the video.
  static Future<SavedParcel> saveParcel({
    required String orderId,
    String? awb,
    required CaptureMode mode,
    required String videoPath,
    required Map<PhotoSide, String> photos,
    QCVerdict? verdict,
    List<QCSubReason> subReasons = const [],
    String? remarks,
    required DateTime sessionStartedAt,
    DateTime? videoStartedAt,
    DateTime? videoStoppedAt,
    int? videoDurationSeconds,
    LocalStorageService? storage,
  }) async {
    final local = storage ?? LocalStorageService();
    // The folder and the files in it must carry exactly the same ID.
    final id = OrderIdFormat.clean(orderId).replaceAll(RegExp(r'[^\w\-.]'), '_');

    final photoTimes = <PhotoSide, DateTime>{};
    for (final MapEntry(key: side, value: path) in photos.entries) {
      final at = FileNamingService.stampOf(baseName(path));
      if (at != null) photoTimes[side] = at;
    }
    if (await CameraSettingsService.getTimestampImage()) {
      for (final MapEntry(key: side, value: path) in photos.entries) {
        try {
          await ImageProcessingUtils.processPhoto(
            File(path),
            addTimestamp: true,
            takenAt: photoTimes[side],
          );
        } catch (e) {
          // Better a photo without the time on it than no photo — except in the
          // demo build, whose photos must never leave unmarked.
          if (AppConfig.isDemo) rethrow;
          debugPrint('time stamp skipped for ${side.name}: $e');
        }
      }
    }

    final filed = await local.fileParcel(
      orderId: id,
      mode: mode,
      videoPath: videoPath,
      photos: photos,
    );
    for (final side in filed.failed) {
      unawaited(ActivityLogService.log(
        event: 'photo_failed',
        mode: mode,
        orderId: id,
        extra: {'side': side.name, 'where': 'save'},
      ));
    }

    final session = CaptureSession(
      orderId: id,
      awb: awb,
      mode: mode,
      sessionStartedAt: sessionStartedAt,
      videoStartedAt: videoStartedAt,
      videoStoppedAt: videoStoppedAt,
      videoDurationSeconds: videoDurationSeconds,
      videoPath: filed.videoPath,
      frontPhotoPath: filed.photos[PhotoSide.front],
      backPhotoPath: filed.photos[PhotoSide.back],
      labelPhotoPath: filed.photos[PhotoSide.label],
      contentsPhotoPath: filed.photos[PhotoSide.contents],
      serialPhotoPath: filed.photos[PhotoSide.serial],
      verdict: verdict,
      subReasons: subReasons,
      remarks: remarks,
    );
    var detailsSaved = true;
    try {
      await local.writeMetaJson(session, photoTimes: photoTimes);
    } on MetaWriteException {
      detailsSaved = false;
    }
    return SavedParcel(
      session: session,
      missingPhotos: filed.failed,
      notTaken: missingRequiredPhotos(mode, photos: photos, verdict: verdict),
      detailsSaved: detailsSaved,
      previousTake: filed.previous,
    );
  }
}
