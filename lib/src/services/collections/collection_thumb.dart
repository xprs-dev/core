/*
 * A torrent's thumbnails (plan-collections §2f): one small JPEG per picture,
 * kept in the collection's own zx archive (`zx_media`, kind `thumbnail`,
 * keyed by the picture's SHA-256), so whoever holds the catalog holds them:
 * the owner, every follower, and the station a browser asks.
 *
 * Pure: bytes in, bytes out, nothing of the isolate it runs on. The job's
 * worker calls it (collection_job_io.dart), never the isolate that draws
 * (architecture.md §2, performance.md §8.1).
 *
 * A camera's JPEG carries its own thumbnail in EXIF (160x120 or larger): it
 * is taken as it is when it is big enough and has the picture's shape, so
 * most photos cost a read of their first 128 KiB and no decode. Anything
 * else is decoded whole (package:image) and scaled down.
 */
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Longest side of a thumbnail: a tile in a grid, a row's picture.
const int collectionThumbSide = 320;

/// JPEG quality of a thumbnail made here (about 15 KB at 320 px).
const int collectionThumbQuality = 72;

/// The smallest EXIF thumbnail taken as it is (its longest side).
const int collectionThumbExifMin = 150;

/// What is read of a file first: where a JPEG keeps its EXIF block.
const int collectionThumbHead = 128 * 1024;

/// The largest picture decoded whole for a thumbnail. A bigger one has no
/// thumbnail unless its EXIF carries one.
const int collectionThumbSourceMax = 40 * 1024 * 1024;

/// The pictures a thumbnail is made of, by name.
bool collectionThumbable(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  return const {'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp'}
      .contains(path.substring(dot + 1).toLowerCase());
}

/// A thumbnail: the JPEG and its size in pixels.
typedef CollectionThumb = ({Uint8List jpg, int width, int height});

/// The thumbnail EXIF carries in [head] (the first bytes of a JPEG), upright,
/// when it is at least [collectionThumbExifMin] on its longest side and has
/// the picture's shape (no letterbox bars); null otherwise.
CollectionThumb? collectionThumbFromExif(Uint8List head) {
  final exif = _exifThumb(head);
  if (exif == null) return null;
  img.Image? small;
  try {
    small = img.decodeJpg(exif.jpg);
  } catch (_) {
    return null;
  }
  if (small == null) return null;
  final longest = small.width > small.height ? small.width : small.height;
  if (longest < collectionThumbExifMin) return null;
  final pic = _jpegSize(head);
  if (pic != null && pic.$1 > 0 && pic.$2 > 0) {
    // The picture's shape as stored (both are stored unturned); a thumbnail
    // of another shape has bars (a 4:3 thumbnail of a 16:9 photo).
    final want = pic.$1 / pic.$2;
    if (((small.width / small.height) - want).abs() > 0.04 * want) return null;
  }
  if (exif.orientation <= 1) {
    return (jpg: exif.jpg, width: small.width, height: small.height);
  }
  final upright = img.bakeOrientation(small..exif.imageIfd.orientation = exif.orientation);
  return (
    jpg: img.encodeJpg(upright, quality: collectionThumbQuality),
    width: upright.width,
    height: upright.height
  );
}

/// A thumbnail of the whole picture [bytes], upright, at most
/// [collectionThumbSide] on its longest side; null when it cannot be decoded
/// here (HEIC, a broken file) or is larger than [collectionThumbSourceMax].
CollectionThumb? collectionThumbOf(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > collectionThumbSourceMax) return null;
  img.Image? decoded;
  try {
    decoded = img.decodeImage(bytes);
  } catch (_) {
    return null;
  }
  if (decoded == null || decoded.width <= 0 || decoded.height <= 0) return null;
  final upright = img.bakeOrientation(decoded);
  final scaled = upright.width >= upright.height
      ? (upright.width > collectionThumbSide
          ? img.copyResize(upright, width: collectionThumbSide, interpolation: img.Interpolation.average)
          : upright)
      : (upright.height > collectionThumbSide
          ? img.copyResize(upright, height: collectionThumbSide, interpolation: img.Interpolation.average)
          : upright);
  try {
    return (
      jpg: img.encodeJpg(scaled, quality: collectionThumbQuality),
      width: scaled.width,
      height: scaled.height
    );
  } catch (_) {
    return null;
  }
}

