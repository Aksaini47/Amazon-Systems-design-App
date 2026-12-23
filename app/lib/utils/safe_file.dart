import 'dart:io';
import 'dart:typed_data';

/// Writes [bytes] to [path] so that a crash, a dead battery or a full disk in
/// the middle never leaves a half-written file where a good one was: the new
/// content goes to a `.tmp` next to it, which then takes its place in one step.
Future<void> replaceFile(String path, List<int> bytes) async {
  final file = File(path);
  final tmp = File('$path.tmp');
  Future<void> dropTmp() async {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {/* swept with the drafts later */}
  }

  try {
    await tmp.writeAsBytes(bytes, flush: true);
  } on FileSystemException {
    await dropTmp();
    // No room, most likely. The file that is there stays untouched: writing
    // into it empties it first, and then nothing could be put back either.
    if (await file.exists()) rethrow;
  }
  try {
    await tmp.rename(path);
    return;
  } on FileSystemException {
    await dropTmp();
  }

  // A volume that refuses the temp name or the rename: write in place (the
  // room of the `.tmp` is free again), and put the old content back if that
  // fails too.
  final old = await file.exists() ? await file.readAsBytes() : null;
  try {
    await file.writeAsBytes(bytes, flush: true);
  } catch (_) {
    if (old != null) {
      try {
        await file.writeAsBytes(old, flush: true);
      } catch (_) {/* nothing more can be done here */}
    }
    rethrow;
  }
}

/// Copies [from] to [to] and makes sure all of it arrived; returns its size.
/// A copy that fails halfway (full card) is removed again, so half a video
/// never passes for the real one.
Future<int> copyWhole(File from, String to) async {
  final copy = File(to);
  try {
    final size = await from.length();
    await from.copy(to);
    if (await copy.length() != size) throw FileSystemException('Copy is incomplete', to);
    await _toDisk(copy);
    return size;
  } catch (_) {
    try {
      // Never the only one left.
      if (await from.exists() && await copy.exists()) await copy.delete();
    } catch (_) {/* reported below anyway */}
    rethrow;
  }
}

/// Waits until [file] is really on the disk. The original is deleted right
/// after a copy; without this a battery that dies then could take both.
Future<void> _toDisk(File file) async {
  try {
    final f = await file.open(mode: FileMode.append);
    try {
      await f.flush();
    } finally {
      await f.close();
    }
  } catch (_) {/* not every card can; the copy is complete either way */}
}

/// How big the file is; 0 when it is not there.
Future<int> fileSize(String path) async {
  try {
    return await File(path).length();
  } catch (_) {
    return 0;
  }
}

/// Last part of a path: the file or folder name.
String baseName(String path) => path.substring(path.lastIndexOf(RegExp(r'[\\/]')) + 1);

/// Less than this is no video of a parcel.
const minVideoBytes = 50000;

/// Big enough to show something, and it plays.
Future<bool> isUsableVideo(String path) async => await fileSize(path) >= minVideoBytes && await isPlayableVideo(path);

/// False when an MP4 has no index (`moov`), which the camera writes last: the
/// recording was cut off by a crash or an empty battery and plays nowhere.
/// True when it is complete, or when that cannot be told.
Future<bool> isPlayableVideo(String path) async =>
    await _readMp4(path, (f, end) async => (await _boxes(f, 0, end, 'moov')).isNotEmpty) ?? true;

/// How long the picture of an MP4 runs, or null when that cannot be told. The
/// sound does not count: it goes on when the camera is gone.
Future<Duration?> videoLength(String path) => _readMp4(path, (f, end) async {
      for (final moov in await _boxes(f, 0, end, 'moov')) {
        for (final track in await _boxes(f, moov.from, moov.to, 'trak')) {
          for (final media in await _boxes(f, track.from, track.to, 'mdia')) {
            final kind = await _boxes(f, media.from, media.to, 'hdlr');
            final head = await _boxes(f, media.from, media.to, 'mdhd');
            if (kind.isEmpty || head.isEmpty) continue;
            await f.setPosition(kind.first.from + 8);
            if (String.fromCharCodes(await f.read(4)) != 'vide') continue;
            await f.setPosition(head.first.from);
            final data = ByteData.sublistView(await f.read(32));
            final long = data.getUint8(0) == 1; // 64-bit dates and length
            final perSecond = data.getUint32(long ? 20 : 12);
            final length = long ? data.getUint64(24) : data.getUint32(16);
            return Duration(milliseconds: length * 1000 ~/ perSecond);
          }
        }
      }
      return null;
    });

Future<T?> _readMp4<T>(String path, Future<T?> Function(RandomAccessFile f, int end) read) async {
  RandomAccessFile? f;
  try {
    f = await File(path).open();
    return await read(f, await f.length());
  } catch (_) {
    return null;
  } finally {
    await f?.close();
  }
}

/// Where the contents of the [type] boxes between [at] and [end] are. An MP4 is
/// a row of boxes, each with its length and type in front; the looking ends at
/// one whose length was never filled in.
Future<List<({int from, int to})>> _boxes(RandomAccessFile f, int at, int end, String type) async {
  final found = <({int from, int to})>[];
  while (at + 8 <= end) {
    await f.setPosition(at);
    final head = await f.read(16);
    final data = ByteData.sublistView(head);
    var size = data.getUint32(0);
    final long = size == 1 && head.length == 16;
    if (long) size = data.getUint64(8);
    if (size < 8) break;
    if (String.fromCharCodes(head, 4, 8) == type) found.add((from: at + (long ? 16 : 8), to: at + size));
    at += size;
  }
  return found;
}
