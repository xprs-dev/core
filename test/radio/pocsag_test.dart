// Messages to pagers, from the sound of the channel to the words.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/pocsag.dart';
import 'package:xprs_core/src/services/radio/radio_languages.dart';

void main() {
  List<PagerMessage> read(Float64List sound, {double noise = 0, bool turned = false}) {
    final rnd = math.Random(3), got = <PagerMessage>[];
    final p = Pocsag((f) => got.add(PagerMessage.parse(f)!));
    double n() => noise * (rnd.nextDouble() + rnd.nextDouble() - 1);
    final all = Float64List.fromList([
      for (var k = 0; k < 20000; k++) 20000 * (rnd.nextDouble() - 0.5),
      for (final v in sound) (turned ? -v : v) + n(),
      for (var k = 0; k < 60000; k++) 20000 * (rnd.nextDouble() - 0.5),
    ]);
    for (var at = 0; at < all.length; at += 1024) {
      p.take(Float64List.sublistView(all, at, math.min(at + 1024, all.length)));
    }
    return got;
  }

  test('the checksum is the published one, and mends two bits', () {
    // The idle word of the standard is an ordinary address word.
    expect(Pocsag.word(0x7A89C197 >> 11), 0x7A89C197);
    expect(Pocsag.mend(0x7A89C197 ^ 0x40010000), 0x7A89C197);
    expect(Pocsag.mend(0x7A89C197 ^ 0x40010800), isNot(0x7A89C197));
  });

  test('at every speed, off its frequency, with noise, and turned round', () {
    const text = 'CT1ABC de CT2XYZ: field day on Sunday at ten, bring the long antenna and coffee for six';
    for (final baud in [512, 1200, 2400]) {
      for (final (off, noise, turned) in [(0.0, 0.0, false), (1500.0, 4000.0, false), (-1200.0, 2000.0, true)]) {
        final got = read(Pocsag.modulate(PagerMessage(1234567, 3, baud, text), off: off), noise: noise, turned: turned);
        expect(got.map((m) => (m.pager, m.kind, m.baud, m.text)), [(1234567, 3, baud, text)], reason: '$baud $off $noise');
      }
    }
  });

  test('noise is no message, not even behind a sync word', () {
    expect(read(Float64List(0)), isEmpty);
    final rnd = math.Random(7);
    for (final baud in [512, 1200, 2400]) {
      for (var n = 0; n < 40; n++) {
        final sound = Pocsag.modulate(PagerMessage(1234567, 3, baud, 'x' * 60));
        final bit = 48000 / baud, from = ((576 + 32) * bit).ceil();
        final bits = [for (var k = 0; k < 2000; k++) rnd.nextBool()];
        for (var k = from; k < sound.length; k++) {
          sound[k] = bits[(k / bit).floor() % 2000] ? 4500 : -4500;
        }
        expect(read(sound).map((m) => '${m.pager} ${m.text}'), isEmpty, reason: '$baud $n');
      }
    }
  });

  test('a preset listens for what is there, and pagers nowhere else unasked', () {
    expect(radioOffAt(439987500), {'xprs', 'aprs'});
    expect(radioOffAt(144800000), {'pagers'});
    expect(radioOffAt(145600000), {'pagers'});
    final l = PagersOnAir();
    final h = l.read(const PagerMessage(8, 3, 1200, 'hello').encode(), 1000)!;
    expect((h.took, h.from, h.words, h.packets.length), (RadioTook.read, 'Pager 8', 'hello', 0));
    expect(l.read(const PagerMessage(8, 3, 1200, 'hello').encode(), 2000)!.took, RadioTook.repeated);
  });
}
