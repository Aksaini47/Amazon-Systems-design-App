import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/services/draft_save_service.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/utils/draft_sessions.dart';
import 'package:repairfully_camera/utils/image_processing.dart';
import 'package:repairfully_camera/utils/safe_file.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

/// What can go wrong around the files of an order: folders renamed or filled by
/// hand on the office PC, a full card, a crash, two things at the same time.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// The Order ID as it was misread, and the one it really was.
  const wrong = '171-4207358-0619420';
  const right = '402-1234567-1234567';
  final at = DateTime(2026, 12, 1, 14, 5, 10);
  late FakePhone phone;
  late LocalStorageService storage;

  setUp(() {
    phone = FakePhone.install();
    storage = LocalStorageService();
  });

  File put(String path, List<int> bytes) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  String folder(String id) => '${phone.orders.path}/$id-RT';
  List<String> namesIn(String dir) => [for (final e in Directory(dir).listSync()) baseName(e.path)]..sort();
  Map<String, dynamic> metaOf(String id) =>
      jsonDecode(File('${folder(id)}/${id}_meta.json').readAsStringSync()) as Map<String, dynamic>;
  Map<String, dynamic> photoOf(String id, PhotoSide side) =>
      ((metaOf(id)['photos'] as Map)['rt'] as Map)[side.name] as Map<String, dynamic>;

  File draftPhoto(PhotoSide side, String tag, int seed) =>
      put('${phone.drafts.path}/${FileNamingService.draftPhotoName(CaptureMode.rt, side, at, tag)}', sampleJpeg(seed));

  /// Files a return with a front ([seed]) and a back photo ([seed] + 1). The
  /// pictures differ by `seed % 5` ([sampleJpeg]).
  Future<void> save(String id, String tag, int seed, {LocalStorageService? into}) => DraftSaveService.saveParcel(
        orderId: id,
        mode: CaptureMode.rt,
        videoPath: put(
          '${phone.drafts.path}/${FileNamingService.draftVideoName(CaptureMode.rt, at, tag)}',
          sampleVideo(60000 + seed),
        ).path,
        photos: {
          PhotoSide.front: draftPhoto(PhotoSide.front, tag, seed).path,
          PhotoSide.back: draftPhoto(PhotoSide.back, tag, seed + 1).path,
        },
        sessionStartedAt: at,
        storage: into ?? storage,
      );

  Future<bool> remove(String id, PhotoSide side, {String? photoPath}) => storage.updateOrderPhoto(
      folderKey: '$id-RT',
      bareOrderId: id,
      mode: CaptureMode.rt,
      side: side,
      remove: true,
      photoPath: photoPath);

  Future<bool> replace(String id, PhotoSide side, int seed, {String? photoPath}) => storage.updateOrderPhoto(
      folderKey: '$id-RT',
      bareOrderId: id,
      mode: CaptureMode.rt,
      side: side,
      newPhoto: XFile(put('${phone.cache.path}/CAP$seed.jpg', sampleJpeg(seed)).path),
      photoPath: photoPath);

  Future<bool> retag(String id, PhotoSide from, PhotoSide to, {String? photoPath}) => storage.retagOrderPhoto(
      folderKey: '$id-RT', bareOrderId: id, mode: CaptureMode.rt, from: from, to: to, photoPath: photoPath);

  // A parcel is filed under a misread Order ID, the office PC renames its
  // folder, and later the parcel that really has that ID is filed. The details
  // in the first folder still name files in the second one.
  group('an order whose old Order ID now belongs to another parcel', () {
    late List<String> otherFiles;
    late List<int> otherFront;

    setUp(() async {
      await save(wrong, 'saaaaaaaa1', 10);
      Directory(folder(wrong)).renameSync(folder(right));
      await save(wrong, 'saaaaaaaa2', 22);
      otherFiles = namesIn(folder(wrong));
      otherFront = File('${folder(wrong)}/${wrong}_RT_front.jpg').readAsBytesSync();
    });

    void expectOtherUntouched() {
      expect(namesIn(folder(wrong)), otherFiles);
      expect(File('${folder(wrong)}/${wrong}_RT_front.jpg').readAsBytesSync(), otherFront);
    }

    test('removing a photo takes its own', () async {
      expect(await remove(right, PhotoSide.front), isTrue);
      expectOtherUntouched();
      expect(namesIn(folder(right)).where((n) => n.contains('front')), isEmpty);
    });

    test('replacing a photo replaces its own', () async {
      expect(await replace(right, PhotoSide.front, 9), isTrue);
      expectOtherUntouched();
      expect(namesIn(folder(right)).where((n) => n.contains('front')), ['${right}_RT_front.jpg']);
    });

    test('changing the side moves its own', () async {
      expect(await retag(right, PhotoSide.front, PhotoSide.label), isTrue);
      expectOtherUntouched();
      expect(namesIn(folder(right)), contains('${right}_RT_label.jpg'));
    });

    test('an edit writes down its own files', () async {
      await storage.updateOrderMetadata(folderKey: '$right-RT', newBareOrderId: right, remarks: 'x');
      expectOtherUntouched();
      String here(Object? file) => '$file'.replaceAll(r'\', '/'); // Windows lists with a "\"
      expect(here((metaOf(right)['video'] as Map)['file']), '${folder(right)}/${right}_RT.mp4');
      expect(here(photoOf(right, PhotoSide.back)['file']), '${folder(right)}/${right}_RT_back.jpg');
    });
  });

  test('the same when the ID was corrected in the app but the details could not be written', () async {
    await save(wrong, 'saaaaaaaa1', 10);
    await expectLater(
      _NoDetails().updateOrderMetadata(folderKey: '$wrong-RT', newBareOrderId: right),
      throwsA(isA<MetaWriteException>()),
    );
    await save(wrong, 'saaaaaaaa2', 22);
    await remove(right, PhotoSide.front);
    expect(File('${folder(wrong)}/${wrong}_RT_front.jpg').existsSync(), isTrue);
    expect(File('${folder(right)}/${right}_RT_front.jpg').existsSync(), isFalse);
  });

  // Files of the misread order put into the right folder by hand.
  group('two photos of the same side', () {
    late String second;
    late String own;
    final earlier = DateTime(2026, 11, 20, 9);

    setUp(() async {
      await save(right, 'saaaaaaaa1', 10);
      own = '${folder(right)}/${right}_RT_front.jpg';
      second = '${folder(right)}/${wrong}_RT_front.jpg';
      put(second, sampleJpeg(42)).setLastModifiedSync(earlier);
    });

    test('the one that was tapped is removed', () async {
      expect(await remove(right, PhotoSide.front, photoPath: second), isTrue);
      expect(File(second).existsSync(), isFalse);
      expect(File(own).existsSync(), isTrue);
      expect(photoOf(right, PhotoSide.front), {'captured_at': at.toIso8601String(), 'file': own});
    });

    test('when the other one goes, the one that is left takes its place', () async {
      expect(await remove(right, PhotoSide.front, photoPath: own), isTrue);
      expect(File(second).existsSync(), isTrue);
      expect(baseName(photoOf(right, PhotoSide.front)['file'] as String), baseName(second));
      expect(photoOf(right, PhotoSide.front)['captured_at'], earlier.toIso8601String());
    });

    test('the one that was tapped is replaced', () async {
      final before = File(own).readAsBytesSync();
      expect(await replace(right, PhotoSide.front, 9, photoPath: second), isTrue);
      expect(File(own).readAsBytesSync(), before);
      expect(File(second).readAsBytesSync(), isNot(sampleJpeg(42)));
      expect(photoOf(right, PhotoSide.front), {'captured_at': at.toIso8601String(), 'file': own});
    });

    test('the one that was tapped gets the new side', () async {
      final bytes = File(second).readAsBytesSync();
      expect(await retag(right, PhotoSide.front, PhotoSide.label, photoPath: second), isTrue);
      expect(File(own).existsSync(), isTrue);
      expect(File('${folder(right)}/${right}_RT_label.jpg').readAsBytesSync(), bytes);
      expect(photoOf(right, PhotoSide.label)['captured_at'], earlier.toIso8601String());
      expect(photoOf(right, PhotoSide.front), {'captured_at': at.toIso8601String(), 'file': own});
    });

    test('a changed side never writes over the second photo', () async {
      final added = put('${folder(right)}/${wrong}_RT_back.jpg', sampleJpeg(43)).readAsBytesSync();
      expect(await retag(right, PhotoSide.front, PhotoSide.back, photoPath: own), isTrue);
      final photos = [
        for (final n in namesIn(folder(right)))
          if (n.endsWith('.jpg')) File('${folder(right)}/$n').readAsBytesSync(),
      ];
      expect(photos, hasLength(4));
      expect(photos, contains(equals(added)));
      expect(photoOf(right, PhotoSide.back)['file'], '${folder(right)}/${right}_RT_back.jpg');
    });
  });

  group('a folder filled or named by hand', () {
    test('is deleted itself, not one with a similar name', () async {
      put('${phone.orders.path}/BOX 12-RT/a_RT.mp4', sampleVideo(60000));
      put('${phone.orders.path}/BOX_12-RT/b_RT.mp4', sampleVideo(60000));
      put('${phone.orders.path}/$right-RT (2)/c_RT.mp4', sampleVideo(60000));
      expect(await storage.deleteOrder('BOX 12-RT'), isTrue);
      expect(await storage.deleteOrder('$right-RT (2)'), isTrue);
      expect(namesIn(phone.orders.path), ['BOX_12-RT']);
    });

    test('a name can never lead out of the orders folder', () async {
      put('${phone.orders.path}/$right-RT/a_RT.mp4', sampleVideo(60000));
      put('${phone.drafts.path}/x.mp4', sampleVideo(60000));
      for (final key in ['', '.', '..', '../drafts', r'..\drafts']) {
        expect(await storage.deleteOrder(key), isFalse, reason: '"$key"');
      }
      expect(namesIn(phone.orders.path), ['$right-RT']);
      expect(namesIn(phone.drafts.path), ['x.mp4']);
    });

    test('the short list for the label screen says the same as the long one', () async {
      await save(right, 'saaaaaaaa1', 10);
      await storage.updateOrderMetadata(folderKey: '$right-RT', newBareOrderId: right, awb: '420615738294');
      // Renamed by hand, one without details, one with unreadable ones.
      put('${folder(wrong)}/402-0000000-0000000_meta.json', utf8.encode('{"awb":"333333333333"}'));
      put('${phone.orders.path}/$right-PK/a_PK.mp4', sampleVideo(60000));
      put('${phone.orders.path}/$wrong-PK/${wrong}_meta.json', utf8.encode('{"awb":'));
      Directory('${phone.orders.path}/drafts').createSync();
      final short = {for (final o in await storage.listAwbs()) o.key: (o.awb, o.startedAt)};
      expect(short, {
        for (final o in await storage.listOrders())
          o['orderId']: (o['awb'], DateTime.tryParse(o['startedAt'] as String? ?? '')),
      });
      expect(short, hasLength(4));
      expect(short['$right-RT'], ('420615738294', at));
      expect(short['$wrong-RT'], ('333333333333', null));
    });

    test('a lost video is never replaced by the one of the next parcel', () async {
      final started = DateTime.now().subtract(const Duration(minutes: 1));
      final next = put('${phone.cache.path}${Platform.pathSeparator}RECnext.mp4', sampleVideo(60000));
      await LocalStorageService.markRecording(next.path, CaptureMode.pk, 'snextnext1');
      expect(
        await storage.salvageOrphanRecording(CaptureMode.pk, notBefore: started, tag: 'smineemine'),
        isNull,
      );
      expect(
        await storage.salvageOrphanRecording(CaptureMode.pk, notBefore: started, tag: 'snextnext1'),
        isNotNull,
      );
    });

    test('of two videos and two details files the list shows what an edit changes', () async {
      put('${folder(wrong)}/${wrong}_RT.mp4', sampleVideo(60000));
      put('${folder(wrong)}/${right}_RT.mp4', sampleVideo(61000));
      put('${folder(wrong)}/${wrong}_meta.json',
          utf8.encode('{"awb":"333333333333","video":{"file":"x/${wrong}_RT.mp4"}}'));
      put('${folder(wrong)}/${right}_meta.json', utf8.encode('{"awb":"420615738294"}'));
      final listed = (await storage.loadOrder('$wrong-RT'))!;
      final edited =
          (await storage.sessionFromOrderFolder(folderKey: '$wrong-RT', bareOrderId: wrong, mode: CaptureMode.rt))!;
      expect(listed['awb'], '333333333333');
      expect(edited.awb, '333333333333');
      expect(baseName(listed['videoPath'] as String), '${wrong}_RT.mp4');
      expect(baseName(edited.videoPath!), '${wrong}_RT.mp4');
    });
  });

  group('after a crash', () {
    late String dead;
    setUp(() async {
      // As the folder listing writes it, which on a phone is always with a "/".
      dead = '${phone.cache.path}${Platform.pathSeparator}REC_dead.mp4';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'recording_marks',
        jsonEncode({
          dead: {'mode': 'pk', 'tag': 'saaaaaaaa1'},
        }),
      );
    });

    test('the video comes back even while the next one is being recorded', () async {
      put(dead, sampleVideo(70000));
      final live = put('${phone.cache.path}/REC_live.mp4', sampleVideo(80000));
      LocalStorageService.recordingBegan();
      expect(await storage.recoverOrphanVideos(), (recovered: 1, failed: 0));
      expect(live.existsSync(), isTrue);
      expect(namesIn(phone.drafts.path).single, allOf(startsWith('PK_RECOVERED_'), contains('saaaaaaaa1')));

      // The other file is for a later sweep, once nothing records any more.
      expect(LocalStorageService.sweepPending, isFalse);
      LocalStorageService.recordingEnded();
      expect(LocalStorageService.sweepPending, isTrue);
    });

    test('a video that cannot be copied is reported, logged and kept', () async {
      final old = put('${phone.cache.path}/REC1.mp4', sampleVideo(70000))
        ..setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 9)));
      // Something in the way of the copy.
      Directory('${phone.drafts.path}/${FileNamingService.recoveredVideoName(old.lastModifiedSync())}')
          .createSync(recursive: true);
      expect(await storage.recoverOrphanVideos(), (recovered: 0, failed: 1));
      expect(old.existsSync(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final log = [
        for (final f in phone.docs.listSync(recursive: true).whereType<File>()) f.readAsStringSync(),
      ].join();
      expect(log, contains('failed=1'));
    });

    test('a recording that begins while old ones are cleared keeps its mark', () async {
      final old = DateTime.now().subtract(const Duration(minutes: 9));
      for (var i = 0; i < 25; i++) {
        put('${phone.cache.path}/REC$i.mp4', sampleVideo(60000 + i * 100))
            .setLastModifiedSync(old.add(Duration(seconds: i)));
      }
      var done = false;
      final sweep = storage.recoverOrphanVideos().whenComplete(() => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final live = put('${phone.cache.path}/REC_live.mp4', sampleVideo(70000)).path;
      await LocalStorageService.markRecording(live, CaptureMode.pk, 'saaaaaaaa9');
      expect(done, isFalse, reason: 'the point of this test is that both run together');
      await sweep;
      final marks = (await SharedPreferences.getInstance()).getString('recording_marks');
      expect(marks, contains('REC_live'));
      expect(marks, isNot(contains('REC_dead')));
    });

    test('two sweeps at once are one', () async {
      put(dead, sampleVideo(70000));
      final both = await Future.wait([storage.recoverOrphanVideos(), LocalStorageService().recoverOrphanVideos()]);
      expect(both, [(recovered: 1, failed: 0), (recovered: 1, failed: 0)]);
      expect(namesIn(phone.drafts.path), hasLength(1));
    });

    test('of two recovered copies of one recording one is kept', () async {
      final then = DateTime.now().subtract(const Duration(minutes: 5));
      put('${phone.drafts.path}/RECOVERED_${FileNamingService.stamp(then)}_ab12.mp4', sampleVideo(60000));
      put('${phone.drafts.path}/PK_RECOVERED_${FileNamingService.stamp(then)}_saaaaaaaa1.mp4', sampleVideo(60000));
      phone.orders.createSync(recursive: true);
      await LocalStorageService.dropDuplicateRecoveriesIn(draftsDir: phone.drafts, ordersDir: phone.orders);
      expect(namesIn(phone.drafts.path), hasLength(1));
    });

    test('a swap of two sides that was cut off still shows both photos', () async {
      await save(right, 'saaaaaaaa1', 10);
      File('${folder(right)}/${right}_RT_front.jpg').renameSync('${folder(right)}/${right}_RT_front.swap.jpg');
      expect((await storage.loadOrder('$right-RT'))!['photoPaths'], hasLength(2));
    });
  });

  group('a full card', () {
    test('never empties the file that was there', () async {
      final f = put('${phone.root.path}/x_meta.json', utf8.encode('{"awb":"420615738294"}'));
      await IOOverrides.runZoned(
        () => expectLater(replaceFile(f.path, utf8.encode('{"awb":"1"}')), throwsA(isA<FileSystemException>())),
        createFile: _FullCard.new,
      );
      expect(f.readAsStringSync(), '{"awb":"420615738294"}');
      expect(namesIn(phone.root.path).where((n) => n.endsWith('.tmp')), isEmpty);
    });

    test('a save that fails leaves an old draft in one piece', () async {
      // From before the parcel tags: only the times hold it together, and the
      // time stamp burned into the photo rewrites that file.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('timestamp_image', true);
      final then = DateTime.now().subtract(const Duration(hours: 3));
      final video = put('${phone.drafts.path}/RT_DRAFT_2026-12-01_10-00-00_a1.mp4', sampleVideo(60000))
        ..setLastModifiedSync(then);
      final photo = put('${phone.drafts.path}/RT_DRAFT_front_2026-12-01_10-01-00_a2.jpg', sampleJpeg(3))
        ..setLastModifiedSync(then.add(const Duration(minutes: 1)));
      expect(groupDraftSessions(await storage.listDrafts()), hasLength(1));
      await expectLater(
        DraftSaveService.saveParcel(
          orderId: right,
          mode: CaptureMode.rt,
          videoPath: video.path,
          photos: {PhotoSide.front: photo.path},
          sessionStartedAt: at,
          storage: _VideoStays(),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(photo.readAsBytesSync(), isNot(sampleJpeg(3)), reason: 'it was stamped');
      expect(groupDraftSessions(await storage.listDrafts()), hasLength(1));
    });
  });

  group('the length of a video', () {
    Future<Duration?> lengthOf(List<int> bytes) => videoLength(put('${phone.root.path}/v.mp4', bytes).path);

    test('is that of the picture, not of the sound', () async {
      expect(await lengthOf(sampleVideo(60000, seconds: 47)), const Duration(seconds: 47));
      // The index may also come after the recording.
      final late = [0, 0, 0, 16, ...'mdat'.codeUnits, ...List.filled(8, 7), ...sampleVideo(60000, seconds: 5)];
      expect(await lengthOf(late), const Duration(seconds: 5));
    });

    test('is unknown for whatever is no finished video', () async {
      expect(await lengthOf(sampleVideo(60000, cutOff: true)), isNull);
      expect(await lengthOf(sampleVideo(60000)), isNull, reason: 'no track in it');
      expect(await lengthOf(sampleVideo(60000, seconds: 5).sublist(0, 300)), isNull);
      expect(await lengthOf(const []), isNull);
      expect(await videoLength('${phone.root.path}/gone.mp4'), isNull);
    });

    test('a video is usable when it is long enough and finished', () async {
      Future<bool> usable(List<int> bytes) => isUsableVideo(put('${phone.root.path}/v.mp4', bytes).path);
      expect(await usable(sampleVideo(60000)), isTrue);
      expect(await usable(sampleVideo(60000, cutOff: true)), isFalse);
      expect(await usable(sampleVideo(40000)), isFalse);
    });
  });

  test('a draft photo deleted while it is being cut stays deleted', () async {
    final photo = draftPhoto(PhotoSide.front, 'saaaaaaaa1', 3);
    final work = ImageProcessingUtils.processPhoto(photo, aspectRatio: 1);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(await storage.deleteDraft(photo.path), isTrue);
    await work;
    expect(photo.existsSync(), isFalse);
  });

  test('a photo without a time on record gets the time of its file, not now', () async {
    await save(right, 'saaaaaaaa1', 10);
    File('${folder(right)}/${right}_meta.json').deleteSync();
    File('${folder(right)}/${right}_RT_front.jpg').setLastModifiedSync(at);
    await storage.updateOrderMetadata(folderKey: '$right-RT', newBareOrderId: right, awb: '420615738294');
    expect(photoOf(right, PhotoSide.front)['captured_at'], at.toIso8601String());
  });

  group('the message after a save', () {
    SavedParcel parcel({
      List<PhotoSide> missing = const [],
      List<PhotoSide> notTaken = const [],
      bool details = true,
      String? previous,
    }) =>
        SavedParcel(
          session: CaptureSession(orderId: right, mode: CaptureMode.rt, sessionStartedAt: at),
          missingPhotos: missing,
          notTaken: notTaken,
          detailsSaved: details,
          previousTake: previous,
        );

    test('is short when all went well', () {
      expect(parcel().message, 'Saved $right');
      expect(parcel(previous: 'previous_x').message, 'Saved $right. The earlier save of this order is kept too.');
    });

    test('names every photo that is missing', () {
      expect(
        parcel(missing: [PhotoSide.label], notTaken: [PhotoSide.back]).message,
        'Saved $right, but without: Return label, Product back. Open it in Gallery to add them.',
      );
    });

    test('also when the details failed as well', () {
      final message = parcel(missing: [PhotoSide.label], details: false, previous: 'previous_x').message;
      expect(message, contains('not its details'));
      expect(message, contains('Return label'));
      expect(message, contains('earlier save'));
    });
  });
}

/// The details file cannot be written, as on a full card.
class _NoDetails extends LocalStorageService {
  @override
  Future<void> writeMetaJson(CaptureSession session, {Map<PhotoSide, DateTime> photoTimes = const {}}) async =>
      throw const MetaWriteException('x', 'full');
}

/// The video cannot be moved into the order.
class _VideoStays extends LocalStorageService {
  @override
  Future<String> moveInto(String from, String to) =>
      to.endsWith('.mp4') ? throw const FileSystemException('read-only') : super.moveInto(from, to);
}

/// A file on a card with no room left: a write empties it and then fails.
class _FullCard implements File {
  _FullCard(this.path) : _file = Zone.root.run(() => File(path));

  @override
  final String path;
  final File _file;

  @override
  Future<File> writeAsBytes(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) async {
    await _file.writeAsBytes(const []);
    throw FileSystemException('No space left on device', path, const OSError('ENOSPC', 28));
  }

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('$invocation');
}
