// A station says what machine it is (`kind:` on its own t:observation,
// XPRS.md 15.5), and a relayed packet says, leg by leg, which radio each
// station on its road used: the Devices list shows "X3SQS6 (Heltec V3)"
// and "through X3PTZM (WiFi network), then LoRa".
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_observation.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final mon = XprsMonitor.instance;
  const t0 = 1700000000000;
  setUp(mon.clear);

  void offer(String wire, String bearer, {int at = t0}) => mon.offer(
      XprsPacket.parse(wire)!,
      bearer: bearer,
      selfCallsign: 'X3SELF',
      nowMs: at);

  group('xprsMachineWord', () {
    test('board ids and program words pass, lowercased', () {
      expect(xprsMachineWord('heltec-v3'), 'heltec-v3');
      expect(xprsMachineWord('SenseCAP-P1-Pro'), 'sensecap-p1-pro');
      expect(xprsMachineWord('android'), 'android');
    });
    test('anything a screen could not show is refused', () {
      expect(xprsMachineWord(null), isNull);
      expect(xprsMachineWord(''), isNull);
      expect(xprsMachineWord('-x'), isNull);
      expect(xprsMachineWord('a b'), isNull);
      expect(xprsMachineWord('x' * 25), isNull);
      expect(xprsMachineWord('<img>'), isNull);
    });
  });

  group('xprsOwnMachine', () {
    test('a phone is its system, a desktop its OS, the server edition server',
        () {
      expect(xprsOwnMachine(os: 'android', edition: 'server'), 'android');
      expect(xprsOwnMachine(os: 'ios', edition: 'app'), 'ios');
      expect(xprsOwnMachine(os: 'linux', edition: 'app'), 'linux');
      expect(xprsOwnMachine(os: 'windows', edition: 'app'), 'windows');
      expect(xprsOwnMachine(os: 'linux', edition: 'server'), 'server');
    });
  });

  test('the composer puts kind: on the observation, before hears:', () {
    final p = xprsComposeObservation(
        self: 'X3SELF',
        link: 'lan',
        heard: const ['X3AAAA'],
        budget: XprsPacket.maxBytes,
        machine: 'server')!;
    expect(p['kind'], 'server');
    expect(p['hears'], 'X3AAAA');
    final none = xprsComposeObservation(
        self: 'X3SELF',
        link: 'lan',
        heard: const [],
        budget: XprsPacket.maxBytes,
        machine: 'bad word')!;
    expect(none.has('kind'), isFalse);
  });

  test('machine is kept from the observation and survives other packets', () {
    offer('t:observation f:X3SQS6 link:lora kind:heltec-v3 peers:0', 'lora');
    expect(mon.stationJson('X3SQS6', nowMs: t0)!['machine'], 'heltec-v3');
    offer('t:service f:X3SQS6 serve:archive fw:0.7.11', 'lora', at: t0 + 1000);
    expect(mon.stationJson('X3SQS6', nowMs: t0 + 1000)!['machine'],
        'heltec-v3');
  });

  test('kind: on another packet type is not a machine', () {
    offer('t:warning f:X3WARN kind:fire', 'lora');
    expect(mon.stationJson('X3WARN', nowMs: t0)!.containsKey('machine'),
        isFalse);
  });

  test('a direct station has no route', () {
    offer('t:observation f:X3NEAR link:ble kind:tdeck peers:0', 'ble');
    expect(mon.stationJson('X3NEAR', nowMs: t0)!.containsKey('route'),
        isFalse);
  });

  test('one relay: our leg by the bearer, its leg by what it hears', () {
    // The relay, heard on the LAN, says it hears X3SQS6 on LoRa.
    offer('t:observation f:X3PTZM link:lora kind:android hears:X3SQS6 peers:1',
        'lan');
    offer('t:observation f:X3PTZM link:ble hears:X1AAAA peers:1', 'lan');
    // X3SQS6's packet reaches us through it.
    offer('t:message f:X3SQS6 via:X3PTZM m:hi', 'lan', at: t0 + 2000);
    offer('t:observation f:X3SQS6 link:lora kind:heltec-v3 via:X3PTZM peers:0',
        'lan',
        at: t0 + 3000);
    final r = mon.stationJson('X3SQS6', nowMs: t0 + 3000)!;
    expect(r['machine'], 'heltec-v3');
    expect(r['route'], [
      {'call': 'X3PTZM', 'over': 'lan', 'machine': 'android'},
      {'call': 'X3SQS6', 'over': 'lora', 'machine': 'heltec-v3'},
    ]);
  });

  test('two relays, nearest first; a leg nobody stated is empty', () {
    offer('t:observation f:X3NEAR link:ble hears:X3MIDL peers:1', 'ble');
    offer('t:message f:X3FARR via:X3MIDL,X3NEAR m:hi', 'ble', at: t0 + 1000);
    final r = mon.stationJson('X3FARR', nowMs: t0 + 1000)!;
    expect(r['route'], [
      {'call': 'X3NEAR', 'over': 'ble'},
      {'call': 'X3MIDL', 'over': 'ble'},
      {'call': 'X3FARR', 'over': ''},
    ]);
  });
}
