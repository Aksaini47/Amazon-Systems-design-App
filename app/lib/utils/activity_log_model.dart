import '../models/capture_session.dart';
import '../services/file_naming_service.dart';

/// Turns the plain-text activity log into something a person can read: events
/// in plain words, grouped per order, with a result per order.
///
/// Nothing is thrown away — every group keeps its raw lines verbatim (see
/// [ActivityEvent.raw]) and the screen shows them under "Technical details".
///
/// Pure Dart, no widgets: this is the part that is unit-tested.

// ─── One log line ────────────────────────────────────────────────────────

/// One parsed line of `activity_YYYY-MM-DD.txt`:
/// `2026-10-24 11:02:09 | RT | order=402-… | awb=… | event=qc_verdict | qc=damaged | …`
class ActivityEvent {
  /// The line exactly as written.
  final String raw;
  final DateTime? time;

  /// 'PK' / 'RT', or null (app-level events).
  final String? mode;
  final String event;
  final String? orderId;
  final String? awb;
  final String? qc;
  final String? qcSub;

  /// Every other `key=value` of the line.
  final Map<String, String> extra;

  /// The app run the line was written in (`session=`), or null for lines
  /// written before sessions existed.
  final String? session;

  const ActivityEvent({
    required this.raw,
    required this.time,
    required this.mode,
    required this.event,
    required this.orderId,
    required this.awb,
    required this.qc,
    required this.qcSub,
    required this.extra,
    this.session,
  });
}

final _stamp = RegExp(r'^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})');

/// Parses one log line. Never throws: a line that is not in the usual shape
/// comes back as an `event: note` carrying the raw text.
ActivityEvent parseActivityLine(String line) {
  final raw = line.trimRight();
  final parts = raw.split(' | ');

  DateTime? time;
  final m = _stamp.firstMatch(parts.first);
  if (m != null) {
    time = DateTime(
      int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!),
      int.parse(m[4]!), int.parse(m[5]!), int.parse(m[6]!),
    );
  }

  String? mode, event, orderId, awb, qc, qcSub, session;
  final extra = <String, String>{};
  String? lastKey; // a value that itself contained " | " continues here
  for (var i = time == null ? 0 : 1; i < parts.length; i++) {
    final p = parts[i].trim();
    if (p.isEmpty) continue;
    if (p == 'PK' || p == 'RT') {
      mode = p;
      continue;
    }
    final eq = p.indexOf('=');
    if (eq <= 0) {
      if (lastKey != null) {
        if (lastKey == '\u0000event') {
          event = '$event | $p';
        } else {
          extra[lastKey] = '${extra[lastKey]} | $p';
        }
      }
      continue;
    }
    final key = p.substring(0, eq);
    final value = p.substring(eq + 1);
    switch (key) {
      case 'order':
        orderId = value;
        lastKey = null;
      case 'awb':
        awb = value;
        lastKey = null;
      case 'event':
        event = value;
        lastKey = '\u0000event';
      case 'qc':
        qc = value;
        lastKey = null;
      case 'qc_sub':
        qcSub = value;
        lastKey = null;
      case 'session':
        session = value;
        lastKey = null;
      default:
        extra[key] = value;
        lastKey = key;
    }
  }

  return ActivityEvent(
    raw: raw,
    time: time,
    mode: mode,
    event: event ?? 'note',
    orderId: (orderId == null || orderId.isEmpty) ? null : orderId,
    awb: (awb == null || awb.isEmpty) ? null : awb,
    qc: (qc == null || qc.isEmpty) ? null : qc,
    qcSub: (qcSub == null || qcSub.isEmpty) ? null : qcSub,
    extra: extra,
    session: (session == null || session.isEmpty) ? null : session,
  );
}

// ─── Plain words ─────────────────────────────────────────────────────────

enum ActivitySeverity { info, success, warning, error }

/// What one event says, in words.
class ActivityEventInfo {
  final String label;

  /// A second, smaller line (a duration, an error text), or null.
  final String? detail;
  final ActivitySeverity severity;

  /// Housekeeping that is hidden from the story until asked for (camera
  /// start-up, files written ...).
  final bool minor;

  const ActivityEventInfo(this.label, {this.detail, this.severity = ActivitySeverity.info, this.minor = false});
}

String _photoName(String? side) => switch (side) {
      'label' => 'Return label',
      'contents' => 'Package contents',
      'front' => 'Product front',
      'back' => 'Product back',
      'serial' => 'Serial / FPC',
      _ => side == null || side.isEmpty ? 'Photo' : side,
    };

