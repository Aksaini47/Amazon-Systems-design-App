import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart' show CameraException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/permission_service.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import 'rf_button.dart';

// Everything that floats over the live camera: shutter, pills, hints and the
// full-screen states. Smoky black, never a backdrop blur — that would run
// again for every camera frame.

/// White text over a moving picture: the shadow keeps it readable on a white
/// label. Not blurred: Impeller remembers a blurred one together with its
/// place, and it stays behind when the pill moves (Flutter 3.44: the lock of
/// the frame button was seen under the running time).
const _overVideo = [Shadow(color: Colors.black54, offset: Offset(0, 1))];

/// Gives under the finger; tells TalkBack what it is.
class _Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final String label;
  final bool? selected;

  /// Shutter and Stop answer with a stronger tick than the small controls.
  final bool strong;

  const _Pressable({
    required this.child,
    required this.onTap,
    required this.label,
    this.selected,
    this.strong = false,
  });

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false;

  void _set(bool down) {
    if (_down != down && mounted) setState(() => _down = down);
  }

  void _tap() {
    unawaited(widget.strong ? HapticFeedback.mediumImpact() : HapticFeedback.selectionClick());
    widget.onTap?.call();
  }

  @override
  void didUpdateWidget(covariant _Pressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onTap == null) _down = false;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: widget.label,
      excludeSemantics: true,
      onTap: enabled ? _tap : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => _set(true) : null,
        onTapUp: enabled ? (_) => _set(false) : null,
        onTapCancel: enabled ? () => _set(false) : null,
        onTap: enabled ? _tap : null,
        child: AnimatedScale(
          scale: _down ? 0.94 : 1,
          duration: RfDuration.press,
          curve: RfDuration.pressCurve,
          child: widget.child,
        ),
      ),
    );
  }
}

/// What the next tap on the shutter does. The button shows it: white disc =
/// photo, red disc = video, red square = stop.
enum ShutterLook { photo, video, stop }

/// The big round button at the bottom of the camera.
class RfShutterButton extends StatelessWidget {
  static const size = 80.0;

  final ShutterLook look;

  /// What TalkBack says: "Take photo: product front", "Stop recording".
  final String label;
  final VoidCallback? onTap;

  /// Working on the last tap.
  final bool busy;

  const RfShutterButton({
    super.key,
    this.look = ShutterLook.photo,
    required this.label,
    required this.onTap,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final stop = look == ShutterLook.stop;
    final inner = stop ? 32.0 : 60.0;
    final enabled = onTap != null;
    return _Pressable(
      onTap: busy ? null : onTap,
      label: label,
      strong: true,
      child: SizedBox.square(
        dimension: size,
        child: Stack(alignment: Alignment.center, children: [
          DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0x40000000),
              border: Border.all(color: Colors.white.withValues(alpha: busy || !enabled ? 0.4 : 1), width: 4),
            ),
            child: const SizedBox.expand(),
          ),
          if (busy)
            const SizedBox.square(
              dimension: size - 4,
              child: CircularProgressIndicator(strokeWidth: 4, color: Colors.white),
            ),
          AnimatedContainer(
            duration: RfDuration.press,
            curve: RfDuration.pressCurve,
            width: inner,
            height: inner,
            decoration: BoxDecoration(
              color: (look == ShutterLook.photo ? Colors.white : RfColors.recording)
                  .withValues(alpha: busy || !enabled ? 0.4 : 1),
              borderRadius: BorderRadius.circular(stop ? 8 : inner / 2),
            ),
          ),
        ]),
      ),
    );
  }
}

/// The shutter in the middle, one control on each side of it.
class ShutterRow extends StatelessWidget {
  final RfShutterButton shutter;
  final Widget? left;
  final Widget? right;
  const ShutterRow({super.key, required this.shutter, this.left, this.right});

  @override
  Widget build(BuildContext context) {
    Widget side(Widget? child) => Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Center(child: child == null ? null : FittedBox(fit: BoxFit.scaleDown, child: child)),
          ),
        );
    return SizedBox(
      height: RfShutterButton.size,
      child: Row(children: [side(left), shutter, side(right)]),
    );
  }
}

/// Smoky pill for a control over the live picture.
class CameraPill extends StatelessWidget {
  static const height = RfButtonHeight.standard;

