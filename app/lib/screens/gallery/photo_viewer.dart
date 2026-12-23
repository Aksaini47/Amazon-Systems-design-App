import 'dart:io';

import 'package:flutter/material.dart';

import '../../services/draft_save_service.dart';
import '../../theme/rf_colors.dart';
import '../../utils/video_gestures.dart';
import '../../widgets/rf_button.dart';
import 'gallery_items.dart';

/// Shows [photos] full screen, starting at [index].
Future<void> openPhotoViewer(BuildContext context, List<SidePhoto> photos, int index) =>
    Navigator.of(context).push<void>(PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 200),
      reverseTransitionDuration: const Duration(milliseconds: 160),
      pageBuilder: (_, __, ___) => _PhotoViewer(photos: photos, index: index),
      transitionsBuilder: (_, animation, __, child) => FadeTransition(opacity: animation, child: child),
    ));

/// Swipe between photos, pinch or double-tap to zoom.
class _PhotoViewer extends StatefulWidget {
  final List<SidePhoto> photos;
  final int index;
  const _PhotoViewer({required this.photos, required this.index});

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer> with SingleTickerProviderStateMixin {
  late int _current = widget.index;
  late final PageController _pages = PageController(initialPage: _current);

  /// One zoom for the photo on screen; it starts over with the next one.
  final TransformationController _zoom = TransformationController();
  late final AnimationController _zoomAnim;
  Matrix4 _zoomFrom = Matrix4.identity();
  Matrix4 _zoomTo = Matrix4.identity();
  Offset _doubleTapAt = Offset.zero;
  bool _zoomed = false;

  @override
  void initState() {
    super.initState();
    _zoom.addListener(() {
      // A zoomed photo is moved with one finger: then the pages stand still.
      final zoomed = isVideoZoomed(_zoom.value);
      if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
    });
    _zoomAnim = AnimationController(vsync: this, duration: const Duration(milliseconds: 200))
      ..addListener(() {
        _zoom.value = lerpZoom(_zoomFrom, _zoomTo, Curves.easeOutCubic.transform(_zoomAnim.value));
      });
  }

  @override
  void dispose() {
    _zoomAnim.dispose();
    _zoom.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    _zoomFrom = _zoom.value.clone();
    _zoomTo = _zoomed ? Matrix4.identity() : zoomAbout(_doubleTapAt, kVideoDoubleTapZoom);
    _zoomAnim.forward(from: 0);
  }

  void _onPage(int i) {
    _zoomAnim.stop();
    _zoom.value = Matrix4.identity();
    setState(() => _current = i);
  }

  @override
  Widget build(BuildContext context) {
    final side = widget.photos[_current].side;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          PageView.builder(
            controller: _pages,
            itemCount: widget.photos.length,
            physics: _zoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
            onPageChanged: _onPage,
            itemBuilder: (_, i) => GestureDetector(
              onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
              onDoubleTap: _toggleZoom,
              child: InteractiveViewer(
                transformationController: i == _current ? _zoom : null,
                minScale: 1,
                maxScale: kVideoMaxZoom,
                onInteractionStart: (_) => _zoomAnim.stop(),
                // As big as the screen: what zoomAbout needs.
                child: SizedBox.expand(
                  child: Image.file(
                    File(widget.photos[i].path),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(Icons.broken_image_outlined, color: RfColors.textMuted, size: 64),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: RfSpace.xs, vertical: RfSpace.xs),
                child: Row(
                  children: [
                    RfIconButton(
                      icon: Icons.close_rounded,
                      onCamera: true,
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                    ),
                    Expanded(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: RfSpace.md, vertical: 6),
                          decoration: BoxDecoration(
                            color: RfColors.smoke,
                            borderRadius: BorderRadius.circular(RfRadius.pill),
                          ),
                          child: Text(
                            '${side == null ? 'Photo' : DraftSaveService.labelForSide(side)}'
                            '  ${_current + 1} / ${widget.photos.length}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: RfType.label.copyWith(fontSize: 13),
                          ),
                        ),
                      ),
                    ),
                    // As wide as the button, so the name stands in the middle.
                    const SizedBox(width: 48),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