/// "72" seconds -> "1 min 12 s".
String activityDuration(String? seconds) {
  final s = int.tryParse(seconds ?? '');
  if (s == null) return '';
  if (s < 60) return '$s s';
  final m = s ~/ 60;
  final r = s % 60;
  return r == 0 ? '$m min' : '$m min $r s';
}

String _millis(String? ms) {
  final v = int.tryParse(ms ?? '');
  if (v == null) return '';
  return v < 1000 ? '$v ms' : '${(v / 1000).toStringAsFixed(1)} s';
}

String _megabytes(String? bytes) {
  final v = int.tryParse(bytes ?? '');
  if (v == null) return '';
  return '${(v / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _short(String text, [int max = 140]) {
  final t = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= max ? t : '${t.substring(0, max - 1)}…';
}

/// "damagedDifferent" -> "Damaged + Different".
String activityQcName(String? qc) {
  if (qc == null || qc.isEmpty) return '';
  for (final v in QCVerdict.values) {
    if (v.name == qc) {
      return switch (v) {
        QCVerdict.ok => 'OK',
        QCVerdict.damaged => 'Damaged',
        QCVerdict.different => 'Different item',
        QCVerdict.damagedDifferent => 'Damaged + Different',
        QCVerdict.emptyBox => 'Empty box',
      };
    }
  }
  return _prettify(qc);
}

/// "heavilyDamaged+minorDamage" -> "Heavily damaged, Minor damage".
String activityQcSubName(String? sub) {
  if (sub == null || sub.isEmpty) return '';
  return sub.split('+').map((name) {
    for (final r in QCSubReason.values) {
      if (r.name == name) {
        final t = r.shortLabel.toLowerCase();
        return t[0].toUpperCase() + t.substring(1);
      }
    }
    return _prettify(name);
  }).join(', ');
}

String _prettify(String id) {
  final spaced = id
      .replaceAll('_', ' ')
      .replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]!.toLowerCase()}')
      .trim();
  if (spaced.isEmpty) return id;
  return spaced[0].toUpperCase() + spaced.substring(1);
}

String _autoSaveReason(String? reason) => switch (reason) {
      'setting_off' => 'auto-save is switched off',
      'order_id_invalid' => 'the Order ID is not complete',
      'awb_missing' => 'the AWB was not read yet',
      'awb_needs_review' => 'the AWB needs checking',
      'awb_not_12_digits' => 'the AWB is too short',
      'order_id_conflict' => 'two different Order IDs were read',
      'duplicate' => 'this Order ID or AWB is already saved',
      'after_rescan' => 'the label was scanned again',
      'remarks_typed' => 'there are remarks',
      'field_in_use' => 'a field was being typed in',
      'orders_loading' => 'the saved orders were still being read',
      'orders_unknown' => 'the saved orders could not be read',
      _ => reason == null || reason.isEmpty ? 'a check failed' : reason.replaceAll('_', ' '),
    };

