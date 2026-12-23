import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../models/capture_session.dart';
import '../../services/draft_save_service.dart';
import '../../services/file_naming_service.dart';
import '../../services/local_storage_service.dart';
import '../../theme/rf_colors.dart';
import '../../theme/rf_glass.dart';
import '../../utils/safe_file.dart';
import '../../widgets/rf_button.dart';
import '../../widgets/rf_feedback.dart';
import '../../widgets/rf_video_player.dart';
import '../barcode_save_popup.dart';
import '../verdict_bottom_sheet.dart';
import 'gallery_items.dart';
import 'gallery_photos.dart';
import 'gallery_widgets.dart';

/// Keeps messages clear of the button at the bottom.
const double _aboveButton = 104;

/// A recording that is not filed yet: check it, add what is missing and save
/// it under its order. Pops when the draft is saved or deleted.
class DraftDetailScreen extends StatefulWidget {
  final DraftSession session;
  const DraftDetailScreen({super.key, required this.session});

  @override
  State<DraftDetailScreen> createState() => _DraftDetailScreenState();
}

class _DraftDetailScreenState extends State<DraftDetailScreen> {
  final _storage = LocalStorageService();
  final _camera = PhotoCamera();

  late DraftSession _draft = widget.session;

  /// Finishing, or changing a file: nothing else may touch the draft then.
  bool _busy = false;
  bool _videoZoomed = false;

  void _say(String text, [RfTone tone = RfTone.success]) =>
      showRfSnack(context, text, tone: tone, bottom: _aboveButton);

