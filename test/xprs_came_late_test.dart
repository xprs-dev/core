// A packet that reaches an archive long after it was written is told to who
// asks "since my last ask" (XPRS.md 11.2.1). By the date of writing alone it
// was named to nobody: the ask after its arrival already began later than its
// `ts:`. The real asking side against the real answering side; an ask with an
// `until:`, or over a slow radio, keeps to the date of writing.
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_catchup.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

const _min = 60000;
const _arch = 'X3ARCH', _me = 'X1SELF';

void main() {
  final d = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);
  final a = XprsArchive.instance;
  final srv = XprsHistoryServer.instance;
  final c = XprsCatchup.instance;
  late Directory dir;
  late PreferencesService prefs;
  late int t0, now;
  late List<XprsPacket> got;
  late List<String> asks;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('came-late');
    prefs = await PreferencesService.instance();
    await prefs.setXprsPublicArchiver(true);
    prefs.xprsNamedArchivers = const [_arch];
    prefs.xprsCatchupRoomsAsked = true;
    prefs.xprsCatchupWrittenOnly = false;
    prefs.xprsCatchupMarks = {};
    t0 = DateTime.now().millisecondsSinceEpoch - 300 * _min;
    now = t0;
    prefs.xprsCatchupWatermark = (t0 - 60 * _min) ~/ 1000;
    a
      ..selfCallsign = _arch
      ..keyResolver = ((_) => XprsCrypto.publicKeyXOnly(d))
      ..init('${dir.path}/a.zx');
    srv
      ..reset()
      ..signingKey = (() => d)
      ..install();
    got = [];
    asks = [];
    srv.txOverride = (key, bytes, ttl) async {
      final p = XprsPacket.parse(utf8.decode(bytes));
      if (p != null) got.add(p);
      return true;
    };
    c
      ..debugReset()
      ..primaryOverride = (() => const [])
      ..nowMs = (() => now)
      ..sendOverride = (wire) async {
        asks.add(wire);
        return {'rns': 'sent'};
      };
  });
  tearDown(() async {
    c
      ..debugReset()
      ..sendOverride = null
      ..primaryOverride = null
      ..nowMs = () => DateTime.now().millisecondsSinceEpoch;
    srv
      ..reset()
      ..txOverride = null;
    XprsIngest.onCommand = null;
    prefs
      ..xprsCatchupWrittenOnly = false
      ..xprsNamedArchivers = const [];
    a.close();
    dir.deleteSync(recursive: true);
  });

  /// Arrives now, written at [at].
  void take(String m, int at,
          {String from = 'X1ANNA', String extra = '', String bearer = 'rns'}) =>
      a.admit(
          xprsSign(
              XprsPacket.parse(
                  't:message f:$from ts:${xprsNowTs(at)}$extra m:$m')!,
              d),
          bearer: bearer,
          nowMs: now);

  /// [ask] answered by the archive: the words it brought, and the code.
  Future<({List<String> said, String code})> answer(XprsPacket ask,
      {String bearer = 'rns'}) async {
    got.clear();
    XprsIngest.onCommand!(ask, selfBase: _arch, bearer: bearer);
    XprsPacket? end() => got
        .where((p) => p.type == 'result' && p['code'] != '202')
        .firstOrNull;
    // The rows are paced and the result comes last.
    for (var i = 0; i < 2400 && end() == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return (
      said: [
        for (final p in got)
          if (p.type == 'message') p['m'] ?? ''
      ],
      code: end()?['code'] ?? 'none'
    );
  }

  /// One sweep of the reader, answered. What it was told.
  Future<List<String>> sweep() async {
    asks.clear();
    await a.flushNow();
    await c.tick(_me);
    final said = <String>[];
    for (var k = 0; k < asks.length; k++) {
      final p = XprsPacket.parse(asks[k])!;
      if (p['d'] == _arch && (p['kind'] ?? '').startsWith('message,')) {
        said.addAll((await answer(p)).said);
        c.onResult(got.lastWhere((r) => r.type == 'result'));
      } else {
        c.onResult(XprsPacket.parse('t:result f:${p['d']} d:$_me '
            'r:${xprsIdentifier(p)} code:404')!);
      }
    }
    return said;
  }

  XprsPacket ask(int since, {int? until, String from = _me}) =>
      XprsPacket.parse('t:command f:$from d:$_arch '
          'ts:${xprsNowTs(now += 1000)} '
          'cmd:history kind:message since:${xprsNowTs(since)}'
          '${until == null ? '' : ' until:${xprsNowTs(until)}'}')!;

  test('a message left hours after it was written reaches the reader, once',
      () async {
    // Each comes some minutes before the ask that brings it: what came in the
    // minute before one is told again with the next (two clocks).
    now = t0 - 4 * _min;
    take('prompt', t0 - 5 * _min);
    now = t0;
    expect(await sweep(), ['prompt']);
    now = t0 + 20 * _min;
    take('late', t0 - 120 * _min);
    take('next', t0 + 19 * _min);
    now = t0 + 25 * _min;
    expect((await sweep()).toSet(), {'late', 'next'});
    now = t0 + 70 * _min;
    expect(await sweep(), isEmpty, reason: 'told once');
  });

  test('a reader short of bandwidth asks by the date of writing', () async {
    prefs.xprsCatchupWrittenOnly = true;
    await sweep();
    now = t0 + 25 * _min;
    take('late', t0 - 120 * _min);
    take('next', t0 + 20 * _min);
    expect(await sweep(), ['next']);
    expect(asks.first, contains(' until:'));
  });

  test('over a slow radio, or with an until:, nothing is added', () async {
    now = t0 + 25 * _min;
    take('late', t0 - 120 * _min, bearer: 'ble');
    take('next', t0 + 20 * _min, bearer: 'ble');
    await a.flushNow();
    expect((await answer(ask(t0), bearer: 'ble')).said, ['next']);
    expect((await answer(ask(t0), bearer: 'lora')).said, ['next']);
    expect((await answer(ask(t0, until: now + _min))).said, ['next']);
    expect((await answer(ask(t0))).said.toSet(), {'next', 'late'});
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('nobody is told of the late mail of somebody else', () async {
    now = t0 + 25 * _min;
    take('for me', t0 - 120 * _min, extra: ' d:$_me');
    take('for bob', t0 - 119 * _min, extra: ' d:X1BOBB');
    await a.flushNow();
    expect((await answer(ask(t0))).said, ['for me']);
    expect((await answer(ask(t0, from: 'X1BOBB'))).said, ['for bob']);
    expect((await answer(ask(t0, from: 'X1EVEE'))).said, isEmpty);
  });

  test('what may not travel this way does not hold the window open', () async {
    now = t0 + 25 * _min;
    take('here only', t0 - 120 * _min, extra: ' scope:local', bearer: 'lan');
    await a.flushNow();
    final r = await answer(ask(t0));
    expect(r.said, isEmpty);
    expect(r.code, '404', reason: 'a 403 would be asked again for ever');
  });

  test('more than one answer carries: the rest ride the next, none is lost',
      () async {
    now = t0 + 25 * _min;
    for (var i = 0; i < 60; i++) {
      take('late $i', t0 - 120 * _min + i * 1000);
    }
    await a.flushNow();
    final all = <String>[];
    var since = t0;
    for (var i = 0; i < 4; i++) {
      final r = await answer(ask(since));
      expect(r.said.length,
          lessThanOrEqualTo(XprsHistoryServer.kLateFirstPage));
      all.addAll(r.said);
      now += 20 * _min;
      since = now - _min;
    }
    expect(all, hasLength(60));
    expect(all.toSet(), hasLength(60));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
