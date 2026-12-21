// A key made at random asks hub1 whether its callsign is taken
// (XprsCallsignFree, XPRS.md 6.4.2). The answer is hub1's own `history`
// API; offline it is "unknown" and the key is kept.
import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_callsign_free.dart';

const _mine = 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f';
const _theirs =
    'npub1watt585dqju7agda06973etnhyad6n9l6wy2heamr0mxw0nmgl5sdrsnac';

String _answer(List<Map<String, Object?>> rows) =>
    jsonEncode({'ok': true, 'count': rows.length, 'rows': rows});

Map<String, Object?> _row(String call, String npub, {String sig = 'verified'}) =>
    {
      'type': 'identity',
      'from': call,
      'sig': sig,
      'wire': 't:identity f:$call ts:2026-12-21_01:35:58 k:$npub sig:x',
    };

void main() {
  tearDown(XprsCallsignFree.debugReset);

  test('the ask is the station API, for the bare callsign', () {
    final u = XprsCallsignFree.urlFor('x1watt-2');
    expect(u.host, 'hub1.xprs.dev');
    expect(u.scheme, 'https');
    expect(u.path, '/api/xprs/history');
    expect(u.queryParameters['kind'], 'identity');
    expect(u.queryParameters['call'], 'X1WATT');
  });

  test('another key holding it: taken', () {
    expect(
        XprsCallsignFree.verdictOf(
            _answer([_row('X1WATT', _theirs)]), 'X1WATT', _mine),
        XprsCallsignVerdict.taken);
  });

  test('our own key holding it: free', () {
    expect(
        XprsCallsignFree.verdictOf(
            _answer([_row('X1WATT', _mine)]), 'X1WATT', _mine),
        XprsCallsignVerdict.free);
  });

  test('nobody: free; rows that prove nothing are not a holder', () {
    expect(XprsCallsignFree.verdictOf(_answer([]), 'X1WATT', _mine),
        XprsCallsignVerdict.free);
    expect(
        XprsCallsignFree.verdictOf(
            _answer([
              _row('X1WATT', _theirs, sig: 'unverified'),
              _row('X1OTHER', _theirs),
              {'type': 'identity', 'sig': 'verified',
                'wire': 't:identity f:X1WATT nick:Somebody sig:x'},
            ]),
            'X1WATT',
            _mine),
        XprsCallsignVerdict.free);
  });

  test('an answer that is not one: unknown', () {
    expect(XprsCallsignFree.verdictOf('<html>', 'X1WATT', _mine),
        XprsCallsignVerdict.unknown);
    expect(XprsCallsignFree.verdictOf('{"ok":false}', 'X1WATT', _mine),
        XprsCallsignVerdict.unknown);
  });

  test('offline, or hub1 slow: unknown, and the key is kept', () async {
    XprsCallsignFree.fetch = (_) async => null;
    expect(await XprsCallsignFree.check('X1WATT', _mine),
        XprsCallsignVerdict.unknown);
    XprsCallsignFree.fetch = (_) => Completer<String?>().future; // never
    expect(
        await XprsCallsignFree.check('X1WATT', _mine,
            timeout: const Duration(milliseconds: 50)),
        XprsCallsignVerdict.unknown);
    XprsCallsignFree.fetch = (_) async => throw StateError('no network');
    expect(await XprsCallsignFree.check('X1WATT', _mine),
        XprsCallsignVerdict.unknown);
    expect(XprsCallsignFree.unanswered, 3);
  });

  test('check asks once and counts what it found', () async {
    final asked = <Uri>[];
    XprsCallsignFree.fetch = (u) async {
      asked.add(u);
      return _answer([_row('X1WATT', _theirs)]);
    };
    expect(await XprsCallsignFree.check('X1WATT', _mine),
        XprsCallsignVerdict.taken);
    expect(asked, hasLength(1));
    expect(XprsCallsignFree.taken, 1);
  });
}