  final Widget child;
  final EdgeInsetsGeometry padding;

  /// White with dark content, for something that is switched on.
  final bool on;

  const CameraPill({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
    this.on = false,
  });

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: const BoxConstraints(minHeight: height),
        child: RfGlassSurface(
          tint: on ? RfColors.textPrimary : Colors.black,
          strength: on ? 0.94 : RfColors.smoke.a,
          borderColor: const Color(0x33FFFFFF),
          padding: padding,
          child: Center(widthFactor: 1, heightFactor: 1, child: child),
        ),
      );
}

/// A [CameraPill] with icon and label that can be tapped. Null [onTap] = shown,
/// but not available right now.
class CameraPillButton extends StatelessWidget {
  final IconData icon;
  final String label;

  /// What TalkBack says when the label alone does not tell.
  final String? semanticLabel;
  final VoidCallback? onTap;
  final bool on;
  final bool dimmed;

  const CameraPillButton({
    super.key,
    required this.icon,
    required this.label,
    this.semanticLabel,
    required this.onTap,
    this.on = false,
    this.dimmed = false,
  });

  @override
  Widget build(BuildContext context) {
    final color = on ? RfColors.ink : Colors.white.withValues(alpha: dimmed ? 0.6 : 1);
    final shadows = on ? null : _overVideo;
    return _Pressable(
      onTap: onTap,
      label: semanticLabel ?? label,
      selected: on ? true : null,
      child: CameraPill(
        on: on,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 18, color: color, shadows: shadows),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600, shadows: shadows),
          ),
        ]),
      ),
    );
  }
}

/// One choice in a [CameraOptionStrip].
typedef CameraOption = ({String label, String name, bool active, VoidCallback? onTap});

/// Zoom steps or photo frames side by side; the chosen one is white.
class CameraOptionStrip extends StatelessWidget {
  final List<CameraOption> options;
  const CameraOptionStrip({super.key, required this.options});