/// One event in plain words.
ActivityEventInfo describeActivityEvent(ActivityEvent e) {
  final x = e.extra;
  final error = x['error'] == null ? null : _short(x['error']!);
  switch (e.event) {
    case 'app_open':
      return const ActivityEventInfo('App opened');
    case 'app_error':
      // Nobody caught it; `at` tells whoever fixes it where to look.
      return ActivityEventInfo('The app had an error',
          detail: [error, x['at']].where((t) => t != null && t.isNotEmpty).join(' · '), severity: ActivitySeverity.error);
    case 'camera_ready':
      final took = _millis(x['init_ms']);
      return ActivityEventInfo('Camera ready', detail: took.isEmpty ? null : 'started in $took', minor: true);
    case 'camera_init_failed':
      return ActivityEventInfo('Camera could not start', detail: error, severity: ActivitySeverity.error);
    case 'camera_init_blocked':
      return const ActivityEventInfo('Camera start skipped (already busy)', minor: true);
    case 'camera_dispose_failed':
      return ActivityEventInfo('Camera did not close cleanly', detail: error, severity: ActivitySeverity.warning, minor: true);
    case 'camera_error':
      // What the camera complained about while open; it usually recovers.
      return ActivityEventInfo('Camera reported an error', detail: error, severity: ActivitySeverity.warning);
    case 'camera_plugin_healed':
      return const ActivityEventInfo('Stuck camera was reset', minor: true);
    case 'dnd_engage':
      return ActivityEventInfo(x['granted'] == 'false' ? 'Do Not Disturb not allowed' : 'Do Not Disturb on', minor: true);
    case 'dnd_prompt_skipped':
      return const ActivityEventInfo('Do Not Disturb prompt skipped', minor: true);
    case 'dnd_restored':
      return const ActivityEventInfo('Do Not Disturb switched back', minor: true);
    case 'video_start':
      return const ActivityEventInfo('Recording started');
    case 'video_start_ok':
      return const ActivityEventInfo('Camera is recording', minor: true);
    case 'record_start_failed':
      return ActivityEventInfo('Recording did not start', detail: error, severity: ActivitySeverity.error);
    case 'recording_interrupted':
      final gap = activityDuration(x['seconds']);
      return ActivityEventInfo('App was left while recording',
          detail: gap.isEmpty ? null : '$gap missing in the video', severity: ActivitySeverity.warning);
    case 'video_stop_timeout':
      return const ActivityEventInfo('Camera did not stop in time', severity: ActivitySeverity.error);
    case 'video_abandoned':
      return x['kept'] == 'false'
          ? const ActivityEventInfo('Left before saving - video not kept', severity: ActivitySeverity.error)
          : const ActivityEventInfo('Left before saving - video kept in Drafts', severity: ActivitySeverity.warning);
    case 'video_discarded':
      return ActivityEventInfo(x['reason'] == 'too_short' ? 'Too short - not kept' : 'Recording discarded');
    case 'video_stop':
      final d = activityDuration(x['duration_sec']);
      // `by=camera`: nobody stopped it, the camera could not write any more.
      final byItself = x['by'] == 'camera';
      return ActivityEventInfo(byItself ? 'Recording ended by itself' : 'Recording stopped',
          detail: d.isEmpty ? null : 'length $d', severity: byItself ? ActivitySeverity.error : ActivitySeverity.info);
    case 'video_stop_failed':
      return ActivityEventInfo('Recording could not be stopped cleanly', detail: error, severity: ActivitySeverity.error);
    case 'draft_saved':
      final size = _megabytes(x['size']);
      final salvaged = x['salvaged'] == 'true';
      return ActivityEventInfo(
        salvaged ? 'Video recovered and kept as a draft' : 'Video kept safely as a draft',
        detail: size.isEmpty ? null : size,
        severity: salvaged ? ActivitySeverity.warning : ActivitySeverity.info,
      );
    case 'draft_retained':
      return const ActivityEventInfo('Not finished - kept in Drafts', severity: ActivitySeverity.warning);
    case 'draft_promoted':
      return const ActivityEventInfo('Draft saved as an order', severity: ActivitySeverity.success);
    case 'draft_deleted':
      return const ActivityEventInfo('Draft deleted', severity: ActivitySeverity.warning);
    case 'order_deleted':
      return const ActivityEventInfo('Order deleted', severity: ActivitySeverity.warning);
    case 'capture_reset':
      return const ActivityEventInfo('Ready for the next recording', minor: true);
    case 'qc_verdict':
      final main = activityQcName(e.qc);
      final sub = x['qc_sub_label'] ?? activityQcSubName(e.qcSub);
      return ActivityEventInfo(
        main.isEmpty ? 'QC reason chosen' : 'QC reason: $main',
        detail: sub.isEmpty ? null : sub,
      );
    case 'photo_saved':
      return ActivityEventInfo('Photo taken - ${_photoName(x['type'])}');
    case 'photo_failed':
      // `where=save`: the photo exists, it just did not move with the video.
      if (x['where'] == 'save') {
        return ActivityEventInfo('Photo left in Drafts - ${_photoName(x['side'] ?? x['type'])}',
            detail: 'it could not be moved to the order', severity: ActivitySeverity.error);
      }
      return ActivityEventInfo('Photo failed - ${_photoName(x['type'] ?? x['side'])}',
          detail: error, severity: ActivitySeverity.error);
    case 'photo_changed':
      final side = _photoName(x['side']);
      final action = x['action'] ?? '';
      if (action == 'retake') return ActivityEventInfo('Retaking photo - $side');
      if (action == 'retake_undone') return ActivityEventInfo('Photo from before kept - $side');
      if (action.startsWith('moved to ')) {
        return ActivityEventInfo('Photo moved', detail: '$side → ${_photoName(action.substring(9))}');
      }
      return ActivityEventInfo('Photo ${action.isEmpty ? 'changed' : action} - $side',
          severity: action == 'removed' ? ActivitySeverity.warning : ActivitySeverity.info);
    case 'label_popup_open':
      return ActivityEventInfo('Label screen opened',
          detail: x['barcode_mode'] == 'false' ? 'text (OCR) scanner' : 'barcode scanner', minor: true);
    case 'barcode_scanner_first_detection':
      final t = _millis(x['ms_since_open']);
      return ActivityEventInfo('First barcode read', detail: t.isEmpty ? null : 'after $t', minor: true);
    case 'barcode_scanner_stuck':
      return const ActivityEventInfo('Barcode camera was not starting', severity: ActivitySeverity.warning);
    case 'barcode_scanner_retry':
      return const ActivityEventInfo('Barcode scanner restarted', minor: true);
    case 'auto_save_blocked':
      return ActivityEventInfo('Auto-save waited', detail: _autoSaveReason(x['reason']), severity: ActivitySeverity.warning, minor: true);
    case 'barcode_saved':
      final auto = x['auto_source'] != null && x['auto_source'] != 'manual';
      return ActivityEventInfo(
        'Order ID and AWB confirmed',
        detail: auto ? 'saved automatically' : 'saved with the Save button',
      );
    case 'shipment_saved':
      return const ActivityEventInfo('Order saved', severity: ActivitySeverity.success);
    case 'shipment_save_failed':
      return ActivityEventInfo('Order could not be saved', detail: error, severity: ActivitySeverity.error);
    case 'meta_written':
      return const ActivityEventInfo('Order details file written', minor: true);
    case 'meta_failed':
      // Only the details file: the media was filed before it was written.
      return const ActivityEventInfo('Order details not written',
          detail: 'video and photos are safe', severity: ActivitySeverity.error);
    case 'order_metadata_updated':
      final prev = x['previousId'];
      return ActivityEventInfo(
        'Order edited',
        detail: prev != null && prev != e.orderId ? 'Order ID changed from $prev' : null,
      );
    case 'orphan_sweep':
      final n = x['recovered'] ?? '0';
      if (x['failed'] case final String failed) {
        return ActivityEventInfo('A recording could not be recovered after a crash',
            detail: '$failed not copied, $n recovered', severity: ActivitySeverity.error);
      }
      // A sweep that only cleared copies is housekeeping, not a crash.
      if (n == '0') {
        return ActivityEventInfo('Old temporary copies cleaned up',
            detail: x['cache_photos_dropped'] == null
                ? 'duplicates: ${x['cache_duplicates_dropped'] ?? '0'}, old recoveries: ${x['old_recoveries_dropped'] ?? '0'}'
                : 'photos: ${x['cache_photos_dropped']}',
            minor: true);
      }
      return ActivityEventInfo('Recordings recovered after a crash', detail: '$n recovered', severity: ActivitySeverity.warning);
    case 'record_blocked_low_storage':
      final free = _megabytes(x['free_bytes']);
      return ActivityEventInfo('Recording blocked - storage is low',
          detail: free.isEmpty ? null : '$free free', severity: ActivitySeverity.error);
    case 'record_autostop_low_storage':
      final free = _megabytes(x['free_bytes']);
      return ActivityEventInfo('Recording stopped - storage ran out',
          detail: free.isEmpty ? null : '$free free', severity: ActivitySeverity.error);
    case 'record_start_blocked':
      final why = switch (x['reason']) {
        'camera_not_ready' => 'camera not ready',
        'camera_transitioning' => 'camera was switching',
        final r? => r.replaceAll('_', ' '),
        _ => null,
      };
      return ActivityEventInfo('Recording could not start', detail: why, severity: ActivitySeverity.warning);
    case 'note':
      return ActivityEventInfo(_short(e.raw));
    default:
      return ActivityEventInfo(_prettify(e.event));
  }
}

