import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/models/capture_session.dart';
import 'package:repairfully_camera/screens/home_screen.dart';
import 'package:repairfully_camera/screens/live_capture_screen.dart';
import 'package:repairfully_camera/screens/local_gallery_screen.dart';
import 'package:repairfully_camera/screens/settings_screen.dart';
import 'package:repairfully_camera/screens/trial_expired_screen.dart';
import 'package:repairfully_camera/screens/trial_gate.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/file_naming_service.dart';
import 'package:repairfully_camera/services/trial_service.dart';
import 'package:repairfully_camera/theme/rf_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');

TestDefaultBinaryMessenger get _messenger => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

// The numbers Permission has in the plugin.
const _camera = 1, _microphone = 7, _files = 22;

/// Every permission is refused, except the ones in [granted]. Those in
/// [willing] are given when the app asks. Returns what it has asked for, with
/// 'settings' for the page of the app in the phone settings.
List<Object> _refuse({Set<int> granted = const {}, Set<int> willing = const {}}) {
  final asked = <Object>[];
  final given = {...granted};
  int status(int permission) => given.contains(permission) ? 1 : 0;
  _messenger.setMockMethodCallHandler(_permissions, (call) async {
    switch (call.method) {
      case 'checkPermissionStatus':
        return status(call.arguments as int);
      case 'requestPermissions':
        final wanted = (call.arguments as List).cast<int>();
        asked.addAll(wanted);
        given.addAll(wanted.where(willing.contains));
        return {for (final p in wanted) p: status(p)};
      case 'openAppSettings':
        asked.add('settings');
        return true;
    }
    return null;
  });
  return asked;
}

Future<void> _open(WidgetTester t, [Widget home = const HomeScreen()]) async {
  t.view.physicalSize = const Size(1080, 2340);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: home));
  await t.run(const Duration(seconds: 6));
}

/// Unmounts everything, so no screen timer outlives the test.
Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.run();
}

File _draft(FakePhone phone, CaptureMode mode, DateTime at, String tag) {
  phone.drafts.createSync(recursive: true);
  return File('${phone.drafts.path}/${FileNamingService.draftVideoName(mode, at, tag)}')
    ..writeAsBytesSync(sampleVideo(70000));
}

final _captureScreens = find.byType(LiveCaptureScreen, skipOffstage: false);

/// Permission checks, the storage write test (real files, one step each) and
/// the screen change.
const _opening = Duration(seconds: 5);

