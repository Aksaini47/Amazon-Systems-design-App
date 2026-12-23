import 'package:flutter/material.dart';

import '../theme/rf_colors.dart';
import 'rf_button.dart';

/// What a short message is about — decides its icon, colour and how long it
/// stays.
enum RfTone { info, success, warning, error }

/// Space the camera screens need below a message so it never covers the
/// shutter, STOP or the zoom steps.
const double rfSnackAboveShutter = 192;

/// The app's one short message at the bottom of the screen.
///
/// Replaces whatever message is showing: during capture the newest one is the
/// only one that matters, and a queue of old ones used to follow the operator
/// from Home onto the camera.
void showRfSnack(
  BuildContext context,
  String text, {
  RfTone tone = RfTone.info,
  Duration? duration,
  String? actionLabel,
  VoidCallback? onAction,
  double? bottom,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  showRfSnackOn(
    messenger,
    text,
    tone: tone,
    duration: duration,
    actionLabel: actionLabel,
    onAction: onAction,
    bottom: bottom,
  );
}

/// [showRfSnack] for code that had to take the messenger before an await.
void showRfSnackOn(
  ScaffoldMessengerState messenger,
  String text, {
  RfTone tone = RfTone.info,
  Duration? duration,
  String? actionLabel,
  VoidCallback? onAction,
  double? bottom,
}) {
  if (!messenger.mounted) return;
  final (icon, color) = switch (tone) {
    RfTone.info => (Icons.info_outline_rounded, RfColors.textSecondary),
    RfTone.success => (Icons.check_circle_rounded, RfColors.successLight),
    RfTone.warning => (Icons.warning_amber_rounded, RfColors.amber),
    RfTone.error => (Icons.error_outline_rounded, RfColors.errorText),
  };
  messenger
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Row(children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 10),
        Expanded(child: Text(text)),
      ]),
      duration: duration ??
          switch (tone) {
            _ when actionLabel != null => const Duration(seconds: 10), // to be read, then reached
            RfTone.info || RfTone.success => const Duration(seconds: 3),
            RfTone.warning || RfTone.error => const Duration(seconds: 6),
          },
      // A message with a button would otherwise stay until it is tapped.
      persist: false,
      margin: bottom == null ? null : EdgeInsets.fromLTRB(16, 0, 16, bottom),
      action: actionLabel == null ? null : SnackBarAction(label: actionLabel, onPressed: onAction ?? () {}),
    ));
}

/// The app's one dialog. [actions] go left to right: the way out first, the
/// action last. Three actions, or long labels, stack by themselves.
Future<T?> showRfDialog<T>(
  BuildContext context, {
  required String title,
  IconData? icon,
  Color? iconColor,
  String? message,
  Widget? content,
  required List<Widget> Function(BuildContext ctx) actions,
  bool dismissible = true,
}) {
  return showDialog<T>(
    context: context,
    barrierDismissible: dismissible,
    builder: (ctx) => AlertDialog(
      title: Row(children: [
        if (icon != null) ...[
          Icon(icon, size: 22, color: iconColor ?? RfColors.textSecondary),
          const SizedBox(width: 10),
        ],
        Expanded(child: Text(title)),
      ]),
      content: content ?? (message == null ? null : Text(message)),
      scrollable: content == null,
      actions: actions(ctx),
      actionsOverflowButtonSpacing: RfSpace.sm,
    ),
  );
}

/// Yes / no question. Returns false when it is dismissed.
///
/// [danger] paints the confirm red — only for something that cannot be undone.
Future<bool> showRfConfirm(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  String cancelLabel = 'Cancel',
  bool danger = false,
  IconData? icon,
  bool dismissible = true,
}) async {
  final ok = await showRfDialog<bool>(
    context,
    title: title,
    message: message,
    icon: icon,
    iconColor: danger ? RfColors.errorText : null,
    dismissible: dismissible,
    actions: (ctx) => [
      RfButton.secondary(label: cancelLabel, onPressed: () => Navigator.pop(ctx, false)),
      danger
          ? RfButton.danger(label: confirmLabel, onPressed: () => Navigator.pop(ctx, true))
          : RfButton.primary(label: confirmLabel, onPressed: () => Navigator.pop(ctx, true)),
    ],
  );
  return ok ?? false;
}

/// Small coloured label: PK / RT, a verdict, "Saved". Colour is a hint, the
/// word carries the meaning.
class RfTag extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;

  /// Filled with the colour (over a photo or the camera) instead of tinted.
  final bool solid;

  /// How much of the colour the tint behind the word has.
  static const tintAlpha = 0.12;

  const RfTag(this.label, {super.key, required this.color, this.icon, this.solid = false});

  const RfTag.pk({super.key, this.solid = false})
      : label = 'PK',
        color = solid ? RfColors.pkAccent : RfColors.pkText,
        icon = null;

  const RfTag.rt({super.key, this.solid = false})
      : label = 'RT',
        color = solid ? RfColors.rtAccent : RfColors.rtText,
        icon = null;

  @override
  Widget build(BuildContext context) {
    final fg = solid ? Colors.white : color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: solid ? Color.lerp(color, Colors.black, 0.18) : color.withValues(alpha: tintAlpha),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: RfType.tag.copyWith(color: fg),
            ),
          ),
        ],
      ),
    );
  }
}

/// Nothing here / something went wrong, with one way forward.
class RfEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? message;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;

  const RfEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(RfSpace.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: RfColors.card,
                shape: BoxShape.circle,
                border: Border.all(color: RfColors.hairline),
              ),
              child: Icon(icon, size: 28, color: RfColors.textSecondary),
            ),
            const SizedBox(height: RfSpace.lg),
            Text(title, textAlign: TextAlign.center, style: RfType.heading),
            if (message != null) ...[
              const SizedBox(height: RfSpace.sm),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: RfType.body.copyWith(color: RfColors.textSecondary, height: 1.4),
              ),
            ],
            if (actionLabel != null) ...[
              const SizedBox(height: RfSpace.xl),
              RfButton.secondary(label: actionLabel!, icon: actionIcon, onPressed: onAction),
            ],
          ],
        ),
      ),
    );
  }
}

/// Stands in for a part of a screen that failed to build: a release shows only
/// a blank grey box there. It has to build anywhere, so it does without a
/// theme, a text direction or a limit on its size.
class RfBrokenPart extends StatelessWidget {
  const RfBrokenPart({super.key});

  @override
  Widget build(BuildContext context) => const ColoredBox(
        color: RfColors.card,
        child: Padding(
          padding: EdgeInsets.all(RfSpace.lg),
          child: Align(
            heightFactor: 1,
            child: Text(
              'This part could not be shown. Go back and open it again.',
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: RfColors.textSecondary,
                fontSize: 14,
                height: 1.35,
                fontWeight: FontWeight.w400,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ),
      );
}
