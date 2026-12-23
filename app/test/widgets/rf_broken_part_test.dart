import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/widgets/rf_feedback.dart';

void main() {
  // It stands in for whatever failed, wherever that was: no MaterialApp, no
  // Directionality, any size.
  for (final (where, around) in <(String, Widget Function(Widget))>[
    ('the whole screen', (w) => w),
    ('a tiny box', (w) => Align(alignment: Alignment.topLeft, child: SizedBox(width: 8, height: 8, child: w))),
    (
      'a list without a height',
      (w) => Directionality(
            textDirection: TextDirection.ltr,
            child: SingleChildScrollView(child: Column(children: [w, w])),
          )
    ),
  ]) {
    testWidgets('builds as $where', (t) async {
      await t.pumpWidget(around(const RfBrokenPart()));
      expect(t.takeException(), isNull);
      expect(find.textContaining('could not be shown'), findsWidgets);
    });
  }
}