// ─── Groups ──────────────────────────────────────────────────────────────

/// How an order's story ended, for the coloured result chip.
enum ActivityOutcome {
  /// Saved as an order.
  saved,

  /// Recorded but left in Drafts.
  draft,

  /// Something failed and it was not saved.
  problem,

  /// Only an edit of an already saved order.
  edited,

  /// Started but nothing says how it ended.
  incomplete,

  /// The order or the draft was deleted afterwards.
  deleted,
}

/// Events about an order that is already on the phone. They say nothing about a
/// recording that is still open.
const _editEvents = {'order_metadata_updated', 'meta_written', 'meta_failed', 'photo_changed', 'order_deleted'};

/// Events that say what happened in a recording session, as opposed to
/// housekeeping. A session with none of these is folded into the day's
/// app-level group instead of becoming a card.
const _sessionEvents = {
  'video_start', 'video_stop', 'video_stop_failed', 'video_stop_timeout', 'video_abandoned', 'video_discarded',
  'record_start_failed', 'recording_interrupted', 'draft_saved', 'draft_retained', 'qc_verdict', 'photo_saved',
  'photo_failed', 'barcode_saved', 'shipment_saved', 'shipment_save_failed', 'draft_promoted',
  'order_metadata_updated', 'record_blocked_low_storage', 'record_autostop_low_storage',
};

