import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../utils/activity_log_model.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_fast_scroller.dart';
import '../widgets/rf_feedback.dart';

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "Wed, 14 Oct 2026".
String activityLongDay(DateTime d) => '${_weekdays[d.weekday - 1]}, ${d.day} ${_months[d.month - 1]} ${d.year}';

/// "Today" / "Yesterday" / "Wed, 14 Oct 2026".
String activityFriendlyDay(DateTime day, DateTime now) {
  if (DateUtils.isSameDay(day, now)) return 'Today';
  if (DateUtils.isSameDay(day, now.subtract(const Duration(days: 1)))) return 'Yesterday';
  return activityLongDay(day);
}

String _hhmm(DateTime? t) =>
    t == null ? '' : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String _hhmmss(DateTime? t) => t == null ? '' : '${_hhmm(t)}:${t.second.toString().padLeft(2, '0')}';

Color _outcomeColor(ActivityOutcome o) => switch (o) {
      ActivityOutcome.saved => RfColors.successLight,
      ActivityOutcome.draft => RfColors.amber,
      ActivityOutcome.problem => RfColors.errorText,
      ActivityOutcome.edited || ActivityOutcome.incomplete || ActivityOutcome.deleted => RfColors.textSecondary,
    };

String _outcomeLabel(ActivityOutcome o) => switch (o) {
      ActivityOutcome.saved => 'Saved',
      ActivityOutcome.draft => 'Draft',
      ActivityOutcome.problem => 'Problem',
      ActivityOutcome.edited => 'Edited',
      ActivityOutcome.incomplete => 'Not finished',
      ActivityOutcome.deleted => 'Deleted',
    };

IconData _outcomeIcon(ActivityOutcome o) => switch (o) {
      ActivityOutcome.saved => Icons.check_circle_rounded,
      ActivityOutcome.draft => Icons.edit_note_rounded,
      ActivityOutcome.problem => Icons.error_rounded,
      ActivityOutcome.edited => Icons.edit_rounded,
      ActivityOutcome.incomplete => Icons.hourglass_empty_rounded,
      ActivityOutcome.deleted => Icons.delete_outline_rounded,
    };

Color _severityColor(ActivitySeverity s) => switch (s) {
      ActivitySeverity.info => RfColors.textMuted,
      ActivitySeverity.success => RfColors.successLight,
      ActivitySeverity.warning => RfColors.amber,
      ActivitySeverity.error => RfColors.errorText,
    };

Widget _modeTag(String mode) => mode == 'RT' ? const RfTag.rt() : const RfTag.pk();

/// "QC: Damaged - Heavily damaged" for a group, or ''.
String _qcText(ActivityGroup g) {
  final main = activityQcName(g.qc);
  if (main.isEmpty) return '';
  final sub = activityQcSubName(g.qcSub);
  return sub.isEmpty ? main : '$main · $sub';
}

String _alnum(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

/// [text] with the part that answers [query] picked out. The query is matched
/// without hyphens / spaces / case, so `4071234567` lights up inside
/// `407-1234567-1234567`.
Widget _highlighted(String text, String query, TextStyle style, {int maxLines = 1}) {
  final q = _alnum(query);
  if (q.isEmpty) return Text(text, style: style, maxLines: maxLines, overflow: TextOverflow.ellipsis);

  final map = <int>[]; // alnum index -> index in text
  final buf = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final c = text[i].toLowerCase();
    if (RegExp(r'[a-z0-9]').hasMatch(c)) {
      buf.write(c);
      map.add(i);
    }
  }
  final at = buf.toString().indexOf(q);
  if (at < 0) return Text(text, style: style, maxLines: maxLines, overflow: TextOverflow.ellipsis);
  final from = map[at];
  final to = map[at + q.length - 1] + 1;
  return Text.rich(
    TextSpan(children: [
      TextSpan(text: text.substring(0, from)),
      TextSpan(
        text: text.substring(from, to),
        style: style.copyWith(
          color: RfColors.amber,
          fontWeight: FontWeight.w800,
          backgroundColor: RfColors.amber.withValues(alpha: 0.16),
        ),
      ),
      TextSpan(text: text.substring(to)),
    ]),
    style: style,
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
  );
}

// ─── Row sizes ───────────────────────────────────────────────────────────
//
// Every row has a size that is worked out up front, so the list knows its
// true length and the fast-scroll thumb lands where it says (the same idea as
// the raw view's measured rows, but nothing needs laying out: the rows are
// single-line and sized from the text scale).

