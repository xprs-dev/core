/*
 * lrpt_picture -- the pictures in the frames of a METEOR-M satellite.
 *
 * A frame carries a piece of a stream of packets; a packet is a strip of 112 by 8
 * points of one channel of the camera, packed as a JPEG packs its blocks. Written
 * after the description and the model of ccsds-meteor-lrpt-receiver (Rodean Azari, MIT
 * licence, third_party/ccsds-meteor-lrpt-receiver/LICENSE).
 *
 * The camera sends three of its six channels: 1 to 3 see the light of the sun, 4 to 6
 * see heat, also at night. What comes of a pass are at most two pictures: in colours
 * from the light, and in grey from the heat.
 *
 * The edges are drawn as wide as they are on the ground: the camera turns from side to
 * side over a round Earth, and that much is known of it without knowing where it is.
 * Which way is up is not known. Pure.
 */
import 'dart:math' as math;
import 'dart:typed_data';

/// The packets out of the frames (CCSDS): a packet may lie over several.
class LrptPackets {
  LrptPackets(this.onPacket);
  final void Function(Uint8List packet) onPacket;

  static const int _zone = 882;
  final BytesBuilder _open = BytesBuilder(copy: true);
  bool _in = false;
  int _count = -1;

  /// [frame]: the 892 bytes of a frame, from its header.
  void take(Uint8List frame) {
    // The camera speaks on channel 5; the others fill the time.
    if (frame.length < 892 || frame[1] & 63 != 5) return;
    final count = frame[2] << 16 | frame[3] << 8 | frame[4];
    // One is missing: what was open has a hole.
    if (_count >= 0 && count != (_count + 1 & 0xffffff)) _drop();
    _count = count;
    final first = (frame[8] & 7) << 8 | frame[9];
    var at = 0;
    if (_in) {
      _open.add(Uint8List.sublistView(frame, 10, 10 + (first < _zone ? first : _zone)));
      if (first >= _zone && first != 2047) return _drop();
      if (_cut(whole: first < _zone)) _drop();
      if (first >= _zone) return;
      _drop();
    }
    if (first >= _zone) return;
    at = first;
    _open.add(Uint8List.sublistView(frame, 10 + at, 10 + _zone));
    _in = true;
    _cut();
  }

  void _drop() {
    _open.clear();
    _in = false;
  }

  /// Gives on what is complete in what is open. True when nothing is left of it.
  bool _cut({bool whole = false}) {
    final b = _open.toBytes();
    var at = 0;
    while (b.length - at >= 6) {
      final n = (b[at + 4] << 8 | b[at + 5]) + 7;
      if (b.length - at < n) break;
      onPacket(Uint8List.sublistView(b, at, at + n));
      at += n;
    }
    _open.clear();
    if (at == b.length || whole) return true;
    _open.add(Uint8List.sublistView(b, at));
    return false;
  }
}

/// The strips of one pass, put where they belong.
class LrptPicture {
  static const int width = 1568, _strips = 14, _round = 43;

  /// More than any pass has: about half an hour.
  static const int _most = 1500;

  /// Which satellite it was, as the camera says it: 3 is METEOR-M2 3, 4 is METEOR-M2 4; 0
  /// while it is not known.
  int satellite = 0;

  /// By channel: the strips, each under where the first packet of its line stands, times
  /// [_strips], and its place in the line.
  final Map<int, Map<int, Uint8List>> _parts = {};
  final Map<int, int> _votes = {};
  int _seq = -1, _all = 0, _base = -1, packets = 0;

  /// The channels that came, 1 to 6.
  List<int> get channels => _parts.keys.toList()..sort();

  /// Lines from the first to the last.
  int get lines => _range().$2 * 8;

