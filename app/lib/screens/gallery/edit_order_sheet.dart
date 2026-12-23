import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../models/capture_session.dart';
import '../../services/awb_classifier.dart';
import '../../services/file_naming_service.dart';
import '../../services/local_storage_service.dart';
import '../../theme/rf_colors.dart';
import '../../theme/rf_glass.dart';
import '../../utils/order_id_input_formatter.dart';
import '../../utils/order_id_matcher.dart';
import '../../utils/safe_file.dart';
import '../../widgets/rf_button.dart';
import '../../widgets/rf_feedback.dart';
import '../../widgets/rf_sheet_body.dart';
import 'gallery_items.dart';

/// What [EditOrderSheet] did: the folder the order is in now (it moves when
/// the Order ID changes), and whether its details were saved. They may not be
/// when the folder got its new name but the storage then refused more.
typedef EditedOrder = ({String folderKey, bool saved});

/// Changes Order ID, AWB, time, remarks and QC verdict of a saved order.
class EditOrderSheet extends StatefulWidget {
  final SavedOrder order;
  final QCSubReason? subReason;

  const EditOrderSheet({super.key, required this.order, this.subReason});

  /// Null = nothing was changed.
  static Future<EditedOrder?> show(BuildContext context, {required SavedOrder order, QCSubReason? subReason}) =>
      showModalBottomSheet<EditedOrder>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        // A drag closes the sheet without asking; a tap outside does ask.
        enableDrag: false,
        backgroundColor: Colors.transparent,
        builder: (_) => EditOrderSheet(order: order, subReason: subReason),
      );

  @override
  State<EditOrderSheet> createState() => _EditOrderSheetState();
}

class _EditOrderSheetState extends State<EditOrderSheet> {
  final _storage = LocalStorageService();

  late final CaptureMode _mode = widget.order.mode!;
  late final String _oldAwb = widget.order.awb ?? '';
  late final String _oldRemarks = widget.order.remarks ?? '';

  late final _orderCtrl = TextEditingController(text: widget.order.bareId);
  late final _awbCtrl = TextEditingController(text: _oldAwb);
  late final _remarksCtrl = TextEditingController(text: _oldRemarks);
  final _orderFocus = FocusNode();
  final _awbFocus = FocusNode();

  late QCVerdict? _verdict = widget.order.verdict;
  late QCSubReason? _subReason = widget.subReason;
  late DateTime _takenAt = widget.order.takenAt;

