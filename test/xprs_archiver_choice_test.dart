import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archiver_choice.dart';

void main() {
  const now = 10 * 3600 * 1000;
  ArchiverOffer o(String c, String bearer, {int agoS = 10, int up = 0}) =>
      ArchiverOffer(
          callsign: c,
          lastHeardMs: now - agoS * 1000,
          bearer: bearer,
          uptimeS: up);

  test('an internet or LAN volunteer beats a radio one', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3BLE1', 'ble', up: 9999), o('X3LAN1', 'lan')],
        selfBase: 'X1ME', nowMs: now);
    expect(pick, 'X3LAN1');
  });

  test('an adopted on-grid archiver is kept against a newcomer', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3LAN1', 'lan'), o('X3RNS1', 'rns', up: 99999)],
        selfBase: 'X1ME', nowMs: now, current: 'X3LAN1');
    expect(pick, 'X3LAN1');
  });

  // The adopted archiver is never replaced automatically: copies go to the
  // stations in reach as well, so there is nothing to gain by switching, and
  // a switch once left a desktop's mail with an archiver it could not reach
  // (2026-12-07, X1YQ0M: X3N5K5 -> X32Z4T).
  test('an adopted radio-only archiver is kept when a LAN one turns up', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3BLE1', 'ble'), o('X3LAN1', 'lan')],
        selfBase: 'X1ME', nowMs: now, current: 'X3BLE1');
    expect(pick, 'X3BLE1');
  });

  test('an adopted archiver not heard at all is kept', () {
    expect(
        XprsArchiverChoice.pick([o('X32Z4T', 'rns', up: 99999)],
            selfBase: 'X1ME', nowMs: now, current: 'X3N5K5'),
        'X3N5K5');
    expect(
        XprsArchiverChoice.pick(const [],
            selfBase: 'X1ME', nowMs: now, current: 'X3N5K5'),
        'X3N5K5');
  });

  test('reconsider keeps the adopted archivers and fills up to two', () {
    final changes = <List<String>>[];
    final list = XprsArchiverChoice.instance.reconsider(
        offers: [o('X32Z4T', 'rns', up: 99999), o('X3THRD', 'rns')],
        selfBase: 'X1ME',
        autoEnabled: true,
        configured: const [],
        adoptedNow: const ['X3N5K5'],
        nowMs: now,
        adopt: changes.add);
    expect(list, ['X3N5K5', 'X32Z4T'],
        reason: 'the one adopted stays first, the best offer joins it');
    expect(changes, [
      ['X3N5K5', 'X32Z4T']
    ]);

    changes.clear();
    final again = XprsArchiverChoice.instance.reconsider(
        offers: [o('X3BEST', 'rns', up: 999999)],
        selfBase: 'X1ME',
        autoEnabled: true,
        configured: const [],
        adoptedNow: list,
        nowMs: now,
        adopt: changes.add);
    expect(again, list, reason: 'a better one heard later changes nothing');
    expect(changes, isEmpty);
  });

  group('three places: the device X3 and two archives besides it', () {
    test('a fresh station adopts the two best it can address', () {
      expect(
          XprsArchiverChoice.fill(
              [o('X3A', 'rns'), o('X3B', 'rns', up: 500), o('X3C', 'ble')],
              selfBase: 'X1ME',
              nowMs: now,
              named: const [],
              adoptedNow: const []),
          ['X3B', 'X3A']);
    });

    test('never the device own X3, never one with no room', () {
      expect(
          XprsArchiverChoice.fill([
            o('X3MINE', 'lan', up: 99999),
            const ArchiverOffer(
                callsign: 'X3FULL',
                lastHeardMs: now,
                bearer: 'rns',
                uptimeS: 99999,
                room: false),
            o('X3OK', 'rns'),
          ],
              selfBase: 'X1ME',
              nowMs: now,
              named: const [],
              adoptedNow: const [],
              exclude: const {'X3MINE'}),
          ['X3OK']);
    });

    test('archives the operator named count toward the two', () {
      final offers = [o('X3A', 'rns'), o('X3B', 'rns')];
      expect(
          XprsArchiverChoice.fill(offers,
              selfBase: 'X1ME',
              nowMs: now,
              named: const ['X3HOME'],
              adoptedNow: const []),
          ['X3A']);
      expect(
          XprsArchiverChoice.fill(offers,
              selfBase: 'X1ME',
              nowMs: now,
              named: const ['X3HOME', 'X3WORK'],
              adoptedNow: const ['X3A']),
          isEmpty,
          reason: 'named enough: the automatic pick stands down');
    });

    test('speed, then hops, then distance decide among equals', () {
      ArchiverOffer r(String c, {int bw = 0, int hops = 0, int? m}) =>
          ArchiverOffer(
              callsign: c,
              lastHeardMs: now - 1000,
              bearer: 'rns',
              bwBytesPerS: bw,
              hops: hops,
              metres: m);
      expect(
          XprsArchiverChoice.ranked([
            r('X3FAR', bw: 2000000, hops: 2, m: 3000000),
            r('X3SLOW', bw: 50000, hops: 1, m: 1000),
            r('X3NEAR', bw: 2000000, hops: 2, m: 20000),
            r('X3CLOSE', bw: 2000000, hops: 1, m: 900000),
          ], selfBase: 'X1ME', nowMs: now)
              .map((e) => e.callsign),
          ['X3CLOSE', 'X3NEAR', 'X3FAR', 'X3SLOW']);
    });

    test('a pick gone for a week while another is reachable is replaced',
        () {
      const week = 7 * 24 * 3600 * 1000;
      final offers = [o('X3NEW', 'rns')];
      expect(
          XprsArchiverChoice.fill(offers,
              selfBase: 'X1ME',
              nowMs: now + week + 60000,
              named: const [],
              adoptedNow: const ['X3GONE', 'X3LIVE'],
              lastReachMs: {'X3GONE': now, 'X3LIVE': now + week}),
          ['X3LIVE'],
          reason: 'the fresh offer is too old by then to be picked');
      expect(
          XprsArchiverChoice.fill(
              [
                ArchiverOffer(
                    callsign: 'X3NEW',
                    lastHeardMs: now + week,
                    bearer: 'rns')
              ],
              selfBase: 'X1ME',
              nowMs: now + week + 60000,
              named: const [],
              adoptedNow: const ['X3GONE', 'X3LIVE'],
              lastReachMs: {'X3GONE': now, 'X3LIVE': now + week}),
          ['X3LIVE', 'X3NEW']);
    });

    test('everything out of reach: nothing is replaced', () {
      const week = 7 * 24 * 3600 * 1000;
      expect(
          XprsArchiverChoice.fill(const [],
              selfBase: 'X1ME',
              nowMs: now + 2 * week,
              named: const [],
              adoptedNow: const ['X3A', 'X3B'],
              lastReachMs: {'X3A': now, 'X3B': now}),
          ['X3A', 'X3B'],
          reason: 'offline is no evidence against any of them');
    });

    test('auto-selection off: the picks stand down', () {
      final changes = <List<String>>[];
      final list = XprsArchiverChoice.instance.reconsider(
          offers: [o('X3A', 'rns')],
          selfBase: 'X1ME',
          autoEnabled: false,
          configured: const ['X3HOME'],
          adoptedNow: const ['X3A'],
          nowMs: now,
          adopt: changes.add);
      expect(list, ['X3HOME']);
      expect(changes, [<String>[]]);
    });
  });

  test('ranked: internet and LAN first, a stale claim left out', () {
    final r = XprsArchiverChoice.ranked(
        [o('X3BLE1', 'ble', up: 9999), o('X3OLD', 'rns', agoS: 7 * 3600),
         o('X3RNS1', 'rns')],
        selfBase: 'X1ME', nowMs: now);
    expect(r.map((e) => e.callsign), ['X3RNS1', 'X3BLE1']);
  });

  test('a radio-only archiver is kept while nothing better is heard', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3BLE1', 'ble'), o('X3BLE2', 'ble', up: 99999)],
        selfBase: 'X1ME', nowMs: now, current: 'X3BLE1');
    expect(pick, 'X3BLE1');
  });

  test('a stale LAN claim does not displace the radio archiver', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3BLE1', 'ble'), o('X3LAN1', 'lan', agoS: 7 * 3600)],
        selfBase: 'X1ME', nowMs: now, current: 'X3BLE1');
    expect(pick, 'X3BLE1');
  });

  test('among equals on the bearer: room first, then what keeps it going',
      () {
    ArchiverOffer r(String c, {bool room = true, int rank = 0}) =>
        ArchiverOffer(
            callsign: c,
            lastHeardMs: now - 10000,
            bearer: 'rns',
            uptimeS: 99999,
            room: room,
            rank: rank);
    expect(
        XprsArchiverChoice.pick([r('X3GRID'), r('X3SOLAR', rank: 121)],
            selfBase: 'X1ME', nowMs: now),
        'X3SOLAR');
    expect(
        XprsArchiverChoice.pick(
            [r('X3FULL', room: false, rank: 121), r('X3GRID')],
            selfBase: 'X1ME', nowMs: now),
        'X3GRID',
        reason: 'room:no is never chosen over one with room');
  });
}
