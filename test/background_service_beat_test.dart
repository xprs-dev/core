// The heartbeat of a phone comes every two seconds and asks every service; each
// ticks as often as it declared, not as often as it is asked.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/background_service.dart';

class _S extends BackgroundService {
  _S(Duration every, {super.tierThrottled})
      : super(id: 'beat.$every.$tierThrottled', name: 'beat', serviceName: 'test', interval: every);
  int ticks = 0;
  @override
  Future<void> onTick() async => ticks++;
}

void main() {
  Future<int> asked(_S s, int times) async {
    await s.start();
    for (var i = 0; i < times; i++) {
      await s.tickNow();
    }
    await s.stop();
    return s.ticks;
  }

  test('three minutes declared: thirty beats are one tick', () async {
    expect(await asked(_S(const Duration(minutes: 3)), 30), 1);
  });

  test('no clock declared: every beat, as before', () async {
    expect(await asked(_S(Duration.zero), 5), 5);
  });

  test('a service that must keep its pace is not held back', () async {
    expect(await asked(_S(const Duration(minutes: 3), tierThrottled: false), 5), 5);
  });

  test('the timer of the service does not lose its turn', () async {
    final s = _S(const Duration(milliseconds: 100));
    await s.start();
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    await s.stop();
    expect(s.ticks, inInclusiveRange(7, 11));
  });
}
