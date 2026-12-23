import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import '../models/capture_session.dart';
import 'activity_log_service.dart';

/// Thin Crashlytics helpers — non-fatal breadcrumbs for ops debugging.
class CrashReporting {
  CrashReporting._();

  static bool get _active => Firebase.apps.isNotEmpty;

  static const _package = 'package:repairfully_camera/';
  static const _mostNoted = 20;
  static final _noted = <String>{};

  /// Writes an error nobody caught into the activity log too: that is the one
  /// place the operator can look at, Crashlytics is not. Each error once per
  /// app run — a layout error comes back with every frame.
  static void noteUncaught(Object error, StackTrace? stack) {
    final text = '$error'.trim().split('\n').first;
    if (_noted.length >= _mostNoted || !_noted.add(text)) return;
    unawaited(ActivityLogService.log(event: 'app_error', extra: {
      'error': text,
      'at': _placeInApp(stack),
    }));
  }

  /// The first line of our own code in [stack], e.g.
  /// "screens/home_screen.dart:120:5"; empty when there is none.
  static String _placeInApp(StackTrace? stack) {
    for (final line in '$stack'.split('\n')) {
      final at = line.indexOf(_package);
      if (at >= 0) return line.substring(at + _package.length).replaceAll(')', '').trim();
    }
    return '';
  }

  @visibleForTesting
  static void resetForTest() => _noted.clear();

  static Future<void> setCaptureContext({
    required CaptureMode mode,
    String? orderId,
    String? phase,
  }) async {
    if (!_active) return;
    try {
      await FirebaseCrashlytics.instance.setCustomKey('capture_mode', mode.name);
      if (orderId != null) {
        await FirebaseCrashlytics.instance.setCustomKey('order_id', orderId);
      }
      if (phase != null) {
        await FirebaseCrashlytics.instance.setCustomKey('capture_phase', phase);
      }
    } catch (e) {
      debugPrint('CrashReporting.setCaptureContext: $e');
    }
  }

  static Future<void> recordNonFatal(
    Object error,
    StackTrace stack, {
    String? reason,
    bool fatal = false,
  }) async {
    if (!_active) return;
    try {
      await FirebaseCrashlytics.instance.recordError(
        error,
        stack,
        reason: reason,
        fatal: fatal,
      );
    } catch (e) {
      debugPrint('CrashReporting.recordNonFatal: $e');
    }
  }
}