int _appProblems(ActivityDayModel d) => d.system?.issueCount ?? 0;

bool _hasProblems(ActivityDayModel d) => d.problemCount > 0 || _appProblems(d) > 0;

class _Metrics {
  final TextScaler scaler;
  const _Metrics(this.scaler);

  static const double lineHeight = 1.3;
  static const double gap = 8;

  /// Height of one line of [size] text.
  double line(double size) => scaler.scale(size) * lineHeight;

  double get headerTitle => line(15);
  double get headerSummary => line(12);
  /// Days with problems say so on a second summary line.
  double headerExtent(ActivityDayModel d) => 16 + headerTitle + 4 + headerSummary * (_hasProblems(d) ? 2 : 1) + 8;

  /// An [RfTag]: 11 sp at 1.2, or its 13 dp icon, and 3 dp above and below.
  double get tagRow => math.max(13, scaler.scale(11) * 1.2) + 6;
  double get idRow => math.max(line(15), tagRow);
  double get problemRow => math.max(14, line(12));
  double get factRow => line(12);

  double cardExtent(ActivityGroup g) =>
      12 + idRow + 8 + tagRow + (g.issueCount > 0 ? 4 + problemRow : 0) + 4 + factRow + 12 + gap;

  double get systemExtent => math.max(48, 28 + line(13)) + gap;
}

sealed class _Row {
  final int day;
  const _Row(this.day);
}

class _HeaderRow extends _Row {
  const _HeaderRow(super.day);
}

class _GroupRow extends _Row {
  final ActivityGroup group;
  const _GroupRow(super.day, this.group);
}

class _SystemRow extends _Row {
  final ActivityGroup group;
  const _SystemRow(super.day, this.group);
}

class _Plan {
  final List<_Row> rows;
  final List<double> starts; // starts[i] = top of row i, last = total
  final List<int> dayFirstRow;

  _Plan(this.rows, this.starts, this.dayFirstRow);

  factory _Plan.of(List<ActivityDayModel> days, _Metrics m) {
    final rows = <_Row>[];
    final extents = <double>[];
    final dayFirstRow = <int>[];
    for (var d = 0; d < days.length; d++) {
      dayFirstRow.add(rows.length);
      rows.add(_HeaderRow(d));
      extents.add(m.headerExtent(days[d]));
      for (final g in days[d].groups) {
        rows.add(_GroupRow(d, g));
        extents.add(m.cardExtent(g));
      }
      final sys = days[d].system;
      if (sys != null) {
        rows.add(_SystemRow(d, sys));
        extents.add(m.systemExtent);
      }
    }
    final starts = List<double>.filled(rows.length + 1, 0);
    for (var i = 0; i < rows.length; i++) {
      starts[i + 1] = starts[i] + extents[i];
    }
    return _Plan(rows, starts, dayFirstRow);
  }

  double get total => starts.last;
  double extentAt(int i) => starts[i + 1] - starts[i];

  int rowAt(double offset) {
    var lo = 0;
    var hi = rows.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }
}

// ─── The list ────────────────────────────────────────────────────────────

/// The activity log as one card per order, grouped under each day, newest
/// first. Tap a card for its whole story; the raw lines stay under
/// "Technical details" in that sheet.
class ActivityOrdersView extends StatefulWidget {
  /// Already filtered by the search and the quick filters.
  final List<ActivityDayModel> days;
  final String query;
  final DateTime now;

  const ActivityOrdersView({super.key, required this.days, required this.query, required this.now});

  @override
  State<ActivityOrdersView> createState() => ActivityOrdersViewState();
}

class ActivityOrdersViewState extends State<ActivityOrdersView> {
  static const _padTop = 4.0;

  final ScrollController _scroll = ScrollController();
  _Plan? _plan;
  List<ActivityDayModel>? _planDays;
  TextScaler? _planScaler;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  _Plan _planFor(TextScaler scaler) {
    if (_plan == null || !identical(_planDays, widget.days) || _planScaler != scaler) {
      _plan = _Plan.of(widget.days, _Metrics(scaler));
      _planDays = widget.days;
      _planScaler = scaler;
    }
    return _plan!;
  }

