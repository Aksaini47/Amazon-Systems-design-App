import '../services/file_naming_service.dart';

/// Groups the loose files of the Drafts folder into "sessions": one entry per
/// recorded video, with the photos that belong to it.
///
/// Why this exists (Sir, 2026-12-02: "draft mein kai baar sirf 1 order dikhta
/// hai, ()  mein bhi 1, jabki hote multiple hain; ek delete ya complete karo to
/// agla dikhta hai"): sessions used to be built from a 10-minute time window
/// that chained - every file within 10 minutes of the session's latest file
/// joined it - and when several videos fell in one session only the newest was
/// kept as "the" video. Two or three packings done a few minutes apart
/// therefore became ONE card showing ONE video; the others were still on disk
/// but invisible until the visible one was deleted or completed.
///
/// Now **every video is its own session**, and since 2026-12-23 every file of a
/// parcel carries the parcel's tag in its name
/// ([FileNamingService.parcelTagOf]), so photos and video are matched exactly.
///
/// Files from before that are matched by the order the app takes them in:
///  - PK: the front/back photos are taken BEFORE the recording starts, so a PK
///    photo belongs to the next video saved after it;
///  - RT: the claim photos are taken AFTER the video stops, so an RT photo
///    belongs to the last video saved before it;
/// each falling back to the other side when there is none — but only to a video
/// that has no photo of that side yet, or it is another parcel's — and never
/// farther than [draftPhotoWindow]. A photo with no video in reach forms a
/// photo-only session with the other such photos taken close together.
///
/// Session map (same shape the gallery always used):
///   sessionId   - unique key (mode + time of the video / first photo)
///   mode        - 'PK' | 'RT' | 'UNKNOWN'
///   videoPath   - String? (null for a photo-only session)
///   photoPaths  - `List<String>`
///   draftPaths  - `List<String>` of ALL the session's files (delete-all)
///   modifiedAt  - ISO time of the newest file
///   sizeBytes   - sum of the file sizes
///   hasRecovered- true if the video was recovered after a crash
///   videoBroken - true if that crash cut the video off: it plays nowhere
List<Map<String, dynamic>> groupDraftSessions(List<Map<String, dynamic>> drafts) {
  if (drafts.isEmpty) return [];

  final files = <_DraftFile>[
    for (final d in drafts) _DraftFile(d),
  ]..sort((a, b) => a.ms.compareTo(b.ms));

  final sessions = <_Session>[];
  final usedIds = <String>{};

  String uniqueId(String mode, int ms) {
    var id = '${mode}_$ms';
    var n = 1;
    while (!usedIds.add(id)) {
      id = '${mode}_${ms}_${n++}';
    }
    return id;
  }

  // 1. Every video anchors a session of its own.
  final videosByMode = <String, List<_Session>>{};
  final videoByTag = <String, _Session>{};
  for (final f in files.where((f) => f.isVideo)) {
    final s = _Session(uniqueId(f.mode, f.ms), f.mode)..add(f);
    sessions.add(s);
    if (f.tag != null) {
      videoByTag[f.tag!] = s;
    } else {
      (videosByMode[f.mode] ??= []).add(s);
    }
  }

  // 2. Photos join the video they were taken for: by tag, else by time.
  final taggedLoose = <String, _Session>{};
  final undecided = <_DraftFile>[];
  for (final f in files.where((f) => !f.isVideo)) {
    final tag = f.tag;
    if (tag != null) {
      final home = videoByTag[tag] ??
          (taggedLoose[tag] ??= () {
            final s = _Session(uniqueId(f.mode, f.ms), f.mode);
            sessions.add(s);
            return s;
          }());
      home.add(f);
      continue;
    }
    final home = _nearest(f, videosByMode[f.mode], ownDirection: true);
    if (home != null) {
      home.add(f);
    } else {
      undecided.add(f);
    }
  }
  final loose = <_DraftFile>[];
  for (final f in undecided) {
    final home = _nearest(f, videosByMode[f.mode], ownDirection: false);
    if (home != null && !home.sides.contains(f.side)) {
      home.add(f);
    } else {
      loose.add(f);
    }
  }

  // 3. Photos with no video in reach: photo-only sessions, one per burst.
  _Session? burst;
  for (final f in loose) {
    if (burst == null || burst.mode != f.mode || f.ms - burst.lastMs > draftPhotoWindow.inMilliseconds) {
      // A burst is per mode: close it when the mode changes.
      burst = _Session(uniqueId(f.mode, f.ms), f.mode);
      sessions.add(burst);
    }
    burst.add(f);
  }

  final out = [for (final s in sessions) s.toMap()];
  out.sort((a, b) => (b['modifiedAt'] as String).compareTo(a['modifiedAt'] as String));
  return out;
}

