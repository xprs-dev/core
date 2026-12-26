/// Somebody logged in on a station that is not one of their archives
/// (XPRS.md 9.12, 12.3, 12.8.3): what they say goes to the archives they
/// declared, and what those hold is read from there, as them.
library;

import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/people/xprs_person_archives.dart';
import 'package:xprs_core/src/services/people/xprs_person_copies.dart';
import 'package:xprs_core/src/services/station/station_api.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _anna = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);
final _ben = BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16);

String _signed(String wire, BigInt key) =>
    xprsSign(XprsPacket.parse(wire)!, key).encode();

void main() {
  group('copies', () {
    late Map<String, List<String>> declared;
    late Map<String, List<String>> later;
    late List<(String, String)> handed;
    late Set<String> away;
    late List<String> asked;
    late MemoryKeyValueStore store;
    XprsPersonCopies copies() => XprsPersonCopies(
        hand: (a, w) async {
          if (away.contains(a)) return false;
          handed.add((a, w));
          return true;
        },
        holdersOf: (c) => declared[c] ?? const [],
        askWhere: (c) async {
          asked.add(c);
          if (later[c] case final l?) declared[c] = l;
        },
        isHere: (c) => c == 'X3HERE',
        store: () => store,
        nowMs: () => 1000000);
    setUp(() {
      declared = {
        'X1ANNA': ['X3HERE', 'X3AAAA', 'X3BBBB']
      };
      later = {};
      handed = [];
      away = {};
      asked = [];
      store = MemoryKeyValueStore();
    });
    List<String> at(String a) => [for (final (x, w) in handed) if (x == a) w];
    Set<String> places() => {for (final (a, _) in handed) a};

    test('a public message goes to every archive its writer declared', () async {
      final w = _signed('t:message f:X1ANNA ts:2026-12-26_10:00:00 m:hello', _anna);
      await copies().said([w]);
      expect(at('X3AAAA'), [w]);
      expect(at('X3BBBB'), [w]);
      expect(at('X3HERE'), isEmpty, reason: 'it is here already');
      expect(asked, isEmpty);
    });

    test('a private one goes to them, and to one archive of the other person', () async {
      later = {
        'X1BENN': ['X3CCCC', 'X3DDDD']
      };
      final w = _signed('t:message f:X1ANNA d:X1BENN ts:2026-12-26_10:00:00 x:abc', _anna);
      await copies().said([w]);
      expect(at('X3AAAA'), [w]);
      expect(at('X3BBBB'), [w]);
      expect(at('X3CCCC'), [w]);
      expect(at('X3DDDD'), isEmpty);
      expect(asked, ['X1BENN'], reason: 'where Ben reads was not known here');
    });

    test('where the writer keeps things is asked when nobody said it here', () async {
      declared = {};
      later = {
        'X1ANNA': ['X3AAAA']
      };
      final w = _signed('t:reaction f:X1ANNA ts:2026-12-26_10:00:00 r:abcdef m:+', _anna);
      await copies().said([w]);
      expect(at('X3AAAA'), [w]);
    });

    test('what is regional or local never goes over the internet', () async {
      for (final s in ['regional', 'local']) {
        await copies().said([
          _signed('t:message f:X1ANNA ts:2026-12-26_10:00:00 scope:$s m:hello', _anna)
        ]);
      }
      expect(handed, isEmpty);
    });

    test('a mail to an address goes to its gateway too', () async {
      final w = _signed(
          't:message f:X1ANNA d:bob@example.org ts:2026-12-26_10:00:00 relay:X3GATE x:abc',
          _anna);
      await copies().said([w]);
      expect(places(), {'X3AAAA', 'X3BBBB', 'X3GATE'});
    });

    test('a copy whose archive is away waits on disk, over a restart', () async {
      away = {'X3BBBB'};
      final w = _signed('t:message f:X1ANNA ts:2026-12-26_10:00:00 m:hello', _anna);
      await copies().said([w]);
      expect(at('X3AAAA'), [w]);
      final again = copies();
      expect(again.waiting, 1);
      await again.flush();
      expect(again.waiting, 1);
      away = {};
      await again.flush();
      expect(at('X3BBBB'), [w]);
      expect(copies().waiting, 0);
    });

    test('a new declaration goes to hub1 as well', () async {
      await copies().said([
        _signed('t:mailbox f:X1ANNA ts:2026-12-26_10:00:00 hold:X3AAAA', _anna)
      ]);
      expect(places(), {'X3AAAA', 'X3BBBB', 'X3N5K5'});
    });
  });

  group('reading', () {
    late Directory dir;
    late WebChatApi remote;
    late List<List<String>> said;
    final keys = {
      'X1ANNA': XprsCrypto.publicKeyXOnly(_anna),
      'X1BENN': XprsCrypto.publicKeyXOnly(_ben),
    };
    setUp(() async {
      dir = Directory.systemTemp.createTempSync('person_arch_');
      final a = XprsArchive.instance..init('${dir.path}/a.zx');
      a.keyResolver = (c) => keys[c.toUpperCase()];
      said = [];
      void file(String w, BigInt k) =>
          a.admit(XprsPacket.parse(_signed(w, k))!, bearer: 'rns', tier: Tier.followed);
      file('t:message f:X1BENN d:X1ANNA ts:2026-12-20_10:00:00 x:toanna', _ben);
      file('t:message f:X1ANNA d:X1BENN ts:2026-12-20_11:00:00 x:fromanna', _anna);
      a.admit(
          XprsPacket.parse(
              't:message f:bob@example.org d:X1ANNA ts:2026-12-20_12:00:00 zmid:em1 x:mail via:X3AAAA')!,
          bearer: 'email',
          tier: Tier.followed);
      // A busy room, all of it newer.
      String two(int n) => n.toString().padLeft(2, '0');
      for (var i = 0; i < 300; i++) {
        file('t:message f:X1BENN ts:2026-12-21_10:${two(i ~/ 60)}:${two(i % 60)} m:talk $i', _ben);
      }
      await a.flushNow();
      remote = WebChatApi(
          publicRows: archivePublicRows,
          mailRows: archiveMailRows,
          held: (_) => 0,
          receive: (_) {},
          mayAir: (_) => true,
          selfCallsign: () => 'X3AAAA',
          keyOf: (c) => keys[c],
          appPath: () => null,
          onSaid: (w, {required peer}) => said.add(w));
    });
    tearDown(() {
      XprsArchive.instance.close();
      dir.deleteSync(recursive: true);
    });

    StationVisit visit(StationVisitor who) => StationVisit('X3AAAA',
        (method, path, query, body, {headers = const {}}) async {
          final r = await remote.handle(
              method, path, query, body == null ? '' : utf8.decode(body),
              peer: 'rns:1');
          return StationReply(r.status, json: r.json);
        }, visitor: who);

    XprsPersonArchives of(String call, BigInt key) => XprsPersonArchives(
          call,
          StationVisitor(
              call: call, identityWire: () => null, sign: (w) => _signed(w, key)),
          copies: XprsPersonCopies(
              hand: (_, _) async => true,
              holdersOf: (_) => const ['X3AAAA'],
              askWhere: (_) async {},
              isHere: (_) => false,
              store: () => null),
          ask: (_) async {},
          visit: (a, who) async => visit(who),
        );

    Future<List<Map<String, dynamic>>> read(String call, BigInt key) async {
      final got = <Map<String, dynamic>>[];
      await of(call, key).read((a, rows) => got.addAll(rows));
      return got;
    }

    test('both ways of their mail, e-mail too, and none of the room', () async {
      expect([
        for (final r in await read('X1ANNA', _anna)) XprsPacket.parse('${r['wire']}')!['x']
      ], ['toanna', 'fromanna', 'mail']);
    });

    test('somebody else is not let in under that name', () async {
      expect(await read('X1ANNA', _ben), isEmpty);
    });

    test('the station is told what a visitor said, once it was taken', () async {
      Future<void> send(String w) => remote.handle(
          'POST', '/api/xprs/send', const {}, jsonEncode({'wire': w}),
          peer: 'term:X1ANNA');
      final w = _signed('t:message f:X1ANNA ts:2026-12-26_10:00:00 m:hello', _anna);
      await send(w);
      expect(said, [
        [w]
      ]);
      await send(_signed('t:message f:X1ANNA ts:2026-12-26_10:00:05 m:no', _ben));
      expect(said, hasLength(1));
    });
  });
}
