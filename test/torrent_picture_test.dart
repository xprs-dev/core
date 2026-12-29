import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_picture.dart';

img.Image scene(int seed, {int w = 640, int h = 480}) {
  final r = Random(seed), p = img.Image(width: w, height: h);
  img.fill(p, color: img.ColorRgb8(40 + r.nextInt(60), 60, 80));
  for (var i = 0; i < 12; i++) {
    img.fillCircle(p,
        x: r.nextInt(w), y: r.nextInt(h), radius: 30 + r.nextInt(h ~/ 4),
        color: img.ColorRgb8(r.nextInt(256), r.nextInt(256), r.nextInt(256)));
  }
  return p;
}

void main() {
  test('the same picture small, as a JPEG and a little darker is alike', () {
    final a = pictureHash(img.encodePng(scene(1)))!;
    final small = img.copyResize(scene(1), width: 160);
    final b = pictureHash(img.encodeJpg(small, quality: 55))!;
    final dark = pictureHash(img.encodeJpg(img.adjustColor(scene(1), brightness: 0.8), quality: 80))!;
    expect(isPictureHash(a), isTrue);
    expect(pictureDistance(a, b), lessThanOrEqualTo(kPictureAlike));
    expect(pictureDistance(a, dark), lessThanOrEqualTo(kPictureAlike));
  });

  test('other pictures are not', () {
    final h = [for (var i = 0; i < 12; i++) pictureHash(img.encodePng(scene(i, w: 320, h: 240)))!];
    for (var i = 0; i < h.length; i++) {
      for (var j = i + 1; j < h.length; j++) {
        expect(pictureDistance(h[i], h[j]), greaterThan(kPictureAlike), reason: '$i and $j');
      }
    }
  });

  test('one plain colour, and what is no picture, have none', () {
    final p = img.Image(width: 64, height: 64);
    img.fill(p, color: img.ColorRgb8(9, 9, 9));
    expect(pictureHash(img.encodePng(p)), isNull);
    expect(pictureHash(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('bits', () {
    expect(pictureDistance('0000000000000000', 'ffffffffffffffff'), 64);
    expect(pictureDistance('0000000000000001', '0000000000000000'), 1);
  });
}
