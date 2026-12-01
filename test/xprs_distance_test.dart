// How far somebody is (xprs_distance.dart): one rule for a chat bubble, a
// person's page and the station list, from what a callsign said of itself.
// A Meshtastic node's position arrives as a gateway's unsigned observation
// (XPRS.md 9.11.5) and is measured like anybody's; a town-sized position
// reads as "about".
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_distance.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  // Lisbon, the Baixa.
  const me = (lat: 38.7100, lon: -9.1400);

  setUp(() {
    XprsMonitor.instance.clear();
    XprsDistance.here = () => me;
    XprsDistance.heard = (c) => XprsMonitor.instance.stationJson(c, forOwner: true);
  });

  void hear(String wire) => XprsMonitor.instance.offer(
        XprsPacket.parse(wire)!,
        bearer: 'lan',
        selfCallsign: 'X1SELF',
      );

  test('metres on a sphere, written for a person', () {
    // Lisbon to Porto is about 274 km.
    final d = xprsMetres(me, (lat: 41.1496, lon: -8.6110));
    expect(d, inInclusiveRange(270000, 278000));
    expect(xprsDistanceText(340), '350 m');
    expect(xprsDistanceText(10), '50 m');
    expect(xprsDistanceText(4240), '4.2 km');
    expect(xprsDistanceText(38400), '38 km');
    expect(xprsDistanceText(1240400), '1,240 km');
    // A position good to a few kilometres says so.
    expect(xprsDistanceText(9000, errM: 5500), '~9.0 km');
    expect(xprsDistanceText(274000, errM: 5500), '274 km');
  });

  test('a distance in any unit the spec allows', () {
    expect(xprsMetresOf('1100'), 1100);
    expect(xprsMetresOf('1100m'), 1100);
    expect(xprsMetresOf('8.5km'), 8500);
    expect(xprsMetresOf('2nmi'), 3704);
    expect(xprsMetresOf('100ft'), 30);
    expect(xprsMetresOf('far'), isNull);
    expect(xprsMetresOf(null), isNull);
  });

  test('a Meshtastic node, through a gateway, is as far as it said', () {
    // Sintra, from the node's own Position, cut to the two decimals its
    // sender kept.
    hear('t:observation f:MTA1B2C3D4 ts:2026-11-30_20:00:00 scope:regional '
        'pos:38.80,-9.38 acc:1100m batt:87% volt:4.1V busy:12% '
        'zmid:a1b2c3d45e01f2aa via:X3DCK0');
    final d = XprsDistance.to('MTA1B2C3D4')!;
    expect(d.metres, inInclusiveRange(22000, 24000));
    // Two decimals claim 1.1 km; nothing pretends otherwise.
    expect(d.errM, greaterThanOrEqualTo(550));
    expect(XprsMonitor.instance.stationJson('MTA1B2C3D4')!['acc'], 1100);
    expect(XprsDistance.textTo('MTA1B2C3D4'), '23 km');
    // And its readings are kept beside it, for its page.
    final row = XprsMonitor.instance.stationJson('MTA1B2C3D4')!;
    final r = row['readings'] as Map;
    expect(r['batt'], '87%');
    expect(r['busy'], '12%');
    expect(r['volt'], '4.1V');
  });

  test('hidden digits are measured from the middle of their square', () {
    hear('t:observation f:X1FARX ts:2026-11-30_20:00:00 '
        'pos:41█████,-8█████ acc:50000m');
    final d = XprsDistance.to('X1FARX')!;
    // The middle of 41..42 N, 8..9 W, not its corner.
    expect(d.metres, xprsMetres(me, (lat: 41.5, lon: -8.5)));
    expect(XprsDistance.textTo('X1FARX')!.startsWith('~'), isFalse);
    expect(d.errM, greaterThanOrEqualTo(50000));
  });

  test('nothing when either end has no position', () {
    hear('t:message f:X1QUIET ts:2026-11-30_20:00:00 m:hello');
    expect(XprsDistance.to('X1QUIET'), isNull);
    expect(XprsDistance.to('X1NEVER'), isNull);
    hear('t:observation f:X1NEAR ts:2026-11-30_20:00:00 pos:38.7101,-9.1401');
    XprsDistance.here = () => null;
    expect(XprsDistance.to('X1NEAR'), isNull);
  });
}
