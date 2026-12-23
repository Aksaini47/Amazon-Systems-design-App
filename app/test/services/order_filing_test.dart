import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/draft_save_service.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/utils/draft_sessions.dart';
import 'package:repairfully_camera/utils/safe_file.dart';

import '../support/fake_platforms.dart';

/// Filing a parcel under its Order ID: nothing recorded may ever be lost,
/// overwritten or attached to the wrong parcel, whatever fails on the way.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const id = '171-4207358-0619420';
  late FakePhone phone;
  late LocalStorageService storage;

  setUp(() {
    LocalStorageService.clearCache();
    phone = FakePhone.install();
    storage = LocalStorageService();
  });

  File put(String path, List<int> bytes) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  File draftVideo(CaptureMode mode, DateTime at, String tag, {int size = 60000}) =>
      put('${phone.drafts.path}/${FileNamingService.draftVideoName(mode, at, tag)}', sampleVideo(size));

  File draftPhoto(CaptureMode mode, PhotoSide side, DateTime at, String tag, {int seed = 1}) =>
      put('${phone.drafts.path}/${FileNamingService.draftPhotoName(mode, side, at, tag)}', sampleJpeg(seed));

  Directory folderOf(String key) => Directory('${phone.orders.path}/$key');
  List<String> namesIn(Directory d) => [for (final e in d.listSync()) baseName(e.path)]..sort();
  Map<String, dynamic> metaOf(Directory d, [String order = id]) =>
      jsonDecode(File('${d.path}/${order}_meta.json').readAsStringSync()) as Map<String, dynamic>;

  final shotAt = DateTime(2026, 12, 1, 14, 5, 10);

  Future<SavedParcel> save(
    File video,
    Map<PhotoSide, String> photos, {
    CaptureMode mode = CaptureMode.rt,
    String order = id,
    String? awb,
    QCVerdict? verdict,
  }) =>
      DraftSaveService.saveParcel(
        orderId: order,
        awb: awb,
        mode: mode,
        videoPath: video.path,
        photos: photos,
        verdict: verdict,
        sessionStartedAt: shotAt,
        storage: storage,
      );

  group('saving a parcel', () {
    test('moves the video and photos out of Drafts and writes the details', () async {
      final v = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1');
      final photos = {
        for (final side in [PhotoSide.contents, PhotoSide.front, PhotoSide.back, PhotoSide.label])
          side: draftPhoto(CaptureMode.rt, side, shotAt.add(const Duration(minutes: 1)), 'sabcdefgh1').path,
      };
      final r = await save(v, photos, awb: '420615738294', verdict: QCVerdict.different);

      expect(r.isComplete, isTrue);
      expect(r.previousTake, isNull);
      expect(r.message, 'Saved $id');
      final dir = folderOf('$id-RT');
      expect(namesIn(dir), [
        '${id}_RT.mp4',
        for (final side in ['back', 'contents', 'front', 'label']) '${id}_RT_$side.jpg',
        '${id}_meta.json',
      ]);
      expect(phone.drafts.listSync(), isEmpty);
      final meta = metaOf(dir);
      expect(meta['awb'], '420615738294');
      expect(meta['verdict'], 'different');
      expect(meta['account'], {'name': 'To be checked/verified'});
      expect(((meta['photos'] as Map)['rt'] as Map)['front'], {
        'captured_at': shotAt.add(const Duration(minutes: 1)).toIso8601String(),
        'file': '${dir.path}/${id}_RT_front.jpg',
      });
    });

    test('the same Order ID again keeps the earlier save, whole, in its own folder', () async {
      final v1 = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1', size: 61000);
      final p1 = draftPhoto(CaptureMode.rt, PhotoSide.front, shotAt, 'sabcdefgh1');
      final firstPhoto = p1.readAsBytesSync();
      await save(v1, {PhotoSide.front: p1.path}, awb: '111111111111');
      // The office PC has filled in the account meanwhile.
      final dir = folderOf('$id-RT');
      final metaFile = File('${dir.path}/${id}_meta.json');
      metaFile.writeAsStringSync(jsonEncode({...metaOf(dir), 'account': {'name': 'Second store'}}));

      final v2 = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh2', size: 62000);
      final r = await save(v2, {}, awb: '222222222222');

      expect(r.previousTake, startsWith('previous_'));
      expect(r.message, contains('earlier save'));
      expect(File('${dir.path}/${id}_RT.mp4').lengthSync(), 62000);
      expect(File('${dir.path}/${id}_RT_front.jpg').existsSync(), isFalse,
          reason: 'the new parcel has no front photo; the old one must not stand in for it');

      final before = Directory('${dir.path}/${r.previousTake}');
      expect(namesIn(before), ['${id}_RT.mp4', '${id}_RT_front.jpg', '${id}_meta.json']);
      expect(File('${before.path}/${id}_RT.mp4').lengthSync(), 61000);
      expect(File('${before.path}/${id}_RT_front.jpg').readAsBytesSync(), firstPhoto);
      expect(metaOf(before)['awb'], '111111111111');
      expect((metaOf(before)['video'] as Map)['file'], '${before.path}/${id}_RT.mp4');

      expect(metaOf(dir)['awb'], '222222222222');
      expect(metaOf(dir)['account'], {'name': 'Second store'}, reason: 'the account holds for both');

      final takes = await storage.previousTakes('$id-RT');
      expect(takes.single['awb'], '111111111111');
      expect(takes.single['videoPath'], isNotNull);
      // A third save: both earlier ones stay.
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh3'), {});
      expect(await storage.previousTakes('$id-RT'), hasLength(2));
    });

    test('photos a claim needs that were never taken are named, next to an earlier save', () async {
      Future<SavedParcel> saveWithFront(String tag) => save(
            draftVideo(CaptureMode.rt, shotAt, tag),
            {PhotoSide.front: draftPhoto(CaptureMode.rt, PhotoSide.front, shotAt, tag).path},
            verdict: QCVerdict.different,
          );
      const without = 'Saved $id, but without: Package contents, Product back, Return label. '
          'Open it in Gallery to add them.';
      final first = await saveWithFront('sabcdefgh1');
      expect(first.isComplete, isFalse);
      expect(first.notTaken, [PhotoSide.contents, PhotoSide.back, PhotoSide.label]);
      expect(first.message, without);
      final second = await saveWithFront('sabcdefgh2');
      expect(second.message, '$without The earlier save of this order is kept too.');
    });

    test('PK and RT of one order live side by side', () async {
      await save(draftVideo(CaptureMode.pk, shotAt, 'sabcdefgh1'), {}, mode: CaptureMode.pk);
      final r = await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh2'), {});
      expect(r.previousTake, isNull);
      expect(namesIn(phone.orders), ['$id-PK', '$id-RT']);
    });

    test('a video that is gone: error, and the earlier save is untouched', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1'), {}, awb: '111111111111');
      final gone = File('${phone.drafts.path}/RT_DRAFT_gone.mp4');
      await expectLater(save(gone, {}), throwsA(isA<Exception>()));
      final dir = folderOf('$id-RT');
      expect(namesIn(dir), ['${id}_RT.mp4', '${id}_meta.json']);
      expect(metaOf(dir)['awb'], '111111111111');
    });

    test('a video that cannot be moved: everything goes back where it was', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1', size: 61000), {}, awb: '111111111111');
      final dir = folderOf('$id-RT');
      final v = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh2');
      final p = draftPhoto(CaptureMode.rt, PhotoSide.front, shotAt, 'sabcdefgh2');
      // Something that is not a file sits where the video has to go.
      final again = _BlockedVideo();
      LocalStorageService.clearCache();
      await expectLater(
        DraftSaveService.saveParcel(
          orderId: id,
          mode: CaptureMode.rt,
          videoPath: v.path,
          photos: {PhotoSide.front: p.path},
          sessionStartedAt: shotAt,
          storage: again,
        ),
        throwsA(anything),
      );
      expect(v.existsSync(), isTrue);
      expect(p.existsSync(), isTrue);
      expect(File('${dir.path}/${id}_RT.mp4').lengthSync(), 61000);
      expect(metaOf(dir)['awb'], '111111111111');
      expect((metaOf(dir)['video'] as Map)['file'], '${dir.path}/${id}_RT.mp4');
    });

    test('a photo that cannot be moved never holds back the video', () async {
      final v = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1');
      final r = await save(v, {PhotoSide.label: '${phone.drafts.path}/RT_DRAFT_label_gone.jpg'});
      expect(r.missingPhotos, [PhotoSide.label]);
      expect(r.isComplete, isFalse);
      expect(r.message, contains('without: Return label'));
      expect(namesIn(folderOf('$id-RT')), ['${id}_RT.mp4', '${id}_meta.json']);
    });

    test('details that cannot be written are reported, not swallowed', () async {
      Directory('${phone.orders.path}/$id-RT/${id}_meta.json').createSync(recursive: true);
      final r = await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1'), {});
      expect(r.detailsSaved, isFalse);
      expect(r.message, contains('not its details'));
      expect(File('${folderOf('$id-RT').path}/${id}_RT.mp4').existsSync(), isTrue);
    });

    test('a spoken id with spaces is filed under its real shape', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1'), {}, order: '17142 0735 806 19420');
      expect(namesIn(phone.orders), ['$id-RT']);
    });

    test('an odd id gives the folder and the files the same name', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1'), {}, order: 'BOX 12/A');
      expect(namesIn(folderOf('BOX_12_A-RT')), ['BOX_12_A_RT.mp4', 'BOX_12_A_meta.json']);
    });
  });

  group('finishing a draft', () {
    Future<SavedParcel> finish(File video, Map<PhotoSide, String> photos, {CaptureMode mode = CaptureMode.pk}) =>
        DraftSaveService.promoteDraftSession(
          orderId: id,
          mode: mode,
          videoPath: video.path,
          photosBySide: photos,
          storage: storage,
        );

    test('a missing photo is said before anything is moved', () async {
      await save(draftVideo(CaptureMode.pk, shotAt, 'sabcdefgh0', size: 61000), {}, mode: CaptureMode.pk);
      final v = draftVideo(CaptureMode.pk, shotAt, 'sabcdefgh1');
      final front = draftPhoto(CaptureMode.pk, PhotoSide.front, shotAt, 'sabcdefgh1');
      final empty = put('${phone.drafts.path}/PK_DRAFT_back_x.jpg', const []);
      await expectLater(
        finish(v, {PhotoSide.front: front.path, PhotoSide.back: empty.path}),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Product back'))),
      );
      expect(v.existsSync(), isTrue);
      expect(front.existsSync(), isTrue);
      expect(File('${folderOf('$id-PK').path}/${id}_PK.mp4').lengthSync(), 61000);
    });

    test('times come from the draft, not from the moment of saving', () async {
      final v = draftVideo(CaptureMode.pk, shotAt, 'sabcdefgh1');
      final f = draftPhoto(CaptureMode.pk, PhotoSide.front, shotAt.subtract(const Duration(minutes: 3)), 'sabcdefgh1');
      final b = draftPhoto(CaptureMode.pk, PhotoSide.back, shotAt.subtract(const Duration(minutes: 2)), 'sabcdefgh1');
      await finish(v, {PhotoSide.front: f.path, PhotoSide.back: b.path});
      final meta = metaOf(folderOf('$id-PK'));
      expect(meta['session_started_at'], shotAt.toIso8601String());
      expect((meta['video'] as Map)['stopped_at'], shotAt.toIso8601String());
      expect((meta['video'] as Map)['duration_seconds'], isNull);
      expect((((meta['photos'] as Map)['pk'] as Map)['back'] as Map)['captured_at'],
          shotAt.subtract(const Duration(minutes: 2)).toIso8601String());
    });

    test('a photo added later joins its own parcel, new drafts and old ones', () async {
      final now = DateTime.now();
      // Two finished recordings minutes apart; the photo is for the OLDER one.
      final older = draftVideo(CaptureMode.rt, now.subtract(const Duration(minutes: 4)), 'sabcdefgh1');
      final newer = draftVideo(CaptureMode.rt, now, 'sabcdefgh2');
      final shot = put('${phone.cache.path}/CAP1.jpg', sampleJpeg(3));
      await DraftSaveService.saveCapturedPhoto(XFile(shot.path), CaptureMode.rt, PhotoSide.label, storage,
          draftPaths: [older.path]);
      expect(shot.existsSync(), isFalse);
      Map<String, dynamic> sessionOf(File v, List<Map<String, dynamic>> all) =>
          all.singleWhere((s) => baseName(s['videoPath'] as String) == baseName(v.path));
      var all = groupDraftSessions(await storage.listDrafts());
      expect(sessionOf(older, all)['photoPaths'], hasLength(1));
      expect(sessionOf(newer, all)['photoPaths'], isEmpty);

      // The same with files from before the tags, which go by time.
      for (final f in phone.drafts.listSync()) {
        f.deleteSync();
      }
      final a = put('${phone.drafts.path}/RT_DRAFT_2026-12-01_10-00-00_a1.mp4', sampleVideo(60000))
        ..setLastModifiedSync(now.subtract(const Duration(minutes: 6)));
      final b = put('${phone.drafts.path}/RT_DRAFT_2026-12-01_10-04-00_a2.mp4', sampleVideo(60000))
        ..setLastModifiedSync(now.subtract(const Duration(minutes: 1)));
      final shot2 = put('${phone.cache.path}/CAP2.jpg', sampleJpeg(4));
      await DraftSaveService.saveCapturedPhoto(XFile(shot2.path), CaptureMode.rt, PhotoSide.label, storage,
          draftPaths: [a.path]);
      all = groupDraftSessions(await storage.listDrafts());
      expect(sessionOf(a, all)['photoPaths'], hasLength(1));
      expect(sessionOf(b, all)['photoPaths'], isEmpty);
    });
  });

  group('editing a saved order', () {
    late Directory dir;
    setUp(() async {
      final v = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1');
      final f = draftPhoto(CaptureMode.rt, PhotoSide.front, shotAt.add(const Duration(minutes: 1)), 'sabcdefgh1');
      final b = draftPhoto(CaptureMode.rt, PhotoSide.back, shotAt.add(const Duration(minutes: 2)), 'sabcdefgh1', seed: 2);
      await save(v, {PhotoSide.front: f.path, PhotoSide.back: b.path}, awb: '420615738294', verdict: QCVerdict.damaged);
      dir = folderOf('$id-RT');
    });

    Map<String, dynamic> photo(PhotoSide side) {
      final meta = metaOf(dir, FileNamingService.bareOrderIdFromFolder(baseName(dir.path)));
      return ((meta['photos'] as Map)['rt'] as Map)[side.name] as Map<String, dynamic>;
    }

    test('swapping two tags swaps the pictures and their times', () async {
      final front = File('${dir.path}/${id}_RT_front.jpg').readAsBytesSync();
      final back = File('${dir.path}/${id}_RT_back.jpg').readAsBytesSync();
      expect(front, isNot(back));
      final ok = await storage.retagOrderPhoto(
          folderKey: '$id-RT', bareOrderId: id, mode: CaptureMode.rt, from: PhotoSide.front, to: PhotoSide.back);
      expect(ok, isTrue);
      expect(File('${dir.path}/${id}_RT_front.jpg').readAsBytesSync(), back);
      expect(File('${dir.path}/${id}_RT_back.jpg').readAsBytesSync(), front);
      expect(photo(PhotoSide.back)['captured_at'], shotAt.add(const Duration(minutes: 1)).toIso8601String());
      expect(photo(PhotoSide.front)['captured_at'], shotAt.add(const Duration(minutes: 2)).toIso8601String());
    });

    test('moving a photo to a free tag leaves nothing behind', () async {
      final front = File('${dir.path}/${id}_RT_front.jpg').readAsBytesSync();
      await storage.retagOrderPhoto(
          folderKey: '$id-RT', bareOrderId: id, mode: CaptureMode.rt, from: PhotoSide.front, to: PhotoSide.label);
      expect(File('${dir.path}/${id}_RT_label.jpg').readAsBytesSync(), front);
      expect(namesIn(dir), isNot(contains('${id}_RT_front.jpg')));
      expect(((metaOf(dir)['photos'] as Map)['rt'] as Map).keys, isNot(contains('front')));
    });

    test('a replacement that fails keeps the old photo', () async {
      final front = File('${dir.path}/${id}_RT_front.jpg').readAsBytesSync();
      final ok = await storage.updateOrderPhoto(
          folderKey: '$id-RT',
          bareOrderId: id,
          mode: CaptureMode.rt,
          side: PhotoSide.front,
          newPhoto: XFile('${phone.cache.path}/not_there.jpg'));
      expect(ok, isFalse);
      expect(File('${dir.path}/${id}_RT_front.jpg').readAsBytesSync(), front);
      expect(namesIn(dir).where((n) => n.endsWith('.tmp')), isEmpty);
    });

    test('adding one photo does not touch the times of the others', () async {
      final shot = put('${phone.cache.path}/CAP9.jpg', sampleJpeg(5));
      final ok = await storage.updateOrderPhoto(
          folderKey: '$id-RT', bareOrderId: id, mode: CaptureMode.rt, side: PhotoSide.label, newPhoto: XFile(shot.path));
      expect(ok, isTrue);
      expect(photo(PhotoSide.front)['captured_at'], shotAt.add(const Duration(minutes: 1)).toIso8601String());
      expect(DateTime.parse(photo(PhotoSide.label)['captured_at'] as String).isAfter(shotAt), isTrue);
    });

    test('an AWB can be cleared; leaving it out keeps it', () async {
      await storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: id);
      expect(metaOf(dir)['awb'], '420615738294');
      await storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: id, awb: '');
      expect(metaOf(dir)['awb'], isNull);
      expect(metaOf(dir)['verdict'], 'damaged');
    });

    test('a new Order ID renames everything, the earlier saves included', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh2'), {});
      const other = '402-1234567-1234567';
      await storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: other);
      final moved = folderOf('$other-RT');
      expect(namesIn(moved).where((n) => !n.startsWith('previous_')), ['${other}_RT.mp4', '${other}_meta.json']);
      final before = moved.listSync().whereType<Directory>().single;
      expect(File((metaOf(before)['video'] as Map)['file'] as String).existsSync(), isTrue);
    });

    // The office PC corrects a wrong Order ID by renaming the folder only.
    group('in a folder that was renamed by hand', () {
      const right = '402-1234567-1234567';
      setUp(() => dir = dir.renameSync('${phone.orders.path}/$right-RT'));

      Future<void> expectWhole({required int photos}) async {
        expect(namesIn(dir).where((n) => n.endsWith('_meta.json')), ['${right}_meta.json']);
        final meta = metaOf(dir, right);
        expect(meta['order_id'], right);
        expect(meta['awb'], '420615738294');
        expect(meta['verdict'], 'damaged');
        final files = [
          (meta['video'] as Map)['file'] as String,
          for (final p in ((meta['photos'] as Map)['rt'] as Map).values) (p as Map)['file'] as String,
        ];
        expect(files, hasLength(1 + photos));
        for (final f in files) {
          expect(File(f).existsSync(), isTrue, reason: f);
        }
      }

      test('an edit keeps the details and gives the files the right name', () async {
        await storage.updateOrderMetadata(folderKey: '$right-RT', newBareOrderId: right, remarks: 'Wrong colour');
        await expectWhole(photos: 2);
        expect(metaOf(dir, right)['remarks'], 'Wrong colour');
        expect(namesIn(dir).where((n) => n.startsWith(id)), isEmpty);
        expect(photo(PhotoSide.back)['captured_at'], shotAt.add(const Duration(minutes: 2)).toIso8601String());
      });

      test('so do a new photo and a new tag', () async {
        final shot = put('${phone.cache.path}/CAP9.jpg', sampleJpeg(5));
        expect(
            await storage.updateOrderPhoto(
                folderKey: '$right-RT',
                bareOrderId: right,
                mode: CaptureMode.rt,
                side: PhotoSide.front,
                newPhoto: XFile(shot.path)),
            isTrue);
        await expectWhole(photos: 2);
        expect(
            await storage.retagOrderPhoto(
                folderKey: '$right-RT',
                bareOrderId: right,
                mode: CaptureMode.rt,
                from: PhotoSide.back,
                to: PhotoSide.label),
            isTrue);
        await expectWhole(photos: 2);
        expect(namesIn(dir).where((n) => n.endsWith('.jpg')), hasLength(2));
      });

      test('a second video in it is never written over', () async {
        put('${dir.path}/extra.mp4', sampleVideo(70000));
        final before = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.mp4')).length;
        await storage.updateOrderMetadata(folderKey: '$right-RT', newBareOrderId: right);
        expect(dir.listSync().whereType<File>().where((f) => f.path.endsWith('.mp4')), hasLength(before));
      });
    });

    test('a rename that fails leaves the order exactly as it was', () async {
      const other = '402-1234567-1234567';
      put('${phone.orders.path}/$other-RT', const [1]); // a file in the way
      final before = namesIn(dir);
      await expectLater(
          storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: other), throwsA(anything));
      expect(namesIn(dir), before);
    });

    test('an unreadable meta.json is kept aside, not overwritten', () async {
      File('${dir.path}/${id}_meta.json').writeAsStringSync('{"awb": "5153');
      await storage.updateOrderMetadata(folderKey: '$id-RT', newBareOrderId: id, awb: '999999999999');
      expect(metaOf(dir)['awb'], '999999999999');
      expect(File('${dir.path}/${id}_meta.json.corrupt').readAsStringSync(), '{"awb": "5153');
    });

    test('the list shows what the operator needs to recognise it', () async {
      final o = (await storage.listOrders()).single;
      expect(o['orderId'], '$id-RT');
      expect(o['bareOrderId'], id);
      expect(o['mode'], 'rt');
      expect(o['awb'], '420615738294');
      expect(o['verdict'], 'damaged');
      expect(o['photoPaths'], hasLength(2));
      expect(await storage.listOrderKeys(), ['$id-RT']);
      expect((await storage.loadOrder('$id-RT'))!['awb'], '420615738294');
      expect(await storage.loadOrder('nope-RT'), isNull);
    });

    test('deleting an order removes the earlier saves too', () async {
      await save(draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh2'), {});
      expect(await storage.deleteOrder('$id-RT'), isTrue);
      expect(dir.existsSync(), isFalse);
    });
  });

  group('drafts', () {
    test('deleting one says so', () async {
      final v = draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1');
      expect(await storage.deleteDraft(v.path), isTrue);
      expect(v.existsSync(), isFalse);
      expect(await storage.deleteDraft(v.path), isFalse);
    });

    test('a video cut off by a crash is marked as broken', () async {
      draftVideo(CaptureMode.rt, shotAt, 'sabcdefgh1');
      put('${phone.drafts.path}/RT_RECOVERED_2026-12-23_15-00-00_sabcdefgh2.mp4', sampleVideo(60000, cutOff: true));
      final s = groupDraftSessions(await storage.listDrafts());
      expect({for (final x in s) x['hasRecovered']: x['videoBroken']}, {false: false, true: true});
    });

    test('small leftovers go after a day, not before', () async {
      final now = DateTime.now();
      final fresh = put('${phone.drafts.path}/RT_DRAFT_front_new.jpg', const [1, 2]);
      final old = put('${phone.drafts.path}/RT_DRAFT_front_old.jpg', const [1, 2])
        ..setLastModifiedSync(now.subtract(const Duration(days: 2)));
      final oldTmp = put('${phone.drafts.path}/RT_DRAFT_front_x.jpg.tmp', const [1, 2])
        ..setLastModifiedSync(now.subtract(const Duration(days: 2)));
      await storage.sweepJunkDrafts();
      expect(fresh.existsSync(), isTrue);
      expect(old.existsSync(), isFalse);
      expect(oldTmp.existsSync(), isFalse);
    });

    test("the camera's own copies of photos leave the cache after a day", () async {
      final longAgo = DateTime.now().subtract(const Duration(days: 40));
      final old = put('${phone.cache.path}/CAP1234567890123.jpg', const [1, 2])..setLastModifiedSync(longAgo);
      final fresh = put('${phone.cache.path}/CAP9876543210.jpg', const [1, 2]);
      final other = put('${phone.cache.path}/REC1234.mp4', const [1, 2])..setLastModifiedSync(longAgo);
      expect(await storage.clearOldShots(), 1);
      expect(old.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(other.existsSync(), isTrue);
    });

    test('after a crash the video comes back with its mode and its photos', () async {
      const tag = 'sabcdefgh7';
      final at = DateTime.now().subtract(const Duration(seconds: 20));
      draftPhoto(CaptureMode.pk, PhotoSide.front, at.subtract(const Duration(minutes: 1)), tag);
      final cached = put('${phone.cache.path}/REC9.mp4', sampleVideo(70000))..setLastModifiedSync(at);
      final r = await LocalStorageService.sweepOrphansIn(
        cacheDir: phone.cache,
        draftsDir: phone.drafts,
        ordersDir: phone.orders..createSync(recursive: true),
        now: DateTime.now(),
        marks: {
          for (final f in phone.cache.listSync()) f.path: {'mode': 'pk', 'tag': tag},
        },
        fromDeadRun: {for (final f in phone.cache.listSync()) f.path},
      );
      expect(cached.existsSync(), isFalse);
      expect(baseName(r.recovered.single), 'PK_RECOVERED_${FileNamingService.stamp(at)}_$tag.mp4');
      final s = groupDraftSessions(await storage.listDrafts()).single;
      expect(s['mode'], 'PK');
      expect(s['hasRecovered'], isTrue);
      expect(s['photoPaths'], hasLength(1));
    });
  });

  group('is the storage folder writable', () {
    test('yes for a normal folder, and nothing is left behind', () async {
      expect(await storage.canWrite(), isTrue);
      expect(phone.orders.listSync(), isEmpty);
      expect(phone.drafts.listSync(), isEmpty);
    });

    test('trying a folder that may be chosen leaves nothing in it', () async {
      final other = Directory('${phone.root.path}/other')..createSync();
      expect(await storage.canWrite(other.path), isTrue);
      expect(other.listSync(), isEmpty);
      final used = put('${other.path}/orders/x.txt', const [1]);
      expect(await storage.canWrite(other.path), isTrue);
      expect(used.existsSync(), isTrue);
    });

    test('no when it cannot be', () async {
      final blocked = put('${phone.root.path}/not_a_folder', const [1]);
      expect(await storage.canWrite(blocked.path), isFalse);
    });
  });
}

/// Every video move fails, as on a card that has just gone read-only.
class _BlockedVideo extends LocalStorageService {
  @override
  Future<String> moveInto(String from, String to) =>
      to.endsWith('.mp4') ? throw const FileSystemException('read-only') : super.moveInto(from, to);
}
