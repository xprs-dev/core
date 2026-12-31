import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/lxmf_away.dart';

void main() {
  var now = 1000000;
  late LxmfAway away;
  setUp(() {
    now = 1000000;
    away = LxmfAway(nowMs: () => now);
  });

  int attemptsIn(Duration d, {int everyMs = 1000}) {
    var n = 0;
    for (final end = now + d.inMilliseconds; now < end; now += everyMs) {
      if (!away.mayTry('a')) continue;
      n++;
      final t = away.begin('a');
      now += 18000;
      away.failed('a', t);
    }
    return n;
  }

  test('a switched-off archive is tried a few times an hour, not once a second', () {
    expect(attemptsIn(const Duration(hours: 1)), lessThan(12));
    final later = attemptsIn(const Duration(hours: 2));
    expect(later, lessThanOrEqualTo(9));
    expect(later, greaterThan(5));
  });

  test('the first repeats are quick: a stale path heals in seconds', () {
    away.failed('a', away.begin('a'));
    expect(away.mayTry('a'), isFalse);
    now += 2000;
    expect(away.mayTry('a'), isTrue);
    expect(away.mayTry('b'), isTrue);
  });

  test('sends under way together are one failure', () {
    final t = [for (var i = 0; i < 20; i++) away.begin('a')];
    now += 10000;
    for (final x in t) {
      away.failed('a', x);
    }
    now += 2000;
    expect(away.mayTry('a'), isTrue);
  });

  test('one attempt at a time once it did not answer', () {
    away.failed('a', away.begin('a'));
    now += 2000;
    away.begin('a');
    expect(away.mayTry('a'), isFalse);
    expect(away.nextAt('a'), greaterThan(now));
    now += 45000;
    expect(away.mayTry('a'), isTrue);
  });

  test('an answer clears it, a hint allows one attempt and is counted once a minute', () {
    attemptsIn(const Duration(hours: 1));
    expect(away.mayTry('a'), isFalse);
    expect(away.hint('a'), isTrue);
    expect(away.mayTry('a'), isTrue);
    away.failed('a', away.begin('a') + 1);
    expect(away.mayTry('a'), isFalse);
    expect(away.hint('a'), isFalse);
    now += 61000;
    expect(away.hint('a'), isTrue);
    expect(away.here('a'), isTrue);
    expect(away.here('a'), isFalse);
    expect(away.count, 0);
  });

  test('words of a person get an attempt of their own', () {
    attemptsIn(const Duration(hours: 1));
    now += 15000;
    expect(away.mayTry('a'), isFalse);
    expect(away.mayTry('a', urgent: true), isTrue);
    away.failed('a', away.begin('a'));
    expect(away.mayTry('a', urgent: true), isFalse);
  });
}