  /// Runs [work] with everything else blocked.
  Future<void> _whileBusy(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Reads the draft again from disk. False when it is gone, or not to be
  /// read; then the draft on screen stays as it is.
  Future<bool> _reload({String? newPath}) async {
    try {
      final known = {..._draft.paths, if (newPath != null) newPath};
      final fresh = (await DraftSession.list(_storage))
          .where((d) => _draft.videoPath != null
              ? d.videoPath == _draft.videoPath || d.videoPath == newPath
              : d.paths.any(known.contains))
          .firstOrNull;
      if (!mounted || fresh == null) return false;
      setState(() {
        // A renamed video gets a new player, which starts out not zoomed.
        if (fresh.videoPath != _draft.videoPath) _videoZoomed = false;
        _draft = fresh;
      });
      return true;
    } catch (e) {
      debugPrint('draft not reloaded: $e');
      return false;
    }
  }

  // ── Photos ──────────────────────────────────────────────────────────────

  Future<void> _editPhoto(SidePhoto photo) async {
    final side = photo.side;
    final name = side == null ? 'Photo' : DraftSaveService.labelForSide(side);
    final action = await askPhotoAction(context, title: name, canReplace: side != null && _draft.mode != null);
    if (!mounted) return;
    switch (action) {
      case PhotoAction.replace:
        await _whileBusy(() async {
          if (await _takePhoto(side!, title: 'Replace · $name', replaces: photo.path) && mounted) {
            _say('$name replaced');
          }
        });
      case PhotoAction.remove:
        await _removePhoto(photo, name);
      case PhotoAction.changeSide || null:
    }
  }

  Future<void> _addPhoto(PhotoSide side) => _whileBusy(() async {
        final name = DraftSaveService.labelForSide(side);
        if (await _takePhoto(side, title: name) && mounted) _say('$name added');
      });

  /// Takes one photo and stores it with the draft. False when it was cancelled
  /// or could not be stored (that is said here).
  Future<bool> _takePhoto(PhotoSide side, {required String title, String? replaces}) async {
    final shot = await _camera.shoot(context, title);
    if (shot == null || !mounted) return false;
    try {
      final path = await DraftSaveService.saveCapturedPhoto(
        shot,
        _draft.mode!,
        side,
        _storage,
        draftPaths: _draft.paths,
        replaces: replaces,
      );
      // Only now: the old photo is all there is until the new one is stored.
      if (replaces != null) await _storage.deleteDraft(replaces);
      photosChanged();
      await _reload(newPath: path);
      return mounted;
    } catch (e) {
      debugPrint('draft photo not stored: $e');
      if (mounted) _say('The photo could not be saved. Check the free space and try again.', RfTone.error);
      return false;
    }
  }

  Future<void> _removePhoto(SidePhoto photo, String name) async {
    final ok = await showRfConfirm(
      context,
      title: 'Remove this photo?',
      message: '$name will be deleted for good.',
      confirmLabel: 'Remove',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _whileBusy(() async {
      final gone = await _storage.deleteDraft(photo.path);
      final still = await _reload();
      if (!mounted) return;
      if (!gone) {
        _say('The photo could not be removed.', RfTone.error);
      } else if (!still && _draft.paths.length == 1) {
        closeScreen(context, true); // that was all there was
      } else {
        _say('$name removed');
      }
    });
  }

  // ── Packing or return ───────────────────────────────────────────────────

  Future<CaptureMode?> _askMode() => showChoices(
        context,
        title: 'Packing or return?',
        message: 'This video was recovered after a crash, and nothing says which it is.'
            '${_draft.videoBroken ? '' : ' Play it if you are not sure.'}',
        rows: const [
          (CaptureMode.pk, Icons.inventory_2_outlined, 'Packing', RfColors.textPrimary),
          (CaptureMode.rt, Icons.assignment_return_outlined, 'Return', RfColors.textPrimary),
        ],
      );

  /// Writes [mode] into the name of a recovered video. The photos added next
  /// are matched to it by name, so without this they would become a draft of
  /// their own.
  Future<bool> _setMode(CaptureMode mode) async {
    final old = _draft.videoPath!;
    final name = FileNamingService.recoveredVideoName(
      _draft.takenAt,
      mode: mode,
      tag: FileNamingService.parcelTagOf(baseName(old)) ?? FileNamingService.newParcelTag(),
    );
    try {
      final path = old.substring(0, old.length - baseName(old).length) + name;
      await File(old).rename(path);
      if (await _reload(newPath: path)) return true;
    } catch (e) {
      debugPrint('draft not renamed: $e');
    }
    if (mounted) _say('This draft could not be changed. Try again.', RfTone.error);
    return false;
  }

  void _switchMode(CaptureMode mode) => _whileBusy(() async {
        if (await _setMode(mode) && mounted) _say('Now a ${modeName(mode).toLowerCase()}');
      });

  // ── Finish and save ─────────────────────────────────────────────────────

  Future<void> _finish() => _whileBusy(() async {
        if (_draft.mode == null) {
          final mode = await _askMode();
          if (mode == null || !mounted || !await _setMode(mode) || !mounted) return;
        }
        final mode = _draft.mode!;

        if (_draft.videoBroken &&
            !await showRfConfirm(
              context,
              title: 'Save without a playable video?',
              message: 'This recording was cut off and plays nowhere. As proof, only the photos will count.',
              confirmLabel: 'Save anyway',
              icon: Icons.warning_amber_rounded,
            )) {
          return;
        }
        if (!mounted) return;

        QcVerdictResult? qc;
        if (mode == CaptureMode.rt) {
          qc = await VerdictBottomSheet.show(context, leaveLabel: 'Back to draft');
          if (qc == null || !mounted) return;
        }

        // Before the label screen: asked for afterwards, a cancelled photo
        // threw away an Order ID that had just been scanned.
        if (!await _takeMissingPhotos(mode, qc?.verdict) || !mounted) return;

        await _camera.free;
        if (!mounted) return;
        final label = await Navigator.of(context).push<Map<String, String?>>(
          MaterialPageRoute(fullscreenDialog: true, builder: (_) => BarcodeSavePopup(mode: mode)),
        );
        final orderId = label?['orderId'];
        if (orderId == null || !mounted) return;

        try {
          final saved = await DraftSaveService.promoteDraftSession(
            orderId: orderId,
            awb: label!['awb'],
            mode: mode,
            videoPath: _draft.videoPath!,
            photosBySide: await _usablePhotos(),
            verdict: qc?.verdict,
            subReasons: qc?.subReasons ?? const [],
            remarks: label['remarks'],
            storage: _storage,
          );
          if (!mounted) return;
          showRfSnack(context, saved.message, tone: saved.isComplete ? RfTone.success : RfTone.warning);
          closeScreen(context, true);
        } catch (e) {
          debugPrint('draft not saved: $e');
          await _reload();
          if (!mounted) return;
          _say(
            e is StateError
                ? e.message
                : 'Could not save. The draft is still here. Check the free space and try again.',
            RfTone.error,
          );
        }
      });

  /// Opens the camera for each photo that is still needed. False when that was
  /// broken off; what was taken by then stays in the draft.
  Future<bool> _takeMissingPhotos(CaptureMode mode, QCVerdict? verdict) async {
    final missing = DraftSaveService.missingRequiredPhotos(mode, photos: await _usablePhotos(), verdict: verdict);
    for (final (i, side) in missing.indexed) {
      if (!mounted) return false;
      final name = DraftSaveService.labelForSide(side);
      final count = missing.length == 1 ? '' : ' (${i + 1} of ${missing.length})';
      if (!await _takePhoto(side, title: '$name$count')) return false;
    }
    return true;
  }

  /// The draft's photo of each side, without files that are empty or gone.
  Future<Map<PhotoSide, String>> _usablePhotos() async {
    final paths = <String>[];
    for (final p in _draft.photos) {
      final file = File(p.path);
      if (await file.exists() && await file.length() > 0) paths.add(p.path);
    }
    return DraftSaveService.mapDraftPhotos(paths);
  }

  // ── Delete ──────────────────────────────────────────────────────────────

  Future<void> _delete() async {
    final ok = await showRfConfirm(
      context,
      title: 'Delete this draft?',
      message: 'It is not saved under an order yet. Everything in it (${_draft.contents}) will be deleted for good.',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _whileBusy(() async {
      final left = await _draft.delete(_storage);
      if (!mounted) return;
      if (left > 0) {
        await _reload();
        if (mounted) _say('${countOf(left, 'file')} could not be deleted.', RfTone.error);
        return;
      }
      showRfSnack(context, 'Draft deleted', tone: RfTone.success);
      closeScreen(context, true);
    });
  }

  // ── Build ───────────────────────────────────────────────────────────────

  /// Why this draft cannot be saved; null when it can.
  String? get _blocker => _draft.videoPath == null
      ? 'These photos have no video. They cannot be saved as an order.'
      : _draft.videoTooShort
          ? 'This video is empty or only a moment long. It cannot be saved as an order.'
          : null;

  @override
  Widget build(BuildContext context) {
    final videoPath = _draft.videoPath;
    final blocker = _blocker;
    final missing = _draft.mode == CaptureMode.pk && blocker == null
        ? DraftSaveService.missingRequiredPhotos(
            CaptureMode.pk,
            photos: DraftSaveService.mapDraftPhotos([for (final p in _draft.photos) p.path]),
          )
        : const <PhotoSide>[];
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _say('One moment, still working', RfTone.info);
      },
      child: RfGlassScaffold(
        appBar: RfGlassAppBar(
          titleWidget: Row(children: [
            const Flexible(child: Text('Draft', style: RfType.title)),
            const SizedBox(width: RfSpace.sm),
            ModeTag(_draft.mode),
          ]),
          actions: [
            OverflowMenu(enabled: !_busy, entries: _menu()),
            const SizedBox(width: RfSpace.sm),
          ],
        ),
        body: Column(children: [
          Expanded(
            // Not a lazy list: scrolling down to the photos must not throw the
            // player away and lose its position.
            child: SingleChildScrollView(
              physics: _videoZoomed ? const NeverScrollableScrollPhysics() : null,
              padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.md, RfSpace.page, RfSpace.xxl),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    [
                      whenLabel(_draft.takenAt),
                      if (_draft.photos.isNotEmpty) countOf(_draft.photos.length, 'photo'),
                      sizeLabel(_draft.sizeBytes),
                    ].join(' · '),
                    style: RfType.caption,
                  ),
                  const SizedBox(height: RfSpace.md),
                  if (blocker != null) ...[
                    NoteBox(blocker, icon: Icons.videocam_off_outlined),
                    const SizedBox(height: RfSpace.md),
                  ],
                  if (_draft.videoBroken) ...[
                    const NoteBox(
                      'Cut off by a crash. This video cannot be played. If you can, record the parcel again.',
                      icon: Icons.warning_amber_rounded,
                    ),
                    const SizedBox(height: RfSpace.md),
                  ] else if (_draft.recovered) ...[
                    const NoteBox(
                      'Recovered after a crash. Play it to see what it shows.',
                      icon: Icons.history_rounded,
                      warning: false,
                    ),
                    const SizedBox(height: RfSpace.md),
                  ],
                  if (videoPath != null && !_draft.videoBroken)
                    RfVideoPlayer(
                      key: ValueKey(videoPath),
                      path: videoPath,
                      onZoomChanged: (z) {
                        if (mounted) setState(() => _videoZoomed = z);
                      },
                    ),
                  if (_draft.photos.isNotEmpty || missing.isNotEmpty) ...[
                    const SizedBox(height: RfSpace.xl),
                    const Text('Photos', style: RfType.section),
                    const SizedBox(height: RfSpace.sm),
                    PhotoGrid(
                      photos: _draft.photos,
                      missing: missing,
                      onEdit: _busy ? null : _editPhoto,
                      onAdd: _busy ? null : _addPhoto,
                    ),
                  ],
                ],
              ),
            ),
          ),
          Container(
            decoration: const BoxDecoration(border: Border(top: BorderSide(color: RfColors.hairline))),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: RfSpace.lg, vertical: RfSpace.md),
                child: RfButton.primary(
                  label: 'Finish and save',
                  icon: Icons.check_rounded,
                  size: RfButtonSize.large,
                  fullWidth: true,
                  busy: _busy,
                  onPressed: blocker == null ? _finish : null,
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }

  List<MenuEntry> _menu() {
    final other = switch (_draft.mode) {
      CaptureMode.pk => CaptureMode.rt,
      CaptureMode.rt => CaptureMode.pk,
      null => null,
    };
    return [
      // For a wrong answer to "Packing or return?".
      if (_draft.recovered && _draft.videoPath != null && other != null)
        (
          icon: Icons.swap_horiz_rounded,
          label: 'Change to ${modeName(other).toLowerCase()}',
          danger: false,
          run: () => _switchMode(other),
        ),
      if (_draft.videoPath case final String path)
        (
          icon: Icons.copy_rounded,
          label: 'Copy video path',
          danger: false,
          run: () => copyText(context, 'Video path', path, snackBottom: _aboveButton),
        ),
      (icon: Icons.delete_outline_rounded, label: 'Delete draft', danger: true, run: _delete),
    ];
  }
}
