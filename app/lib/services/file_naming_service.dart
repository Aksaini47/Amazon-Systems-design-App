import '../models/capture_session.dart';

/// Pure utility — all filename patterns in one place.
/// Never does I/O, never has side effects.
class FileNamingService {
  /// e.g. "407-1234567-1234567_PK.mp4"
  static String videoFileName(String orderId, CaptureMode mode) {
    return '${orderId}_${mode.name.toUpperCase()}.mp4';
  }

  /// e.g. "407-1234567-1234567_PK_front.jpg"
  static String photoFileName(String orderId, CaptureMode mode, PhotoSide side) {
    return '${orderId}_${mode.name.toUpperCase()}_${side.name}.jpg';
  }

  static final _photoSideRe = RegExp(r'_([a-z]+)\.(?:jpe?g|png)$', caseSensitive: false);

  /// Which side a saved photo shows, from the end of its name.
  static PhotoSide? photoSideOf(String fileName) =>
      PhotoSide.values.asNameMap()[_photoSideRe.firstMatch(fileName)?[1]?.toLowerCase()];

  /// e.g. "407-1234567-1234567_meta.json"
  static String metaFileName(String orderId) {
    return '${orderId}_meta.json';
  }

  /// e.g. "407-1234567-1234567_compare.jpg" (Phase 3)
  static String compareFileName(String orderId) {
    return '${orderId}_compare.jpg';
  }

  // ─── Drafts ────────────────────────────────────────────────────────────

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// e.g. "2026-12-23_14-05-10"
  static String stamp(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)}_${_two(t.hour)}-${_two(t.minute)}-${_two(t.second)}';

  static final _stampRe = RegExp(r'(\d{4})-(\d{2})-(\d{2})_(\d{2})-(\d{2})-(\d{2})');

  /// The time written in a draft's file name: when a photo was taken, when a
  /// recording was stopped. Null when the name carries none.
  static DateTime? stampOf(String fileName) {
    final m = _stampRe.firstMatch(fileName);
    if (m == null) return null;
    int g(int i) => int.parse(m[i]!);
    return DateTime(g(1), g(2), g(3), g(4), g(5), g(6));
  }

  /// A new tag for one parcel. Every draft file of that parcel carries it, so
  /// its photos and its video are found together by name instead of by guessing
  /// from the time they were written.
  static String newParcelTag() => 's${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';

  static final _tagRe = RegExp(r'_(s[0-9a-z]{8,14})\.(?:mp4|jpg)$');

  /// The parcel tag in a draft's file name; null for files older than 2026-12.
  static String? parcelTagOf(String fileName) => _tagRe.firstMatch(fileName)?[1];

  /// e.g. "RT_DRAFT_2026-12-23_14-05-10_smjk3x2ab1.mp4"
  static String draftVideoName(CaptureMode mode, DateTime stoppedAt, String tag) =>
      '${mode.name.toUpperCase()}_DRAFT_${stamp(stoppedAt)}_$tag.mp4';

  /// e.g. "RT_DRAFT_front_2026-12-23_14-05-10_smjk3x2ab1.jpg"
  static String draftPhotoName(CaptureMode mode, PhotoSide side, DateTime takenAt, String tag) =>
      '${mode.name.toUpperCase()}_DRAFT_${side.name}_${stamp(takenAt)}_$tag.jpg';

  /// A recording found after a crash: `PK_RECOVERED_<time>_<tag>.mp4` when the
  /// app knows which parcel it was, else `RECOVERED_<time>_<id>.mp4`.
  static String recoveredVideoName(DateTime at, {CaptureMode? mode, String? tag}) {
    if (mode != null && tag != null) {
      return '${mode.name.toUpperCase()}_RECOVERED_${stamp(at)}_$tag.mp4';
    }
    return 'RECOVERED_${stamp(at)}_${(at.millisecondsSinceEpoch & 0xFFFFFF).toRadixString(16)}.mp4';
  }

  static bool isRecovered(String fileName) => fileName.contains('RECOVERED_');

  /// Which side a draft photo shows, from its name.
  static PhotoSide? draftPhotoSide(String fileName) {
    for (final side in PhotoSide.values) {
      if (fileName.contains('_${side.name}_')) return side;
    }
    return null;
  }

  /// Sub-folder an earlier save of the same order is kept in,
  /// e.g. "previous_2026-12-23_14-05-10".
  static const previousPrefix = 'previous_';

  /// Folder name = order ID + mode suffix so PK and RT for the same order
  /// never collide (e.g. `407-1234567-1234567-RT`).
  static String orderFolderName(String orderId, CaptureMode mode) {
    final safe = orderId.replaceAll(RegExp(r'[^\w\-.]'), '_');
    return '$safe-${mode.name.toUpperCase()}';
  }

  /// Bare Amazon order ID stripped from a storage folder name.
  static String bareOrderIdFromFolder(String folderName) {
    if (folderName.endsWith('-PK')) {
      return folderName.substring(0, folderName.length - 3);
    }
    if (folderName.endsWith('-RT')) {
      return folderName.substring(0, folderName.length - 3);
    }
    return folderName;
  }

  static CaptureMode? modeFromFolder(String folderName) {
    if (folderName.endsWith('-PK')) return CaptureMode.pk;
    if (folderName.endsWith('-RT')) return CaptureMode.rt;
    return null;
  }
}