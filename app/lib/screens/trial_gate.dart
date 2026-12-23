import 'package:flutter/material.dart';
import '../services/trial_service.dart';
import '../theme/rf_colors.dart';
import '../theme/rf_glass.dart';
import 'home_screen.dart';
import 'trial_expired_screen.dart';

/// Root widget for the demo flavor (main_demo.dart's MaterialApp.home).
/// Runs the trial check-in at boot (and again on "Try again"), then either
/// lets the user into the real app or hard-locks them behind
/// TrialExpiredScreen. See TrialService for the full design/rationale.
class TrialGate extends StatefulWidget {
  const TrialGate({super.key});

  @override
  State<TrialGate> createState() => _TrialGateState();
}

class _TrialGateState extends State<TrialGate> {
  late Future<TrialStatus> _future;

  @override
  void initState() {
    super.initState();
    _future = TrialService.checkIn();
  }

  void _retry() {
    setState(() {
      _future = TrialService.checkIn();
    });
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<TrialStatus>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done || !snapshot.hasData) {
          return const RfGlassScaffold(
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: RfColors.action),
                  SizedBox(height: RfSpace.lg),
                  Text('Checking your trial…', style: RfType.caption),
                ],
              ),
            ),
          );
        }

        final status = snapshot.data!;
        if (status.blocked) {
          return TrialExpiredScreen(reason: status.reason, onRetry: _retry);
        }
        return const HomeScreen();
      },
    );
  }
}
