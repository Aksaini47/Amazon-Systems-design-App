import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../models/capture_session.dart';
import '../../services/activity_log_service.dart';
import '../../services/draft_save_service.dart';
import '../../services/file_naming_service.dart';
import '../../services/local_storage_service.dart';
import '../../theme/rf_colors.dart';
import '../../utils/draft_sessions.dart';
import '../../utils/safe_file.dart';

/// One photo and what it shows; `side` is null when its name does not say.
typedef SidePhoto = ({String path, PhotoSide? side});

/// The order photos are shown in: what was in the parcel first, label last.
const photoSideOrder = [
  PhotoSide.contents,
  PhotoSide.front,
  PhotoSide.back,
  PhotoSide.label,
  PhotoSide.serial,
];

List<SidePhoto> _arrange(List<String> paths, PhotoSide? Function(String name) sideOf) {
  final photos = [for (final p in paths) (path: p, side: sideOf(baseName(p)))];
  return [
    for (final side in [...photoSideOrder, null]) ...photos.where((p) => p.side == side),
  ];
}

/// Capitals, letters and digits only: how ids are compared in a search.
String _searchForm(String text) => text.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');

/// A saved order, as [LocalStorageService.listOrders] describes it.
class SavedOrder {
  /// Folder name (`171-…-RT`): what the storage service calls it by.
  final String key;
  final String bareId;
  final CaptureMode? mode;
  final String folderPath;
  final String? videoPath;
  final List<SidePhoto> photos;
  final String? metaPath;

  /// When it was filmed. For an order without that on record: when its folder
  /// was last changed.
  final DateTime takenAt;
  final int sizeBytes;
  final String? awb;
  final QCVerdict? verdict;
  final String? remarks;

  /// How many earlier saves of the same order are kept inside it.
  final int earlierSaves;

  final String _searchable;

  /// [earlierSaveOf]: the order [map] is an earlier save of. Such a folder is
  /// called `previous_…`, so its Order ID and mode come from that order.
  factory SavedOrder.fromMap(Map<String, dynamic> map, {SavedOrder? earlierSaveOf}) {
    final key = map['orderId'] as String;
    final bareId = earlierSaveOf?.bareId ?? map['bareOrderId'] as String;
    final awb = map['awb'] as String?;
    return SavedOrder._(
      key: key,
      bareId: bareId,
      mode: earlierSaveOf?.mode ?? CaptureMode.values.asNameMap()[map['mode']],
      folderPath: map['folderPath'] as String,
      videoPath: map['videoPath'] as String?,
      photos: _arrange((map['photoPaths'] as List).cast<String>(), FileNamingService.photoSideOf),
      metaPath: map['metaPath'] as String?,
      takenAt: DateTime.tryParse(map['startedAt'] as String? ?? '')?.toLocal() ??
          DateTime.parse(map['modifiedAt'] as String),
      sizeBytes: map['sizeBytes'] as int,
      awb: awb,
      verdict: QCVerdict.values.asNameMap()[map['verdict']],
      remarks: map['remarks'] as String?,
      earlierSaves: (map['previousTakes'] as List).length,
      searchable: '${_searchForm(bareId)} ${_searchForm(awb ?? '')}',
    );
  }

  const SavedOrder._({
    required this.key,
    required this.bareId,
    required this.mode,
    required this.folderPath,
    required this.videoPath,
    required this.photos,
    required this.metaPath,
    required this.takenAt,
    required this.sizeBytes,
    required this.awb,
    required this.verdict,
    required this.remarks,
    required this.earlierSaves,
    required String searchable,
  }) : _searchable = searchable;

  /// A return whose verdict is a reason to claim.
  bool get isClaim => mode == CaptureMode.rt && (verdict?.triggersClaim ?? false);

  /// The photos a claim or a packing needs and this order does not have.
  List<PhotoSide> get missingSides => mode == null
      ? const []
      : DraftSaveService.missingRequiredPhotos(
          mode!,
          photos: {
            for (final p in photos)
              if (p.side != null) p.side!: p.path,
          },
          verdict: verdict,
        );

  /// True when [query] is part of the Order ID or the AWB. Hyphens and spaces
  /// do not count, on either side.
  bool matches(String query) => _searchable.contains(_searchForm(query));
}

/// What only the opened order shows, read from its meta.json.
class OrderDetails {
  final QCSubReason? subReason;
  final Duration? videoLength;

  const OrderDetails({this.subReason, this.videoLength});

  static Future<OrderDetails> read(SavedOrder order) async {
    if (order.metaPath == null) return const OrderDetails();
    try {
      final meta = jsonDecode(await File(order.metaPath!).readAsString());
      if (meta is! Map) return const OrderDetails();
      final names = meta['qc_sub_reasons'];
      final video = meta['video'];
      final seconds = video is Map ? video['duration_seconds'] : null;
      return OrderDetails(
        // Only one that belongs to the verdict counts: a stale or legacy value
        // under another verdict (the old DAMAGED + DIFFERENT pair) does not.
        subReason: (order.verdict?.subReasonChoices ?? const <QCSubReason>[])
            .where((r) => names is List && names.contains(r.name))
            .firstOrNull,
        videoLength: seconds is num ? Duration(seconds: seconds.round()) : null,
      );
    } catch (e) {
      debugPrint('details of ${order.key} not read: $e');
      return const OrderDetails();
    }
  }
}

