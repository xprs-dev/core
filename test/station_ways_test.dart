// Which device of a callsign is asked first (station_ways.dart).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/station_ways.dart';

void main() {
  test('a device a path leads to comes before the best-attested one that is gone; what failed comes last, for a while', () {
    var now = 0;
    final w = StationWays(now: () => now);
    List<String> order(Set<String> paths) => w.order('X1ME', ['old', 'phone', 'desktop', 'old'], paths.contains);
    expect(order({}), ['old', 'phone', 'desktop']);
    expect(order({'phone', 'desktop'}), ['phone', 'desktop', 'old']);
    w.failed('X1ME', 'phone');
    expect(order({'phone', 'desktop'}), ['desktop', 'old', 'phone']);
    expect(w.hasFailed('X1ELSE', 'phone'), isFalse);
    w.worked('X1ME', 'phone');
    expect(order({'phone', 'desktop'}).first, 'phone');
    w.failed('X1ME', 'phone');
    now += StationWays.lastFor.inMilliseconds;
    expect(order({'phone', 'desktop'}).first, 'phone');
  });
}
