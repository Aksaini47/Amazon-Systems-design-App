import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:native_camera_sound/native_camera_sound.dart';
import '../models/capture_session.dart';
import '../services/activity_log_service.dart';
import '../services/awb_classifier.dart';
import '../services/camera_settings_service.dart';
import '../services/file_naming_service.dart';
import '../services/local_storage_service.dart';
import '../services/ocr_service.dart';
import '../services/phone_camera.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../utils/order_id_input_formatter.dart';
import '../utils/order_id_matcher.dart';
import '../utils/volume_button_service.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';

/// "Save order": scan or type the Order ID / AWB of a parcel, add remarks
/// (RT), save. Pops a `Map<String, String?>` with `orderId`, `awb`, `remarks`,
/// or null when it is closed without saving.
///
/// Two readers, one camera:
///  * Barcode - a live reader. A value that is an Order ID (Amazon 3-7-7 or the
///    website's `RF-YYMMDD-NNNN`) goes to the Order ID field, the best other
///    one to the AWB field.
///  * Text - a photo of the label on SCAN: its barcodes, and OCR of the printed
///    text for whatever the barcodes did not give.
class BarcodeSavePopup extends StatefulWidget {
  final CaptureMode mode;

  /// Which reader the popup opens on. Null (the normal case) follows the
  /// "Default label scanner" setting (Settings > Capture & QC; barcode unless
  /// Sir changed it).
  final bool? startInBarcodeMode;

  const BarcodeSavePopup({super.key, required this.mode, this.startInBarcodeMode});
  @override
  State<BarcodeSavePopup> createState() => _BarcodeSavePopupState();
}

/// User's choice when a scanned/typed RT Order ID is a near-match (1-3
/// digits off) of a known PK Order ID.
enum _MismatchResolution { useSuggested, keep, rescan }

/// Where the value in a field came from. A barcode is exact, OCR is a good
/// guess, a packing record is the order that went out with this AWB - and what
/// the operator typed is never changed by a scan.
enum _From { none, text, packing, barcode, typed }

/// How long an RT scan that has read only ONE of the two ids (Order ID or
/// AWB) waits for the other before auto-saving with what it has. The two
/// barcodes sit apart on a label, so the live reader often meets one a beat
/// before the other; most return labels carry only the AWB.
const rtSecondIdGrace = Duration(milliseconds: 1500);

/// Longest wait for the list of saved orders. Auto-save needs it to know that
/// an order is new; after this, saving is left to the operator.
const _savedOrdersWait = Duration(seconds: 3);

/// Longest wait for each step of closing a camera.
const _cameraStepWait = Duration(seconds: 2);

/// Longest wait for a photo of the label, and for reading it. A camera that
/// never answers used to leave "Reading the label…" on for good.
const _photoWait = Duration(seconds: 10);

/// Why the label popup must NOT auto-save right now, or null when it may.
/// Pure so the rule is unit-tested on its own.
///
/// PK auto-saves only once BOTH the Order ID and the AWB are read. RT
/// (Sir, 2026-12-07): one id is enough to save (see RtSaveRule), so a scan
/// that read only one of them waits [rtSecondIdGrace] for the other
/// ('waiting_second_id') and then saves with what it has ([graceOver]).
/// Before this, an AWB-only return label never auto-saved: the gate still
/// demanded a valid Order ID, silently, so nothing even reached the log.
///
/// The operator goes first: while a field is in use ([fieldInUse]), with
/// remarks typed ([remarksTyped]) or after a "scan again" ([askedToRescan]),
/// saving is a tap.
@visibleForTesting
String? labelAutoSaveBlocker({
  required bool settingOn,
  required bool rt,
  required bool orderIdValid,
  required bool awbIsId,
  required bool awbEmpty,
  required bool awbNeedsReview,
  required bool awbOk,
  required bool conflict,
  required bool duplicate,
  bool graceOver = false,
  bool fieldInUse = false,
  bool remarksTyped = false,
  bool askedToRescan = false,
  bool ordersLoading = false,
  bool ordersUnknown = false,
}) {
  if (!settingOn) return 'setting_off';
  final oneIdOnly = rt && ((orderIdValid && awbEmpty) || (!orderIdValid && awbIsId));
  if (!oneIdOnly) {
    if (!orderIdValid) return 'order_id_invalid';
    if (awbEmpty) return 'awb_missing';
  }
  if (askedToRescan) return 'after_rescan';
  if (remarksTyped) return 'remarks_typed';
  if (fieldInUse) return 'field_in_use';
  if (oneIdOnly && !graceOver) return 'waiting_second_id';
  if (awbNeedsReview) return 'awb_needs_review';
  if (!awbOk) return 'awb_not_12_digits';
  if (conflict) return 'order_id_conflict';
  if (duplicate) return 'duplicate';
  if (ordersLoading) return 'orders_loading';
  if (ordersUnknown) return 'orders_unknown';
  return null;
}

class _BarcodeSavePopupState extends State<BarcodeSavePopup> {
  // ─── Fields ───────────────────────────────────────────────────────────
  final _orderIdController = TextEditingController();
  final _awbController = TextEditingController();
  // RT only: what is actually different about the shipment / product, in the
  // user's own words — typed or voice-dictated (Gboard mic).
  final _remarksController = TextEditingController();
  final _orderIdFocus = FocusNode();
  final _awbFocus = FocusNode();
  final _remarksFocus = FocusNode();

  _From _orderIdFrom = _From.none;
  _From _awbFrom = _From.none;

  /// The field texts as last seen: the controllers also report cursor moves.
  String _seenOrderId = '';
  String _seenAwb = '';

  /// The app itself is writing into a field, so it is not the operator's edit.
  bool _filling = false;
  bool _tidyScheduled = false;

  /// A second, different Order ID from the label. Blocks saving until the
  /// operator picks one; never guess between two plausible ids.
  String? _conflict;

  /// Ids the operator decided against, so they are not offered again.
  final _rejectedIds = <String>{};

  /// An Order ID the live reader has met once only and that differs from the
  /// field's. Nothing saves by itself until it is met again (replace, or ask)
  /// or the label shows the field's own one.
  String? _seenOther;

  /// Ids the operator took out of a field. The live reader does not put them
  /// back, or the next frame would undo the correction and save it; SCAN and
  /// "Clear and scan again" do.
  final _removedIds = <String>{};
  final _removedAwbs = <String>{};

  // An AWB from OCR TEXT that holds letters, needed look-alike repair or reads
  // like a phone number, or a barcode in no courier's own format: shown amber,
  // and auto-save waits for a SAVE tap. Cleared by a better read or by any
  // manual edit of the field.
  bool _awbNeedsReview = false;

  /// Courier named in the label text next to the AWB (TEXT scan only). The
  /// digits alone do not tell couriers apart.
  String? _courierOnLabel;

  /// The Order ID that barcode and OCR both read in one photo. Only for the
  /// saved-order log: whether a save was double-confirmed.
  String? _verifiedOrderId;

  /// The Order ID in its canonical shape, whatever the field currently shows.
  String get _orderIdText => OrderIdFormat.canonical(_orderIdController.text);

  /// The AWB in its canonical shape (CAPITALS, letters + digits only).
  String get _awbText => AwbFormat.canonical(_awbController.text);

  /// The remarks as typed (RT only), whitespace squeezed, or null when blank.
  String? get _remarksText {
    if (widget.mode != CaptureMode.rt) return null;
    final t = _remarksController.text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.isEmpty ? null : t;
  }

  bool get _orderIdEmpty => _orderIdController.text.trim().isEmpty;
  bool get _orderIdTooLong => OrderIdFormat.tooLong(_orderIdController.text);
  bool get _orderIdOk => !_orderIdTooLong && isValidOrderId(_orderIdText);

  /// The AWB may be blank; a typed RT AWB must have at least 12 digits (see
  /// awbAllowsSave); PK takes any.
  bool get _awbOk => awbAllowsSave(widget.mode, _awbText);

  /// RT save rule (Settings > Returns). Default: Order ID OR AWB, either one.
  RtSaveRule _rtRule = RtSaveRule.either;
  bool get _rtEither => widget.mode == CaptureMode.rt && _rtRule == RtSaveRule.either;

  /// RT "either" rule: a valid AWB with the Order ID left BLANK is enough to
  /// save, and the order folder is then named after the AWB (Sir, 2026-12-04).
  /// A half-typed or wrong Order ID still blocks - it has to be fixed or
  /// cleared, so a typo is never saved away silently.
  bool get _awbIsId => _rtEither && _orderIdEmpty && isValidReturnAwb(_awbText);

  /// What the order would be filed under now, or null when nothing can be.
  String? get _saveId => _orderIdOk ? _orderIdText : (_awbIsId ? _awbText : null);

  bool get _canSave => _conflict == null && (_awbIsId || (_orderIdOk && _awbOk));

  bool get _fieldInUse => _orderIdFocus.hasFocus || _awbFocus.hasFocus || _remarksFocus.hasFocus;

  /// The keyboard is up. The camera view is folded away then, and nothing is
  /// read: what the operator cannot see must not fill a field.
  bool get _typing => MediaQuery.viewInsetsOf(context).bottom > 0;

  /// RT only: AWB candidates the scanner may pick — digits, at least 12.
  bool Function(String)? get _awbAccept => widget.mode == CaptureMode.rt ? isValidReturnAwb : null;

  /// RT only: when a label offers a 12-digit and a longer valid code, take the
  /// 12-digit one (the usual return AWB).
  bool Function(String)? get _awbPrefer => widget.mode == CaptureMode.rt ? isStandardReturnAwb : null;

