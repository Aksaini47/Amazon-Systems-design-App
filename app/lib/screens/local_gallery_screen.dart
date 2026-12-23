import 'dart:async';

import 'package:flutter/material.dart';

import '../models/capture_session.dart';
import '../services/local_storage_service.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';
import 'gallery/draft_detail_screen.dart';
import 'gallery/gallery_items.dart';
import 'gallery/gallery_widgets.dart';
import 'gallery/order_detail_screen.dart';

enum _Filter {
  all('All'),
  pk('PK'),
  rt('RT'),
  claims('Claims');

  final String label;
  const _Filter(this.label);

  bool allows(SavedOrder order) => switch (this) {
        all => true,
        pk => order.mode == CaptureMode.pk,
        rt => order.mode == CaptureMode.rt,
        claims => order.isClaim,
      };
}

/// The videos and photos saved on this phone. Two tabs: Orders (finished) and
/// Drafts (recordings not filed under an order yet, and videos recovered after
/// a crash).
class LocalGalleryScreen extends StatefulWidget {
  /// Opens on the Drafts tab (Home's "N drafts to finish").
  final bool startOnDrafts;

  const LocalGalleryScreen({super.key, this.startOnDrafts = false});

  @override
  State<LocalGalleryScreen> createState() => _LocalGalleryScreenState();
}

class _LocalGalleryScreenState extends State<LocalGalleryScreen> with SingleTickerProviderStateMixin {
  final _storage = LocalStorageService();
  late final TabController _tabs;
  final _search = TextEditingController();
  _Filter _filter = _Filter.all;

  /// Null until they were read once.
  List<SavedOrder>? _orders;
  List<DraftSession>? _drafts;
  bool _ordersFailed = false;
  bool _draftsFailed = false;

  /// Reading the storage; what is on screen stays there meanwhile.
  bool _loading = false;

  /// Number of the latest reload: an older one that ends later is ignored.
  int _run = 0;

  bool _selecting = false;
  bool _deleting = false;

  /// What is ticked, per tab. Only what is also on screen counts: nothing that
  /// a search hides is ever deleted.
  final _pickedOrderKeys = <String>{};
  final _pickedDraftIds = <String>{};

  bool get _onDrafts => _tabs.index == 1;