  /// Where the order is on disk by now.
  late String _folderKey = widget.order.key;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Both ids are kept exactly as typed or dictated while their field is in
    // use (changing the text under the keyboard switches Gboard's voice typing
    // off) and tidied when it is left. Saving reads the tidy form anyway.
    _tidyOnLeave(_orderFocus, _orderCtrl, OrderIdFormat.clean);
    _tidyOnLeave(_awbFocus, _awbCtrl, AwbFormat.canonical);
  }

  void _onTyped(String _) => setState(() => _error = null);

  void _tidyOnLeave(FocusNode focus, TextEditingController ctrl, String Function(String) tidy) {
    focus.addListener(() {
      if (focus.hasFocus) return;
      final text = tidy(ctrl.text);
      if (text == ctrl.text) return;
      ctrl.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    });
  }

  @override
  void dispose() {
    _orderFocus.dispose();
    _awbFocus.dispose();
    _orderCtrl.dispose();
    _awbCtrl.dispose();
    _remarksCtrl.dispose();
    super.dispose();
  }

  // ── What was entered ────────────────────────────────────────────────────

  String get _orderId => OrderIdFormat.clean(_orderCtrl.text);
  String get _awb => AwbFormat.canonical(_awbCtrl.text);
  String get _remarks => _remarksCtrl.text.replaceAll(RegExp(r'\s+'), ' ').trim();

  // An untouched older value never counts as changed, whatever its format.
  bool get _orderIdChanged => _orderId != OrderIdFormat.clean(widget.order.bareId);
  bool get _awbChanged => _awb != AwbFormat.canonical(_oldAwb);
  bool get _remarksChanged => _remarks != _oldRemarks.replaceAll(RegExp(r'\s+'), ' ').trim();

  bool get _changed =>
      _orderIdChanged ||
      _awbChanged ||
      _remarksChanged ||
      _verdict != widget.order.verdict ||
      _subReason != widget.subReason ||
      _takenAt != widget.order.takenAt;

  /// The folder has its new name already, but the details are not in it.
  bool get _halfSaved => _folderKey != widget.order.key;

  /// Not blocking (an AWB-named order is legitimate), but a typo here hides
  /// the order from every other system.
  bool get _orderIdLooksOff =>
      _orderId.isNotEmpty &&
      _orderIdChanged &&
      !isOrderIdShape(_orderId) &&
      !isValidReturnAwb(_orderId);

  // An RT AWB may be blank, but a typed one needs at least 12 digits. An
  // untouched older one is left alone, so an old order whose AWB has another
  // format can still get its Order ID, verdict or time corrected.
  bool get _awbBlocked => _awbChanged && !awbAllowsSave(_mode, _awb);

  List<QCSubReason> get _subChoices => _verdict?.subReasonChoices ?? const [];

  // Moving an order to Damaged or Different needs a pick (the old sub-reason
  // belongs to another verdict); an untouched old order without one can still
  // be edited.
  bool get _subReasonMissing =>
      _subChoices.isNotEmpty && _subReason == null && _verdict != widget.order.verdict;

  bool get _canSave => _orderId.isNotEmpty && !_awbBlocked && !_subReasonMissing;

  // ── Actions ─────────────────────────────────────────────────────────────

  void _close({bool saved = false}) => Navigator.pop<EditedOrder>(
        context,
        saved || _halfSaved ? (folderKey: _folderKey, saved: saved) : null,
      );

  Future<void> _leave() async {
    if (_saving) return;
    if (_changed &&
        !await showRfConfirm(
          context,
          title: 'Discard your changes?',
          message: 'What you changed here is not saved yet.',
          cancelLabel: 'Keep editing',
          confirmLabel: 'Discard',
          danger: true,
        )) {
      return;
    }
    if (mounted) _close();
  }

  Future<void> _save() async {
    if (_saving) return;
    // An old id with spaces or underscores in it is put right by a plain Save.
    if (!_changed && !_halfSaved && _orderId == widget.order.bareId) return _close();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _saving = true;
      _error = null;
    });
    String? error;
    try {
      final newKey = FileNamingService.orderFolderName(_orderId, _mode);
      if (newKey != _folderKey && await _storage.findOrderFolder(_orderId, mode: _mode) != null) {
        error = 'Another ${modeName(_mode).toLowerCase()} is already saved as $_orderId. Nothing was changed.';
      } else {
        final folder = await _storage.updateOrderMetadata(
          folderKey: _folderKey,
          newBareOrderId: _orderId,
          awb: _awbChanged ? _awb : null,
          verdict: _mode == CaptureMode.rt ? _verdict : null,
          subReasons: _mode == CaptureMode.rt && _subReason != null ? [_subReason!] : null,
          newSessionStartedAt: _takenAt == widget.order.takenAt ? null : _takenAt,
          remarks: _mode == CaptureMode.rt && _remarksChanged ? _remarks : null,
        );
        _folderKey = baseName(folder);
      }
    } on MetaWriteException catch (e) {
      // The folder may have its new name by now, so the next try starts there.
      _folderKey = baseName(e.folderPath);
      error = 'The details could not be written to the storage. Check the free space, then tap Save again.';
    } catch (e) {
      debugPrint('order not updated: $e');
      error = 'Could not save. ${e is StateError ? e.message : 'Check that the storage is connected, then try again.'}';
    }
    if (!mounted) return;
    if (error == null) return _close(saved: true);
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  Future<void> _pickTime() async {
    final now = DateTime.now();
    final first = DateTime(2020);
    final day = await showDatePicker(
      context: context,
      initialDate: _takenAt,
      // The picker refuses to open on a day outside its range.
      firstDate: _takenAt.isBefore(first) ? _takenAt : first,
      lastDate: _takenAt.isAfter(now) ? _takenAt : now,
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(_takenAt));
    if (time == null || !mounted) return;
    final picked = DateTime(day.year, day.month, day.day, time.hour, time.minute);
    // The pickers have no seconds: the same minute again is not a change.
    if (picked == DateTime(_takenAt.year, _takenAt.month, _takenAt.day, _takenAt.hour, _takenAt.minute)) return;
    setState(() => _takenAt = picked.isAfter(now) ? now : picked);
  }

  // ── Build ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    const idStyle = TextStyle(fontFamily: 'monospace', fontSize: 15);
    // Keeps the text under the field in view as well, above the keyboard.
    const withHint = EdgeInsets.fromLTRB(20, 20, 20, 96);
    return PopScope(
      canPop: !_changed && !_saving && !_halfSaved,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: RfGlassSheet(
        child: RfSheetBody(
          footer: _buildFooter(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Edit details', style: RfType.heading),
              const SizedBox(height: RfSpace.lg),
              TextField(
                key: const ValueKey('edit_order_field'),
                controller: _orderCtrl,
                focusNode: _orderFocus,
                enabled: !_saving,
                style: idStyle,
                // The full keyboard, with its voice key.
                keyboardType: TextInputType.text,
                autocorrect: false,
                textInputAction: TextInputAction.next,
                scrollPadding: withHint,
                onChanged: _onTyped,
                decoration: InputDecoration(
                  labelText: 'Order ID',
                  errorText: _orderId.isEmpty ? 'Enter the Order ID' : null,
                  helperText: _orderIdLooksOff
                      ? 'Does not look like an Order ID, for example 407-1234567-1234567 or RF-YYMMDD-NNNN'
                      : null,
                  helperMaxLines: 3,
                  helperStyle: const TextStyle(color: RfColors.amber, fontSize: 12),
                ),
              ),
              const SizedBox(height: RfSpace.lg),
              TextField(
                key: const ValueKey('edit_awb_field'),
                controller: _awbCtrl,
                focusNode: _awbFocus,
                enabled: !_saving,
                style: idStyle,
                // Not a number keyboard: some couriers use letters.
                keyboardType: TextInputType.text,
                textCapitalization: TextCapitalization.characters,
                autocorrect: false,
                textInputAction: _mode == CaptureMode.rt ? TextInputAction.next : TextInputAction.done,
                scrollPadding: withHint,
                onChanged: _onTyped,
                decoration: InputDecoration(
                  labelText: 'AWB (optional)',
                  errorText: _awbBlocked
                      ? 'Needs 12 or more digits, or the format of India Post, DTDC, Shadowfax, Ekart or Xpressbees. '
                          'You can also leave it empty.'
                      : null,
                  errorMaxLines: 4,
                ),
              ),
              const SizedBox(height: RfSpace.lg),
              InkWell(
                borderRadius: BorderRadius.circular(RfRadius.card),
                onTap: _saving ? null : _pickTime,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: 'Filmed on',
                    suffixIcon: Icon(Icons.edit_calendar_outlined, size: 20, color: RfColors.textSecondary),
                  ),
                  child: Text(DateFormat('d MMM yyyy, HH:mm').format(_takenAt), style: RfType.body.copyWith(fontSize: 15)),
                ),
              ),
              if (_mode == CaptureMode.rt) ...[
                const SizedBox(height: RfSpace.lg),
                TextField(
                  key: const ValueKey('edit_remarks_field'),
                  controller: _remarksCtrl,
                  enabled: !_saving,
                  style: const TextStyle(fontSize: 15),
                  keyboardType: TextInputType.multiline,
                  textCapitalization: TextCapitalization.sentences,
                  minLines: 2,
                  maxLines: 4,
                  maxLength: 300,
                  onChanged: _onTyped,
                  decoration: const InputDecoration(
                    labelText: 'Remarks (optional)',
                    hintText: 'What exactly is wrong?',
                    counterText: '',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: RfSpace.lg),
                const Text('QC verdict', style: RfType.section),
                Wrap(
                  spacing: RfSpace.sm,
                  children: [
                    for (final v in QCVerdict.values)
                      RfChip(
                        label: verdictName(v),
                        active: _verdict == v,
                        onPressed: _saving
                            ? null
                            : () => setState(() {
                                  _verdict = v;
                                  if (!v.subReasonChoices.contains(_subReason)) _subReason = null;
                                }),
                      ),
                  ],
                ),
                if (_subChoices.isNotEmpty) ...[
                  const SizedBox(height: RfSpace.sm),
                  Text(
                    _subReasonMissing ? 'Pick what fits best' : 'What exactly',
                    style: _subReasonMissing ? RfType.section.copyWith(color: RfColors.amber) : RfType.section,
                  ),
                  Wrap(
                    spacing: RfSpace.sm,
                    children: [
                      for (final r in _subChoices)
                        RfChip(
                          label: subReasonName(r),
                          active: _subReason == r,
                          onPressed: _saving ? null : () => setState(() => _subReason = r),
                        ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFooter() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Here and not in a message at the bottom of the screen, which would
          // appear behind the sheet.
          if (_error != null) ...[
            Text(_error!, style: RfType.body.copyWith(color: RfColors.errorText)),
            const SizedBox(height: RfSpace.md),
          ],
          Row(children: [
            Expanded(child: RfButton.secondary(label: 'Cancel', fullWidth: true, onPressed: _saving ? null : _leave)),
            const SizedBox(width: RfSpace.md),
            Expanded(
              child: RfButton.primary(
                label: 'Save',
                fullWidth: true,
                busy: _saving,
                onPressed: _canSave ? _save : null,
              ),
            ),
          ]),
        ],
      );
}