  // ─── Camera ───────────────────────────────────────────────────────────
  // Barcode reader is the DEFAULT in both PK and RT (Sir, 2026-11-06): Nimbus
  // prints a proper Order ID barcode, and a barcode read is exact where OCR
  // mixes up 0/O, 1/I and friends. OCR stays one tap away for labels whose
  // barcode is torn or faded. Only one of the two may hold the camera.
  late bool _barcodeMode = widget.startInBarcodeMode ?? true;

  /// The live barcode reader, and its start: a reader can only be stopped once
  /// that is over.
  MobileScannerController? _scanner;
  Future<void> _scannerStart = Future.value();

  /// TEXT mode camera.
  CameraController? _cam;

  /// Finds the barcodes in a TEXT mode photo. Never started, holds no camera.
  final _photoReader = MobileScannerController(autoStart: false);

  /// Running while a camera is being opened, swapped or restarted.
  Future<void>? _opening;
  bool _cameraFailed = false;
  bool _torchOn = false;

  // Zoom 1× by default: 2× over-zoomed small labels and lost the QR/barcode
  // region of big shipping labels.
  int _zoomIndex = 0;
  static const _zoomLevels = [1.0, 2.0, 3.0];
  double _minZoom = 1.0;
  double _maxZoom = 8.0;

  /// Barcode reader zoomed in, for a small or distant barcode.
  bool _closeUp = false;

  /// CameraX's linear zoom (0-1); about 2-3x on phones with 8-10x zoom.
  static const _closeUpZoom = 0.65;

  /// A TEXT mode photo is being taken and read.
  bool _scanning = false;
  Timer? _autoScanTimer;
  bool _autoScanDone = false;

  /// What to say while nothing has been found, instead of the standard hint.
  String? _note;

  // The last ids the live reader saw. A value already in a field is replaced
  // or disputed only by the same read twice in a row: with two labels on the
  // table, single reads would flip it back and forth.
  String? _lastLiveOrderId;
  String? _lastLiveAwb;

  // Popup-open timestamp + one-shot latch for the
  // barcode_scanner_first_detection analytics event (time to first read on
  // the real phone).
  final _openedAt = DateTime.now();
  bool _firstDetectionLogged = false;

  // Watches the CAMERA, not the barcodes. mobile_scanner's Android side sends
  // nothing at all while no barcode is in the window, so a quiet reader is not
  // a stuck one. Stuck means the camera itself failed: start() reported an
  // error, or the session is still not running 5s after it was asked to.
  // A running camera with no barcode yet only changes the hint line.
  Timer? _scanWatchdog;

  // ─── Settings ─────────────────────────────────────────────────────────
  bool _autoLabelScan = false;
  bool _autoLabelSave = true;
  int _autoScanDelayMs = 900;
  bool _sound = true;

  // ─── Saved orders ─────────────────────────────────────────────────────
  // The folder names come at once and answer "is this order already saved?";
  // the AWBs and times need every meta.json and follow later.
  Set<String> _savedKeys = {};
  final _savedAt = <String, DateTime>{};

  /// Known PK-saved order ids: ground truth for the RT near-match check.
  Set<String> _pkOrderIds = {};

  // AWB -> the orders saved with it. PK and RT apart: a return often travels
  // back on its ORIGINAL AWB, so a PK order with this AWB is the same parcel
  // coming home, not a duplicate.
  final _pkAwbs = <String, Set<String>>{};
  final _rtAwbs = <String, Set<String>>{};
  late final Future<void> _savedNames;
  late final Future<void> _savedAwbs;
  bool _namesLoaded = false;
  bool _awbsLoaded = false;
  bool _ordersWaitOver = false;
  Timer? _ordersWait;

  bool _isSaved(String id) =>
      _savedKeys.contains(FileNamingService.orderFolderName(id, widget.mode)) || _savedKeys.contains(id);

  /// This order is in the gallery already. Saving keeps both (the storage sets
  /// the earlier one aside), but never without asking.
  bool get _alreadySaved {
    final id = _saveId;
    return id != null && _isSaved(id);
  }

  /// Another saved order that carries this AWB, or null. Only judged once the
  /// form is complete, so a half-filled one never flashes a false alarm.
  String? get _awbOwner {
    final id = _saveId;
    final awb = _awbText;
    if (id == null || awb.isEmpty) return null;
    final owners = {...?_rtAwbs[awb], if (_orderIdOk) ...?_pkAwbs[awb]}..remove(id);
    return owners.isEmpty ? null : owners.first;
  }

  // ─── Saving and closing ───────────────────────────────────────────────
  /// One latch for every way out (SAVE, auto-save, X, back): set while the
  /// popup asks a last question or closes, so nothing can pop it twice. Taken
  /// back when the operator decides to stay.
  bool _closing = false;
  bool _saving = false;

  /// Set once [_releaseHardware] has run: no camera may be opened any more.
  bool _hardwareReleased = false;

  /// The operator asked for a new scan of a wrong label; from then on saving
  /// is a tap, or the same label would bring the same question back by itself.
  bool _askedToRescan = false;

  /// RT: armed when a scan has read only one of the two ids; saves with that
  /// one if the other has not turned up within [rtSecondIdGrace].
  Timer? _secondIdTimer;

  /// An auto-save held up by something that passes by itself (a field in use,
  /// the saved orders still loading); run again when it has passed.
  VoidCallback? _heldAutoSave;

  // Last reason auto-save declined to fire, so the analytics log records a
  // reason once per change rather than once per detection frame.
  String? _lastAutoSaveBlock;

  /// What the operator was last told by sound and vibration, so the same thing
  /// is told once.
  String? _lastSignal;

  @override
  void initState() {
    super.initState();
    // First of all, so the duplicate check is there before the first read.
    _savedNames = _loadSavedNames();
    _savedAwbs = _loadSavedAwbs();
    _ordersWait = Timer(_savedOrdersWait, () {
      _ordersWaitOver = true;
      _resumeAutoSave();
    });
    _orderIdController.addListener(_onIdsEdited);
    _awbController.addListener(_onIdsEdited);
    _remarksController.addListener(_onRemarksEdited);
    for (final node in [_orderIdFocus, _awbFocus, _remarksFocus]) {
      node.addListener(_onFocusChanged);
    }
    unawaited(_withCamera(() async {
      // The settings say which reader opens, so no camera before them.
      await _loadLabelSettings();
      if (!mounted || _hardwareReleased) return;
      await _openReader();
    }));
    VolumeButtonService().registerListener('barcode_popup', (event) {
      if (!mounted || _closing || _typing || (event != 1 && event != 2)) return;
      if (!_barcodeMode) {
        unawaited(_scan());
      } else if (event == 1) {
        // The live reader needs no trigger, so Volume Up saves instead.
        unawaited(_onSave());
      }
    });
  }

  @override
  void dispose() {
    _autoScanTimer?.cancel();
    _scanWatchdog?.cancel();
    _secondIdTimer?.cancel();
    _ordersWait?.cancel();
    VolumeButtonService().unregisterListener('barcode_popup');
    // Both are gone already unless the route was removed from outside, see
    // _releaseHardware.
    _cam?.dispose();
    _scanner?.dispose();
    _photoReader.dispose();
    _orderIdController.dispose();
    _awbController.dispose();
    _remarksController.dispose();
    _orderIdFocus.dispose();
    _awbFocus.dispose();
    _remarksFocus.dispose();
    super.dispose();
  }

  Future<void> _loadLabelSettings() async {
    if (widget.startInBarcodeMode == null) {
      final method = await CameraSettingsService.getDefaultScanMethodForMode(widget.mode);
      _barcodeMode = method == LabelScanMethod.barcode;
    }
    _autoLabelScan = await CameraSettingsService.getAutoLabelScanForMode(widget.mode);
    _autoLabelSave = await CameraSettingsService.getAutoLabelSaveForMode(widget.mode);
    _autoScanDelayMs = await CameraSettingsService.getAutoScanDelayMsForMode(widget.mode);
    _rtRule = await CameraSettingsService.getRtSaveRule();
    _sound = await CameraSettingsService.getSound();
    if (mounted) setState(() {});
    unawaited(ActivityLogService.log(
      event: 'label_popup_open',
      mode: widget.mode,
      extra: {
        'auto_save': '$_autoLabelSave',
        'auto_scan': '$_autoLabelScan',
        'barcode_mode': '$_barcodeMode',
      },
    ));
  }

  Future<void> _loadSavedNames() async {
    try {
      final keys = await LocalStorageService().listOrderKeys();
      _savedKeys = keys.toSet();
      _pkOrderIds = {
        for (final k in keys)
          if (FileNamingService.modeFromFolder(k) == CaptureMode.pk) FileNamingService.bareOrderIdFromFolder(k),
      };
      _namesLoaded = true;
    } catch (e) {
      debugPrint('Saved order names not read: $e');
      _ordersWaitOver = true; // they will not come: saving is a tap now
    }
    _resumeAutoSave();
  }

  Future<void> _loadSavedAwbs() async {
    try {
      for (final (:key, awb: written, :startedAt) in await LocalStorageService().listAwbs()) {
        if (startedAt != null) _savedAt[key] = startedAt.toLocal();
        final awb = AwbFormat.canonical(written ?? '');
        if (awb.isEmpty) continue;
        final owners = FileNamingService.modeFromFolder(key) == CaptureMode.pk ? _pkAwbs : _rtAwbs;
        owners.putIfAbsent(awb, () => <String>{}).add(FileNamingService.bareOrderIdFromFolder(key));
      }
    } catch (e) {
      debugPrint('Saved AWBs not read: $e');
    }
    await _savedNames; // an auto-save that waited for this needs them as well
    _awbsLoaded = true;
    if (!mounted) return;
    _fillFromPacking();
    _resumeAutoSave();
  }

