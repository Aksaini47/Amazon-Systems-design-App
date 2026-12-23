import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:repairfully_camera/services/activity_log_service.dart';
import 'package:repairfully_camera/utils/activity_log_model.dart';

import '../support/fake_platforms.dart';

/// The card stops answering.
class _HungPathProvider extends PathProviderPlatform {
  @override
  Future<String?> getApplicationDocumentsPath() => Completer<String?>().future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePhone phone;
  setUp(() {
    phone = FakePhone.install();
    ActivityLogService.resetForTest();
  });
  tearDown(ActivityLogService.resetForTest);

  Directory logs() => Directory('${phone.docs.path}/RepairFully/logs');
  Future<List<String>> today() async => const LineSplitter().convert(await ActivityLogService.readDay(DateTime.now()));

  test('lines written at the same moment all land, whole and in order', () async {
    await Future.wait([
      for (var i = 0; i < 40; i++) ActivityLogService.log(event: 'video_start', extra: {'n': '$i'}),
    ]);
    final lines = await today();
    expect(lines.map((l) => parseActivityLine(l).extra['n']), [for (var i = 0; i < 40; i++) '$i']);
  });

  test('a line break or a " | " inside a value cannot forge another field or line', () {
    final line = ActivityLogService.formatLine(
      now: DateTime(2026, 12, 2, 10),
      event: 'photo_failed',
      orderId: '402-1234567-7654321\n',
      extra: const {'error': 'no space\r\n2026-12-02 10:00:01 | event=shipment_saved'},
    );
    expect(line, isNot(contains('\n')));
    final e = parseActivityLine(line);
    expect(e.event, 'photo_failed');
    expect(e.orderId, '402-1234567-7654321');
    expect(e.extra['error'], startsWith('no space 2026-12-02 10:00:01 / event=shipment_saved'));
    expect(line.split(' | '), hasLength(4));
  });

  test('a very long value is cut', () {
    final line = ActivityLogService.formatLine(now: DateTime(2026, 12, 2), event: 'e', extra: {'error': 'x' * 5000});
    final value = parseActivityLine(line).extra['error']!;
    expect(value.length, ActivityLogService.maxValueLength);
    expect(value, endsWith('…'));
  });

  test('a half-written character does not make the day unreadable', () async {
    await ActivityLogService.log(event: 'video_start');
    final file = logs().listSync().whereType<File>().single;
    file.writeAsBytesSync([...utf8.encode('bad '), 0xE2, 0x80, 0x0A], mode: FileMode.append);
    await ActivityLogService.log(event: 'video_stop');

    final lines = await today();
    expect(lines.first, contains('event=video_start'));
    expect(lines.last, contains('event=video_stop'));
    expect(await ActivityLogService.exportAllText(), contains('event=video_stop'));
  });

  test('old days are removed once per app run, not on every line', () async {
    logs().createSync(recursive: true);
    File old(String day) => File('${logs().path}/activity_$day.txt')..writeAsStringSync('x\n');
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

    final first = old('2020-01-01');
    await ActivityLogService.log(event: 'app_open');
    await settle();
    expect(first.existsSync(), isFalse);

    final second = old('2020-01-02');
    await ActivityLogService.log(event: 'video_start');
    await settle();
    expect(second.existsSync(), isTrue);
  });

  test('a card that stops answering holds the caller only briefly, and later lines are written', () async {
    final working = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _HungPathProvider();
    ActivityLogService.writeTimeout = const Duration(milliseconds: 80);
    ActivityLogService.callerPatience = const Duration(milliseconds: 40);

    final watch = Stopwatch()..start();
    await ActivityLogService.log(event: 'video_start');
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));

    PathProviderPlatform.instance = working;
    ActivityLogService.callerPatience = const Duration(seconds: 2);
    await ActivityLogService.log(event: 'video_stop');
    expect((await today()).single, contains('event=video_stop'));
  });

  test('a log that cannot be written never throws', () async {
    // A file where the log folder should be.
    File('${phone.docs.path}/RepairFully').writeAsStringSync('not a folder');
    await expectLater(ActivityLogService.log(event: 'video_start'), completes);
  });
}