  /// Scrolls to the day nearest to [day] (the log only has the days that had
  /// activity).
  void jumpToDay(DateTime day) {
    final plan = _plan;
    if (plan == null || widget.days.isEmpty || !_scroll.hasClients) return;
    var best = 0;
    var bestGap = const Duration(days: 100000);
    for (var i = 0; i < widget.days.length; i++) {
      final gap = widget.days[i].day.difference(day).abs();
      if (gap < bestGap) {
        bestGap = gap;
        best = i;
      }
    }
    final target = plan.starts[plan.dayFirstRow[best]];
    _scroll.animateTo(
      math.min(target, _scroll.position.maxScrollExtent),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final clamped = MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.3);
    final plan = _planFor(clamped);
    final metrics = _Metrics(clamped);
    // The list runs under the navigation bar: keep the last card above it.
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: clamped),
      child: RfFastScroller(
        controller: _scroll,
        bottomInset: 4 + safeBottom,
        labelAt: (offset) {
          if (plan.rows.isEmpty) return '';
          final row = plan.rows[plan.rowAt(offset - _padTop)];
          return activityFriendlyDay(widget.days[row.day].day, widget.now);
        },
        child: ListView.custom(
          controller: _scroll,
          padding: EdgeInsets.fromLTRB(RfSpace.page, _padTop, RfSpace.page, RfSpace.page + safeBottom),
          itemExtentBuilder: (row, _) => row < plan.rows.length ? plan.extentAt(row) : 0,
          childrenDelegate: _ExactDelegate(
            builder: (context, i) => i < plan.rows.length ? _build(plan.rows[i], metrics) : null,
            childCount: plan.rows.length,
            totalExtent: plan.total,
          ),
        ),
      ),
    );
  }

  Widget _build(_Row row, _Metrics m) {
    final day = widget.days[row.day];
    switch (row) {
      case _HeaderRow():
        return _DayHeader(key: ValueKey('activity_day_${row.day}'), day: day, now: widget.now, metrics: m);
      case _GroupRow(:final group):
        return _GroupCard(
          group: group,
          query: widget.query,
          metrics: m,
          onTap: () => showActivityGroupSheet(context, group: group, day: day.day, now: widget.now, query: widget.query),
        );
      case _SystemRow(:final group):
        return _SystemCard(
          group: group,
          metrics: m,
          onTap: () => showActivityGroupSheet(context, group: group, day: day.day, now: widget.now, query: widget.query),
        );
    }
  }
}

/// Tells the list its exact length (an item-extent list otherwise estimates it
/// from the rows built so far, so the scroll extent drifts).
class _ExactDelegate extends SliverChildBuilderDelegate {
  _ExactDelegate({
    required NullableIndexedWidgetBuilder builder,
    required int childCount,
    required this.totalExtent,
  }) : super(builder, childCount: childCount, addAutomaticKeepAlives: false);

  final double totalExtent;

  @override
  double? estimateMaxScrollOffset(int firstIndex, int lastIndex, double leadingScrollOffset, double trailingScrollOffset) =>
      totalExtent;
}

TextStyle _ts(double size, {Color color = RfColors.textPrimary, FontWeight weight = FontWeight.w400, bool mono = false, double? height}) =>
    TextStyle(
      color: color,
      fontSize: size,
      fontWeight: weight,
      height: height ?? _Metrics.lineHeight,
      fontFamily: mono ? 'monospace' : null,
    );

// ─── Day header ──────────────────────────────────────────────────────────

class _DayHeader extends StatelessWidget {
  final ActivityDayModel day;
  final DateTime now;
  final _Metrics metrics;

  const _DayHeader({super.key, required this.day, required this.now, required this.metrics});

