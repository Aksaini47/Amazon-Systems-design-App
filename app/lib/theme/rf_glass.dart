import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'rf_colors.dart';

/// Surfaces for RF Logger.
///
/// 2026-10-10 (Sir): warm dark-grey canvas in the style of the Claude desktop
/// app, pill-shaped controls.
/// 2026-12-23 (Sir): matte. The bright gradient rim and the white arc on every
/// button are gone; a surface is now one calm fill with a hairline around it,
/// so the only thing that stands out on a screen is the button that matters.
///
/// Controls over the LIVE camera use a smoky black fill ([RfColors.smoke]) and
/// never a backdrop blur, which would re-run on every camera frame.
class RfGlass {
  RfGlass._();

  /// Translucent panel fill.
  static Color fill([double opacity = 0.14]) => RfColors.glassFill(opacity);

  /// Denser panel.
  static Color fillElevated([double opacity = 0.22]) =>
      RfColors.glassElevated(opacity);

  /// Hairline border.
  static Color border([double opacity = 0.28]) =>
      Colors.white.withValues(alpha: opacity);

  static BorderRadius radius([double r = RfRadius.card]) =>
      BorderRadius.circular(r);

  /// Card look: one flat fill and a hairline. No shadow: over a translucent
  /// fill it only ever showed through as a muddy band.
  static BoxDecoration decoration({
    double radius = RfRadius.card,
    Color? tint,
    Color? borderColor,
    double borderWidth = 1,
  }) {
    return BoxDecoration(
      borderRadius: BorderRadius.circular(radius),
      color: tint ?? RfColors.card,
      border: Border.all(
        color: borderColor ?? RfColors.hairline,
        width: borderWidth,
      ),
    );
  }

  /// Neutral warm-grey canvas gradient — barely there, just enough depth that
  /// the screen is not one flat slab.
  static LinearGradient meshGradient = const LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF282826), Color(0xFF242422)],
  );
}

/// The one primitive behind every pill, chip and round control: [tint] at
/// [strength] opacity, a whisper of light at the top edge and a hairline.
class RfGlassSurface extends StatelessWidget {
  final Widget child;
  final Color tint;
  final double strength;
  final double radius;
  final bool pressed;

  /// Hairline colour; null = the standard one.
  final Color? borderColor;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;
  final double? width;
  final double? height;

  const RfGlassSurface({
    super.key,
    required this.child,
    this.tint = Colors.white,
    this.strength = 0.08,
    this.radius = RfRadius.pill,
    this.pressed = false,
    this.borderColor,
    this.padding,
    this.alignment,
    this.width,
    this.height,
  });

  @override
  Widget build(BuildContext context) {
    // Pressed: a little lighter on dark fills, a little darker on light ones.
    final light = tint.computeLuminance() > 0.5 && strength > 0.5;
    final base = pressed ? Color.lerp(tint, light ? Colors.black : Colors.white, 0.10)! : tint;
    final fill = base.withValues(alpha: strength);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color.lerp(base, Colors.white, 0.05)!.withValues(alpha: strength), fill],
        ),
        border: Border.all(color: borderColor ?? RfColors.hairline),
      ),
      child: Container(
        width: width,
        height: height,
        padding: padding,
        alignment: alignment,
        child: child,
      ),
    );
  }
}

/// Ambient background — neutral dark-grey gradient, with an optional grid
/// pattern. No colored glow orbs (Sir 2026-08-11). The grid is opt-in — Home
/// is the only screen with the textured grid; every other screen is the flat
/// grey gradient alone.
class RfGlassBackground extends StatelessWidget {
  final Widget? child;
  final bool showGrid;

  const RfGlassBackground({
    super.key,
    this.child,
    this.showGrid = false,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(decoration: BoxDecoration(gradient: RfGlass.meshGradient)),
        if (showGrid)
          CustomPaint(painter: _GlassGridPainter(color: RfColors.textSecondary)),
        if (child != null) child!,
      ],
    );
  }
}

class _GlassGridPainter extends CustomPainter {
  // 2026-10-05 (Sir): 1.5x denser (spacing 32 -> 32/1.5) and much fainter.
  // 2026-10-10: the lines are now a light warm grey on a lighter canvas, so
  // the alpha drops again to keep the same faint look.
  static const _opacity = 0.06;
  static const _spacing = 32.0 / 1.5;
  static const _stroke = 0.5;

  final Color color;

  _GlassGridPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color.withValues(alpha: _opacity)
      ..strokeWidth = _stroke
      ..style = PaintingStyle.stroke;

    for (double x = 0; x <= size.width; x += _spacing) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y <= size.height; y += _spacing) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _GlassGridPainter old) => old.color != color;
}

/// Card / panel: flat fill, hairline, optional tap.
class RfGlassContainer extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double radius;
  final Color? tint;
  final Color? borderColor;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const RfGlassContainer({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.radius = RfRadius.card,
    this.tint,
    this.borderColor,
    this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    Widget content = Padding(padding: padding ?? EdgeInsets.zero, child: child);
    if (onTap != null || onLongPress != null) {
      content = InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: shape,
        splashColor: Colors.white.withValues(alpha: 0.06),
        highlightColor: Colors.white.withValues(alpha: 0.05),
        child: content,
      );
    }
    // The Material sits on top of the fill: a press is visible, also that of a
    // list tile or a switch row inside the card.
    content = DecoratedBox(
      decoration: RfGlass.decoration(radius: radius, tint: tint, borderColor: borderColor),
      child: ClipRRect(
        borderRadius: shape,
        child: Material(type: MaterialType.transparency, child: content),
      ),
    );
    return margin == null ? content : Padding(padding: margin!, child: content);
  }
}

