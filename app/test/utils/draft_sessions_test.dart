import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/utils/draft_sessions.dart';

/// Sir, 2026-12-02: several drafts made minutes apart showed as ONE card; the
/// others only appeared after the visible one was deleted or completed.
void main() {
  final base = DateTime(2026, 12, 2, 10);

  Map<String, dynamic> file(String name, int minutes, {bool video = false, int size = 1000, int seconds = 0}) => {
        'path': '/drafts/$name',
        'fileName': name,
        'sizeBytes': size,
        'modifiedAt': base.add(Duration(minutes: minutes, seconds: seconds)).toIso8601String(),
        'kind': video ? 'video' : 'photo',
      };

  List<Map<String, dynamic>> sessionsOf(List<Map<String, dynamic>> files) => groupDraftSessions(files);

  test('three videos a few minutes apart are THREE sessions, none hidden', () {
    final s = sessionsOf([
      file('PK_DRAFT_a.mp4', 0, video: true),
      file('PK_DRAFT_b.mp4', 3, video: true),
      file('PK_DRAFT_c.mp4', 6, video: true),
    ]);
    expect(s, hasLength(3));
    expect([for (final x in s) x['videoPath']], ['/drafts/PK_DRAFT_c.mp4', '/drafts/PK_DRAFT_b.mp4', '/drafts/PK_DRAFT_a.mp4'],
        reason: 'newest first, every video reachable');
    for (final x in s) {
      expect(x['draftPaths'] as List, hasLength(1));
    }
  });

  test('deleting or completing the visible one leaves the rest exactly as they were', () {
    final all = [
      file('PK_DRAFT_a.mp4', 0, video: true),
      file('PK_DRAFT_b.mp4', 3, video: true),
    ];
    final before = sessionsOf(all);
    final after = sessionsOf([all.first]); // b deleted / promoted
    expect(before, hasLength(2));
    expect(after, hasLength(1));
    expect(after.single['videoPath'], '/drafts/PK_DRAFT_a.mp4');
    expect(after.single['sessionId'], before.last['sessionId'], reason: 'the other card keeps its id');
  });

  test('PK photos are taken BEFORE the video: they join the next video', () {
    final s = sessionsOf([
      file('PK_DRAFT_front_1.jpg', 0),
      file('PK_DRAFT_back_1.jpg', 0, seconds: 20),
      file('PK_DRAFT_one.mp4', 2, video: true), // video saved 2 min after its photos
      file('PK_DRAFT_front_2.jpg', 3),
      file('PK_DRAFT_back_2.jpg', 3, seconds: 20),
      file('PK_DRAFT_two.mp4', 5, video: true),
    ]);
    expect(s, hasLength(2));
    final two = s.first;
    final one = s.last;
    expect(two['videoPath'], '/drafts/PK_DRAFT_two.mp4');
    expect(two['photoPaths'], ['/drafts/PK_DRAFT_front_2.jpg', '/drafts/PK_DRAFT_back_2.jpg']);
    expect(one['videoPath'], '/drafts/PK_DRAFT_one.mp4');
    expect(one['photoPaths'], ['/drafts/PK_DRAFT_front_1.jpg', '/drafts/PK_DRAFT_back_1.jpg']);
  });

  test('RT photos are taken AFTER the video: they join the video before them', () {
    final s = sessionsOf([
      file('RT_DRAFT_one.mp4', 0, video: true),
      file('RT_DRAFT_contents_1.jpg', 1),
      file('RT_DRAFT_front_1.jpg', 1, seconds: 20),
      file('RT_DRAFT_two.mp4', 3, video: true),
      file('RT_DRAFT_contents_2.jpg', 4),
    ]);
    expect(s, hasLength(2));
    expect(s.last['videoPath'], '/drafts/RT_DRAFT_one.mp4');
    expect(s.last['photoPaths'] as List, hasLength(2));
    expect(s.first['videoPath'], '/drafts/RT_DRAFT_two.mp4');
    expect(s.first['photoPaths'], ['/drafts/RT_DRAFT_contents_2.jpg']);
  });

  test('PK and RT never mix, even at the same minute', () {
    final s = sessionsOf([
      file('PK_DRAFT_a.mp4', 0, video: true),
      file('RT_DRAFT_b.mp4', 0, video: true),
      file('RT_DRAFT_front.jpg', 1),
    ]);
    expect(s, hasLength(2));
    final rt = s.firstWhere((x) => x['mode'] == 'RT');
    expect(rt['photoPaths'], ['/drafts/RT_DRAFT_front.jpg']);
    expect(s.firstWhere((x) => x['mode'] == 'PK')['photoPaths'], isEmpty);
  });

  test('a photo with no video within 10 minutes is a photo-only session; a burst stays one', () {
    final s = sessionsOf([
      file('PK_DRAFT_front_x.jpg', 0),
      file('PK_DRAFT_back_x.jpg', 1),
      file('PK_DRAFT_front_y.jpg', 60),
    ]);
    expect(s, hasLength(2));
    expect(s.last['videoPath'], isNull);
    expect(s.last['photoPaths'] as List, hasLength(2));
    expect(s.first['photoPaths'] as List, hasLength(1));
  });

  test('two videos saved at the very same instant still get their own ids', () {
    final s = sessionsOf([
      file('PK_DRAFT_a.mp4', 0, video: true),
      file('PK_DRAFT_b.mp4', 0, video: true),
    ]);
    expect(s, hasLength(2));
    expect({for (final x in s) x['sessionId']}, hasLength(2));
  });

  test('sizes add up, recovered is flagged, modifiedAt is the newest file', () {
    final s = sessionsOf([
      file('RECOVERED_2026-12-02_10-00-00_ab12.mp4', 0, video: true, size: 5000),
    ]);
    final x = s.single;
    expect(x['hasRecovered'], isTrue);
    expect(x['mode'], 'UNKNOWN');
    expect(x['sizeBytes'], 5000);
    expect(x['modifiedAt'], base.toIso8601String());
  });

  test('nothing in, nothing out; every file ends up in exactly one session', () {
    expect(sessionsOf(const []), isEmpty);
    final all = [
      file('PK_DRAFT_f.jpg', 0),
      file('PK_DRAFT_a.mp4', 1, video: true),
      file('RT_DRAFT_b.mp4', 2, video: true),
      file('RT_DRAFT_c.jpg', 3),
      file('PK_DRAFT_lonely.jpg', 90),
    ];
    final paths = [for (final s in sessionsOf(all)) ...(s['draftPaths'] as List)];
    expect(paths..sort(), [for (final f in all) f['path']]..sort());
  });
}