/// After one of these, later lines of the same mode belong to something else.
const _closingEvents = {'capture_reset', 'draft_retained', 'video_abandoned', 'video_discarded', 'record_start_failed'};

/// One order's events in a day - or the day's app-level events.
class ActivityGroup {
  final bool isSystem;
  final String? mode;
  String? orderId;
  final List<ActivityEvent> events = [];

  ActivityGroup({required this.isSystem, this.mode, this.orderId});

  DateTime? get start => events.isEmpty ? null : events.first.time;
  DateTime? get end => events.isEmpty ? null : events.last.time;

  /// Latest value seen for each field.
  String? get awb => _last((e) => e.awb);
  String? get qc => _last((e) => e.qc);
  String? get qcSub => _last((e) => e.qcSub);

  /// The app run this order's lines were written in (the first one named).
  String? get session {
    for (final e in events) {
      if (e.session != null) return e.session;
    }
    return null;
  }

  String? _last(String? Function(ActivityEvent e) pick) {
    for (var i = events.length - 1; i >= 0; i--) {
      final v = pick(events[i]);
      if (v != null) return v;
    }
    return null;
  }

  bool _has(Set<String> names) => events.any((e) => names.contains(e.event));

  bool get _videoNotKept => events.any((e) => e.event == 'video_abandoned' && e.extra['kept'] == 'false');

  static const _savedEvents = {'shipment_saved', 'draft_promoted'};
  static const _deleteEvents = {'order_deleted', 'draft_deleted'};
  static const _draftEvents = {'draft_saved', 'draft_retained', 'video_abandoned'};
  static const _failEvents = {
    'shipment_save_failed',
    'video_stop_failed',
    'video_stop_timeout',
    'record_start_failed',
    'record_blocked_low_storage',
    'record_autostop_low_storage',
    'meta_failed',
  };

  /// Nothing but edits: no parcel was handled here.
  bool get editOnly => events.isNotEmpty && events.every((e) => _editEvents.contains(e.event));

  ActivityOutcome get outcome {
    // Saved and deleted undo each other: the later line wins.
    for (var i = events.length - 1; i >= 0; i--) {
      if (_deleteEvents.contains(events[i].event)) return ActivityOutcome.deleted;
      if (_savedEvents.contains(events[i].event)) return ActivityOutcome.saved;
    }
    if (_has(_failEvents) || _videoNotKept) return ActivityOutcome.problem;
    if (editOnly) return ActivityOutcome.edited;
    if (_has(_draftEvents)) return ActivityOutcome.draft;
    return ActivityOutcome.incomplete;
  }

  /// Events that went wrong (red), saved or not.
  int get issueCount =>
      events.where((e) => describeActivityEvent(e).severity == ActivitySeverity.error).length;

  /// What went wrong, in words: the latest failure, and how many came before
  /// it. '' when nothing did.
  String get problemText {
    var latest = '';
    var n = 0;
    for (final e in events) {
      final info = describeActivityEvent(e);
      if (info.severity != ActivitySeverity.error) continue;
      latest = info.label;
      n++;
    }
    return n < 2 ? latest : '$latest (+${n - 1} more)';
  }

  int get photoCount => events.where((e) => e.event == 'photo_saved').length;

  /// "1 min 12 s" of the recording, or ''.
  String get videoLength {
    for (var i = events.length - 1; i >= 0; i--) {
      if (events[i].event == 'video_stop') return activityDuration(events[i].extra['duration_sec']);
    }
    return '';
  }

  /// Steps shown by default (housekeeping left out).
  List<ActivityEvent> get majorEvents =>
      events.where((e) => !describeActivityEvent(e).minor).toList();
}

/// One calendar day, grouped.
class ActivityDayModel {
  final DateTime day;

  /// Orders / sessions of the day, newest first.
  final List<ActivityGroup> groups;

  /// App-level events of the day (app opened, recovery ...), or null.
  final ActivityGroup? system;

  const ActivityDayModel(this.day, this.groups, this.system);

