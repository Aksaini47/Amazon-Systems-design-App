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
/// Now **every video is its own session**. Photos are attached to a video by
/// the order the app takes them in:
///  - PK: the front/back photos are taken BEFORE the recording starts, so a PK
///    photo belongs to the next video saved after it;
///  - RT: the claim photos are taken AFTER the video stops, so an RT photo
///    belongs to the last video saved before it;
/// each falling back to the other side when there is none, and never farther
/// than [draftPhotoWindow]. A photo with no video in reach forms a photo-only
/// session with the other such photos taken close together.
///
/// Session map (same shape the gallery always used):
///   sessionId   - unique key (mode + time of the video / first photo)
///   mode        - 'PK' | 'RT' | 'UNKNOWN'
///   videoPath   - String? (null for a photo-only session)
///   photoPaths  - `List<String>`
///   draftPaths  - `List<String>` of ALL the session's files (delete-all)
///   modifiedAt  - ISO time of the newest file
///   sizeBytes   - sum of the file sizes
///   hasRecovered- true if any file name starts with RECOVERED_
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
  for (final f in files.where((f) => f.isVideo)) {
    final s = _Session(uniqueId(f.mode, f.ms), f.mode)..add(f);
    sessions.add(s);
    (videosByMode[f.mode] ??= []).add(s);
  }

  // 2. Photos join the video they were taken for.
  final loose = <_DraftFile>[];
  for (final f in files.where((f) => !f.isVideo)) {
    final videos = videosByMode[f.mode] ?? const <_Session>[];
    final home = _videoFor(f, videos);
    if (home != null) {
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

/// The video a photo belongs to (see [groupDraftSessions]), or null.
_Session? _videoFor(_DraftFile photo, List<_Session> videos) {
  final window = draftPhotoWindow.inMilliseconds;
  _Session? before; // the latest video saved at or before the photo
  _Session? after; // the earliest video saved at or after it
  for (final v in videos) {
    if (v.videoMs <= photo.ms) before = v;
    if (v.videoMs >= photo.ms && after == null) after = v;
  }
  bool near(_Session? v) => v != null && (v.videoMs - photo.ms).abs() <= window;

  // PK photos come first, RT photos after the video.
  final first = photo.mode == 'RT' ? before : after;
  final second = photo.mode == 'RT' ? after : before;
  if (near(first)) return first;
  if (near(second)) return second;
  return null;
}

class _DraftFile {
  final Map<String, dynamic> raw;
  final String name;
  final String mode;
  final bool isVideo;
  final int ms;

  _DraftFile(this.raw)
      : name = raw['fileName'] as String,
        mode = _modeOf(raw['fileName'] as String),
        isVideo = (raw['kind'] as String) == 'video',
        ms = DateTime.parse(raw['modifiedAt'] as String).millisecondsSinceEpoch;

  static String _modeOf(String fileName) {
    if (fileName.startsWith('PK_')) return 'PK';
    if (fileName.startsWith('RT_')) return 'RT';
    // RECOVERED_<time>_<id>.mp4 carries no mode.
    return 'UNKNOWN';
  }
}

class _Session {
  final String id;
  final String mode;
  String? videoPath;
  final List<String> photos = [];
  final List<String> all = [];
  int size = 0;
  int lastMs = 0;

  /// When the video was saved (fixed: photos joining later move [lastMs],
  /// not this).
  int videoMs = 0;
  bool recovered = false;

  _Session(this.id, this.mode);

  void add(_DraftFile f) {
    all.add(f.raw['path'] as String);
    size += f.raw['sizeBytes'] as int;
    if (f.name.startsWith('RECOVERED_')) recovered = true;
    if (f.isVideo) {
      videoPath = f.raw['path'] as String;
      videoMs = f.ms;
    } else {
      photos.add(f.raw['path'] as String);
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
        'modifiedAt': DateTime.fromMillisecondsSinceEpoch(lastMs).toIso8601String(),
      };
}