  // ─── Field edits ──────────────────────────────────────────────────────

  /// Writes into a field without it counting as the operator's edit.
  void _put(TextEditingController c, String text) {
    if (c.text == text) return;
    _filling = true;
    c.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _filling = false;
  }

  void _setOrderId(String id, _From from) {
    _put(_orderIdController, id);
    _orderIdFrom = from;
    _conflict = null;
    _seenOther = null;
    // A field that still has the cursor although the keyboard is gone lets go
    // of it, or it would hold up the auto-save.
    if (_orderIdFocus.hasFocus) _orderIdFocus.unfocus();
  }

  void _onIdsEdited() {
    final hadOrderId = _seenOrderId;
    final hadAwb = _seenAwb;
    final orderIdChanged = _orderIdController.text != _seenOrderId;
    final awbChanged = _awbController.text != _seenAwb;
    _seenOrderId = _orderIdController.text;
    _seenAwb = _awbController.text;
    if (_filling || !(orderIdChanged || awbChanged)) return;

    if (orderIdChanged) {
      if (_orderIdFrom == _From.packing) _rejectedIds.add(hadOrderId);
      final before = OrderIdFormat.canonical(hadOrderId);
      if (isValidOrderId(before)) _removedIds.add(before);
      _orderIdFrom = _orderIdEmpty ? _From.none : _From.typed;
      _conflict = null;
      _seenOther = null;
      // A finished Order ID shows its hyphens; an unfinished one is left alone
      // so the keyboard (voice typing included) is never interrupted.
      if (!_orderIdTooLong && isOrderIdShape(_orderIdText)) _scheduleTidy();
    }
    if (awbChanged) {
      if (_awbFrom != _From.typed && _awbFrom != _From.none) _removedAwbs.add(AwbFormat.canonical(hadAwb));
      _awbFrom = _awbController.text.trim().isEmpty ? _From.none : _From.typed;
      // Typing in the field is the check the review flag asked for.
      _awbNeedsReview = false;
      _courierOnLabel = null;
      _dropPackingId();
      _fillFromPacking();
    }
    // The operator has taken over: an earlier scan no longer saves by itself.
    _secondIdTimer?.cancel();
    _secondIdTimer = null;
    _heldAutoSave = null;
    _note = null;
    _refresh();
  }

  void _onRemarksEdited() {
    if (mounted) setState(() {});
  }

  /// Leaving a field tidies it (hyphens, capitals, spaces) - never while it is
  /// being typed or dictated, see order_id_input_formatter.dart.
  void _onFocusChanged() {
    if (!mounted) return;
    if (!_orderIdFocus.hasFocus && !_orderIdTooLong) {
      _put(_orderIdController, _orderIdText);
      if (_orderIdEmpty) _orderIdFrom = _From.none;
    }
    if (!_awbFocus.hasFocus) {
      _put(_awbController, _awbText);
      if (_awbText.isEmpty) _awbFrom = _From.none;
    }
    if (_fieldInUse) {
      setState(() {});
    } else {
      _resumeAutoSave();
    }
  }