  @override
  Widget build(BuildContext context) {
    final saved = day.count(ActivityOutcome.saved);
    final drafts = day.count(ActivityOutcome.draft);
    final open = day.count(ActivityOutcome.incomplete);
    final problems = day.problemCount;
    final appProblems = _appProblems(day);
    final base = _ts(12, color: RfColors.textSecondary);

    final spans = <InlineSpan>[
      TextSpan(text: day.orderCount == 1 ? '1 order' : '${day.orderCount} orders'),
      if (saved > 0) TextSpan(text: '  ·  $saved saved', style: base.copyWith(color: RfColors.successLight)),
      if (drafts > 0) TextSpan(text: '  ·  $drafts draft${drafts == 1 ? '' : 's'}', style: base.copyWith(color: RfColors.amber)),
      if (open > 0) TextSpan(text: '  ·  $open not finished'),
    ];
    final wrong = [
      if (problems > 0) '$problems with problems',
      if (appProblems > 0) '$appProblems app problem${appProblems == 1 ? '' : 's'}',
    ].join('  ·  ');
    final title = activityFriendlyDay(day.day, now);
    final longDay = title == 'Today' || title == 'Yesterday' ? ' · ${activityLongDay(day.day)}' : '';

    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: metrics.headerTitle,
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: title, style: _ts(15, weight: FontWeight.w700)),
                if (longDay.isNotEmpty) TextSpan(text: longDay, style: _ts(12, color: RfColors.textMuted)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: metrics.headerSummary,
            child: Text.rich(TextSpan(children: spans), style: base, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          if (wrong.isNotEmpty)
            SizedBox(
              height: metrics.headerSummary,
              child: Text(wrong, maxLines: 1, overflow: TextOverflow.ellipsis, style: base.copyWith(color: RfColors.errorText)),
            ),
        ],
      ),
    );
  }
}

// ─── Cards ───────────────────────────────────────────────────────────────

class _GroupCard extends StatelessWidget {
  final ActivityGroup group;
  final String query;
  final _Metrics metrics;
  final VoidCallback onTap;

  const _GroupCard({required this.group, required this.query, required this.metrics, required this.onTap});

  void _copyId(BuildContext context) {
    HapticFeedback.selectionClick();
    Clipboard.setData(ClipboardData(text: group.orderId!));
    showRfSnack(context, 'Order ID copied', tone: RfTone.success, duration: const Duration(milliseconds: 1400));
  }

