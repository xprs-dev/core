// What the Android status notification counts as "n reachable": stations
// heard recently on a local (BLE, LAN) or regional (LoRa) bearer.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final mon = XprsMonitor.instance;
  const t0 = 1700000000000;
  // Composed when heard: only a first-hand packet (no via:, a fresh ts:, on
  // the LAN from the author's own address -- a beacon makes it theirs) puts
  // a station in reach.
  String ts(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}_'
        '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }

  XprsPacket status(String from, [int at = t0]) =>
      XprsPacket.parse('t:observation f:$from ts:${ts(at)}')!;

  setUp(mon.clear);

  test('stations on BLE, LAN and LoRa count once each; our own echo does not', () {
    expect(mon.reachableCount(nowMs: t0), 0);
    mon.offer(status('X1BLE'), bearer: 'ble', selfCallsign: 'X3SELF', nowMs: t0);
    mon.offer(status('X1LAN'), bearer: 'lan', selfCallsign: 'X3SELF', nowMs: t0);
    mon.offer(status('X1LORA'), bearer: 'lora', selfCallsign: 'X3SELF', nowMs: t0);
    mon.offer(status('X1LAN'), bearer: 'ble', selfCallsign: 'X3SELF', nowMs: t0);
    mon.offer(status('X3SELF'), bearer: 'lan', selfCallsign: 'X3SELF', nowMs: t0);
    expect(mon.reachableCount(nowMs: t0), 3);
  });

  test('a copy somebody re-aired puts nobody in reach', () {
    mon.offer(XprsPacket.parse('t:observation f:X1FAR ts:${ts(t0)} via:X3HOME')!,
        bearer: 'lan', selfCallsign: 'X3SELF', nowMs: t0);
    expect(mon.reachableCount(nowMs: t0), 0);
  });

  test('a station that went quiet stops counting', () {
    mon.offer(status('X1BLE'), bearer: 'ble', selfCallsign: 'X3SELF', nowMs: t0);
    final later = t0 + XprsMonitor.staleAfter.inMilliseconds + 1000;
    mon.offer(status('X1LORA', later), bearer: 'lora', selfCallsign: 'X3SELF', nowMs: later);
    expect(mon.reachableCount(nowMs: later), 1);
  });
}
