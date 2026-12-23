import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';

/// RepairFully Camera App buttons — matte pills with a clear order of weight.
///
/// 2026-12-23 (Sir): black and grey buttons used the way modern desktop
/// software uses them. Pick by ROLE, not by taste:
///
/// | Variant               | Look             | Use                              |
/// |-----------------------|------------------|----------------------------------|
/// | [RfButton.primary]    | terracotta       | THE next step. One per screen.   |
/// | [RfButton.strong]     | black            | a strong action beside it (SCAN) |
/// | [RfButton.secondary]  | grey             | Cancel, Back, Close, Skip        |
/// | [RfButton.ghost]      | no fill          | quiet extras inside a card       |
/// | [RfButton.danger]     | red              | the confirm that destroys        |
///
/// In a row the way out comes first (left), the action last (right).
///
///   - 48 dp minimum touch area, also for the small sizes
///   - 600 weight, sentence-case labels
///   - Press: scale to 0.96 with a selection click
///   - [busy]: spinner in place of the icon, taps ignored
///
/// For toggles (zoom, filters) use [RfChip], to switch between two views
/// [RfSegments].
class RfButton extends StatefulWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final RfButtonVariant variant;
  final RfButtonSize size;
  final bool fullWidth;

  /// Colours only the ICON, for the few places that colour-code a neutral
  /// action (PK / RT). The label stays white so it can be read.
  final Color? accentColor;

  /// Left-aligned label with a `>` at the right end. Only with [fullWidth].
  final bool trailingChevron;

  /// The action is running: shows a spinner and takes no taps.
  final bool busy;

  const RfButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.variant = RfButtonVariant.primary,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.accentColor,
    this.trailingChevron = false,
    this.busy = false,
  });

  const RfButton.primary({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.trailingChevron = false,
    this.busy = false,
  })  : variant = RfButtonVariant.primary,
        accentColor = null;

  const RfButton.strong({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.accentColor,
    this.trailingChevron = false,
    this.busy = false,
  }) : variant = RfButtonVariant.strong;

  const RfButton.secondary({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.accentColor,
    this.trailingChevron = false,
    this.busy = false,
  }) : variant = RfButtonVariant.secondary;

  const RfButton.ghost({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.accentColor,
    this.trailingChevron = false,
    this.busy = false,
  }) : variant = RfButtonVariant.ghost;

  const RfButton.danger({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.size = RfButtonSize.medium,
    this.fullWidth = false,
    this.trailingChevron = false,
    this.busy = false,
  })  : variant = RfButtonVariant.danger,
        accentColor = null;

  @override
  State<RfButton> createState() => _RfButtonState();
}

enum RfButtonVariant { primary, strong, secondary, ghost, danger }

enum RfButtonSize { small, medium, large }

class _RfButtonState extends State<RfButton> with _RfPress {
  @override
  VoidCallback? get _action => widget.busy ? null : widget.onPressed;

  ({double h, double padH, double font, double iconSize}) _dims() {
    switch (widget.size) {
      case RfButtonSize.small:
        return (h: RfButtonHeight.chip, padH: 14, font: 13, iconSize: 16);
      case RfButtonSize.medium:
        return (h: RfButtonHeight.standard, padH: 20, font: 14, iconSize: 18);
      case RfButtonSize.large:
        return (h: RfButtonHeight.large, padH: 24, font: 16, iconSize: 20);
    }
  }

