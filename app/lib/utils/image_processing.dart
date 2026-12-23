import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:intl/intl.dart';
import '../config/app_config.dart';
import '../services/file_naming_service.dart';
import 'safe_file.dart';

/// Everything done to an evidence photo's pixels. The heavy part (decoding and
/// encoding a full-size JPEG takes a second or more) runs in a background
/// isolate, so the camera preview and the buttons never freeze.
class ImageProcessingUtils {
  /// Maximum dimension (long edge) for saved photos. Resizes down if larger.
  /// 1500px is the standard for Amazon listing photos and keeps files small
  /// without sacrificing visible detail.
  static const int maxOutputDimension = 1500;

  /// Full pipeline: crop → resize → timestamp, written back over
  /// [file] in one step (a crash in the middle leaves the photo as it was).
  /// The file keeps its date: that is when the photo was taken, and drafts from
  /// before the parcel tags are held together by it.
  static Future<File> processPhoto(
    File file, {
    double? aspectRatio,
    bool addTimestamp = false,
    DateTime? takenAt,
  }) async {
    final date = await file.lastModified();
    final bytes = await processedBytes(
      file,
      aspectRatio: aspectRatio,
      addTimestamp: addTimestamp,
      takenAt: takenAt,
    );
    // Deleted meanwhile (retake): it must not come back.
    if (!await file.exists()) return file;
    await replaceFile(file.path, bytes);
    try {
      await file.setLastModified(date);
    } catch (_) {/* some cards refuse it */}
    return file;
  }

  /// [processPhoto] without touching [file].
  ///
  /// The time burned in is when the photo was TAKEN: [takenAt], else the time
  /// in the draft's file name, else the file's own time. It used to be the
  /// moment of saving, which for a draft finished later was hours off.
  static Future<Uint8List> processedBytes(
    File file, {
    double? aspectRatio,
    bool addTimestamp = false,
    DateTime? takenAt,
  }) async {
    final shotAt = takenAt ??
        FileNamingService.stampOf(file.uri.pathSegments.last) ??
        await file.lastModified();
    var bytes = await _reshapeInBackground(
      await file.readAsBytes(),
      aspectRatio,
    );
    if (addTimestamp || AppConfig.isDemo) {
      bytes = await _paintOver(bytes, (canvas, size) {
        if (addTimestamp) _paintTimestamp(canvas, size, shotAt);
        if (AppConfig.isDemo) _paintDemo(canvas, size);
      });
    }
    return bytes;
  }

  static Future<Uint8List> _reshapeInBackground(Uint8List bytes, double? aspectRatio) =>
      Isolate.run(() => reshape(bytes, aspectRatio, maxOutputDimension));

  /// Centre-crop to [aspectRatio] (width / height) and shrink to [maxDim] on
  /// the long edge, in one decode and one encode (the decoder also turns the
  /// photo upright). Returns [bytes] itself when there is nothing to do.
  @visibleForTesting
  static Uint8List reshape(Uint8List bytes, double? aspectRatio, int maxDim) {
    if (aspectRatio == null) {
      // Header only: a photo that already has its final size is left alone.
      final info = img.JpegDecoder().startDecode(bytes);
      if (info != null && math.max(info.width, info.height) <= maxDim) return bytes;
    }

    // The camera only makes JPEGs.
    var image = img.JpegDecoder().isValidFile(bytes) ? img.decodeJpg(bytes) : null;
    if (image == null) return bytes;
    var changed = false;

    if (aspectRatio != null) {
      var w = image.width;
      var h = image.height;
      if (w / h > aspectRatio) {
        w = (h * aspectRatio).round();
      } else {
        h = (w / aspectRatio).round();
      }
      if ((w - image.width).abs() > 1 || (h - image.height).abs() > 1) {
        image = img.copyCrop(
          image,
          x: ((image.width - w) / 2).round(),
          y: ((image.height - h) / 2).round(),
          width: w,
          height: h,
        );
        changed = true;
      }
    }

    if (math.max(image.width, image.height) > maxDim) {
      final wide = image.width >= image.height;
      image = img.copyResize(
        image,
        width: wide ? maxDim : null,
        height: wide ? null : maxDim,
        interpolation: img.Interpolation.average,
      );
      changed = true;
    }

    return changed ? img.encodeJpg(image, quality: 92) : bytes;
  }

