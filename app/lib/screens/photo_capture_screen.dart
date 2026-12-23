import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:native_camera_sound/native_camera_sound.dart';

import '../services/camera_settings_service.dart';
import '../services/permission_service.dart';
import '../services/phone_camera.dart';
import '../theme/rf_colors.dart';
import '../utils/volume_button_service.dart';
import '../widgets/capture_chrome.dart';
import '../widgets/capture_preview.dart';
import '../widgets/rf_button.dart';
import '../widgets/rf_feedback.dart';

/// Takes ONE photo with the app's own camera and pops it, or null when
/// cancelled. Used to replace a photo and to add a missing one, so the shot is
/// taken with the same camera, look and settings as the rest of the app
/// instead of handing over to the phone's camera app (which also left the app
/// in the background, behind another app's UI).
class PhotoCaptureScreen extends StatefulWidget {
  /// What is being shot: "Product front".
  final String title;
  const PhotoCaptureScreen({super.key, required this.title});

  @override
  State<PhotoCaptureScreen> createState() => _PhotoCaptureScreenState();
}

class _PhotoCaptureScreenState extends State<PhotoCaptureScreen> with WidgetsBindingObserver {
  static const _volumeKey = 'photo_capture_screen';
  static const _zoomLevels = [1.0, 2.0, 3.0];

  CameraController? _camera;
  CameraProblem? _problem;
  double _minZoom = 1;
  double _maxZoom = 1;
  double _zoom = 1;
  FlashMode _flash = FlashMode.off;
  bool _soundEnabled = true;

  bool _shooting = false;

  /// Taken, waiting for "Use photo" or "Retake".
  XFile? _shot;

  /// Handed to the caller, who owns the file now.
  bool _used = false;