  /// Once an Order ID is complete the field is tidied (hyphens appear) - on
  /// the next frame, outside the keyboard's own update.
  void _scheduleTidy() {
    if (_tidyScheduled) return;
    _tidyScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _tidyScheduled = false;
      if (!mounted) return;
      if (!_orderIdTooLong && isOrderIdShape(_orderIdText)) _put(_orderIdController, _orderIdText);
    });
  }

  /// RT label with only the AWB: when exactly one order was packed with that
  /// AWB, it is that order coming back. Named after the AWB instead of its
  /// Order ID, the return could not be matched to it.
  String? get _packedOrderId {
    if (widget.mode != CaptureMode.rt || !_orderIdEmpty || !isValidReturnAwb(_awbText)) return null;
    final ids = _pkAwbs[_awbText];
    if (ids == null || ids.length != 1) return null;
    final id = ids.first;
    return isValidOrderId(id) && !_rejectedIds.contains(id) && !_removedIds.contains(id) ? id : null;
  }

  void _fillFromPacking() {
    if (_closing || _orderIdFocus.hasFocus) return;
    if (_packedOrderId case final String id) _setOrderId(id, _From.packing);
  }

  /// The AWB changes, so the order that was packed with the old one goes.
  void _dropPackingId() {
    if (_orderIdFrom == _From.packing) _setOrderId('', _From.none);
  }

  /// Repaints after the ids, or what is known about them, changed - and tells
  /// it by sound and vibration.
  void _refresh() {
    if (!mounted) return;
    setState(() {});
    final problem = _conflict != null || _alreadySaved;
    final signal = problem
        ? 'problem ${_conflict ?? _saveId}'
        : _canSave && _awbText.isNotEmpty && _seenOther == null
            ? 'locked'
            : null;
    if (signal == _lastSignal) return;
    _lastSignal = signal;
    if (signal != null) unawaited(problem ? _playProblemFeedback() : _playLockFeedback());
  }

  /// Confirms scan-lock with a double haptic pulse (a single heavyImpact can be
  /// missed on phones with subtle motors) and the camera shutter sound:
  /// `SystemSound.play(click)` is silent on most Android phones.
  Future<void> _playLockFeedback() async {
    try {
      await HapticFeedback.heavyImpact();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      await HapticFeedback.vibrate();
      if (_sound) await NativeCameraSound.playShutter();
    } catch (e) {
      debugPrint('Lock feedback failed: $e');
    }
  }

  /// Already saved, or two different ids: a long rattle and no beep, so it is
  /// not taken for a good scan without looking.
  Future<void> _playProblemFeedback() async {
    try {
      for (var i = 0; i < 4; i++) {
        await HapticFeedback.vibrate();
        await Future<void>.delayed(const Duration(milliseconds: 130));
      }
    } catch (e) {
      debugPrint('Problem feedback failed: $e');
    }
  }

  // ─── What a scan may write ────────────────────────────────────────────

  /// Offers a scanned Order ID to the form; true when something changed.
  ///
  /// An empty field takes it. A barcode replaces what OCR or a packing record
  /// gave. Everything else that differs is a question for the operator - also
  /// a barcode and a text that disagree on one photo: a misread barcode can
  /// still pass its own checksum, and one video under a wrong Order ID already
  /// cost a claim.
  /// [confirmed]: seen twice (live reader) or read from a photo.
  bool _takeOrderId(String id, _From from, {bool confirmed = true}) {
    if (_rejectedIds.contains(id)) return false;
    if (_orderIdEmpty) {
      if (_removedIds.contains(id)) return false;
      _setOrderId(id, from);
      return true;
    }
    final weaker = _orderIdFrom == _From.text || _orderIdFrom == _From.packing;
    if (id == _orderIdText && !_orderIdTooLong) {
      _seenOther = null;
      if (from != _From.barcode || !weaker) return false;
      _orderIdFrom = from;
      return true;
    }
    if (id == _conflict) return false;
    if (!confirmed) {
      _seenOther = id;
      return false;
    }
    if (from == _From.barcode && weaker) {
      _setOrderId(id, from);
      return true;
    }
    _seenOther = null;
    _conflict = id;
    return true;
  }

  /// Offers a scanned AWB to the form; true when something changed. Typed ones
  /// stay: labels carry sort and route codes too, so another code on the label
  /// says nothing against it.
  bool _takeAwb(AwbClassification pick, _From from, {CarrierPattern? hint, bool confirmed = true}) {
    if (_awbFrom == _From.typed) return false;
    if (_awbText.isEmpty && _removedAwbs.contains(pick.value)) return false;
    final doubtful = pick.isLooseMatch(hint: hint) ||
        (from == _From.text &&
            (pick.ocrFixes > 0 || pick.value.contains(RegExp(r'[A-Z]')) || looksLikePhoneNumber(pick.value)));
    if (_awbText.isNotEmpty) {
      final better = from == _From.barcode && (_awbFrom == _From.text || (_awbNeedsReview && !doubtful));
      if (!better || !confirmed) return false;
    }
    if (pick.value != _awbText) _dropPackingId();
    _put(_awbController, pick.value);
    _awbFrom = from;
    _awbNeedsReview = doubtful;
    _courierOnLabel = hint?.name;
    if (_awbFocus.hasFocus) _awbFocus.unfocus();
    _fillFromPacking();
    return true;
  }

  void _resolveConflict({required bool useOther}) {
    final other = _conflict;
    if (other == null || _closing) return;
    unawaited(HapticFeedback.selectionClick());
    _rejectedIds.add(useOther ? _orderIdText : other);
    // Chosen by hand now, so no later read changes it.
    _setOrderId(useOther ? other : _orderIdController.text, _From.typed);
    _refresh();
  }

  /// Empties the ids for a new scan of the label. Remarks stay.
  void _rescan() {
    _secondIdTimer?.cancel();
    _secondIdTimer = null;
    _heldAutoSave = null;
    _askedToRescan = true;
    _rejectedIds.clear();
    _removedIds.clear();
    _removedAwbs.clear();
    _setOrderId('', _From.none);
    _put(_awbController, '');
    _awbFrom = _From.none;
    _awbNeedsReview = false;
    _courierOnLabel = null;
    _verifiedOrderId = null;
    _lastLiveOrderId = null;
    _lastLiveAwb = null;
    _note = 'Scan the label again.';
    _refresh();
  }

  Future<void> _onRescanTap() async {
    // A photo being read would fill the fields again right after the clearing.
    if (_closing || _scanning) return;
    if (_orderIdFrom == _From.typed || _awbFrom == _From.typed) {
      _beginClosing(); // nothing may save while the question is open
      final clear = await showRfConfirm(
        context,
        title: 'Clear and scan again?',
        message: 'This clears the Order ID and the AWB you entered.',
        confirmLabel: 'Clear',
      );
      if (!mounted) return;
      _stay();
      if (!clear) return;
    }
    _rescan();
  }

  // ─── Auto-save ─────────────────────────────────────────────────────────

  /// Why auto-save must NOT fire right now, or null when it may. Every
  /// scan-driven path (tap scan, auto-scan, live reader) asks this one
  /// question. The rule itself is [labelAutoSaveBlocker].
  String? _autoSaveBlocker({required bool graceOver}) => labelAutoSaveBlocker(
        settingOn: _autoLabelSave,
        rt: widget.mode == CaptureMode.rt,
        orderIdValid: _orderIdOk,
        awbIsId: _awbIsId,
        awbEmpty: _awbText.isEmpty,
        awbNeedsReview: _awbNeedsReview,
        awbOk: _awbOk,
        conflict: _conflict != null || _seenOther != null,
        duplicate: _alreadySaved || _awbOwner != null,
        graceOver: graceOver,
        fieldInUse: _fieldInUse,
        remarksTyped: _remarksText != null,
        askedToRescan: _askedToRescan,
        // Only an AWB: the packing records may still give the Order ID, and a
        // return filed without it is hard to match, so that wait has no limit.
        ordersLoading: _awbIsId ? !_awbsLoaded : !_ordersWaitOver && !(_namesLoaded && _awbsLoaded),
        ordersUnknown: !_namesLoaded,
      );

  /// Saves and closes the popup if [_autoSaveBlocker] allows. [source] names
  /// the path that asked ('scan', 'auto_scan', 'live'; '+wait' once the RT
  /// second-id wait ran out) for the analytics log.
  void _maybeAutoSave(String source, {bool graceOver = false}) {
    if (!mounted || _closing) return;
    final blocker = _autoSaveBlocker(graceOver: graceOver);
    if (blocker == 'waiting_second_id') {
      _secondIdTimer ??= Timer(rtSecondIdGrace, () {
        _secondIdTimer = null;
        _maybeAutoSave('$source+wait', graceOver: true);
        if (mounted) setState(() {});
      });
      return;
    }
    _secondIdTimer?.cancel();
    _secondIdTimer = null;
    _heldAutoSave = blocker == 'field_in_use' || blocker == 'orders_loading'
        ? () => _maybeAutoSave(source, graceOver: graceOver)
        : null;
    if (blocker != null) {
      // Nothing to say about an empty form; every other reason is worth a
      // row, once per change, so "auto-save didn't fire" is diagnosable from
      // the Firestore log instead of guessed at.
      if (blocker != 'order_id_invalid' && blocker != _lastAutoSaveBlock) {
        unawaited(ActivityLogService.log(
          event: 'auto_save_blocked',
          mode: widget.mode,
          orderId: _orderIdText,
          extra: {'reason': blocker, 'source': source},
        ));
      }
      _lastAutoSaveBlock = blocker;
      return;
    }
    _lastAutoSaveBlock = null;
    unawaited(_onSave(autoSource: source));
  }

  /// Something an auto-save was waiting for is over. Only a scan that was held
  /// up is run again; what is being typed is never saved by itself.
  void _resumeAutoSave() {
    if (!mounted) return;
    _refresh();
    final held = _heldAutoSave;
    _heldAutoSave = null;
    held?.call();
  }

  // ─── Camera ───────────────────────────────────────────────────────────

  /// Runs one change of the camera (open, swap, restart) at a time: the
  /// Android side is one shared object, and two changes at once leave it half
  /// open. A tap that comes meanwhile does nothing.
  Future<void> _withCamera(Future<void> Function() change) async {
    if (_opening != null || _hardwareReleased) return;
    final over = Completer<void>();
    _opening = over.future;
    setState(() => _cameraFailed = false);
    try {
      await change();
    } catch (e) {
      debugPrint('Camera not opened: $e');
      _cameraFailed = true;
    }
    _opening = null;
    over.complete();
    if (mounted) setState(() {});
  }

  Future<void> _openReader() => _barcodeMode ? _openScanner() : _openTextCamera();

  /// The live reader. Tuned for speed (Sir, 2026-11-06, "barcode laggy"):
  ///  - Only the symbologies shipping labels use. ML Kit runs one detector per
  ///    requested format on every frame; dropping PDF417, DataMatrix and
  ///    EAN-13 (a retail product code, never an Order ID or AWB) cuts the work
  ///    per frame — Google's own ML Kit guidance for faster scanning.
  ///  - DetectionSpeed.unrestricted: every camera frame is analysed. The
  ///    default (normal) analyses at most one frame per 250 ms, which is the
  ///    "it sees the barcode but takes a moment" feel. CameraX's
  ///    keep-only-latest backpressure means frames never queue up, so this
  ///    costs CPU, not latency, and the reader is open only for seconds.
  ///  - 1920x1080 analysis: the Order ID barcode has narrower bars than the
  ///    AWB one and only decodes at ~1.5-2x the default resolution.
  ///  - No frame image (returnImage false): the per-frame PNG + OCR
  ///    cross-check was the 2026-09-23 lag. A decoded Code128 value carries
  ///    its own checksum, so it is trusted as read.
  ///  - autoStart off: started and stopped here, so that folding the view away
  ///    for the keyboard does not close the camera.
  Future<void> _openScanner() async {
    await _settle(PhoneCamera.untilFree);
    if (!mounted || _hardwareReleased) return;
    final scanner = MobileScannerController(
      autoStart: false,
      formats: const [
        BarcodeFormat.code128,
        BarcodeFormat.code39,
        BarcodeFormat.qrCode,
      ],
      detectionSpeed: DetectionSpeed.unrestricted,
      cameraResolution: const Size(1920, 1080),
    )..addListener(_onScannerState);
    setState(() => _scanner = scanner);
    _armScanWatchdog();
    _scannerStart = scanner.start();
    await _settle(_scannerStart);
  }

  Future<void> _openTextCamera() async {
    final opening = PhoneCamera.open(resolution: ResolutionPreset.high);
    final OpenCamera opened;
    try {
      // For one that hangs. A slow or busy one is PhoneCamera's to judge.
      opened = await opening.timeout(const Duration(seconds: 12));
    } on TimeoutException {
      // Should it open after all, nobody else would close it.
      unawaited(opening.then((late) => PhoneCamera.close(late.controller), onError: (_) {}));
      rethrow;
    }
    // Closed while it was opening: the same.
    if (!mounted || _hardwareReleased) return _settle(PhoneCamera.close(opened.controller));
    _minZoom = opened.minZoom;
    _maxZoom = opened.maxZoom;
    setState(() => _cam = opened.controller);
    await _applyZoom();
    _scheduleAutoScanOnce();
  }

  /// Closes whichever camera is open, and returns once it is.
  Future<void> _closeReader() async {
    _scanWatchdog?.cancel();
    _autoScanTimer?.cancel();
    final scanner = _scanner;
    final cam = _cam;
    final torchOn = _torchOn;
    _scanner = null;
    _cam = null;
    _torchOn = false;
    _closeUp = false;
    if (scanner == null && cam == null) return;
    if (mounted) setState(() {});
    // Let the frame that drops the preview widgets finish before the
    // controllers behind them are disposed.
    await WidgetsBinding.instance.endOfFrame;
    if (scanner != null) {
      scanner.removeListener(_onScannerState);
      await _settle(PhoneCamera.hold(_closeScanner(scanner, _scannerStart)));
    }
    if (cam != null) {
      // The camera plugin remembers the light for the next controller.
      if (torchOn) await _settle(cam.setFlashMode(FlashMode.off));
      await _settle(PhoneCamera.close(cam));
    }
  }

  /// A reader that is still [starting] ignores stop(), and the camera would
  /// stay open on the Android side: the next one then finds it busy.
  static Future<void> _closeScanner(MobileScannerController scanner, Future<void> starting) async {
    for (final step in [() => starting, scanner.stop, scanner.dispose]) {
      try {
        await step().timeout(const Duration(seconds: 5));
      } catch (e) {
        debugPrint('Closing the label scanner: $e');
      }
    }
  }

  /// Waits for one step of closing a camera. A camera that fails or does not
  /// answer must not keep the popup open.
  Future<void> _settle(Future<void> step) async {
    try {
      await step.timeout(_cameraStepWait);
    } catch (e) {
      debugPrint('Camera step: $e');
    }
  }

  /// Hands the camera from one reader to the other.
  void _switchReader(bool barcode) {
    if (barcode == _barcodeMode || _closing || _scanning) return;
    unawaited(_withCamera(() async {
      _note = null;
      _seenOther = null;
      setState(() => _barcodeMode = barcode);
      await _closeReader();
      if (mounted && !_hardwareReleased) await _openReader();
    }));
  }

  /// Hard reset: a start() that hung half-way cannot be repeated on the same
  /// controller, so everything is closed and a new one opened.
  void _retryCamera() {
    if (_closing) return;
    unawaited(_withCamera(() async {
      unawaited(HapticFeedback.selectionClick());
      if (_barcodeMode) unawaited(ActivityLogService.log(event: 'barcode_scanner_retry', mode: widget.mode));
      await _closeReader();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (mounted && !_hardwareReleased) await _openReader();
    }));
  }

  /// Camera session changes: running, error, light on or off.
  void _onScannerState() {
    final state = _scanner?.value;
    if (state == null || !mounted) return;
    final error = state.error;
    if (error != null) {
      _scannerFailed('error_${error.errorCode.name}');
    } else {
      setState(() {
        if (state.isRunning) _cameraFailed = false;
      });
    }
  }

  void _scannerFailed(String reason) {
    if (_cameraFailed || !mounted) return;
    _scanWatchdog?.cancel();
    setState(() => _cameraFailed = true);
    unawaited(ActivityLogService.log(
      event: 'barcode_scanner_stuck',
      mode: widget.mode,
      extra: {'reason': reason},
    ));
  }

  /// Gives the camera 5 s to come up (open, switch back from TEXT, Retry).
  /// Running but no barcode yet is normal — only the hint line changes.
  void _armScanWatchdog() {
    _scanWatchdog?.cancel();
    _scanWatchdog = Timer(const Duration(seconds: 5), () {
      final state = _scanner?.value;
      if (!mounted || state == null) return;
      if (!state.isRunning) {
        _scannerFailed('not_running_5s');
      } else if (!_firstDetectionLogged) {
        setState(() => _note = 'No barcode seen yet. Move closer, or use Text.');
      }
    });
  }

  bool get _lightOn => _barcodeMode ? _scanner?.value.torchState == TorchState.on : _torchOn;

  bool get _canLight {
    if (_barcodeMode) {
      final state = _scanner?.value;
      return state != null && state.isRunning && state.torchState != TorchState.unavailable;
    }
    return _cam != null;
  }

  Future<void> _toggleLight() async {
    final cam = _cam;
    final on = !_torchOn;
    try {
      if (_barcodeMode) {
        await _scanner?.toggleTorch(); // reports back through _onScannerState
      } else {
        // Noted before the camera answers: a second tap, or a close meanwhile,
        // must know which way the light was sent.
        setState(() => _torchOn = on);
        await cam?.setFlashMode(on ? FlashMode.torch : FlashMode.off);
      }
    } catch (e) {
      debugPrint('Light not switched: $e');
      if (!mounted) return;
      if (cam != null && cam == _cam) setState(() => _torchOn = !on);
      showRfSnack(context, 'The light did not switch.', tone: RfTone.warning);
    }
  }

  Future<void> _applyZoom() async {
    try {
      await _cam?.setZoomLevel(_zoomLevels[_zoomIndex].clamp(_minZoom, _maxZoom));
    } catch (e) {
      debugPrint('Zoom not set: $e');
    }
  }

  void _setZoom(int idx) {
    if (idx == _zoomIndex) return;
    setState(() => _zoomIndex = idx);
    unawaited(_applyZoom());
  }

  Future<void> _toggleCloseUp() async {
    setState(() => _closeUp = !_closeUp);
    try {
      await (_closeUp ? _scanner?.setZoomScale(_closeUpZoom) : _scanner?.resetZoomScale());
    } catch (e) {
      debugPrint('Zoom not set: $e');
    }
  }

  // ─── Live barcode reader ──────────────────────────────────────────────

  /// Detections arrive continuously while the reader is open, and values
  /// ACCUMULATE across frames instead of coming from one shot. The Order ID
  /// and AWB barcodes sit apart on an Amazon label and rarely fall inside the
  /// scan window together, so Sir can sweep the phone along the label and
  /// each one locks in as it passes. Nothing outside the window is ever
  /// considered — mobile_scanner drops those natively, in
  /// isBarcodeInScanWindow() on the Android side, so this really is a crop
  /// and not just an overlay.
  void _onBarcodesDetected(BarcodeCapture capture) {
    if (!mounted || !_barcodeMode || _closing || _opening != null || _typing) return;
    final values = _valuesOf(capture);
    if (values.isEmpty) return;

    if (!_firstDetectionLogged) {
      _firstDetectionLogged = true;
      unawaited(ActivityLogService.log(
        event: 'barcode_scanner_first_detection',
        mode: widget.mode,
        extra: {'ms_since_open': '${DateTime.now().difference(_openedAt).inMilliseconds}'},
      ));
    }

    var changed = false;
    final otherBefore = _seenOther;
    var awbInDoubt = false;
    final id = _orderIdIn(values);
    if (id != null) {
      changed = _takeOrderId(id, _From.barcode, confirmed: id == _lastLiveOrderId);
      _lastLiveOrderId = id;
    }
    // The label's AWB is a barcode too. pickAwbFromBarcodes skips Order IDs,
    // so the two can never take each other's slot.
    final awb = CarrierPatterns.pickAwbFromBarcodes(values, accept: _awbAccept, prefer: _awbPrefer);
    if (awb != null) {
      if (_takeAwb(awb, _From.barcode, confirmed: awb.value == _lastLiveAwb)) changed = true;
      _lastLiveAwb = awb.value;
      // Against an AWB read from the text, met once so far: not the moment to
      // save the text one.
      awbInDoubt = _awbFrom == _From.text && awb.value != _awbText;
    }
    // The label shows the field's own Order ID again: an auto-save that the
    // doubt held up may go on.
    final doubtOver = otherBefore != null && _seenOther == null && _lastAutoSaveBlock == 'order_id_conflict';
    if (!changed && !doubtOver) {
      if (_seenOther != otherBefore) setState(() {});
      return;
    }
    if (changed) unawaited(HapticFeedback.mediumImpact());
    if (!awbInDoubt) _maybeAutoSave('live');
    _refresh();
  }

  List<String> _valuesOf(BarcodeCapture? capture) => [
        for (final b in capture?.barcodes ?? const <Barcode>[])
          if (b.rawValue?.trim() case final String v when v.isNotEmpty) v,
      ];

  /// The Order ID among [values], taken only if it ALREADY is one (shape and
  /// prefix). No digit-guessing, no "any 17 digits on the page" fallback:
  /// those are what put a tracking number into this field in the first place.
  String? _orderIdIn(List<String> values) {
    for (final v in values) {
      final id = scannedOrderId(v);
      if (id != null && isValidOrderId(id)) return id;
    }
    return null;
  }

  // ─── TEXT scan ────────────────────────────────────────────────────────

  void _scheduleAutoScanOnce() {
    _autoScanTimer?.cancel();
    if (!_autoLabelScan || _autoScanDone) return;
    _autoScanTimer = Timer(Duration(milliseconds: _autoScanDelayMs), () {
      if (!mounted || _orderIdOk || _typing) return;
      _scan(fromAuto: true);
    });
  }

  /// Takes a photo of the label and reads its barcodes and its text. The
  /// courier named in the text helps to pick the AWB among the barcodes; the
  /// text itself is only searched for an AWB when no barcode gave one.
  Future<void> _scan({bool fromAuto = false}) async {
    if (_closing || _scanning || _opening != null) return;
    final cam = _cam;
    if (cam == null) {
      _retryCamera();
      return;
    }
    _autoScanDone = true;
    _autoScanTimer?.cancel();
    if (!fromAuto) {
      FocusManager.instance.primaryFocus?.unfocus();
      // Asked for by hand: what was cleared earlier may be read again.
      _removedIds.clear();
      _removedAwbs.clear();
    }
    setState(() {
      _scanning = true;
      _note = null;
    });
    XFile? photo;
    try {
      photo = await cam.takePicture().timeout(_photoWait);
      final (capture, label) =
          await (_photoReader.analyzeImage(photo.path), OcrService.scanAll(photo.path)).wait.timeout(_photoWait);
      if (!mounted || _hardwareReleased) return;

      final barcodes = _valuesOf(capture);
      final barcodeId = _orderIdIn(barcodes);
      final textId = label.orderId;
      final courier = CarrierPatterns.detectCarrierFromText(label.fullText);
      final barcodeAwb = CarrierPatterns.pickAwbFromBarcodes(
        barcodes,
        hint: courier,
        accept: _awbAccept,
        prefer: _awbPrefer,
      );
      final textAwb = barcodeAwb != null
          ? null
          : CarrierPatterns.findAwbInText(label.fullText, hint: courier, accept: _awbAccept, prefer: _awbPrefer);
      debugPrint('Scan: ${barcodes.length} barcode(s), courier ${courier?.name}');

      if (barcodeId != null) _takeOrderId(barcodeId, _From.barcode);
      if (textId != null) _takeOrderId(textId, _From.text);
      if (barcodeId != null && barcodeId == textId) _verifiedOrderId = barcodeId;
      if (barcodeAwb != null) _takeAwb(barcodeAwb, _From.barcode, hint: courier);
      if (textAwb != null) _takeAwb(textAwb, _From.text, hint: courier);
      if ((barcodeId ?? textId ?? barcodeAwb ?? textAwb) == null) {
        _note = 'Nothing found. Move closer, hold still and scan again.';
      }
    } catch (e) {
      debugPrint('Scan failed: $e');
      _note = 'The photo did not work. Scan again.';
    } finally {
      _scanning = false;
      if (mounted) setState(() {});
    }
    if (photo != null) unawaited(_deletePhoto(photo.path));
    if (!mounted || _hardwareReleased) return;
    if (photo == null) return _retryCamera(); // it may be stuck: open it anew
    _maybeAutoSave(fromAuto ? 'auto_scan' : 'scan');
    _refresh();
  }

  /// The photo of a scan is of no use once it has been read.
  Future<void> _deletePhoto(String path) async {
    try {
      await File(path).delete();
    } catch (_) {/* goes with the next clean-up of the cache */}
  }

  // ─── Saving and closing ───────────────────────────────────────────────

  void _beginClosing() {
    _closing = true;
    _secondIdTimer?.cancel();
    _secondIdTimer = null;
    _autoScanTimer?.cancel();
    _heldAutoSave = null;
  }

  /// The operator decided not to leave after all.
  void _stay() {
    setState(() {
      _closing = false;
      _saving = false;
    });
    if (_cam != null) _scheduleAutoScanOnce();
  }

  /// Every save (auto-save, SAVE, Volume Up) goes through here, so both
  /// questions are asked no matter how it was triggered. [autoSource] is set
  /// only for auto-saves, for the log.
  Future<void> _onSave({String? autoSource}) async {
    if (!mounted || _closing || _scanning || !_canSave) return;
    if (_seenOther case final String other when _orderIdOk) {
      // The label showed another Order ID, once. Saving is the last moment to
      // ask which one is right.
      _seenOther = null;
      _conflict = other;
      _refresh();
      return;
    }
    _beginClosing();
    FocusManager.instance.primaryFocus?.unfocus();
    if (!(_awbIsId ? _awbsLoaded : _namesLoaded) && !_ordersWaitOver) {
      setState(() => _saving = true);
      await (_awbIsId ? _savedAwbs : _savedNames).timeout(_savedOrdersWait, onTimeout: () {});
      if (!mounted) return;
      setState(() => _saving = false);
    }
    // RT without an Order ID: the packing record may have it, else the AWB
    // names the order (folder, files).
    final awb = _awbText;
    if (_packedOrderId case final String id) _setOrderId(id, _From.packing);
    final awbNamesOrder = !_orderIdOk;
    var orderId = awbNamesOrder ? awb : _orderIdText;

    if (widget.mode == CaptureMode.rt && !awbNamesOrder) {
      final match = findNearMatch(orderId, _pkOrderIds);
      if (match != null) {
        final choice = await _askWhichOrderId(orderId, match.candidate);
        if (!mounted) return;
        switch (choice) {
          case _MismatchResolution.useSuggested:
            orderId = match.candidate;
            _setOrderId(orderId, _From.typed);
          case _MismatchResolution.keep:
            break;
          case _MismatchResolution.rescan:
            _stay();
            _rescan();
            return;
          case null:
            _stay();
            return;
        }
      }
    }
    // After the question above: it can change which order this is.
    if (_isSaved(orderId)) {
      final keepBoth = await _askKeepBoth(orderId);
      if (!mounted) return;
      if (keepBoth != true) {
        _stay();
        if (keepBoth == false) _rescan();
        return;
      }
    }

    setState(() => _saving = true);
    // 'verified' traces whether this exact order id was independently
    // confirmed (barcode + label-text OCR agreed) before saving. Whoever
    // debugs a future PK<->RT mismatch does not have to guess.
    unawaited(ActivityLogService.log(
      event: 'barcode_saved',
      mode: widget.mode,
      orderId: orderId,
      awb: awb.isEmpty ? null : awb,
      extra: {
        'verified': '${orderId == _verifiedOrderId}',
        'auto_source': autoSource ?? 'manual',
        if (awbNamesOrder) 'id_source': 'awb' else if (_orderIdFrom == _From.packing) 'id_source': 'packing',
      },
    ));
    final remarks = _remarksText;
    await _releaseHardware();
    if (!mounted) return;
    Navigator.pop(context, {
      'orderId': orderId,
      'awb': awb.isEmpty ? null : awb,
      if (awbNamesOrder) 'idSource': 'awb',
      if (remarks != null) 'remarks': remarks,
    });
  }

  /// Flags a likely misprinted RT Order ID (1-3 digits off a known PK record).
  /// Not dismissible by a tap beside it, so it cannot be brushed away.
  Future<_MismatchResolution?> _askWhichOrderId(String id, String packed) {
    return showRfDialog<_MismatchResolution>(
      context,
      dismissible: false,
      icon: Icons.compare_arrows_rounded,
      iconColor: RfColors.amber,
      title: 'Which Order ID is right?',
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Almost the same as an order you packed. Return labels are sometimes misprinted.'),
            const SizedBox(height: RfSpace.lg),
            Text(_orderIdFrom == _From.typed ? 'You entered' : 'Read from label', style: RfType.caption),
            const SizedBox(height: RfSpace.xs),
            _DiffId(id, other: packed),
            const SizedBox(height: RfSpace.md),
            const Text('Packed order', style: RfType.caption),
            const SizedBox(height: RfSpace.xs),
            _DiffId(packed, other: id),
          ],
        ),
      ),
      actions: (ctx) => [
        Row(children: [
          Expanded(
            child: RfButton.secondary(
              label: 'Rescan',
              fullWidth: true,
              onPressed: () => Navigator.pop(ctx, _MismatchResolution.rescan),
            ),
          ),
          const SizedBox(width: RfSpace.sm),
          Expanded(
            child: RfButton.secondary(
              label: _orderIdFrom == _From.typed ? 'Keep mine' : 'Use label',
              fullWidth: true,
              onPressed: () => Navigator.pop(ctx, _MismatchResolution.keep),
            ),
          ),
        ]),
        RfButton.primary(
          label: 'Use packed order',
          fullWidth: true,
          onPressed: () => Navigator.pop(ctx, _MismatchResolution.useSuggested),
        ),
      ],
    );
  }

  /// True = keep both, false = scan again, null = neither.
  Future<bool?> _askKeepBoth(String id) {
    final at = _savedAt[FileNamingService.orderFolderName(id, widget.mode)] ?? _savedAt[id];
    final when = at == null ? '' : ' (${DateFormat('d MMM, HH:mm').format(at)})';
    return showRfDialog<bool>(
      context,
      icon: Icons.warning_amber_rounded,
      iconColor: RfColors.amber,
      title: 'Already saved',
      message: '$id is already saved as ${widget.mode == CaptureMode.pk ? 'packed' : 'a return'}$when.\n\n'
          'If you keep both, the earlier one stays in the same order.',
      actions: (ctx) => [
        RfButton.secondary(label: 'Rescan', onPressed: () => Navigator.pop(ctx, false)),
        RfButton.primary(label: 'Keep both', onPressed: () => Navigator.pop(ctx, true)),
      ],
    );
  }

  Future<void> _onCancel() async {
    if (_closing) return;
    _beginClosing();
    if (_remarksText != null || _orderIdFrom == _From.typed || _awbFrom == _From.typed) {
      final discard = await showRfConfirm(
        context,
        title: 'Close without saving?',
        message: 'What you entered here will be lost.',
        confirmLabel: 'Discard',
        cancelLabel: 'Keep editing',
        danger: true,
      );
      if (!mounted) return;
      if (!discard) {
        _stay();
        return;
      }
    }
    await _releaseHardware();
    if (mounted) Navigator.pop(context);
  }

  /// Awaits the release of everything holding the camera, BEFORE this route
  /// hands its result back. The camera plugin's native side is one shared
  /// object: dispose() tears down whichever controller is CURRENT, not the one
  /// it was called on. A dispose left to State.dispose() runs ~300ms after the
  /// route pops — by then the capture screen can already be initialising its
  /// next controller (a QC-OK save has no photos to slow it down), and the
  /// late dispose tears THAT preview down: blank screen, yet recording still
  /// starts. Releasing here means nothing of ours is left to run late.
  Future<void> _releaseHardware() async {
    _hardwareReleased = true;
    final opening = _opening;
    if (opening != null) await _settle(opening);
    await _closeReader();
    await _settle(_photoReader.dispose());
  }

  // ─── Layout ───────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // Up here: inside a Scaffold the keyboard is already taken off.
    final typing = _typing;
    return PopScope(
      // Every way out — the X, the system back gesture, a save — goes through
      // _releaseHardware first, so the popup never pops with a camera still
      // to be torn down behind its back.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_onCancel());
      },
      child: RfGlassScaffold(
        appBar: RfGlassAppBar(
          leading: RfIconButton(icon: Icons.close_rounded, tooltip: 'Close', onPressed: _onCancel),
          titleWidget: Row(children: [
            const Flexible(
              child: Text(
                'Save order',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: RfSpace.sm),
            if (widget.mode == CaptureMode.pk) const RfTag.pk() else const RfTag.rt(),
          ]),
          actions: [
            RfIconButton(
              icon: _lightOn ? Icons.flashlight_on_rounded : Icons.flashlight_off_rounded,
              tooltip: _lightOn ? 'Light off' : 'Light on',
              color: _lightOn ? RfColors.ink : null,
              bgColor: _lightOn ? RfColors.textPrimary : null,
              onPressed: _canLight ? _toggleLight : null,
            ),
            RfIconButton(
              icon: Icons.refresh_rounded,
              tooltip: 'Clear and scan again',
              onPressed: _scanning || (_orderIdEmpty && _awbText.isEmpty && !_wasCleared) ? null : _onRescanTap,
            ),
            const SizedBox(width: RfSpace.sm),
          ],
        ),
        body: SafeArea(
          top: false,
          child: AbsorbPointer(
            absorbing: _closing,
            child: Column(children: [
              if (!typing) ..._cameraPart(),
              Padding(
                padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.sm, RfSpace.page, 0),
                child: _buildStatus(typing),
              ),
              // Keyed: it keeps the keyboard when the camera part above it goes.
              Expanded(key: const ValueKey('label_form'), flex: 9, child: _buildForm()),
              _buildSaveBar(),
            ]),
          ),
        ),
      ),
    );
  }

  /// Preview, reader switch and, for TEXT, zoom and Scan.
  ///
  /// The preview's shape follows the reader (Sir, 2026-11-06): BARCODE is a
  /// very short, full-width strip, so only one 1D barcode fits in it at a
  /// time; TEXT is 3:4 portrait, enough of the label for the printed lines.
  List<Widget> _cameraPart() {
    const side = EdgeInsets.fromLTRB(RfSpace.page, RfSpace.sm, RfSpace.page, 0);
    return [
      if (_barcodeMode)
        Padding(
          padding: side,
          child: SizedBox(
            width: double.infinity,
            height: math.min(MediaQuery.sizeOf(context).width * 0.4, 200),
            child: _buildPreview(),
          ),
        )
      else
        Expanded(
          flex: 11,
          child: Padding(
            padding: side,
            child: Center(child: AspectRatio(aspectRatio: 3 / 4, child: _buildPreview())),
          ),
        ),
      Padding(
        padding: side,
        child: Row(children: [
          Expanded(
            child: RfSegments<bool>(
              options: const [
                (value: true, label: 'Barcode', icon: Icons.view_week_rounded),
                (value: false, label: 'Text', icon: Icons.text_fields_rounded),
              ],
              selected: _barcodeMode,
              onChanged: _switchReader,
            ),
          ),
          if (_barcodeMode) ...[
            const SizedBox(width: RfSpace.sm),
            RfChip(
              label: 'Zoom',
              icon: Icons.zoom_in_rounded,
              active: _closeUp,
              onPressed: (_scanner?.value.isRunning ?? false) ? _toggleCloseUp : null,
            ),
          ],
        ]),
      ),
      if (!_barcodeMode)
        Padding(
          padding: side,
          child: Row(children: [
            for (final (i, label) in const ['1×', '2×', '3×'].indexed)
              Padding(
                padding: const EdgeInsets.only(right: RfSpace.xs),
                child: RfChip(label: label, active: _zoomIndex == i, onPressed: () => _setZoom(i)),
              ),
            const SizedBox(width: RfSpace.xs),
            Expanded(
              child: RfButton.strong(
                label: 'Scan',
                icon: Icons.center_focus_strong_rounded,
                fullWidth: true,
                busy: _scanning,
                onPressed: _opening == null ? _scan : null,
              ),
            ),
          ]),
        ),
    ];
  }

  Widget _buildPreview() {
    final scanner = _scanner;
    final cam = _cam;
    final frame = _conflict != null || _seenOther != null || _alreadySaved
        ? RfColors.amber
        : _canSave
            ? RfColors.successLight
            : RfColors.textPrimary;
    return ClipRRect(
      borderRadius: BorderRadius.circular(RfRadius.card),
      child: ColoredBox(
        color: Colors.black,
        child: _hardwareReleased
            ? null
            : _cameraFailed
                ? _buildCameraFailed()
                : scanner != null
                    ? _buildBarcodeReader(scanner, frame)
                    : cam != null
                        ? _buildLabelBox(cam, frame)
                        : const Center(
                            child: SizedBox.square(
                              dimension: 28,
                              child: CircularProgressIndicator(strokeWidth: 2.5, color: RfColors.textMuted),
                            ),
                          ),
      ),
    );
  }

  /// The live reader. The scan window is a real crop, not decoration: the
  /// plugin discards every barcode whose bounding box falls outside it, so
  /// the numbers printed above and below the barcode band — tracking and
  /// reference codes, the ones OCR used to mistake for an Order ID — can not
  /// reach the fields at all. It is wide and short because a label's barcodes
  /// are horizontal; detections still accumulate, so a sweep across the label
  /// catches Order ID and AWB one at a time.
  Widget _buildBarcodeReader(MobileScannerController scanner, Color frame) {
    return LayoutBuilder(builder: (context, box) {
      final w = box.maxWidth;
      final h = box.maxHeight;
      final window = Rect.fromLTWH(w * 0.04, h * 0.12, w * 0.92, h * 0.76);
      return Stack(fit: StackFit.expand, children: [
        MobileScanner(
          key: ObjectKey(scanner),
          controller: scanner,
          scanWindow: window,
          onDetect: _onBarcodesDetected,
        ),
        IgnorePointer(child: CustomPaint(painter: _ScanWindowPainter(window: window, color: frame))),
      ]);
    });
  }

  Widget _buildLabelBox(CameraController cam, Color frame) {
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(RfRadius.card),
        border: Border.all(color: frame, width: 2),
      ),
      child: FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: cam.value.previewSize?.height ?? 1,
          height: cam.value.previewSize?.width ?? 1,
          child: CameraPreview(cam),
        ),
      ),
    );
  }

  Widget _buildCameraFailed() {
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('Camera not available', style: RfType.label),
        const SizedBox(height: RfSpace.xs),
        RfButton.secondary(label: 'Retry', icon: Icons.refresh_rounded, onPressed: _retryCamera),
      ]),
    );
  }

  /// The one line that says where things stand: what is still missing, why
  /// Save is off, or why the popup did not save by itself.
  ({RfTone tone, String text}) _status(bool typing) {
    if (_saving) return (tone: RfTone.info, text: 'Saving…');
    if (_scanning) return (tone: RfTone.info, text: 'Reading the label…');
    if (_conflict != null) {
      return (
        tone: RfTone.warning,
        text: _orderIdFrom == _From.typed
            ? 'The label shows another Order ID. Which one is right?'
            : 'Two different Order IDs found. Which one is right?',
      );
    }
    if (_seenOther != null && _orderIdOk) {
      return (tone: RfTone.warning, text: 'Another Order ID is on the label. Hold the strip over it again.');
    }
    if (_alreadySaved) return (tone: RfTone.warning, text: 'This order is already saved.');
    if (_canSave) return _statusReady(typing);
    return _statusMissing(typing);
  }

  ({RfTone tone, String text}) _statusReady(bool typing) {
    final owner = _awbOwner;
    if (owner != null) return (tone: RfTone.warning, text: 'This AWB is already saved with $owner.');
    if (_awbNeedsReview) return (tone: RfTone.warning, text: 'Check the AWB with the label, then tap Save.');
    final blocker = _autoSaveBlocker(graceOver: true);
    if (_secondIdTimer != null && (blocker == null || blocker == 'orders_loading')) {
      return (tone: RfTone.success, text: _orderIdOk ? 'Order ID found. Saving…' : 'AWB found. Saving…');
    }
    if (_heldAutoSave != null && blocker == 'orders_loading') {
      return (tone: RfTone.info, text: 'Checking the saved orders…');
    }
    if (_awbText.isEmpty && !typing) {
      return _barcodeMode && _cameraRuns
          ? (tone: RfTone.success, text: 'Order ID found. Looking for the AWB…')
          : (tone: RfTone.success, text: 'Order ID found. Add the AWB, or tap Save.');
    }
    if (_awbIsId && !typing) return (tone: RfTone.success, text: 'AWB found. Tap Save, or add the Order ID.');
    return (tone: RfTone.success, text: 'Ready. Tap Save.');
  }

  ({RfTone tone, String text}) _statusMissing(bool typing) {
    if (!_orderIdEmpty && !_orderIdOk) {
      final digits = OrderIdFormat.digitCount(_orderIdController.text);
      return digits.has < digits.full
          ? (tone: RfTone.info, text: 'Order ID: ${digits.has} of ${digits.full} digits.')
          : (tone: RfTone.warning, text: 'Check the Order ID.');
    }
    if (!_awbOk) {
      return RegExp(r'^\d+$').hasMatch(_awbText)
          ? (tone: RfTone.info, text: 'AWB: ${_awbText.length} digits, at least 12 needed.')
          : (tone: RfTone.warning, text: 'Check the AWB.');
    }
    if (typing) {
      return (tone: RfTone.info, text: _rtEither ? 'Enter the Order ID or the AWB.' : 'Enter the Order ID.');
    }
    if (_cameraFailed) return (tone: RfTone.warning, text: 'Tap Retry, or enter the numbers below.');
    if (!_cameraRuns) return (tone: RfTone.info, text: 'Starting the camera…');
    if (_awbText.isNotEmpty) {
      return (
        tone: RfTone.info,
        text: _barcodeMode ? 'AWB found. Looking for the Order ID…' : 'AWB found. Add the Order ID, or scan again.',
      );
    }
    return (
      tone: RfTone.info,
      text: _note ??
          (!_barcodeMode
              ? 'Fit the label in the box, then tap Scan.'
              : _wasCleared
                  ? 'Cleared. To scan it again, tap the round arrow at the top.'
                  : _rtEither
                  ? 'Hold the strip over the Order ID or AWB barcode.'
                  : 'Hold the strip over the Order ID barcode, then the AWB.'),
    );
  }

  bool get _wasCleared => _removedIds.isNotEmpty || _removedAwbs.isNotEmpty;

  bool get _cameraRuns => _cam != null || (_scanner?.value.isRunning ?? false);

  Widget _buildStatus(bool typing) {
    final (:tone, :text) = _status(typing);
    final (icon, color, fill) = switch (tone) {
      RfTone.info => (Icons.info_outline_rounded, RfColors.textSecondary, RfColors.card),
      RfTone.success => (Icons.check_circle_rounded, RfColors.successLight, RfColors.successBg),
      RfTone.warning || RfTone.error => (Icons.warning_amber_rounded, RfColors.amber, RfColors.warningBg),
    };
    final conflict = _conflict;
    return Column(children: [
      Semantics(
        container: true,
        liveRegion: true,
        child: AnimatedContainer(
          duration: RfDuration.fade,
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: RfSpace.md, vertical: RfSpace.sm),
          decoration: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(RfRadius.card)),
          child: Row(children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: RfSpace.sm),
            Expanded(child: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: RfType.body)),
          ]),
        ),
      ),
      if (conflict != null && !typing) ...[
        const SizedBox(height: RfSpace.sm),
        RfButton.strong(
          label: 'Use $conflict',
          fullWidth: true,
          onPressed: () => _resolveConflict(useOther: true),
        ),
        const SizedBox(height: RfSpace.sm),
        RfButton.secondary(
          label: 'Keep ${_orderIdController.text.trim()}',
          fullWidth: true,
          onPressed: () => _resolveConflict(useOther: false),
        ),
      ],
    ]);
  }

  Widget _buildForm() {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.md, RfSpace.page, RfSpace.md),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _buildOrderIdField(),
        const SizedBox(height: RfSpace.md),
        _buildAwbField(),
        // Remarks sit right under the AWB / Order ID fields (Sir,
        // 2026-12-10): reason + sub-reason are not always enough to
        // say how the shipment really differs.
        if (widget.mode == CaptureMode.rt) ...[
          const SizedBox(height: RfSpace.md),
          _buildRemarksField(),
        ],
      ]),
    );
  }

  Widget _buildSaveBar() {
    return DecoratedBox(
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: RfColors.hairline))),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.md, RfSpace.page, RfSpace.md),
        child: RfButton.primary(
          label: 'Save',
          icon: Icons.check_rounded,
          size: RfButtonSize.large,
          fullWidth: true,
          busy: _saving,
          onPressed: _canSave && !_scanning ? _onSave : null,
        ),
      ),
    );
  }

  String? _sourceOf(_From from) => switch (from) {
        _From.barcode => 'from barcode',
        _From.text => 'from label text',
        _From.packing => 'from packing record',
        _From.typed || _From.none => null,
      };

  Widget _buildOrderIdField() {
    final id = _orderIdText;
    String? error;
    if (_orderIdTooLong) {
      final digits = OrderIdFormat.digitCount(_orderIdController.text);
      error = 'Too many digits: ${digits.has} instead of ${digits.full}';
    } else if (id.length == 14 && id.startsWith('RF-') && !isWebsiteOrderId(id)) {
      error = 'Not a real date. Website orders are RF-YYMMDD-NNNN';
    } else if (isOrderIdShape(id) && !isValidOrderId(id)) {
      error = 'No Order ID starts with ${id.substring(0, 3)}';
    }
    return _buildField(
      label: _rtEither ? 'Order ID (or AWB)' : 'Order ID',
      note: _sourceOf(_orderIdFrom),
      controller: _orderIdController,
      focusNode: _orderIdFocus,
      hint: '407-1234567-1234567',
      errorText: error,
      suffix: _orderIdEmpty
          ? _buildWebsiteChip()
          : !_orderIdOk
              ? null
              : _conflict != null || _seenOther != null || _alreadySaved
                  ? _attention
                  : _tick,
    );
  }

  /// Starts a website order: the letters are the slow part of typing one.
  Widget _buildWebsiteChip() {
    void start() {
      _orderIdController.value = const TextEditingValue(
        text: 'RF-',
        selection: TextSelection.collapsed(offset: 3),
      );
      _orderIdFocus.requestFocus();
    }

    return Padding(
      padding: const EdgeInsets.only(right: RfSpace.xs),
      child: Semantics(
        label: 'Website order, start with RF-',
        excludeSemantics: true,
        button: true,
        onTap: start,
        child: RfChip(label: 'RF-', active: false, onPressed: start),
      ),
    );
  }

  /// Tracking field. RT: a typed AWB needs 12+ digits or an exact lettered
  /// courier format (India Post / DTDC / Shadowfax / Ekart / Xpressbees).
  /// PK: free, optional.
  Widget _buildAwbField() {
    final awb = _awbText;
    final rt = widget.mode == CaptureMode.rt;
    String? error;
    String? helper;
    if (!_awbOk && !(_awbFocus.hasFocus && awb.length < 12)) {
      error = RegExp(r'^\d+$').hasMatch(awb)
          ? 'At least 12 digits needed (${awb.length} now)'
          : '12 or more digits, or an India Post, DTDC, Shadowfax, Ekart or Xpressbees number';
    } else if (_awbNeedsReview) {
      helper = 'Not a sure read. Check it with the label';
    }
    final note = [
      returnLetteredCourierFor(awb) ?? _courierOnLabel,
      _sourceOf(_awbFrom),
    ].whereType<String>().join(' · ');
    return _buildField(
      label: _rtEither ? 'AWB (or Order ID)' : 'AWB (optional)',
      note: note.isEmpty ? null : note,
      controller: _awbController,
      focusNode: _awbFocus,
      hint: rt ? '12 or more digits' : 'Tracking number',
      errorText: error,
      helperText: helper,
      // A blank field is allowed, but not a "valid AWB" - no tick for it.
      suffix: awb.isEmpty || !_awbOk
          ? null
          : _awbNeedsReview || _awbOwner != null || (_awbIsId && _alreadySaved)
              ? _attention
              : rt
                  ? _tick
                  : null,
    );
  }

  static const _tick = Icon(Icons.check_circle_rounded, color: RfColors.successLight, size: 20);
  static const _attention = Icon(Icons.warning_amber_rounded, color: RfColors.amber, size: 20);

  /// Free-text remarks (RT): what is actually different in the shipment or
  /// product. Normal sentence-case Gboard with the voice mic; two lines tall,
  /// optional, never blocks Save.
  Widget _buildRemarksField() {
    return _buildField(
      fieldKey: const ValueKey('remarks_field'),
      label: 'Remarks (optional)',
      controller: _remarksController,
      focusNode: _remarksFocus,
      hint: 'What is different? Other model, cracked back, empty box…',
      isNumber: false,
    );
  }

  Widget _buildField({
    required String label,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String hint,
    String? note,
    String? errorText,
    String? helperText,
    Widget? suffix,
    Key? fieldKey,
    bool isNumber = true,
  }) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      // A tap on the name opens the field, too.
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: focusNode.requestFocus,
        child: Padding(
          padding: const EdgeInsets.only(bottom: RfSpace.xs),
          child: Row(children: [
            Text(label, style: RfType.section),
            const SizedBox(width: RfSpace.sm),
            Expanded(
              child: Text(
                note ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: RfType.caption.copyWith(color: RfColors.textMuted),
              ),
            ),
          ]),
        ),
      ),
      TextField(
        key: fieldKey,
        controller: controller,
        focusNode: focusNode,
        style: isNumber ? RfType.body.copyWith(fontFamily: 'monospace', letterSpacing: 0.5) : RfType.body,
        minLines: isNumber ? 1 : 2,
        maxLines: isNumber ? 1 : 3,
        maxLength: isNumber ? null : 300,
        // Room for the label above and the error below when the keyboard opens.
        scrollPadding: const EdgeInsets.symmetric(vertical: 48),
        decoration: InputDecoration(
          hintText: hint,
          hintMaxLines: 2,
          errorText: errorText,
          helperText: helperText,
          helperMaxLines: 2,
          helperStyle: RfType.caption.copyWith(color: RfColors.amber),
          // The count matters only when the end is near.
          counterText: isNumber || controller.text.length < 250 ? '' : null,
          suffixIcon: suffix,
          suffixIconConstraints: const BoxConstraints(minWidth: 44, minHeight: 48),
        ),
        // Full Gboard on all of them (suggestion strip + voice mic). The ids
        // are kept as typed or dictated while the field is in use;
        // OrderIdFormat / AwbFormat give every reader the strict shape.
        // Autocorrect would "fix" a tracking number into a word.
        autocorrect: !isNumber,
        textCapitalization: isNumber ? TextCapitalization.characters : TextCapitalization.sentences,
        textInputAction: isNumber ? TextInputAction.done : TextInputAction.newline,
      ),
    ]);
  }
}

