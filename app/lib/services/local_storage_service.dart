import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/capture_session.dart';
import 'file_naming_service.dart';
import 'camera_settings_service.dart';
import 'activity_log_service.dart';
import '../utils/image_processing.dart';
import '../utils/order_id_input_formatter.dart';
import '../utils/safe_file.dart';

/// Core local storage — handles all file I/O for orders.
/// Uses configurable storage path from CameraSettingsService.
///
/// NOTE: This is used as a singleton. Cache is shared across all instances.
class LocalStorageService {
  /// Static cache - shared across all instances
  static Directory? _cachedOrdersDir;
  static String? _currentStoragePath;

  /// Clear cached directory when storage path changes.
  /// Call this when user changes storage location in settings.
  static void clearCache() {
    _cachedOrdersDir = null;
    _currentStoragePath = null;
    debugPrint('Storage cache cleared');
  }

  /// Forgets what an earlier test left behind.
  @visibleForTesting
  static void reset() {
    clearCache();
    _recordings = 0;
    _recordedThisRun.clear();
    _sweeping = null;
    _sweepLeftSome = false;
  }

  /// Get the base orders directory path.
  Future<Directory> _ordersDir() async {
    // Always re-read storage path from settings to ensure we use current setting
    final storagePath = await CameraSettingsService.getStoragePath();

    // Check if path changed - if so, clear cache
    if (_currentStoragePath != null && _currentStoragePath != storagePath) {
      debugPrint('Storage path changed from $_currentStoragePath to $storagePath - clearing cache');
      _cachedOrdersDir = null;
    }
    _currentStoragePath = storagePath;

    if (_cachedOrdersDir != null) return _cachedOrdersDir!;

    // Determine base path based on storage type
    // storagePath may already contain 'orders' from CameraSettingsService default
    Directory ordersDir;
    if (storagePath.endsWith('/orders') || storagePath.endsWith('\\orders')) {
      ordersDir = Directory(storagePath);
    } else {
      ordersDir = Directory('$storagePath/orders');
    }

    if (!await ordersDir.exists()) {
      await ordersDir.create(recursive: true);
    }

    _cachedOrdersDir = ordersDir;
    return _cachedOrdersDir!;
  }

  /// True when orders and drafts can really be written under [root] (the
  /// current storage folder when null). Tries it with a small `.json`: with
  /// "All files access" off, Android still lets a video through but refuses
  /// the details file, and that used to show only after the parcel was filmed.
  ///
  /// A card too slow to answer counts as writable — a broken check must never
  /// stop a shipment from being recorded.
  Future<bool> canWrite([String? root]) async {
    Future<bool> probe() async {
      final orders = root == null
          ? await _ordersDir()
          : Directory(root.endsWith('/orders') ? root : '$root/orders');
      final dirs = [orders, Directory('${orders.parent.path}/drafts')];
      for (final dir in dirs) {
        final isNew = !await dir.exists();
        if (isNew) await dir.create(recursive: true);
        final f = File('${dir.path}/rf_write_test_${DateTime.now().microsecondsSinceEpoch}.json');
        await f.writeAsString('{}', flush: true);
        await f.delete();
        // Only a question so far: the operator may still decide against [root].
        if (isNew && root != null) await dir.delete();
      }
      return true;
    }

    try {
      return await probe().timeout(const Duration(seconds: 3));
    } on TimeoutException {
      return true;
    } catch (e) {
      debugPrint('canWrite: no — $e');
      return false;
    }
  }

  /// Get or create the folder for a specific order — WRITE paths only.
  ///
  /// With [mode]: creates `{orderId}-PK` or `{orderId}-RT`.
  /// Without [mode]: [orderId] is treated as the on-disk folder key (gallery /
  /// delete paths that already include the suffix).
  Future<Directory> getOrderFolder(String orderId, {CaptureMode? mode}) async {
    final folder = await _orderFolderRef(orderId, mode: mode);
    if (!await folder.exists()) await folder.create(recursive: true);
    return folder;
  }

  /// Locate an order folder without creating it — READ paths. Returns null
  /// when absent so existence checks stay meaningful.
  Future<Directory?> findOrderFolder(String orderId, {CaptureMode? mode}) async {
    final folder = await _orderFolderRef(orderId, mode: mode);
    return await folder.exists() ? folder : null;
  }

  Future<Directory> _orderFolderRef(String orderId, {CaptureMode? mode}) async {
    final base = await _ordersDir();
    final folderName = mode != null
        ? FileNamingService.orderFolderName(orderId, mode)
        // The name the folder really has: a copy made by hand is called
        // "… (2)". Only what would lead out of orders/ is taken away, and an
        // empty key, which would be orders/ itself.
        : orderId.replaceAll(RegExp(r'[/\\]|^\.*$'), '_');
    return Directory('${base.path}/$folderName');
  }

  // ─── Crash recovery + listing + delete ─────────────────────────────────

  /// True while the capture screen holds a live recording. The camera
  /// plugin records straight into the app cache dir that
  /// [recoverOrphanVideos] sweeps, so without this flag a sweep that
  /// happens to run mid-recording would copy-and-DELETE the file CameraX
  /// is still writing. The writer's fd stays valid on an unlinked inode,
  /// so the recording appears to succeed and only fails minutes later when
  /// saveDraftVideo() cannot find the path — indistinguishable from the
  /// 2026-08-19 storage-eviction crash.
  static bool get recordingInFlight => _recordings > 0;
  static int _recordings = 0;

  /// One call each per recording: before the camera begins to write, and when
  /// the video is safe in Drafts (or lost).
  static void recordingBegan() => _recordings++;
  static void recordingEnded() => _recordings = _recordings > 0 ? _recordings - 1 : 0;

  // Which parcel each running recording belongs to, by the camera's own file
  // path. Kept in prefs so that after a crash the video comes back as "PK" or
  // "RT", together with that parcel's photos, instead of as an unknown clip.
  static const _marksKey = 'recording_marks';

  static Map<String, dynamic> _marksIn(SharedPreferences prefs) {
    try {
      final decoded = jsonDecode(prefs.getString(_marksKey) ?? '{}');
      return decoded is Map<String, dynamic> ? decoded : {};
    } catch (_) {
      return {};
    }
  }