/// Home screen: just the two mode buttons. There is no account choice here -
/// the account is a placeholder in meta.json for the office-PC script.
void main() {
  testWidgets('two buttons: PK Mode and RT Mode, no account buttons, nothing else when nothing waits', (t) async {
    FakePhone.install();
    await _open(t);

    expect(find.text('PK Mode'), findsOneWidget);
    expect(find.text('RT Mode'), findsOneWidget);
    expect(find.textContaining('Badeja'), findsNothing);
    expect(find.textContaining('MobiFix'), findsNothing);
    expect(find.textContaining('to finish'), findsNothing);
    expect(find.textContaining('Today:'), findsNothing);
    await _close(t);
  });

  testWidgets('waiting drafts: badge and card, which opens Gallery on Drafts; counted again on return', (t) async {
    final phone = FakePhone.install();
    final first = _draft(phone, CaptureMode.rt, DateTime(2026, 12, 20, 10), 'sdraft0001');
    final second = _draft(phone, CaptureMode.pk, DateTime(2026, 12, 21, 11), 'sdraft0002');
    await _open(t);

    expect(find.text('2 drafts to finish'), findsOneWidget);
    expect(find.text('2'), findsOneWidget, reason: 'badge on the gallery icon');

    await t.tap(find.text('2 drafts to finish'));
    await t.run(const Duration(seconds: 2));
    expect(t.widget<LocalGalleryScreen>(find.byType(LocalGalleryScreen)).startOnDrafts, isTrue);

    first.deleteSync();
    second.deleteSync();
    Navigator.of(t.element(find.byType(LocalGalleryScreen))).pop();
    await t.run(const Duration(seconds: 6));
    expect(find.textContaining('to finish'), findsNothing);
    await _close(t);
  });

  testWidgets('a save that ends after its camera screen was left is counted', (t) async {
    final phone = FakePhone.install();
    await _open(t);
    expect(find.textContaining('to finish'), findsNothing);

    _draft(phone, CaptureMode.pk, DateTime(2026, 12, 21, 11), 'sdraft0003');
    await t.runAsync(() => ActivityLogService.log(event: 'draft_saved', mode: CaptureMode.pk));
    await t.run(const Duration(seconds: 3));
    expect(find.text('1 draft to finish'), findsOneWidget);

    await t.runAsync(() => ActivityLogService.log(event: 'shipment_saved', mode: CaptureMode.rt, orderId: 'a'));
    await t.run(const Duration(seconds: 3));
    expect(find.text('Today: 1 returned'), findsOneWidget);
    await _close(t);
  });

  testWidgets('today line counts each saved order once per mode', (t) async {
    FakePhone.install();
    await t.runAsync(() async {
      Future<void> log(String event, CaptureMode mode, String order) =>
          ActivityLogService.log(event: event, mode: mode, orderId: order);
      await log('shipment_saved', CaptureMode.pk, 'a');
      await log('shipment_saved', CaptureMode.pk, 'a');
      await log('draft_promoted', CaptureMode.rt, 'a');
      await log('shipment_saved', CaptureMode.rt, 'b');
      await log('camera_open', CaptureMode.pk, 'c');
    });
    await _open(t);

    expect(find.text('Today: 1 packed, 2 returned'), findsOneWidget);
    await _close(t);
  });

  testWidgets('two quick volume presses open one camera screen', (t) async {
    FakePhone.install();
    FakePhone.android14();
    await _open(t);

    await FakePhone.pressVolume(1);
    await FakePhone.pressVolume(2);
    await t.run(_opening);
    await t.waitFor(_captureScreens);
    expect(_captureScreens, findsOneWidget);
    await _close(t);
  });

  testWidgets('a failure while opening does not leave the buttons dead', (t) async {
    FakePhone.install(); // the SDK level cannot be read: the storage check throws
    await _open(t);

    await t.tap(find.text('PK Mode'));
    await t.run();
    expect(find.textContaining('Could not open'), findsOneWidget);
    expect(_captureScreens, findsNothing);

    FakePhone.android14();
    await t.tap(find.text('PK Mode'));
    await t.run(_opening);
    await t.waitFor(_captureScreens);
    expect(_captureScreens, findsOneWidget);
    expect(find.textContaining('Could not open'), findsNothing, reason: 'no message over the camera');
    await _close(t);
  });

  testWidgets('the first time it asks for camera, microphone and files, and for nothing else', (t) async {
    FakePhone.install();
    FakePhone.android14();
    final asked = _refuse(willing: {_camera, _microphone, _files});
    await _open(t);

    await t.tap(find.text('PK Mode'));
    await t.run(_opening);
    await t.waitFor(_captureScreens);
    expect(asked, [_camera, _microphone, _files]);
    expect(_captureScreens, findsOneWidget);
    await _close(t);
  });

  testWidgets('refused camera: message with Open settings, no camera screen', (t) async {
    FakePhone.install();
    FakePhone.android14();
    final asked = _refuse();
    await _open(t);

    await t.tap(find.text('PK Mode'));
    await t.run(_opening);

    expect(find.text('Allow the camera to record.'), findsOneWidget);
    expect(_captureScreens, findsNothing);
    await t.tap(find.text('Open settings'));
    await t.run();
    expect(asked, [_camera, 'settings']);
    await _close(t);
  });

  testWidgets('refused file access: the camera opens only when the folder takes files anyway', (t) async {
    final phone = FakePhone.install();
    final blocker = File('${phone.root.path}/not_a_folder')..writeAsStringSync('x');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('storage_path', blocker.path);
    FakePhone.android14();
    final asked = _refuse(granted: {_camera});
    await _open(t);

    await t.tap(find.text('RT Mode'));
    await t.run(_opening);
    expect(find.text('Allow file access so videos can be saved.'), findsOneWidget);
    expect(_captureScreens, findsNothing);
    await t.tap(find.text('Open settings'));
    await t.run();
    expect(asked, [_files, _files], reason: 'its own page, not the one of the app');

    await prefs.setString('storage_path', '${phone.root.path}/ok');
    await t.tap(find.text('RT Mode'));
    await t.run(_opening);
    await t.waitFor(_captureScreens);
    expect(_captureScreens, findsOneWidget);
    await _close(t);
  });

  testWidgets('older parcels are sent to the tracker while Home is in front, not next to the camera', (t) async {
    final phone = FakePhone.install()..connectTracker();
    void order(String key) => File('${phone.orders.path}/$key/x_meta.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"remarks":"old"}');
    order('402-1234567-1234567-RT');
    FakePhone.android14();
    await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const HomeScreen()));
    await t.run();
    await t.tap(find.text('RT Mode'));
    await t.run(_opening);
    await t.waitFor(_captureScreens);
    await t.run(const Duration(seconds: 12));
    expect(_captureScreens, findsOneWidget);
    expect(phone.trackedAs('parcel_record'), isEmpty);

    Navigator.of(t.element(_captureScreens)).pop();
    await t.run(const Duration(seconds: 7));
    await t.waitUntil(() => phone.trackedAs('parcel_record').isNotEmpty);
    expect(phone.trackedAs('parcel_record').single['order_id'], '402-1234567-1234567');
    await _close(t);
  });

  group('after an update', () {
    const lastBuild = 'shorebird_last_seen_build_v1';
    const older = {lastBuild: '2.1.0+13', 'shorebird_last_seen_patch_v1': 0};

    testWidgets('the message is short enough to leave the buttons in view', (t) async {
      FakePhone.install(prefs: older);
      t.view.physicalSize = const Size(1080, 2340);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const HomeScreen()));
      await t.run(const Duration(seconds: 2));

      final shown = t.widget<Text>(find.textContaining('App updated')).data!;
      expect(shown.length, lessThanOrEqualTo(160));
      await _close(t);
    });

    testWidgets('notes are not used up while a mode is opening', (t) async {
      FakePhone.install(prefs: older);
      // The permission question stays on screen, with Home still under it.
      _messenger.setMockMethodCallHandler(_permissions, (call) {
        if (call.method == 'requestPermissions') return Completer<Object?>().future;
        return Future<Object?>.value(0);
      });
      await t.pumpWidget(MaterialApp(theme: buildRfTheme(), home: const HomeScreen()));
      await t.pump();
      await t.tap(find.text('PK Mode'));
      await t.run(const Duration(seconds: 3));

      expect(find.textContaining('App updated'), findsNothing);
      expect((await SharedPreferences.getInstance()).getString(lastBuild), '2.1.0+13');
      await _close(t);
    });
  });

  group('storage folder that cannot be written', () {
    Future<void> openPk(WidgetTester t) async {
      final phone = FakePhone.install();
      final blocker = File('${phone.root.path}/not_a_folder')..writeAsStringSync('x');
      await (await SharedPreferences.getInstance()).setString('storage_path', blocker.path);
      FakePhone.android14();
      await _open(t);
      await t.tap(find.text('PK Mode'));
      await t.run(_opening);
      expect(find.text('Orders cannot be saved'), findsOneWidget);
      expect(_captureScreens, findsNothing);
    }

    testWidgets('Open anyway still records', (t) async {
      await openPk(t);
      await t.tap(find.text('Open anyway'));
      await t.run(_opening);
      await t.waitFor(_captureScreens);
      expect(_captureScreens, findsOneWidget);
      await _close(t);
    });

    testWidgets('Open settings goes to the storage section', (t) async {
      await openPk(t);
      await t.tap(find.text('Open settings'));
      await t.run(_opening);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.text('Storage location'), findsOneWidget);
      expect(_captureScreens, findsNothing);
      await _close(t);
    });
  });

  group('trial gate', () {
    const writtenAt = 'trial_cache_written_at_ms_v1';
    const blocked = 'trial_cached_blocked_v1';

    Future<TrialStatus> checkIn(Duration cacheAge) {
      SharedPreferences.setMockInitialValues({
        writtenAt: DateTime.now().subtract(cacheAge).millisecondsSinceEpoch,
        blocked: false,
      });
      return TrialService.checkIn(); // no Firebase here: the cache decides
    }

    test('offline grace ends after 72 hours and when the clock is set back', () async {
      expect((await checkIn(const Duration(hours: 1))).blocked, isFalse);
      expect((await checkIn(const Duration(minutes: -5))).blocked, isFalse, reason: 'normal clock correction');
      expect((await checkIn(const Duration(hours: 73))).blocked, isTrue);
      expect((await checkIn(const Duration(days: -2))).blocked, isTrue);
    });

    testWidgets('Try again runs the check again', (t) async {
      FakePhone.install();
      await _open(t, const TrialGate());
      expect(find.byType(TrialExpiredScreen), findsOneWidget);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(writtenAt, DateTime.now().millisecondsSinceEpoch);
      await prefs.setBool(blocked, false);
      await t.tap(find.text('Try again'));
      await t.run(const Duration(seconds: 6));

      expect(find.byType(HomeScreen), findsOneWidget);
      await _close(t);
    });
  });
}
