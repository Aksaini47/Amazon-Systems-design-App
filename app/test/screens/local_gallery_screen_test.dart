import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/barcode_save_popup.dart';
import 'package:repairfully_camera/screens/gallery/gallery_items.dart';
import 'package:repairfully_camera/screens/gallery/gallery_photos.dart';
import 'package:repairfully_camera/screens/gallery/gallery_widgets.dart';
import 'package:repairfully_camera/screens/local_gallery_screen.dart';
import 'package:repairfully_camera/screens/photo_capture_screen.dart';
import 'package:repairfully_camera/screens/verdict_bottom_sheet.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/services/local_storage_service.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:repairfully_camera/widgets/rf_button.dart';
import 'package:repairfully_camera/widgets/rf_video_player.dart';
// The player's stand-in is swapped for one that counts.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../support/fake_platforms.dart';

const _pk = '407-3312478-1190735';
const _rtClaim = '171-4207358-0619420';
const _rtOk = '408-2250917-8843102';
const _awb = '420615738295';

const _claimSides = [PhotoSide.contents, PhotoSide.front, PhotoSide.back, PhotoSide.label];

class _CountingPlayer extends FakeVideoPlayerPlatform {
  int plays = 0;
  int pauses = 0;

  @override
  Future<void> play(int playerId) async => plays++;

  @override
  Future<void> pause(int playerId) async => pauses++;
}

/// Puts one order on the phone and returns its folder.
Future<Directory> _saveOrder(
  WidgetTester t,
  String id,
  CaptureMode mode, {
  String? awb,
  QCVerdict? verdict,
  List<PhotoSide> sides = const [],
  String? remarks,
  Duration age = const Duration(minutes: 5),
}) async {
  late Directory dir;
  await t.runAsync(() async {
    final s = LocalStorageService();
    dir = await s.getOrderFolder(id, mode: mode);
    final video = File('${dir.path}/${FileNamingService.videoFileName(id, mode)}')
      ..writeAsBytesSync(sampleVideo(60000));
    final photos = {
      for (final side in sides)
        side: (File('${dir.path}/${FileNamingService.photoFileName(id, mode, side)}')
              ..writeAsBytesSync(sampleJpeg(side.index + 3)))
            .path,
    };
    final at = DateTime.now().subtract(age);
    await s.writeMetaJson(CaptureSession(
      orderId: id,
      awb: awb,
      mode: mode,
      sessionStartedAt: at,
      videoStartedAt: at,
      videoStoppedAt: at.add(const Duration(seconds: 94)),
      videoDurationSeconds: 94,
      videoPath: video.path,
      frontPhotoPath: photos[PhotoSide.front],
      backPhotoPath: photos[PhotoSide.back],
      labelPhotoPath: photos[PhotoSide.label],
      contentsPhotoPath: photos[PhotoSide.contents],
      serialPhotoPath: photos[PhotoSide.serial],
      verdict: verdict,
      subReasons: verdict == QCVerdict.damaged ? const [QCSubReason.heavilyDamaged] : const [],
      remarks: remarks,
    ));
  });
  return dir;
}

/// One packing, one return to claim, one return that was OK.
Future<void> _saveThree(WidgetTester t) async {
  await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
  await _saveOrder(t, _rtClaim, CaptureMode.rt, awb: _awb, verdict: QCVerdict.damaged, sides: _claimSides);
  await _saveOrder(t, _rtOk, CaptureMode.rt, awb: '900000000001', verdict: QCVerdict.ok);
}

/// Names of the draft files. The app may be trying the folder at the same
/// moment, with a small file that it deletes again.
List<String> _draftFiles(FakePhone p) => [
      for (final f in p.drafts.listSync())
        if (!f.path.contains('rf_write_test_')) f.uri.pathSegments.last,
    ];

Future<void> _openGallery(WidgetTester t, {bool drafts = false}) async {
  await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: LocalGalleryScreen(startOnDrafts: drafts)));
  await t.run(const Duration(seconds: 2));
}

Future<void> _tap(WidgetTester t, Finder f, [Duration wait = const Duration(seconds: 1)]) async {
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
  await t.run(wait);
}

/// Waits for [f]: reading and moving files takes real time.
Future<void> _until(WidgetTester t, Finder f) async {
  for (var i = 0; i < 150 && f.evaluate().isEmpty; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 50));
  }
  expect(f, findsWidgets);
}

/// Keeps the app waiting in its [method] call on the media store, so that
/// something can be done while it works.
Completer<void> _holdMediaStore(String method) {
  final gate = Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('com.repairfully.camera/media_scanner'),
    (call) async {
      if (call.method == method) await gate.future;
      if (call.method == 'deleteFile') {
        final file = File((call.arguments as Map)['path'] as String);
        if (file.existsSync()) file.deleteSync();
      }
      return true;
    },
  );
  return gate;
}

