import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';

import '../../models/capture_session.dart';
import '../../services/draft_save_service.dart';
import '../../services/file_naming_service.dart';
import '../../services/local_storage_service.dart';
import '../../theme/rf_colors.dart';
import '../../theme/rf_glass.dart';
import '../../widgets/rf_button.dart';
import '../../widgets/rf_feedback.dart';
import '../../widgets/rf_video_player.dart';
import 'edit_order_sheet.dart';
import 'gallery_items.dart';
import 'gallery_photos.dart';
import 'gallery_widgets.dart';

/// A saved order: its details, video, photos and earlier saves. Pops with
/// true when the order is gone.
class OrderDetailScreen extends StatefulWidget {
  final SavedOrder order;

  /// An earlier save of an order: to look at, not to change.
  final bool readOnly;

  /// Offers the packing video of a return, and the return of a packing. Off
  /// when opened that way, or the two would keep opening each other.
  final bool linkOther;

  const OrderDetailScreen({super.key, required this.order, this.readOnly = false, this.linkOther = true});

  @override
  State<OrderDetailScreen> createState() => _OrderDetailScreenState();
}

class _OrderDetailScreenState extends State<OrderDetailScreen> {
  final _storage = LocalStorageService();
  final _camera = PhotoCamera();

  late SavedOrder _order = widget.order;
  OrderDetails _details = const OrderDetails();
  List<SavedOrder> _earlier = const [];

  /// The same order in the other mode.
  SavedOrder? _other;

  /// A photo is being changed or the order deleted: nothing else may start.
  bool _busy = false;
  bool _videoZoomed = false;

  bool get _canChange => !widget.readOnly && _order.mode != null;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _say(String text, [RfTone tone = RfTone.success]) => showRfSnack(context, text, tone: tone);

  /// Reads the order again from disk. [key] is its new folder after an edit.
  Future<void> _load({String? key}) async {
    var order = _order;
    var earlier = const <SavedOrder>[];
    SavedOrder? other;
    try {
      if (!widget.readOnly) {
        final fresh = await _storage.loadOrder(key ?? order.key);
        if (fresh != null) {
          order = SavedOrder.fromMap(fresh);
        } else if (!await Directory(order.folderPath).exists()) {
          if (!mounted) return;
          _say('This order is no longer on the phone.', RfTone.warning);
          closeScreen(context, true);
          return;
        }
        earlier = [
          for (final take in await _storage.previousTakes(order.key))
            SavedOrder.fromMap(take, earlierSaveOf: order),
        ];
        if (widget.linkOther && order.mode != null) {
          final otherMode = order.mode == CaptureMode.pk ? CaptureMode.rt : CaptureMode.pk;
          final found = await _storage.loadOrder(FileNamingService.orderFolderName(order.bareId, otherMode));
          if (found != null) other = SavedOrder.fromMap(found);
        }
      }
    } catch (e) {
      debugPrint('order ${order.key} not reloaded: $e');
    }
    final details = await OrderDetails.read(order);
    if (!mounted) return;
    setState(() {
      // A renamed video gets a new player, which starts out not zoomed.
      if (order.videoPath != _order.videoPath) _videoZoomed = false;
      _order = order;
      _details = details;
      _earlier = earlier;
      _other = other;
    });
  }

  // ── Photos ──────────────────────────────────────────────────────────────

  Future<void> _editPhoto(SidePhoto photo) async {
    final side = photo.side;
    if (side == null) {
      _say('The file name does not say which side this is, so it cannot be changed here.', RfTone.warning);
      return;
    }
    final name = DraftSaveService.labelForSide(side);
    final action = await askPhotoAction(context, title: name, canChangeSide: true);
    if (!mounted) return;
    switch (action) {
      case PhotoAction.replace:
        await _shoot(side, title: 'Replace · $name', done: '$name replaced', replaces: photo.path);
      case PhotoAction.changeSide:
        await _changeSide(side, photo.path);
      case PhotoAction.remove:
        await _removePhoto(side, photo.path);
      case null:
    }
  }

