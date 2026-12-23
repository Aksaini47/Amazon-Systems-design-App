import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/capture_session.dart';
import '../../theme/rf_colors.dart';
import '../../theme/rf_glass.dart';
import '../../widgets/rf_button.dart';
import '../../widgets/rf_feedback.dart';
import '../../widgets/rf_sheet_body.dart';
import 'gallery_photos.dart';

/// PK / RT, nothing when it is not known.
class ModeTag extends StatelessWidget {
  final CaptureMode? mode;
  const ModeTag(this.mode, {super.key});

  @override
  Widget build(BuildContext context) => switch (mode) {
        CaptureMode.pk => const RfTag.pk(),
        CaptureMode.rt => const RfTag.rt(),
        null => const SizedBox.shrink(),
      };
}

/// An Order ID or AWB on one line: shrinks rather than breaking a number in
/// two on a narrow screen or with big text.
class IdText extends StatelessWidget {
  final String id;
  final double fontSize;
  const IdText(this.id, {super.key, this.fontSize = 15});

  @override
  Widget build(BuildContext context) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(id, style: RfType.mono.copyWith(fontSize: fontSize, fontWeight: FontWeight.w600)),
      );
}

/// Copies [text] and says so.
class CopyButton extends StatelessWidget {
  /// "Order ID", "AWB"
  final String what;
  final String text;
  const CopyButton({super.key, required this.what, required this.text});

  @override
  Widget build(BuildContext context) => RfIconButton(
        icon: Icons.copy_rounded,
        size: 32,
        color: RfColors.textSecondary,
        tooltip: 'Copy $what',
        onPressed: () => copyText(context, what, text),
      );
}

/// Closes the screen of [context] with [result], together with anything that
/// was opened on top of it while it was working (a photo, the video in full
/// screen, a menu): a plain pop would close that instead and leave the screen
/// of something that is gone.
void closeScreen(BuildContext context, [bool? result]) {
  final screen = ModalRoute.of(context);
  if (screen == null || !screen.isActive) return; // closing already
  Navigator.of(context)
    ..popUntil((route) => route == screen)
    ..pop(result);
}

void copyText(BuildContext context, String what, String text, {double? snackBottom}) {
  Clipboard.setData(ClipboardData(text: text));
  showRfSnack(
    context,
    '$what copied',
    tone: RfTone.success,
    duration: const Duration(seconds: 2),
    bottom: snackBottom,
  );
}

/// Thin line at the top of a page while it works in the background.
class BusyLine extends StatelessWidget {
  final bool busy;
  const BusyLine(this.busy, {super.key});

  @override
  Widget build(BuildContext context) =>
      SizedBox(height: 2, child: busy ? const LinearProgressIndicator(minHeight: 2) : null);
}

/// "Something to know" box above a draft or an old save.
class NoteBox extends StatelessWidget {
  final String text;
  final IconData icon;

  /// Amber: needs attention. Otherwise plain grey.
  final bool warning;

  const NoteBox(this.text, {super.key, required this.icon, this.warning = true});

  @override
  Widget build(BuildContext context) => RfGlassContainer(
        tint: warning ? RfColors.warningBg : null,
        borderColor: warning ? RfColors.amber.withValues(alpha: 0.35) : null,
        padding: const EdgeInsets.all(RfSpace.md),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 20, color: warning ? RfColors.amber : RfColors.textSecondary),
            const SizedBox(width: RfSpace.md),
            Expanded(child: Text(text, style: RfType.body.copyWith(height: 1.35))),
          ],
        ),
      );
}

typedef MenuEntry = ({IconData icon, String label, bool danger, VoidCallback run});

/// The "..." button of an app bar.
class OverflowMenu extends StatefulWidget {
  final List<MenuEntry> entries;
  final bool enabled;
  const OverflowMenu({super.key, required this.entries, this.enabled = true});

  @override
  State<OverflowMenu> createState() => _OverflowMenuState();
}

class _OverflowMenuState extends State<OverflowMenu> {
  final _menu = GlobalKey<PopupMenuButtonState<VoidCallback>>();