/// How far a photo may be from its video (PK photos precede the recording by
/// the length of the recording, so this is generous).
const draftPhotoWindow = Duration(minutes: 10);

/// The closest video in the direction [photo]'s own video must be
/// ([ownDirection]) or in the other one; null when it is too far away.
_Session? _nearest(_DraftFile photo, List<_Session>? videos, {required bool ownDirection}) {
  // PK photos come before their video, RT photos after it.
  final wantLater = (photo.mode != 'RT') == ownDirection;
  _Session? best;
  for (final v in videos ?? const <_Session>[]) {
    final gap = wantLater ? v.videoMs - photo.ms : photo.ms - v.videoMs;
    if (gap < 0 || gap > draftPhotoWindow.inMilliseconds) continue;
    if (best == null || gap < (best.videoMs - photo.ms).abs()) best = v;
  }
  return best;
}

class _DraftFile {
  final Map<String, dynamic> raw;
  final String name;
  final String mode;
  final bool isVideo;
  final int ms;

  /// The parcel it belongs to; null for files from before the tags.
  final String? tag;

  _DraftFile(this.raw)
      : name = raw['fileName'] as String,
        mode = _modeOf(raw['fileName'] as String),
        tag = FileNamingService.parcelTagOf(raw['fileName'] as String),
        isVideo = (raw['kind'] as String) == 'video',
        ms = DateTime.parse(raw['modifiedAt'] as String).millisecondsSinceEpoch;

  static String _modeOf(String fileName) {
    if (fileName.startsWith('PK_')) return 'PK';
    if (fileName.startsWith('RT_')) return 'RT';
    // RECOVERED_<time>_<id>.mp4 carries no mode.
    return 'UNKNOWN';
  }

  String? get side => FileNamingService.draftPhotoSide(name)?.name;
}

class _Session {
  final String id;
  final String mode;
  String? videoPath;
  final List<String> photos = [];
  final List<String> all = [];
  final Set<String?> sides = {};
  int size = 0;
  int lastMs = 0;

  /// When the video was saved (fixed: photos joining later move [lastMs],
  /// not this).
  int videoMs = 0;
  bool recovered = false;
  bool videoBroken = false;

  _Session(this.id, this.mode);

  void add(_DraftFile f) {
    all.add(f.raw['path'] as String);
    size += f.raw['sizeBytes'] as int;
    if (FileNamingService.isRecovered(f.name)) recovered = true;
    if (f.isVideo) {
      videoPath = f.raw['path'] as String;
      videoMs = f.ms;
      videoBroken = f.raw['broken'] == true;
    } else {
      photos.add(f.raw['path'] as String);
      sides.add(f.side);
    }
    if (f.ms > lastMs) lastMs = f.ms;
  }

  Map<String, dynamic> toMap() => {
        'sessionId': id,
        'mode': mode,
        'videoPath': videoPath,
        'photoPaths': photos,
        'draftPaths': all,
        'sizeBytes': size,
        'hasRecovered': recovered,
        'videoBroken': videoBroken,
        'modifiedAt': DateTime.fromMillisecondsSinceEpoch(lastMs).toIso8601String(),
      };
}