  /// Draws on top of a photo and returns it as a JPEG again.
  static Future<Uint8List> _paintOver(
    Uint8List bytes,
    void Function(Canvas canvas, Size size) paint,
  ) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final original = (await codec.getNextFrame()).image;
    final width = original.width;
    final height = original.height;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..drawImage(original, Offset.zero, Paint());
    paint(canvas, Size(width.toDouble(), height.toDouble()));
    final picture = recorder.endRecording();
    final painted = await picture.toImage(width, height);
    final raw = await painted.toByteData();
    original.dispose();
    painted.dispose();
    picture.dispose();
    codec.dispose();
    if (raw == null) return bytes;
    return _encodeInBackground(raw.buffer.asUint8List(), width, height);
  }

  static Future<Uint8List> _encodeInBackground(Uint8List rgba, int width, int height) =>
      Isolate.run(() => img.encodeJpg(
            img.Image.fromBytes(width: width, height: height, bytes: rgba.buffer, numChannels: 4),
            quality: 90,
          ));

  /// A single-line date/time at the bottom-left, e.g. "14/05/2026 10:30:45".
  /// Order ID is deliberately NOT printed here — it comes from OCR on a
  /// shipping label, which can misread a faded label, and a wrong ID burned
  /// into the evidence photo can't be corrected later (no clean pre-watermark
  /// copy is kept). The date/time has no such risk, so only it gets stamped
  /// onto the pixels; the order ID lives solely in meta.json, where it's
  /// editable (see LocalStorageService.updateOrderMetadata).
  static void _paintTimestamp(Canvas canvas, Size size, DateTime at) {
    final tp = TextPainter(
      text: TextSpan(
        text: DateFormat('dd/MM/yyyy HH:mm:ss').format(at),
        style: TextStyle(
          color: const Color.fromARGB(255, 12, 215, 19),
          fontSize: size.height * 0.018,
          fontWeight: FontWeight.bold,
          fontFamily: 'monospace',
          shadows: const [Shadow(offset: Offset(1, 1), blurRadius: 3)],
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(size.width * 0.03, size.height * 0.92 - tp.height));
    tp.dispose();
  }

  /// Tiled, rotated "DEMO" across the full frame — burned into every evidence
  /// photo in the demo build so a file pulled straight off the device
  /// (bypassing the app entirely) still can't be used for a real SAFE-T claim.
  /// Deliberately tiled rather than one line/band: a single band is trivially
  /// cropped out of a photo, a full tile is not. Independent of the
  /// user-facing "Photo timestamp" setting.
  static void _paintDemo(Canvas canvas, Size size) {
    final tp = TextPainter(
      text: TextSpan(
        text: 'DEMO',
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.34),
          fontSize: size.width * 0.11,
          fontWeight: FontWeight.w800,
          letterSpacing: 2,
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();

    // Rotate the whole tile grid ~-28° around the image center, then paint
    // "DEMO" repeatedly on a grid wide/tall enough to still cover every
    // corner once rotated (hence the generous overflow margin below).
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(-28 * math.pi / 180);
    canvas.translate(-size.width / 2, -size.height / 2);
    final stepX = tp.width * 1.8;
    final stepY = tp.height * 3.0;
    final overflow = size.width + size.height;
    for (double y = -overflow; y < size.height + overflow; y += stepY) {
      for (double x = -overflow; x < size.width + overflow; x += stepX) {
        tp.paint(canvas, Offset(x, y));
      }
    }
    canvas.restore();
    tp.dispose();
  }
}