  ({Color tint, double strength, Color text, Color? border}) _style() {
    switch (widget.variant) {
      case RfButtonVariant.primary:
        return (tint: RfColors.actionFill, strength: 1, text: Colors.white, border: null);
      case RfButtonVariant.strong:
        return (tint: RfColors.ink, strength: 1, text: RfColors.textPrimary, border: const Color(0x2EFFFFFF));
      case RfButtonVariant.secondary:
        return (tint: RfColors.grey, strength: 1, text: RfColors.textPrimary, border: const Color(0x14FFFFFF));
      case RfButtonVariant.ghost:
        return (
          tint: Colors.white,
          strength: _pressed ? 0.08 : 0,
          text: RfColors.textSecondary,
          border: Colors.transparent,
        );
      case RfButtonVariant.danger:
        return (tint: RfColors.dangerFill, strength: 1, text: Colors.white, border: null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dims = _dims();
    final style = _style();
    final disabled = _action == null;
    final cta = widget.trailingChevron && widget.fullWidth;

    final label = widget.label.isEmpty
        ? null
        : Text(
            widget.label,
            overflow: TextOverflow.ellipsis,
            softWrap: false,
            textAlign: cta ? TextAlign.left : TextAlign.center,
            style: TextStyle(
              color: style.text,
              fontSize: dims.font,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.1,
            ),
          );

    final leading = widget.busy
        ? SizedBox(
            width: dims.iconSize,
            height: dims.iconSize,
            child: CircularProgressIndicator(strokeWidth: 2, color: style.text),
          )
        : widget.icon != null
            ? Icon(widget.icon, size: dims.iconSize, color: widget.accentColor ?? style.text)
            : null;

    final body = RfGlassSurface(
      tint: style.tint,
      strength: style.strength,
      borderColor: style.border,
      pressed: _pressed,
      height: dims.h,
      padding: EdgeInsets.symmetric(horizontal: dims.padH),
      child: Row(
        mainAxisSize: widget.fullWidth ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: cta ? MainAxisAlignment.start : MainAxisAlignment.center,
        children: [
          if (leading != null) ...[
            leading,
            SizedBox(width: widget.label.isEmpty ? 0 : 8),
          ],
          if (label != null) cta ? Expanded(child: label) : Flexible(child: label),
          if (cta) Icon(Icons.chevron_right_rounded, size: dims.iconSize + 6, color: style.text),
        ],
      ),
    );

    // A running action keeps its full colour: it is working, not unavailable.
    final visual = Opacity(opacity: disabled && !widget.busy ? 0.45 : 1, child: body);

    return _pressable(
      minHeight: dims.h,
      child: widget.fullWidth ? SizedBox(width: double.infinity, child: visual) : visual,
    );
  }
}

/// Compact toggle — zoom levels, filters, QC choices. Grey when off, warm
/// white with dark text when on, so the chosen one cannot be missed. The pill
/// is 36 dp high inside a 48 dp touch area: leave no extra vertical gap
/// between rows of chips.
class RfChip extends StatefulWidget {
  final String label;
  final bool active;
  final VoidCallback? onPressed;
  final double? minWidth;
  final IconData? icon;

  const RfChip({
    super.key,
    required this.label,
    required this.active,
    required this.onPressed,
    this.minWidth,
    this.icon,
  });

  @override
  State<RfChip> createState() => _RfChipState();
}

class _RfChipState extends State<RfChip> with _RfPress {
  @override
  VoidCallback? get _action => widget.onPressed;

  @override
  bool? get _selected => widget.active;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    final fg = active ? RfColors.ink : RfColors.textPrimary;
    final text = Text(
      widget.label,
      textAlign: TextAlign.center,
      style: TextStyle(color: fg, fontSize: 13, fontWeight: active ? FontWeight.w700 : FontWeight.w600),
    );

    final visual = ConstrainedBox(
      constraints: BoxConstraints(minWidth: widget.minWidth ?? 0, minHeight: RfButtonHeight.chip),
      child: RfGlassSurface(
        tint: active ? RfColors.textPrimary : RfColors.grey,
        strength: 1,
        borderColor: active ? Colors.transparent : const Color(0x14FFFFFF),
        pressed: _pressed,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (widget.icon != null) ...[
              Icon(widget.icon, size: 16, color: fg),
              const SizedBox(width: 6),
            ],
            Flexible(child: text),
          ],
        ),
      ),
    );

    return _pressable(
      minHeight: RfButtonHeight.chip,
      child: Opacity(opacity: _action == null ? 0.45 : 1, child: visual),
    );
  }
}

/// Switch between two (or three) views of the same thing: the chosen one is a
/// white pill in a grey track, all of the same width.
class RfSegments<T> extends StatelessWidget {
  final List<({T value, String label, IconData? icon})> options;
  final T selected;

  /// Not called for the one that is chosen already.
  final ValueChanged<T> onChanged;

  const RfSegments({super.key, required this.options, required this.selected, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: RfButtonHeight.standard,
      decoration: BoxDecoration(
        color: RfColors.card,
        borderRadius: BorderRadius.circular(RfRadius.pill),
        border: Border.all(color: RfColors.hairline),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [for (final o in options) Expanded(child: _segment(o))],
      ),
    );
  }