  void take(Uint8List p) {
    final id = (p[0] & 7) << 8 | p[1];
    if (id == 70) {
      if (p.length > 26) {
        final n = p[26] >> 4;
        _votes[n] = (_votes[n] ?? 0) + 1;
        satellite = _votes.entries.reduce((a, b) => b.value > a.value ? b : a).key;
      }
      return;
    }
    if (id < 64 || id > 69 || p.length < 21) return;
    final strip = lrptStrip(Uint8List.sublistView(p, 6));
    if (strip == null || p[14] % 14 != 0 || p[14] >= 196) return;
    final seq = (p[2] & 63) << 8 | p[3];
    _all += _seq < 0 ? seq : ((seq - _seq + 8192) & 16383) - 8192;
    _seq = seq;
    if (_base < 0) _base = _all;
    final at = _all - p[14] ~/ 14;
    if ((_all - _base).abs() > _most * _round) return;
    packets++;
    (_parts[id - 63] ??= {})[at * _strips + strip[0]] = strip;
  }

  /// The number of a line of eight, from where the first of its packets stands: every
  /// channel has its place in the round of 43.
  int _line(int channel, int key) {
    int place(int key) => (key / _strips).floor();
    final low = place(_parts[channels.first]!.keys.first), at = place(key);
    final behind = (place(_parts[channel]!.keys.first) - low) % _round;
    return ((at - behind - low) / _round).floor();
  }

  (int, int) _range() {
    if (_parts.isEmpty) return (0, 0);
    var first = 1 << 40, last = -(1 << 40);
    for (final c in _parts.keys) {
      for (final at in _parts[c]!.keys) {
        final l = _line(c, at);
        first = math.min(first, l);
        last = math.max(last, l);
      }
    }
    return (first, last - first + 1);
  }

  /// Channel [c] as it was sent: 1568 points a line; what did not come is 0.
  Uint8List plane(int c) {
    final (first, n) = _range();
    final out = Uint8List(width * 8 * n);
    for (final e in (_parts[c] ?? const <int, Uint8List>{}).entries) {
      // The strip knows its place in the line: the first byte.
      final x = e.value[0] * 112, y = (_line(c, e.key) - first) * 8;
      for (var r = 0; r < 8; r++) {
        out.setRange((y + r) * width + x, (y + r) * width + x + 112, e.value, 1 + r * 112);
      }
    }
    return out;
  }
}

// ── a strip ───────────────────────────────────────────────────────────