/// The JPEG thumbnail inside the EXIF block of [b] and the picture's EXIF
/// orientation (1 when none), or null when there is none.
({Uint8List jpg, int orientation})? _exifThumb(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var i = 2;
  while (i + 4 <= b.length) {
    if (b[i] != 0xFF) return null;
    final marker = b[i + 1];
    if (marker == 0xDA || marker == 0xD9) return null; // the picture starts
    final len = (b[i + 2] << 8) | b[i + 3];
    if (len < 2) return null;
    final start = i + 4, end = i + 2 + len;
    if (marker == 0xE1 &&
        end <= b.length &&
        len > 8 &&
        b[start] == 0x45 && // Exif\0\0
        b[start + 1] == 0x78 &&
        b[start + 2] == 0x69 &&
        b[start + 3] == 0x66 &&
        b[start + 4] == 0 &&
        b[start + 5] == 0) {
      return _tiffThumb(Uint8List.sublistView(b, start + 6, end));
    }
    i = end;
  }
  return null;
}

({Uint8List jpg, int orientation})? _tiffThumb(Uint8List t) {
  if (t.length < 8) return null;
  final little = t[0] == 0x49 && t[1] == 0x49;
  if (!little && !(t[0] == 0x4D && t[1] == 0x4D)) return null;
  int u16(int o) => o + 2 > t.length ? -1 : (little ? t[o] | (t[o + 1] << 8) : (t[o] << 8) | t[o + 1]);
  int u32(int o) => o + 4 > t.length
      ? -1
      : (little
          ? t[o] | (t[o + 1] << 8) | (t[o + 2] << 16) | (t[o + 3] << 24)
          : (t[o] << 24) | (t[o + 1] << 16) | (t[o + 2] << 8) | t[o + 3]);
  var orientation = 1;
  final ifd0 = u32(4);
  if (ifd0 < 8) return null;
  final n0 = u16(ifd0);
  if (n0 < 0 || n0 > 512) return null;
  for (var k = 0; k < n0; k++) {
    final e = ifd0 + 2 + k * 12;
    if (u16(e) == 0x0112) orientation = u16(e + 8);
  }
  final ifd1 = u32(ifd0 + 2 + n0 * 12);
  if (ifd1 <= 0) return null;
  final n1 = u16(ifd1);
  if (n1 < 0 || n1 > 512) return null;
  var off = -1, len = -1;
  for (var k = 0; k < n1; k++) {
    final e = ifd1 + 2 + k * 12;
    final tag = u16(e);
    if (tag == 0x0201) off = u32(e + 8);
    if (tag == 0x0202) len = u32(e + 8);
  }
  if (off <= 0 || len <= 0 || off + len > t.length) return null;
  final jpg = Uint8List.fromList(Uint8List.sublistView(t, off, off + len));
  if (jpg.length < 4 || jpg[0] != 0xFF || jpg[1] != 0xD8) return null;
  return (jpg: jpg, orientation: orientation < 1 || orientation > 8 ? 1 : orientation);
}

/// The width and height of the JPEG [b] from its frame header, when it is in
/// these bytes.
(int, int)? _jpegSize(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var i = 2;
  while (i + 9 <= b.length) {
    if (b[i] != 0xFF) return null;
    final m = b[i + 1];
    final len = (b[i + 2] << 8) | b[i + 3];
    if ((m >= 0xC0 && m <= 0xC3) || (m >= 0xC5 && m <= 0xC7) || (m >= 0xC9 && m <= 0xCB) || (m >= 0xCD && m <= 0xCF)) {
      return ((b[i + 7] << 8) | b[i + 8], (b[i + 5] << 8) | b[i + 6]);
    }
    if (m == 0xDA || len < 2) return null;
    i += 2 + len;
  }
  return null;
}
