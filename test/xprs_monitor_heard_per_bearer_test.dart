// The BLE5 lane is the bearer `ble` here (kBearers).
// The station list wapps read (hal_xprs_stations) says how long ago each
// station was heard on each bearer: Check-in lists only stations heard over
// BLE5 in the last ten minutes, and the newest bearer alone would lose a
// station heard on Bluetooth a moment before a LAN packet arrived.
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final mon = XprsMonitor.instance;
  const t0 = 1700000000000;
  setUp(mon.clear);

  Map<String, dynamic> row(String call, int now) {
    final s = jsonDecode(mon.stationsJson(nowMs: now)) as List;
    final items = (s.first as Map)['items'] as List;
    return items.cast<Map<String, dynamic>>().firstWhere((r) => r['id'] == call);
  }

  String ts(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}_'
        '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }

  void hear(String call, String bearer, int at, {int rssi = 0}) => mon.offer(
      XprsPacket.parse('t:observation f:$call link:$bearer ts:${ts(at)}')!,
      bearer: bearer,
      rssi: rssi,
      selfCallsign: 'X3SELF',
      nowMs: at);

  test('each bearer with how long ago it was heard on it', () {
    hear('X3BLE1', 'ble', t0, rssi: -61);
    hear('X3BLE1', 'lan', t0 + 30000);
    final r = row('X3BLE1', t0 + 42000);
    expect(r['heard'], {'ble': 42, 'lan': 12});
    expect(r['subtitle'], startsWith('LAN'), reason: 'the newest bearer, as before');
  });

  test('a station only on the LAN has no Bluetooth age', () {
    hear('X3LAN1', 'lan', t0);
    expect((row('X3LAN1', t0 + 1000)['heard'] as Map).containsKey('ble'), isFalse);
  });

  test('a copy relayed onto the LAN is heard there, not direct there', () {
    hear('X3LORA', 'lora', t0);
    mon.offer(
        XprsPacket.parse('t:observation f:X3LORA link:lora ts:${ts(t0)} via:X3PI00')!,
        bearer: 'lan',
        selfCallsign: 'X3SELF',
        nowMs: t0 + 2000);
    final r = row('X3LORA', t0 + 5000);
    expect(r['heard'], {'lora': 5, 'lan': 3});
    expect(r['direct'], {'lora': 5}, reason: 'the LAN copy came through X3PI00');
  });

  test('a station on the LAN itself is direct there', () {
    hear('X3LAN2', 'lan', t0);
    expect(row('X3LAN2', t0 + 4000)['direct'], {'lan': 4});
  });

  test('a packet replayed from a store (an old ts:, no via:) is not direct', () {
    mon.offer(
        XprsPacket.parse('t:observation f:X3FAR9 link:lan ts:${ts(t0 - 3600 * 1000)}')!,
        bearer: 'lan',
        selfCallsign: 'X3SELF',
        nowMs: t0);
    final r = row('X3FAR9', t0 + 1000);
    expect(r['heard'], {'lan': 1}, reason: 'heard on the LAN all the same');
    expect(r['direct'], isEmpty, reason: 'an hour old: X3FAR9 is not in front of us');
  });

  void lan(String wire, String peer, int at) => mon.offer(XprsPacket.parse(wire)!,
      bearer: 'lan', selfCallsign: 'X3SELF', nowMs: at, peer: peer);

  test('a far station forwarded onto the LAN without via: is not direct', () {
    // What 192.168.178.118 did on 2026-12-07: X36XK2, a server across the
    // internet, answered over Reticulum and a phone put the answer on the
    // LAN as it came, no `via:`, a fresh `ts:`.
    lan('t:observation f:X1WATT ts:${ts(t0)}', '10.0.0.18', t0);
    lan('t:result f:X36XK2 d:X3SELF ts:${ts(t0)} r:481f03 code:202', '10.0.0.18', t0 + 500);
    lan('t:service f:X36XK2 serve:archive ts:${ts(t0)}', '10.0.0.22', t0 + 600);
    final r = row('X36XK2', t0 + 1000);
    expect(r['heard'], {'lan': 0}, reason: 'heard on the LAN, as it was');
    expect(r['direct'], isEmpty, reason: 'never from an address of its own');
    expect(row('X1WATT', t0 + 1000)['direct'], {'lan': 1});
  });

  test('a station that asked from its address is direct by its other packets too', () {
    // X3PPDW on the Pi beacons rarely but asks often (cmd:history).
    lan('t:command f:X3PPDW d:X3XFKD ts:${ts(t0)} cmd:history', '10.0.0.61', t0);
    lan('t:result f:X3PPDW d:X3A9HM ts:${ts(t0 + 400000)} r:abcdef code:404', '10.0.0.61', t0 + 400000);
    expect(row('X3PPDW', t0 + 401000)['direct'], {'lan': 1});
    // Somebody else's result put on the LAN from that address says nothing.
    lan('t:result f:X3OTHR d:X3A9HM ts:${ts(t0 + 400000)} r:abcdef code:404', '10.0.0.61', t0 + 400000);
    expect(row('X3OTHR', t0 + 401000)['direct'], isEmpty);
  });
}
