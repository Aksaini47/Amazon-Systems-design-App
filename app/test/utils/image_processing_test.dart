import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:repairfully_camera/utils/image_processing.dart';
import 'package:repairfully_camera/utils/safe_file.dart';

/// What happens to the pixels of an evidence photo.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Left half red, right half blue.
  img.Image picture(int w, int h) {
    final i = img.Image(width: w, height: h);
    img.fill(i, color: img.ColorRgb8(20, 20, 220));
    img.fillRect(i, x1: 0, y1: 0, x2: w ~/ 2 - 1, y2: h - 1, color: img.ColorRgb8(220, 20, 20));
    return i;
  }

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('rf_img_'));
  tearDown(() => dir.deleteSync(recursive: true));

  File file(img.Image image, [String name = 'a.jpg']) =>
      File('${dir.path}/$name')..writeAsBytesSync(img.encodeJpg(image));

  test('a photo that is already right is not re-encoded', () {
    final bytes = img.encodeJpg(picture(600, 800));
    expect(identical(ImageProcessingUtils.reshape(bytes, null, 1500), bytes), isTrue);
    expect(identical(ImageProcessingUtils.reshape(bytes, 3 / 4, 1500), bytes), isTrue);
  });

  test('cut to the chosen ratio around the middle, then shrunk', () {
    final out = img.decodeJpg(ImageProcessingUtils.reshape(img.encodeJpg(picture(1800, 3200)), 3 / 4, 1500))!;
    expect((out.width, out.height), (1125, 1500));
    expect(out.getPixel(10, 700).r, greaterThan(180), reason: 'left is still red');
    expect(out.getPixel(1110, 700).b, greaterThan(180), reason: 'right is still blue');
  });

  test('a photo the camera stored lying down comes out upright', () {
    final lying = picture(1600, 900)..exif.imageIfd.orientation = 6;
    final out = img.decodeJpg(ImageProcessingUtils.reshape(img.encodeJpg(lying), 9 / 16, 1500))!;
    expect(out.height, greaterThan(out.width));
  });

  test('something that is no photo is left as it is', () {
    final junk = File('${dir.path}/j.jpg')..writeAsBytesSync([1, 2, 3]);
    expect(ImageProcessingUtils.reshape(junk.readAsBytesSync(), 3 / 4, 1500), [1, 2, 3]);
  });

  test('the time goes on in the right colours and only in its corner', () async {
    final f = file(picture(900, 1200));
    await ImageProcessingUtils.processPhoto(f, addTimestamp: true, takenAt: DateTime(2026, 12, 23, 14, 5, 10));
    final out = img.decodeJpg(f.readAsBytesSync())!;
    expect((out.width, out.height), (900, 1200));
    final left = out.getPixel(100, 300);
    final right = out.getPixel(800, 300);
    expect(left.r, greaterThan(180));
    expect(left.b, lessThan(60));
    expect(right.b, greaterThan(180));
    expect(right.r, lessThan(60));
    // Green only at the bottom left, where the time is.
    int greens(int x0, int y0, int x1, int y1) {
      var n = 0;
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          final p = out.getPixel(x, y);
          if (p.g > 150 && p.r < 120 && p.b < 120) n++;
        }
      }
      return n;
    }

    expect(greens(20, 1070, 450, 1110), greaterThan(50));
    expect(greens(0, 0, 900, 1000), 0);
    expect(dir.listSync(), hasLength(1), reason: 'no .tmp left behind');
  });

  test('replaceFile puts the new content in, or leaves the old', () async {
    final f = File('${dir.path}/x.json')..writeAsStringSync('old');
    await replaceFile(f.path, 'new'.codeUnits);
    expect(f.readAsStringSync(), 'new');
    await expectLater(replaceFile('${dir.path}/no/such/x.json', const [1]), throwsA(isA<FileSystemException>()));
    expect(dir.listSync(), hasLength(1));
  });
}