  /// Reads, changes and stores the marks with no wait in between: a recording
  /// can begin while the start-up sweep is still clearing old ones, and its
  /// mark must not be lost to that.
  static Future<void> _changeMarks(void Function(Map<String, dynamic> marks) change) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final marks = _marksIn(prefs);
      change(marks);
      await (marks.isEmpty ? prefs.remove(_marksKey) : prefs.setString(_marksKey, jsonEncode(marks)));
    } catch (e) {
      debugPrint('recording marks not stored (non-fatal): $e');
    }
  }

  /// Files this run of the app recorded itself. A marked file that is not one
  /// of them is from a run that died: nobody can still be writing it.
  static final _recordedThisRun = <String>{};

  /// The camera is now writing [cachePath] for the parcel [tag].
  static Future<void> markRecording(String cachePath, CaptureMode mode, String tag) async {
    _recordedThisRun.add(cachePath);
    await _changeMarks((marks) => marks[cachePath] = {'mode': mode.name, 'tag': tag});
  }

  /// A recording still being finalised must never be treated as an orphan.
  /// CameraX flushes the moov atom after its stop Future resolves, so a
  /// file touched seconds ago may be a live capture, not crash debris.
  static const _orphanMinAge = Duration(minutes: 2);

  /// How long after a cache file's last write its normally-saved copy can
  /// still carry ITS mtime: the copy time (seconds), or the promotion time
  /// when the draft→order rename had to fall back to copy+delete across
  /// volumes (minutes, after the label scan).
  static const _twinWindow = Duration(minutes: 60);

  /// True when a kept video is the SAME recording as a cache file: an
  /// identical byte length AND written shortly after the cache file's last
  /// write. Two different recordings sharing an exact byte length inside that
  /// window is not a real-world collision.
  @visibleForTesting
  static bool isSameRecording({
    required int cacheLength,
    required DateTime cacheModified,
    required int keptLength,
    required DateTime keptModified,
  }) {
    if (cacheLength != keptLength) return false;
    final lag = keptModified.difference(cacheModified);
    return lag >= const Duration(seconds: -5) && lag <= _twinWindow;
  }

  /// Every .mp4 the app already keeps — drafts/ plus every order folder. In the
  /// background: it walks all of them while Home is coming up.
  static Future<List<({String path, int length, DateTime modified})>> _keptVideos(
    Directory draftsDir,
    Directory ordersDir,
  ) {
    final roots = {draftsDir.path, ordersDir.path};
    return Isolate.run(() {
      final out = <({String path, int length, DateTime modified})>[];
      for (final root in roots) {
        if (!Directory(root).existsSync()) continue;
        for (final e in Directory(root).listSync(recursive: true, followLinks: false)) {
          if (e is! File || !e.path.toLowerCase().endsWith('.mp4')) continue;
          try {
            final st = e.statSync();
            out.add((path: e.path, length: st.size, modified: st.modified));
          } catch (_) {/* unreadable — skip */}
        }
      }
      return out;
    });
  }

  /// Scan the camera plugin's cache directory for orphan recording files
  /// left over from an app crash / dead phone mid-recording, and migrate the
  /// REAL orphans to drafts/. Called once on app launch.
  ///
  /// A cache file whose twin (same byte length, written moments later) is
  /// already a draft or a saved order is NOT an orphan — it is the leftover
  /// original of a recording that was saved normally, and is simply dropped.
  /// Before 2026-10-10 the original was never deleted after the copy, so every
  /// saved video was "recovered" a second time as a RECOVERED_ draft.
  ///
  /// Returns how many files were recovered, and how many could not be copied
  /// (full phone): those stay in the cache, where Android may delete them, so
  /// the operator has to be told.
  Future<({int recovered, int failed})> recoverOrphanVideos() =>
      _sweeping ??= _recoverOrphans().whenComplete(() => _sweeping = null);

  static Future<({int recovered, int failed})>? _sweeping;

  /// True when the last sweep had to leave a file that a later one can get:
  /// written to only moments before, or seen while a recording was running.
  static bool get sweepPending => _sweepLeftSome && !recordingInFlight;
  static bool _sweepLeftSome = false;

  Future<({int recovered, int failed})> _recoverOrphans() async {
    _sweepLeftSome = false;
    try {
      final tempDir = await getTemporaryDirectory();
      if (!await tempDir.exists()) return (recovered: 0, failed: 0);
      final draftsDir = await getDraftsFolder();
      final ordersDir = await _ordersDir();

      // Clear RECOVERED_ drafts made by the old sweep that duplicate a video
      // saved normally.
      final stale = await dropDuplicateRecoveriesIn(draftsDir: draftsDir, ordersDir: ordersDir);
      for (final p in stale) {
        await _removeFromMediaStore(p);
      }

      final marks = _marksIn(await SharedPreferences.getInstance());
      final result = await sweepOrphansIn(
        cacheDir: tempDir,
        draftsDir: draftsDir,
        ordersDir: ordersDir,
        now: DateTime.now(),
        marks: marks,
        fromDeadRun: marks.keys.toSet().difference(_recordedThisRun),
      );
      // A mark is only good for as long as its cache file is there.
      final gone = [for (final path in marks.keys) if (!await File(path).exists()) path];
      if (gone.isNotEmpty) await _changeMarks((now) => gone.forEach(now.remove));
      if (result.left > 0) _sweepLeftSome = true;
      for (final p in result.recovered) {
        debugPrint('Recovered orphan video -> $p');
        await _scanFile(p);
      }
      for (final p in result.replaced) {
        await _removeFromMediaStore(p);
      }

      if (stale.isNotEmpty || result.duplicatesDropped > 0 || result.recovered.isNotEmpty || result.failed > 0) {
        unawaited(ActivityLogService.log(
          event: 'orphan_sweep',
          extra: {
            'recovered': '${result.recovered.length}',
            if (result.failed > 0) 'failed': '${result.failed}',
            'cache_duplicates_dropped': '${result.duplicatesDropped}',
            'old_recoveries_dropped': '${stale.length}',
          },
        ));
      }
      return (recovered: result.recovered.length, failed: result.failed);
    } catch (e) {
      debugPrint('recoverOrphanVideos failed: $e');
      return (recovered: 0, failed: 0);
    }
  }

  /// Directory-injected core of [recoverOrphanVideos] (testable). `replaced`:
  /// cut-off drafts deleted because their video was recovered whole; `left`:
  /// files that may still be in use, for a later sweep; `failed`: files that
  /// could not be copied.
  @visibleForTesting
  static Future<({List<String> recovered, List<String> replaced, int duplicatesDropped, int left, int failed})>
      sweepOrphansIn({
    required Directory cacheDir,
    required Directory draftsDir,
    required Directory ordersDir,
    required DateTime now,
    Map<String, dynamic> marks = const {},
    Set<String> fromDeadRun = const {},
  }) async {
    final candidates = <File>[];
    for (final entity in cacheDir.listSync(recursive: true, followLinks: false)) {
      if (entity is File && entity.path.toLowerCase().endsWith('.mp4')) {
        candidates.add(entity);
      }
    }
    final recovered = <String>[];
    final replaced = <String>[];
    var duplicates = 0;
    var left = 0;
    var failed = 0;
    if (candidates.isEmpty) return (recovered: recovered, replaced: replaced, duplicatesDropped: 0, left: 0, failed: 0);

    final kept = await _keptVideos(draftsDir, ordersDir);
    if (!await draftsDir.exists()) await draftsDir.create(recursive: true);
    for (final file in candidates) {
      // Nobody can still be writing a file of a run that died; any other one
      // may be the recording that runs now (see [recordingInFlight]).
      final dead = fromDeadRun.contains(file.path);
      if (recordingInFlight && !dead) {
        left++;
        continue;
      }
      try {
        final stat = await file.stat();
        final age = now.difference(stat.modified);
        if (age < _orphanMinAge && !dead) {
          debugPrint('Skipping ${file.path} — only ${age.inSeconds}s old, may be live');
          left++;
          continue;
        }
        if (stat.size < 50000) {
          // <50KB → almost certainly not a valid video. Only now that the
          // age gate above proves it is not mid-flush is deleting safe;
          // a single small read on a live file is NOT proof of failure
          // (the lesson of the 2026-07-24 video-loss fix, which was
          // applied to _stopRecording but never backported here).
          try { await file.delete(); } catch (_) {}
          continue;
        }
        final isLeftover = kept.any((k) => isSameRecording(
              cacheLength: stat.size,
              cacheModified: stat.modified,
              keptLength: k.length,
              keptModified: k.modified,
            ));
        if (isLeftover) {
          try {
            await file.delete();
            duplicates++;
          } catch (_) {}
          continue;
        }
        final mark = marks[file.path];
        final known = mark is Map ? CaptureMode.values.asNameMap()[mark['mode']] : null;
        final tag = known == null ? null : mark['tag'] as String?;
        final name = FileNamingService.recoveredVideoName(stat.modified, mode: known, tag: tag);
        final destPath = '${draftsDir.path}/$name';
        await copyWhole(file, destPath);
        try { await file.delete(); } catch (_) {}
        recovered.add(destPath);
        if (tag != null && await isPlayableVideo(destPath)) {
          replaced.addAll(await _dropCutOffCopies(draftsDir, tag));
        }
      } catch (e) {
        failed++;
        debugPrint('Recovery failed for ${file.path}: $e');
      }
    }
    return (recovered: recovered, replaced: replaced, duplicatesDropped: duplicates, left: left, failed: failed);
  }

  /// The camera has finished the video of parcel [tag] after all: what was
  /// copied of it before that ([saveDraftVideo] with `finished` off) does not
  /// play and is of no use any more. Returns what was deleted.
  static Future<List<String>> _dropCutOffCopies(Directory draftsDir, String tag) async {
    final dropped = <String>[];
    for (final e in draftsDir.listSync(followLinks: false)) {
      final name = baseName(e.path);
      if (e is! File || !name.endsWith('.mp4') || FileNamingService.parcelTagOf(name) != tag) continue;
      try {
        if (await isPlayableVideo(e.path)) continue;
        await e.delete();
        dropped.add(e.path);
      } catch (_) {/* an extra draft does no harm */}
    }
    return dropped;
  }

  /// Deletes RECOVERED_ drafts that duplicate a recording already kept as a
  /// saved order or another draft (same byte length, mtime within the twin
  /// window of the cache mtime encoded in the RECOVERED_ name). Returns the
  /// deleted paths. Directory-injected for tests.
  @visibleForTesting
  static Future<List<String>> dropDuplicateRecoveriesIn({
    required Directory draftsDir,
    required Directory ordersDir,
  }) async {
    if (!await draftsDir.exists()) return const [];
    final recovered = <File>[];
    for (final e in draftsDir.listSync(followLinks: false)) {
      if (e is! File || !e.path.toLowerCase().endsWith('.mp4')) continue;
      if (FileNamingService.isRecovered(e.uri.pathSegments.last)) recovered.add(e);
    }
    if (recovered.isEmpty) return const [];

    final kept = await _keptVideos(draftsDir, ordersDir);
    final dropped = <String>[];
    for (final e in recovered) {
      final cacheModified = FileNamingService.stampOf(e.uri.pathSegments.last);
      if (cacheModified == null) continue;
      try {
        final len = await e.length();
        final hasTwin = kept.any((k) =>
            k.path != e.path &&
            !dropped.contains(k.path) &&
            isSameRecording(
              cacheLength: len,
              cacheModified: cacheModified,
              keptLength: k.length,
              keptModified: k.modified,
            ));
        if (!hasTwin) continue;
        await e.delete();
        dropped.add(e.path);
      } catch (_) {/* leave it — a stray duplicate beats a lost video */}
    }
    return dropped;
  }

  /// The camera plugin records into the app CACHE dir and `XFile.saveTo()`
  /// only COPIES, so once the copy is safely in drafts/ the cache original is
  /// redundant. Deletes it — but only if it lives inside [cacheDir] and the
  /// copy is byte-for-byte the same length. Returns whether it deleted.
  @visibleForTesting
  static Future<bool> discardCacheOriginal({
    required String sourcePath,
    required int copiedLength,
    required Directory cacheDir,
  }) async {
    try {
      if (!sourcePath.startsWith(cacheDir.path)) return false;
      final src = File(sourcePath);
      if (!await src.exists()) return false;
      if (await src.length() != copiedLength) return false;
      await src.delete();
      return true;
    } catch (e) {
      debugPrint('discardCacheOriginal failed (non-fatal): $e');
      return false;
    }
  }

  /// Last-ditch rescue for a recording whose plugin-reported path could not
  /// be copied. Returns the new draft path, or null if nothing was found.
  ///
  /// Two real failure modes make this worth trying rather than giving up:
  ///   * The camera plugin never clears its `videoOutputPath` after a stop
  ///     and silently no-ops `startVideoCapturing` when its `recording`
  ///     field is stale, so the path handed back can belong to an EARLIER
  ///     capture while this capture's file sits in cache under a different
  ///     REC* name — perfectly intact, just unreferenced.
  ///   * A partially-flushed file may be readable even when the exact
  ///     reported path is not.
  ///
  /// Unlike [recoverOrphanVideos] this inverts the age gate — it takes the
  /// NEWEST file, because we are looking for the recording that just ended.
  /// [notBefore] must be the moment the capture started: anything older
  /// belongs to a different capture and attaching it to this order would be
  /// worse than reporting the loss. So is a file marked for another parcel, the
  /// one being recorded by now. It copies without deleting: if the guess is
  /// wrong the original is still there for the next boot sweep.
  Future<String?> salvageOrphanRecording(
    CaptureMode mode, {
    required DateTime notBefore,
    required String tag,
  }) async {
    try {
      final tempDir = await getTemporaryDirectory();
      if (!await tempDir.exists()) return null;
      final marks = _marksIn(await SharedPreferences.getInstance());
      File? best;
      DateTime? bestAt;
      for (final entity in tempDir.listSync(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.toLowerCase().endsWith('.mp4')) continue;
        final mark = marks[entity.path];
        if (mark is Map && mark['tag'] != tag) continue;
        try {
          if (await entity.length() < 50000) continue;
          final at = (await entity.stat()).modified;
          // Only files written by the capture that just finished.
          if (at.isBefore(notBefore)) continue;
          if (bestAt == null || at.isAfter(bestAt)) {
            best = entity;
            bestAt = at;
          }
        } catch (_) {/* unreadable — skip */}
      }
      if (best == null) return null;

      final draftsDir = await getDraftsFolder();
      final destPath = '${draftsDir.path}/${FileNamingService.draftVideoName(mode, bestAt!, tag)}';
      await copyWhole(best, destPath);
      await _scanFile(destPath);
      debugPrint('Salvaged recording: ${best.path} -> $destPath');
      return destPath;
    } catch (e) {
      debugPrint('salvageOrphanRecording failed: $e');
      return null;
    }
  }

  /// Names of all order folders (`171-…-RT`). One directory read, so it is
  /// there at once even with thousands of orders.
  Future<List<String>> listOrderKeys() async {
    final dir = await _ordersDir();
    return [
      await for (final e in dir.list(followLinks: false))
        if (e is Directory) baseName(e.path),
    ]..remove('drafts');
  }

  /// All saved orders, newest first. Each is a map with:
  ///   orderId (folder name), bareOrderId, mode ('pk' / 'rt'), folderPath,
  ///   videoPath, photoPaths, metaPath, modifiedAt, sizeBytes,
  ///   awb, verdict, startedAt, remarks — from meta.json, null when absent,
  ///   previousTakes — names of the `previous_…` folders inside it.
  ///
  /// Reads every order folder, so it runs in the background: with hundreds of
  /// orders it used to freeze the screen that asked for it.
  Future<List<Map<String, dynamic>>> listOrders() async {
    final dir = await _ordersDir();
    if (!await dir.exists()) return [];
    return _readOrdersInBackground(dir.path);
  }

  static Future<List<Map<String, dynamic>>> _readOrdersInBackground(String ordersPath) =>
      Isolate.run(() {
        final out = <Map<String, dynamic>>[];
        for (final e in Directory(ordersPath).listSync(followLinks: false)) {
          final order = e is Directory ? _readOrder(e) : null;
          if (order != null) out.add(order);
        }
        out.sort((a, b) => (b['modifiedAt'] as String).compareTo(a['modifiedAt'] as String));
        return out;
      });

  /// The AWB and the time on record of every saved order, for the checks on the
  /// label screen. Opens only the details files, so with many orders it is
  /// there several times sooner than [listOrders].
  Future<List<({String key, String? awb, DateTime? startedAt})>> listAwbs() async =>
      _readAwbsInBackground((await _ordersDir()).path);

  static Future<List<({String key, String? awb, DateTime? startedAt})>> _readAwbsInBackground(String ordersPath) =>
      Isolate.run(() => [
            for (final e in Directory(ordersPath).listSync(followLinks: false))
              if (e is Directory && baseName(e.path) != 'drafts') _readAwb(e),
          ]);

  static ({String key, String? awb, DateTime? startedAt}) _readAwb(Directory folder) {
    final details = _readDetails(_metaOf(folder));
    return (
      key: baseName(folder.path),
      awb: _text(details, 'awb'),
      startedAt: DateTime.tryParse(_text(details, 'session_started_at') ?? ''),
    );
  }

  /// The details file of an order folder, which may not exist.
  static File _metaOf(Directory folder) {
    final id = FileNamingService.bareOrderIdFromFolder(baseName(folder.path));
    final meta = File('${folder.path}/${FileNamingService.metaFileName(id)}');
    if (meta.existsSync()) return meta;
    // Renamed by hand: the files in it still have the old Order ID.
    return folder.listSync(followLinks: false).whereType<File>().firstWhere(
          (f) => f.path.endsWith('_meta.json'),
          orElse: () => meta,
        );
  }

  /// What a meta.json says; nothing when it is missing or cannot be read.
  static Map<String, dynamic> _readDetails(File meta) {
    try {
      final decoded = jsonDecode(meta.readAsStringSync());
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }

  static String? _text(Map<String, dynamic> details, String key) {
    final v = details[key];
    return v is String && v.trim().isNotEmpty ? v.trim() : null;
  }

  /// One order as [listOrders] gives it, or null when it is gone.
  Future<Map<String, dynamic>?> loadOrder(String folderKey) async {
    final folder = await findOrderFolder(folderKey);
    return folder == null ? null : _readOrder(folder);
  }

  /// The earlier saves of an order, newest first, in the shape of [listOrders]
  /// (`orderId` is then the name of the `previous_…` folder).
  Future<List<Map<String, dynamic>>> previousTakes(String folderKey) async {
    final folder = await findOrderFolder(folderKey);
    if (folder == null) return const [];
    final out = <Map<String, dynamic>>[];
    for (final e in folder.listSync(followLinks: false)) {
      if (e is! Directory || !baseName(e.path).startsWith(FileNamingService.previousPrefix)) continue;
      final take = _readOrder(e);
      if (take != null) out.add(take);
    }
    return out..sort((a, b) => (b['orderId'] as String).compareTo(a['orderId'] as String));
  }

  static Map<String, dynamic>? _readOrder(Directory folder) {
    final name = baseName(folder.path);
    if (name == 'drafts') return null; // if it lands inside orders/
    // Files of a second order can be in it, put there by hand. The ones Edit
    // works on are shown: those with this order's own name, if there are any.
    final bareId = FileNamingService.bareOrderIdFromFolder(name);
    final mode = FileNamingService.modeFromFolder(name);
    final ownVideo = mode == null ? null : FileNamingService.videoFileName(bareId, mode);
    final ownMeta = FileNamingService.metaFileName(bareId);
    try {
      File? video;
      File? meta;
      final photos = <String>[];
      final previous = <String>[];
      var totalBytes = 0;
      for (final e in folder.listSync(followLinks: false)) {
        if (e is Directory) {
          final sub = baseName(e.path);
          if (sub.startsWith(FileNamingService.previousPrefix)) previous.add(sub);
          continue;
        }
        if (e is! File) continue;
        final p = e.path.toLowerCase();
        if (p.endsWith('.mp4')) {
          if (video == null || baseName(e.path) == ownVideo) video = e;
        } else if (p.endsWith('_meta.json')) {
          if (meta == null || baseName(e.path) == ownMeta) meta = e;
        } else if (p.endsWith('.jpg') || p.endsWith('.jpeg') || p.endsWith('.png')) {
          photos.add(e.path);
        }
        try {
          totalBytes += e.lengthSync();
        } catch (_) {/* vanished meanwhile */}
      }
      photos.sort();
      previous.sort();

      final details = meta == null ? const <String, dynamic>{} : _readDetails(meta);
      return {
        'orderId': name,
        'bareOrderId': bareId,
        'mode': mode?.name,
        'folderPath': folder.path,
        'videoPath': video?.path,
        'photoPaths': photos,
        'metaPath': meta?.path,
        'modifiedAt': folder.statSync().modified.toIso8601String(),
        'sizeBytes': totalBytes,
        'awb': _text(details, 'awb'),
        'verdict': _text(details, 'verdict'),
        'startedAt': _text(details, 'session_started_at'),
        'remarks': _text(details, 'remarks'),
        'previousTakes': previous,
      };
    } catch (e) {
      debugPrint('order skipped: ${folder.path} ($e)');
      return null;
    }
  }

  // Junk thresholds: below these a draft has no recoverable content
  // (too-short recording / failed capture).
  static const _minVideoBytes = 50000;
  static const _minPhotoBytes = 5000;

  /// List drafts (both videos and photos) — pure read, no side effects.
  /// Junk-sized files are hidden from the list; [sweepJunkDrafts] deletes them.
  /// Returns list of maps: path, fileName, sizeBytes, modifiedAt, kind, suspect,
  /// broken (a video cut off by a crash: it exists, but plays nowhere).
  ///
  /// Exception: an undersized VIDEO is still listed, flagged `suspect: true`.
  /// _stopRecording keeps such a recording on purpose and tells the user to
  /// double-check it in Drafts — hiding it here made that message a lie and
  /// left a real (if short) capture invisible until the sweep removed it.
  Future<List<Map<String, dynamic>>> listDrafts() async {
    final out = <Map<String, dynamic>>[];
    for (final (file, stat, isVideo) in await _draftFiles()) {
      final undersized = stat.size < (isVideo ? _minVideoBytes : _minPhotoBytes);
      if (undersized && !isVideo) continue;
      out.add({
        'path': file.path,
        'fileName': baseName(file.path),
        'sizeBytes': stat.size,
        'modifiedAt': stat.modified.toIso8601String(),
        'kind': isVideo ? 'video' : 'photo',
        'suspect': undersized,
        'broken': isVideo && !await isPlayableVideo(file.path),
      });
    }
    out.sort((a, b) => (b['modifiedAt'] as String).compareTo(a['modifiedAt'] as String));
    return out;
  }

  /// Delete junk-sized drafts. Called once at boot (from HomeScreen), not
  /// from read paths. Returns the number of files deleted; failures logged.
  ///
  /// Videos get a 24h grace period on top of the size test. _stopRecording
  /// deliberately KEEPS an undersized-but-real recording ("saved to Drafts,
  /// please double-check it") rather than destroying the only copy — but
  /// this sweep runs before the Drafts list is ever shown, so without the
  /// grace period it silently deleted exactly the file the user was being
  /// asked to inspect, revoking that guarantee at the next launch.
  ///
  /// Photos get it too, and a `.tmp` left by a crash mid-write goes after it.
  static const _junkGrace = Duration(hours: 24);

  Future<int> sweepJunkDrafts() async {
    var purged = 0;
    final now = DateTime.now();
    for (final (file, stat, isVideo) in await _draftFiles()) {
      if (stat.size >= (isVideo ? _minVideoBytes : _minPhotoBytes)) continue;
      if (now.difference(stat.modified) < _junkGrace) {
        debugPrint('sweepJunkDrafts: keeping recent small file ${file.path}');
        continue;
      }
      try {
        await file.delete();
        purged++;
      } catch (e) {
        debugPrint('sweepJunkDrafts: could not delete ${file.path} — $e');
      }
    }
    final draftsDir = await getDraftsFolder();
    await for (final e in draftsDir.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.tmp')) continue;
      try {
        if (now.difference(await e.lastModified()) >= _junkGrace) await e.delete();
      } catch (_) {/* next time */}
    }
    if (purged > 0) debugPrint('sweepJunkDrafts: purged $purged junk file(s)');
    return purged;
  }

  /// CameraX's own name for a photo, `File.createTempFile("CAP", ".jpg")`.
  static final _cameraShot = RegExp(r'^CAP-?\d+\.jpg$');

  /// Deletes the camera's copies of photos from the cache once they are a day
  /// old; the ones that were kept have been copied into drafts/ long before.
  ///
  /// Until 2026-12-23 every copy stayed behind, also the photo of each TEXT
  /// scan. On a phone that has filmed for months that is gigabytes, and a full
  /// phone does not record. Returns how many went.
  Future<int> clearOldShots() async {
    var gone = 0;
    try {
      final now = DateTime.now();
      await for (final e in (await getTemporaryDirectory()).list(followLinks: false)) {
        if (e is! File || !_cameraShot.hasMatch(baseName(e.path))) continue;
        try {
          if (now.difference(await e.lastModified()) < _junkGrace) continue;
          await e.delete();
          gone++;
        } catch (_) {/* next time */}
      }
    } catch (e) {
      debugPrint('clearOldShots: $e');
    }
    if (gone > 0) {
      unawaited(ActivityLogService.log(
        event: 'orphan_sweep',
        extra: {'recovered': '0', 'cache_photos_dropped': '$gone'},
      ));
    }
    return gone;
  }

  /// Shared draft-folder scan: media files with their stat + video flag.
  /// Unreadable entries are logged and skipped so one bad file can't hide
  /// the rest of the list.
  Future<List<(File, FileStat, bool)>> _draftFiles() async {
    final draftsDir = await getDraftsFolder();
    if (!await draftsDir.exists()) return [];
    final out = <(File, FileStat, bool)>[];
    for (final entity in draftsDir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final p = entity.path.toLowerCase();
      final isVideo = p.endsWith('.mp4');
      final isImage = p.endsWith('.jpg') || p.endsWith('.jpeg') || p.endsWith('.png');
      if (!isVideo && !isImage) continue;
      try {
        out.add((entity, await entity.stat(), isVideo));
      } catch (e) {
        debugPrint('draft scan: skipped ${entity.path} — $e');
      }
    }
    return out;
  }

  /// Delete an entire order folder, earlier saves in it included.
  Future<bool> deleteOrder(String orderId) async {
    try {
      final folder = await findOrderFolder(orderId);
      if (folder == null) return false;
      final files = [
        await for (final e in folder.list(recursive: true, followLinks: false))
          if (e is File) e.path,
      ];
      for (final path in files) {
        await _removeFromMediaStore(path);
      }
      if (await folder.exists()) await folder.delete(recursive: true);
      if (await folder.exists()) return false;
      final key = baseName(folder.path);
      unawaited(ActivityLogService.log(
        event: 'order_deleted',
        mode: FileNamingService.modeFromFolder(key),
        orderId: FileNamingService.bareOrderIdFromFolder(key),
        extra: {'files': '${files.length}'},
      ));
      return true;
    } catch (e) {
      debugPrint('deleteOrder failed: $e');
      return false;
    }
  }

  /// Delete a single draft file. True when it is gone afterwards.
  Future<bool> deleteDraft(String draftPath) async {
    try {
      final f = File(draftPath);
      if (!await f.exists()) return false;
      // The native side removes the index row AND the file; deleting it again
      // without looking used to throw, and every successful delete was
      // reported as failed.
      await _removeFromMediaStore(draftPath);
      if (await f.exists()) await f.delete();
      return !await f.exists();
    } catch (e) {
      debugPrint('deleteDraft failed: $e');
      return false;
    }
  }

  // ─── Drafts ─────────────────────────────────────────────────────────────

  /// Get or create the drafts folder (sibling of orders/).
  /// Drafts are videos saved before an order ID is assigned — protects
  /// against video loss when user cancels mid-save-flow.
  Future<Directory> getDraftsFolder() async {
    final ordersDir = await _ordersDir();
    final draftsDir = Directory('${ordersDir.parent.path}/drafts');
    if (!await draftsDir.exists()) await draftsDir.create(recursive: true);
    return draftsDir;
  }

  /// Save video to drafts folder immediately. Used in _stopRecording() — the
  /// video file is preserved here even if the user cancels the save flow.
  /// Returns the draft file path. Later, [fileParcel] moves it to the order
  /// folder. [tag] is the parcel's tag ([FileNamingService.newParcelTag]).
  ///
  /// With [finished] off the camera is still writing: the copy may not play,
  /// and only its own file can still become whole. That one stays, for
  /// [recoverOrphanVideos] to fetch once it is.
  Future<String> saveDraftVideo(
    XFile videoFile,
    CaptureMode mode, {
    required String tag,
    bool finished = true,
  }) async {
    final draftsDir = await getDraftsFolder();
    final destPath =
        '${draftsDir.path}/${FileNamingService.draftVideoName(mode, DateTime.now(), tag)}';

    final size = await copyWhole(File(videoFile.path), destPath);
    debugPrint('Draft video saved: $destPath (${_formatBytes(size)})');
    await _scanFile(destPath);
    if (!finished) {
      _sweepLeftSome = true;
      await markRecording(videoFile.path, mode, tag);
      return destPath;
    }
    // That was a copy; the cache original used to be left behind and got
    // "recovered" as a duplicate RECOVERED_ draft on the next launch.
    try {
      await discardCacheOriginal(
        sourcePath: videoFile.path,
        copiedLength: size,
        cacheDir: await getTemporaryDirectory(),
      );
      // One that has grown since stays, and the next start brings it back: it
      // needs its mark then.
      if (!await File(videoFile.path).exists()) {
        unawaited(_changeMarks((marks) => marks.remove(videoFile.path)));
      }
    } catch (_) {/* best effort */}
    return destPath;
  }

  /// Save a photo to drafts/ folder. Used for photos captured BEFORE the
  /// order ID is known (e.g. PK mode front/back shots before video starts).
  /// Returns the draft photo path. Moved to the order later by [fileParcel].
  ///
  /// [tag] ties it to its parcel. [groupAt] is for a photo added to a draft
  /// from before the tags: the file is dated like the draft it belongs to, or
  /// it would be grouped with whatever parcel is being worked on now.
  Future<String> saveDraftPhoto(
    File sourceFile,
    CaptureMode mode,
    PhotoSide side, {
    required String tag,
    DateTime? groupAt,
  }) async {
    final draftsDir = await getDraftsFolder();
    // The name only counts seconds. A photo taken again at once must not land
    // on the one it replaces: that file is about to be deleted.
    var takenAt = DateTime.now();
    late String destPath;
    while (await File(destPath =
            '${draftsDir.path}/${FileNamingService.draftPhotoName(mode, side, takenAt, tag)}')
        .exists()) {
      takenAt = takenAt.add(const Duration(seconds: 1));
    }

    await copyWhole(sourceFile, destPath);
    if (groupAt != null) {
      try {
        await File(destPath).setLastModified(groupAt);
      } catch (_) {/* some cards refuse it; the photo is safe either way */}
    }
    await _scanFile(destPath);
    return destPath;
  }

  // ─── Filing a parcel under its order ───────────────────────────────────

  /// Moves one parcel's draft files into its order folder.
  ///
  /// An order already saved under the same Order ID and mode is set aside
  /// first, complete, in a `previous_<time>/` folder inside it. Until
  /// 2026-12-23 the new video simply replaced the old one.
  ///
  /// The video goes first: if it cannot be moved, nothing has changed and the
  /// error is thrown. A photo that cannot be moved stays in Drafts and is
  /// listed in `failed`; it never holds back the video.
  Future<({String videoPath, Map<PhotoSide, String> photos, List<PhotoSide> failed, String? previous})>
      fileParcel({
    required String orderId,
    required CaptureMode mode,
    required String videoPath,
    required Map<PhotoSide, String> photos,
  }) async {
    if (!await File(videoPath).exists()) throw Exception('Draft video missing: $videoPath');
    final folder = await getOrderFolder(orderId, mode: mode);
    final previous = await _setAsideEarlierTake(folder);

    final String savedVideo;
    try {
      savedVideo = await moveInto(
        videoPath,
        '${folder.path}/${FileNamingService.videoFileName(orderId, mode)}',
      );
    } catch (_) {
      if (previous != null) {
        await _bringBack(previous, folder);
      } else {
        try {
          await folder.delete(); // made just now; only goes when empty
        } catch (_) {/* not empty: then it stays */}
      }
      rethrow;
    }

    final saved = <PhotoSide, String>{};
    final failed = <PhotoSide>[];
    for (final MapEntry(key: side, value: draft) in photos.entries) {
      try {
        saved[side] = await moveInto(
          draft,
          '${folder.path}/${FileNamingService.photoFileName(orderId, mode, side)}',
        );
      } catch (e) {
        debugPrint('photo ${side.name} not filed: $e');
        failed.add(side);
      }
    }
    return (
      videoPath: savedVideo,
      photos: saved,
      failed: failed,
      previous: previous == null ? null : baseName(previous.path),
    );
  }

  /// Moves [from] to [to] — a rename when both are on the same volume (fast,
  /// all or nothing), else copy and delete.
  @visibleForTesting
  Future<String> moveInto(String from, String to) async {
    final src = File(from);
    try {
      await src.rename(to);
    } on FileSystemException {
      await copyWhole(src, to);
      try {
        await _removeFromMediaStore(from);
        if (await src.exists()) await src.delete();
      } catch (_) {/* a leftover draft is harmless */}
    }
    await _scanFile(to);
    return to;
  }

  /// Moves everything an order folder already holds into a new `previous_…`
  /// folder inside it. Null when there was nothing.
  Future<Directory?> _setAsideEarlierTake(Directory folder) async {
    final files = [
      await for (final e in folder.list(followLinks: false))
        if (e is File) e,
    ];
    if (files.isEmpty) return null;
    final base =
        '${folder.path}/${FileNamingService.previousPrefix}${FileNamingService.stamp(DateTime.now())}';
    var previous = Directory(base);
    for (var n = 2; await previous.exists(); n++) {
      previous = Directory('${base}_$n');
    }
    await previous.create();
    try {
      for (final f in files) {
        final to = '${previous.path}/${baseName(f.path)}';
        await f.rename(to);
        if (!to.endsWith('.json')) await _scanFile(to);
      }
    } catch (_) {
      await _bringBack(previous, folder);
      rethrow;
    }
    await _repointMeta(previous, folder.path);
    return previous;
  }

  /// Undoes [_setAsideEarlierTake].
  Future<void> _bringBack(Directory previous, Directory folder) async {
    try {
      await for (final e in previous.list(followLinks: false)) {
        if (e is! File) continue;
        final to = '${folder.path}/${baseName(e.path)}';
        if (!await File(to).exists()) await e.rename(to);
      }
      await _repointMeta(folder, previous.path);
      await previous.delete(); // only when empty
    } catch (e) {
      debugPrint('earlier take left in ${previous.path}: $e');
    }
  }

  /// The `file` entries of a moved meta.json name the folder it came from
  /// ([oldFolder]), where another parcel's files now have the same names.
  Future<void> _repointMeta(Directory folder, String oldFolder) async {
    try {
      await for (final e in folder.list(followLinks: false)) {
        if (e is! File || !e.path.endsWith('_meta.json')) continue;
        Object? walk(Object? v) => switch (v) {
              final Map<String, dynamic> m => m.map((k, x) => MapEntry(k, walk(x))),
              final List<dynamic> l => l.map(walk).toList(),
              final String t when t.startsWith('$oldFolder/') =>
                '${folder.path}${t.substring(oldFolder.length)}',
              _ => v,
            };
        final moved = walk(jsonDecode(await e.readAsString()));
        await replaceFile(e.path, utf8.encode(_metaEncoder.convert(moved)));
      }
    } catch (e) {
      debugPrint('meta paths not updated (non-fatal): $e');
    }
  }

  // ─── Photos ───────────────────────────────────────────────────────────

  /// Save a photo into the order folder, sized and with the date/time burned
  /// in IF the Photo Timestamp setting is on. An existing photo of that side
  /// stays until the new one is completely written. Returns the file path.
  ///
  /// [replaces]: the photo it takes the place of. When that one has another
  /// name and the usual name belongs to a second photo, the new one goes where
  /// the old one was.
  Future<String> savePhoto(
    String orderId,
    XFile photoFile,
    CaptureMode mode,
    PhotoSide side, {
    String? replaces,
  }) async {
    final folder = await getOrderFolder(orderId, mode: mode);
    final usual = '${folder.path}/${FileNamingService.photoFileName(orderId, mode, side)}';
    final destPath =
        replaces != null && await File(replaces).exists() && await File(usual).exists() ? replaces : usual;
    final bytes = await ImageProcessingUtils.processedBytes(
      File(photoFile.path),
      addTimestamp: await CameraSettingsService.getTimestampImage(),
    );
    if (bytes.isEmpty) throw Exception('The new photo is empty');
    await replaceFile(destPath, bytes);
    debugPrint('Photo saved: $destPath (${_formatBytes(bytes.length)})');
    await _scanFile(destPath);
    return destPath;
  }

  // ─── MediaScan ─────────────────────────────────────────────────────────

  /// Refresh MediaStore so file appears in Files app immediately.
  /// Uses MediaScannerConnection which properly indexes files.
  Future<void> _scanFile(String path) async {
    try {
      const channel = MethodChannel('com.repairfully.camera/media_scanner');
      await channel.invokeMethod('scanFile', {'path': path});
    } catch (e) {
      debugPrint('MediaScan failed (non-fatal): $e');
    }
  }

  /// Remove a deleted file from Android MediaStore / Files app index.
  Future<void> _removeFromMediaStore(String path) async {
    try {
      const channel = MethodChannel('com.repairfully.camera/media_scanner');
      await channel.invokeMethod('deleteFile', {'path': path});
    } catch (e) {
      debugPrint('MediaStore delete failed (non-fatal): $e');
    }
  }

  // ─── meta.json ─────────────────────────────────────────────────────────

  static const _metaEncoder = JsonEncoder.withIndent('  ');

  /// Write session data to order's meta.json. [photoTimes]: when each photo
  /// was taken; a photo not named there keeps the time already on record.
  ///
  /// Throws [MetaWriteException] when the file cannot be written — it used to
  /// be swallowed and the order was announced as saved without its AWB,
  /// verdict and remarks.
  Future<void> writeMetaJson(
    CaptureSession session, {
    Map<PhotoSide, DateTime> photoTimes = const {},
  }) async {
    if (session.orderId == null) return;
    final folder = await getOrderFolder(session.orderId!, mode: session.mode);
    final file = File('${folder.path}/${FileNamingService.metaFileName(session.orderId!)}');
    final onRecord = await _metaFileIn(folder, session.orderId!);
    var misnamed = false;

    Map<String, dynamic> existing = {};
    if (onRecord != null) {
      try {
        existing = jsonDecode(await onRecord.readAsString()) as Map<String, dynamic>;
        misnamed = onRecord.path != file.path;
      } catch (e) {
        // Keep the unreadable file: someone may still want what is in it.
        debugPrint('Could not read existing meta.json: $e');
        try {
          await onRecord.rename('${onRecord.path}.corrupt');
        } catch (_) {/* then it is replaced below */}
      }
    } else {
      final account = await _accountOfEarlierTake(folder);
      if (account != null) existing = {'account': account};
    }

    // A photo nothing is on record about: the time of its file, not "now".
    final times = {...photoTimes};
    for (final side in PhotoSide.values) {
      final path = session.photoPathFor(side);
      if (path == null || times.containsKey(side) || _photoTime(existing, session.mode, side) != null) continue;
      try {
        times[side] = await File(path).lastModified();
      } catch (_) {/* then it is dated now */}
    }

    final merged = mergeSession(existing, session, photoTimes: times);
    final bytes = utf8.encode(_metaEncoder.convert(merged));
    try {
      try {
        await replaceFile(file.path, bytes);
      } on FileSystemException {
        // The office PC or a file manager may be holding it for a moment.
        await Future<void>.delayed(const Duration(milliseconds: 250));
        await replaceFile(file.path, bytes);
      }
    } catch (e) {
      debugPrint('Failed to write meta.json: $e');
      unawaited(ActivityLogService.log(
        event: 'meta_failed',
        mode: session.mode,
        orderId: session.orderId,
        awb: session.awb,
        extra: {'error': '$e'},
        details: await _recordOf(folder, merged), // then they are at least there
      ));
      throw MetaWriteException(folder.path, e);
    }
    if (misnamed) {
      try {
        await onRecord!.delete(); // all of it is in the new one
      } catch (_) {/* the new one counts */}
    }
    await ActivityLogService.log(
      event: 'meta_written',
      mode: session.mode,
      orderId: session.orderId,
      awb: session.awb,
      qc: session.verdict?.name,
      qcSub: session.verdict?.logSubReasons(session.subReasons),
      extra: {'folder': folder.path},
      details: await _recordOf(folder, merged),
    );
  }

  /// All that is known about a parcel, for the tracker in the cloud (Samvaad
  /// answers claims from it): its details as in meta.json, but files by name
  /// instead of by path, then the files in its folder and its earlier saves.
  /// No files at all in it: the folder could not be read.
  static Future<Map<String, Object?>> _recordOf(Directory folder, Map<String, dynamic> details) async {
    Object? byName(Object? value) => switch (value) {
          final Map<String, dynamic> m => {
              for (final MapEntry(:key, :value) in m.entries)
                key: key == 'file' && value is String ? baseName(value) : byName(value),
            },
          _ => value,
        };
    final files = <Map<String, Object?>>[];
    final earlier = <String>[];
    var read = true;
    try {
      await for (final e in folder.list(followLinks: false)) {
        final name = baseName(e.path);
        if (e is Directory && name.startsWith(FileNamingService.previousPrefix)) earlier.add(name);
        if (e is! File || name.contains('_meta.json')) continue;
        files.add({
          'name': name,
          'bytes': await fileSize(e.path),
          if (name.toLowerCase().endsWith('.mp4') && !await isPlayableVideo(e.path)) 'plays': false,
        });
      }
    } catch (e) {
      read = false;
      debugPrint('files of ${folder.path} not listed (non-fatal): $e');
    }
    return {
      for (final MapEntry(:key, :value) in details.entries) key: byName(value),
      if (read) 'files': files..sort((a, b) => '${a['name']}'.compareTo('${b['name']}')),
      if (earlier.isNotEmpty) 'earlier_saves': earlier..sort(),
    };
  }

  /// [_recordOf] for saved orders, by folder name. Read in the background.
  Future<Map<String, Map<String, Object?>>> parcelRecords(List<String> folderKeys) async =>
      _readRecordsInBackground((await _ordersDir()).path, folderKeys);

  static Future<Map<String, Map<String, Object?>>> _readRecordsInBackground(String ordersPath, List<String> keys) =>
      Isolate.run(() async {
        final out = <String, Map<String, Object?>>{};
        for (final key in keys) {
          final folder = Directory('$ordersPath/$key');
          try {
            out[key] = await _recordOf(folder, _readDetails(_metaOf(folder)));
          } catch (e) {
            debugPrint('order skipped: ${folder.path} ($e)');
          }
        }
        return out;
      });

  /// The seller account the office PC filled in for an earlier save of the
  /// same order: it holds for the new one too.
  Future<Object?> _accountOfEarlierTake(Directory folder) async {
    try {
      final previous = [
        await for (final e in folder.list(followLinks: false))
          if (e is Directory &&
              baseName(e.path).startsWith(FileNamingService.previousPrefix))
            e,
      ]..sort((a, b) => b.path.compareTo(a.path));
      for (final dir in previous) {
        await for (final e in dir.list(followLinks: false)) {
          if (e is! File || !e.path.endsWith('_meta.json')) continue;
          final meta = jsonDecode(await e.readAsString());
          if (meta is Map && meta['account'] != null) return meta['account'];
        }
      }
    } catch (e) {
      debugPrint('account of the earlier take not read (non-fatal): $e');
    }
    return null;
  }

  /// Read existing meta.json. [folderKey] is the on-disk folder name
  /// (e.g. `407-xxx-RT`). [bareOrderId] is the Amazon order ID used in
  /// filenames (e.g. `407-xxx`). When omitted, [folderKey] is used for both.
  Future<Map<String, dynamic>?> readMetaJson(
    String folderKey, {
    String? bareOrderId,
  }) async {
    try {
      final file = await _metaFileIn(await _orderFolderRef(folderKey), bareOrderId ?? folderKey);
      if (file == null) return null;
      return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    } catch (e) {
      debugPrint('readMetaJson: corrupt meta for $folderKey — $e');
      return null;
    }
  }

  /// The details file in an order folder. When the office PC corrects a wrong
  /// Order ID it renames the folder only: the files inside keep the old one.
  Future<File?> _metaFileIn(Directory folder, String bareOrderId) async {
    final expected = File('${folder.path}/${FileNamingService.metaFileName(bareOrderId)}');
    if (await expected.exists()) return expected;
    if (!await folder.exists()) return null;
    await for (final e in folder.list(followLinks: false)) {
      if (e is File && e.path.endsWith('_meta.json')) return e;
    }
    return null;
  }

  /// Rebuild a [CaptureSession] from order folder + meta.json + filesystem.
  Future<CaptureSession?> sessionFromOrderFolder({
    required String folderKey,
    required String bareOrderId,
    required CaptureMode mode,
  }) async {
    final folder = await findOrderFolder(folderKey);
    if (folder == null) return null;
    final meta = await readMetaJson(folderKey, bareOrderId: bareOrderId);

    // Of a file named by the details only the NAME counts. The folder written
    // there is the one of that day; once the Order ID was corrected it can be
    // another parcel's, whose photos an edit here used to delete.
    Future<String?> inThisFolder(Object? stored) async {
      if (stored is! String || stored.isEmpty) return null;
      final path = '${folder.path}/${baseName(stored)}';
      return await File(path).exists() ? path : null;
    }

    String? videoPath;
    DateTime? videoStartedAt;
    DateTime? videoStoppedAt;
    int? videoDurationSeconds;
    // Read with care: the office PC writes into this file as well.
    if (meta?['video'] case final Map<dynamic, dynamic> v) {
      videoPath = await inThisFolder(v['file']);
      videoStartedAt = DateTime.tryParse('${v['started_at']}');
      videoStoppedAt = DateTime.tryParse('${v['stopped_at']}');
      if (v['duration_seconds'] case final num seconds) videoDurationSeconds = seconds.toInt();
    }
    if (videoPath == null) {
      for (final entity in folder.listSync(followLinks: false)) {
        if (entity is File && entity.path.toLowerCase().endsWith('.mp4')) {
          videoPath = entity.path;
          break;
        }
      }
    }

    Future<String?> resolvePhoto(PhotoSide side) async {
      final path = await inThisFolder(_photoEntry(meta, mode, side)?['file']) ??
          await inThisFolder(FileNamingService.photoFileName(bareOrderId, mode, side));
      if (path != null) return path;
      for (final e in folder.listSync(followLinks: false)) {
        if (e is File && FileNamingService.photoSideOf(baseName(e.path)) == side) return e.path;
      }
      return null;
    }

    QCVerdict? verdict;
    for (final v in QCVerdict.values) {
      if (v.name == meta?['verdict']) verdict = v;
    }

    final subReasons = <QCSubReason>[];
    final subReasonNames = meta?['qc_sub_reasons'];
    if (subReasonNames is List) {
      for (final name in subReasonNames) {
        for (final r in QCSubReason.values) {
          if (r.name == name) {
            subReasons.add(r);
            break;
          }
        }
      }
    }

    // Without a record of it: when the folder was last written, not "now".
    final sessionStartedAt = DateTime.tryParse('${meta?['session_started_at']}') ??
        videoStoppedAt ??
        (await folder.stat()).modified;

    return CaptureSession(
      orderId: bareOrderId,
      awb: meta?['awb']?.toString(),
      mode: mode,
      remarks: meta?['remarks']?.toString(),
      sessionStartedAt: sessionStartedAt,
      videoStartedAt: videoStartedAt,
      videoStoppedAt: videoStoppedAt,
      videoDurationSeconds: videoDurationSeconds,
      videoPath: videoPath,
      frontPhotoPath: await resolvePhoto(PhotoSide.front),
      backPhotoPath: await resolvePhoto(PhotoSide.back),
      labelPhotoPath: await resolvePhoto(PhotoSide.label),
      contentsPhotoPath: await resolvePhoto(PhotoSide.contents),
      serialPhotoPath: await resolvePhoto(PhotoSide.serial),
      verdict: verdict,
      subReasons: subReasons,
      productTitle: meta?['product_title']?.toString(),
    );
  }

  static Map<dynamic, dynamic>? _photoEntry(Map<String, dynamic>? meta, CaptureMode mode, PhotoSide side) {
    if (meta?['photos'] case final Map<dynamic, dynamic> photos) {
      if (photos[mode.name] case final Map<dynamic, dynamic> ofMode) {
        if (ofMode[side.name] case final Map<dynamic, dynamic> entry) return entry;
      }
    }
    return null;
  }

  static DateTime? _photoTime(Map<String, dynamic>? meta, CaptureMode mode, PhotoSide side) =>
      DateTime.tryParse('${_photoEntry(meta, mode, side)?['captured_at']}');

  /// When the photo [path] was taken: the time on record, if the record ([meta],
  /// read as [before]) is about this very file, else the file's own.
  static Future<DateTime> _takenAt(
    Map<String, dynamic>? meta,
    CaptureSession before,
    PhotoSide side,
    String path,
  ) async {
    final onRecord = before.photoPathFor(side);
    return (onRecord != null && baseName(onRecord) == baseName(path)
            ? _photoTime(meta, before.mode, side)
            : null) ??
        await File(path).lastModified();
  }

  /// Replace, add or remove one photo in a saved order. Rewrites meta.json.
  ///
  /// The old photo is only deleted once the new one is safely written; a
  /// failure leaves the order as it was. True = done; when only meta.json
  /// could not be written it throws [MetaWriteException].
  ///
  /// [photoPath]: the photo that was tapped. A folder can hold two of the same
  /// [side], when files of a misread Order ID were put into it by hand.
  Future<bool> updateOrderPhoto({
    required String folderKey,
    required String bareOrderId,
    required CaptureMode mode,
    required PhotoSide side,
    XFile? newPhoto,
    bool remove = false,
    String? photoPath,
  }) async {
    if (!remove && newPhoto == null) return false;
    Future<CaptureSession?> load() =>
        sessionFromOrderFolder(folderKey: folderKey, bareOrderId: bareOrderId, mode: mode);
    final CaptureSession session;
    final String? oldPath;
    final times = <PhotoSide, DateTime>{};
    try {
      final meta = await readMetaJson(folderKey, bareOrderId: bareOrderId);
      final before = await load();
      if (before == null) return false;
      oldPath = photoPath ?? before.photoPathFor(side);
      final newPath = remove ? null : await savePhoto(bareOrderId, newPhoto!, mode, side, replaces: oldPath);
      if (oldPath != null && oldPath != newPath) {
        await _removeFromMediaStore(oldPath);
        final old = File(oldPath);
        if (await old.exists()) await old.delete();
      }
      // As the folder is now: once a photo is removed, a second one of that
      // side takes its place.
      session = await load() ?? before;
      final now = session.photoPathFor(side);
      if (now != null) {
        times[side] = newPath != null && baseName(newPath) == baseName(now)
            ? DateTime.now()
            : await _takenAt(meta, before, side, now);
      }
    } catch (e) {
      debugPrint('updateOrderPhoto failed: $e');
      return false;
    }
    await writeMetaJson(session, photoTimes: times);
    unawaited(ActivityLogService.log(
      event: 'photo_changed',
      mode: mode,
      orderId: bareOrderId,
      extra: {
        'side': side.name,
        'action': remove ? 'removed' : (oldPath == null ? 'added' : 'replaced'),
      },
    ));
    return true;
  }

  /// Gives the photo tagged [from] the tag [to]. If another photo has that tag
  /// already the two are swapped, so none is ever lost. False = nothing
  /// changed. [photoPath]: see [updateOrderPhoto].
  Future<bool> retagOrderPhoto({
    required String folderKey,
    required String bareOrderId,
    required CaptureMode mode,
    required PhotoSide from,
    required PhotoSide to,
    String? photoPath,
  }) async {
    if (from == to) return false;
    Future<CaptureSession?> load() =>
        sessionFromOrderFolder(folderKey: folderKey, bareOrderId: bareOrderId, mode: mode);
    final meta = await readMetaJson(folderKey, bareOrderId: bareOrderId);
    final before = await load();
    final folder = await findOrderFolder(folderKey);
    final fromPath = photoPath ?? before?.photoPathFor(from);
    if (before == null || folder == null || fromPath == null) return false;

    final toPath = '${folder.path}/${FileNamingService.photoFileName(bareOrderId, mode, to)}';
    // Whatever has the new name already is the one to swap with, also when the
    // details name another photo for that side.
    final otherPath = await File(toPath).exists() ? toPath : before.photoPathFor(to);
    // The time goes with the picture, not with the tag.
    final takenAt = <String, DateTime>{};
    try {
      takenAt[baseName(toPath)] = await _takenAt(meta, before, from, fromPath);
      if (otherPath != null) takenAt[baseName(fromPath)] = await _takenAt(meta, before, to, otherPath);

      // Still a photo by its name, so an app killed right here does not hide it.
      final name = fromPath.substring(0, fromPath.lastIndexOf('.'));
      var parked = '$name.swap.jpg';
      for (var n = 2; await File(parked).exists(); n++) {
        parked = '$name.swap$n.jpg';
      }
      await File(fromPath).rename(parked);
      try {
        if (otherPath != null) await File(otherPath).rename(fromPath);
        try {
          await File(parked).rename(toPath);
        } catch (_) {
          if (otherPath != null) await File(fromPath).rename(otherPath);
          rethrow;
        }
      } catch (_) {
        await File(parked).rename(fromPath);
        rethrow;
      }
    } catch (e) {
      debugPrint('retagOrderPhoto failed: $e');
      return false;
    }
    await _scanFile(fromPath);
    await _scanFile(toPath);

    final session = (await load() ?? before).withPhotoSide(to, toPath);
    await writeMetaJson(session, photoTimes: {
      for (final side in [from, to])
        if (session.photoPathFor(side) case final String path)
          side: takenAt[baseName(path)] ?? await _takenAt(meta, before, side, path),
    });
    unawaited(ActivityLogService.log(
      event: 'photo_changed',
      mode: mode,
      orderId: bareOrderId,
      extra: {'side': from.name, 'action': 'moved to ${to.name}'},
    ));
    return true;
  }

  /// Update saved order metadata — order ID, AWB, RT QC verdict (+ its
  /// sub-reason), capture timestamp. Renames folder + files when order ID
  /// changes. Returns new folder path.
  ///
  /// [awb] null leaves the stored AWB alone, '' clears it.
  ///
  /// [subReasons] null leaves the stored sub-reason alone — unless [verdict]
  /// changes the main reason, in which case only a sub-reason that belongs to
  /// the NEW main reason survives ([QCVerdict.keepValidSubReasons]). So
  /// turning DAMAGED into DIFFERENT never leaves "heavily damaged" behind, and
  /// OK / DAMAGED + DIFFERENT end up with none.
  Future<String> updateOrderMetadata({
    required String folderKey,
    required String newBareOrderId,
    String? awb,
    QCVerdict? verdict,
    List<QCSubReason>? subReasons,
    DateTime? newSessionStartedAt,
    String? remarks,
  }) async {
    // Spaces between the digits of a typed / spoken id become the real shape,
    // never underscores in the folder name (OrderIdFormat.clean).
    final trimmed = OrderIdFormat.clean(newBareOrderId);
    if (trimmed.isEmpty) {
      throw ArgumentError('Order ID is required');
    }

    final mode = FileNamingService.modeFromFolder(folderKey);
    if (mode == null) {
      throw StateError('Invalid order folder: $folderKey');
    }

    final oldBareId = FileNamingService.bareOrderIdFromFolder(folderKey);
    final safeNewId = trimmed.replaceAll(RegExp(r'[^\w\-.]'), '_');
    final newFolderKey = FileNamingService.orderFolderName(trimmed, mode);

    final oldFolder = await findOrderFolder(folderKey);
    if (oldFolder == null) {
      throw StateError('Order folder not found');
    }

    if (folderKey != newFolderKey) {
      final ordersDir = await _ordersDir();
      if (Directory('${ordersDir.path}/$newFolderKey').existsSync()) {
        throw StateError('Order already exists for ${mode.name.toUpperCase()} mode');
      }
    }

    var targetFolder = oldFolder;
    final renamed = <(String from, String to)>[];
    try {
      // Also without a new Order ID: see [_metaFileIn].
      for (final entity in oldFolder.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = baseName(entity.path);
        final side = FileNamingService.photoSideOf(name);
        final newName = name.toLowerCase().endsWith('.mp4')
            ? FileNamingService.videoFileName(safeNewId, mode)
            : name.endsWith('_meta.json')
                ? FileNamingService.metaFileName(safeNewId)
                : side == null
                    ? name
                    : FileNamingService.photoFileName(safeNewId, mode, side);
        final to = '${oldFolder.path}/$newName';
        // Taken: a second video, say, that somebody put there by hand. It would
        // replace the first one.
        if (newName == name || File(to).existsSync()) continue;
        await entity.rename(to);
        renamed.add((entity.path, to));
      }
      if (folderKey != newFolderKey) {
        final newPath = '${(await _ordersDir()).path}/$newFolderKey';
        await oldFolder.rename(newPath);
        targetFolder = Directory(newPath);
      }
    } catch (_) {
      // Not half under the old Order ID and half under the new one.
      for (final (from, to) in renamed.reversed) {
        try {
          await File(to).rename(from);
        } catch (e) {
          debugPrint('could not undo the rename of $to: $e');
        }
      }
      rethrow;
    }
    if (targetFolder.path != oldFolder.path) {
      for (final e in targetFolder.listSync(followLinks: false)) {
        if (e is! Directory) continue;
        await _repointMeta(e, '${oldFolder.path}/${baseName(e.path)}');
      }
    }

    final session = await sessionFromOrderFolder(
      folderKey: newFolderKey,
      bareOrderId: safeNewId,
      mode: mode,
    );
    if (session == null) {
      throw StateError('Failed to reload order after update');
    }

    final previousStartedAt = session.sessionStartedAt;
    final newVerdict = mode == CaptureMode.rt ? (verdict ?? session.verdict) : session.verdict;
    // Untouched legacy data stays as it is; sub-reasons are only reconciled
    // when this edit changed the main reason or picked a sub-reason itself.
    final reconcileSubs = newVerdict != null &&
        mode == CaptureMode.rt &&
        (subReasons != null || newVerdict != session.verdict);
    final updated = session.copyWith(
      orderId: safeNewId,
      awb: awb?.trim() ?? session.awb,
      verdict: newVerdict,
      subReasons: reconcileSubs
          ? newVerdict.keepValidSubReasons(subReasons ?? session.subReasons)
          : null,
      sessionStartedAt: newSessionStartedAt,
      // null leaves the stored remarks alone; '' clears them.
      remarks: remarks ?? session.remarks,
    );
    await writeMetaJson(updated);

    await ActivityLogService.log(
      event: 'order_metadata_updated',
      mode: mode,
      orderId: safeNewId,
      awb: (updated.awb ?? '').isEmpty ? null : updated.awb,
      qc: updated.verdict?.name,
      qcSub: updated.verdict?.logSubReasons(updated.subReasons),
      extra: {
        'folder': targetFolder.path,
        'previousId': oldBareId,
        if (newSessionStartedAt != null) ...{
          'previousTimestamp': previousStartedAt.toIso8601String(),
          'newTimestamp': updated.sessionStartedAt.toIso8601String(),
        },
      },
    );

    return targetFolder.path;
  }

  /// Merge partial session into existing meta.
  @visibleForTesting
  Map<String, dynamic> mergeSession(
    Map<String, dynamic> existing,
    CaptureSession session, {
    Map<PhotoSide, DateTime> photoTimes = const {},
  }) {
    final mode = session.mode.name.toUpperCase();

    final merged = Map<String, dynamic>.from(existing);
    merged['order_id'] = session.orderId ?? existing['order_id'];
    // Null = not touched; '' = the operator cleared it.
    final awb = session.awb?.trim();
    merged['awb'] = awb == null ? existing['awb'] : (awb.isEmpty ? null : awb);
    merged['mode'] = mode;
    // "account" section: a placeholder for the office-PC script to fill in.
    // Whatever is already there (the script's value) is never overwritten.
    merged['account'] ??= CaptureSession.accountPlaceholder;
    // Remarks: the free-text note on what actually differs. Blank clears it.
    final remarks = session.remarks?.trim();
    if (remarks != null) {
      if (remarks.isEmpty) {
        merged.remove('remarks');
      } else {
        merged['remarks'] = remarks;
      }
    }
    merged['session_started_at'] = session.sessionStartedAt.toIso8601String();
    merged['app_version'] = CaptureSession.appVersion;
    merged['storage_key'] = FileNamingService.orderFolderName(
      session.orderId!,
      session.mode,
    );

    if (session.videoPath != null) {
      merged['video'] = {
        'started_at': session.videoStartedAt?.toIso8601String(),
        'stopped_at': session.videoStoppedAt?.toIso8601String(),
        'duration_seconds': session.videoDurationSeconds,
        'file': session.videoPath,
        'mode': mode,
      };
    }

    // `captured_at` is when the photo was taken. It used to be the time of the
    // save, and every later edit of the order moved all of them to "now".
    final photos = existing['photos'] is Map
        ? Map<String, dynamic>.from(existing['photos'] as Map<dynamic, dynamic>)
        : <String, dynamic>{};
    photos[session.mode.name] = {
      for (final side in const [
        PhotoSide.front,
        PhotoSide.back,
        PhotoSide.label,
        PhotoSide.contents,
        PhotoSide.serial,
      ])
        if (session.photoPathFor(side) case final String path)
          side.name: {
            'captured_at':
                (photoTimes[side] ?? _photoTime(existing, session.mode, side) ?? DateTime.now())
                    .toIso8601String(),
            'file': path,
          },
    };
    merged['photos'] = photos;

    if (session.verdict != null) {
      merged['verdict'] = session.verdict!.name;
      merged['qc_reason_label'] = session.verdict!.label;
      merged['claim_trigger'] = session.verdict!.triggersClaim;

      // Sub-reason was being picked in the verdict sheet, carried all the way
      // into this CaptureSession, and then dropped silently right here — meta
      // files never had it even though the whole flow upstream behaved as if
      // they would. Amazon's SAFE-T claim-form wording is included alongside
      // the raw enum names, same as qc_reason_label above, for direct use
      // when filing a claim without decoding anything.
      //
      // Written WITH the verdict and replaced with it: the main reason and its
      // sub-reason always describe the same decision. An empty list removes
      // the keys instead of leaving an earlier verdict's sub-reason behind
      // (DAMAGED edited to OK used to keep "heavily damaged").
      if (session.subReasons.isNotEmpty) {
        merged['qc_sub_reasons'] = session.subReasons.map((r) => r.name).toList();
        merged['qc_sub_reason_labels'] = session.subReasons.map((r) => r.label).toList();
      } else {
        merged.remove('qc_sub_reasons');
        merged.remove('qc_sub_reason_labels');
      }
    }

    if (session.productTitle != null) {
      merged['product_title'] = session.productTitle;
    }

    return merged;
  }

  /// Format bytes to human readable string
  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// The video and photos are in the order folder, but meta.json (AWB, verdict,
/// remarks, times) could not be written.
class MetaWriteException implements Exception {
  final String folderPath;
  final Object cause;
  const MetaWriteException(this.folderPath, this.cause);

  @override
  String toString() => 'The details of this order could not be saved ($cause)';
}
