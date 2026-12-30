// How weak a sender the packet receiver still reads, and what it costs.
//
//   dart compile exe tool/radio_bench.dart -o /tmp/radio_bench && /tmp/radio_bench
//   /tmp/radio_bench record FILE    writes samples for XPRS_RADIO_RECORDING
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';

final _rnd = math.Random(7);
double _gauss() =>
    math.sqrt(-2 * math.log(1 - _rnd.nextDouble())) * math.cos(2 * math.pi * _rnd.nextDouble());

Ax25Frame _frame(String from, String info, [List<String> path = const ['WIDE1-1', 'WIDE2-1']]) =>
    Ax25Frame(from, 'APRS', path, Uint8List.fromList(utf8.encode(info)));

/// Samples as an RTL2832 gives them. Null sound: the channel without a sender.
Uint8List _samples(Float64List? sound, int silent, double noise, {double amp = 30, double off = 0}) {
  const rate = 960000, per = rate ~/ kAudioRate;
  final n = sound?.length ?? silent;
  final out = Uint8List(n * per * 2);
  var turn = 0.0;
  var at = 0;
  for (var k = 0; k < n; k++) {
    for (var j = 0; j < per; j++) {
      turn += 2 * math.pi * (rate / 4 + (sound?[k] ?? 0) + off) / rate;
      final a = sound == null ? 0.0 : amp;
      out[at++] = (a * math.cos(turn) + noise * _gauss() + 127.5).round().clamp(0, 255);
      out[at++] = (a * math.sin(turn) + noise * _gauss() + 127.5).round().clamp(0, 255);
    }
  }
  return out;
}

void main(List<String> args) {
  if (args.length == 2 && args[0] == 'record') {
    final f = File(args[1]).openSync(mode: FileMode.write);
    final say = [
      _frame('CT1ABC-9', '!3843.34N/00908.36W>090/036/A=000328Going home', ['CT1DIG*', 'WIDE2-1']),
      _frame('CT2XYZ-7', ':CT1ABC-9 :Are you still on the bridge?{1'),
      _frame('CT1ABC-9', ':CT2XYZ-7 :Yes, ten more minutes{4'),
      _frame('CT1ABC-9', ':CT2XYZ-7 :ack1'),
      _frame('CT4WX', '!3842.00N/00911.00W_220/004g011t057r000p000P000h78b10132Harbour'),
      _frame('CT5NET', ':BLN1     :Net tonight at 21:00 on 145.500 MHz'),
      _frame('CT3XP', 't:message f:CT3XP ts:2026-12-30_12:00:00 scope:regional m:Hello from XPRS on the same frequency'),
    ];
    f.writeFromSync(_samples(null, kAudioRate * 3, 12));
    for (final s in say) {
      f.writeFromSync(_samples(PacketModem.modulate(s.encode()), 0, 12, off: 400));
      f.writeFromSync(_samples(null, kAudioRate * 3, 12));
    }
    f.closeSync();
    return;
  }
  stdout.writeln('of 40 frames, by carrier over noise in 15 kHz, high tone x0.5 / x1 / x2');
  for (final cn in [6, 8, 10, 12, 15, 20]) {
    final row = <String>[];
    for (final lift in [0.5, 1.0, 2.0]) {
      var ok = 0;
      final rx = FmReceiver(rate: 960000, signed: false);
      final m = PacketModem((_) => ok++);
      const amp = 12.0;
      final noise = amp / math.sqrt(2 * math.pow(10, cn / 10) * 15000 / 960000);
      for (var k = 0; k < 40; k++) {
        final f = _frame('CT1ABC-9', '>number $k, a line of a usual length for APRS');
        m.take(rx.take(_samples(PacketModem.modulate(f.encode(), lift: lift, deviation: 2500), 0, noise, amp: amp)));
      }
      row.add('$ok');
    }
    stdout.writeln('${'$cn'.padLeft(3)} dB  ${row.join(' / ')}');
  }
  for (final (rate, signed) in [(960000, false), (1920000, true)]) {
    final b = Uint8List.fromList([for (var k = 0; k < rate * 2; k++) _rnd.nextInt(256)]);
    final rx = FmReceiver(rate: rate, signed: signed);
    final m = PacketModem((_) {});
    m.take(rx.take(b));
    final sw = Stopwatch()..start();
    for (var k = 0; k < 5; k++) {
      m.take(rx.take(b));
    }
    stdout.writeln('$rate samples a second: ${(sw.elapsedMilliseconds / 50).toStringAsFixed(1)}% of one core');
  }
}
