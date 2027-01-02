// A weather satellite for tests: frames out of packets it really sent, as often as a
// test needs them, and the signal of frames.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xprs_core/src/services/radio/lrpt/lrpt_receiver.dart';

Uint8List lrptFile(String name) => File('test/radio/data/lrpt/$name').readAsBytesSync();

/// The packets of five lines of eight, [times] over, as if the camera had gone on: 40
/// lines each time.
List<Uint8List> lrptPackets(int times) {
  final all = lrptFile('real.packets'), one = <Uint8List>[];
  for (var k = 0; k + 6 < all.length;) {
    final n = (all[k + 4] << 8 | all[k + 5]) + 7;
    one.add(Uint8List.sublistView(all, k, k + n));
    k += n;
  }
  return [
    for (var t = 0; t < times; t++)
      for (final p in one) _later(p, t * 5 * 43),
  ];
}

Uint8List _later(Uint8List p, int by) {
  final out = Uint8List.fromList(p), seq = ((p[2] & 63) << 8 | p[3]) + by & 16383;
  out[2] = p[2] & 192 | seq >> 8;
  out[3] = seq & 255;
  return out;
}

/// The frames, 892 bytes each, that carry [packets].
List<Uint8List> lrptFrames(List<Uint8List> packets) {
  final starts = <int>[], all = BytesBuilder();
  for (final p in packets) {
    starts.add(all.length);
    all.add(p);
  }
  final b = all.toBytes(), out = <Uint8List>[];
  var s = 0;
  for (var k = 0; k * 882 + 882 <= b.length; k++) {
    final from = k * 882;
    while (s < starts.length && starts[s] < from) {
      s++;
    }
    final first = s < starts.length && starts[s] < from + 882 ? starts[s] - from : 2047;
    out.add(Uint8List(892)
      ..[0] = 0x40
      ..[1] = 5
      ..[2] = k >> 16 & 255
      ..[3] = k >> 8 & 255
      ..[4] = k & 255
      ..[8] = first >> 8
      ..[9] = first & 255
      ..setRange(10, 892, b, from));
  }
  return out;
}

int _mul(int a, int b) {
  var out = 0;
  for (var k = 0; k < 8; k++) {
    if (b >> k & 1 == 1) out ^= a << k;
  }
  for (var k = 14; k >= 8; k--) {
    if (out >> k & 1 == 1) out ^= 0x187 << k - 8;
  }
  return out;
}

final Uint8List _generator = () {
  var g = [1];
  var root = 1;
  for (var k = 0; k < 11 * 112; k++) {
    root = _mul(root, 2);
  }
  for (var j = 0; j < 32; j++) {
    final next = List.filled(g.length + 1, 0);
    for (var k = 0; k < g.length; k++) {
      next[k + 1] ^= g[k];
      next[k] ^= _mul(g[k], root);
    }
    g = next;
    for (var k = 0; k < 11; k++) {
      root = _mul(root, 2);
    }
  }
  return Uint8List.fromList(g);
}();

/// [frame] as it goes on the air: the mark, what corrects it, and mixed.
Uint8List lrptOnAir(Uint8List frame) {
  final out = Uint8List(1024)
    ..setAll(0, const [0x1a, 0xcf, 0xfc, 0x1d])
    ..setAll(4, frame);
  for (var c = 0; c < 4; c++) {
    final parity = List.filled(32, 0);
    for (var k = 0; k < 223; k++) {
      final f = frame[4 * k + c] ^ parity[0];
      for (var j = 0; j < 32; j++) {
        parity[j] = (j < 31 ? parity[j + 1] : 0) ^ _mul(f, _generator[31 - j]);
      }
    }
    for (var j = 0; j < 32; j++) {
      out[4 + 4 * (223 + j) + c] = parity[j];
    }
  }
  return lrptMixed(out);
}

/// Mixed with the sequence of CCSDS, or back.
Uint8List lrptMixed(Uint8List cadu) {
  var r = 0xff;
  final noise = Uint8List(255);
  for (var k = 0; k < 2040; k++) {
    noise[k >> 3] |= (r >> 7) << (7 - (k & 7));
    r = (r << 1 | (r >> 7 ^ r >> 4 ^ r >> 2 ^ r) & 1) & 0xff;
  }
  for (var k = 0; k < 1020; k++) {
    cadu[4 + k] ^= noise[k % 255];
  }
  return cadu;
}

/// What a radio at [rate] hears of [frames] (1024 bytes each, as on the air), [noise] as
/// loud a symbol (1: as loud as the signal), [off] hertz beside the middle.
Float64List lrptSignal(List<Uint8List> frames, int rate, {double noise = 0, double off = 0}) {
  final bits = <int>[];
  for (final f in frames) {
    for (final b in f) {
      for (var k = 7; k >= 0; k--) {
        bits.add((bits.isEmpty ? 0 : bits.last) ^ (b >> k & 1));
      }
    }
  }
  final code = LrptReceiver.encode(Uint8List.fromList(bits));
  return lrptSamples(code, rate, 0, (code.length / 2 * rate / kLrptSymbols).floor(), noise: noise, off: off);
}

/// [n] samples of the signal of [code], from sample [from] on.
Float64List lrptSamples(Uint8List code, int rate, int from, int n, {double noise = 0, double off = 0}) {
  final rnd = math.Random(1 + from), per = rate / kLrptSymbols, out = Float64List(2 * n);
  double shape(double t) {
    const a = 0.5;
    if (t.abs() < 1e-9) return 1 - a + 4 * a / math.pi;
    if ((t.abs() - 1 / (4 * a)).abs() < 1e-9) {
      return a / math.sqrt2 *
          ((1 + 2 / math.pi) * math.sin(math.pi / 4 / a) + (1 - 2 / math.pi) * math.cos(math.pi / 4 / a));
    }
    return (math.sin(math.pi * t * (1 - a)) + 4 * a * t * math.cos(math.pi * t * (1 + a))) /
        (math.pi * t * (1 - 16 * a * a * t * t));
  }

  // The shape in steps of a five hundredth of a symbol: asked for very often.
  final shapes = Float64List.fromList([for (var k = -4000; k <= 4000; k++) shape(k / 500)]);
  double gauss() => math.sqrt(-2 * math.log(1 - rnd.nextDouble())) * math.cos(2 * math.pi * rnd.nextDouble());
  for (var k = 0; k < n; k++) {
    final t = (from + k) / per;
    var i = 0.0, q = 0.0;
    for (var s = t.floor() - 6; s <= t.floor() + 7; s++) {
      if (s < 0 || 2 * s + 1 >= code.length) continue;
      i += (2 * code[2 * s] - 1) * shapes[4000 + ((t - s) * 500).round()];
      q += (2 * code[2 * s + 1] - 1) * shapes[4000 + ((t - s - 0.5) * 500).round()];
    }
    final a = 2 * math.pi * off * (from + k) / rate, loud = noise * math.sqrt(per / 2);
    out[2 * k] = i * math.cos(a) - q * math.sin(a) + loud * gauss();
    out[2 * k + 1] = i * math.sin(a) + q * math.cos(a) + loud * gauss();
  }
  return out;
}