  /// Closing: the camera is gone already.
  bool _left = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The photo is processed as portrait-up on save, so shoot portrait with
    // the capture orientation pinned, like the capture screen.
    unawaited(SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]));
    VolumeButtonService().registerListener(_volumeKey, (_) {
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) unawaited(_shoot());
    });
    unawaited(_open());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    VolumeButtonService().unregisterListener(_volumeKey);
    _letGoOfCamera();
    if (!_used) _discardShot();
    // Restore what the rest of the app expects (see live_capture_screen).
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    super.dispose();
  }

  /// As soon as the screen starts to close, see the capture screen.
  void _letGoOfCamera() {
    final cam = _camera;
    _camera = null;
    _left = true;
    if (cam != null) unawaited(PhoneCamera.close(cam));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the phone settings, where the camera was just allowed.
    if (state == AppLifecycleState.resumed && _problem?.openSettings != null) {
      unawaited(() async {
        if (await PermissionService.isCameraGranted() && _problem != null) await _open();
      }());
    }
  }

  Future<void> _open() async {
    if (_left) return;
    setState(() => _problem = null);
    try {
      _soundEnabled = await CameraSettingsService.getSound();
      final open = await PhoneCamera.open(resolution: await CameraSettingsService.getResolution());
      if (_left) {
        await PhoneCamera.close(open.controller);
        return;
      }
      setState(() {
        _camera = open.controller;
        _minZoom = open.minZoom;
        _maxZoom = open.maxZoom;
        _zoom = _zoom.clamp(_minZoom, _maxZoom);
      });
      // Opened anew after a photo that got stuck, it has forgotten both.
      unawaited(_quietly(() => open.controller.setZoomLevel(_zoom)));
      if (_flash != FlashMode.off) unawaited(_quietly(() => open.controller.setFlashMode(_flash)));
    } catch (e) {
      debugPrint('Photo camera did not open: $e');
      if (_left) return;
      setState(() => _problem = CameraProblem.opening(e, onRetry: _open, onClose: _close));
    }
  }

  void _close() {
    if (!_left) Navigator.of(context).pop();
  }

  static Future<void> _quietly(Future<void> Function() work) async {
    try {
      await work();
    } catch (e) {
      debugPrint('Skipped (non-fatal): $e');
    }
  }

  // ─── Shooting ──────────────────────────────────────────────────────────

  Future<void> _shoot() async {
    final cam = _camera;
    if (cam == null || _shooting || _shot != null || _left) return;
    setState(() => _shooting = true);
    unawaited(HapticFeedback.mediumImpact());
    if (_soundEnabled) unawaited(_quietly(NativeCameraSound.playShutter));
    XFile? shot;
    var stuck = false;
    try {
      shot = await cam.takePicture().timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('takePicture failed: $e');
      stuck = e is TimeoutException;
    }
    if (!mounted || _left) {
      if (shot != null) await _delete(shot);
      return;
    }
    setState(() {
      _shooting = false;
      _shot = shot;
    });
    if (shot == null) {
      showRfSnack(context, 'That photo did not work. Try again.', tone: RfTone.error, bottom: rfSnackAboveShutter);
    }
    if (stuck) {
      // It would refuse the next photo as well: open it afresh.
      setState(() => _camera = null);
      await PhoneCamera.close(cam);
      if (!_left) await _open();
    }
  }

  static Future<void> _delete(XFile file) => _quietly(() async => File(file.path).delete());

  void _discardShot() {
    final shot = _shot;
    _shot = null;
    if (shot != null) unawaited(_delete(shot));
  }

  void _usePhoto() {
    if (_left) return;
    _used = true;
    Navigator.of(context).pop(_shot);
  }

  void _zoomTo(double zoom) {
    final target = zoom.clamp(_minZoom, _maxZoom);
    if ((target - _zoom).abs() < 0.01) return;
    setState(() => _zoom = target);
    unawaited(_quietly(() async => _camera?.setZoomLevel(target)));
  }

  void _nextFlash() {
    setState(() {
      _flash = switch (_flash) {
        FlashMode.off => FlashMode.auto,
        FlashMode.auto => FlashMode.torch,
        _ => FlashMode.off,
      };
    });
    unawaited(_quietly(() async => _camera?.setFlashMode(_flash)));
  }

  // ─── UI ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final shot = _shot;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) setState(_letGoOfCamera);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(child: _problem ?? (shot == null ? _buildCamera() : _buildReview(shot))),
      ),
    );
  }

  Widget _buildHeader(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        child: Row(children: [
          RfIconButton(icon: Icons.close_rounded, tooltip: 'Cancel', size: 48, onCamera: true, onPressed: _close),
          Expanded(
            child: Text(
              title,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: RfType.heading,
            ),
          ),
          const SizedBox(width: 48), // keeps the title in the middle
        ]),
      );

  Widget _buildCamera() {
    final cam = _camera;
    final (icon, label) = switch (_flash) {
      FlashMode.off => (Icons.flash_off_rounded, 'Flash off'),
      FlashMode.auto => (Icons.flash_auto_rounded, 'Auto flash'),
      _ => (Icons.flash_on_rounded, 'Light on'),
    };
    return Column(children: [
      _buildHeader(widget.title),
      Expanded(
        child: cam == null
            ? (_left ? const SizedBox() : const CameraVeil('Starting camera…', strength: 1))
            : CapturePreview(
                camera: cam,
                // The whole picture: what is on screen is what gets saved.
                frame: cam.value.previewSize == null ? null : 1 / cam.value.aspectRatio,
                zoom: _zoom,
                onZoom: _zoomTo,
              ),
      ),
      const SizedBox(height: 12),
      CameraZoomStrip(levels: _zoomLevels, zoom: _zoom, max: _maxZoom, onChanged: _zoomTo),
      const SizedBox(height: 10),
      ShutterRow(
        shutter: RfShutterButton(
          label: 'Take photo: ${widget.title}',
          busy: _shooting,
          onTap: cam == null ? null : _shoot,
        ),
        right: CameraPillButton(
          icon: icon,
          label: label,
          on: _flash != FlashMode.off,
          onTap: cam == null ? null : _nextFlash,
        ),
      ),
      const SizedBox(height: 20),
    ]);
  }

  Widget _buildReview(XFile shot) => Column(children: [
        _buildHeader('Is it sharp and complete?'),
        Expanded(
          child: Image.file(
            File(shot.path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Center(
              child: Icon(Icons.broken_image_outlined, color: RfColors.textMuted, size: 48),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
          child: Row(children: [
            Expanded(
              child: RfButton.secondary(
                label: 'Retake',
                size: RfButtonSize.large,
                onPressed: () => setState(_discardShot),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: RfButton.primary(
                label: 'Use photo',
                size: RfButtonSize.large,
                onPressed: _usePhoto,
              ),
            ),
          ]),
        ),
      ]);
}
