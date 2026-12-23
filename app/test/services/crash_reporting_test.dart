import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/services/crash_reporting.dart';
import 'package:repairfully_camera/utils/activity_log_model.dart';

import '../support/fake_platforms.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FakePhone.install();
    ActivityLogService.resetForTest();
    CrashReporting.resetForTest();
  });
  tearDown(ActivityLogService.resetForTest);

  Future<List<ActivityEvent>> errors() async {
    await ActivityLogService.log(event: 'end'); // behind everything queued so far
    return [
      for (final line in const LineSplitter().convert(await ActivityLogService.readDay(DateTime.now())))
        if (parseActivityLine(line) case final e when e.event == 'app_error') e,
    ];
  }

  test('an error nobody caught is in the activity log once, with its place in our code', () async {
    final stack = StackTrace.fromString(
      '#0      State.setState (package:flutter/src/widgets/framework.dart:1234:9)\n'
      '#1      _HomeScreenState._load (package:repairfully_camera/screens/home_screen.dart:120:5)\n',
    );
    for (var frame = 0; frame < 60; frame++) {
      CrashReporting.noteUncaught(StateError('No element\nsecond line'), stack);
    }
    final e = (await errors()).single;
    expect(e.extra['error'], 'Bad state: No element');
    expect(e.extra['at'], 'screens/home_screen.dart:120:5');
  });

  test('without a stack it still says what went wrong', () async {
    CrashReporting.noteUncaught('boom', null);
    expect((await errors()).single.extra, {'error': 'boom'});
  });

  test('errors that keep changing cannot flood the log', () async {
    for (var i = 0; i < 200; i++) {
      CrashReporting.noteUncaught('boom $i', null);
    }
    expect(await errors(), hasLength(20));
  });
}
