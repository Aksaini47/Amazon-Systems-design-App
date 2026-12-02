import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/capture_session.dart';
import 'analytics_service.dart';

/// Plain-text, day-wise activity log for shipments and capture events, plus
/// a fire-and-forget mirror of every event into Firestore via
/// [AnalyticsService] — this is the single choke point both sinks share, so
/// every existing and future call site gets cloud visibility for free.
/// Files live under `{appDocuments}/RepairFully/logs/activity_YYYY-MM-DD.txt`.
class ActivityLogService {
  ActivityLogService._();

  static const _logDirName = 'RepairFully/logs';
  static const retentionDays = 60;

  static String? _sessionId;

  /// One id per app run (cold start to kill), written on every log line as
  /// `session=` and mirrored to Firestore as `session_id`, so a phone's
  /// events - in the file, in the Firebase console, or in the office-PC viewer
  /// - can be told apart run by run. Shape: `yyMMdd-HHmm-xxx` (start time +
  /// 3 random letters/digits), e.g. `261202-1807-k3f`.
  static String get sessionId => _sessionId ??= newSessionId(DateTime.now());

  /// Builds a session id for a run that started at [start].
  @visibleForTesting
  static String newSessionId(DateTime start, [Random? random]) {
    String two(int v) => v.toString().padLeft(2, '0');
    const chars = 'abcdefghijkmnpqrstuvwxyz23456789'; // no look-alikes (l, o, 0, 1)
    final r = random ?? Random();
    final tail = List.generate(3, (_) => chars[r.nextInt(chars.length)]).join();
    return '${two(start.year % 100)}${two(start.month)}${two(start.day)}-'
        '${two(start.hour)}${two(start.minute)}-$tail';
  }

  /// Forget the run's id (tests only).
  @visibleForTesting
  static void resetSessionForTest() => _sessionId = null;

