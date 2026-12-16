// The names an operator points at a station (a hub's own name) go on the
// certificate after the station's own, so its published address stays its
// own name.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/station_reach_io.dart';

void main() {
  test('own names first, then the extra ones, lower case and each once', () {
    expect(
      StationReach.withAlsoNames(
        ['x3n5k5.xprs.dev', 'names.xprs.dev'],
        ['Hub1.XPRS.dev', 'x3n5k5.xprs.dev', ' ', 'hub1.xprs.dev'],
      ),
      ['x3n5k5.xprs.dev', 'names.xprs.dev', 'hub1.xprs.dev'],
    );
  });

  test('no extra names leaves the own names as they are', () {
    expect(StationReach.withAlsoNames(['x3abcd.xprs.dev'], const []),
        ['x3abcd.xprs.dev']);
  });

  test('a station with no name of its own still offers the extra ones', () {
    expect(StationReach.withAlsoNames(const [], ['hub1.xprs.dev']),
        ['hub1.xprs.dev']);
  });
}
