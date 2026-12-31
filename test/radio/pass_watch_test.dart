// What passes over is learned by listening: no orbit, no place, no internet.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/pass_watch.dart';

void main() {
  const min = PassWatch.minute;

  test('listens far enough to each side, and only as far as the frequency asks', () {
    expect(dopplerEars(28000000), [0]);
    expect(dopplerEars(145825000), [0, 5000, -5000]);
    expect(dopplerEars(437825000), [0, 5000, -5000, 10000, -10000]);
  });

  void pass(PassWatch w, int middle) {
    for (var k = -4; k <= 4; k++) {
      w.note(middle + k * min, -k * 2200.0, -30 - k.abs() * 2.0);
    }
    w.close(middle + 12 * min);
  }

  test('a falling frequency is a pass, a steady one is a station on the ground', () {
    final w = PassWatch(437825000);
    for (var k = 0; k < 20; k++) {
      w.note(k * min, 1500.0 + (k.isEven ? 60 : -60), -40);
    }
    expect((w.passing, w.close(40 * min), w.passes.length), (false, false, 0));
    pass(w, 100 * min);
    expect(w.passes.single.high, greaterThan(w.passes.single.low));
    expect(w.lasts, 8 * min);
    expect(w.next(120 * min), isNull, reason: 'one pass says how long, not how often');
  });

  test('from the second on the next is expected, also after rounds nobody heard', () {
    final w = PassWatch(437825000);
    pass(w, 100 * min);
    pass(w, 196 * min);
    expect(w.cycle, 96 * min);
    var (from, to) = w.next(210 * min)!;
    expect(from, lessThan(288 * min));
    expect(to, greaterThan(296 * min));
    expect(to - from, lessThan(20 * min));
    // Two rounds in silence, then heard again: still one cycle.
    (from, to) = w.next(500 * min)!;
    expect((from + to) ~/ 2, 580 * min);
    pass(w, 583 * min);
    expect(w.cycle ~/ min, inInclusiveRange(95, 97));
    final back = HeardPass.read(w.passes.first.kept)!;
    expect((back.start, back.packets), (w.passes.first.start, 9));
  });
}
