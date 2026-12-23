import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/utils/activity_log_model.dart';

/// The activity log in plain words, grouped per order (Sir, 2026-11-27:
/// "ek particular order ko exact dhoondhna mushkil, language technical").
void main() {
  // One RT recording session as the app writes it: the Order ID only turns up
  // when the label is scanned at the end.
  const rtSession = [
    '2026-11-09 10:00:01 | RT | event=camera_ready | ctx=open | init_ms=420',
    '2026-11-09 10:00:05 | RT | event=video_start',
    '2026-11-09 10:01:17 | RT | event=video_stop | duration_sec=72',
    '2026-11-09 10:01:18 | RT | event=draft_saved | size=15728640 | salvaged=false',
    '2026-11-09 10:01:30 | RT | event=qc_verdict | qc=damaged | qc_sub=heavilyDamaged | qc_label=Item received damaged | qc_sub_label=Product heavily damaged',
    '2026-11-09 10:01:40 | RT | event=photo_saved | qc=damaged | qc_sub=heavilyDamaged | type=contents',
    '2026-11-09 10:01:50 | RT | event=photo_saved | qc=damaged | qc_sub=heavilyDamaged | type=front',
    '2026-11-09 10:02:00 | RT | event=photo_saved | qc=damaged | qc_sub=heavilyDamaged | type=back',
    '2026-11-09 10:02:10 | RT | event=photo_saved | qc=damaged | qc_sub=heavilyDamaged | type=label',
    '2026-11-09 10:02:30 | RT | order=402-1234567-7654321 | awb=123456789012 | event=barcode_saved | qc=damaged | qc_sub=heavilyDamaged | verified=true | auto_source=live',
    '2026-11-09 10:02:31 | RT | order=402-1234567-7654321 | awb=123456789012 | event=meta_written | qc=damaged | qc_sub=heavilyDamaged | folder=/x/y',
    '2026-11-09 10:02:32 | RT | order=402-1234567-7654321 | awb=123456789012 | event=shipment_saved | qc=damaged | qc_sub=heavilyDamaged | path=/x/y/v.mp4',
  ];

  final day = DateTime(2026, 11, 9);

  group('parseActivityLine', () {
    test('reads time, mode, order, awb, event, qc and the other fields', () {
      final e = parseActivityLine(rtSession[9]);
      expect(e.time, DateTime(2026, 11, 9, 10, 2, 30));
      expect(e.mode, 'RT');
      expect(e.orderId, '402-1234567-7654321');
      expect(e.awb, '123456789012');
      expect(e.event, 'barcode_saved');
      expect(e.qc, 'damaged');
      expect(e.qcSub, 'heavilyDamaged');
      expect(e.extra, {'verified': 'true', 'auto_source': 'live'});
      expect(e.raw, rtSession[9], reason: 'the line is kept verbatim');
    });

    test('a value that itself contains " | " is kept whole', () {
      final e = parseActivityLine('2026-11-09 10:00:00 | PK | event=camera_init_failed | error=bad | thing happened | ctx=open');
      expect(e.extra['error'], 'bad | thing happened');
      expect(e.extra['ctx'], 'open');
    });

    test('a line in no known shape becomes a note and never throws', () {
      final e = parseActivityLine('something odd');
      expect(e.event, 'note');
      expect(e.time, isNull);
      expect(e.raw, 'something odd');
      expect(parseActivityLine('').event, 'note');
    });
  });

  group('plain words', () {
    ActivityEventInfo say(String line) => describeActivityEvent(parseActivityLine(line));

    test('durations, sizes and photos read naturally', () {
      expect(say(rtSession[2]).detail, 'length 1 min 12 s');
      expect(say(rtSession[3]).detail, '15.0 MB');
      expect(say(rtSession[5]).label, 'Photo taken - Package contents');
      expect(say(rtSession[1]).label, 'Recording started');
    });

    test('the QC reason is named in words', () {
      final i = say(rtSession[4]);
      expect(i.label, 'QC reason: Damaged');
      expect(i.detail, 'Product heavily damaged');
      expect(activityQcName('damagedDifferent'), 'Damaged + Different');
      expect(activityQcSubName('heavilyDamaged'), 'Heavily damaged');
    });

    test('housekeeping is minor, failures are errors, success is green', () {
      expect(say(rtSession[0]).minor, isTrue);
      expect(say('2026-11-09 10:00:00 | RT | event=photo_failed | type=front | error=disk full').severity, ActivitySeverity.error);
      expect(say(rtSession[11]).severity, ActivitySeverity.success);
    });

    test('auto-save reasons are put in plain language', () {
      expect(say('2026-11-09 10:00:00 | PK | event=auto_save_blocked | reason=awb_missing | source=live').detail,
          'the AWB was not read yet');
      // Everything the label screen can answer (labelAutoSaveBlocker).
      for (final reason in [
        'setting_off', 'order_id_invalid', 'awb_missing', 'awb_needs_review', 'awb_not_12_digits', 'order_id_conflict',
        'duplicate', 'after_rescan', 'remarks_typed', 'field_in_use', 'orders_loading', 'orders_unknown', //
      ]) {
        final detail = say('2026-11-09 10:00:00 | PK | event=auto_save_blocked | reason=$reason').detail;
        expect(detail, isNot(reason.replaceAll('_', ' ')), reason: reason);
      }
    });

    test('an error nobody caught is shown with the place in the code', () {
      final info = say('2026-11-09 10:00:00 | event=app_error | error=Null check operator | at=screens/home_screen.dart:12:3');
      expect(info.severity, ActivitySeverity.error);
      expect(info.detail, 'Null check operator · screens/home_screen.dart:12:3');
      expect(say('2026-11-09 10:00:00 | event=app_error | error=Null check operator').detail, 'Null check operator');
    });

    test('an unknown event is made readable, not dropped', () {
      expect(say('2026-11-09 10:00:00 | PK | event=some_new_event').label, 'Some new event');
    });
  });

  group('groupActivityDay', () {
    test('one recording session becomes ONE order: the early lines join it when the Order ID turns up', () {
      final m = groupActivityDay(day, rtSession);
      expect(m.groups, hasLength(1));
      final g = m.groups.single;
      expect(g.orderId, '402-1234567-7654321');
      expect(g.mode, 'RT');
      expect(g.events, hasLength(rtSession.length), reason: 'nothing lost');
      expect([for (final e in g.events) e.raw], rtSession, reason: 'verbatim, in order');
      expect(g.outcome, ActivityOutcome.saved);
      expect(g.awb, '123456789012');
      expect(g.qc, 'damaged');
      expect(g.photoCount, 4);
      expect(g.videoLength, '1 min 12 s');
      expect(g.issueCount, 0);
      expect(m.system, isNull);
    });

    test('the timeline hides housekeeping until asked for', () {
      final g = groupActivityDay(day, rtSession).groups.single;
      expect(g.majorEvents.length, lessThan(g.events.length));
      expect(g.majorEvents.any((e) => e.event == 'camera_ready'), isFalse);
      expect(g.majorEvents.any((e) => e.event == 'shipment_saved'), isTrue);
    });

    test('two orders in a row stay two orders', () {
      final second = [
        '2026-11-09 11:00:05 | PK | event=video_start',
        '2026-11-09 11:00:50 | PK | event=video_stop | duration_sec=45',
        '2026-11-09 11:01:10 | PK | order=403-1111111-2222222 | awb=EK123456789IN | event=barcode_saved | auto_source=manual',
        '2026-11-09 11:01:12 | PK | order=403-1111111-2222222 | awb=EK123456789IN | event=shipment_saved',
      ];
      final m = groupActivityDay(day, [...rtSession, ...second]);
      expect(m.groups, hasLength(2));
      expect(m.groups.first.orderId, '403-1111111-2222222', reason: 'newest first');
      expect(m.groups.first.mode, 'PK');
      expect(m.groups.last.orderId, '402-1234567-7654321');
      expect(m.groups.first.events, hasLength(second.length));
      expect(m.groups.last.events, hasLength(rtSession.length));
    });

    test('a recording left in Drafts is a draft with no Order ID', () {
      final m = groupActivityDay(day, [
        '2026-11-09 12:00:05 | PK | event=video_start',
        '2026-11-09 12:00:40 | PK | event=video_stop | duration_sec=35',
        '2026-11-09 12:00:41 | PK | event=draft_saved | size=1048576 | salvaged=false',
        '2026-11-09 12:00:50 | PK | event=draft_retained',
      ]);
      final g = m.groups.single;
      expect(g.orderId, isNull);
      expect(g.outcome, ActivityOutcome.draft);
    });

    test('a failed save is a problem', () {
      final g = groupActivityDay(day, [
        '2026-11-09 12:00:05 | PK | event=video_start',
        '2026-11-09 12:01:00 | PK | order=403-1111111-2222222 | event=barcode_saved',
        '2026-11-09 12:01:02 | PK | order=403-1111111-2222222 | event=shipment_save_failed | error=Video recording was empty',
      ]).groups.single;
      expect(g.outcome, ActivityOutcome.problem);
      expect(g.issueCount, 1);
    });

    test('app-level lines and camera-only sessions go to the day\'s app group, not a card', () {
      final m = groupActivityDay(day, [
        '2026-11-09 09:00:00 | event=app_open | is_demo=false',
        '2026-11-09 09:00:10 | PK | event=camera_ready | init_ms=300',
        '2026-11-09 09:00:20 | event=orphan_sweep | recovered=1',
      ]);
      expect(m.groups, isEmpty);
      expect(m.system!.events, hasLength(3));
      expect(m.eventCount, 3);
    });

    test('editing an old order never swallows a recording that is still open', () {
      final m = groupActivityDay(day, [
        '2026-11-09 09:00:05 | PK | event=video_start',
        '2026-11-09 09:05:00 | PK | order=403-9999999-8888888 | event=order_metadata_updated | previousId=403-9999999-8888887',
      ]);
      expect(m.groups, hasLength(2));
      final edited = m.groups.firstWhere((g) => g.orderId != null);
      expect(edited.events, hasLength(1));
      expect(edited.outcome, ActivityOutcome.edited);
      expect(m.groups.firstWhere((g) => g.orderId == null).events.single.event, 'video_start');
    });

    test('an empty day has no groups', () {
      final m = groupActivityDay(day, const []);
      expect(m.groups, isEmpty);
      expect(m.system, isNull);
    });

    test('day counts add up', () {
      final m = groupActivityDay(day, [
        ...rtSession,
        '2026-11-09 12:00:05 | PK | event=video_start',
        '2026-11-09 12:00:41 | PK | event=draft_saved | size=1 | salvaged=false',
      ]);
      expect(m.orderCount, 1, reason: 'the take without an Order ID is not a parcel yet');
      expect(m.count(ActivityOutcome.saved), 1);
      expect(m.count(ActivityOutcome.draft), 1);
      expect(m.problemCount, 0);
    });
  });

  group('find', () {
    final days = [
      groupActivityDay(day, [
        ...rtSession,
        '2026-11-09 11:00:05 | PK | event=video_start',
        '2026-11-09 11:01:10 | PK | order=403-1111111-2222222 | awb=EK123456789IN | event=barcode_saved',
        '2026-11-09 11:01:12 | PK | order=403-1111111-2222222 | awb=EK123456789IN | event=shipment_saved',
      ]),
      groupActivityDay(DateTime(2026, 11, 8), [
        '2026-11-08 09:00:05 | PK | event=video_start',
        '2026-11-08 09:01:10 | PK | order=404-5555555-6666666 | event=barcode_saved',
        '2026-11-08 09:01:12 | PK | order=404-5555555-6666666 | event=shipment_save_failed | error=Video recording was empty',
      ]),
    ];

    List<String?> ids(List<ActivityDayModel> r) => [for (final d in r) for (final g in d.groups) g.orderId];

    test('an Order ID is found with or without hyphens, part of it, any case', () {
      expect(ids(filterActivityDays(days, query: '402-1234567-7654321')), ['402-1234567-7654321']);
      expect(ids(filterActivityDays(days, query: '4021234567')), ['402-1234567-7654321']);
      expect(ids(filterActivityDays(days, query: '7654321')), ['402-1234567-7654321']);
      expect(ids(filterActivityDays(days, query: ' 404 5555555 ')), ['404-5555555-6666666']);
    });

    test('an AWB is found, any case', () {
      expect(ids(filterActivityDays(days, query: 'ek123456789in')), ['403-1111111-2222222']);
      expect(ids(filterActivityDays(days, query: '123456789012')), ['402-1234567-7654321']);
    });

    test('a plain word is looked up in the steps and the raw lines', () {
      expect(ids(filterActivityDays(days, query: 'heavily damaged')), ['402-1234567-7654321']);
      expect(ids(filterActivityDays(days, query: 'recording was empty')), ['404-5555555-6666666']);
    });

    test('days with no match are dropped; nothing found is an empty list', () {
      expect(filterActivityDays(days, query: '404-5555555').length, 1);
      expect(filterActivityDays(days, query: 'zzzzzz'), isEmpty);
    });

    test('quick filters', () {
      expect(ids(filterActivityDays(days, filter: ActivityFilter.rt)), ['402-1234567-7654321']);
      expect(ids(filterActivityDays(days, filter: ActivityFilter.pk)), ['403-1111111-2222222', '404-5555555-6666666']);
      expect(ids(filterActivityDays(days, filter: ActivityFilter.problems)), ['404-5555555-6666666']);
    });

    test('no query and no filter returns the very same list', () {
      expect(identical(filterActivityDays(days), days), isTrue);
    });

    test('raw lines are filtered the same way', () {
      expect(filterRawLines(rtSession, '4021234567'), hasLength(3));
      expect(filterRawLines(rtSession, 'photo_saved'), hasLength(4));
      expect(filterRawLines(rtSession, ''), rtSession);
    });
  });

  /// One line of 9 Nov. [fields] are the named fields after the mode.
  String at(String time, String event, {String mode = 'PK', String? order, String extra = ''}) =>
      '2026-11-09 $time |${mode.isEmpty ? '' : ' $mode |'}${order == null ? '' : ' order=$order |'} event=$event${extra.isEmpty ? '' : ' | $extra'}';

  const a = '111-1111111-1111111';
  const b = '222-2222222-2222222';
  ActivityDayModel dayOf(List<String> lines) => groupActivityDay(day, lines);
  List<String> names(ActivityGroup g) => [for (final e in g.events) e.event];

  group('one parcel, one card', () {
    test('the reset after the previous parcel does not start the next card', () {
      final m = dayOf([
        at('10:00:00', 'shipment_saved', order: a),
        at('10:00:02', 'capture_reset'),
        at('14:00:00', 'camera_ready'),
        at('16:00:00', 'video_start'),
        at('16:01:00', 'shipment_saved', order: b),
      ]);
      expect(m.groups.first.start, DateTime(2026, 11, 9, 16));
      expect(names(m.system!), ['capture_reset', 'camera_ready']);
    });

    test('camera start-up just before a take belongs to it, an earlier failure does not', () {
      final m = dayOf([
        at('10:00:00', 'camera_init_failed', extra: 'error=busy'),
        at('10:00:30', 'camera_ready'),
        at('10:00:40', 'video_start'),
      ]);
      expect(names(m.groups.single), ['camera_ready', 'video_start']);
      expect(m.system!.problemText, 'Camera could not start');
    });

    test('packing photos taken before the video are on the same card', () {
      final m = dayOf([
        at('10:00:00', 'photo_saved', extra: 'type=front'),
        at('10:00:20', 'photo_saved', extra: 'type=back'),
        at('10:00:40', 'video_start'),
        at('10:01:40', 'shipment_saved', order: a),
      ]);
      expect(m.groups.single.photoCount, 2);
      expect(m.groups.single.orderId, a);
    });

    test('an ID the scanner read but did not save does not name the card', () {
      final m = dayOf([
        at('10:00:00', 'video_start', mode: 'RT'),
        at('10:01:00', 'auto_save_blocked', mode: 'RT', order: a),
        at('10:01:30', 'shipment_saved', mode: 'RT', order: b),
      ]);
      expect(m.groups.single.orderId, b);
      expect(m.orderCount, 1);
    });

    test('a take left open when the app closed gets no Order ID from the next run', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:05:00', 'app_open', mode: ''),
        at('10:06:00', 'barcode_saved', order: a),
      ]);
      expect(m.groups, hasLength(2));
      expect(m.groups.last.orderId, isNull);
      expect(m.groups.last.outcome, ActivityOutcome.incomplete);
    });

    test('a draft finished later is one card with its recording', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:00:40', 'video_stop', extra: 'duration_sec=40'),
        at('10:00:42', 'draft_saved', extra: 'size=9'),
        at('10:00:45', 'draft_retained'),
        at('11:00:00', 'meta_written', order: a),
        at('11:00:01', 'draft_promoted', order: a, extra: 'draft=PK_DRAFT_2026-11-09_10-00-41_ab.mp4'),
      ]);
      expect(m.groups.single.orderId, a);
      expect(m.groups.single.outcome, ActivityOutcome.saved);
      expect(m.groups.single.videoLength, '40 s');
    });

    test('promoting a draft does not claim another recording that is open', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:00:42', 'draft_saved', extra: 'draft=one.mp4'),
        at('10:00:45', 'draft_retained'),
        at('10:30:00', 'video_start'),
        at('10:31:00', 'draft_promoted', order: a, extra: 'draft=one.mp4'),
      ]);
      expect(m.groups, hasLength(2));
      expect(m.groups.firstWhere((g) => g.orderId == null).outcome, ActivityOutcome.incomplete);
      expect(names(m.groups.firstWhere((g) => g.orderId == a)), contains('draft_saved'));
    });

    test('an order given another ID keeps its story under the new one', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:01:00', 'shipment_saved', order: a),
        at('11:00:00', 'meta_written', order: b),
        at('11:00:01', 'order_metadata_updated', order: b, extra: 'previousId=$a'),
      ]);
      expect(m.groups.single.orderId, b);
      expect(m.groups.single.outcome, ActivityOutcome.saved);
      expect(m.orderCount, 1);
    });

    test('an Order ID edit right after a save makes no second card', () {
      // The camera restarts after every save, so its start-up line is waiting
      // when the operator goes to the Gallery and corrects the ID.
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:01:00', 'barcode_saved', order: a),
        at('10:01:02', 'shipment_saved', order: a),
        at('10:01:02', 'capture_reset'),
        at('10:01:03', 'camera_ready'),
        at('10:02:00', 'meta_written', order: b),
        at('10:02:00', 'order_metadata_updated', order: b, extra: 'previousId=$a'),
      ]);
      expect(m.groups.single.orderId, b);
      expect(m.groups.single.outcome, ActivityOutcome.saved);
      expect(names(m.system!), ['capture_reset', 'camera_ready']);
    });

    test('a plain edit stays "edited" and takes no camera lines with it', () {
      final m = dayOf([
        at('10:00:00', 'camera_ready'),
        at('10:00:30', 'meta_written', order: a),
        at('10:00:30', 'order_metadata_updated', order: a, extra: 'previousId=$a'),
      ]);
      expect(m.groups.single.outcome, ActivityOutcome.edited);
      expect(names(m.groups.single), ['meta_written', 'order_metadata_updated']);
      expect(m.orderCount, 0);
    });

    test('a take left mid-recording and finished later is one card', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:00:50', 'video_abandoned', extra: 'kept=true'),
        at('11:00:00', 'barcode_saved', order: a),
        at('11:00:01', 'draft_promoted', order: a, extra: 'draft=PK_DRAFT_2026-11-09_10-00-48_ab.mp4'),
      ]);
      expect(m.groups.single.orderId, a);
      expect(names(m.groups.single), ['video_start', 'video_abandoned', 'barcode_saved', 'draft_promoted']);
    });

    // Back from the capture screen writes no line, so the take still looks open
    // when the Gallery asks for an Order ID.
    List<String> leftThenFinished(String draft) => [
          at('10:00:00', 'video_start', mode: 'RT'),
          at('10:00:40', 'video_stop', mode: 'RT', extra: 'duration_sec=40'),
          at('10:00:42', 'draft_saved', mode: 'RT', extra: 'size=9'),
          at('10:00:50', 'qc_verdict', mode: 'RT', extra: 'qc_label=x'),
          at('10:05:00', 'barcode_saved', mode: 'RT', order: a),
          at('10:05:01', 'meta_written', mode: 'RT', order: a),
          at('10:05:02', 'draft_promoted', mode: 'RT', order: a, extra: 'draft=$draft'),
        ];

    test('finishing an OLDER draft does not give the take just left its Order ID', () {
      final m = dayOf(leftThenFinished('RT_DRAFT_2026-11-08_18-00-00_zz.mp4'));
      final left = m.groups.firstWhere((g) => g.orderId == null);
      expect(names(left), ['video_start', 'video_stop', 'draft_saved', 'qc_verdict']);
      expect(left.outcome, ActivityOutcome.draft);
      final filed = m.groups.firstWhere((g) => g.orderId == a);
      expect(names(filed), ['barcode_saved', 'meta_written', 'draft_promoted']);
      expect(m.groups, hasLength(2));
    });

    test('finishing the take just left keeps it on one card', () {
      final m = dayOf(leftThenFinished('RT_DRAFT_2026-11-09_10-00-41_ab.mp4'));
      expect(m.groups.single.orderId, a);
      expect(m.groups.single.videoLength, '40 s');
    });

    test('the details file written before the save line makes no second card', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:01:00', 'meta_written', order: a),
        at('10:01:01', 'shipment_saved', order: a),
      ]);
      expect(names(m.groups.single), ['video_start', 'meta_written', 'shipment_saved']);
    });
  });

  group('how it ended', () {
    ActivityGroup only(List<String> lines) => dayOf(lines).groups.single;

    test('a saved order whose details file failed stays saved, with the problem in words', () {
      final g = only([
        at('10:00:00', 'barcode_saved', order: a),
        at('10:00:01', 'meta_failed', order: a, extra: 'error=disk full'),
        at('10:00:02', 'shipment_saved', order: a),
      ]);
      expect(g.outcome, ActivityOutcome.saved);
      expect(g.problemText, 'Order details not written');
    });

    test('deleted and saved undo each other: the later one wins', () {
      final saved = at('10:00:00', 'shipment_saved', order: a);
      final gone = at('11:00:00', 'order_deleted', order: a);
      expect(only([saved, gone]).outcome, ActivityOutcome.deleted);
      expect(only([saved, gone, at('12:00:00', 'shipment_saved', order: a)]).outcome, ActivityOutcome.saved);
    });

    test('a deleted draft is marked on its own card, not on the open take', () {
      final m = dayOf([
        at('10:00:00', 'video_start'),
        at('10:00:42', 'draft_saved', extra: 'draft=one.mp4'),
        at('10:00:45', 'draft_retained'),
        at('10:30:00', 'video_start'),
        at('10:31:00', 'draft_deleted', extra: 'draft=one.mp4'),
      ]);
      expect(m.groups.map((g) => g.outcome), [ActivityOutcome.incomplete, ActivityOutcome.deleted]);
    });

    test('a take that was thrown away is app activity, not an order', () {
      final m = dayOf([at('10:00:00', 'video_start'), at('10:00:01', 'video_discarded', extra: 'reason=too_short')]);
      expect(m.groups, isEmpty);
      expect(describeActivityEvent(m.system!.events.last).label, 'Too short - not kept');
    });

    test('leaving mid-recording is a draft, or a problem when the video was lost', () {
      List<String> left(String kept) => [at('10:00:00', 'video_start'), at('10:00:09', 'video_abandoned', extra: 'kept=$kept')];
      expect(only(left('true')).outcome, ActivityOutcome.draft);
      expect(only(left('false')).outcome, ActivityOutcome.problem);
      expect(only(left('false')).problemText, 'Left before saving - video not kept');
    });

    test('a camera that will not record is a problem; several are counted', () {
      expect(only([at('10:00:00', 'record_start_failed')]).outcome, ActivityOutcome.problem);
      final g = only([
        at('10:00:00', 'video_start'),
        at('10:01:00', 'video_stop_timeout'),
        at('10:01:05', 'video_stop_failed'),
      ]);
      expect(g.outcome, ActivityOutcome.problem);
      expect(g.problemText, 'Recording could not be stopped cleanly (+1 more)');
    });

    test('the problems filter shows app problems too, and counts each order once', () {
      final m = dayOf([
        at('09:00:00', 'camera_init_failed'),
        at('10:00:00', 'shipment_saved', order: a),
        at('10:10:00', 'video_start'),
      ]);
      final problems = filterActivityDays([m], filter: ActivityFilter.problems).single;
      expect(problems.groups, isEmpty);
      expect(problems.system, isNotNull);
      expect(m.orderCount, 1);
    });
  });

  test('the newer events read as plain words', () {
    ActivityEventInfo say(String event, [String extra = '']) => describeActivityEvent(parseActivityLine(at('10:00:00', event, extra: extra)));
    const words = {
      'meta_failed': 'Order details not written',
      'camera_plugin_healed': 'Stuck camera was reset',
      'video_start_ok': 'Camera is recording',
      'video_stop_timeout': 'Camera did not stop in time',
      'video_abandoned': 'Left before saving - video kept in Drafts',
      'video_discarded': 'Recording discarded',
      'record_start_failed': 'Recording did not start',
      'recording_interrupted': 'App was left while recording',
      'order_deleted': 'Order deleted',
      'draft_deleted': 'Draft deleted',
      'dnd_restored': 'Do Not Disturb switched back',
    };
    words.forEach((event, label) => expect(say(event).label, label, reason: event));
    expect(say('photo_changed', 'side=back | action=moved to front').detail, 'Product back → Product front');
    expect(say('photo_changed', 'side=front | action=retake').label, 'Retaking photo - Product front');
    expect(say('photo_failed', 'side=front | where=save').label, 'Photo left in Drafts - Product front');
    expect(say('photo_changed', 'side=front | action=retake_undone').label, 'Photo from before kept - Product front');
    expect(say('recording_interrupted', 'seconds=75').detail, '1 min 15 s missing in the video');
    expect(say('video_stop', 'duration_sec=75').severity, ActivitySeverity.info);
    expect(say('video_stop', 'duration_sec=75 | by=camera').label, 'Recording ended by itself');
    expect(say('video_stop', 'duration_sec=75 | by=camera').severity, ActivitySeverity.error);
    expect(say('orphan_sweep', 'recovered=0 | cache_duplicates_dropped=2').severity, ActivitySeverity.info);
    final lost = say('orphan_sweep', 'recovered=2 | failed=1');
    expect(lost.severity, ActivitySeverity.error);
    expect(lost.detail, '1 not copied, 2 recovered');
    expect(say('something_new').label, isNotEmpty);
    final complaint = say('camera_error', 'error=in use by another app');
    expect(complaint.label, 'Camera reported an error');
    expect(complaint.detail, 'in use by another app');
    expect(complaint.severity, ActivitySeverity.warning, reason: 'CameraX gets over most of these by itself');
  });
}
