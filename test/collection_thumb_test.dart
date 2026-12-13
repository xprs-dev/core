// A torrent's thumbnails (collection_thumb.dart): the one EXIF carries taken
// as it is when it is good, else the picture decoded and scaled down.
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_thumb.dart';

/// A JPEG of [w]x[h] whose EXIF carries [thumb] (IFD1) and [orientation].
Uint8List jpegWithExif(int w, int h, Uint8List thumb, {int orientation = 1}) {
  final main = img.encodeJpg(img.Image(width: w, height: h), quality: 50);
  // TIFF, little-endian: header, IFD0 (orientation), IFD1 (offset, length).
  final t = BytesBuilder();
  void u16(int v) => t.add([v & 255, v >> 8]);
  void u32(int v) => t.add([v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24]);
  t.add([0x49, 0x49]);
  u16(42);
  u32(8);
  // IFD0 at 8: one entry, then the next IFD's offset.
  u16(1);
  u16(0x0112);
  u16(3);
  u32(1);
  u16(orientation);
  u16(0);
  const ifd1 = 8 + 2 + 12 + 4;
  u32(ifd1);
  // IFD1: two entries, no next.
  u16(2);
  const data = ifd1 + 2 + 24 + 4;
  u16(0x0201);
  u16(4);
  u32(1);
  u32(data);
  u16(0x0202);
  u16(4);
  u32(1);
  u32(thumb.length);
  u32(0);
  t.add(thumb);
  final tiff = t.toBytes();
  final app1 = BytesBuilder()
    ..add([0xFF, 0xE1])
    ..add([(tiff.length + 8) >> 8, (tiff.length + 8) & 255])
    ..add([0x45, 0x78, 0x69, 0x66, 0, 0])
    ..add(tiff);
  return Uint8List.fromList([...main.sublist(0, 2), ...app1.toBytes(), ...main.sublist(2)]);
}

void main() {
  test('a camera photo: its EXIF thumbnail, as it is, nothing decoded', () {
    final thumb = img.encodeJpg(img.Image(width: 160, height: 120), quality: 70);
    final photo = jpegWithExif(4000, 3000, thumb);
    final got = collectionThumbFromExif(photo)!;
    expect(got.jpg, thumb);
    expect([got.width, got.height], [160, 120]);
  });

  test('turned as EXIF says', () {
    final thumb = img.encodeJpg(img.Image(width: 160, height: 120), quality: 70);
    final got = collectionThumbFromExif(jpegWithExif(4000, 3000, thumb, orientation: 6))!;
    expect([got.width, got.height], [120, 160]);
  });

  test('one of another shape (bars) or too small is not taken', () {
    final bars = img.encodeJpg(img.Image(width: 160, height: 120), quality: 70);
    expect(collectionThumbFromExif(jpegWithExif(1920, 1080, bars)), isNull);
    final tiny = img.encodeJpg(img.Image(width: 80, height: 60), quality: 70);
    expect(collectionThumbFromExif(jpegWithExif(800, 600, tiny)), isNull);
    expect(collectionThumbFromExif(img.encodeJpg(img.Image(width: 50, height: 50))), isNull);
  });

  test('decoded and scaled down otherwise; a broken file is no thumbnail', () {
    final got = collectionThumbOf(img.encodePng(img.Image(width: 900, height: 600)))!;
    expect([got.width, got.height], [320, 213]);
    expect(img.decodeJpg(got.jpg), isNotNull);
    expect(collectionThumbOf(Uint8List.fromList([1, 2, 3])), isNull);
    expect(collectionThumbable('a/B.JPG'), isTrue);
    expect(collectionThumbable('a/b.txt'), isFalse);
  });
}