const List<int> _k1 = [
  16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, //
  14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
  18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
  49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
];
const List<int> _zigzag = [
  0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, //
  12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
  35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
  58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// For sixteen bits: the word they begin with, and how long it is (word << 5 | length).
Int32List _codes(List<int> lengths, List<int> words) {
  final out = Int32List(65536);
  var code = 0, k = 0;
  for (var n = 1; n <= 16; n++) {
    for (var j = 0; j < lengths[n - 1]; j++) {
      out.fillRange(code << 16 - n, (code + 1) << 16 - n, words[k++] << 5 | n);
      code++;
    }
    code <<= 1;
  }
  return out;
}

final Int32List _dc = _codes(const [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], [for (var k = 0; k < 12; k++) k]);
final Int32List _ac = _codes(const [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125], const [
  0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, //
  0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
  0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
  0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
  0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
  0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
  0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
  0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
  0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
  0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
  0xF9, 0xFA,
]);

/// The strip in the data [d] of a packet: its place in the line (0 to 13), then 8 lines
/// of 112 points. Null when it is none.
Uint8List? lrptStrip(Uint8List d) {
  if (d.length <= 14 || d[9] != 0 || d[10] & 15 != 0 || d[11] != 0xff || d[12] != 0xf0) return null;
  final qf = d[13], f = qf > 20 && qf < 50 ? 5000 / qf : 200.0 - 2 * qf;
  final q = [for (final k in _k1) math.max(1, (f / 100 * k + 0.5).truncate())];
  final end = 8 * d.length;
  var at = 8 * 14;

  int peek() {
    var v = 0;
    for (var k = at >> 3, n = 0; n < 3; k++, n++) {
      v = v << 8 | (k < d.length ? d[k] : 0);
    }
    return v >> 8 - (at & 7) & 0xffff;
  }

  // -1: no such word, or the data ends in it.
  int word(Int32List codes) {
    final c = codes[peek()], n = c & 31;
    if (n == 0 || at + n > end) return -1;
    at += n;
    return c >> 5;
  }

  int? size(int n) {
    if (at + n > end) return null;
    if (n == 0) return 0;
    final v = peek() >> 16 - n;
    at += n;
    return v >> n - 1 == 1 ? v : v - ((1 << n) - 1);
  }

  final out = Uint8List(1 + 8 * 112)..[0] = d[8] ~/ 14;
  final block = Int32List(64);
  var dc = 0;
  for (var m = 0; m < 14; m++) {
    block.fillRange(0, 64, 0);
    final c = word(_dc), diff = c < 0 ? null : size(c);
    if (diff == null) return m == 0 ? null : out;
    dc += diff;
    block[0] = dc * q[0];
    for (var k = 1; k < 64;) {
      final w = word(_ac);
      if (w < 0) return m == 0 ? null : out;
      if (w == 0) break;
      final run = w >> 4, v = w == 0xf0 ? 0 : size(w & 15);
      if (v == null) return m == 0 ? null : out;
      if (k + run + 1 >= 64) break;
      block[_zigzag[k + run]] = v * q[_zigzag[k + run]];
      k += run + 1;
    }
    _turnBack(block);
    for (var y = 0; y < 8; y++) {
      for (var x = 0; x < 8; x++) {
        final v = block[y * 8 + x] + 128;
        out[1 + y * 112 + m * 8 + x] = v < 0 ? 0 : v > 255 ? 255 : v;
      }
    }
  }
  return out;
}

/// The inverse cosine transform, in whole numbers (Wang 1984).
void _turnBack(Int32List b) {
  const w1 = 2841, w2 = 2676, w3 = 2408, w5 = 1609, w6 = 1108, w7 = 565;
  for (var pass = 0; pass < 2; pass++) {
    final row = pass == 0, by = row ? 1 : 8, r = row ? 0 : 4, s = row ? 0 : 3, last = row ? 8 : 14;
    for (var k = 0; k < 8; k++) {
      final o = row ? 8 * k : k;
      var x4 = b[o + by], x3 = b[o + 2 * by], x7 = b[o + 3 * by], x1 = b[o + 4 * by];
      var x6 = b[o + 5 * by], x2 = b[o + 6 * by], x5 = b[o + 7 * by];
      if (row && x1 | x2 | x3 | x4 | x5 | x6 | x7 == 0) {
        b.fillRange(o, o + 8, b[o] << 3);
        continue;
      }
      var x0 = row ? (b[o] << 11) + 128 : (b[o] << 8) + 8192;
      x1 <<= row ? 11 : 8;
      var t = w7 * (x4 + x5) + r;
      final a4 = (t + (w1 - w7) * x4) >> s, a5 = (t - (w1 + w7) * x5) >> s;
      t = w3 * (x6 + x7) + r;
      final a6 = (t - (w3 - w5) * x6) >> s, a7 = (t - (w3 + w5) * x7) >> s;
      var x8 = x0 + x1;
      x0 -= x1;
      t = w6 * (x3 + x2) + r;
      final a2 = (t - (w2 + w6) * x2) >> s, a3 = (t + (w2 - w6) * x3) >> s;
      final c1 = a4 + a6, c4 = a4 - a6, c6 = a5 + a7, c5 = a5 - a7;
      final c7 = x8 + a3;
      x8 -= a3;
      final c3 = x0 + a2, c0 = x0 - a2;
      final d2 = (181 * (c4 + c5) + 128) >> 8, d4 = (181 * (c4 - c5) + 128) >> 8;
      b[o] = (c7 + c1) >> last;
      b[o + by] = (c3 + d2) >> last;
      b[o + 2 * by] = (c0 + d4) >> last;
      b[o + 3 * by] = (x8 + c6) >> last;
      b[o + 4 * by] = (x8 - c6) >> last;
      b[o + 5 * by] = (c0 - d4) >> last;
      b[o + 6 * by] = (c3 - d2) >> last;
      b[o + 7 * by] = (c7 - c1) >> last;
    }
  }
}

// ── a picture ─────────────────────────────────────────────────────────

/// A finished picture: three bytes a point.
class LrptImage {
  const LrptImage(this.kind, this.width, this.height, this.rgb);

  /// `colour` or `heat`.
  final String kind;
  final int width, height;
  final Uint8List rgb;
}

/// The pictures of [p], [wide] points from edge to edge.
List<LrptImage> lrptImages(LrptPicture p, {int wide = 2000}) {
  final have = p.channels, lines = p.lines;
  if (lines < 8) return const [];
  final ground = _ground(wide), high = math.max(1, (lines / ground.$2).round());

  Uint8List? drawn(int c, {bool turned = false}) {
    final a = p.plane(c);
    // From the darkest to the brightest that there is much of.
    final n = List.filled(256, 0);
    var all = 0;
    for (final v in a) {
      n[v]++;
    }
    n[0] = 0;
    all = n.fold(0, (x, y) => x + y);
    if (all == 0) return null;
    int edge(double part) {
      var sum = 0;
      for (var v = 0; v < 256; v++) {
        sum += n[v];
        if (sum >= all * part) return v;
      }
      return 255;
    }

    final low = edge(0.005), top = edge(0.995);
    // A camera for light, at night.
    if (c <= 3 && (top < 24 || top - low < 8)) return null;
    final map = Uint8List(256);
    for (var v = 1; v < 256; v++) {
      final x = ((v - low) / math.max(1, top - low)).clamp(0.0, 1.0);
      map[v] = 1 + ((turned ? 1 - x : x) * 254).round();
    }
    final out = Uint8List(wide * high);
    for (var y = 0; y < high; y++) {
      final from = math.min(lines - 1, (y * ground.$2).floor()) * LrptPicture.width;
      for (var x = 0; x < wide; x++) {
        final k = ground.$1[x], j = k.floor(), m = k - j;
        final u = a[from + j], v = a[from + math.min(LrptPicture.width - 1, j + 1)];
        out[y * wide + x] = u == 0 || v == 0 ? 0 : map[(u + (v - u) * m).round()];
      }
    }
    return out;
  }

  LrptImage mix(String kind, Uint8List r, Uint8List g, Uint8List b) {
    final out = Uint8List(3 * r.length);
    for (var k = 0; k < r.length; k++) {
      // Where one of them did not come, there is no colour: grey, from those that did.
      if (r[k] == 0 || g[k] == 0 || b[k] == 0) {
        out.fillRange(3 * k, 3 * k + 3, math.max(r[k], math.max(g[k], b[k])));
        continue;
      }
      out[3 * k] = r[k];
      out[3 * k + 1] = g[k];
      out[3 * k + 2] = b[k];
    }
    return LrptImage(kind, wide, high, out);
  }

  final light = {for (final c in have) if (c <= 3) c: ?drawn(c)};
  final heat = have.where((c) => c == 5).followedBy(have.where((c) => c > 3)).firstOrNull;
  return [
    // Land green, clouds white, ice and snow blue where the third channel is there.
    if (light.isNotEmpty)
      mix('colour', light[3] ?? light[2] ?? light.values.first, light[2] ?? light.values.first,
          light[1] ?? light.values.first),
    if (heat != null)
      if (drawn(heat) case final h?) mix('heat', h, h, h),
  ];
}

/// For each of [wide] points, evenly over the ground, where it is in the line of the
/// camera; and how many lines one of them is high.
(Float64List, double) _ground(int wide) {
  const earth = 6371.0, sky = earth + 820, half = 110.6 / 2 * math.pi / 180;
  double reach(double turn) => earth * (math.asin(sky / earth * math.sin(turn)) - turn);
  final edge = reach(half), out = Float64List(wide);
  for (var x = 0; x < wide; x++) {
    final at = (2 * (x + 0.5) / wide - 1) * edge, g = at / earth;
    // Back from the ground to the camera.
    final turn = math.atan2(earth * math.sin(g), sky - earth * math.cos(g));
    out[x] = ((turn / half + 1) / 2 * (LrptPicture.width - 1)).clamp(0, LrptPicture.width - 1);
  }
  // Six and a half turns of the camera over 6.6 kilometres a second: one a kilometre.
  return (out, 2 * edge / wide / 1.01);
}