  List<SavedOrder> get _shownOrders => [
        for (final o in _orders ?? const <SavedOrder>[])
          if (_filter.allows(o) && o.matches(_search.text)) o,
      ];

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this, initialIndex: widget.startOnDrafts ? 1 : 0)
      ..addListener(() => setState(() {}));
    unawaited(_reload());
  }

  @override
  void dispose() {
    _tabs.dispose();
    _search.dispose();
    super.dispose();
  }

  // ── Loading ─────────────────────────────────────────────────────────────

  Future<void> _reload() async {
    final run = ++_run;
    setState(() => _loading = true);
    await Future.wait([_loadOrders(run), _loadDrafts(run)]);
    if (!mounted || run != _run) return;
    setState(() => _loading = false);
    // With nothing on screen the tab itself says so.
    if ((_ordersFailed && _orders != null) || (_draftsFailed && _drafts != null)) {
      showRfSnack(
        context,
        'Could not read the storage. This list may be out of date.',
        tone: RfTone.error,
        actionLabel: 'Retry',
        onAction: () {
          if (mounted) unawaited(_reload());
        },
      );
    }
  }

  Future<void> _loadOrders(int run) async {
    List<SavedOrder>? orders;
    try {
      orders = [for (final map in await _storage.listOrders()) SavedOrder.fromMap(map)]
        ..sort((a, b) => b.takenAt.compareTo(a.takenAt));
      // A folder that cannot be reached looks empty: "No saved orders" would
      // send the operator looking for lost evidence.
      if (orders.isEmpty && !await _storage.canWrite()) orders = null;
    } catch (e) {
      debugPrint('orders not read: $e');
      orders = null;
    }
    if (!mounted || run != _run) return;
    setState(() {
      _ordersFailed = orders == null;
      _orders = orders ?? _orders;
    });
  }

  Future<void> _loadDrafts(int run) async {
    List<DraftSession>? drafts;
    try {
      drafts = await DraftSession.list(_storage);
    } catch (e) {
      debugPrint('drafts not read: $e');
    }
    if (!mounted || run != _run) return;
    setState(() {
      _draftsFailed = drafts == null;
      _drafts = drafts ?? _drafts;
    });
  }

  // ── Opening ─────────────────────────────────────────────────────────────

  Future<void> _openOrder(SavedOrder order) async {
    final deleted = await _push(OrderDetailScreen(order: order));
    if (!mounted) return;
    if (deleted) setState(() => _orders?.remove(order));
    unawaited(_reload());
  }

  Future<void> _openDraft(DraftSession draft) async {
    final gone = await _push(DraftDetailScreen(session: draft));
    if (!mounted) return;
    if (gone) setState(() => _drafts?.remove(draft));
    unawaited(_reload());
  }

  Future<bool> _push(Widget screen) async {
    // Or the keyboard comes back up on return.
    FocusManager.instance.primaryFocus?.unfocus();
    return await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => screen)) ?? false;
  }

  // ── Selecting ───────────────────────────────────────────────────────────

  Set<String> get _picked => _onDrafts ? _pickedDraftIds : _pickedOrderKeys;

  /// Keys of what the open tab shows.
  List<String> get _shownKeys => _onDrafts
      ? [for (final d in _drafts ?? const <DraftSession>[]) d.id]
      : [for (final o in _shownOrders) o.key];

  void _toggle(String key) {
    if (!_selecting) FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _selecting = true;
      if (!_picked.remove(key)) _picked.add(key);
    });
  }

  void _stopSelecting() => setState(() {
        _selecting = false;
        _pickedOrderKeys.clear();
        _pickedDraftIds.clear();
      });

  Future<void> _deletePicked() async {
    final onDrafts = _onDrafts;
    final orders = [
      if (!onDrafts)
        for (final o in _shownOrders)
          if (_pickedOrderKeys.contains(o.key)) o,
    ];
    final drafts = [
      if (onDrafts)
        for (final d in _drafts ?? const <DraftSession>[])
          if (_pickedDraftIds.contains(d.id)) d,
    ];
    final n = orders.length + drafts.length;
    if (n == 0 || _deleting) return;

    final bytes = [...orders.map((o) => o.sizeBytes), ...drafts.map((d) => d.sizeBytes)].fold(0, (a, b) => a + b);
    final claims = orders.where((o) => o.isClaim).length;
    final withEarlier = orders.where((o) => o.earlierSaves > 0).length;
    final what = onDrafts ? 'draft' : 'order';
    final videos = orders.where((o) => o.videoPath != null).length + drafts.where((d) => d.videoPath != null).length;
    final photos = [...orders.map((o) => o.photos.length), ...drafts.map((d) => d.photos.length)].fold(0, (a, b) => a + b);
    final files = [
      if (videos > 0) countOf(videos, 'video'),
      if (photos > 0) countOf(photos, 'photo'),
    ].join(' and ');
    final claimNote = switch (claims) {
      0 => null,
      _ when n == 1 => 'It is claim evidence.',
      _ when claims == n => 'All of them are claim evidence.',
      1 => '1 of them is claim evidence.',
      _ => '$claims of them are claim evidence.',
    };
    final ok = await showRfConfirm(
      context,
      title: 'Delete ${countOf(n, what)}?',
      message: [
        '${files.isEmpty ? 'Everything in ${n == 1 ? 'it' : 'them'}' : files} (${sizeLabel(bytes)}) will be deleted for good.',
        if (claimNote != null) claimNote,
        if (withEarlier > 0) n == 1 ? 'Its earlier saves go with it.' : 'Earlier saves of the same orders go with them.',
      ].join('\n\n'),
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok || !mounted) return;

    setState(() => _deleting = true);
    var left = 0;
    for (final o in orders) {
      if (!await _storage.deleteOrder(o.key)) left++;
    }
    for (final d in drafts) {
      if (await d.delete(_storage) > 0) left++;
    }
    if (!mounted) return;
    await _reload();
    if (!mounted) return;
    setState(() => _deleting = false);
    if (left == 0) {
      _stopSelecting();
      showRfSnack(context, '${countOf(n, what)} deleted', tone: RfTone.success);
    } else {
      // What is left stays ticked, for another try.
      showRfSnack(
        context,
        '${n - left} deleted, ${countOf(left, what)} could not be deleted. Check the storage.',
        tone: RfTone.error,
      );
    }
  }

  Future<void> _deleteDraft(DraftSession draft) async {
    final ok = await showRfConfirm(
      context,
      title: 'Delete this draft?',
      message: '${draft.mode == null ? 'Recovered video' : modeName(draft.mode)}, ${whenLabel(draft.takenAt)}\n'
          'Everything in it (${draft.contents}) will be deleted for good.',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok || !mounted) return;
    final left = await draft.delete(_storage);
    if (!mounted) return;
    if (left == 0) {
      setState(() => _drafts?.remove(draft));
      showRfSnack(context, 'Draft deleted', tone: RfTone.success);
    } else {
      showRfSnack(context, '${countOf(left, 'file')} could not be deleted.', tone: RfTone.error);
    }
    unawaited(_reload());
  }

  // ── Build ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_selecting && !_deleting,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_deleting) {
          showRfSnack(context, 'One moment, still deleting');
        } else {
          _stopSelecting();
        }
      },
      child: RfGlassScaffold(
        appBar: _selecting ? _selectionBar() : _normalBar(),
        body: Column(children: [
          BusyLine(_loading || _deleting),
          Expanded(
            child: AbsorbPointer(
              absorbing: _deleting,
              child: TabBarView(controller: _tabs, children: [_ordersTab(), _draftsTab()]),
            ),
          ),
        ]),
      ),
    );
  }

  PreferredSizeWidget _tabBar() => TabBar(
        controller: _tabs,
        indicatorColor: RfColors.action,
        labelColor: RfColors.textPrimary,
        unselectedLabelColor: RfColors.textSecondary,
        tabs: [
          Tab(text: _orders == null ? 'Orders' : 'Orders (${_orders!.length})'),
          Tab(text: _drafts == null ? 'Drafts' : 'Drafts (${_drafts!.length})'),
        ],
      );

  PreferredSizeWidget _normalBar() => RfGlassAppBar(
        title: 'Gallery',
        bottom: _tabBar(),
        actions: [
          RfIconButton(
            icon: Icons.checklist_rounded,
            tooltip: 'Select',
            onPressed: _shownKeys.isEmpty ? null : () => setState(() => _selecting = true),
          ),
          RfIconButton(icon: Icons.refresh_rounded, tooltip: 'Refresh', onPressed: _loading ? null : _reload),
          const SizedBox(width: RfSpace.sm),
        ],
      );

  PreferredSizeWidget _selectionBar() {
    final shown = _shownKeys;
    final n = shown.where(_picked.contains).length;
    final all = n == shown.length && n > 0;
    return RfGlassAppBar(
      leading: RfIconButton(
        icon: Icons.close_rounded,
        tooltip: 'Stop selecting',
        onPressed: _deleting ? null : _stopSelecting,
      ),
      titleWidget: FittedBox(fit: BoxFit.scaleDown, child: Text('$n selected')),
      bottom: _tabBar(),
      actions: [
        RfButton.secondary(
          label: all ? 'Select none' : 'Select all',
          size: RfButtonSize.small,
          onPressed: shown.isEmpty || _deleting
              ? null
              : () => setState(() => all ? _picked.removeAll(shown) : _picked.addAll(shown)),
        ),
        RfIconButton(
          icon: Icons.delete_outline_rounded,
          color: RfColors.errorText,
          tooltip: 'Delete selected',
          onPressed: n == 0 || _deleting ? null : _deletePicked,
        ),
        const SizedBox(width: RfSpace.sm),
      ],
    );
  }

  Widget _ordersTab() {
    final orders = _orders;
    if (orders == null) return _notRead(failed: _ordersFailed);
    if (orders.isEmpty) {
      return const RfEmptyState(
        icon: Icons.inventory_2_outlined,
        title: 'No saved orders',
        message: 'Each packing and return you save shows up here.',
      );
    }
    final shown = _shownOrders;
    final query = _search.text.trim();
    final narrowed = query.isNotEmpty || _filter != _Filter.all;
    final list = shown.isEmpty
        ? RfEmptyState(
            icon: Icons.search_off_rounded,
            title: 'No order found',
            message: query.isEmpty
                ? 'None of the saved orders is under "${_filter.label}".'
                : 'Nothing has "$query" in its Order ID or AWB'
                    '${_filter == _Filter.all ? '' : ' under "${_filter.label}"'}.',
            actionLabel: 'Clear',
            onAction: _clearSearch,
          )
        : _dayList(
            // Its own place in the list for each search, and the same one after
            // a reload or a look at the other tab.
            key: PageStorageKey('orders ${_filter.name} $query'),
            note: narrowed ? '${shown.length} of ${countOf(orders.length, 'order')}' : null,
            items: shown,
            takenAt: (o) => o.takenAt,
            card: (o) => savedOrderCard(
              o,
              selected: _selecting ? _pickedOrderKeys.contains(o.key) : null,
              onTap: () => _selecting ? _toggle(o.key) : _openOrder(o),
              onLongPress: () => _toggle(o.key),
            ),
          );
    return LayoutBuilder(
      builder: (_, box) => Column(children: [
        // A small phone with the keyboard up needs the room for the results.
        _searchBar(filters: box.maxHeight > 320 || _filter != _Filter.all),
        Expanded(child: list),
      ]),
    );
  }

  void _clearSearch() => setState(() {
        _search.clear();
        _filter = _Filter.all;
      });

  Widget _searchBar({required bool filters}) => Padding(
        padding: const EdgeInsets.fromLTRB(RfSpace.page, RfSpace.md, RfSpace.page, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('gallery_search'),
              controller: _search,
              autocorrect: false,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Order ID or AWB',
                isDense: true,
                prefixIcon: const Icon(Icons.search_rounded, size: 20, color: RfColors.textSecondary),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded, size: 20, color: RfColors.textSecondary),
                        tooltip: 'Clear the search',
                        onPressed: () => setState(_search.clear),
                      ),
              ),
            ),
            if (filters)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final f in _Filter.values) ...[
                    RfChip(label: f.label, active: _filter == f, onPressed: () => setState(() => _filter = f)),
                    const SizedBox(width: RfSpace.sm),
                  ],
                ]),
              ),
          ],
        ),
      );

  Widget _draftsTab() {
    final drafts = _drafts;
    if (drafts == null) return _notRead(failed: _draftsFailed);
    if (drafts.isEmpty) {
      return const RfEmptyState(
        icon: Icons.inbox_outlined,
        title: 'No drafts',
        message: 'A recording that was not finished waits here until you save or delete it.',
      );
    }
    return _dayList(
      key: const PageStorageKey('drafts'),
      note: 'Not saved under an order yet. Open one to finish it.',
      items: drafts,
      takenAt: (d) => d.takenAt,
      card: _draftCard,
    );
  }

  Widget _draftCard(DraftSession d) => GalleryCard(
        photoPath: d.photos.firstOrNull?.path,
        icon: d.videoBroken || d.videoPath == null ? Icons.videocam_off_outlined : Icons.play_circle_outline_rounded,
        title: Text(d.mode == null ? 'Recovered video' : '${modeName(d.mode)} draft', style: RfType.label),
        tags: [
          if (d.mode != null) ModeTag(d.mode),
          if (d.videoPath == null)
            const RfTag('No video', color: RfColors.amber)
          else if (d.videoBroken)
            const RfTag('Cut off', color: RfColors.amber)
          else if (d.videoTooShort)
            const RfTag('Too short', color: RfColors.amber)
          else if (d.recovered)
            const RfTag('Recovered', color: RfColors.textSecondary),
        ],
        facts: [
          timeLabel(d.takenAt),
          if (d.photos.isNotEmpty) countOf(d.photos.length, 'photo'),
          sizeLabel(d.sizeBytes),
        ].join(' · '),
        trailing: _selecting
            ? null
            : RfIconButton(
                icon: Icons.delete_outline_rounded,
                color: RfColors.textSecondary,
                tooltip: 'Delete draft',
                onPressed: () => _deleteDraft(d),
              ),
        selected: _selecting ? _pickedDraftIds.contains(d.id) : null,
        onTap: () => _selecting ? _toggle(d.id) : _openDraft(d),
        onLongPress: () => _toggle(d.id),
      );

  /// A tab whose list has never been read.
  Widget _notRead({required bool failed}) => failed
      ? RfEmptyState(
          icon: Icons.sd_card_alert_outlined,
          title: 'Could not read the storage',
          message: 'Nothing was deleted. Check that the storage is connected and that the app may use it.',
          actionLabel: 'Retry',
          actionIcon: Icons.refresh_rounded,
          onAction: _loading ? null : _reload,
        )
      : const Center(child: CircularProgressIndicator(color: RfColors.textMuted));

  /// [items] under a heading for each day.
  Widget _dayList<T extends Object>({
    required Key key,
    String? note,
    required List<T> items,
    required DateTime Function(T) takenAt,
    required Widget Function(T) card,
  }) {
    // A String is a day's heading.
    final rows = <Object>[];
    DateTime? day;
    for (final item in items) {
      final at = takenAt(item);
      // Named only when the day changes: this runs for every saved order at
      // every letter typed in the search.
      if (day == null || !DateUtils.isSameDay(day, at)) rows.add(dayLabel(day = at));
      rows.add(item);
    }
    final header = note == null ? 0 : 1;
    return RefreshIndicator(
      color: RfColors.textPrimary,
      backgroundColor: RfColors.card,
      onRefresh: _reload,
      child: ListView.builder(
        key: key,
        physics: const AlwaysScrollableScrollPhysics(),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.fromLTRB(
          RfSpace.page,
          RfSpace.sm,
          RfSpace.page,
          RfSpace.xxl + MediaQuery.viewPaddingOf(context).bottom,
        ),
        itemCount: rows.length + header,
        itemBuilder: (_, i) {
          if (i < header) return Text(note!, style: RfType.caption);
          final row = rows[i - header];
          return row is T
              ? Padding(padding: const EdgeInsets.only(bottom: RfSpace.sm), child: card(row))
              : Padding(
                  padding: const EdgeInsets.only(top: RfSpace.md, bottom: RfSpace.sm),
                  child: Text(row as String, style: RfType.section),
                );
        },
      ),
    );
  }
}