  /// Takes a photo and stores it as [side] of this order, in the place of the
  /// photo [replaces].
  Future<void> _shoot(PhotoSide side, {required String title, required String done, String? replaces}) async {
    if (_busy) return;
    // Busy from the tap on: the camera can take a moment to open, and Back
    // pressed then would open it over another screen and lose the photo.
    setState(() => _busy = true);
    final XFile? shot;
    try {
      shot = await _camera.shoot(context, title);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (shot != null && mounted) await _storeShot(side, shot, done, replaces);
  }

  Future<void> _storeShot(PhotoSide side, XFile shot, String done, String? replaces) async {
    final stored = await _change(
      () => _storage.updateOrderPhoto(
        folderKey: _order.key,
        bareOrderId: _order.bareId,
        mode: _order.mode!,
        side: side,
        newPhoto: shot,
        photoPath: replaces,
      ),
      done: done,
      failed: 'The new photo could not be saved. Nothing was changed.',
      // The shot is still there: no need to unpack the parcel again.
      retry: () => _storeShot(side, shot, done, replaces),
    );
    if (!stored) return;
    try {
      await File(shot.path).delete(); // the camera's own copy
    } catch (_) {/* temp file */}
  }

  Future<void> _changeSide(PhotoSide from, String path) async {
    final to = await askPhotoSide(
      context,
      title: 'What does this photo show?',
      message: 'If another photo has that name already, the two change places.',
      sides: photoSideOrder,
      current: from,
    );
    if (to == null || !mounted) return;
    final swapped = _order.photos.any((p) => p.side == to);
    final toName = DraftSaveService.labelForSide(to);
    await _change(
      () => _storage.retagOrderPhoto(
        folderKey: _order.key,
        bareOrderId: _order.bareId,
        mode: _order.mode!,
        from: from,
        to: to,
        photoPath: path,
      ),
      done: swapped ? '$toName and ${DraftSaveService.labelForSide(from)} changed places' : 'Now: $toName',
      failed: 'The side could not be changed.',
    );
  }

  Future<void> _removePhoto(PhotoSide side, String path) async {
    final name = DraftSaveService.labelForSide(side);
    final ok = await showRfConfirm(
      context,
      title: 'Remove this photo?',
      message: '$name will be deleted for good.',
      confirmLabel: 'Remove',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _change(
      () => _storage.updateOrderPhoto(
        folderKey: _order.key,
        bareOrderId: _order.bareId,
        mode: _order.mode!,
        side: side,
        remove: true,
        photoPath: path,
      ),
      done: '$name removed',
      failed: 'The photo could not be removed.',
    );
  }

  Future<void> _addPhoto() async {
    final side = await askPhotoSide(
      context,
      title: 'What will the photo show?',
      sides: [
        for (final s in photoSideOrder)
          if (!_order.photos.any((p) => p.side == s)) s,
      ],
    );
    if (side != null && mounted) await _addSide(side);
  }

  Future<void> _addSide(PhotoSide side) {
    final name = DraftSaveService.labelForSide(side);
    return _shoot(side, title: name, done: '$name added');
  }

  /// Runs one change of the photos, shows the result on screen and says what
  /// is saved and what is not. True when the photos were changed.
  Future<bool> _change(
    Future<bool> Function() work, {
    required String done,
    required String failed,
    VoidCallback? retry,
  }) async {
    if (_busy) return false;
    setState(() => _busy = true);
    var changed = false;
    var detailsSaved = true;
    try {
      changed = await work();
    } on MetaWriteException {
      changed = true;
      detailsSaved = false;
    } catch (e) {
      debugPrint('photo change failed: $e');
    }
    photosChanged();
    await _load();
    if (!mounted) return changed;
    setState(() => _busy = false);
    if (!changed) {
      showRfSnack(
        context,
        failed,
        tone: RfTone.error,
        actionLabel: retry == null ? null : 'Try again',
        onAction: () {
          if (mounted) retry?.call();
        },
      );
    } else if (!detailsSaved) {
      _say('$done, but the details file of this order could not be updated. Check the free space.', RfTone.warning);
    } else {
      _say(done);
    }
    return changed;
  }

  // ── Order ───────────────────────────────────────────────────────────────

  Future<void> _edit() async {
    final edited = await EditOrderSheet.show(context, order: _order, subReason: _details.subReason);
    if (edited == null || !mounted) return;
    await _load(key: edited.folderKey);
    if (!mounted) return;
    if (edited.saved) {
      _say('Details saved');
    } else {
      _say('The Order ID was changed, but the other details were not saved.', RfTone.warning);
    }
  }

  Future<void> _delete() async {
    final parts = [
      if (_order.videoPath != null) 'the video',
      if (_order.photos.isNotEmpty) countOf(_order.photos.length, 'photo'),
      if (_earlier.isNotEmpty) countOf(_earlier.length, 'earlier save'),
    ];
    final ok = await showRfConfirm(
      context,
      title: 'Delete this order?',
      message: '${_order.bareId}\n${parts.isEmpty ? 'The folder' : 'Everything in it (${parts.join(', ')})'} '
          'will be deleted for good.'
          '${_order.isClaim ? '\n\nThis is claim evidence.' : ''}',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok || !mounted || _busy) return;
    setState(() => _busy = true);
    final deleted = await _storage.deleteOrder(_order.key);
    if (!mounted) return;
    if (deleted) {
      _say('Order deleted');
      closeScreen(context, true);
      return;
    }
    await _load();
    if (!mounted) return;
    setState(() => _busy = false);
    _say('This order could not be deleted. Check that the storage is connected.', RfTone.error);
  }

  void _open(SavedOrder order, {required bool earlier}) {
    unawaited(Navigator.of(context)
        .push(MaterialPageRoute<bool>(
          builder: (_) => OrderDetailScreen(order: order, readOnly: earlier, linkOther: false),
        ))
        // It may have been changed or deleted over there.
        .then((_) => mounted ? _load() : null));
  }

  // ── Build ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final videoPath = _order.videoPath;
    final missing = _canChange ? _order.missingSides : const <PhotoSide>[];
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _say('One moment, still working', RfTone.info);
      },
      child: RfGlassScaffold(
        appBar: RfGlassAppBar(
          titleWidget: Row(children: [
            Flexible(child: Text(_title, style: RfType.title)),
            const SizedBox(width: RfSpace.sm),
            ModeTag(_order.mode),
          ]),
          actions: [
            OverflowMenu(enabled: !_busy, entries: _menu()),
            const SizedBox(width: RfSpace.sm),
          ],
        ),
        body: Column(children: [
          BusyLine(_busy),
          Expanded(
            // Not a lazy list: scrolling down to the photos must not throw the
            // player away and lose its position.
            child: SingleChildScrollView(
              // A zoomed video is panned with one finger; the page must not
              // scroll under it.
              physics: _videoZoomed ? const NeverScrollableScrollPhysics() : null,
              padding: EdgeInsets.fromLTRB(
                RfSpace.page,
                RfSpace.md,
                RfSpace.page,
                RfSpace.xxl + MediaQuery.viewPaddingOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.readOnly) ...[
                    const NoteBox(
                      'Kept from before this order was saved again. It can be viewed, not changed.',
                      icon: Icons.history_rounded,
                      warning: false,
                    ),
                    const SizedBox(height: RfSpace.md),
                  ],
                  _summary(),
                  _section('Video'),
                  if (videoPath == null)
                    const NoteBox('There is no video in this order.', icon: Icons.videocam_off_outlined)
                  else
                    RfVideoPlayer(
                      // A new Order ID renames the file: a new player for it.
                      key: ValueKey(videoPath),
                      path: videoPath,
                      onZoomChanged: (z) {
                        if (mounted) setState(() => _videoZoomed = z);
                      },
                    ),
                  if (_order.photos.isNotEmpty || missing.isNotEmpty) ...[
                    _section(_order.photos.isEmpty ? 'Photos' : 'Photos (${_order.photos.length})'),
                    PhotoGrid(
                      photos: _order.photos,
                      missing: missing,
                      onEdit: _canChange && !_busy ? _editPhoto : null,
                      onAdd: _busy ? null : _addSide,
                    ),
                  ],
                  if (_other != null || _earlier.isNotEmpty) ...[
                    _section('Also saved for this order'),
                    if (_other != null)
                      _linkCard(
                        _other!,
                        title: _other!.mode == CaptureMode.pk ? 'Packing of this order' : 'Return of this order',
                        earlier: false,
                      ),
                    for (final take in _earlier)
                      _linkCard(
                        take,
                        title: 'Earlier save, ${DateFormat('d MMM HH:mm').format(take.takenAt)}',
                        earlier: true,
                      ),
                  ],
                  const SizedBox(height: RfSpace.xxl),
                  Text(
                    '${sizeLabel(_order.sizeBytes)} in ${_order.folderPath}',
                    style: RfType.caption.copyWith(color: RfColors.textMuted),
                  ),
                ],
              ),
            ),
          ),
        ]),
      ),
    );
  }

  String get _title => widget.readOnly
      ? 'Earlier save'
      // A folder from before PK and RT were kept apart.
      : _order.mode == null
          ? 'Order'
          : modeName(_order.mode);

  List<MenuEntry> _menu() => [
        if (_canChange && _order.photos.length < photoSideOrder.length)
          (icon: Icons.add_a_photo_outlined, label: 'Add a photo', danger: false, run: _addPhoto),
        if (_order.videoPath != null)
          (
            icon: Icons.copy_rounded,
            label: 'Copy video path',
            danger: false,
            run: () => copyText(context, 'Video path', _order.videoPath!),
          ),
        (
          icon: Icons.folder_copy_outlined,
          label: 'Copy folder path',
          danger: false,
          run: () => copyText(context, 'Folder path', _order.folderPath),
        ),
        if (!widget.readOnly)
          (icon: Icons.delete_outline_rounded, label: 'Delete order', danger: true, run: _delete),
      ];

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: RfSpace.xl, bottom: RfSpace.sm),
        child: Text(title, style: RfType.section),
      );

  Widget _linkCard(SavedOrder order, {required String title, required bool earlier}) => Padding(
        padding: const EdgeInsets.only(bottom: RfSpace.sm),
        child: GalleryCard(
          photoPath: order.photos.firstOrNull?.path,
          title: Text(title, style: RfType.label),
          tags: _tagsOf(order, mode: !earlier),
          facts: [if (!earlier) whenLabel(order.takenAt), _photoCount(order)].join(' · '),
          trailing: const Icon(Icons.chevron_right_rounded, color: RfColors.textSecondary),
          onTap: () => _open(order, earlier: earlier),
        ),
      );

  Widget _summary() {
    final verdict = _order.verdict;
    return RfGlassContainer(
      padding: const EdgeInsets.fromLTRB(RfSpace.lg, RfSpace.xs, RfSpace.xs, RfSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(child: IdText(_order.bareId, fontSize: 18)),
            CopyButton(what: 'Order ID', text: _order.bareId),
          ]),
          if (_order.awb == null)
            _fact('AWB', _notEntered())
          else
            Row(children: [
              Expanded(child: _fact('AWB', IdText(_order.awb!, fontSize: 14))),
              CopyButton(what: 'AWB', text: _order.awb!),
            ]),
          _fact(
            'Filmed',
            Text(
              [
                whenLabel(_order.takenAt),
                if (_details.videoLength != null) lengthLabel(_details.videoLength!),
              ].join(' · '),
              style: RfType.body,
            ),
          ),
          if (_order.mode == CaptureMode.rt)
            _fact(
              'Verdict',
              verdict == null
                  ? _notEntered()
                  : Wrap(
                      spacing: RfSpace.sm,
                      runSpacing: RfSpace.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        RfTag(verdictName(verdict), color: verdictColor(verdict)),
                        if (_details.subReason != null) Text(subReasonName(_details.subReason!), style: RfType.body),
                      ],
                    ),
            ),
          if (_order.remarks != null) _fact('Remarks', Text(_order.remarks!, style: RfType.body.copyWith(height: 1.35))),
          if (_canChange) ...[
            const SizedBox(height: RfSpace.md),
            Padding(
              padding: const EdgeInsets.only(right: RfSpace.md),
              child: RfButton.secondary(
                label: 'Edit details',
                icon: Icons.edit_outlined,
                fullWidth: true,
                onPressed: _busy ? null : _edit,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _notEntered() => Text('Not entered', style: RfType.body.copyWith(color: RfColors.textMuted));

  Widget _fact(String name, Widget value) => Padding(
        padding: const EdgeInsets.fromLTRB(0, RfSpace.xs, RfSpace.md, RfSpace.xs),
        child: Row(
          // The name stands beside the first line of a long remark.
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            SizedBox(
              width: MediaQuery.textScalerOf(context).scale(72),
              child: Text(name, style: RfType.caption),
            ),
            Expanded(child: value),
          ],
        ),
      );
}

String _photoCount(SavedOrder order) =>
    order.photos.isEmpty ? 'No photos' : countOf(order.photos.length, 'photo');

List<Widget> _tagsOf(SavedOrder order, {bool mode = true}) => [
      if (mode && order.mode != null) ModeTag(order.mode),
      if (order.verdict != null) RfTag(verdictName(order.verdict!), color: verdictColor(order.verdict!)),
      if (order.videoPath == null) const RfTag('No video', color: RfColors.amber),
    ];

/// The card of [order] in the Gallery list.
GalleryCard savedOrderCard(
  SavedOrder order, {
  bool? selected,
  required VoidCallback onTap,
  required VoidCallback onLongPress,
}) =>
    GalleryCard(
      photoPath: order.photos.firstOrNull?.path,
      title: IdText(order.bareId),
      tags: _tagsOf(order),
      facts: [
        timeLabel(order.takenAt),
        _photoCount(order),
        if (order.awb != null) 'AWB\u00A0${order.awb}', // on one line, whatever the text size
      ].join(' · '),
      selected: selected,
      onTap: onTap,
      onLongPress: onLongPress,
    );