  /// Parcels handled: each Order ID once per PK / RT. Takes without an ID and
  /// cards that only hold an edit are not parcels.
  int get orderCount => {
        for (final g in groups)
          if (g.orderId != null && !g.editOnly) '${g.mode} ${g.orderId}',
      }.length;
  int count(ActivityOutcome o) => groups.where((g) => g.outcome == o).length;
  int get problemCount => groups.where((g) => g.outcome == ActivityOutcome.problem || g.issueCount > 0).length;
  int get eventCount => groups.fold(system?.events.length ?? 0, (n, g) => n + g.events.length);
}

/// Groups one day's lines per order.
///
/// Lines of a capture carry no Order ID until the label is scanned at the end
/// (and RT photos come before it), so lines with a mode but no order are kept
/// in the recording session they belong to - from `video_start` until the
/// session ends - and take the Order ID when it turns up.
ActivityDayModel groupActivityDay(DateTime day, List<String> lines) {
  final events = [for (final l in lines) if (l.trim().isNotEmpty) parseActivityLine(l)];

  final groups = <ActivityGroup>[];
  final system = ActivityGroup(isSystem: true);
  final open = <String, ActivityGroup?>{'PK': null, 'RT': null};
  final pendingTech = <String, List<ActivityEvent>>{'PK': [], 'RT': []};

  ActivityGroup newGroup(String? mode, String? orderId) {
    final g = ActivityGroup(isSystem: false, mode: mode, orderId: orderId);
    groups.add(g);
    return g;
  }

  // Housekeeping from just before a session (camera start-up) belongs to it.
  // The reset after the previous parcel, errors and older lines do not: they
  // gave the next card the wrong start time and someone else's problems.
  void takePending(ActivityGroup g, String? mode, DateTime? at) {
    final waiting = pendingTech[mode];
    if (waiting == null) return;
    for (final p in waiting) {
      final near = p.event != 'capture_reset' &&
          describeActivityEvent(p).severity != ActivitySeverity.error &&
          (at == null || p.time == null || at.difference(p.time!) <= const Duration(minutes: 2));
      (near ? g.events : system.events).add(p);
    }
    waiting.clear();
  }

  // The details file is written just before the line that names the order (or
  // that records its new name): that leaves an edit-only card to fold back in.
  void foldStubs(ActivityGroup target, {Duration? within, DateTime? at}) {
    final stubs = [
      for (final g in groups)
        if (g != target &&
            g.orderId == target.orderId &&
            g.mode == target.mode &&
            g.editOnly &&
            (within == null || at == null || g.end == null || at.difference(g.end!) <= within))
          g,
    ];
    for (final stub in stubs) {
      target.events.addAll(stub.events);
      groups.remove(stub);
    }
  }

  // An order edited to another Order ID keeps its story.
  ActivityGroup? rename(String from, String to, String? mode) {
    final i = groups.lastIndexWhere((g) => g.orderId == from && g.mode == mode);
    if (i < 0) return null;
    final target = groups[i]..orderId = to;
    foldStubs(target);
    return target;
  }

  // Whether [x] is the line that says the draft video [name] was made. Most do
  // not name the file, but the file name carries the time it was written.
  Duration? sinceDraft(ActivityEvent x, String name) {
    final made = x.event == 'draft_saved' || (x.event == 'video_abandoned' && x.extra['kept'] != 'false');
    final at = FileNamingService.stampOf(name);
    if (!made || x.extra['draft'] != null || x.time == null || at == null || name.contains('RECOVERED_')) return null;
    final gap = x.time!.difference(at);
    return gap >= const Duration(seconds: -2) && gap < const Duration(minutes: 3) ? gap : null;
  }

  // The session (no Order ID yet) that holds the draft video [name].
  ActivityGroup? draftGroup(String? name, String? mode) {
    if (name == null) return null;
    final unnamed = [
      for (final g in groups)
        if (g.orderId == null && (mode == null || g.mode == mode)) g,
    ];
    for (final g in unnamed) {
      if (g.events.any((e) => e.extra['draft'] == name)) return g;
    }
    ActivityGroup? best;
    Duration? bestGap;
    for (final g in unnamed) {
      for (final e in g.events) {
        final gap = sinceDraft(e, name);
        if (gap != null && (bestGap == null || gap < bestGap)) {
          best = g;
          bestGap = gap;
        }
      }
    }
    return best;
  }

  // Back from the capture screen writes no line, so the take just left still
  // looks open when the Gallery asks for the Order ID of an older draft. Once
  // the draft is named, that recording must not keep the other one's ID.
  void separateOtherTake(ActivityGroup g, String? name, String? mode) {
    if (name == null || name.contains('RECOVERED_') || FileNamingService.stampOf(name) == null) return;
    if (g.events.any((x) => const {'shipment_saved', 'draft_promoted', 'shipment_save_failed'}.contains(x.event))) return;
    final takes = g.events.where((x) => x.event == 'draft_saved');
    if (takes.isEmpty || takes.any((x) => x.extra['draft'] == name || sinceDraft(x, name) != null)) return;
    final cut = g.events.lastIndexWhere(
        (x) => x.orderId == null && (x.event == 'draft_saved' || x.event == 'qc_verdict' || x.event.startsWith('photo_')));
    newGroup(mode, null).events.addAll(g.events.sublist(0, cut + 1));
    g.events.removeRange(0, cut + 1);
  }

  for (final e in events) {
    final m = e.mode;
    // The ID on a blocked auto-save is what the scanner read, and the operator
    // may correct it before saving: it must not name the card.
    final id = e.event == 'auto_save_blocked' ? null : e.orderId;

    if (e.event == 'app_open') {
      // A new app run: whatever was still open can no longer get an Order ID.
      open['PK'] = open['RT'] = null;
      for (final waiting in pendingTech.values) {
        system.events.addAll(waiting);
        waiting.clear();
      }
    }

    if (e.event == 'draft_deleted') {
      // Deleted from the gallery: never part of a recording that is still open.
      (draftGroup(e.extra['draft'], m)?.events ?? system.events).add(e);
    } else if (id != null) {
      final previousId = e.event == 'order_metadata_updated' ? e.extra['previousId'] : null;
      var g = previousId != null && previousId != id ? rename(previousId, id, m) : null;
      if (g == null) {
        final o = m == null ? null : open[m];
        // An edit of a saved order says nothing about a recording that is still
        // open, and a session left dangling (hours ago, or by an earlier app
        // run) must not swallow a later order either.
        // A promoted draft belongs to the card that recorded it, not to
        // whatever happens to be open.
        final from = e.event == 'draft_promoted' ? draftGroup(e.extra['draft'], m) : null;
        final canAdopt = o != null &&
            o.orderId == null &&
            (from == null || from == o) &&
            !_editEvents.contains(e.event) &&
            (e.session == null || e.session == o.session) &&
            (o.end == null || e.time == null || e.time!.difference(o.end!) <= const Duration(hours: 3));
        if (o != null && (canAdopt || o.orderId == id)) {
          o.orderId = id;
          foldStubs(o, within: const Duration(minutes: 2), at: e.time);
          g = o;
        } else {
          final i = groups.lastIndexWhere((x) => x.orderId == id && (m == null || x.mode == m));
          if (i >= 0) {
            g = groups[i];
          } else {
            g = newGroup(m, id);
            if (m != null && open[m] == null && !_editEvents.contains(e.event)) open[m] = g;
          }
        }
      }
      // An edit is not a session: the camera lines waiting for one are not its
      // own, and would turn it into a second, "not finished" card.
      if (!_editEvents.contains(e.event)) takePending(g, m, e.time);
      if (e.event == 'draft_promoted') separateOtherTake(g, e.extra['draft'], m);
      g.events.add(e);
      if (e.event == 'draft_promoted') {
        // The draft's own card (its recording) is the start of this order's.
        final draft = draftGroup(e.extra['draft'], m);
        if (draft != null) {
          g.events.insertAll(0, draft.events);
          groups.remove(draft);
          if (m != null && open[m] == draft) open[m] = null;
        }
      }
      if (m != null &&
          (_closingEvents.contains(e.event) ||
              e.event == 'shipment_saved' ||
              e.event == 'draft_promoted' ||
              e.event == 'shipment_save_failed')) {
        open[m] = null;
      }
    } else if (m == null) {
      system.events.add(e);
    } else {
      var g = open[m];
      if (e.event == 'video_start') {
        // Packing photos come before the video: the take is theirs.
        final afterPhotos = g != null &&
            g.orderId == null &&
            g.events.any((x) => x.event.startsWith('photo_')) &&
            g.events.every((x) => x.event.startsWith('photo_') || !_sessionEvents.contains(x.event)) &&
            (g.end == null || e.time == null || e.time!.difference(g.end!) <= const Duration(minutes: 10));
        if (!afterPhotos) g = open[m] = newGroup(m, null);
        takePending(g, m, e.time);
        g.events.add(e);
      } else if (g != null) {
        g.events.add(e);
      } else if (_sessionEvents.contains(e.event)) {
        g = open[m] = newGroup(m, null);
        takePending(g, m, e.time);
        g.events.add(e);
      } else {
        pendingTech[m]!.add(e);
      }
      if (g != null && _closingEvents.contains(e.event)) open[m] = null;
    }
  }

  // Housekeeping that never joined a session, sessions that are only
  // housekeeping and takes that were thrown away belong to the day's app-level
  // group.
  for (final list in pendingTech.values) {
    system.events.addAll(list);
  }
  final real = <ActivityGroup>[];
  for (final g in groups) {
    if (g.orderId == null &&
        (!g.events.any((e) => _sessionEvents.contains(e.event)) || g.events.any((e) => e.event == 'video_discarded'))) {
      system.events.addAll(g.events);
    } else {
      real.add(g);
    }
  }
  system.events.sort((a, b) => _cmpTime(a.time, b.time));
  real.sort((a, b) => _cmpTime(b.start, a.start)); // newest first
  return ActivityDayModel(day, real, system.events.isEmpty ? null : system);
}

