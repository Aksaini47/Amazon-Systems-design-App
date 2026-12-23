import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/services/dnd_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_platforms.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakePhone phone;
  setUp(() => phone = FakePhone.install());

  test('silent for a recording, then back to what it was', () async {
    phone.dndFilter = DndService.filterPriority;
    expect(await DndService.silence(), isTrue);
    expect(phone.dndFilter, DndService.filterNone);
    expect(await DndService.restore(), isTrue);
    expect(phone.dndFilter, DndService.filterPriority);
    expect(await DndService.restore(), isFalse, reason: 'nothing left to put back');
  });

  test('a recording that ended in a crash: the next start still puts it back', () async {
    await DndService.silence();
    // The app dies and starts again; only what was written to disk is left.
    expect((await SharedPreferences.getInstance()).getInt('dnd_restore_to'), DndService.filterAll);
    // Recording again first must not take the leftover silence for the
    // operator's own setting.
    await DndService.silence();
    await DndService.restore();
    expect(phone.dndFilter, DndService.filterAll);
  });

  test('a level set by hand meanwhile is left alone', () async {
    await DndService.silence();
    phone.dndFilter = DndService.filterPriority;
    await DndService.restore();
    expect(phone.dndFilter, DndService.filterPriority);
  });

  test('silent already, by the operator\'s own choice: stays silent', () async {
    phone.dndFilter = DndService.filterNone;
    await DndService.silence();
    await DndService.restore();
    expect(phone.dndFilter, DndService.filterNone);
  });

  test('stop right after start: the phone never stays silent', () async {
    final a = DndService.silence();
    final b = DndService.restore();
    await Future.wait([a, b]);
    expect(phone.dndFilter, DndService.filterAll);
  });

  test('without access nothing is touched', () async {
    phone.dndGranted = false;
    expect(await DndService.silence(), isFalse);
    expect(phone.dndFilter, DndService.filterAll);
    expect(await DndService.restore(), isFalse);
  });
}
