import 'dart:async';

import 'package:flutter/material.dart';
import '../models/capture_session.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';

/// What [VerdictBottomSheet] resolves to — the verdict, plus the sub-reason
/// card picked underneath it. Exactly one for DAMAGED / DIFFERENT (and the
/// auto-assigned "Empty box received" for EMPTY BOX); none for OK and for
/// DAMAGED + DIFFERENT — sub-reasons exist only inside "damaged" and
/// "different" (Sir, 2026-10-24).
class QcVerdictResult {
  final QCVerdict verdict;
  final List<QCSubReason> subReasons;
  QcVerdictResult(this.verdict, this.subReasons)
      : assert(
          verdict.keepValidSubReasons(subReasons).length == subReasons.length,
          'sub-reason does not belong to ${verdict.name}',
        );
}

/// Which card grid is currently showing inside the sheet. A tap on DAMAGED
/// or DIFFERENT on the main panel doesn't close the sheet — it SLIDES to a
/// sub-reason panel underneath (Sir, 2026-09-12: "tap karte hi suboptions
/// slide hoke aata hai, dropdown nahi"). OK, EMPTY BOX and DAMAGED +
/// DIFFERENT have nothing to ask, so they resolve straight from the main
/// panel.
enum _Panel { main, damagedSub, differentSub }

class VerdictBottomSheet extends StatefulWidget {
  final String? orderId;

  /// What leaving without a verdict does, in the operator's words.
  final String leaveLabel;

  const VerdictBottomSheet({super.key, this.orderId, this.leaveLabel = 'Cancel'});

  /// Opens the sheet; null = left without a verdict.
  ///
  /// Not dismissible by a tap outside or a drag: both happened by accident
  /// with a parcel in the other hand and dropped the whole save flow.
  static Future<QcVerdictResult?> show(
    BuildContext context, {
    String? orderId,
    String leaveLabel = 'Cancel',
  }) {
    return showModalBottomSheet<QcVerdictResult>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (_) => VerdictBottomSheet(orderId: orderId, leaveLabel: leaveLabel),
    );
  }

  @override
  State<VerdictBottomSheet> createState() => _VerdictBottomSheetState();
}

class _VerdictBottomSheetState extends State<VerdictBottomSheet> {
  _Panel _panel = _Panel.main;
  bool _done = false;

  /// The sheet comes up right under the STOP button. One more tap meant for
  /// that must not land on a verdict or on [VerdictBottomSheet.leaveLabel], so
  /// nothing here answers while it slides in and for a moment after.
  final _tooSoon = Timer(const Duration(milliseconds: 600), () {});

  @override
  void dispose() {
    _tooSoon.cancel();
    super.dispose();
  }

  void _goTo(_Panel panel) {
    if (!_tooSoon.isActive) setState(() => _panel = panel);
  }

  void _finish(QCVerdict verdict, List<QCSubReason> subReasons) {
    if (_done || _tooSoon.isActive) return;
    _done = true;
    Navigator.pop(context, QcVerdictResult(verdict, subReasons));
  }

  void _leave() {
    if (!_done && !_tooSoon.isActive) unawaited(Navigator.maybePop(context));
  }

