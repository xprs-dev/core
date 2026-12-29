import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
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

  test('reconsider keeps the adopted archivers and fills up to the target', () {
    final changes = <List<String>>[];
    final list = XprsArchiverChoice.instance.reconsider(
        offers: [o('X32Z4T', 'rns', up: 99999), o('X3THRD', 'rns')],
        selfBase: 'X1ME',
        autoEnabled: true,
        configured: const [],
        adoptedNow: const ['X3N5K5'],
        nowMs: now,
        adopt: changes.add);
    expect(list, ['X3N5K5', 'X32Z4T', 'X3THRD'],
        reason: 'the one adopted stays first, the best offers join it');
    expect(changes, [
      ['X3N5K5', 'X32Z4T', 'X3THRD']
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

  group('four places: the device X3 and three archives besides it', () {
    test('a fresh station adopts the three best it can address', () {
      expect(
          XprsArchiverChoice.fill(
              [o('X3A', 'rns'), o('X3B', 'rns', up: 500), o('X3C', 'ble')],
              selfBase: 'X1ME',
              nowMs: now,
              named: const [],
              adoptedNow: const []),
          ['X3B', 'X3A', 'X3C']);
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

    test('archives the operator named count toward the three', () {
      final offers = [o('X3A', 'rns'), o('X3B', 'rns')];
      expect(
          XprsArchiverChoice.fill(offers,
              selfBase: 'X1ME',
              nowMs: now,
              named: const ['X3HOME'],
              adoptedNow: const []),
          ['X3A', 'X3B']);
      expect(
          XprsArchiverChoice.fill(offers,
              selfBase: 'X1ME',
              nowMs: now,
              named: const ['X3HOME', 'X3WORK', 'X3CLUB'],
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

    test('one archive heard now, the second place filled when another is',
        () {
      var picks = XprsArchiverChoice.fill([o('X3A', 'rns')],
          selfBase: 'X1ME', nowMs: now, named: const [], adoptedNow: const []);
      expect(picks, ['X3A']);
      picks = XprsArchiverChoice.fill([o('X3B', 'rns')],
          selfBase: 'X1ME', nowMs: now, named: const [], adoptedNow: picks);
      expect(picks, ['X3A', 'X3B'],
          reason: 'X3A kept although it is not heard this round');
    });

    test('an archive the operator named is never replaced, however long gone',
        () {
      const week = 7 * 24 * 3600 * 1000;
      final list = XprsArchiverChoice.instance.reconsider(
          offers: [
            ArchiverOffer(
                callsign: 'X3NEW', lastHeardMs: now + 5 * week, bearer: 'rns')
          ],
          selfBase: 'X1ME',
          autoEnabled: true,
          configured: const ['X3MINE'],
          adoptedNow: const ['X3LIVE'],
          lastReachMs: {'X3MINE': now, 'X3LIVE': now + 5 * week},
          nowMs: now + 5 * week + 1000,
          adopt: (_) {});
      expect(list, ['X3MINE', 'X3LIVE', 'X3NEW']);
    });

    test('a replaced pick is replaced by the best one in reach', () {
      const week = 7 * 24 * 3600 * 1000;
      final t = now + week + 60000;
      ArchiverOffer at(String c, {int up = 0, String bearer = 'rns'}) =>
          ArchiverOffer(
              callsign: c, lastHeardMs: t - 1000, bearer: bearer, uptimeS: up);
      expect(
          XprsArchiverChoice.fill(
              [at('X3RADIO', bearer: 'ble', up: 9999999), at('X3NET', up: 10)],
              selfBase: 'X1ME',
              nowMs: t,
              named: const [],
              adoptedNow: const ['X3GONE', 'X3LIVE'],
              lastReachMs: {'X3GONE': now, 'X3LIVE': t}),
          ['X3LIVE', 'X3NET', 'X3RADIO']);
    });

    test('a fresh pick gives way to a clearly better archive within the hour',
        () {
      // A desktop at first start picked two boards before it learned that
      // X3N5K5 runs on the grid with a backup (2026-12-19).
      ArchiverOffer at(String c, {int rank = 0}) => ArchiverOffer(
          callsign: c, lastHeardMs: now - 1000, bearer: 'rns', rank: rank);
      final offers = [at('X3BOARD'), at('X3PI'), at('X3SERVER', rank: 3)];
      final settling = XprsArchiverChoice.fill(offers,
          selfBase: 'X1ME',
          nowMs: now,
          named: const [],
          adoptedNow: const ['X3BOARD', 'X3PI'],
          adoptedAtMs: {'X3BOARD': now - 60000, 'X3PI': now - 60000});
      expect(settling, ['X3SERVER', 'X3PI', 'X3BOARD']);
      final settled = XprsArchiverChoice.fill(offers,
          selfBase: 'X1ME',
          nowMs: now,
          named: const [],
          adoptedNow: const ['X3BOARD', 'X3PI'],
          adoptedAtMs: {'X3BOARD': now - 2 * 3600000, 'X3PI': now - 60000});
      expect(settled, ['X3BOARD', 'X3SERVER', 'X3PI'],
          reason: 'X3BOARD has settled; X3PI is still young and gives way');
    });

    test('reliability first: an always-on server beats a phone with a battery',
        () {
      // 13.0.4 alone ranks "survives an outage" first, and a phone says it
      // has a battery (2026-12-19, a fresh desktop dropped n5 for one).
      final phone = ArchiverOffer(
          callsign: 'X3PHON', lastHeardMs: now, bearer: 'rns', rank: 121);
      final server = ArchiverOffer(
          callsign: 'X3SERV',
          lastHeardMs: now,
          bearer: 'rns',
          rank: 21,
          looksAlwaysOn: true);
      expect(
          XprsArchiverChoice.ranked([phone, server],
                  selfBase: 'X1ME', nowMs: now)
              .map((o) => o.callsign),
          ['X3SERV', 'X3PHON']);
    });

    test('measured beats claimed: heard all week beats a large store', () {
      final steady = ArchiverOffer(
          callsign: 'X3STDY', lastHeardMs: now, bearer: 'rns', seenSlots: 27);
      final claims = ArchiverOffer(
          callsign: 'X3CLAI',
          lastHeardMs: now,
          bearer: 'rns',
          looksAlwaysOn: true);
      expect(steady.reliability, 3);
      expect(claims.reliability, 2);
      expect(XprsArchiverChoice.compare(steady, claims), lessThan(0));
    });

    test('the week of slots: marked once per slot, forgotten after a week, '
        'kept across a restart', () {
      final c = XprsArchiverChoice.instance..importSeen('');
      const slot = 6 * 3600 * 1000;
      var t = 1000 * slot;
      ArchiverOffer heard(String call) =>
          ArchiverOffer(callsign: call, lastHeardMs: t, bearer: 'rns');
      expect(c.noteHeard([heard('X3A')], t), isTrue);
      expect(c.noteHeard([heard('X3A')], t + 60000), isFalse,
          reason: 'the same slot again');
      for (var i = 1; i < 10; i++) {
        t += slot;
        c.noteHeard([heard('X3A')], t);
      }
      expect(c.seenSlots('X3A', t), 10);
      final kept = c.exportSeen();
      c.importSeen(kept);
      expect(c.seenSlots('X3A', t), 10, reason: 'kept across a restart');
      expect(c.seenSlots('X3A', t + 25 * slot), 3,
          reason: 'only the slots still inside the week count');
      expect(c.seenSlots('X3A', t + 40 * slot), 0);
      // Not heard lately: nothing is marked.
      expect(
          c.noteHeard([
            ArchiverOffer(
                callsign: 'X3OLD', lastHeardMs: t - 3600000, bearer: 'rns')
          ], t),
          isFalse);
      c.importSeen('');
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

    test('a restart keeps the picks and when each was last reachable',
        () async {
      final prefs = await PreferencesService.instance();
      prefs.xprsArchiverAdopted = 'X3N5K5'; // one value, as before 2026-12-19
      expect(prefs.xprsArchiversAdopted, ['X3N5K5']);
      prefs.xprsArchiversAdopted = ['X3N5K5', 'X36XK2'];
      prefs.xprsArchiverReachMs = {'X3N5K5': 1000, 'X36XK2': 2000};
      final again = await PreferencesService.instance();
      expect(again.xprsArchiversAdopted, ['X3N5K5', 'X36XK2']);
      expect(again.xprsArchiverReachMs, {'X3N5K5': 1000, 'X36XK2': 2000});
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

  group('an archive is chosen by whether it answered', () {
    late XprsArchiverChoice c;
    const hour = 3600 * 1000;
    ArchiverOffer v(String call, {int up = 100}) => ArchiverOffer(
        callsign: call, lastHeardMs: now - 1000, bearer: 'rns', uptimeS: up,
        reach: c.reachOf(call, now));
    setUp(() => c = XprsArchiverChoice.instance..importVisits(''));

    test('one that answered goes before one that says more of itself', () {
      c.noteVisit('X3QUIET', false, now - 2 * hour);
      c.noteVisit('X3QUIET', false, now - hour);
      c.noteVisit('X3THERE', true, now - hour);
      final r = XprsArchiverChoice.ranked(
          [v('X3QUIET', up: 999999), v('X3NEVER'), v('X3THERE')], selfBase: 'X1ME', nowMs: now);
      expect([for (final o in r) o.callsign], ['X3THERE', 'X3NEVER', 'X3QUIET']);
    });

    test('one failure is a bad moment, not a verdict', () {
      c.noteVisit('X3A', true, now - hour);
      c.noteVisit('X3A', false, now);
      expect(c.reachOf('X3A', now), 1);
      c.noteVisit('X3A', false, now);
      expect(c.reachOf('X3A', now), -1);
      c.noteVisit('X3A', true, now);
      expect(c.reachOf('X3A', now), 1);
    });

    test('a pick that did not answer for a day gives way to one that does', () {
      c.noteVisit('X3QUIET', false, now - 25 * hour);
      c.noteVisit('X3QUIET', false, now - hour);
      List<String> fill(List<ArchiverOffer> offers) => XprsArchiverChoice.fill(offers,
          selfBase: 'X1ME', nowMs: now, named: const [], adoptedNow: const ['X3QUIET', 'X3A', 'X3B'],
          unansweredSinceMs: c.unansweredSinceMs);
      expect(fill([v('X3NEVER')]), ['X3QUIET', 'X3A', 'X3B'], reason: 'nobody better is known');
      c.noteVisit('X3THERE', true, now);
      expect(fill([v('X3NEVER'), v('X3THERE')]), ['X3THERE', 'X3A', 'X3B']);
    });

    test('they are visited one after another, and again twelve hours later', () {
      final offers = [v('X3A', up: 3), v('X3B', up: 2), v('X3C', up: 1)];
      final order = <String?>[];
      for (var i = 0; i < 4; i++) {
        final n = c.toMeasure(offers, selfBase: 'X1ME', nowMs: now, exclude: {'X3C'});
        order.add(n);
        if (n != null) c.noteVisit(n, true, now);
      }
      expect(order, ['X3A', 'X3B', null, null]);
      final later = now + 13 * hour;
      expect(
          c.toMeasure([for (final x in ['X3A', 'X3B']) ArchiverOffer(callsign: x, lastHeardMs: later, bearer: 'rns')],
              selfBase: 'X1ME', nowMs: later),
          'X3A');
    });

    test('kept between starts', () {
      c.noteVisit('X3A', true, now);
      c.noteVisit('X3B', false, now);
      c.noteVisit('X3B', false, now);
      final line = c.exportVisits();
      c.importVisits(line);
      expect(c.reachOf('X3A', now), 1);
      expect(c.reachOf('X3B', now), -1);
    });
  });
}
