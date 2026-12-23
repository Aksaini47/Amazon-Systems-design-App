import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Do Not Disturb control — wraps the Android NotificationManager.setInterruptionFilter
/// API via a platform channel (see MainActivity.kt → "com.repairfully.camera/dnd").
///
/// ACCESS_NOTIFICATION_POLICY is granted by the user via a system settings
/// page (not a runtime permission prompt). Call [isPermissionGranted] first;
/// if false, call [openSettings] to send the user to that page, then re-check
/// when the user comes back.
///
/// Filter levels match Android's NotificationManager constants:
///   ALL      (1) — normal, everything allowed
///   PRIORITY (2) — only priority calls/messages, blocks notifications/sounds
///   NONE     (3) — total silence, blocks even priority interruptions
class DndService {
  static const _channel = MethodChannel('com.repairfully.camera/dnd');

  static const int filterAll = 1;
  static const int filterPriority = 2;
  static const int filterNone = 3;

  /// Has the user granted Notification Policy access to this app?
  static Future<bool> isPermissionGranted() async {
    try {
      return await _channel.invokeMethod<bool>('isPermissionGranted') ?? false;
    } catch (e) {
      debugPrint('DndService.isPermissionGranted failed: $e');
      return false;
    }
  }

  /// Open the system DND access settings page so the user can grant permission.
  /// Returns true if the page was launched. Caller should re-check permission
  /// when the user returns to the app.
  static Future<bool> openSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openSettings') ?? false;
    } catch (e) {
      debugPrint('DndService.openSettings failed: $e');
      return false;
    }
  }

  /// Set the interruption filter. Returns false if permission isn't granted
  /// (silently no-ops — caller doesn't need to crash recording for this).
  static Future<bool> setFilter(int level) async {
    try {
      return await _channel.invokeMethod<bool>('setFilter', {'level': level}) ?? false;
    } catch (e) {
      debugPrint('DndService.setFilter($level) failed: $e');
      return false;
    }
  }

  /// Read the current interruption filter level. Returns null on failure.
  static Future<int?> getFilter() async {
    try {
      return await _channel.invokeMethod<int>('getFilter');
    } catch (e) {
      debugPrint('DndService.getFilter failed: $e');
      return null;
    }
  }

  // ─── Silence while recording ───────────────────────────────────────────

  static const _restoreKey = 'dnd_restore_to';
  static Future<Object?>? _running;

  /// [silence] and [restore] one after the other, never at the same time.
  static Future<bool> _inTurn(Future<bool> Function() work) {
    final before = _running;
    final run = before == null ? work() : before.then((_) => work(), onError: (_) => work());
    _running = run;
    return run.whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
  }

  /// Total silence for a recording. False when access is not granted.
  ///
  /// The level to go back to is stored BEFORE the phone goes silent, so that
  /// [restore] still knows it if the app dies while recording. It used to be
  /// kept in memory only: the phone then stayed silent, and the next recording
  /// took that silence for the operator's own setting.
  static Future<bool> silence() => _inTurn(() async {
        if (!await isPermissionGranted()) return false;
        final level = await getFilter();
        final prefs = await SharedPreferences.getInstance();
        // 0 = Android does not know the level, which it cannot be set back to.
        if (level != null && level > 0 && (level != filterNone || !prefs.containsKey(_restoreKey))) {
          await prefs.setInt(_restoreKey, level);
        }
        return setFilter(filterNone);
      });

  /// Puts back what [silence] changed; true when there was something to put
  /// back. Also called when the app starts, for a recording that ended in a
  /// crash. A level the operator has set by hand since then is left alone.
  static Future<bool> restore() => _inTurn(() async {
        final prefs = await SharedPreferences.getInstance();
        final level = prefs.getInt(_restoreKey);
        if (level == null) return false;
        if (await getFilter() == filterNone && !await setFilter(level)) return false;
        await prefs.remove(_restoreKey);
        return true;
      });
}