  static Future<Directory> _logsDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/$_logDirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static String _dayKey(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static String _fileNameFor(DateTime dt) => 'activity_${_dayKey(dt)}.txt';

  /// One activity line (no trailing newline), e.g.
  /// `2026-10-24 11:02:09 | RT | order=402-… | awb=… | event=qc_verdict |
  /// qc=damaged | qc_sub=heavilyDamaged`.
  ///
  /// [qc] is the main QC reason and [qcSub] its sub-reason, written as two
  /// neighbouring `key=value` fields so a line always names both together.
  /// Callers get [qcSub] from [QCVerdict.logSubReasons].
  @visibleForTesting
  static String formatLine({
    required DateTime now,
    required String event,
    CaptureMode? mode,
    String? orderId,
    String? awb,
    String? qc,
    String? qcSub,
    Map<String, String>? extra,
    String? session,
  }) {
    final ts = '${_dayKey(now)} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';

    final parts = <String>[
      ts,
      if (mode != null) mode.name.toUpperCase(),
      if (orderId != null && orderId.isNotEmpty) 'order=$orderId',
      if (awb != null && awb.isNotEmpty) 'awb=$awb',
      'event=$event',
      if (qc != null && qc.isNotEmpty) 'qc=$qc',
      if (qcSub != null && qcSub.isNotEmpty) 'qc_sub=$qcSub',
      if (extra != null)
        ...extra.entries
            .where((e) => e.value.isNotEmpty)
            .map((e) => '${e.key}=${e.value}'),
      if (session != null && session.isNotEmpty) 'session=$session',
    ];
    return parts.join(' | ');
  }

  /// Append one activity line. Fire-and-forget — never throws to callers.
  static Future<void> log({
    required String event,
    CaptureMode? mode,
    String? orderId,
    String? awb,
    String? qc,
    String? qcSub,
    Map<String, String>? extra,
  }) async {
    // Cloud mirror — independent of the local-file write below, so a
    // Firestore hiccup (no network, etc.) never blocks or corrupts the
    // on-device log, and vice versa.
    unawaited(AnalyticsService.record(
      event: event,
      mode: mode?.name,
      orderId: orderId,
      awb: awb,
      qc: qc,
      qcSub: qcSub,
      extra: extra,
      sessionId: sessionId,
    ));

    try {
      final now = DateTime.now();
      final line = '${formatLine(
        now: now,
        event: event,
        mode: mode,
        orderId: orderId,
        awb: awb,
        qc: qc,
        qcSub: qcSub,
        extra: extra,
        session: sessionId,
      )}\n';
      final dir = await _logsDir();
      final file = File('${dir.path}/${_fileNameFor(now)}');
      await file.writeAsString(line, mode: FileMode.append, flush: true);

      // Best-effort prune — ignore failures.
      // ignore: unawaited_futures
      _pruneOlderThan(retentionDays);
    } catch (e, st) {
      debugPrint('ActivityLogService: write failed: $e\n$st');
    }
  }

  static Future<void> _pruneOlderThan(int days) async {
    try {
      final dir = await _logsDir();
      final cutoff = DateTime.now().subtract(Duration(days: days));
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        final match = RegExp(r'^activity_(\d{4}-\d{2}-\d{2})\.txt$').firstMatch(name);
        if (match == null) continue;
        final parts = match.group(1)!.split('-');
        final fileDate = DateTime(
          int.parse(parts[0]),
          int.parse(parts[1]),
          int.parse(parts[2]),
        );
        if (fileDate.isBefore(cutoff)) {
          await entity.delete();
        }
      }
    } catch (e) {
      debugPrint('ActivityLogService: prune failed: $e');
    }
  }

  /// Distinct log days (newest first), up to [lastN].
  static Future<List<DateTime>> listLogDays({int lastN = retentionDays}) async {
    try {
      final dir = await _logsDir();
      final days = <DateTime>[];
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        final match = RegExp(r'^activity_(\d{4}-\d{2}-\d{2})\.txt$').firstMatch(name);
        if (match == null) continue;
        final parts = match.group(1)!.split('-');
        days.add(DateTime(
          int.parse(parts[0]),
          int.parse(parts[1]),
          int.parse(parts[2]),
        ));
      }
      days.sort((a, b) => b.compareTo(a));
      if (days.length > lastN) {
        return days.sublist(0, lastN);
      }
      return days;
    } catch (e) {
      debugPrint('ActivityLogService: listLogDays failed: $e');
      return [];
    }
  }

  static Future<String> readDay(DateTime day) async {
    try {
      final dir = await _logsDir();
      final file = File('${dir.path}/${_fileNameFor(day)}');
      if (!await file.exists()) return '';
      // await: a read that fails (file pruned mid-read) must land in the catch
      // below and give '', not escape to the caller as an unhandled error.
      return await file.readAsString();
    } catch (e) {
      debugPrint('ActivityLogService: readDay failed: $e');
      return '';
    }
  }

  /// Merged text for the last [days] calendar days (newest day first).
  static Future<String> readLastDays(int days) async {
    final listed = await listLogDays(lastN: days);
    if (listed.isEmpty) {
      return 'No activity logged yet.\n';
    }

    final buffer = StringBuffer();
    for (final day in listed) {
      final content = await readDay(day);
      if (content.trim().isEmpty) continue;
      buffer.writeln('=== ${_dayKey(day)} ===');
      buffer.write(content.endsWith('\n') ? content : '$content\n');
      buffer.writeln();
    }
    return buffer.toString();
  }

  /// The whole log (every kept day, oldest first) as one text, for the
  /// "Export" button - the file the office-PC viewer opens. Same lines as on
  /// the phone, each day under an `=== YYYY-MM-DD ===` heading.
  static Future<String> exportAllText() async {
    final listed = await listLogDays();
    final buffer = StringBuffer();
    for (final day in listed.reversed) {
      final content = await readDay(day);
      if (content.trim().isEmpty) continue;
      buffer.writeln('=== ${_dayKey(day)} ===');
      buffer.write(content.endsWith('\n') ? content : '$content\n');
      buffer.writeln();
    }
    return buffer.toString();
  }

  /// `rf_activity_log_YYYY-MM-DD.txt` (the day of the export).
  static String exportFileName([DateTime? now]) => 'rf_activity_log_${_dayKey(now ?? DateTime.now())}.txt';

  static Future<String> logsDirectoryPath() async {
    final dir = await _logsDir();
    return dir.path;
  }
}