  Widget _segment(({T value, String label, IconData? icon}) option) {
    final active = option.value == selected;
    final color = active ? RfColors.ink : RfColors.textPrimary;
    return Semantics(
      container: true,
      button: true,
      selected: active,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: active
            ? null
            : () {
                HapticFeedback.selectionClick();
                onChanged(option.value);
              },
        child: AnimatedContainer(
          duration: RfDuration.press,
          margin: const EdgeInsets.all(3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? RfColors.textPrimary : RfColors.textPrimary.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(RfRadius.pill),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (option.icon != null) ...[
              Icon(option.icon, size: 18, color: color),
              const SizedBox(width: RfSpace.sm),
            ],
            Flexible(
              child: Text(
                option.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: RfType.label.copyWith(color: color),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Round icon button. [size] is the visible disc; the touch area is never
/// below 48 dp, so put these next to each other WITHOUT a spacer.
///
/// [onCamera]: smoky black disc that keeps a white icon readable over a live
/// preview. Otherwise a quiet grey disc.
class RfIconButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final Color? color;
  final Color? bgColor;
  final double size;
  final String? tooltip;
  final bool onCamera;

  /// Small count at the top right corner (0 = none).
  final int badge;

  const RfIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.color,
    this.bgColor,
    this.size = 40,
    this.tooltip,
    this.onCamera = false,
    this.badge = 0,
  });

  @override
  State<RfIconButton> createState() => _RfIconButtonState();
}

class _RfIconButtonState extends State<RfIconButton> with _RfPress {
  @override
  VoidCallback? get _action => widget.onPressed;

  @override
  Widget build(BuildContext context) {
    final base = widget.bgColor ?? (widget.onCamera ? RfColors.smoke : RfColors.surface);
    final fg = widget.color ?? RfColors.textPrimary;

    Widget visual = RfGlassSurface(
      tint: base.withValues(alpha: 1),
      strength: base.a,
      borderColor: widget.onCamera ? const Color(0x33FFFFFF) : const Color(0x14FFFFFF),
      pressed: _pressed,
      width: widget.size,
      height: widget.size,
      alignment: Alignment.center,
      child: Icon(widget.icon, size: widget.size * 0.5, color: fg),
    );
    if (widget.badge > 0) {
      visual = Stack(
        clipBehavior: Clip.none,
        children: [
          visual,
          Positioned(
            right: -3,
            top: -3,
            child: Container(
              constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
              padding: const EdgeInsets.symmetric(horizontal: 5),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: RfColors.actionFill,
                borderRadius: BorderRadius.circular(RfRadius.pill),
                border: Border.all(color: RfColors.bg, width: 1.5),
              ),
              child: Text(
                widget.badge > 99 ? '99+' : '${widget.badge}',
                textScaler: TextScaler.noScaling,
                style: RfType.tag.copyWith(color: Colors.white, letterSpacing: 0),
              ),
            ),
          ),
        ],
      );
    }

    return Tooltip(
      message: widget.tooltip ?? '',
      preferBelow: false,
      excludeFromSemantics: true,
      child: _pressable(
        minHeight: widget.size,
        minWidth: widget.size,
        label: widget.tooltip,
        child: Opacity(opacity: _action == null ? 0.4 : 1, child: visual),
      ),
    );
  }
}

/// Press behaviour shared by every control above: scale, haptic, 48 dp touch
/// area and what TalkBack reads.
mixin _RfPress<T extends StatefulWidget> on State<T> {
  bool _pressed = false;

  /// Null = disabled.
  VoidCallback? get _action;

  /// Non-null for a toggle.
  bool? get _selected => null;

  void _setPressed(bool v) {
    if (_pressed != v && mounted) setState(() => _pressed = v);
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Disabled under the finger (a save that starts on tap-down, a busy
    // button): no tap-up arrives, so it used to stay pushed in.
    if (_action == null) _pressed = false;
  }

  Widget _pressable({
    required Widget child,
    required double minHeight,
    double minWidth = RfButtonHeight.standard,
    String? label,
  }) {
    final enabled = _action != null;
    double pad(double v) => v < RfButtonHeight.standard ? (RfButtonHeight.standard - v) / 2 : 0;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      selected: _selected,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => _setPressed(true) : null,
        onTapUp: enabled ? (_) => _setPressed(false) : null,
        onTapCancel: enabled ? () => _setPressed(false) : null,
        onTap: enabled
            ? () {
                HapticFeedback.selectionClick();
                _action?.call();
              }
            : null,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: pad(minHeight), horizontal: pad(minWidth)),
          child: AnimatedScale(
            scale: _pressed ? 0.96 : 1,
            duration: RfDuration.press,
            curve: RfDuration.pressCurve,
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Recording pulse — Mahika §V #4 canonical pattern. Used inside the REC
/// indicator dot during active video recording. Endless 1.0 → 1.1 cycle
/// at 1000ms easeInOut to draw the eye without becoming distracting.
class RfRecordingPulse extends StatefulWidget {
  final double size;
  final Color color;
  const RfRecordingPulse({super.key, this.size = 12, this.color = RfColors.recording});

  @override
  State<RfRecordingPulse> createState() => _RfRecordingPulseState();
}

class _RfRecordingPulseState extends State<RfRecordingPulse> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: RfDuration.pulse)..repeat(reverse: true);
    _scale = Tween<double>(begin: 1.0, end: 1.1)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ScaleTransition(
      scale: _scale,
      child: Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(shape: BoxShape.circle, color: widget.color),
      ),
    );
  }
}