/// A big tappable card that gives slightly under the finger (Home's mode
/// cards, the QC verdict cards).
class RfPressCard extends StatefulWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double radius;
  final Color? tint;
  final Color? borderColor;
  final VoidCallback? onTap;

  /// Read out by TalkBack; null = the texts inside the card.
  final String? semanticLabel;

  const RfPressCard({
    super.key,
    required this.child,
    this.padding,
    this.radius = RfRadius.lg,
    this.tint,
    this.borderColor,
    this.onTap,
    this.semanticLabel,
  });

  @override
  State<RfPressCard> createState() => _RfPressCardState();
}

class _RfPressCardState extends State<RfPressCard> {
  bool _pressed = false;

  void _set(bool v) {
    if (_pressed != v && mounted) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final tint = widget.tint ?? RfColors.card;
    final card = AnimatedContainer(
      duration: RfDuration.fade,
      padding: widget.padding,
      decoration: RfGlass.decoration(
        radius: widget.radius,
        tint: _pressed ? Color.alphaBlend(Colors.white.withValues(alpha: 0.06), tint) : tint,
        borderColor: widget.borderColor,
      ),
      child: widget.child,
    );
    if (widget.onTap == null) return card;
    return Semantics(
      container: true,
      button: true,
      label: widget.semanticLabel,
      excludeSemantics: widget.semanticLabel != null,
      onTap: widget.semanticLabel != null ? widget.onTap : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _set(true),
        onTapUp: (_) => _set(false),
        onTapCancel: () => _set(false),
        onTap: () {
          HapticFeedback.selectionClick();
          widget.onTap!();
        },
        child: AnimatedScale(
          scale: _pressed ? 0.98 : 1,
          duration: RfDuration.press,
          curve: RfDuration.pressCurve,
          child: card,
        ),
      ),
    );
  }
}

/// App scaffold with the neutral grey background.
///
/// [showGrid] defaults to false — the textured grid is a Home-only accent
/// (Sir 2026-08-11); every other screen renders the flat grey gradient.
class RfGlassScaffold extends StatelessWidget {
  final PreferredSizeWidget? appBar;
  final Widget body;
  final Widget? floatingActionButton;
  final bool extendBodyBehindAppBar;
  final bool showGrid;

  const RfGlassScaffold({
    super.key,
    this.appBar,
    required this.body,
    this.floatingActionButton,
    this.extendBodyBehindAppBar = false,
    this.showGrid = false,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: RfColors.bg,
      extendBodyBehindAppBar: extendBodyBehindAppBar,
      appBar: appBar,
      floatingActionButton: floatingActionButton,
      body: RfGlassBackground(
        showGrid: showGrid,
        child: body,
      ),
    );
  }
}

/// App bar — transparent over the page with a hairline underneath, the way
/// the Claude desktop header sits on its canvas. (It used to blur; there is
/// nothing behind it to blur, so that was pure compositing cost.)
class RfGlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  final String? title;
  final Widget? titleWidget;
  final List<Widget>? actions;
  final Widget? leading;
  final bool centerTitle;
  final PreferredSizeWidget? bottom;

  const RfGlassAppBar({
    super.key,
    this.title,
    this.titleWidget,
    this.actions,
    this.leading,
    this.centerTitle = false,
    this.bottom,
  });

  @override
  Size get preferredSize =>
      Size.fromHeight(kToolbarHeight + (bottom?.preferredSize.height ?? 0));

  @override
  Widget build(BuildContext context) {
    final hasLeading = leading != null || (ModalRoute.of(context)?.impliesAppBarDismissal ?? false);
    return AppBar(
      backgroundColor: Colors.transparent,
      foregroundColor: RfColors.textPrimary,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: centerTitle,
      // An AppBar forces its leading to 56x56, which stretched our round
      // buttons into big discs. Center gives them their own size back.
      leading: leading == null ? null : Center(child: leading),
      // The title sits close to the back arrow or button, at the same place on
      // every screen, and leaves a 360 dp phone room for four buttons.
      leadingWidth: leading == null ? 48 : 56,
      titleSpacing: hasLeading ? 0 : RfSpace.page,
      title: titleWidget ??
          (title != null
              ? Text(
                  title!,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                )
              : null),
      actions: actions,
      bottom: bottom,
      shape: Border(
        bottom: BorderSide(color: RfGlass.border(0.08)),
      ),
    );
  }
}

/// Bottom sheet shell — solid elevated grey, rounded top, hairline.
class RfGlassSheet extends StatelessWidget {
  final Widget child;
  final double? maxHeightFactor;

  const RfGlassSheet({
    super.key,
    required this.child,
    this.maxHeightFactor,
  });

  @override
  Widget build(BuildContext context) {
    final maxH = maxHeightFactor != null
        ? MediaQuery.sizeOf(context).height * maxHeightFactor!
        : null;

    return Container(
      constraints: maxH != null ? BoxConstraints(maxHeight: maxH) : null,
      clipBehavior: Clip.antiAlias,
      decoration: const ShapeDecoration(
        color: RfColors.card,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: RfColors.hairline),
          borderRadius: BorderRadius.vertical(top: Radius.circular(RfRadius.sheet)),
        ),
      ),
      child: child,
    );
  }
}

/// The small grab bar at the top of a sheet that can be dragged away.
class RfSheetHandle extends StatelessWidget {
  const RfSheetHandle({super.key});

  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          margin: const EdgeInsets.only(top: 8, bottom: 8),
          width: 36,
          height: 4,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.24),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      );
}
