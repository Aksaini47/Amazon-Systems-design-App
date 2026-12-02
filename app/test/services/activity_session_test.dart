import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/utils/activity_log_model.dart';

/// Sir, 2026-12-02: "session id wala viewer" - every app run gets an id that is
/// written on each log line and mirrored to Firestore.
void main() {
  group('session id', () {
    test('shape is yyMMdd-HHmm-xxx, no look-alike characters', () {
      final id = ActivityLogService.newSessionId(DateTime(2026, 12, 2, 7, 5), Random(1));
      expect(id, matches(RegExp(r'^261202-0705-[a-km-npqrstuvwxyz2-9]{3}$')));
    });

    test('one id per app run, stable across calls', () {
      ActivityLogService.resetSessionForTest();
      final a = ActivityLogService.sessionId;
      expect(ActivityLogService.sessionId, a);
      ActivityLogService.resetSessionForTest();
      expect(ActivityLogService.sessionId, isNotEmpty);
    });

    test('the line carries session= last, and the parser reads it back', () {
      final line = ActivityLogService.formatLine(
        now: DateTime(2026, 12, 2, 10, 0, 1),
        event: 'video_start',
        extra: const {'ctx': 'open'},
        session: '261202-1000-k3f',
      );
      expect(line, endsWith(' | session=261202-1000-k3f'));
      final e = parseActivityLine(line);
      expect(e.session, '261202-1000-k3f');
      expect(e.extra.containsKey('session'), isFalse, reason: 'not an "other field"');
      expect(e.event, 'video_start');
    });

    test('a line without session (written before this patch) still parses', () {
      final e = parseActivityLine('2026-12-01 10:00:01 | RT | event=video_start');
      expect(e.session, isNull);
    });

    test('formatLine without a session is unchanged', () {
      final line = ActivityLogService.formatLine(now: DateTime(2026, 12, 2, 10), event: 'app_open');
      expect(line, '2026-12-02 10:00:00 | event=app_open');
    });

    test('a group names the app run of its lines', () {
      final m = groupActivityDay(DateTime(2026, 12, 2), const [
        '2026-12-02 10:00:05 | RT | event=video_start | session=261202-1000-k3f',
        '2026-12-02 10:01:00 | RT | order=402-1234567-7654321 | awb=123456789012 | event=shipment_saved | session=261202-1000-k3f',
      ]);
      expect(m.groups.single.session, '261202-1000-k3f');
    });

    test('the export file name carries the day', () {
      expect(ActivityLogService.exportFileName(DateTime(2026, 12, 2)), 'rf_activity_log_2026-12-02.txt');
    });
  });
}
