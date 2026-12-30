// Whose is this account? (XPRS.md 6.3.3 "the question the other way".) The real
// asking side against the real answering side, and what the answer is worth:
// one account is one person, a day is how long it is good, and nothing waits for
// hub1: with it switched off whoever stands in answers.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_fetch.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

class _Person {
  _Person(this.d) {
    final hex = XprsCrypto.publicKeyXOnly(d).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    npub = NostrCrypto.encodeNpub(hex);
    call = 'X1${NostrKeyGenerator.deriveStationCallsign(npub).trim().toUpperCase().substring(2)}';
  }
  final BigInt d;
  late final String npub, call;

  XprsPacket binding(String c) => xprsSign(
      XprsPacket.of({'t': 'identity', 'f': c, 'ts': '2026-12-30_10:00:00', 'k': npub}), d);
  XprsPacket states(String idtype, List<String> v, {String ts = '2026-12-30_10:00:05'}) =>
      XprsPacket.parse(XprsPublisher.composeIdentityStatement(
          call: call, idtype: idtype, values: v, ts: ts, signingKey: d)!)!;

  void known(XprsPeople p) {
    p
      ..claimCallsign(npub, call)
      ..note(npub, XprsIdType.callsign, call, evidence: XprsIdEvidence.derived);
  }
}