  @override
  Widget build(BuildContext context) => CameraPill(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (final o in options)
            _Pressable(
              onTap: o.onTap,
              label: o.name,
              selected: o.active,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 48, minHeight: CameraPill.height),
                child: Center(
                  widthFactor: 1,
                  child: AnimatedContainer(
                    duration: RfDuration.fade,
                    constraints: const BoxConstraints(minWidth: 44, minHeight: 38),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: o.active ? RfColors.textPrimary : const Color(0x00FAF9F5),
                      borderRadius: BorderRadius.circular(RfRadius.pill),
                    ),
                    child: Text(
                      o.label,
                      style: TextStyle(
                        color: o.active ? RfColors.ink : Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      );
}

/// 1× 2× 3×. After a pinch the nearest step shows the real value ("1.6×").
class CameraZoomStrip extends StatelessWidget {
  final List<double> levels;
  final double zoom;

  /// Steps the lens cannot reach are left out.
  final double max;
  final ValueChanged<double> onChanged;

  const CameraZoomStrip({
    super.key,
    required this.levels,
    required this.zoom,
    required this.max,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final usable = levels.where((l) => l <= max).toList();
    if (usable.length < 2) return const SizedBox(height: CameraPill.height);
    final nearest = usable.reduce((a, b) => (a - zoom).abs() <= (b - zoom).abs() ? a : b);
    return CameraOptionStrip(options: [
      for (final level in usable)
        (
          label: level != nearest || (level - zoom).abs() < 0.05
              ? '${level.toInt()}×'
              : '${zoom.toStringAsFixed(1)}×',
          name: 'Zoom ${level.toInt()}x',
          active: level == nearest,
          onTap: () => onChanged(level),
        ),
    ]);
  }
}

/// What to do now, above the picture: "2 of 5 · Product front".
class CameraHint extends StatelessWidget {
  final String? step;
  final String text;

  /// Colour of the step, the mode's own.
  final Color accent;

  /// Something to read before going on (amber).
  final bool alert;

  const CameraHint({super.key, this.step, required this.text, required this.accent, this.alert = false});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      container: true,
      child: AnimatedSwitcher(
        duration: RfDuration.fade,
        child: RfGlassSurface(
          key: ValueKey('$step$text'),
          tint: Colors.black,
          strength: 0.66,
          radius: RfRadius.sheet,
          borderColor: alert ? RfColors.amber : const Color(0x33FFFFFF),
          padding: EdgeInsets.fromLTRB(step == null ? 16 : 7, 7, 16, 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (step != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: Color.lerp(accent, Colors.black, 0.18),
                  borderRadius: BorderRadius.circular(RfRadius.pill),
                ),
                child: Text(step!, style: RfType.tag.copyWith(color: Colors.white, fontSize: 12)),
              ),
              const SizedBox(width: 10),
            ],
            Flexible(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Text(
                  text,
                  textAlign: step == null ? TextAlign.center : TextAlign.start,
                  style: TextStyle(
                    color: alert ? RfColors.amber : Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                  ),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Red dot, running time and whether sound is recorded.
class RecPill extends StatefulWidget {
  final Stopwatch stopwatch;
  final bool withSound;
  const RecPill({super.key, required this.stopwatch, required this.withSound});

  /// 75 s -> "01:15", an hour and more -> "1:02:03".
  static String label(Duration d) {
    String two(int v) => v.toString().padLeft(2, '0');
    final rest = '${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
    return d.inHours > 0 ? '${d.inHours}:$rest' : rest;
  }

  @override
  State<RecPill> createState() => _RecPillState();
}

class _RecPillState extends State<RecPill> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    // Only this pill is rebuilt every second, not the camera screen.
    _tick = Timer.periodic(const Duration(milliseconds: 500), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final time = RecPill.label(widget.stopwatch.elapsed);
    return Semantics(
      container: true,
      label: 'Recording, $time, ${widget.withSound ? 'with sound' : 'no sound'}',
      excludeSemantics: true,
      child: CameraPill(
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const RfRecordingPulse(size: 10),
          const SizedBox(width: 8),
          Text(
            time,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            widget.withSound ? Icons.mic_rounded : Icons.mic_off_rounded,
            size: 16,
            color: Colors.white.withValues(alpha: widget.withSound ? 1 : 0.7),
          ),
        ]),
      ),
    );
  }
}

/// The photo just taken; a tap takes it again.
class RetakePill extends StatelessWidget {
  final String path;

  /// "Product front".
  final String name;
  final VoidCallback? onTap;

  const RetakePill({super.key, required this.path, required this.name, required this.onTap});

  @override
  Widget build(BuildContext context) => _Pressable(
        onTap: onTap,
        label: 'Take again: $name',
        child: CameraPill(
          padding: const EdgeInsets.only(left: 5, right: 14),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            ClipOval(
              child: Container(
                width: 36,
                height: 36,
                color: RfColors.grey, // until the picture is read
                child: Image.file(
                  File(path),
                  key: ValueKey(path),
                  fit: BoxFit.cover,
                  cacheWidth: 120,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) => const Icon(Icons.image_outlined, size: 18, color: Colors.white),
                ),
              ),
            ),
            const SizedBox(width: 8),
            const Text(
              'Retake',
              style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600, shadows: _overVideo),
            ),
          ]),
        ),
      );
}

/// Seconds left before a photo takes itself.
class CountdownNumber extends StatelessWidget {
  final int seconds;
  const CountdownNumber(this.seconds, {super.key});

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Container(
          width: 136,
          height: 136,
          alignment: Alignment.center,
          decoration: const BoxDecoration(shape: BoxShape.circle, color: RfColors.smoke),
          child: TweenAnimationBuilder<double>(
            key: ValueKey(seconds),
            tween: Tween(begin: 1.2, end: 1),
            duration: RfDuration.slide,
            curve: RfDuration.enter,
            builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
            child: Text(
              '$seconds',
              textScaler: TextScaler.noScaling,
              style: const TextStyle(color: Colors.white, fontSize: 80, fontWeight: FontWeight.w700, height: 1),
            ),
          ),
        ),
      );
}

/// Covers the camera while something runs that must not be interrupted. Takes
/// all taps; [onLeave] is offered only when it takes unusually long.
class CameraVeil extends StatelessWidget {
  final String text;
  final IconData? icon;
  final VoidCallback? onLeave;

  /// 1 = nothing of the camera shows through.
  final double strength;

