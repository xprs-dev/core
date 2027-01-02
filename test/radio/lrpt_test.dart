// The pictures of a weather satellite, out of what METEOR-M2 4 really sent: a piece of
// its pass of 21 November 2026 and the frames SatDump read from it, and packets with the
// picture that must come of them (ccsds-meteor-lrpt-receiver, MIT licence; see data/lrpt).
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/lrpt/lrpt_picture.dart';
import 'package:xprs_core/src/services/radio/lrpt/lrpt_receiver.dart';

import 'lrpt_signal.dart';

final Uint8List Function(String name) _file = lrptFile;

/// [raw] at 1024000 samples a second, as a radio at 960000 would have given it.
Uint8List _at960(Uint8List raw) {
  const taps = 16;
  final n = raw.length ~/ 2, out = Uint8List((n * 15 ~/ 16 - 2 * taps) * 2);
  for (var k = 0; k < out.length ~/ 2; k++) {
    final at = (k + taps) * 16 / 15, j = at.floor();
    var i = 0.0, q = 0.0;
    for (var t = j - taps + 1; t <= j + taps; t++) {
      if (t < 0 || t >= n) continue;
      final x = at - t, w = 0.5 + 0.5 * math.cos(math.pi * x / (taps + 1));
      final h = (x == 0 ? 1.0 : math.sin(math.pi * x * 0.9) / (math.pi * x * 0.9)) * 0.9 * w;
      i += h * (raw[2 * t] - 127.5);
      q += h * (raw[2 * t + 1] - 127.5);
    }
    out[2 * k] = (i + 127.5).round().clamp(0, 255);
    out[2 * k + 1] = (q + 127.5).round().clamp(0, 255);
  }
  return out;
}

