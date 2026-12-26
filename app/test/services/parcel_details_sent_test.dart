import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/config/app_config.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/analytics_service.dart';
import 'package:repairfully_camera/services/draft_save_service.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/services/parcel_backfill.dart';
import 'package:repairfully_camera/utils/safe_file.dart';

import '../support/fake_platforms.dart';

/// Samvaad answers Amazon's claims from the tracker in the cloud. Everything
/// that is on record about a parcel has to arrive there.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const id = '402-1234567-1234567';
  const awb = '420615738294';
  const note = 'Hamara OLED tha, LCD wapas aaya | "FPC" kata hua';
  final shotAt = DateTime(2026, 12, 21, 18, 53, 2);
  late FakePhone phone;
  late LocalStorageService storage;

  setUp(() {
    phone = FakePhone.install()..connectTracker();
    storage = LocalStorageService();
    ActivityLogService.resetForTest();
  });
  tearDown(() {
    AppConfig.isDemo = false;
    ActivityLogService.resetForTest();
  });

  File put(String path, List<int> bytes) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  /// Entries are sent without waiting for them.
  Future<void> arrived() => pumpEventQueue(times: 200);

  Future<SavedParcel> save({
    CaptureMode mode = CaptureMode.rt,
    String order = id,
    String? remarks = note,
    QCVerdict? verdict = QCVerdict.different,
    List<int>? video,
  }) async {
    String draft(String name, List<int> bytes) => put('${phone.drafts.path}/$name', bytes).path;
    final saved = await DraftSaveService.saveParcel(
      orderId: order,
      awb: awb,
      mode: mode,
      videoPath: draft(FileNamingService.draftVideoName(mode, shotAt, 'sabcdefgh1'), video ?? sampleVideo(60000, seconds: 48)),
      photos: {
        for (final side in [PhotoSide.front, PhotoSide.back])
          side: draft(FileNamingService.draftPhotoName(mode, side, shotAt, 'sabcdefgh1'), sampleJpeg(1)),
      },
      verdict: verdict,
      subReasons: const [QCSubReason.counterfeitItem],
      remarks: remarks,
      sessionStartedAt: shotAt,
      videoStartedAt: shotAt,
      videoStoppedAt: shotAt.add(const Duration(seconds: 48)),
      videoDurationSeconds: 48,
      storage: storage,
    );
    await arrived();
    return saved;
  }

  Map<String, Object?> detailsOf(Map<String, Object?> entry) => entry['details']! as Map<String, Object?>;

  group('every save', () {
    test('sends all that is on record, with files by name', () async {
      await save();
      final entry = phone.trackedAs('meta_written').single;
      expect((entry['order_id'], entry['awb'], entry['mode'], entry['qc']), (id, awb, 'rt', 'different'));

      final d = detailsOf(entry);
      expect(d['remarks'], note);
      expect(d['qc_reason_label'], 'Different item received');
      expect(d['qc_sub_reason_labels'], ['Fake/ replica/ counterfeit item received']);
      expect(d['session_started_at'], shotAt.toIso8601String());
      expect(d['video'], containsPair('duration_seconds', 48));
      expect(d['video'], containsPair('file', '${id}_RT.mp4'));
      final photos = (d['photos']! as Map)['rt'] as Map;
      expect(photos.keys, ['front', 'back']);
      expect(photos['front'], {'captured_at': shotAt.toIso8601String(), 'file': '${id}_RT_front.jpg'});
      expect(d['files'], [
        {'name': '${id}_RT.mp4', 'bytes': 60000},
        {'name': '${id}_RT_back.jpg', 'bytes': greaterThan(0)},
        {'name': '${id}_RT_front.jpg', 'bytes': greaterThan(0)},
      ]);

      // Nothing of meta.json is left out.
      final onPhone = jsonDecode(File('${phone.orders.path}/$id-RT/${id}_meta.json').readAsStringSync()) as Map;
      expect(d.keys, containsAll(onPhone.keys));
    });

    test('packing too: it proves what was sent', () async {
      await save(mode: CaptureMode.pk, verdict: null, remarks: null);
      final entry = phone.trackedAs('meta_written').single;
      expect(entry['mode'], 'pk');
      expect(detailsOf(entry)['video'], containsPair('duration_seconds', 48));
      expect(detailsOf(entry), isNot(contains('remarks')));
    });

    test('a video that does not play is named as such', () async {
      await save(video: sampleVideo(60000, cutOff: true));
      expect((detailsOf(phone.trackedAs('meta_written').single)['files']! as List).first, containsPair('plays', false));
    });

    test('details that cannot be written on the phone are at least there', () async {
      Directory('${phone.orders.path}/$id-RT/${id}_meta.json').createSync(recursive: true);
      expect((await save()).detailsSaved, isFalse);
      expect(detailsOf(phone.trackedAs('meta_failed').single)['remarks'], note);
    });

    test('the activity log on the phone stays as it was', () async {
      await save();
      final log = await ActivityLogService.readDay(DateTime.now());
      expect(log, contains('event=meta_written'));
      expect(log, isNot(contains('OLED')));
    });
  });

  test('an edit sends the new remarks and the Order ID it had before', () async {
    await save();
    phone.tracked.clear();
    const right = '402-7654321-7654321';
    await storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: right, awb: awb, remarks: 'LCD, not OLED');
    await arrived();
    final entry = phone.trackedAs('meta_written').single;
    expect((entry['order_id'], detailsOf(entry)['remarks'], detailsOf(entry)['storage_key']), (right, 'LCD, not OLED', '$right-RT'));
    expect(phone.trackedAs('order_metadata_updated').single['extra'], containsPair('previousId', id));
  });

  test('the demo app keeps the details to itself', () async {
    AppConfig.isDemo = true;
    await save();
    expect(phone.trackedAs('meta_written').single, isNot(contains('details')));
    expect(await ParcelBackfill.sendNext(), isFalse);
    expect(phone.trackedAs('parcel_record'), isEmpty);
  });

  test('what the office PC wrote into the details never costs the entry', () async {
    await AnalyticsService.record(event: 'e', details: {
      'account': {'name': 'Second store', '': 'blank name', '__id__': 'reserved name'},
      'rows': [
        [1, 2],
        {'ok': true},
      ],
      'when': shotAt,
      'none': null,
      'long': 'x' * 9000,
    });
    final d = detailsOf(phone.tracked.single);
    expect(d['account'], {'name': 'Second store'});
    expect(d['rows'], [
      '[1, 2]',
      {'ok': true},
    ]);
    expect((d['when'], d['none']), ('$shotAt', null));
    expect((d['long']! as String).length, 5000);
  });

  group('parcels from before', () {
    /// As an app that is started anew.
    Future<bool> next() async {
      final more = await ParcelBackfill.sendNext();
      await arrived();
      return more;
    }

    void order(String key, [Map<String, Object?>? meta, String? metaName]) {
      final bare = FileNamingService.bareOrderIdFromFolder(key);
      put('${phone.orders.path}/$key/$bare.mp4', sampleVideo(60000));
      if (meta != null) put('${phone.orders.path}/$key/${metaName ?? '${bare}_meta.json'}', utf8.encode(jsonEncode(meta)));
    }

    List<Object?> ids() => [for (final e in phone.trackedAs('parcel_record')) e['order_id']];

    test('go out once, with everything on record about them', () async {
      order('402-1111111-1111111-PK', {'awb': awb, 'session_started_at': '2026-11-02T10:00:00.000'});
      order('402-2222222-2222222-RT', {
        'awb': awb,
        'verdict': 'damaged',
        'qc_sub_reasons': ['heavilyUsed', 'minorDamage'],
        'remarks': note,
        'video': {'file': '/an/older/folder/402-2222222-2222222_RT.mp4', 'duration_seconds': 30},
      });
      // The office PC corrected the folder's name; a folder without details.
      order('402-3333333-3333333-RT', {'remarks': 'renamed'}, 'WRONG_meta.json');
      order('402-4444444-4444444-RT');
      Directory('${phone.orders.path}/Something else').createSync();

      expect(await next(), isFalse);
      expect(ids(), ['402-1111111-1111111', '402-2222222-2222222', '402-3333333-3333333', '402-4444444-4444444']);
      final [pk, rt, renamed, bare] = phone.trackedAs('parcel_record');
      expect((pk['mode'], pk['awb'], detailsOf(pk)['session_started_at']), ('pk', awb, '2026-11-02T10:00:00.000'));
      expect((rt['qc'], rt['qc_sub'], detailsOf(rt)['remarks']), ('damaged', 'heavilyUsed+minorDamage', note));
      expect(detailsOf(rt)['video'], {'file': '402-2222222-2222222_RT.mp4', 'duration_seconds': 30});
      expect(detailsOf(renamed)['remarks'], 'renamed');
      expect((detailsOf(bare)['files']! as List).single, {'name': '402-4444444-4444444.mp4', 'bytes': 60000});

      phone.tracked.clear();
      expect(await next(), isFalse);
      expect(phone.tracked, isEmpty, reason: 'only once');
    });

    test('go out in portions, each parcel once', () async {
      for (var n = 0; n < ParcelBackfill.batchSize + 3; n++) {
        order('402-${'$n'.padLeft(7, '0')}-1234567-RT', {'remarks': '$n'});
      }
      expect(await next(), isTrue);
      expect(ids(), hasLength(ParcelBackfill.batchSize));
      expect(await next(), isFalse);
      expect(ids().toSet(), hasLength(ParcelBackfill.batchSize + 3));
      expect(ids(), hasLength(ParcelBackfill.batchSize + 3));
    });

    test('without a network they wait, and are not taken for sent', () async {
      order('$id-RT', {'remarks': note});
      final network = Completer<void>();
      phone.connectTracker(() => network.future);
      var done = false;
      unawaited(ParcelBackfill.sendNext().then((_) => done = true));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect((done, phone.tracked.length), (false, 0));

      // Closed and started again, now with a network.
      phone.connectTracker();
      expect(await next(), isFalse);
      expect(ids(), [id]);
    });

    test('a server that refuses them is asked again at the next start', () async {
      order('$id-RT', {'remarks': note});
      phone.connectTracker(() => Future.error('refused'));
      expect(await next(), isFalse);
      phone.connectTracker();
      await next();
      expect(ids(), [id]);
    });

    test('an empty folder is not taken for all sent', () async {
      expect(await next(), isFalse);
      order('$id-RT', {'remarks': note});
      await next();
      expect(ids(), [id]);
      expect(baseName('${phone.orders.path}/$id-RT'), '$id-RT');
    });
  });
}
