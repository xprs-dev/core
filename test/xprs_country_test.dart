// Which country a place is in (xprsCountryAt): from the outlines in the
// core, on the device, with nothing asked of the network.
import 'package:test/test.dart';
import 'package:xprs_core/src/geo/xprs_country.dart';
import 'package:xprs_core/src/services/xprs/xprs_archivers_known.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  String? at(double lat, double lon) => xprsCountryAt(lat, lon)?.code;

  test('capitals and inland towns', () {
    expect(at(38.72, -9.14), 'PT'); // Lisbon
    expect(at(40.42, -3.70), 'ES'); // Madrid
    expect(at(52.52, 13.40), 'DE'); // Berlin
    expect(at(48.86, 2.35), 'FR'); // Paris
    expect(at(-23.55, -46.63), 'BR'); // São Paulo
    expect(at(40.71, -74.0), 'US'); // New York, on the coast
    expect(at(35.68, 139.69), 'JP'); // Tokyo
  });

  test('either side of a border', () {
    expect(at(38.88, -6.97), 'ES'); // Badajoz
    expect(at(38.88, -7.17), 'PT'); // Elvas
    expect(at(42.51, 1.52), 'AD'); // Andorra la Vella
    expect(at(47.14, 9.52), 'LI'); // Vaduz
  });

  test('islands and the sea', () {
    expect(at(37.74, -25.67), 'PT'); // Ponta Delgada, Azores
    expect(at(32.65, -16.91), 'PT'); // Funchal, Madeira
    expect(at(38.0, -15.0), isNull); // the Atlantic
  });

  test('a pos: value, and names in the app languages', () {
    final c = xprsCountryOfPos('38.72,-9.14')!;
    expect(c.code, 'PT');
    expect(c.name('pt'), 'Portugal');
    expect(xprsCountryOfCode('DE')!.name('de'), 'Deutschland');
    expect(xprsCountryOfCode('DE')!.name('xx'), 'Germany');
    expect(xprsCountryOfPos('nowhere'), isNull);
  });

  test('a place with hidden digits (6.2.1) still has a country', () {
    expect(xprsCountryOfPos('49.7███,8.6███')?.code, 'DE');
    expect(xprsCountryOfPos('-'), isNull);
  });

  test("a station's country from the place its identity said (heard)", () {
    final mon = XprsMonitor.instance..clear();
    const at = 1700000000000;
    mon.offer(
        XprsPacket.parse('t:identity f:X3LISB ts:2023-11-14_22:13:20 '
            'pos:38.7█,-9.1█ acc:10000')!,
        bearer: 'lan',
        rssi: 0,
        selfCallsign: 'X3SELF',
        nowMs: at);
    expect(xprsCountryOfStation('x3lisb')?.code, 'PT');
    expect(xprsCountryOfStation('X3NONE'), isNull);
    mon.clear();
  });
}
