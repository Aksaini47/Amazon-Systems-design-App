import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../models/capture_session.dart';
import '../../services/draft_save_service.dart';
import '../../theme/rf_colors.dart';
import '../../theme/rf_glass.dart';
import '../../widgets/rf_button.dart';
import '../../widgets/rf_feedback.dart';
import '../photo_capture_screen.dart';
import 'gallery_items.dart';
import 'gallery_widgets.dart';
import 'photo_viewer.dart';

int _photoRevision = 0;

/// Call after a photo file was replaced, swapped or removed. Pictures are
/// cached by path, and those paths now hold other pictures: without this the
/// old one stays on screen and the operator repeats the change.
void photosChanged() {
  PaintingBinding.instance.imageCache
    ..clear()
    ..clearLiveImages();
  _photoRevision++;
}

/// A photo from disk, decoded no larger than [cacheWidth] pixels.
class GalleryPhoto extends StatelessWidget {
  final String path;
  final int cacheWidth;

  const GalleryPhoto(this.path, {super.key, required this.cacheWidth});

  @override
  Widget build(BuildContext context) => Image.file(
        File(path),
        // A new key makes a picture already on screen load again.
        key: ValueKey('$path#$_photoRevision'),
        fit: BoxFit.cover,
        cacheWidth: cacheWidth,
        errorBuilder: (_, __, ___) => const ColoredBox(
          color: Colors.black,
          child: Center(child: Icon(Icons.broken_image_outlined, color: RfColors.textMuted)),
        ),
      );
}

/// The photos of an order or a draft, two in a row, with an "Add photo" tile
/// for each side in [missing].
class PhotoGrid extends StatelessWidget {
  final List<SidePhoto> photos;
  final List<PhotoSide> missing;

  /// Null = the photos can only be looked at.
  final ValueChanged<SidePhoto>? onEdit;
  final ValueChanged<PhotoSide>? onAdd;

  const PhotoGrid({
    super.key,
    required this.photos,
    this.missing = const [],
    this.onEdit,
    this.onAdd,
  });

  @override
  Widget build(BuildContext context) {
    return GridView.extent(
      shrinkWrap: true,
      primary: false,
      padding: EdgeInsets.zero,
      physics: const NeverScrollableScrollPhysics(),
      maxCrossAxisExtent: 240,
      mainAxisSpacing: RfSpace.sm,
      crossAxisSpacing: RfSpace.sm,
      children: [
        for (final side in [...photoSideOrder, null]) ...[
          for (final p in photos)
            if (p.side == side) _photo(context, p),
          if (side != null && missing.contains(side)) _addTile(side),
        ],
      ],
    );
  }

  Widget _photo(BuildContext context, SidePhoto p) {
    final name = p.side == null ? 'Photo' : DraftSaveService.labelForSide(p.side!);
    final edit = onEdit == null ? null : () => onEdit!(p);
    return ClipRRect(
      borderRadius: BorderRadius.circular(RfRadius.card),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Semantics(
            container: true,
            button: true,
            label: 'Open $name',
            excludeSemantics: true,
            onTap: () => openPhotoViewer(context, photos, photos.indexOf(p)),
            child: GestureDetector(
              onTap: () => openPhotoViewer(context, photos, photos.indexOf(p)),
              onLongPress: edit,
              child: GalleryPhoto(p.path, cacheWidth: 600),
            ),
          ),
          Positioned(
            left: RfSpace.sm,
            right: RfSpace.sm,
            bottom: RfSpace.sm,
            child: IgnorePointer(
              child: Align(
                alignment: Alignment.centerLeft,
                child: RfTag(name, color: RfColors.ink, solid: true),
              ),
            ),
          ),
          if (edit != null)
            Positioned(
              top: 0,
              right: 0,
              child: RfIconButton(
                icon: Icons.more_vert_rounded,
                size: 32,
                onCamera: true,
                tooltip: 'Change $name',
                onPressed: edit,
              ),
            ),
        ],
      ),
    );
  }

  Widget _addTile(PhotoSide side) {
    return RfGlassContainer(
      borderColor: RfColors.amber.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(RfSpace.sm),
      onTap: onAdd == null ? null : () => onAdd!(side),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Icon(Icons.add_a_photo_outlined, color: RfColors.amber, size: 28),
          const SizedBox(height: RfSpace.sm),
          const Text('Add photo', textAlign: TextAlign.center, style: RfType.label),
          const SizedBox(height: 2),
          Text(DraftSaveService.labelForSide(side), textAlign: TextAlign.center, style: RfType.caption),
        ],
      ),
    );
  }
}

/// Opens the in-app camera, one screen at a time.
///
/// The camera screen lets go of the camera only once it has slid away, and the
/// phone needs a moment more to release it. A screen that opens the camera
/// before that (the next photo, the label scanner) loses it again to the one
/// that is leaving.
class PhotoCamera {
  Future<void> _free = Future.value();
  bool _open = false;

  /// Completes when the camera can be opened again.
  Future<void> get free => _free;

  /// Null = cancelled.
  Future<XFile?> shoot(BuildContext context, String title) async {
    if (_open) return null;
    _open = true;
    final navigator = Navigator.of(context);
    try {
      await _free;
      if (!navigator.mounted) return null;
      final route = MaterialPageRoute<XFile>(
        fullscreenDialog: true,
        builder: (_) => PhotoCaptureScreen(title: title),
      );
      _free = route.completed.then((_) => Future<void>.delayed(const Duration(milliseconds: 400)));
      return await navigator.push(route);
    } finally {
      _open = false;
    }
  }
}

// ─── Sheets ──────────────────────────────────────────────────────────────

enum PhotoAction { replace, changeSide, remove }

/// What to do with one photo; null = nothing.
Future<PhotoAction?> askPhotoAction(
  BuildContext context, {
  required String title,
  bool canReplace = true,
  bool canChangeSide = false,
}) =>
    showChoices(
      context,
      title: title,
      rows: [
        if (canReplace) (PhotoAction.replace, Icons.photo_camera_outlined, 'Replace photo', RfColors.textPrimary),
        if (canChangeSide) (PhotoAction.changeSide, Icons.label_outline_rounded, 'Change side', RfColors.textPrimary),
        (PhotoAction.remove, Icons.delete_outline_rounded, 'Remove photo', RfColors.errorText),
      ],
    );

/// Which side a photo shows; [current] is ticked and cannot be picked.
Future<PhotoSide?> askPhotoSide(
  BuildContext context, {
  required String title,
  String? message,
  required List<PhotoSide> sides,
  PhotoSide? current,
}) =>
    showChoices(
      context,
      title: title,
      message: message,
      current: current,
      rows: [
        for (final side in sides)
          (side, Icons.photo_outlined, DraftSaveService.labelForSide(side), RfColors.textPrimary),
      ],
    );