int _cmpTime(DateTime? a, DateTime? b) {
  if (a == null && b == null) return 0;
  if (a == null) return -1;
  if (b == null) return 1;
  return a.compareTo(b);
}

// ─── Find ────────────────────────────────────────────────────────────────

/// Quick filters under the search box.
enum ActivityFilter { all, pk, rt, problems, drafts }

String _alnum(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

/// Whether [g] answers a search. Order IDs and AWBs are compared without
/// hyphens, spaces or case, so `4071234567` finds `407-1234567-1234567`; any
/// other word (a QC reason, an error text) is looked up in the raw lines.
bool activityGroupMatches(ActivityGroup g, String query) {
  final q = query.trim();
  if (q.isEmpty) return true;
  final digits = _alnum(q);
  if (digits.isNotEmpty) {
    if (g.orderId != null && _alnum(g.orderId!).contains(digits)) return true;
    for (final e in g.events) {
      if (e.awb != null && _alnum(e.awb!).contains(digits)) return true;
    }
  }
  final lower = q.toLowerCase();
  for (final e in g.events) {
    if (e.raw.toLowerCase().contains(lower)) return true;
    final info = describeActivityEvent(e);
    if (info.label.toLowerCase().contains(lower) || (info.detail?.toLowerCase().contains(lower) ?? false)) {
      return true;
    }
  }
  return false;
}

bool _passes(ActivityGroup g, ActivityFilter f) => switch (f) {
      ActivityFilter.all => true,
      ActivityFilter.pk => g.mode == 'PK',
      ActivityFilter.rt => g.mode == 'RT',
      ActivityFilter.problems => g.outcome == ActivityOutcome.problem || g.issueCount > 0,
      ActivityFilter.drafts => g.outcome == ActivityOutcome.draft || g.outcome == ActivityOutcome.incomplete,
    };

/// The days with only the groups that pass [filter] and answer [query]; days
/// left empty are dropped. The app-level group shows for the "all" filter, and
/// for "problems" when something in it failed (a camera that would not start).
List<ActivityDayModel> filterActivityDays(
  List<ActivityDayModel> days, {
  String query = '',
  ActivityFilter filter = ActivityFilter.all,
}) {
  if (query.trim().isEmpty && filter == ActivityFilter.all) return days;
  final out = <ActivityDayModel>[];
  for (final d in days) {
    final groups = [for (final g in d.groups) if (_passes(g, filter) && activityGroupMatches(g, query)) g];
    final app = d.system;
    final sys = app != null &&
            (filter == ActivityFilter.all || (filter == ActivityFilter.problems && app.issueCount > 0)) &&
            activityGroupMatches(app, query)
        ? app
        : null;
    if (groups.isEmpty && sys == null) continue;
    out.add(ActivityDayModel(d.day, groups, sys));
  }
  return out;
}

/// [lines] of one raw day that contain [query] (case-insensitive; also the
/// hyphen-free form of an Order ID / AWB), for the raw view.
List<String> filterRawLines(List<String> lines, String query) {
  final q = query.trim();
  if (q.isEmpty) return lines;
  final lower = q.toLowerCase();
  final digits = _alnum(q);
  return [
    for (final l in lines)
      if (l.toLowerCase().contains(lower) || (digits.length >= 4 && _alnum(l).contains(digits))) l,
  ];
}