void main() {
  final anna = _Person(BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16));
  final bob = _Person(BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16));

  group('the answer of an archive', () {
    final a = XprsArchive.instance;
    final srv = XprsHistoryServer.instance;
    final people = XprsPeople.instance;
    late Directory dir;
    late List<XprsPacket> got;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('claims');
      await (await PreferencesService.instance()).setXprsPublicArchiver(true);
      people.debugReset();
      a
        ..selfCallsign = 'X3ARCH'
        ..keyResolver = ((c) => c == anna.call
            ? XprsCrypto.publicKeyXOnly(anna.d)
            : c == bob.call
                ? XprsCrypto.publicKeyXOnly(bob.d)
                : null)
        ..init('${dir.path}/a.zx');
      got = [];
      srv
        ..reset()
        ..signingKey = (() => anna.d)
        ..txOverride = (key, bytes, ttl) async {
          final p = XprsPacket.parse(utf8.decode(bytes));
          if (p != null) got.add(p);
          return true;
        }
        ..install();
    });
    tearDown(() {
      srv
        ..reset()
        ..txOverride = null;
      XprsIngest.onCommand = null;
      a.close();
      people.debugReset();
      dir.deleteSync(recursive: true);
    });

    void keep(_Person p, String idtype, List<String> v) {
      p.known(people);
      people.stated(p.npub, idtype, v.join(','), tsMs: 1);
      for (final w in [p.binding(p.call), p.states('lxmf', ['ab' * 16]), p.states(idtype, v)]) {
        a.admit(w, bearer: 'rns');
      }
    }

    Future<List<XprsPacket>> ask(String idtype, String data) async {
      got.clear();
      await a.flushNow();
      XprsIngest.onCommand!(
          XprsPacket.of({
            't': 'command', 'f': 'X3DCK0', 'd': 'X3ARCH', 'ts': '2026-12-30_18:00:00',
            'cmd': 'history', 'kind': 'identity', 'idtype': idtype, 'data': data,
          }),
          selfBase: 'X3ARCH',
          bearer: 'rns');
      for (var i = 0; i < 400 && !got.any((p) => p.type == 'result' && p['code'] != '202'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      return got;
    }

    test('the key first, then the statement that names it, and nothing else', () async {
      keep(anna, 'meshtastic', ['MTA1B2C3D4']);
      keep(bob, 'meshtastic', ['MT00000001']);
      final rows = (await ask('meshtastic', '!a1b2c3d4')).where((p) => p.type == 'identity').toList();
      expect(rows.map((p) => p['f']), [anna.call, anna.call]);
      expect(rows.first['k'], anna.npub);
      expect(rows.last['data'], 'MTA1B2C3D4');
      expect(xprsVerify(rows.last, XprsCrypto.publicKeyXOnly(anna.d)), XprsSigState.verified);
    });

    test('hub1 is switched off: the archive that stands in for it answers', () async {
      keep(anna, 'meshtastic', ['MTA1B2C3D4']);
      people
        ..stated(anna.npub, XprsIdType.licence, 'CT1ABC', tsMs: 1)
        ..claimCallsign(anna.npub, 'CT1ABC');
      a
        ..admit(anna.states('licence', ['CT1ABC']), bearer: 'rns')
        ..admit(anna.binding('CT1ABC'), bearer: 'rns');
      await a.flushNow();
      // The asking station: a record of its own, empty, and a clock of its own.
      final mine = XprsPeople.debugFresh();
      var now = DateTime.now().millisecondsSinceEpoch;
      final askedOf = <String>[];
      final f = XprsFetch.instance;
      f
        ..debugReset()
        ..autoTick = false
        ..nowMs = (() => now)
        ..selfCallsign = (() => 'X3DCK0')
        ..archiverBusy = ((_) => false)
        ..holdersOf = ((_) => const [])
        ..primaryArchives = (() => ['X3N5K5', 'X3ARCH'])
        ..archivers = (() => const [])
        ..identityArchives = (() => const [])
        ..send = (w) async {
          final p = XprsPacket.parse(w)!;
          askedOf.add(p['d']!);
          if (p['d'] == 'X3ARCH') XprsIngest.onCommand!(p, selfBase: 'X3ARCH', bearer: 'rns');
        };
      addTearDown(f.debugReset);
      final keys = <String, String>{};
      srv.txOverride = (key, bytes, ttl) async {
        final p = XprsPacket.parse(utf8.decode(bytes))!;
        if (p.type == 'result') {
          f.onResult(p);
        } else if (p.type == 'identity') {
          f.noteHeard(p);
          // What the receive door does with an identity: the signature under
          // the key it brings, or the one an earlier packet brought.
          final npub = p['k'] ?? keys[p['f']] ?? '';
          if (npub.isEmpty) return true;
          final hex = NostrCrypto.decodeNpub(npub);
          final key = XprsCrypto.publicKeyXOnly(anna.d);
          expect(npub, anna.npub);
          expect(hex, hasLength(64));
          expect(xprsVerify(p, key), XprsSigState.verified);
          keys[p['f']!] = npub;
          if (p.has('k')) {
            mine.claimCallsign(npub, p['f']!);
            if (p['f'] == anna.call) mine.note(npub, XprsIdType.callsign, anna.call, evidence: XprsIdEvidence.derived);
          } else {
            mine.stated(npub, p['idtype']!, p['data']!, tsMs: 2);
          }
        }
        return true;
      };
      XprsWho? who;
      mine.named('meshtastic', 'MTA1B2C3D4', anna.npub);
      final done = XprsIndex(people: mine, askKeys: (_) async => false)
          .whoIs('meshtastic', 'MTA1B2C3D4')
          .then((w) => who = w);
      // hub1 never answers; its grace runs out and the next one is asked.
      for (var i = 0; i < 400 && who == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (askedOf.lastOrNull == 'X3N5K5') {
          now += XprsFetch.askGrace.inMilliseconds + 1000;
          await f.tick();
        }
      }
      await done;
      expect((who!.call, who!.issued.join()), (anna.call, 'CT1ABC'));
      expect(askedOf, ['X3N5K5', 'X3ARCH'], reason: 'one question, to the second when the first is gone');
    });

    test('the proven owner alone, however many claim it', () async {
      keep(bob, 'meshtastic', ['MTA1B2C3D4']);
      keep(anna, 'meshtastic', ['MTA1B2C3D4']);
      people.named('meshtastic', 'MTA1B2C3D4', anna.npub);
      final rows = (await ask('meshtastic', 'MTA1B2C3D4')).where((p) => p.type == 'identity');
      expect(rows.map((p) => p['f']).toSet(), {anna.call});
    });

    test('nobody: 404', () async {
      keep(anna, 'meshtastic', ['MTA1B2C3D4']);
      final r = await ask('meshtastic', 'MTFFFFFFFF');
      expect(r.single['code'], '404');
    });
  });

  group('asking', () {
    late List<XprsPacket> asks;
    setUp(() {
      asks = [];
      XprsFetch.instance
        ..debugReset()
        ..autoTick = false
        ..selfCallsign = (() => 'X3DCK0')
        ..archiverBusy = ((_) => false)
        ..primaryArchives = (() => ['X3STND', 'X3N5K5'])
        ..archivers = (() => ['X3MINE'])
        ..identityArchives = (() => ['X3N5K5', 'X3HUB2'])
        ..send = ((w) async => asks.add(XprsPacket.parse(w)!));
    });
    tearDown(() => XprsFetch.instance.debugReset());

    test('hub1 or its stand-in first; the page belongs to the ask; one ask for one account', () async {
      final f = XprsFetch.instance;
      final done = f.requestClaims('email', 'Joao@Example.org');
      expect(identical(f.requestClaims('email', 'joao@example.org'), done), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(asks.single['d'], 'X3STND');
      expect((asks.single['kind'], asks.single['idtype'], asks.single['data'], asks.single['only']),
          ('identity', 'email', 'joao@example.org', null));
      final said = anna.states('email', ['joao@example.org']);
      expect(f.askedFor(said), isTrue);
      expect(f.askedFor(bob.states('email', ['other@example.org'])), isFalse);
      f.noteHeard(said);
      f.onResult(XprsPacket.of({
        't': 'result', 'f': 'X3STND', 'd': 'X3DCK0', 'ts': '2026-12-30_18:00:01',
        'r': xprsIdentifier(asks.single), 'code': '200',
      }));
      expect(await done, isTrue);
      expect(await f.requestClaims('email', 'joao@example.org'), isFalse, reason: 'just asked');
    });
  });

  group('what is known', () {
    late XprsPeople p;
    late XprsIndex x;
    late List<String> asked;
    var now = 1797700000000;
    void Function() brings = () {};
    var reached = true;

    setUp(() {
      now = 1797700000000;
      p = XprsPeople.debugFresh()..nowMs = () => now;
      asked = [];
      brings = () {};
      reached = true;
      x = XprsIndex(
          people: p,
          nowMs: () => now,
          askClaims: (t, v) async {
            asked.add('$t:$v');
            if (reached) brings();
            return reached;
          },
          askKeys: (c) async {
            asked.add(c);
            return reached;
          });
    });

    void licensed(_Person w, String call) {
      w.known(p);
      p
        ..stated(w.npub, XprsIdType.licence, call, tsMs: 1)
        ..claimCallsign(w.npub, call);
    }

    test('an account never met: the index is asked, once a day', () async {
      brings = () {
        licensed(anna, 'CT1ABC');
        p
          ..stated(anna.npub, 'meshtastic', 'MTA1B2C3D4', tsMs: 1)
          ..named('meshtastic', 'MTA1B2C3D4', anna.npub);
      };
      final w = await x.whoIs('meshtastic', 'MTA1B2C3D4');
      expect((w.call, w.issued.join()), (anna.call, 'CT1ABC'));
      expect(asked, ['meshtastic:MTA1B2C3D4'], reason: 'one answer brings all of it');
      await x.whoIs('meshtastic', 'MTA1B2C3D4');
      expect(asked, hasLength(1), reason: 'answered here');
      now += XprsIndex.freshFor.inMilliseconds;
      await x.whoIs('meshtastic', 'MTA1B2C3D4');
      expect(asked, ['meshtastic:MTA1B2C3D4', anna.call], reason: 'then her own record, not who claims it');
    });

    test('nobody can be reached: the kept answer goes on; a stranger stays one', () async {
      licensed(anna, 'CT1ABC');
      p
        ..stated(anna.npub, 'telegram', 'TG12345678', tsMs: 1)
        ..named('telegram', 'TG12345678', anna.npub);
      reached = false;
      expect((await x.whoIs('telegram', '12345678')).call, anna.call);
      expect((await x.whoIs('telegram', '87654321')).known, isFalse);
    });

    test('heard from herself within a day, nobody is asked', () async {
      licensed(anna, 'CT1ABC');
      p
        ..stated(anna.npub, 'telegram', 'TG12345678', tsMs: 1)
        ..named('telegram', 'TG12345678', anna.npub);
      expect((await x.whoIsCall(anna.call)).issued, ['CT1ABC']);
      expect((await x.whoIs('telegram', 'TG12345678')).call, anna.call);
      expect(asked, isEmpty);
      now += XprsIndex.freshFor.inMilliseconds;
      await x.whoIsCall(anna.call);
      expect(asked, [anna.call]);
    });

    test('the person answers before the archives do', () async {
      anna.known(p);
      p.stated(anna.npub, XprsIdType.licence, 'CT1ABC', tsMs: 1);
      x = XprsIndex(people: p, nowMs: () => now, askKeys: (_) => Completer<bool>().future);
      final w = x.whoIsCall(anna.call);
      await Future<void>.delayed(Duration.zero);
      p.claimCallsign(anna.npub, 'CT1ABC');
      expect((await w.timeout(const Duration(seconds: 1))).issued, ['CT1ABC']);
      expect(p.watchers, isEmpty);
    });

    test('archives that say nothing hold a message ten seconds, no longer', () async {
      licensed(anna, 'CT1ABC');
      now += XprsIndex.freshFor.inMilliseconds;
      XprsIndex.patienceKept = const Duration(milliseconds: 20);
      addTearDown(() => XprsIndex.patienceKept = const Duration(seconds: 10));
      x = XprsIndex(people: p, nowMs: () => now, askKeys: (_) => Completer<bool>().future);
      expect((await x.whoIsCall(anna.call)).issued, ['CT1ABC']);
    });

    test('a withdrawn account is nobody\'s', () async {
      licensed(anna, 'CT1ABC');
      p
        ..stated(anna.npub, 'telegram', 'TG12345678', tsMs: 1)
        ..named('telegram', 'TG12345678', anna.npub);
      now += XprsIndex.freshFor.inMilliseconds;
      // The index names nobody; her own record says why.
      x = XprsIndex(
          people: p,
          nowMs: () => now,
          askClaims: (_, _) async => false,
          askKeys: (c) async => p.stated(anna.npub, 'telegram', '-', tsMs: 2));
      expect((await x.whoIs('telegram', 'TG12345678')).known, isFalse);
    });

    test('the account decides, not the number of those who claim it', () async {
      for (final w in [bob, anna]) {
        w.known(p);
        p.stated(w.npub, 'telegram', 'TG12345678', tsMs: 1);
      }
      final before = await x.whoIs('telegram', 'TG12345678');
      expect((before.known, before.claims), (false, 2));
      expect(await x.name('telegram', '12345678', anna.call), isTrue);
      expect((await x.whoIs('telegram', 'TG12345678')).call, anna.call);
      p.stated(bob.npub, 'telegram', 'TG12345678', tsMs: 5);
      expect((await x.whoIs('telegram', 'TG12345678')).call, anna.call, reason: 'said again, it is still false');
      expect(await x.name('telegram', 'TG12345678', 'X1ZZZZ'), isFalse);
      expect((await x.whoIs('telegram', 'TG12345678')).call, anna.call);
    });

    test('the account names her before her statement is here: her record is asked for', () async {
      anna.known(p);
      x = XprsIndex(people: p, nowMs: () => now, askKeys: (c) async {
        asked.add(c);
        return p.stated(anna.npub, 'telegram', 'TG12345678', tsMs: 1);
      });
      expect(await x.name('telegram', 'TG12345678', anna.call), isTrue);
      expect(asked, [anna.call]);
    });

    test('a callsign that is only named in a list is not theirs', () async {
      licensed(bob, 'CT1ABC');
      anna.known(p);
      p.stated(anna.npub, XprsIdType.licence, 'CT1ABC,CT2XYZ', tsMs: 1);
      expect((await x.whoIsCall(anna.call)).issued, isEmpty, reason: 'one is of Bob, one was never bound');
      expect(asked, [anna.call, 'CT2XYZ'], reason: 'the binding that is missing is asked for');
      expect((await x.whoIsCall('CT1ABC-7')).call, bob.call);
    });
  });
}