  const CameraVeil(this.text, {super.key, this.icon, this.onLeave, this.strength = 0.72});

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Colors.black.withValues(alpha: strength),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(RfSpace.xxl),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (icon != null) ...[
                Icon(icon, size: 44, color: RfColors.successLight),
                const SizedBox(height: RfSpace.lg),
              ] else ...[
                const SizedBox.square(
                  dimension: 32,
                  child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
                ),
                const SizedBox(height: RfSpace.lg),
              ],
              Semantics(
                liveRegion: true,
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: RfType.label.copyWith(fontSize: 15, color: Colors.white, height: 1.35),
                ),
              ),
              if (onLeave != null) ...[
                const SizedBox(height: RfSpace.xl),
                Text(
                  'This takes longer than usual. It goes on by itself if you leave.',
                  textAlign: TextAlign.center,
                  style: RfType.caption.copyWith(fontSize: 13),
                ),
                const SizedBox(height: RfSpace.md),
                RfButton.secondary(label: 'Leave', onPressed: onLeave),
              ],
            ]),
          ),
        ),
      );
}

/// The camera cannot go on: what happened, where the files are, what to do.
class CameraProblem extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;

  /// Opens the page of the phone settings where this is solved; null when it
  /// is not a matter of permission.
  final Future<void> Function()? openSettings;
  final String retryLabel;
  final VoidCallback onRetry;

  /// One more way to go on, next to [onRetry].
  final String? otherLabel;
  final VoidCallback? onOther;
  final VoidCallback onClose;

  const CameraProblem({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.openSettings,
    this.retryLabel = 'Try again',
    required this.onRetry,
    this.otherLabel,
    this.onOther,
    required this.onClose,
  });

  /// Why the camera did not open.
  factory CameraProblem.opening(Object error, {required VoidCallback onRetry, required VoidCallback onClose}) {
    final code = error is CameraException ? error.code : '';
    final denied = code.toLowerCase().contains('denied');
    final (icon, title, message) = denied
        ? (
            Icons.no_photography_outlined,
            'Camera is not allowed',
            'Turn on the camera for RF Logger in the phone settings, then come back here.',
          )
        : code == 'noCamera'
            ? (
                Icons.no_photography_outlined,
                'No camera found',
                'This phone reports no camera. Restart the phone, then try again.',
              )
            : (
                Icons.videocam_off_outlined,
                'Camera is busy',
                'Another app may be using it. Close that app, wait a moment and try again.',
              );
    return CameraProblem(
      icon: icon,
      title: title,
      message: message,
      openSettings: denied ? PermissionService.openSettings : null,
      onRetry: onRetry,
      onClose: onClose,
    );
  }

  @override
  Widget build(BuildContext context) {
    final buttons = [
      if (openSettings != null) ...[
        RfButton.primary(
          label: 'Open settings',
          icon: Icons.settings_outlined,
          fullWidth: true,
          onPressed: openSettings,
        ),
        RfButton.secondary(label: retryLabel, fullWidth: true, onPressed: onRetry),
      ] else
        RfButton.primary(label: retryLabel, icon: Icons.refresh_rounded, fullWidth: true, onPressed: onRetry),
      if (otherLabel != null) RfButton.secondary(label: otherLabel!, fullWidth: true, onPressed: onOther),
      RfButton.secondary(label: 'Close', fullWidth: true, onPressed: onClose),
    ];
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(RfSpace.xxl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: RfColors.card,
                shape: BoxShape.circle,
                border: Border.all(color: RfColors.hairline),
              ),
              child: Icon(icon, size: 32, color: RfColors.errorText),
            ),
            const SizedBox(height: RfSpace.xl),
            Text(title, textAlign: TextAlign.center, style: RfType.title),
            const SizedBox(height: RfSpace.sm),
            Text(
              message,
              textAlign: TextAlign.center,
              style: RfType.body.copyWith(color: RfColors.textSecondary, height: 1.45),
            ),
            const SizedBox(height: RfSpace.xxl),
            for (final (i, button) in buttons.indexed) ...[
              if (i > 0) const SizedBox(height: RfSpace.md),
              button,
            ],
          ]),
        ),
      ),
    );
  }
}