  @override
  Widget build(BuildContext context) => PopupMenuButton<VoidCallback>(
        key: _menu,
        // Also the menu's own tap area, behind the button: else it opens
        // while the screen is busy.
        enabled: widget.enabled,
        tooltip: '',
        position: PopupMenuPosition.under,
        onSelected: (run) => run(),
        itemBuilder: (_) => [
          for (final e in widget.entries)
            PopupMenuItem(
              value: e.run,
              child: Row(children: [
                Icon(e.icon, size: 20, color: e.danger ? RfColors.errorText : RfColors.textSecondary),
                const SizedBox(width: RfSpace.md),
                Flexible(
                  child: Text(
                    e.label,
                    style: RfType.body.copyWith(color: e.danger ? RfColors.errorText : RfColors.textPrimary),
                  ),
                ),
              ]),
            ),
        ],
        child: RfIconButton(
          icon: Icons.more_vert_rounded,
          tooltip: 'More',
          onPressed: widget.enabled ? () => _menu.currentState?.showButtonMenu() : null,
        ),
      );
}

/// One order or draft in the gallery: picture, title, tags and a few facts. Also used to open an order from another one.
class GalleryCard extends StatelessWidget {
  /// First photo; null shows [icon] instead.
  final String? photoPath;
  final IconData icon;
  final Widget title;
  final List<Widget> tags;
  final String facts;
  final Widget? trailing;

  /// Null = the list is not in selection mode.
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const GalleryCard({
    super.key,
    this.photoPath,
    this.icon = Icons.play_circle_outline_rounded,
    required this.title,
    this.tags = const [],
    required this.facts,
    this.trailing,
    this.selected,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final picked = selected ?? false;
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      child: RfGlassContainer(
        padding: const EdgeInsets.all(RfSpace.md),
        tint: picked ? RfColors.surface : null,
        borderColor: picked ? RfColors.textSecondary : null,
        onTap: onTap,
        onLongPress: onLongPress,
        child: Row(
          children: [
            if (selected != null) ...[
              Icon(
                picked ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                color: picked ? RfColors.textPrimary : RfColors.textMuted,
                size: 24,
              ),
              const SizedBox(width: RfSpace.md),
            ],
            ClipRRect(
              borderRadius: BorderRadius.circular(RfRadius.chip),
              child: SizedBox(
                width: 64,
                height: 64,
                child: photoPath != null
                    ? GalleryPhoto(photoPath!, cacheWidth: 200)
                    : ColoredBox(
                        color: RfColors.ink,
                        child: Icon(icon, color: RfColors.textMuted, size: 28),
                      ),
              ),
            ),
            const SizedBox(width: RfSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  title,
                  if (tags.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(spacing: 6, runSpacing: 4, children: tags),
                  ],
                  const SizedBox(height: 6),
                  Text(facts, maxLines: 2, overflow: TextOverflow.ellipsis, style: RfType.caption),
                ],
              ),
            ),
            if (trailing != null) trailing!,
          ],
        ),
      ),
    );
  }
}

/// A sheet to pick one of [rows] from; null = nothing. [current] is ticked and
/// cannot be picked.
Future<T?> showChoices<T>(
  BuildContext context, {
  required String title,
  String? message,
  required List<(T value, IconData icon, String label, Color color)> rows,
  T? current,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => RfGlassSheet(
      child: RfSheetBody(
        padding: const EdgeInsets.fromLTRB(RfSpace.page, 0, RfSpace.page, RfSpace.sm),
        footer: RfButton.secondary(label: 'Cancel', fullWidth: true, onPressed: () => Navigator.pop(ctx)),
        // Its own Material, or a pressed row would show nothing.
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const RfSheetHandle(),
              const SizedBox(height: RfSpace.sm),
              Text(title, style: RfType.heading),
              if (message != null) ...[
                const SizedBox(height: RfSpace.xs),
                Text(message, style: RfType.caption),
              ],
              const SizedBox(height: RfSpace.sm),
              for (final (value, icon, label, color) in rows)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(icon, color: color == RfColors.textPrimary ? RfColors.textSecondary : color),
                  title: Text(label, style: RfType.label.copyWith(color: color)),
                  trailing: value == current ? const Icon(Icons.check_rounded, color: RfColors.textPrimary) : null,
                  onTap: value == current ? null : () => Navigator.pop(ctx, value),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