  Future<void> _confirmDifferent(QCSubReason picked) async {
    final ok = await showRfConfirm(
      context,
      icon: Icons.gpp_bad_outlined,
      title: 'Flag as fraud?',
      message: 'Marks this return as a different item (possible buyer fraud). '
          'The office dashboard picks it up for the SAFE-T claim.',
      confirmLabel: 'Yes, flag fraud',
      danger: true,
    );
    if (ok && mounted) _finish(QCVerdict.different, [picked]);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // System Back inside "Damage detail" goes back one step, like the Back
      // button does. It used to throw the whole save flow away.
      canPop: _panel == _Panel.main,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _goTo(_Panel.main);
      },
      child: RfGlassSheet(
        maxHeightFactor: 0.9,
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Title (fixed — swaps with the panel, but stays put so the
              // slide reads as "the choices moved", not "the sheet did").
              Padding(
                padding: const EdgeInsets.fromLTRB(RfSpace.xxl, RfSpace.xl, RfSpace.xxl, RfSpace.md),
                child: Column(
                  children: [
                    Text(_titleFor(_panel), textAlign: TextAlign.center, style: RfType.heading),
                    if (widget.orderId != null) ...[
                      const SizedBox(height: RfSpace.xs),
                      Text(
                        'Order ${widget.orderId}',
                        textAlign: TextAlign.center,
                        style: RfType.caption.copyWith(fontFamily: 'monospace'),
                      ),
                    ],
                  ],
                ),
              ),

              // Panel content — slides horizontally on every switch instead
              // of expanding in place, and resizes smoothly between the
              // 5-card main list and the shorter sub-reason lists.
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(RfSpace.page, 0, RfSpace.page, RfSpace.page),
                  child: AnimatedSize(
                    duration: RfDuration.slide,
                    curve: RfDuration.enter,
                    alignment: Alignment.topCenter,
                    child: AnimatedSwitcher(
                      duration: RfDuration.slide,
                      switchInCurve: RfDuration.enter,
                      switchOutCurve: RfDuration.exit,
                      transitionBuilder: (child, animation) {
                        // Main lives on the left, the sub-panels on the right.
                        final isMain = child.key == const ValueKey(_Panel.main);
                        final slide = Tween<Offset>(
                          begin: Offset(isMain ? -1 : 1, 0),
                          end: Offset.zero,
                        ).animate(animation);
                        return ClipRect(
                          child: SlideTransition(
                            position: slide,
                            child: FadeTransition(
                              opacity: animation,
                              // Cards take taps only while they stand still, so
                              // a double tap on DAMAGED cannot also pick the
                              // sub-reason that slides in underneath.
                              child: AnimatedBuilder(
                                animation: animation,
                                builder: (_, inner) => IgnorePointer(
                                  ignoring: !animation.isCompleted,
                                  child: inner,
                                ),
                                child: child,
                              ),
                            ),
                          ),
                        );
                      },
                      layoutBuilder: (currentChild, previousChildren) => Stack(
                        alignment: Alignment.topCenter,
                        children: [...previousChildren, if (currentChild != null) currentChild],
                      ),
                      child: KeyedSubtree(
                        key: ValueKey(_panel),
                        child: _buildPanel(_panel),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _titleFor(_Panel panel) => switch (panel) {
        _Panel.main => 'QC verdict',
        _Panel.damagedSub => 'How is it damaged?',
        _Panel.differentSub => 'What came back?',
      };

  Widget _buildPanel(_Panel panel) => switch (panel) {
        _Panel.main => _cards([
            _VerdictCard(
              icon: Icons.check_circle_outline_rounded,
              label: 'OK',
              description: 'Product matches what was sent',
              color: RfColors.successLight,
              onTap: () => _finish(QCVerdict.ok, const []),
            ),
            _VerdictCard(
              icon: Icons.warning_amber_rounded,
              label: 'DAMAGED',
              description: 'Arrived damaged, defective or used',
              color: RfColors.amber,
              opensMore: true,
              onTap: () => _goTo(_Panel.damagedSub),
            ),
            _VerdictCard(
              icon: Icons.dangerous_outlined,
              label: 'DIFFERENT',
              description: 'Fraud / swap — different item',
              color: RfColors.errorText,
              opensMore: true,
              onTap: () => _goTo(_Panel.differentSub),
            ),
            // No sub-reason panel here: the damaged / different sub-reasons
            // belong to DAMAGED and DIFFERENT only (Sir, 2026-10-24). It
            // resolves straight away, and — as before — without the
            // fraud-confirm dialog that only plain DIFFERENT shows.
            _VerdictCard(
              icon: Icons.broken_image_outlined,
              label: 'DAMAGED + DIFFERENT',
              description: 'Damaged AND different item',
              color: RfColors.rtText,
              onTap: () => _finish(QCVerdict.damagedDifferent, const []),
            ),
            _VerdictCard(
              icon: Icons.inventory_2_outlined,
              label: 'EMPTY BOX',
              description: 'Box arrived with no product inside',
              color: RfColors.warning,
              onTap: () => _finish(QCVerdict.emptyBox, const [QCSubReason.emptyBoxReceived]),
            ),
            RfButton.secondary(
              label: widget.leaveLabel,
              fullWidth: true,
              onPressed: _leave,
            ),
          ]),
        _Panel.damagedSub => _cards([
            for (final (reason, icon) in const [
              (QCSubReason.heavilyDamaged, Icons.report_problem_rounded),
              (QCSubReason.minorDamage, Icons.warning_amber_rounded),
              (QCSubReason.mildlyUsed, Icons.recycling_rounded),
              (QCSubReason.heavilyUsed, Icons.delete_sweep_rounded),
            ])
              _VerdictCard(
                icon: icon,
                label: reason.shortLabel,
                description: reason.label,
                color: RfColors.amber,
                onTap: () => _finish(QCVerdict.damaged, [reason]),
              ),
            _backButton(),
          ]),
        _Panel.differentSub => _cards([
            for (final (reason, icon) in const [
              (QCSubReason.differentItem, Icons.swap_horiz_rounded),
              (QCSubReason.counterfeitItem, Icons.gpp_bad_rounded),
            ])
              _VerdictCard(
                icon: icon,
                label: reason.shortLabel,
                description: reason.label,
                color: RfColors.errorText,
                onTap: () => _confirmDifferent(reason),
              ),
            _backButton(),
          ]),
      };

  Widget _backButton() => RfButton.secondary(
        icon: Icons.arrow_back_rounded,
        label: 'Back',
        fullWidth: true,
        onPressed: () => _goTo(_Panel.main),
      );

  /// The cards 8 dp apart, with more air before the way out at the bottom.
  Widget _cards(List<Widget> children) => Column(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) SizedBox(height: i == children.length - 1 ? RfSpace.lg : RfSpace.sm),
            children[i],
          ],
        ],
      );
}

/// One verdict or sub-reason. The colour sits in the icon and the outline; the
/// words stay white so they can be read at arm's length. Grows with the
/// phone's text size (a fixed 60 dp card used to cut the text).
class _VerdictCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String description;
  final Color color;

  /// Shows a `>`: one more question follows.
  final bool opensMore;
  final VoidCallback onTap;

  const _VerdictCard({
    required this.icon,
    required this.label,
    required this.description,
    required this.color,
    required this.onTap,
    this.opensMore = false,
  });

  @override
  Widget build(BuildContext context) {
    return RfPressCard(
      onTap: onTap,
      radius: RfRadius.card + 2,
      padding: const EdgeInsets.symmetric(horizontal: RfSpace.md, vertical: RfSpace.md),
      tint: Color.alphaBlend(color.withValues(alpha: 0.07), RfColors.surface),
      borderColor: color.withValues(alpha: 0.38),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.16), shape: BoxShape.circle),
            child: Icon(icon, color: color, size: 20),
          ),
          const SizedBox(width: RfSpace.md),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: RfType.label.copyWith(fontWeight: FontWeight.w700, letterSpacing: 0.2)),
                const SizedBox(height: 2),
                Text(description, style: RfType.caption),
              ],
            ),
          ),
          if (opensMore)
            const Icon(Icons.chevron_right_rounded, color: RfColors.textSecondary, size: 22),
        ],
      ),
    );
  }
}
