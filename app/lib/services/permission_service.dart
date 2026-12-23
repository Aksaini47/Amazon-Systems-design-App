import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

class PermissionService {
  /// Camera and microphone. Stops after a refused camera: without it there is
  /// nothing to record, so nothing else is asked. File access is asked on its
  /// own ([requestStoragePermission]), so its settings page opens only once.
  /// It covers photos and videos as well: Android 13 and later would ask about
  /// those twice more, for nothing.
  static Future<Map<Permission, PermissionStatus>> requestCameraPermissions() async {
    final results = <Permission, PermissionStatus>{};

    // Camera permission (required for video/photo)
    results[Permission.camera] = await Permission.camera.request();

    if (!results[Permission.camera]!.isGranted) return results;

    // Microphone permission (for audio recording)
    results[Permission.microphone] = await Permission.microphone.request();

    return results;
  }

  /// Check if camera permission is granted
  static Future<bool> isCameraGranted() async {
    return await Permission.camera.isGranted;
  }

  /// Check if microphone permission is granted
  static Future<bool> isMicrophoneGranted() async {
    return await Permission.microphone.isGranted;
  }

  /// Check if storage/media permissions are granted
  static Future<bool> isStorageGranted() async {
    // Android 11+ needs MANAGE_EXTERNAL_STORAGE
    final deviceInfo = DeviceInfoPlugin();
    final androidInfo = await deviceInfo.androidInfo;
    if (androidInfo.version.sdkInt >= 30) {
      return await Permission.manageExternalStorage.isGranted;
    }
    // Android 13+ uses photos/videos, older uses storage
    if (await Permission.photos.isGranted || await Permission.videos.isGranted) {
      return true;
    }
    return await Permission.storage.isGranted;
  }

  /// Request storage permission only
  static Future<bool> requestStoragePermission() async {
    final deviceInfo = DeviceInfoPlugin();
    final androidInfo = await deviceInfo.androidInfo;

    // Android 11+ needs MANAGE_EXTERNAL_STORAGE
    if (androidInfo.version.sdkInt >= 30) {
      final status = await Permission.manageExternalStorage.request();
      debugPrint('requestStoragePermission: MANAGE_EXTERNAL_STORAGE = $status');
      return status.isGranted;
    }

    // Try photos/videos first (Android 13+)
    var status = await Permission.photos.request();
    if (status.isGranted) return true;

    status = await Permission.videos.request();
    if (status.isGranted) return true;

    // Fall back to storage for older Android
    status = await Permission.storage.request();
    return status.isGranted;
  }

  /// Open app settings if permissions permanently denied
  static Future<bool> openSettings() async {
    return await openAppSettings();
  }

  /// Opens the page where file access is switched on. From Android 11 on it has
  /// one of its own, "All files access", that is hard to find from the app's.
  static Future<void> openStorageSettings() async {
    final androidInfo = await DeviceInfoPlugin().androidInfo;
    if (androidInfo.version.sdkInt >= 30) {
      await Permission.manageExternalStorage.request();
    } else {
      await openAppSettings();
    }
  }
}