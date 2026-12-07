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

  test('an adopted radio-only archiver gives way to a LAN volunteer', () {
    final pick = XprsArchiverChoice.pick(
        [o('X3BLE1', 'ble'), o('X3LAN1', 'lan')],
        selfBase: 'X1ME', nowMs: now, current: 'X3BLE1');
    expect(pick, 'X3LAN1');
  });

  // Right after a start the heard table is empty and fills as stations are
  // heard: the adopted archiver not heard YET is not gone. It was replaced by
  // the first other archiver heard, one the station could not reach, and its
  // mail went nowhere (2026-12-07, X1YQ0M: X3N5K5 -> X32Z4T).
  test('an adopted archiver not heard yet since the start is kept', () {
    final pick = XprsArchiverChoice.pick(
        [o('X32Z4T', 'rns', up: 99999)],
        selfBase: 'X1ME', nowMs: now, current: 'X3N5K5',
        currentHeardMs: now - 20 * 60 * 1000);
    expect(pick, 'X3N5K5');
  });

  test('an adopted archiver unheard past the forget window is replaced', () {
    final pick = XprsArchiverChoice.pick(
        [o('X32Z4T', 'rns')],
        selfBase: 'X1ME', nowMs: now, current: 'X3N5K5',
        currentHeardMs: now - 13 * 3600 * 1000);
    expect(pick, 'X32Z4T');
  });

  test('the forget window survives a start: reconsider keeps the adopted one',
      () {
    String? adopted = 'X3N5K5';
    var changes = 0;
    final kept = XprsArchiverChoice.instance.reconsider(
        offers: [o('X32Z4T', 'rns')],
        selfBase: 'X1ME',
        autoEnabled: true,
        configured: const [],
        adoptedNow: adopted,
        adoptedHeardMs: now - 60 * 1000,
        nowMs: now,
        adopt: (c) {
          adopted = c;
          changes++;
        });
    expect(kept, 'X3N5K5');
    expect(changes, 0);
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
