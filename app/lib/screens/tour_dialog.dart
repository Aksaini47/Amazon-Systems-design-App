import 'package:flutter/material.dart';
import '../theme/rf_colors.dart';
import '../widgets/rf_button.dart';

/// Short first-run tour. Auto-shown once from home_screen.dart (demo
/// build only — see AppConfig.isDemo there); replayable anytime via
/// Settings -> About & updates, or the "?" icon on the Home app bar.
class TourDialog {
  TourDialog._();

  static Future<void> show(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => const _TourDialogContent(),
    );
  }
}

class _TourPage {
  final IconData icon;
  final String title;
  final String body;
  final Color color;
  const _TourPage({
    required this.icon,
    required this.title,
    required this.body,
    this.color = RfColors.textSecondary,
  });
}

// Content grounded in the app's real behavior: when a screen or a default
// changes, change the page that describes it.
const _pages = <_TourPage>[
  _TourPage(
    icon: Icons.waving_hand_rounded,
    title: 'Welcome to RF Logger',
    body: 'Video and photo proof of each parcel, saved under its Order ID. '
        'Use it for Amazon claims.',
  ),
  _TourPage(
    icon: Icons.inventory_2_outlined,
    color: RfColors.pkAccent,
    title: 'PK: packing',
    body: 'Take the front photo and the back photo. Then the video starts by itself.',
  ),
  _TourPage(
    icon: Icons.assignment_return_outlined,
    color: RfColors.rtAccent,
    title: 'RT: a return',
    body: 'Video comes first. Open the parcel in front of the camera, then press stop.',
  ),
  _TourPage(
    icon: Icons.fact_check_outlined,
    title: 'Pick the QC result',
    body: 'After the return video pick one: OK, Damaged, Different, '
        'Damaged + Different, or Empty box.',
  ),
  _TourPage(
    icon: Icons.photo_camera_outlined,
    title: 'Claim photos',
    body: 'Not OK? Take contents, front, back, serial (you can skip it) and last '
        'the return label. OK needs no photos.',
  ),
  _TourPage(
    icon: Icons.qr_code_scanner_rounded,
    title: 'Scan the label last',
    body: 'Point the camera at the label. Switch between Barcode and Text, '
        'or type the ID yourself.',
  ),
  _TourPage(
    icon: Icons.volume_up_rounded,
    title: 'Volume buttons',
    body: 'On Home: up opens PK, down opens RT. On the camera: up is the '
        'shutter (photo, record, stop). Before recording, down turns the mic on or off.',
  ),
  _TourPage(
    icon: Icons.pending_actions_rounded,
    title: 'Drafts',
    body: 'A parcel that is not saved yet waits in Drafts. Home shows how many are waiting.',
  ),
  _TourPage(
    icon: Icons.photo_library_outlined,
    title: 'Gallery and log',
    body: 'Gallery shows saved orders and their photos. The activity log in '
        'Settings shows what was done each day.',
  ),
  _TourPage(
    icon: Icons.settings_outlined,
    title: 'Settings',
    body: 'Change countdown, sound and storage folder. The date and time stamp '
        'on photos is off until you turn it on.',
  ),
];

class _TourDialogContent extends StatefulWidget {
  const _TourDialogContent();

  @override
  State<_TourDialogContent> createState() => _TourDialogContentState();
}

class _TourDialogContentState extends State<_TourDialogContent> {
  final _pageController = PageController();
  int _index = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _close() {
    // A second tap while the dialog is closing must not close Home too.
    if (ModalRoute.of(context)?.isCurrent ?? false) Navigator.of(context).pop();
  }

  void _next() {
    if (_index == _pages.length - 1) {
      _close();
      return;
    }
    _pageController.nextPage(
      duration: RfDuration.slide,
      curve: RfDuration.enter,
    );
  }

  void _back() => _pageController.previousPage(duration: RfDuration.slide, curve: RfDuration.enter);

  @override
  Widget build(BuildContext context) {
    final isLast = _index == _pages.length - 1;

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360, maxHeight: 440),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(RfSpace.xl, RfSpace.sm, RfSpace.xl, RfSpace.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerRight,
                // Keeps its room on the last step, so the page does not jump.
                child: Visibility(
                  visible: !isLast,
                  maintainState: true,
                  maintainAnimation: true,
                  maintainSize: true,
                  child: RfButton.ghost(label: 'Skip', onPressed: _close),
                ),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _pageController,
                  itemCount: _pages.length,
                  onPageChanged: (i) => setState(() => _index = i),
                  itemBuilder: (context, i) => _buildPage(_pages[i]),
                ),
              ),
              const SizedBox(height: RfSpace.lg),
              _buildDots(),
              const SizedBox(height: RfSpace.lg),
              Row(
                // Halves: Next stays in the same place on every step.
                children: [
                  Expanded(
                    child: _index == 0
                        ? const SizedBox.shrink()
                        : RfButton.secondary(label: 'Back', fullWidth: true, onPressed: _back),
                  ),
                  const SizedBox(width: RfSpace.sm),
                  Expanded(
                    child: RfButton.primary(label: isLast ? 'Start' : 'Next', fullWidth: true, onPressed: _next),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Centred when it fits, scrolls on a small screen or with large text.
  Widget _buildPage(_TourPage page) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(page.icon, size: 44, color: page.color),
              const SizedBox(height: RfSpace.lg),
              Text(page.title, textAlign: TextAlign.center, style: RfType.heading),
              const SizedBox(height: RfSpace.md),
              Text(
                page.body,
                textAlign: TextAlign.center,
                style: RfType.body.copyWith(color: RfColors.textSecondary, height: 1.45),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDots() {
    return Semantics(
      label: 'Step ${_index + 1} of ${_pages.length}',
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: List.generate(
          _pages.length,
          (i) => AnimatedContainer(
            duration: RfDuration.fade,
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: i == _index ? 18 : 6,
            height: 6,
            decoration: BoxDecoration(
              color: i == _index ? RfColors.action : RfColors.glassBorder(0.3),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
        ),
      ),
    );
  }
}
