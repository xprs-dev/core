// A person's archives keep each other in step (XPRS.md 12.9.9, 2026-12-19).
//
// A message left with one of a person's archives must end up with all of
// them, so a sender needs to reach only one. Each archive asks the others
// what they hold of the people both hold for, and each serves the others
// exactly that: the words and mail of somebody who named both in their own
// signed declaration. Nobody else's mail, and nothing to an archive the
// person did not name or dropped.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

BigInt _key(int seed) {
  final r = Random(seed);
  var d = BigInt.zero;
  for (var i = 0; i < 31; i++) {
    d = (d << 8) | BigInt.from(r.nextInt(256));
  }
  return d + BigInt.one;
}

String _ts(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  final u = t.toUtc();
  return '${u.year}-${two(u.month)}-${two(u.day)}_'
      '${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
}

void main() {
  late Directory dir;
  late String me;
  final a = XprsArchive.instance;
  final people = {
    'X1ALIC': _key(1),
    'X1BOBB': _key(2),
    'X1CARL': _key(3),
    'X1ZEDD': _key(4),
  };
  final pubs = {
    for (final e in people.entries) e.key: XprsCrypto.publicKeyXOnly(e.value)
  };
  final t0 = DateTime.now().subtract(const Duration(hours: 1));
  var n = 0;
  var away = false; // the archive read on a thread of its own

  // [rest] after the type: `d:` and the rest, `m:` last.
  XprsPacket signed(String from, String type, String rest) => xprsSign(
      XprsPacket.parse('t:$type f:$from '
          'ts:${_ts(t0.add(Duration(seconds: n++)))} $rest')!,
      people[from]!);

  void declare(String who, String hold) => a.recordMailboxDecl(
      signed(who, 'mailbox', 'hold:$hold'),
      nowMs: DateTime.now().millisecondsSinceEpoch);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('xprs-holder-sync');
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(NostrKeyGenerator.generateKeyPair().nsec);
    me = DeviceIdentity.instance.callsign;
    a
      ..keyResolver = ((c) => pubs[c])
      ..offThreadWrites = away
      ..init('${dir.path}/archive.zx');
    a.selfCallsign = me;
    a.debugForgetCoHeld();
    while (away && !a.writesOffThread) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  });
  tearDown(() {
    a
      ..close()
      ..offThreadWrites = false
      ..keyResolver = null;
    DeviceIdentity.instance.resetForTest();
    dir.deleteSync(recursive: true);
  });

  test('the other holders are read from the declarations that name us', () {
    declare('X1ALIC', '$me,X3PART,X3MORE');
    declare('X1BOBB', 'X3PART,$me');
    declare('X1CARL', 'X3PART,X3ELSE'); // does not name us
    expect(a.sharedWith('X3PART'), {'X1ALIC', 'X1BOBB'});
    expect(a.sharedWith('X3MORE'), {'X1ALIC'});
    expect(a.sharedWith('X3ELSE'), isEmpty, reason: 'Carl did not name us');
    expect(a.partners(), ['X3PART', 'X3MORE'],
        reason: 'shared with the most people first');
  });

  test('a person who drops an archive drops it here too', () {
    declare('X1ALIC', '$me,X3PART');
    expect(a.sharedWith('X3PART'), {'X1ALIC'});
    declare('X1ALIC', '$me,X3NEWP');
    a.debugForgetCoHeld();
    expect(a.sharedWith('X3PART'), isEmpty);
    expect(a.sharedWith('X3NEWP'), {'X1ALIC'});
  });

  test('read in slices: the same list, again and again', () async {
    declare('X1ALIC', '$me,X3PART,X3MORE');
    declare('X1BOBB', 'X3PART,$me');
    final here = a.coHeld();
    for (var i = 0; i < 2; i++) {
      a.debugForgetCoHeld();
      await a.warmCoHeld();
      expect(a.coHeld(), here);
      expect(a.coHeldPeople, {'X1ALIC', 'X1BOBB'});
    }
  });

  for (final off in [false, true]) {
  group('what a partner is served${off ? ', read on the thread' : ''}', () {
    setUpAll(() => away = off);
    tearDownAll(() => away = false);
    late List<XprsPacket> aired;
    final srv = XprsHistoryServer.instance;

    setUp(() async {
      srv
        ..reset()
        ..install();
      aired = [];
      srv.txOverride = (key, bytes, ttl) async {
        final p = XprsPacket.parse(utf8.decode(bytes));
        if (p != null) aired.add(p);
        return true;
      };
      declare('X1ALIC', '$me,X3PART');
      final rows = [
        signed('X1BOBB', 'message', 'd:X1ALIC m:for alice'),
        signed('X1ALIC', 'message', 'd:X1ZEDD m:alice wrote'),
        signed('X1ZEDD', 'message', 'd:X1CARL m:not alice'),
      ];
      for (final p in rows) {
        a.admit(p, bearer: 'rns');
      }
      await a.flushNow();
    });
    tearDown(() => srv.txOverride = null);

    Future<List<String>> ask(String from) async {
      aired.clear();
      final q = XprsPacket.parse('t:command f:$from d:$me '
          'ts:${_ts(DateTime.now())} cmd:history kind:message '
          'since:${_ts(t0.subtract(const Duration(minutes: 5)))}')!;
      XprsIngest.onCommand!(q, selfBase: me, bearer: 'rns');
      bool done() => aired.any((p) =>
          p.type == 'result' && (p['code'] ?? '202') != '202');
      // The rows are paced (interPacket) and the result comes last.
      for (var i = 0; i < 1200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return [
        for (final p in aired)
          if (p.type == 'message') p['m'] ?? '',
      ];
    }

    test("Alice's other archive gets her mail, sent and received", () async {
      final got = await ask('X3PART');
      expect(got, containsAll(['for alice', 'alice wrote']));
      expect(got, isNot(contains('not alice')),
          reason: "Carl's mail is nobody's business here");
      expect(srv.coHeldServed, greaterThanOrEqualTo(2));
      // The copies are the originals: they verify on their authors' keys.
      final mail = aired.firstWhere((p) => p['m'] == 'for alice');
      expect(xprsVerify(mail, pubs['X1BOBB']), XprsSigState.verified);
    });

    test("Alice's mail rides the first page even behind a page of talk",
        () async {
      // Newer than her mail: more public talk than one page carries.
      for (var i = 0; i < 40; i++) {
        a.admit(signed('X1ZEDD', 'message', 'm:talk $i'), bearer: 'rns');
      }
      await a.flushNow();
      final got = await ask('X3PART');
      expect(got, contains('talk 39'), reason: 'the page itself, newest first');
      expect(got, isNot(contains('talk 0')),
          reason: 'the talk still pages; only her records ride along');
      expect(got, containsAll(['for alice', 'alice wrote']),
          reason: 'a message left with one archive reaches the other at '
              'once, not pages later (12.9.9)');
      final result = aired.lastWhere((p) => p.type == 'result');
      expect(result['code'], '206');
      expect(result['until'], isNotNull,
          reason: 'the cursor is the talk page, so nothing is skipped');
    });

    test('an archive Alice did not name gets none of it', () async {
      final got = await ask('X3STRG');
      expect(got, isNot(contains('for alice')));
      expect(got, isNot(contains('alice wrote')));
    });
  });
  }
}
