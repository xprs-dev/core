// Far-away people listed as Nearby (2026-12-07).
//
// A phone on a home LAN showed people on other continents under "Nearby".
// Their identities, a few minutes old, arrived on the LAN broadcast with no
// `via:`: the home server re-aired them, from a history answer and from its
// web page's visitors. The monitor stamped "heard on the LAN" for every copy,
// and presence, the station list and the reachable count read that stamp.
//
// XPRS.md, "Being told about a packet is not hearing its author": only a
// packet heard first-hand -- no `via:`, composed in the last ten minutes, and
// on a LAN from the author's own address -- places its author on a bearer.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final mon = XprsMonitor.instance;
  const t0 = 1700000000000;
  setUp(mon.clear);

  String ts(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}_'
        '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }

  bool hear(String wire, String bearer, int at, {String peer = ''}) =>
      mon.offer(XprsPacket.parse(wire)!,
          bearer: bearer, selfCallsign: 'X1SELF', nowMs: at, peer: peer);

  List<String> firstHand(String call, int now) =>
      mon.stations[call]!.bearersFirstHand(now, 15 * 60 * 1000);

  test('a replay marked with via: places nobody on the LAN', () {
    final got = hear(
        't:identity f:X1FAR1 ts:${ts(t0 - 11000)} via:X3HOME k:npub1x',
        'lan', t0,
        peer: '192.168.1.10');
    expect(got, isFalse);
    expect(firstHand('X1FAR1', t0 + 1000), isEmpty);
    expect(mon.stations['X1FAR1']!.bearersFresh(t0 + 1000, 900000), ['lan'],
        reason: 'still recorded as how the copy reached us');
    expect(mon.directlyHeardOn('lan', nowMs: t0 + 1000), isNot(contains('X1FAR1')));
    expect(mon.reachableCount(nowMs: t0 + 1000), 0);
  });

  test('an unmarked replay of an old packet places nobody either', () {
    // An older build replays without via:; the age gives it away.
    final got = hear('t:message f:X1FAR2 ts:${ts(t0 - 3 * 86400000)} m:old', 'lan', t0,
        peer: '192.168.1.10');
    expect(got, isFalse);
    expect(firstHand('X1FAR2', t0 + 1000), isEmpty);
  });

  test('a replay says when its author spoke, not that they speak now', () {
    // The census (XprsActivity) calls somebody heard now when they said
    // something in the last minutes. A catch-up after a start replays days
    // of a room at once: stamped on arrival, every author in it was heard
    // now, and a phone with 67 active in the day showed 136 (2027-01-01).
    hear('t:message f:X1OLD1 ts:${ts(t0 - 3 * 86400000)} m:old', 'lan', t0,
        peer: '192.168.1.10');
    expect(mon.saidMs('X1OLD1'), t0 - 3 * 86400000);
    // Said just now, first-hand: now.
    hear('t:message f:X1NEW1 ts:${ts(t0 - 2000)} m:new', 'lan', t0,
        peer: '192.168.1.40');
    expect(mon.saidMs('X1NEW1'), t0 - 2000);
    // An older replay after a newer packet takes nothing back.
    hear('t:message f:X1NEW1 ts:${ts(t0 - 86400000)} m:older', 'lan', t0 + 1000,
        peer: '192.168.1.10');
    expect(mon.saidMs('X1NEW1'), t0 - 2000);
    // A clock ahead of ours is now, not later; no clock at all is arrival.
    hear('t:message f:X1FUT1 ts:${ts(t0 + 3600000)} m:x', 'lan', t0,
        peer: '192.168.1.41');
    expect(mon.saidMs('X1FUT1'), t0);
    hear('t:message f:X3NOCLK m:x', 'ble', t0);
    expect(mon.saidMs('X3NOCLK'), t0);
    // Over Reticulum the same: an archive's answer is old words.
    mon.noteRemote('X1OLD2',
        nowMs: t0,
        saying: XprsPacket.parse(
            't:message f:X1OLD2 d:X1SELF ts:${ts(t0 - 7200000)} m:old')!);
    expect(mon.saidMs('X1OLD2'), t0 - 7200000);
    // And its identity announcement is still nothing said.
    hear('t:identity f:X1IDEN ts:${ts(t0)} k:npub1x', 'lan', t0,
        peer: '192.168.1.42');
    expect(mon.saidMs('X1IDEN'), 0);
  });

  test('a phone airing its person, its device and a bot stays theirs', () {
    const phone = '192.168.1.30';
    for (final c in ['X1MINE', 'X3MINE', 'X2MINE']) {
      expect(hear('t:observation f:$c ts:${ts(t0)}', 'lan', t0, peer: phone), isTrue);
    }
    expect(mon.lanRelays, isNot(contains(phone)));
  });

  test('a phone beaconing from its own address is first-hand on the LAN', () {
    expect(hear('t:observation f:X1NEAR ts:${ts(t0)}', 'lan', t0, peer: '192.168.1.20'),
        isTrue);
    expect(hear('t:message f:X1NEAR ts:${ts(t0 + 5000)} m:hi', 'lan', t0 + 5000,
            peer: '192.168.1.20'),
        isTrue);
    expect(firstHand('X1NEAR', t0 + 6000), ['lan']);
    expect(mon.reachableCount(nowMs: t0 + 6000), 1);
  });

  test('a fresh unmarked copy from a server address does not place its author', () {
    // The server's own beacon makes its address the server's.
    hear('t:observation f:X3HOME ts:${ts(t0)}', 'lan', t0, peer: '192.168.1.10');
    final got = hear('t:identity f:X1FAR3 ts:${ts(t0 - 20000)} k:npub1y', 'lan', t0 + 100,
        peer: '192.168.1.10');
    expect(got, isFalse, reason: 'the address is X3HOME\'s, not X1FAR3\'s');
    expect(firstHand('X1FAR3', t0 + 1000), isEmpty);
  });

  test('an address airing many people\'s beacons is an archiver, not their machine', () {
    const relay = '192.168.1.10';
    hear('t:observation f:X3HOME ts:${ts(t0)}', 'lan', t0, peer: relay);
    for (final c in ['X1AAAA', 'X1BBBB', 'X1CCCC', 'X1DDDD', 'X1EEEE']) {
      hear('t:observation f:$c ts:${ts(t0)}', 'lan', t0 + 10, peer: relay);
    }
    expect(mon.lanRelays, contains(relay));
    expect(hear('t:observation f:X1FFFF ts:${ts(t0)}', 'lan', t0 + 20, peer: relay),
        isFalse);
    expect(firstHand('X1AAAA', t0 + 30), ['lan'],
        reason: 'heard before the address gave itself away; it ages out');
    expect(hear('t:observation f:X1BBBB ts:${ts(t0 + 25)}', 'lan', t0 + 25, peer: relay),
        isFalse,
        reason: 'from the second person on, the address speaks for nobody');
    expect(firstHand('X1FFFF', t0 + 30), isEmpty);
    expect(hear('t:observation f:X3HOME ts:${ts(t0 + 40)}', 'lan', t0 + 40, peer: relay),
        isTrue,
        reason: 'the server still speaks for itself');
  });

  test('a visitor across the internet is heard, but not on the LAN', () {
    mon.noteVisitor('X1WEB1', nowMs: t0, local: false);
    expect(mon.directlyHeardOn('lan', nowMs: t0 + 1000), contains('X1WEB1'),
        reason: 'hears: names a visitor this station serves (12.8.1)');
    expect(firstHand('X1WEB1', t0 + 1000), isEmpty);
    expect(mon.heardLocally('X1WEB1', nowMs: t0 + 1000), isFalse);

    mon.noteVisitor('X1WEB2', nowMs: t0, local: true);
    expect(firstHand('X1WEB2', t0 + 1000), ['lan']);
  });

  test('a Bluetooth beacon heard first-hand stays first-hand', () {
    expect(hear('t:observation f:X1BLE1 ts:${ts(t0)}', 'ble', t0), isTrue);
    expect(firstHand('X1BLE1', t0 + 1000), ['ble']);
  });
}