void main() {
  final satdump = _file('satdump.cadu');
  Uint8List known(int k) => Uint8List.sublistView(satdump, 1024 * k + 4, 1024 * k + 896);

  test('what METEOR-M2 4 sent: the frames another program read, byte for byte', () {
    final heard = <Uint8List>[];
    final bytes = _at960(_file('meteor-m2-4.cu8'));
    final rx = FmReceiver(rate: 960000, signed: false, shift: 150000)..wide = true;
    final lrpt = LrptReceiver(192000, heard.add, sums: 5);
    for (var k = 0; k + 32768 <= bytes.length; k += 32768) {
      rx.take(Uint8List.sublistView(bytes, k, k + 32768));
      lrpt.take(rx.band);
    }
    expect(heard.length, greaterThanOrEqualTo(8));
    final there = {for (var k = 0; k < satdump.length ~/ 1024; k++) known(k).join(',')};
    for (final f in heard) {
      expect(there, contains(f.join(',')));
    }
    expect(lrpt.broken, 0);
    expect(lrpt.quality, greaterThan(6));
    expect(lrpt.offsetHz.abs(), lessThan(8000));
  });

  test('weak, and far beside the middle', () {
    // Whole frames as they go out: the mark, then the rest mixed with the sequence and
    // with what Reed-Solomon adds, as they came.
    final frames = [for (var k = 0; k < satdump.length ~/ 1024; k++) lrptMixed(Uint8List.fromList(Uint8List.sublistView(satdump, 1024 * k, 1024 * k + 1024)))];
    for (final (noise, off, least) in [(0.2, 0.0, 15), (0.5, 9000.0, 14), (0.75, -9000.0, 13), (0.95, 3400.0, 9)]) {
      var n = 0;
      final lrpt = LrptReceiver(192000, (_) => n++);
      final iq = lrptSignal(frames, 192000, noise: noise, off: off);
      for (var k = 0; k < iq.length; k += 8192) {
        lrpt.take(Float64List.sublistView(iq, k, math.min(iq.length, k + 8192)));
      }
      printOnFailure('noise $noise, $off Hz: $n frames, ${lrpt.broken} broken, ${lrpt.quality.toStringAsFixed(1)} dB');
      expect(n, greaterThanOrEqualTo(least), reason: 'noise $noise, $off Hz');
      if (noise < 0.9) expect(lrpt.offsetHz, closeTo(off, 60));
    }
  });

  test('the signal the tests make is one that is read', () {
    final frames = [for (final f in lrptFrames(lrptPackets(2)).take(12)) lrptOnAir(f)];
    final word = Uint8List(255), plain = lrptMixed(Uint8List.fromList(frames.first));
    for (var c = 0; c < 4; c++) {
      for (var k = 0; k < 255; k++) {
        word[k] = plain[4 + 4 * k + c];
      }
      expect(ReedSolomon.correct(word), 0);
    }
    // At the rate of a stick, a quarter of it beside the middle, in bytes.
    final iq = lrptSignal(frames, 960000, noise: 0.3, off: 240000), bytes = Uint8List(iq.length);
    for (var k = 0; k < iq.length; k++) {
      bytes[k] = (iq[k] * 25 + 127.5).round().clamp(0, 255);
    }
    var n = 0;
    final rx = FmReceiver(rate: 960000, signed: false)..wide = true;
    final lrpt = LrptReceiver(192000, (_) => n++, sums: rx.sums);
    for (var k = 0; k + 65536 <= bytes.length; k += 65536) {
      rx.take(Uint8List.sublistView(bytes, k, k + 65536));
      lrpt.take(rx.band);
    }
    printOnFailure('$n frames, ${lrpt.broken} broken, ${lrpt.quality} dB, ${lrpt.offsetHz} Hz');
    expect(n, greaterThanOrEqualTo(7));
  });

  test('noise alone is no frame', () {
    final rnd = math.Random(3), iq = Float64List(2 * 192000 * 4);
    for (var k = 0; k < iq.length; k++) {
      iq[k] = rnd.nextDouble() - rnd.nextDouble();
    }
    var n = 0;
    LrptReceiver(192000, (_) => n++).take(iq);
    expect(n, 0);
  });

  test('Reed-Solomon corrects sixteen wrong bytes and says when there are more', () {
    final word = Uint8List.fromList([for (var k = 0; k < 255; k++) satdump[4 + 4 * k]]);
    expect(ReedSolomon.correct(word), greaterThanOrEqualTo(0));
    final rnd = math.Random(5);
    for (var wrong = 1; wrong <= 20; wrong++) {
      final w = Uint8List.fromList(word);
      final at = <int>{};
      while (at.length < wrong) {
        at.add(rnd.nextInt(255));
      }
      for (final k in at) {
        w[k] ^= 1 + rnd.nextInt(255);
      }
      final n = ReedSolomon.correct(w);
      expect(n, wrong <= 16 ? wrong : -1);
      if (wrong <= 16) expect(w, word);
    }
  });

  test('the packets in frames, also when one lies over two, and when one is lost', () {
    for (final name in ['clean_small', 'split_headers', 'wrap']) {
      final cadu = _file('$name.cadu'), want = _file('$name.packets');
      final got = BytesBuilder();
      final p = LrptPackets(got.add);
      for (var k = 0; k + 1024 <= cadu.length; k += 1024) {
        p.take(Uint8List.sublistView(cadu, k + 4, k + 896));
      }
      expect(got.toBytes(), want, reason: name);
    }
  });

  test('the picture, point for point', () {
    final packets = _file('real.packets'), want = _file('real.image');
    final picture = LrptPicture();
    for (var k = 0; k + 6 < packets.length;) {
      final n = (packets[k + 4] << 8 | packets[k + 5]) + 7;
      picture.take(Uint8List.sublistView(packets, k, k + n));
      k += n;
    }
    expect(picture.channels, [1, 2, 4]);
    expect(picture.satellite, 4, reason: 'METEOR-M2 4 says so itself');
    expect(picture.lines, 40);
    const size = 1568 * 40;
    // For each of the six channels how many lines, then the points.
    var at = 0;
    for (var c = 1; c <= 6; c++) {
      final lines = ByteData.sublistView(want, at).getUint32(0, Endian.little);
      at += 4;
      expect(lines, c == 1 || c == 2 || c == 4 ? 40 : 0);
      if (lines == 0) continue;
      expect(picture.plane(c), Uint8List.sublistView(want, at, at + size), reason: 'channel $c');
      at += size;
    }
    final made = lrptImages(picture, wide: 400);
    expect([for (final m in made) m.kind], contains('heat'));
    expect(made.first.rgb.length, 3 * 400 * made.first.height);
  });
}