/// A recording that is not filed under an order yet, with its photos.
class DraftSession {
  final String id;

  /// Null: recovered after a crash, and nothing says which it was.
  final CaptureMode? mode;
  final String? videoPath;
  final List<SidePhoto> photos;

  /// Every file of the draft.
  final List<String> paths;
  final DateTime takenAt;
  final int sizeBytes;
  final bool recovered;

  /// Cut off by a crash: it plays nowhere.
  final bool videoBroken;

  /// Too small to hold a real recording; it cannot be filed.
  final bool videoTooShort;

  const DraftSession._({
    required this.id,
    required this.mode,
    required this.videoPath,
    required this.photos,
    required this.paths,
    required this.takenAt,
    required this.sizeBytes,
    required this.recovered,
    required this.videoBroken,
    required this.videoTooShort,
  });

  /// All drafts, newest first.
  static Future<List<DraftSession>> list(LocalStorageService storage) async {
    final files = await storage.listDrafts();
    final tooShort = {
      for (final f in files)
        if (f['suspect'] == true) f['path'],
    };
    return [
      for (final s in groupDraftSessions(files)) DraftSession._of(s, tooShort),
    ]..sort((a, b) => b.takenAt.compareTo(a.takenAt));
  }

  factory DraftSession._of(Map<String, dynamic> map, Set<Object?> tooShort) {
    final videoPath = map['videoPath'] as String?;
    final paths = (map['draftPaths'] as List).cast<String>();
    final named = videoPath ?? paths.firstOrNull;
    return DraftSession._(
      id: map['sessionId'] as String,
      mode: CaptureMode.values.asNameMap()[(map['mode'] as String).toLowerCase()],
      videoPath: videoPath,
      photos: _arrange((map['photoPaths'] as List).cast<String>(), DraftSaveService.photoSideFromDraftName),
      paths: paths,
      // The name says when it was filmed; the file time moves with every edit.
      takenAt: (named == null ? null : FileNamingService.stampOf(baseName(named))) ??
          DateTime.parse(map['modifiedAt'] as String),
      sizeBytes: map['sizeBytes'] as int,
      recovered: map['hasRecovered'] as bool,
      videoBroken: map['videoBroken'] as bool,
      videoTooShort: tooShort.contains(videoPath),
    );
  }

  /// "the video, 3 photos"
  String get contents => [
        if (videoPath != null) 'the video',
        if (photos.isNotEmpty) countOf(photos.length, 'photo'),
      ].join(', ');

  /// Deletes every file of the draft. Returns how many are still there.
  Future<int> delete(LocalStorageService storage) async {
    var left = 0;
    for (final path in paths) {
      if (!await storage.deleteDraft(path) && await File(path).exists()) left++;
    }
    if (left == 0) {
      unawaited(ActivityLogService.log(
        event: 'draft_deleted',
        mode: mode,
        // The same name as in the lines of its recording.
        extra: {'draft': baseName(videoPath ?? paths.first)},
      ));
    }
    return left;
  }
}

// ─── Words ───────────────────────────────────────────────────────────────

String verdictName(QCVerdict v) => switch (v) {
      QCVerdict.ok => 'OK',
      QCVerdict.damaged => 'Damaged',
      QCVerdict.different => 'Different',
      QCVerdict.damagedDifferent => 'Damaged + different',
      QCVerdict.emptyBox => 'Empty box',
    };

/// The colours of the QC verdict sheet.
Color verdictColor(QCVerdict v) => switch (v) {
      QCVerdict.ok => RfColors.successLight,
      QCVerdict.damaged => RfColors.amber,
      QCVerdict.different => RfColors.errorText,
      QCVerdict.damagedDifferent => RfColors.rtText,
      QCVerdict.emptyBox => RfColors.warning,
    };

/// "Heavily damaged"
String subReasonName(QCSubReason r) => r.shortLabel[0] + r.shortLabel.substring(1).toLowerCase();

String modeName(CaptureMode? mode) => switch (mode) {
      CaptureMode.pk => 'Packing',
      CaptureMode.rt => 'Return',
      null => 'Packing or return?',
    };

String countOf(int n, String what) => '$n $what${n == 1 ? '' : 's'}';

String sizeLabel(int bytes) {
  // A few photos, without the video: "0.0 MB" says nothing.
  if (bytes < 100 * 1024) return '${(bytes / 1024).ceil()} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// "Today", "Yesterday", "12 Dec", "12 Dec 2025"
String dayLabel(DateTime t) {
  final now = DateTime.now();
  // Noon to noon, so that a change of the clocks never makes a day 23 hours.
  final days = DateTime(now.year, now.month, now.day, 12)
      .difference(DateTime(t.year, t.month, t.day, 12))
      .inHours;
  if (days == 0) return 'Today';
  if (days >= 23 && days <= 25) return 'Yesterday';
  return DateFormat(t.year == now.year ? 'd MMM' : 'd MMM yyyy').format(t);
}

String timeLabel(DateTime t) => DateFormat('HH:mm').format(t);

/// "Today, 13:18"
String whenLabel(DateTime t) => '${dayLabel(t)}, ${timeLabel(t)}';

/// "1 min 34 s", never broken over two lines.
String lengthLabel(Duration d) => [
      if (d.inMinutes > 0) '${d.inMinutes} min',
      '${d.inSeconds % 60} s',
    ].join(' ').replaceAll(' ', '\u00A0');
