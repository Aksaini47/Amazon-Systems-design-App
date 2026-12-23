import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

import '../theme/rf_colors.dart';

/// The live camera picture, cut to the photo frame the operator chose.
///
/// The picture is never stretched: it is laid out at the smallest size that
/// covers the frame, and what sticks out is clipped. The frame stays the same
/// while a video is recorded, so nothing jumps when recording starts. (The
/// video itself is always 9:16, the plugin cannot crop it; photos are cut to
/// the frame when they are stored.)
///
/// Tap focuses, two fingers zoom.
class CapturePreview extends StatefulWidget {
  final CameraController camera;

  /// Width / height of the frame; null fills the screen.
  final double? frame;

  /// Room taken by the controls above and below. The frame is centred in what
  /// is left between them, or as near to it as it fits.
  final EdgeInsets controls;

  /// The current zoom, and where a pinch wants it.
  final double zoom;
  final ValueChanged<double> onZoom;

  const CapturePreview({
    super.key,
    required this.camera,
    required this.zoom,
    required this.onZoom,
    this.frame,
    this.controls = EdgeInsets.zero,
  });

  @override
  State<CapturePreview> createState() => _CapturePreviewState();
}

class _CapturePreviewState extends State<CapturePreview> {
  double _zoomAtStart = 1;
  Offset? _focusAt;
  Timer? _focusTimer;

  @override
  void dispose() {
    _focusTimer?.cancel();
    super.dispose();
  }

  Future<void> _focus(Offset at, Rect view, Rect picture) async {
    if (!view.contains(at)) return;
    setState(() => _focusAt = at);
    _focusTimer?.cancel();
    _focusTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _focusAt = null);
    });
    final point = Offset(
      ((at.dx - picture.left) / picture.width).clamp(0.0, 1.0),
      ((at.dy - picture.top) / picture.height).clamp(0.0, 1.0),
    );
    try {
      await widget.camera.setFocusPoint(point);
      await widget.camera.setExposurePoint(point);
    } catch (e) {
      debugPrint('Focus point not supported: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final area = constraints.biggest;

      var width = area.width;
      var height = area.height;
      final frame = widget.frame;
      if (frame != null) {
        height = width / frame;
        if (height > area.height) {
          height = area.height;
          width = height * frame;
        }
      }
      final free = area.height - widget.controls.vertical;
      final top = (widget.controls.top + (free - height) / 2).clamp(0.0, area.height - height);
      final view = Rect.fromLTWH((area.width - width) / 2, top, width, height);

      return ValueListenableBuilder<CameraValue>(
        valueListenable: widget.camera,
        builder: (context, value, _) {
          // The plugin reports the sensor's landscape shape; upright it is the
          // inverse.
          final upright = value.previewSize == null ? 9 / 16 : 1 / value.aspectRatio;
          final wider = width / height > upright;
          final size = wider ? Size(width, width / upright) : Size(height * upright, height);
          final picture = Rect.fromCenter(center: view.center, width: size.width, height: size.height);

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            // TalkBack would read it as one nameless button the size of the
            // screen. It has the zoom buttons, and the camera focuses by itself.
            excludeFromSemantics: true,
            onTapUp: (d) => _focus(d.localPosition, view, picture),
            onScaleStart: (_) => _zoomAtStart = widget.zoom,
            onScaleUpdate: (d) {
              if (d.pointerCount > 1) widget.onZoom(_zoomAtStart * d.scale);
            },
            child: Stack(children: [
              Positioned.fromRect(
                rect: view,
                child: RepaintBoundary(
                  child: ClipRect(
                    child: OverflowBox(
                      minWidth: size.width,
                      maxWidth: size.width,
                      minHeight: size.height,
                      maxHeight: size.height,
                      child: CameraPreview(widget.camera),
                    ),
                  ),
                ),
              ),
              if (frame != null)
                Positioned.fromRect(
                  rect: view,
                  child: const IgnorePointer(child: CustomPaint(painter: _FrameCorners())),
                ),
              if (_focusAt != null)
                Positioned(
                  left: _focusAt!.dx - 32,
                  top: _focusAt!.dy - 32,
                  child: IgnorePointer(child: _FocusRing(key: ValueKey(_focusAt))),
                ),
            ]),
          );
        },
      );
    });
  }
}

/// Shrinks onto the spot that was tapped.
class _FocusRing extends StatelessWidget {
  const _FocusRing({super.key});

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: 1.25, end: 1),
        duration: RfDuration.slide,
        curve: RfDuration.enter,
        builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
        child: Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2),
          ),
        ),
      );
}

/// White corner brackets on the frame, with a dark edge so that they show on
/// a white label too.
class _FrameCorners extends CustomPainter {
  const _FrameCorners();

  static const _arm = 24.0;
  static const _inset = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    void corner(double x, double y, double dx, double dy) => path
      ..moveTo(x, y + dy)
      ..lineTo(x, y)
      ..lineTo(x + dx, y);
    final right = size.width - _inset;
    final bottom = size.height - _inset;
    corner(_inset, _inset, _arm, _arm);
    corner(right, _inset, -_arm, _arm);
    corner(_inset, bottom, _arm, -_arm);
    corner(right, bottom, -_arm, -_arm);

    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas
      ..drawPath(path, line..color = const Color(0x66000000)..strokeWidth = 5)
      ..drawPath(path, line..color = Colors.white..strokeWidth = 2.5);
  }

  @override
  bool shouldRepaint(covariant _FrameCorners oldDelegate) => false;
}
