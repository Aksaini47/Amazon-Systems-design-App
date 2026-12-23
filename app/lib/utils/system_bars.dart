import 'dart:async';

import 'package:flutter/services.dart';

/// For the camera and full-screen video: no clock, battery or navigation bar.
void hideSystemBars() => unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));

/// Brings them back. [SystemUiMode.edgeToEdge] alone does not (Flutter 3.44):
/// after the camera they stayed away until the app was started again.
///
/// Neither waits for the phone: the next screen may hide the bars again right
/// away, and that has to come last.
void showSystemBars() {
  unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values));
  unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
}
