import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/trial_service.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';

// wa.me format: country code + number, no spaces or "+".
const _kContactWhatsAppNumber = '917015436711';

/// Full hard-lock screen shown once the demo trial is blocked (expired,
/// remotely kill-switched, or unverifiable). This IS the whole app at that
/// point — there is nothing behind it to navigate back to (TrialGate is the
/// MaterialApp's home), so the system back button simply exits, which is
/// the correct behavior here, not a bypass.
class TrialExpiredScreen extends StatelessWidget {
  final TrialBlockReason reason;

  /// Runs the check again; no button when null.
  final VoidCallback? onRetry;

  const TrialExpiredScreen({super.key, required this.reason, this.onRetry});

  ({IconData icon, String headline, String body}) get _copy {
    switch (reason) {
      case TrialBlockReason.killSwitch:
        return (
          icon: Icons.pause_circle_outline_rounded,
          headline: 'Demo paused',
          body: 'This demo has been paused by RF Logger. '
              'Message us to continue.',
        );
      case TrialBlockReason.unverifiable:
        return (
          icon: Icons.wifi_off_rounded,
          headline: 'Cannot check your trial',
          body: 'The app could not reach the server. Connect to the internet, '
              'then tap Try again.',
        );
      case TrialBlockReason.expired:
      case TrialBlockReason.none:
        return (
          icon: Icons.lock_clock_rounded,
          headline: 'Trial period over',
          body: 'Your 30-day RF Logger trial has ended. '
              'Message us to get the full version.',
        );
    }
  }

  Future<void> _contactUs(BuildContext context) async {
    final uri = Uri.parse('https://wa.me/$_kContactWhatsAppNumber');
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('WhatsApp link not opened: $e');
    }
    if (!opened && context.mounted) {
      showRfSnack(context, 'Could not open WhatsApp. Message +$_kContactWhatsAppNumber.', tone: RfTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final copy = _copy;
    final offline = reason == TrialBlockReason.unverifiable;
    return RfGlassScaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(RfSpace.xxl),
            child: RfGlassContainer(
              padding: const EdgeInsets.symmetric(horizontal: RfSpace.xxl, vertical: 32),
              radius: RfRadius.lg,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(copy.icon, size: 56, color: RfColors.amber),
                  const SizedBox(height: RfSpace.xl),
                  Text(
                    copy.headline,
                    textAlign: TextAlign.center,
                    style: RfType.title,
                  ),
                  const SizedBox(height: RfSpace.md),
                  Text(
                    copy.body,
                    textAlign: TextAlign.center,
                    style: RfType.body.copyWith(color: RfColors.textSecondary, height: 1.45),
                  ),
                  const SizedBox(height: RfSpace.xxl),
                  if (!offline)
                    RfButton.primary(
                      label: 'Contact us on WhatsApp',
                      icon: Icons.chat_rounded,
                      fullWidth: true,
                      onPressed: () => _contactUs(context),
                    ),
                  if (onRetry != null) ...[
                    if (!offline) const SizedBox(height: RfSpace.md),
                    // The next step when offline; a second choice otherwise
                    // (the trial may have been extended).
                    RfButton(
                      label: 'Try again',
                      icon: Icons.refresh_rounded,
                      variant: offline ? RfButtonVariant.primary : RfButtonVariant.secondary,
                      fullWidth: true,
                      onPressed: onRetry,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