  @override
  Widget build(BuildContext context) {
    final g = group;
    final outcome = g.outcome;
    final color = _outcomeColor(outcome);
    final qc = _qcText(g);
    final problem = g.problemText;
    final hasOrder = g.orderId != null;

    final summary = [
      if (g.awb != null) 'AWB ${g.awb}',
      if (g.videoLength.isNotEmpty) 'Video ${g.videoLength}',
      if (g.photoCount > 0) '${g.photoCount} photo${g.photoCount == 1 ? '' : 's'}',
      '${g.events.length} steps',
    ].join('  ·  ');

    return Padding(
      padding: const EdgeInsets.only(bottom: _Metrics.gap),
      child: RfGlassContainer(
        onTap: onTap,
        onLongPress: hasOrder ? () => _copyId(context) : null,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ColoredBox(color: color, child: const SizedBox(width: 4)),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      height: metrics.idRow,
                      child: Row(
                        children: [
                          if (g.mode != null) ...[_modeTag(g.mode!), const SizedBox(width: 8)],
                          Expanded(
                            child: hasOrder
                                // Shrinks rather than cuts: a part of an Order ID is no use.
                                ? FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: _highlighted(g.orderId!, query, _ts(15, weight: FontWeight.w700, mono: true)),
                                  )
                                : Text(
                                    'No Order ID yet',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: _ts(14, color: RfColors.textSecondary, weight: FontWeight.w600),
                                  ),
                          ),
                          const SizedBox(width: 8),
                          Text(_hhmm(g.start), style: _ts(12, color: RfColors.textMuted, mono: true)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: metrics.tagRow,
                      child: Row(
                        children: [
                          RfTag(_outcomeLabel(outcome), color: color, icon: _outcomeIcon(outcome)),
                          if (qc.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Flexible(child: RfTag(qc, color: g.qc == 'ok' ? RfColors.textSecondary : RfColors.amber)),
                          ],
                        ],
                      ),
                    ),
                    if (problem.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      SizedBox(
                        height: metrics.problemRow,
                        child: Row(
                          children: [
                            const Icon(Icons.error_outline_rounded, size: 14, color: RfColors.errorText),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                problem,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: _ts(12, color: RfColors.errorText, weight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 4),
                    SizedBox(
                      height: metrics.factRow,
                      child: _highlighted(summary, query, _ts(12, color: RfColors.textSecondary)),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SystemCard extends StatelessWidget {
  final ActivityGroup group;
  final _Metrics metrics;
  final VoidCallback onTap;

  const _SystemCard({required this.group, required this.metrics, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final n = group.events.length;
    final issues = group.issueCount;
    return Padding(
      padding: const EdgeInsets.only(bottom: _Metrics.gap),
      child: RfGlassContainer(
        onTap: onTap,
        tint: RfColors.card.withValues(alpha: 0.6),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            const Icon(Icons.phone_android_rounded, size: 16, color: RfColors.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text('App and camera activity', style: _ts(13, color: RfColors.textSecondary, weight: FontWeight.w600)),
              ),
            ),
            const SizedBox(width: 8),
            // One of the two: there is no room for both at large text.
            if (issues > 0)
              Text('$issues problem${issues == 1 ? '' : 's'}', style: _ts(12, color: RfColors.errorText, weight: FontWeight.w600))
            else
              Text('$n step${n == 1 ? '' : 's'}', style: _ts(12, color: RfColors.textMuted)),
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right_rounded, size: 18, color: RfColors.textMuted),
          ],
        ),
      ),
    );
  }
}

// ─── Detail sheet ────────────────────────────────────────────────────────

/// One order's story: facts at the top, the steps in plain words, and the raw
/// log lines (verbatim, selectable) under "Technical details".
Future<void> showActivityGroupSheet(
  BuildContext context, {
  required ActivityGroup group,
  required DateTime day,
  required DateTime now,
  String query = '',
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.4,
      maxChildSize: 0.96,
      builder: (ctx, scroll) => RfGlassSheet(
        // Its own Material: the sheet's fill would hide every press effect.
        child: Material(
          type: MaterialType.transparency,
          child: _GroupSheet(group: group, day: day, now: now, query: query, scroll: scroll),
        ),
      ),
    ),
  );
}

class _GroupSheet extends StatefulWidget {
  final ActivityGroup group;
  final DateTime day;
  final DateTime now;
  final String query;
  final ScrollController scroll;

  const _GroupSheet({required this.group, required this.day, required this.now, required this.query, required this.scroll});

  @override
  State<_GroupSheet> createState() => _GroupSheetState();
}

class _GroupSheetState extends State<_GroupSheet> {
  bool _technicalSteps = false;
  bool _rawOpen = false;

  /// What was just copied. Said on the button itself: a message at the bottom
  /// of the screen would be hidden behind this sheet.
  String? _copied;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copy(String text, String what) {
    HapticFeedback.selectionClick();
    Clipboard.setData(ClipboardData(text: text));
    _copiedTimer?.cancel();
    setState(() => _copied = what);
    _copiedTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = null);
    });
  }

  Widget _copyButton(String text, String what) {
    final done = _copied == what;
    return RfIconButton(
      icon: done ? Icons.check_rounded : Icons.copy_rounded,
      color: done ? RfColors.successLight : null,
      tooltip: done ? '$what copied' : 'Copy $what',
      onPressed: () => _copy(text, what),
    );
  }

  /// One "label, value, copy button" line of the facts table.
  TableRow _fact(String label, String value, {Color? color, bool mono = false, String? copyAs}) {
    Widget text = Text(value, style: _ts(14, color: color ?? RfColors.textPrimary, weight: FontWeight.w600, mono: mono));
    if (mono) text = FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: text);
    return TableRow(children: [
      Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 6, right: 16),
        child: Text(label, style: _ts(12, color: RfColors.textMuted)),
      ),
      if (copyAs == null) text else GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => _copy(value, copyAs), child: text),
      if (copyAs == null) const SizedBox.shrink() else _copyButton(value, copyAs),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.group;
    final steps = _technicalSteps ? g.events : g.majorEvents;
    final hidden = g.events.length - g.majorEvents.length;
    final outcome = g.outcome;
    final qc = _qcText(g);
    final problem = g.problemText;
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    final span = g.start == null
        ? ''
        : g.end != null && _hhmm(g.end) != _hhmm(g.start)
            ? '${_hhmm(g.start)} – ${_hhmm(g.end)}'
            : _hhmm(g.start);
    final dayName = activityFriendlyDay(widget.day, widget.now);
    final longDay = dayName == 'Today' || dayName == 'Yesterday' ? ' · ${activityLongDay(widget.day)}' : '';

    return ListView(
      controller: widget.scroll,
      padding: EdgeInsets.fromLTRB(RfSpace.page, 0, RfSpace.page, RfSpace.page + bottom),
      children: [
        const RfSheetHandle(),
        const SizedBox(height: 4),
        Row(
          children: [
            if (g.mode != null) ...[_modeTag(g.mode!), const SizedBox(width: 8)],
            Expanded(
              child: g.orderId != null
                  ? FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: _highlighted(g.orderId!, widget.query, _ts(17, weight: FontWeight.w700, mono: true)),
                    )
                  : Text(
                      g.isSystem ? 'App and camera activity' : 'No Order ID yet',
                      style: _ts(17, weight: FontWeight.w700),
                    ),
            ),
            if (g.orderId != null) _copyButton(g.orderId!, 'Order ID'),
          ],
        ),
        Text(
          '$dayName$longDay${span.isEmpty ? '' : '  ·  $span'}',
          style: _ts(12, color: RfColors.textSecondary),
        ),
        if (!g.isSystem) ...[
          const SizedBox(height: 12),
          Table(
            columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth(), 2: FixedColumnWidth(48)},
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: [
              _fact('Result', _outcomeLabel(outcome), color: _outcomeColor(outcome)),
              if (problem.isNotEmpty) _fact('Problem', problem, color: RfColors.errorText),
              if (qc.isNotEmpty) _fact('QC reason', qc),
              if (g.awb != null) _fact('AWB', g.awb!, mono: true, copyAs: 'AWB'),
              if (g.videoLength.isNotEmpty) _fact('Video', g.videoLength),
              if (g.photoCount > 0) _fact('Photos', '${g.photoCount}'),
              if (g.session != null) _fact('App session', g.session!, mono: true, copyAs: 'Session ID'),
            ],
          ),
        ],
        const SizedBox(height: 20),
        const Text('What happened', style: RfType.section),
        const SizedBox(height: 8),
        if (steps.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text('Only technical steps were logged.', style: _ts(13, color: RfColors.textMuted)),
          ),
        for (var i = 0; i < steps.length; i++) _Step(event: steps[i], last: i == steps.length - 1),
        if (hidden > 0)
          Align(
            alignment: Alignment.centerLeft,
            child: RfButton.ghost(
              label: _technicalSteps ? 'Hide $hidden technical steps' : 'Show $hidden more technical steps',
              icon: _technicalSteps ? Icons.visibility_off_rounded : Icons.visibility_rounded,
              size: RfButtonSize.small,
              onPressed: () => setState(() => _technicalSteps = !_technicalSteps),
            ),
          ),
        const SizedBox(height: 8),
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            key: const ValueKey('activity_raw_lines'),
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            initiallyExpanded: _rawOpen,
            onExpansionChanged: (v) => _rawOpen = v,
            iconColor: RfColors.textSecondary,
            collapsedIconColor: RfColors.textSecondary,
            title: Text('Technical details · ${g.events.length} log lines',
                style: _ts(13, color: RfColors.textSecondary, weight: FontWeight.w600)),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: RfButton.secondary(
                  label: _copied == 'Log lines' ? 'Copied' : 'Copy all lines',
                  icon: _copied == 'Log lines' ? Icons.check_rounded : Icons.copy_all_rounded,
                  size: RfButtonSize.small,
                  onPressed: () => _copy(g.events.map((e) => e.raw).join('\n'), 'Log lines'),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: SelectableText(
                  g.events.map((e) => e.raw).join('\n\n'),
                  style: const TextStyle(color: RfColors.textPrimary, fontSize: 11.5, fontFamily: 'monospace', height: 1.45),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One step of the timeline: time, a dot on a rail, and the words.
class _Step extends StatelessWidget {
  final ActivityEvent event;
  final bool last;

  const _Step({required this.event, required this.last});

  @override
  Widget build(BuildContext context) {
    final info = describeActivityEvent(event);
    final color = _severityColor(info.severity);
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            // Grows with the text size, so the time never breaks in two.
            width: MediaQuery.textScalerOf(context).scale(60),
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(_hhmmss(event.time), style: _ts(11, color: RfColors.textMuted, mono: true)),
            ),
          ),
          SizedBox(
            width: 20,
            child: Column(
              children: [
                const SizedBox(height: 4),
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: info.severity == ActivitySeverity.info ? Colors.transparent : color,
                    shape: BoxShape.circle,
                    border: Border.all(color: color, width: 2),
                  ),
                ),
                if (!last) Expanded(child: Container(width: 2, color: Colors.white12)),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    info.label,
                    style: _ts(14,
                        color: info.minor ? RfColors.textSecondary : RfColors.textPrimary,
                        weight: info.severity == ActivitySeverity.info ? FontWeight.w500 : FontWeight.w700),
                  ),
                  if (info.detail != null)
                    Text(info.detail!,
                        style: _ts(12, color: info.severity == ActivitySeverity.error ? RfColors.errorText : RfColors.textSecondary)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
