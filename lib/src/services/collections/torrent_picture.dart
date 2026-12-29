/*
 * What a picture looks like, in 64 bits: two pictures of the same thing, at any
 * size, format or quality, differ in a few of them. For finding a picture in
 * the torrents an archive answers for (plan-three-archives.md 7).
 *
 * A difference hash: the picture as 9 by 8 grey dots, one bit for each dot that
 * is brighter than the one beside it. Kept as sixteen hexadecimal digits, so it
 * is the same on every platform.
 */
library;

import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Bits that may differ for two pictures to be shown as alike.
const int kPictureAlike = 10;

/// The hash of the picture in [bytes] (JPEG, PNG, WebP...), or null when it is
/// none, or one plain colour, which looks like every other plain one.
String? pictureHash(Uint8List bytes) {
  try {
    final p = img.decodeImage(bytes);
    if (p == null) return null;
    final s = img.copyResize(p, width: 9, height: 8, interpolation: img.Interpolation.average);
    var hi = 0, lo = 0, ones = 0;
    for (var y = 0; y < 8; y++) {
      for (var x = 0; x < 8; x++) {
        final a = s.getPixel(x, y).luminance, b = s.getPixel(x + 1, y).luminance;
        final bit = a > b ? 1 : 0;
        ones += bit;
        if (y < 4) {
          hi = (hi * 2 + bit) & 0xFFFFFFFF;
        } else {
          lo = (lo * 2 + bit) & 0xFFFFFFFF;
        }
      }
    }
    if (ones < 4 || ones > 60) return null;
    return hi.toRadixString(16).padLeft(8, '0') + lo.toRadixString(16).padLeft(8, '0');
  } catch (_) {
    return null;
  }
}

/// [pictureHash] of each of [pictures], on whatever thread calls it.
List<String?> pictureHashes(List<Uint8List> pictures) => [for (final p in pictures) pictureHash(p)];

bool isPictureHash(String s) => RegExp(r'^[0-9a-f]{16}$').hasMatch(s);

/// How many of the 64 bits differ.
int pictureDistance(String a, String b) {
  var n = 0;
  for (var i = 0; i < 16; i += 8) {
    var x = int.parse(a.substring(i, i + 8), radix: 16) ^ int.parse(b.substring(i, i + 8), radix: 16);
    while (x != 0) {
      x &= x - 1;
      n++;
    }
  }
  return n;
}