Future<void> _back(WidgetTester t) async {
  await t.binding.handlePopRoute();
  await t.run();
}

RfIconButton _button(WidgetTester t, String tooltip) =>
    t.widget(find.byWidgetPredicate((w) => w is RfIconButton && w.tooltip == tooltip));

void _gallery(String name, Future<void> Function(WidgetTester t, FakePhone p) body) {
  testWidgets(name, (t) async {
    // A phone, so that what fits here fits there.
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(392, 850);
    addTearDown(t.view.reset);
    LocalStorageService.clearCache();
    final p = FakePhone.install();
    await body(t, p);
    await t.pumpWidget(const SizedBox());
    await t.run(const Duration(seconds: 2)); // the screens' own timers
  });
}

void main() {
  group('the list', () {
    _gallery('search finds any part of the Order ID or AWB, hyphens or not', (t, p) async {
      await _saveThree(t);
      await _openGallery(t);
      expect(find.text(_pk), findsOneWidget);
      expect(find.text('Today'), findsOneWidget);

      final search = find.byKey(const ValueKey('gallery_search'));
      for (final query in ['4207358', '1714207', '171-4207 358', '615738']) {
        await t.enterText(search, query);
        await t.run();
        expect(find.text(_rtClaim), findsOneWidget, reason: query);
        expect(find.text(_pk), findsNothing, reason: query);
        expect(find.text('1 of 3 orders'), findsOneWidget, reason: query);
      }

      await t.enterText(search, '55555');
      await t.run();
      expect(find.text('No order found'), findsOneWidget);
      expect(find.textContaining('55555'), findsWidgets);
      await _tap(t, find.text('Clear'));
      expect(find.text(_pk), findsOneWidget);
      expect(t.widget<TextField>(search).controller!.text, isEmpty);
    });

    _gallery('filters, and Select all takes only what is shown', (t, p) async {
      await _saveThree(t);
      await _openGallery(t);

      await _tap(t, find.widgetWithText(RfChip, 'PK'));
      expect(find.text(_pk), findsOneWidget);
      expect(find.text(_rtClaim), findsNothing);
      await _tap(t, find.widgetWithText(RfChip, 'RT'));
      expect(find.text(_rtClaim), findsOneWidget);
      expect(find.text(_rtOk), findsOneWidget);
      await _tap(t, find.widgetWithText(RfChip, 'Claims'));
      expect(find.text(_rtClaim), findsOneWidget);
      expect(find.text(_rtOk), findsNothing);

      await _tap(t, find.byTooltip('Select'));
      await _tap(t, find.text('Select all'));
      expect(find.text('1 selected'), findsOneWidget);
      await _tap(t, find.byTooltip('Delete selected'));
      expect(find.text('Delete 1 order?'), findsOneWidget);
      expect(find.textContaining('1 video and 4 photos ('), findsOneWidget);
      expect(find.textContaining('It is claim evidence.'), findsOneWidget);
      await _tap(t, find.text('Delete'), const Duration(seconds: 2));

      await _until(t, find.text('1 order deleted'));
      expect(Directory('${p.orders.path}/$_rtClaim-RT').existsSync(), isFalse);
      expect(Directory('${p.orders.path}/$_pk-PK').existsSync(), isTrue);
      expect(Directory('${p.orders.path}/$_rtOk-RT').existsSync(), isTrue);
    });

    _gallery('what a search hides is never deleted, even when it was ticked before', (t, p) async {
      await _saveThree(t);
      await _openGallery(t);
      await t.longPress(find.text(_pk));
      await t.run();
      await _tap(t, find.text(_rtClaim));
      expect(find.text('2 selected'), findsOneWidget);
      await _tap(t, find.widgetWithText(RfChip, 'RT'));
      expect(find.text('1 selected'), findsOneWidget);
      await _tap(t, find.byTooltip('Delete selected'));
      await _tap(t, find.text('Delete'), const Duration(seconds: 2));
      expect(Directory('${p.orders.path}/$_pk-PK').existsSync(), isTrue);
      expect(Directory('${p.orders.path}/$_rtClaim-RT').existsSync(), isFalse);
    });

    _gallery('Back leaves the selection first, then the Gallery', (t, p) async {
      await _saveThree(t);
      await t.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const LocalGalleryScreen())),
            child: const Text('home'),
          ),
        ),
      ));
      await _tap(t, find.text('home'), const Duration(seconds: 2));
      await t.longPress(find.text(_pk));
      await t.run();
      expect(find.text('1 selected'), findsOneWidget);
      await _back(t);
      expect(find.text('1 selected'), findsNothing);
      expect(find.text('Gallery'), findsOneWidget);
      await _back(t);
      expect(find.text('Gallery'), findsNothing);
      expect(find.text('home'), findsOneWidget);
    });

    _gallery('a storage that cannot be read says so, and Retry reads it again', (t, p) async {
      // The card is out: a file sits where the folder should be.
      p.storage.deleteSync(recursive: true);
      final card = File(p.storage.path)..writeAsStringSync('');
      await _openGallery(t);
      expect(find.text('Could not read the storage'), findsOneWidget);
      expect(find.text('No saved orders'), findsNothing);

      card.deleteSync();
      await _saveOrder(t, _pk, CaptureMode.pk);
      await _tap(t, find.text('Retry'), const Duration(seconds: 2));
      expect(find.text('Could not read the storage'), findsNothing);
      expect(find.text(_pk), findsOneWidget);
    });

    _gallery('a refresh keeps the list on screen and its place', (t, p) async {
      for (var i = 0; i < 20; i++) {
        await _saveOrder(t, '407-3312478-11907${i.toString().padLeft(2, '0')}', CaptureMode.pk, age: Duration(minutes: i));
      }
      await _openGallery(t);
      await t.drag(find.text('407-3312478-1190702'), const Offset(0, -900));
      await t.run();
      final before = t.widgetList<Text>(find.textContaining('407-3312478')).map((w) => w.data).toList();
      expect(before, isNot(contains('407-3312478-1190700')));

      await t.tap(find.byTooltip('Refresh'));
      await t.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await t.run(const Duration(seconds: 2));
      expect(t.widgetList<Text>(find.textContaining('407-3312478')).map((w) => w.data).toList(), before);
    });
  });

  group('an order', () {
    _gallery('shows its details in words, and lists earlier saves to look at only', (t, p) async {
      final dir = await _saveOrder(t, _rtClaim, CaptureMode.rt,
          awb: _awb, verdict: QCVerdict.damaged, sides: _claimSides, remarks: 'Corner cracked');
      final old = Directory('${dir.path}/previous_2026-12-21_14-05-10')..createSync();
      for (final f in dir.listSync().whereType<File>()) {
        f.copySync('${old.path}/${f.uri.pathSegments.last}');
      }
      await _saveOrder(t, _rtClaim, CaptureMode.pk);
      await _openGallery(t);
      await _tap(t, find.widgetWithText(RfChip, 'RT'));
      await _tap(t, find.text(_rtClaim), const Duration(seconds: 2));

      expect(find.text(_awb), findsOneWidget);
      expect(find.text('Damaged'), findsWidgets);
      expect(find.text('Heavily damaged'), findsOneWidget);
      expect(find.text('Corner cracked'), findsOneWidget);
      expect(find.textContaining('1\u00A0min\u00A034\u00A0s'), findsOneWidget);
      expect(find.text('Packing of this order'), findsOneWidget);
      expect(find.text('Add photo'), findsNothing);

      await _tap(t, find.byTooltip('Copy AWB'));
      expect(find.text('AWB copied'), findsOneWidget);

      await _tap(t, find.textContaining('Earlier save, '), const Duration(seconds: 2));
      expect(find.text(_rtClaim), findsOneWidget);
      expect(find.text('Edit details'), findsNothing);
      expect(find.byTooltip('Change Product front'), findsNothing);
      await _tap(t, find.byTooltip('More'));
      expect(find.text('Copy folder path'), findsOneWidget);
      expect(find.text('Delete order'), findsNothing);
    });

    _gallery('a missing photo can be added, and a replaced one is really shown', (t, p) async {
      final dir = await _saveOrder(t, _rtClaim, CaptureMode.rt,
          awb: _awb, verdict: QCVerdict.damaged, sides: [PhotoSide.contents, PhotoSide.front, PhotoSide.label]);
      await _openGallery(t);
      await _tap(t, find.text(_rtClaim), const Duration(seconds: 2));

      // The one side a claim needs and this order does not have.
      expect(find.text('Add photo'), findsOneWidget);
      await _tap(t, find.text('Add photo'), const Duration(seconds: 2));
      expect(find.byType(PhotoCaptureScreen), findsOneWidget);
      await _shoot(t);
      await _until(t, find.text('Product back added'));
      expect(File('${dir.path}/${_rtClaim}_RT_back.jpg').existsSync(), isTrue);
      expect(find.text('Add photo'), findsNothing);

      final frontPath = '${dir.path}/${_rtClaim}_RT_front.jpg';
      final before = File(frontPath).readAsBytesSync();
      Key imageKey() => t
          .widget<Image>(find.byWidgetPredicate((w) => w is Image && '${w.key}'.contains('_RT_front.jpg#')))
          .key!;
      final oldKey = imageKey();
      await _tap(t, find.byTooltip('Change Product front'));
      await _tap(t, find.text('Replace photo'), const Duration(seconds: 2));
      await _shoot(t);
      await _until(t, find.text('Product front replaced'));
      expect(File(frontPath).readAsBytesSync(), isNot(before));
      expect(imageKey(), isNot(oldKey), reason: 'the picture has to be decoded again');
      // The camera's own copies are gone once the photos are stored.
      expect(p.cache.listSync().where((f) => f.path.endsWith('.jpg')), isEmpty);
    });

    _gallery('of two photos of one side, the one that was tapped is removed', (t, p) async {
      final dir = await _saveOrder(t, _rtClaim, CaptureMode.rt, awb: _awb, verdict: QCVerdict.damaged, sides: _claimSides);
      // Put in by hand on the office PC, from a folder with a misread Order ID.
      final own = '${_rtClaim}_RT_front.jpg';
      const second = '${_pk}_RT_front.jpg';
      File('${dir.path}/$second').writeAsBytesSync(sampleJpeg(2));
      await _openGallery(t);
      await _tap(t, find.text(_rtClaim), const Duration(seconds: 2));
      final change = find.byTooltip('Change Product front');
      expect(change, findsNWidgets(2));
      await _tap(t, change.at(([own, second]..sort()).indexOf(second)));
      await _tap(t, find.text('Remove photo'));
      await _tap(t, find.text('Remove'));
      await _until(t, find.text('Product front removed'));
      expect(File('${dir.path}/$second').existsSync(), isFalse);
      expect(File('${dir.path}/$own').existsSync(), isTrue);
    });

    _gallery('a photo that could not be stored is not lost: Try again stores the same one', (t, p) async {
      final dir = await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      // Nothing can be written where the photo belongs.
      final blocker = Directory('${dir.path}/${_pk}_PK_back.jpg')..createSync();
      await _tap(t, find.text('Add photo'), const Duration(seconds: 2));
      await _shoot(t);
      await _until(t, find.text('Try again'));
      await t.run(const Duration(milliseconds: 500)); // it slides in
      expect(find.textContaining('Nothing was changed'), findsOneWidget);
      expect(p.cache.listSync().where((f) => f.path.endsWith('.jpg')), hasLength(1));

      blocker.deleteSync();
      await t.tap(find.text('Try again'));
      await _until(t, find.text('Product back added'));
      expect(File('${dir.path}/${_pk}_PK_back.jpg').existsSync(), isTrue);
      expect(find.text('Add photo'), findsNothing);
    });

    _gallery('says so when a photo is changed but the details file is not', (t, p) async {
      final dir = await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      // The details can no longer be written.
      File('${dir.path}/${_pk}_meta.json').deleteSync();
      Directory('${dir.path}/${_pk}_meta.json').createSync();
      await _tap(t, find.byTooltip('Change Product back'));
      await _tap(t, find.text('Remove photo'));
      await _tap(t, find.text('Remove'));
      await _until(t, find.textContaining('Product back removed, but the details file'));
      expect(File('${dir.path}/${_pk}_PK_back.jpg').existsSync(), isFalse);
      expect(find.text('Add photo'), findsOneWidget);
    });

    _gallery('photos open full screen; a double tap zooms where it lands', (t, p) async {
      await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await _tap(t, find.bySemanticsLabel('Open Product front'));
      expect(find.text('Product front  1 / 2'), findsOneWidget);

      double scale() => t
          .widgetList<InteractiveViewer>(find.byType(InteractiveViewer))
          .map((v) => v.transformationController?.value.getMaxScaleOnAxis() ?? 1)
          .reduce((a, b) => a > b ? a : b);
      Future<void> doubleTap() async {
        await t.tapAt(const Offset(100, 300));
        await t.pump(const Duration(milliseconds: 80));
        await t.tapAt(const Offset(100, 300));
        await t.run();
      }

      await doubleTap();
      expect(scale(), closeTo(2.5, 0.01));
      // Zoomed in, a finger moves the photo and not the page.
      await t.dragFrom(const Offset(300, 400), const Offset(-250, 0));
      await t.run();
      expect(find.text('Product front  1 / 2'), findsOneWidget);
      await doubleTap();
      expect(scale(), closeTo(1, 0.01));
      await t.dragFrom(const Offset(300, 400), const Offset(-250, 0));
      await t.run();
      expect(find.text('Product back  2 / 2'), findsOneWidget);
      await _tap(t, find.byTooltip('Close'));
      expect(find.text('Edit details'), findsOneWidget);
    });

    _gallery('a side can be changed: the two photos change places', (t, p) async {
      final dir = await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      final front = File('${dir.path}/${_pk}_PK_front.jpg').readAsBytesSync();
      final back = File('${dir.path}/${_pk}_PK_back.jpg').readAsBytesSync();
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await _tap(t, find.byTooltip('Change Product front'));
      await _tap(t, find.text('Change side'));
      await _tap(t, find.text('Product back').last, const Duration(seconds: 2));
      await _until(t, find.text('Product back and Product front changed places'));
      expect(File('${dir.path}/${_pk}_PK_front.jpg').readAsBytesSync(), back);
      expect(File('${dir.path}/${_pk}_PK_back.jpg').readAsBytesSync(), front);
    });

    _gallery('details are edited in one sheet, which asks before throwing changes away', (t, p) async {
      await _saveOrder(t, _rtClaim, CaptureMode.rt, awb: _awb, verdict: QCVerdict.damaged, sides: _claimSides);
      await _openGallery(t);
      await _tap(t, find.text(_rtClaim), const Duration(seconds: 2));
      await _tap(t, find.text('Edit details'));

      final order = find.byKey(const ValueKey('edit_order_field'));
      RfButton save() => t.widget(find.widgetWithText(RfButton, 'Save'));

      await t.enterText(order, '171-4207358-0619421');
      await t.run();
      await _back(t);
      expect(find.text('Discard your changes?'), findsOneWidget);
      await _tap(t, find.text('Keep editing'));

      // Another verdict needs its own reason; an AWB that is too short is refused.
      await _tap(t, find.widgetWithText(RfChip, 'Different'));
      expect(save().onPressed, isNull);
      await _tap(t, find.widgetWithText(RfChip, subReasonName(QCVerdict.different.subReasonChoices.first)));
      expect(save().onPressed, isNotNull);
      await t.enterText(find.byKey(const ValueKey('edit_awb_field')), '12345');
      await t.run();
      expect(save().onPressed, isNull);
      await t.enterText(find.byKey(const ValueKey('edit_awb_field')), '420615738999');
      await t.run();
      await _tap(t, find.text('Save'), const Duration(seconds: 3));

      await _until(t, find.text('Details saved'));
      expect(find.text('171-4207358-0619421'), findsOneWidget);
      expect(find.text('420615738999'), findsOneWidget);
      expect(find.text('Different'), findsOneWidget);
      expect(Directory('${p.orders.path}/$_rtClaim-RT').existsSync(), isFalse);
      final meta = jsonDecode(File('${p.orders.path}/171-4207358-0619421-RT/171-4207358-0619421_meta.json').readAsStringSync()) as Map;
      expect(meta['awb_number'] ?? meta['awb'], '420615738999');
    });

    _gallery('an Order ID that is taken is refused without touching either order', (t, p) async {
      await _saveOrder(t, _rtClaim, CaptureMode.rt, awb: _awb, verdict: QCVerdict.ok);
      await _saveOrder(t, _rtOk, CaptureMode.rt, awb: '900000000001', verdict: QCVerdict.ok);
      await _openGallery(t);
      await _tap(t, find.text(_rtClaim), const Duration(seconds: 2));
      await _tap(t, find.text('Edit details'));
      await t.enterText(find.byKey(const ValueKey('edit_order_field')), _rtOk);
      await t.run();
      await _tap(t, find.text('Save'), const Duration(seconds: 2));
      await _until(t, find.textContaining('already saved as $_rtOk'));
      expect(Directory('${p.orders.path}/$_rtClaim-RT').existsSync(), isTrue);
    });

    _gallery('the video stops when something opens on top of it', (t, p) async {
      final player = _CountingPlayer();
      VideoPlayerPlatform.instance = player;
      await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await t.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await t.run();
      expect(player.plays, 1);
      final pauses = player.pauses;
      await _tap(t, find.bySemanticsLabel('Open Product front'));
      expect(player.pauses, greaterThan(pauses));
    });

    _gallery('a zoomed video that gets a new name does not leave the page stuck', (t, p) async {
      await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      ScrollPhysics? physics() =>
          t.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).physics;
      t.widget<RfVideoPlayer>(find.byType(RfVideoPlayer)).onZoomChanged!(true);
      await t.pump();
      expect(physics(), isA<NeverScrollableScrollPhysics>());

      await _tap(t, find.text('Edit details'));
      await t.enterText(find.byKey(const ValueKey('edit_order_field')), '407-3312478-1190736');
      await t.run();
      await _tap(t, find.text('Save'), const Duration(seconds: 2));
      await _until(t, find.text('Details saved'));
      expect(physics(), isNot(isA<NeverScrollableScrollPhysics>()));
    });

    _gallery('looking at the time without changing it is not a change', (t, p) async {
      await _saveOrder(t, _pk, CaptureMode.pk);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await _tap(t, find.text('Edit details'));
      await _tap(t, find.text('Filmed on'));
      await _tap(t, find.text('OK')); // the day
      await _tap(t, find.text('OK')); // the time
      await _back(t);
      expect(find.text('Discard your changes?'), findsNothing);
      expect(find.byKey(const ValueKey('edit_order_field')), findsNothing);
    });

    _gallery('Back while the next camera is getting ready does not leave the order', (t, p) async {
      await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await _tap(t, find.text('Add photo'), const Duration(seconds: 2));
      expect(find.byType(PhotoCaptureScreen), findsOneWidget);
      await t.binding.handlePopRoute(); // cancel
      // The screen has slid away, the phone has not let go of the camera yet.
      for (var i = 0; i < 40 && find.byType(PhotoCaptureScreen, skipOffstage: false).evaluate().isNotEmpty; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(PhotoCaptureScreen, skipOffstage: false), findsNothing);
      await t.tap(find.text('Add photo'));
      await t.pump();
      await t.binding.handlePopRoute();
      await t.run(const Duration(seconds: 2));
      expect(find.byType(PhotoCaptureScreen), findsOneWidget);
      await _back(t);
      expect(find.text('Edit details'), findsOneWidget);
    });

    _gallery('deleted while a photo was opened on top, it still closes', (t, p) async {
      await _saveOrder(t, _pk, CaptureMode.pk, sides: [PhotoSide.front, PhotoSide.back]);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      final gate = _holdMediaStore('deleteFile');
      await _tap(t, find.byTooltip('More'));
      await _tap(t, find.text('Delete order'));
      await _tap(t, find.text('Delete'));
      await _tap(t, find.bySemanticsLabel('Open Product front'));
      expect(find.byTooltip('Close'), findsOneWidget);
      gate.complete();
      await _until(t, find.text('Order deleted'));
      await t.run();
      expect(find.byTooltip('Close'), findsNothing);
      expect(find.text('Gallery'), findsOneWidget);
      expect(find.text('No saved orders'), findsOneWidget);
    });

    testWidgets('the menu button that is off opens nothing', (t) async {
      await t.pumpWidget(MaterialApp(
        theme: buildRfTheme(),
        home: Scaffold(
          body: Center(
            child: OverflowMenu(
              enabled: false,
              entries: [(icon: Icons.delete, label: 'Delete draft', danger: true, run: () {})],
            ),
          ),
        ),
      ));
      await t.tap(find.byIcon(Icons.more_vert_rounded));
      await t.pumpAndSettle();
      expect(find.text('Delete draft'), findsNothing);
    });

    _gallery('deleting it takes its card off the list', (t, p) async {
      await _saveThree(t);
      await _openGallery(t);
      await _tap(t, find.text(_pk), const Duration(seconds: 2));
      await _tap(t, find.byTooltip('More'));
      await _tap(t, find.text('Delete order'));
      expect(find.textContaining('the video, 2 photos'), findsOneWidget);
      await _tap(t, find.text('Delete'), const Duration(seconds: 2));
      await _until(t, find.text('Order deleted'));
      expect(find.text(_pk), findsNothing);
      expect(find.text(_rtClaim), findsOneWidget);
      expect(Directory('${p.orders.path}/$_pk-PK').existsSync(), isFalse);
    });
  });

  group('a draft', () {
    void video(FakePhone p, String name, {bool cutOff = false}) {
      p.drafts.createSync(recursive: true);
      File('${p.drafts.path}/$name').writeAsBytesSync(sampleVideo(70000, cutOff: cutOff));
    }

    _gallery('its button keeps clear of the three buttons of the phone', (t, p) async {
      video(p, FileNamingService.draftVideoName(CaptureMode.pk, DateTime.now(), 'sdraft0001'));
      final bar = FakeViewPadding(bottom: 48 * t.view.devicePixelRatio);
      t.view.padding = bar;
      t.view.viewPadding = bar;
      await _openGallery(t, drafts: true);
      await _tap(t, find.text('Packing draft'), const Duration(seconds: 2));
      final screen = t.view.physicalSize.height / t.view.devicePixelRatio;
      final button = t.getRect(find.widgetWithText(RfButton, 'Finish and save'));
      expect(screen - 48 - button.bottom, greaterThanOrEqualTo(12));
    });

    _gallery('of a packing: photos first, then the label, then it is an order', (t, p) async {
      video(p, FileNamingService.draftVideoName(CaptureMode.pk, DateTime.now(), 'sdraft0001'));
      await _openGallery(t, drafts: true);
      await _tap(t, find.text('Packing draft'), const Duration(seconds: 2));
      expect(find.text('Add photo'), findsNWidgets(2));

      await _tap(t, find.text('Finish and save'), const Duration(seconds: 2));
      await _until(t, find.text('Product front (1 of 2)'));
      expect(p.camera.open, hasLength(1));
      await _shoot(t);
      await _until(t, find.text('Product back (2 of 2)'));
      await t.run();
      // The first camera screen is gone completely before the next one opens.
      expect(p.camera.open, hasLength(1));
      await _shoot(t);
      await _until(t, find.byType(BarcodeSavePopup));
      // The scanner reports the label again and again while it sees it.
      final save = find.descendant(
        of: find.byType(BarcodeSavePopup),
        matching: find.byWidgetPredicate(
            (w) => w is RfButton && w.variant == RfButtonVariant.primary && w.onPressed != null),
      );
      for (var i = 0; i < 30 && save.evaluate().isEmpty; i++) {
        p.scanner.emit([_pk]);
        await t.run(const Duration(milliseconds: 500));
      }
      await t.tap(save);

      await _until(t, find.textContaining('Saved $_pk'));
      await _until(t, find.text('No drafts'));
      expect(find.byType(BarcodeSavePopup), findsNothing);
      final dir = '${p.orders.path}/$_pk-PK';
      for (final name in ['PK.mp4', 'PK_front.jpg', 'PK_back.jpg', 'meta.json']) {
        expect(File('$dir/${_pk}_$name').existsSync(), isTrue, reason: name);
      }
      expect(_draftFiles(p), isEmpty);
    });

    _gallery('breaking off keeps the photos taken so far', (t, p) async {
      video(p, FileNamingService.draftVideoName(CaptureMode.pk, DateTime.now(), 'sdraft0001'));
      await _openGallery(t, drafts: true);
      await _tap(t, find.text('Packing draft'), const Duration(seconds: 2));
      await _tap(t, find.text('Finish and save'), const Duration(seconds: 2));
      await _shoot(t);
      await _until(t, find.text('Product back (2 of 2)'));
      await _back(t); // out of the second camera
      await _until(t, find.text('Finish and save'));
      expect(find.byType(BarcodeSavePopup), findsNothing);
      expect(find.text('Add photo'), findsOneWidget);
      expect(_draftFiles(p), hasLength(2));
    });

    _gallery('while it is being saved nothing else can touch it', (t, p) async {
      video(p, FileNamingService.draftVideoName(CaptureMode.rt, DateTime.now(), 'sdraft0001'));
      await _openGallery(t, drafts: true);
      await _tap(t, find.text('Return draft'), const Duration(seconds: 2));
      expect(_button(t, 'More').onPressed, isNotNull);
      await _tap(t, find.text('Finish and save'));
      expect(find.byType(VerdictBottomSheet), findsOneWidget);
      // Behind the sheet everything is off.
      bool saving() => t.widget<RfButton>(find.widgetWithText(RfButton, 'Finish and save')).busy;
      expect(_button(t, 'More').onPressed, isNull);
      expect(saving(), isTrue);
      expect(_draftFiles(p), hasLength(1));

      await _tap(t, find.text('Back to draft'));
      expect(_button(t, 'More').onPressed, isNotNull);
      expect(saving(), isFalse);
    });

    _gallery('nobody knows the mode of asks, and keeps the answer in the file name', (t, p) async {
      video(p, 'RECOVERED_2026-12-20_10-15-00_abc123.mp4', cutOff: true);
      await _openGallery(t, drafts: true);
      expect(find.text('Cut off'), findsOneWidget);
      await _tap(t, find.text('Recovered video'), const Duration(seconds: 2));
      expect(find.textContaining('This video cannot be played'), findsOneWidget);

      await _tap(t, find.text('Finish and save'));
      expect(find.text('Packing or return?'), findsOneWidget);
      await _tap(t, find.text('Cancel'));
      expect(_draftFiles(p).single, 'RECOVERED_2026-12-20_10-15-00_abc123.mp4');

      await _tap(t, find.text('Finish and save'));
      await _tap(t, find.text('Return'), const Duration(seconds: 2));
      final name = _draftFiles(p).single;
      expect(name, startsWith('RT_RECOVERED_2026-12-20_10-15-00_s'));

      // A video that plays nowhere is saved only on purpose.
      await _until(t, find.text('Save without a playable video?'));
      await _tap(t, find.text('Cancel'));
      expect(find.byType(VerdictBottomSheet), findsNothing);

      // A wrong answer can be put right.
      await _tap(t, find.byTooltip('More'));
      await _tap(t, find.text('Change to packing'));
      await _until(t, find.text('Now a packing'));
      expect(_draftFiles(p).single, startsWith('PK_RECOVERED_2026-12-20_10-15-00_s'));
      expect(find.text('Add photo'), findsNWidgets(2));
    });

    _gallery('saved while a photo was opened on top, it still closes', (t, p) async {
      video(p, FileNamingService.draftVideoName(CaptureMode.pk, DateTime.now(), 'sdraft0001'));
      await t.runAsync(() async {
        for (final side in [PhotoSide.front, PhotoSide.back]) {
          final shot = File('${p.cache.path}/x_${side.name}.jpg')..writeAsBytesSync(sampleJpeg(side.index));
          await LocalStorageService().saveDraftPhoto(shot, CaptureMode.pk, side, tag: 'sdraft0001');
        }
      });
      await _openGallery(t, drafts: true);
      await _tap(t, find.text('Packing draft'), const Duration(seconds: 2));
      await _tap(t, find.text('Finish and save'), const Duration(seconds: 2));
      await _until(t, find.byType(BarcodeSavePopup));
      final save = find.descendant(
        of: find.byType(BarcodeSavePopup),
        matching: find.byWidgetPredicate(
            (w) => w is RfButton && w.variant == RfButtonVariant.primary && w.onPressed != null),
      );
      for (var i = 0; i < 30 && save.evaluate().isEmpty; i++) {
        p.scanner.emit([_pk]);
        await t.run(const Duration(milliseconds: 500));
      }
      final gate = _holdMediaStore('scanFile');
      await t.tap(save);
      await t.run(const Duration(seconds: 2));
      expect(find.byType(BarcodeSavePopup), findsNothing);
      await _tap(t, find.bySemanticsLabel('Open Product front'));
      expect(find.byTooltip('Close'), findsOneWidget);
      gate.complete();
      await _until(t, find.textContaining('Saved $_pk'));
      await t.run();
      expect(find.byTooltip('Close'), findsNothing);
      expect(find.text('Finish and save'), findsNothing);
      await _until(t, find.text('No drafts'));
    });

    _gallery('of an unknown kind is called a recovered video when it is deleted', (t, p) async {
      video(p, 'RECOVERED_2026-12-20_10-15-00_abc123.mp4');
      await _openGallery(t, drafts: true);
      await _tap(t, find.byTooltip('Delete draft'));
      expect(find.textContaining('Recovered video, '), findsOneWidget);
      expect(find.textContaining('Packing or return?'), findsNothing);
    });

    _gallery('is deleted from its card after a question', (t, p) async {
      final logged = <String>[];
      final log = ActivityLogService.written.listen(logged.add);
      addTearDown(log.cancel);
      video(p, FileNamingService.draftVideoName(CaptureMode.rt, DateTime.now(), 'sdraft0001'));
      await _openGallery(t, drafts: true);
      await _tap(t, find.byTooltip('Delete draft'));
      await _tap(t, find.text('Cancel'));
      expect(_draftFiles(p), hasLength(1));
      await _tap(t, find.byTooltip('Delete draft'));
      await _tap(t, find.text('Delete'), const Duration(seconds: 2));
      await _until(t, find.text('Draft deleted'));
      await _until(t, find.text('No drafts'));
      expect(_draftFiles(p), isEmpty);
      expect(logged, contains('draft_deleted'));
    });
  });

  test('an order is found by its ids and knows what a claim still needs', () {
    SavedOrder order(String mode, String? verdict, List<String> sides) => SavedOrder.fromMap({
          'orderId': '$_rtClaim-${mode.toUpperCase()}',
          'bareOrderId': _rtClaim,
          'mode': mode,
          'folderPath': '/o',
          'videoPath': null,
          'photoPaths': [for (final s in sides) '/o/${_rtClaim}_${mode.toUpperCase()}_$s.jpg'],
          'metaPath': null,
          'modifiedAt': '2026-12-23T10:00:00.000',
          'sizeBytes': 1,
          'awb': _awb,
          'verdict': verdict,
          'startedAt': null,
          'remarks': null,
          'previousTakes': const <Map<String, dynamic>>[],
        });
    final claim = order('rt', 'damaged', ['label', 'front', 'contents']);
    expect(claim.isClaim, isTrue);
    expect(claim.missingSides, [PhotoSide.back]);
    expect(claim.photos.map((p) => p.side), [PhotoSide.contents, PhotoSide.front, PhotoSide.label]);
    expect(claim.matches('-'), isTrue);
    expect(claim.matches('0619420 5'), isFalse, reason: 'the two ids are not one number');
    expect(order('rt', 'ok', []).isClaim, isFalse);
    expect(order('rt', 'ok', []).missingSides, isEmpty);
    expect(order('pk', null, ['front']).missingSides, [PhotoSide.back]);
  });

  test('days have names', () {
    final now = DateTime.now();
    expect(dayLabel(now), 'Today');
    expect(dayLabel(DateTime(now.year, now.month, now.day - 1, 23, 59)), 'Yesterday');
    expect(dayLabel(DateTime(2021, 3, 5)), '5 Mar 2021');
  });

  testWidgets('a photo that is replaced on disk is decoded again', (t) async {
    Widget photo() => MaterialApp(home: GalleryPhoto('/nowhere.jpg', key: UniqueKey(), cacheWidth: 100));
    Key key() => t.widget<Image>(find.byType(Image)).key!;
    await t.pumpWidget(photo());
    final before = key();
    photosChanged();
    await t.pumpWidget(photo());
    expect(key(), isNot(before));
  });
}

/// Takes a photo on the open camera screen and uses it.
Future<void> _shoot(WidgetTester t) async {
  final shutter = find.bySemanticsLabel(RegExp('^Take photo'));
  await _until(t, shutter);
  await t.run(); // the camera behind it
  await t.tap(shutter);
  await _until(t, find.text('Use photo'));
  await t.tap(find.text('Use photo'));
  await t.run();
}