/// An id with the digits that differ from [other] marked, so 17 digits need
/// not be compared by eye.
class _DiffId extends StatelessWidget {
  final String id;
  final String other;
  const _DiffId(this.id, {required this.other});

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(children: [
        for (var i = 0; i < id.length; i++)
          TextSpan(
            text: id[i],
            style: i < other.length && other[i] == id[i]
                ? null
                : const TextStyle(color: RfColors.ink, backgroundColor: RfColors.amber, fontWeight: FontWeight.w700),
          ),
      ]),
      semanticsLabel: id,
      style: RfType.mono.copyWith(fontSize: 14),
    );
  }
}

/// Dims everything outside the scan window so it is obvious what the reader
/// is actually allowed to see. Purely cosmetic — the real filtering happens
/// natively inside mobile_scanner; this just makes the crop visible.
class _ScanWindowPainter extends CustomPainter {
  final Rect window;
  final Color color;
  const _ScanWindowPainter({required this.window, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(window, const Radius.circular(RfRadius.chip));
    final scrim = Path.combine(
      PathOperation.difference,
      Path()..addRect(Offset.zero & size),
      Path()..addRRect(rrect),
    );
    canvas.drawPath(scrim, Paint()..color = Colors.black.withAlpha(150));
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_ScanWindowPainter old) =>
      old.window != window || old.color != color;
}
