// The start of the app, off the thread that draws (app performance.md 8.69):
// signatures of what the device says by itself, who named this archive, the
// newest of what the wapps follow, and packets that arrive while the mesh is
// being wired.
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/mesh/mesh_store.dart';
import 'package:xprs_core/src/storage/store_db.dart';
import 'package:xprs_core/src/services/xprs/xprs_own_devices.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;

void main() {
  final key = BigInt.from(123456789);

  group('xprsComposeAway', () {
    XprsPacket said(String m) =>
        XprsPacket.parse('t:status f:X1AAAA ts:2027-01-01_10:00:00 m:$m')!;

    test('gives what signing here gives in size, and it verifies', () async {
      final here = xprsSign(said('one'), key);
      final away = await xprsComposeAway(
          () => [xprsSign(said('one'), key).encode(), null, 'not signed']);
      expect(away, hasLength(2));
      expect(away.last, 'not signed');
      expect(utf8.encode(away.first), hasLength(utf8.encode(here.encode()).length));
      final p = XprsPacket.parse(away.first)!;
      expect(xprsIdentifier(p), xprsIdentifier(here));
      expect(xprsVerify(p, XprsCrypto.publicKeyXOnly(key)), XprsSigState.verified);
    });

    test('a signature made after it is a real one, also when it failed', () async {
      await expectLater(
          xprsComposeAway(() => throw StateError('no')), throwsStateError);
      expect(xprsVerify(xprsSign(said('two'), key), XprsCrypto.publicKeyXOnly(key)),
          XprsSigState.verified);
    });
  });

  group('the archive', () {
    final a = XprsArchive.instance;
    late Directory dir;
    String ts(int i) => DateTime.now()
        .toUtc()
        .subtract(Duration(seconds: 1000 - i))
        .toIso8601String()
        .substring(0, 19)
        .replaceFirst('T', '_');
    void put(String wire) => a.admit(XprsPacket.parse(wire)!, bearer: 'lan');
    List<String> events() => [
          for (final r in a.query(types: const ['event'], limit: 200))
            '${r['wire']}'.split(' m:').last
        ];

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('xprs-start');
      a
        ..offThreadWrites = true
        ..init('${dir.path}/a.zx');
      while (!a.writesOffThread) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    tearDown(() {
      a
        ..close()
        ..offThreadWrites = false;
      dir.deleteSync(recursive: true);
    });

    test('who named this archive beside which others: the same as read here', () async {
      a
        ..selfCallsign = 'X3MEEE'
        ..keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = null);
      void declare(String who, String archives) => a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:$who ts:${ts(1)} archive:$archives')!, key));
      declare('X1AAAA', 'X3MEEE,X3OTHR');
      declare('X1BBBB', 'X3OTHR,X3MEEE');
      declare('X1CCCC', 'X3OTHR');
      await a.flushNow();
      await a.warmCoHeld();
      expect(a.sharedWith('X3OTHR').toSet(), {'X1AAAA', 'X1BBBB'});
    });

    test('the newest of a followed type is there before it is asked for', () async {
      for (var i = 0; i < 5; i++) {
        put('t:event f:X1AAAA ts:${ts(i)} m:e$i');
      }
      await a.flushNow();
      final warming = a.warmNewest(const ['event'], limit: 200);
      put('t:event f:X1AAAA ts:${ts(9)} m:meanwhile');
      await a.flushNow();
      await warming;
      final scans = a.roomScans, hits = a.roomHits;
      expect(events(), ['meanwhile', 'e4', 'e3', 'e2', 'e1', 'e0']);
      expect(a.roomScans, scans, reason: 'answered from what was read ahead');
      expect(a.roomHits, hits + 1);
      put('t:event f:X1AAAA ts:${ts(10)} m:after');
      await a.flushNow();
      expect(events().first, 'after');
    });

    test('a shorter question is answered from a longer one that is kept', () async {
      List<String> newest(int n) => [
            for (final r in a.query(types: const ['status'], limit: n))
              '${r['wire']}'.split(' m:').last
          ];
      for (var i = 0; i < 8; i++) {
        put('t:status f:X1AAAA ts:${ts(i)} m:s$i');
      }
      await a.flushNow();
      await a.warmNewest(const ['status'], limit: 6); // cut: not all there is
      final scans = a.roomScans;
      expect(newest(4), ['s7', 's6', 's5', 's4']);
      put('t:status f:X1AAAA ts:${ts(9)} m:new');
      await a.flushNow();
      expect(newest(3), ['new', 's7', 's6']);
      expect(a.roomScans, scans, reason: 'nothing was read again');
      // More than is kept is read.
      expect(newest(200), hasLength(9));
      expect(a.roomScans, scans + 1);
    });

    test('what came late, read on the other thread: the same as read here', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 4; i++) {
        a.admit(
            XprsPacket.parse('t:message f:X1AAAA ts:${xprsNowTs(now - 3600000 * (i + 2))} m:late$i')!,
            bearer: 'rns', nowMs: now);
      }
      await a.flushNow();
      List<String> told(List<({int at, String id, Map<String, dynamic> row})> l) =>
          [for (final r in l) '${r.at} ${r.id} ${r.row['wire']} ${r.row['own']}'];
      for (final limit in const [25, 2]) {
        final here = told(a.cameLate(
            fromMs: now - 60000, beforeMs: now, types: const ['message'], limit: limit));
        expect(here, hasLength(limit == 2 ? 2 : 4));
        expect(
            told(await a.cameLateLater(
                fromMs: now - 60000, beforeMs: now, types: const ['message'], limit: limit)),
            here);
      }
    });

    test('who keeps the mail of somebody, read on the other thread: the same', () async {
      a.keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = null);
      void declare(String who, String archives, int min) => a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:$who ts:${ts(min)} archive:$archives')!, key));
      declare('X1AAAA', 'X3ONEE,X3TWOO', 1);
      await a.flushNow();
      expect(a.holdersFor('X1AAAA'), ['X3ONEE', 'X3TWOO']);
      expect(await a.holdersForLater('X1AAAA'), ['X3ONEE', 'X3TWOO']);
      expect(await a.holdersForLater('X1BBBB'), isEmpty);
      declare('X1BBBB', 'X3ONEE', 2);
      await a.flushNow();
      expect(await a.holdersForLater('X1BBBB'), ['X3ONEE'],
          reason: 'the other thread sees what was written since its first look');
    });

    test('the corrections of a group, read on the other thread: the same', () async {
      put('t:message f:X1AAAA d:X5GRUP ts:${ts(1)} m:old');
      put('t:message f:X1AAAA d:X5GRUP ts:${ts(2)} edit:abcdef m:better');
      put('t:message f:X1BBBB d:X5GRUP ts:${ts(3)} edit:abcdef m:not mine');
      put('t:message f:X1AAAA d:X5ELSE ts:${ts(4)} edit:ghijkl m:other group');
      await a.flushNow();
      final away = await a.correctionsInLater('X5GRUP');
      expect(away.keys.toSet(), {'abcdef|X1AAAA', 'abcdef|X1BBBB'});
      expect('${away['abcdef|X1AAAA']!['wire']}', endsWith('m:better'));
      // One that came after is there at once, not when the kept answer ages.
      put('t:message f:X1AAAA d:X5GRUP ts:${ts(9)} edit:mnopqr m:later');
      await a.flushNow();
      expect((await a.correctionsInLater('X5GRUP')).keys, contains('mnopqr|X1AAAA'));
      expect(a.correctionsIn('X5GRUP').keys, contains('mnopqr|X1AAAA'));
    });

    test('a room since a date, from what was read ahead: as the archive says it', () async {
      for (var i = 0; i < 12; i++) {
        put('t:message f:X1AAAA ts:${ts(i * 10)} scope:regional m:r$i');
        put('t:message f:X1AAAA ts:${ts(i * 10 + 1)} scope:local m:l$i');
        put('t:message f:X1AAAA ts:${ts(i * 10 + 2)} m:g$i');
      }
      await a.flushNow();
      for (var i = 0; i < 200 && !a.roomListReady; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(a.roomListReady, isTrue);
      List<String> room(String r, {int? since, int limit = 60}) => [
            for (final x in a.query(types: const ['message'], to: const [''],
                room: r, sinceMs: since, limit: limit))
              '${x['wire']}'.split(' m:').last
          ];
      final since = xprsParseTs(ts(55))!;
      // Read from the file, nothing kept yet.
      final direct = {
        for (final r in const ['local', 'regional', 'global'])
          r: (room(r, since: since), room(r, since: since, limit: 3))
      };
      expect(direct['regional']!.$1, ['r11', 'r10', 'r9', 'r8', 'r7', 'r6']);
      // All of a room, and a kept answer shorter than the room.
      for (final kept in const [200, 8, 5]) {
        for (final r in const ['local', 'regional', 'global']) {
          await a.warmNewest(const ['message'], room: r, limit: kept);
          expect(room(r, since: since), direct[r]!.$1, reason: '$r of $kept');
          expect(room(r, since: since, limit: 3), direct[r]!.$2);
        }
      }
      final hits = a.roomHits;
      put('t:message f:X1AAAA ts:${ts(200)} scope:regional m:new');
      put('t:message f:X1AAAA ts:${ts(201)} scope:local m:elsewhere');
      await a.flushNow();
      expect(room('regional', since: since, limit: 3), ['new', 'r11', 'r10']);
      expect(a.roomHits, hits + 1);
    });

    test('whose mail is taken: as the declarations say it, before and after it is kept',
        () async {
      a
        ..selfCallsign = 'X3MEEE'
        ..keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = null);
      void say(String wire) =>
          a.recordMailboxDecl(xprsSign(XprsPacket.parse(wire)!, key));
      say('t:mailbox f:X1AAAA ts:${ts(1)} archive:X3MEEE,X3OTHR');
      say('t:mailbox f:X1CCCC ts:${ts(1)} archive:X3OTHR');
      await a.flushNow();
      List<bool> who() =>
          [for (final c in ['X1AAAA', 'X1CCCC', 'X1NEWW']) a.hasActiveDecl(c)];
      expect(who(), [true, false, false]);
      await a.warmCoHeld();
      expect(who(), [true, false, false]);
      // Declared after it was read: looked up, and only once it is checked.
      a.recordMailboxDecl(
          XprsPacket.parse('t:mailbox f:X1NEWW ts:${ts(2)} archive:X3MEEE sig:bad')!);
      await a.flushNow();
      expect(who(), [true, false, false], reason: 'forged');
      say('t:mailbox f:X1NEWW ts:${ts(3)} archive:X3MEEE');
      await a.flushNow();
      expect(who(), [true, false, true]);
      await a.warmCoHeld();
      expect(who(), [true, false, true]);
    });

    test('a kept room loses what was deleted and nothing else', () async {
      for (var i = 0; i < 90; i++) {
        put('t:message f:X1AAAA ts:${ts(i)} scope:regional m:r$i');
      }
      put('t:message f:X1AAAA ts:${ts(91)} m:elsewhere');
      await a.flushNow();
      for (var i = 0; i < 200 && !a.roomListReady; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      List<String> room({String? since, int limit = 60}) => [
            for (final x in a.query(types: const ['message'], to: const [''],
                room: 'regional', sinceMs: since == null ? null : xprsParseTs(since),
                limit: limit))
              '${x['wire']}'.split(' m:').last
          ];
      await a.warmNewest(const ['message'], room: 'regional', limit: 80);
      final gone = (await a.queryLater(
              types: const ['message'], from: 'X1AAAA', limit: 250))
          .firstWhere((r) => '${r['wire']}'.endsWith('m:r85'))['id'] as String;
      a.purgePublic(gone);
      await a.flushNow();
      final hits = a.roomHits;
      final got = room(since: ts(0));
      expect(got, hasLength(60));
      expect(got.take(5), ['r89', 'r88', 'r87', 'r86', 'r84']);
      expect(a.roomHits, hits + 1, reason: 'from what was kept');
      // The newest eighty of a room that lost one: read again, not 79.
      expect(room(limit: 80), hasLength(80));
      // Filed late, older than what is held: not put behind a gap.
      put('t:message f:X1AAAA ts:${ts(-50)} scope:regional m:late');
      await a.flushNow();
      expect(room(since: ts(-100), limit: 250).last, 'late');
    });

    test('the pictures of a list are looked up on the thread, told once', () async {
      final p = XprsProfiles.instance
        ..keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      a.keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = p.keyResolver = null);
      final pic = '${'A' * 43}.jpg';
      for (final c in ['X1PICA', 'X1PICB']) {
        a.admit(
            xprsSign(
                XprsPacket.parse('t:identity f:$c ts:${ts(1)} nick:$c file:$pic')!,
                key),
            bearer: 'lan');
      }
      await a.flushNow();
      final before = p.revision.value;
      expect(p.pictureSeen('X1PICA'), isNull, reason: 'nothing is read here');
      expect(p.pictureSeen('X1PICB'), isNull);
      expect(p.pictureSeen('X1NOPE'), isNull);
      for (var i = 0; i < 200 && p.revision.value == before; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(p.revision.value, before + 1);
      expect(p.pictureSeen('X1PICA'), isNotNull);
      expect(p.pictureSeen('X1PICB'), isNotNull);
      expect(p.pictureSeen('X1NOPE'), isNull);
      expect(p.nickSeen('X1PICB'), 'X1PICB');
    });

    test('the counters come with the answer of the writing thread', () async {
      a.followedKinds = {'event'};
      addTearDown(() => a.followedKinds = {});
      for (var i = 0; i < 12; i++) {
        put('t:event f:X1CNTA ts:${ts(i)} m:word $i');
      }
      await a.flushNow();
      expect(a.countOf(), 12);
      // What the file says, read anew, is the same.
      final db = openStoreDb('${dir.path}/a.zx');
      addTearDown(db.dispose);
      final n = db
          .select('SELECT COUNT(*) n, SUM(length(wire)) b FROM packets WHERE pts > 0')
          .first;
      expect((a.countOf(), a.dataBytes), (n['n'], n['b']));
    });

    test('of somebody who declared many times the newest are kept', () async {
      a
        ..selfCallsign = 'X3MEEE'
        ..keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = null);
      for (var i = 0; i < 60; i++) {
        final other = 'X3N${'ABCDEFGHIJ'[i % 10]}AA';
        a.recordMailboxDecl(xprsSign(
            XprsPacket.parse(
                't:mailbox f:X1AAAA ts:${ts(i)} archive:X3MEEE,$other')!,
            key));
      }
      a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:X1BBBB ts:${ts(1)} archive:X3MEEE')!, key));
      await a.flushNow();
      expect(a.debugDeclsOf('X1AAAA'), 32);
      expect(a.debugDeclsOf('X1BBBB'), 1);
      expect(a.holdersFor('X1AAAA'), ['X3MEEE', 'X3NJAA']);
      expect(a.holdersFor('X1BBBB'), ['X3MEEE']);
    });

    test('whether two ever wrote to each other, read on the thread', () async {
      for (var i = 0; i < 20; i++) {
        put('t:message f:X1MEEE d:X1AAAA ts:${ts(i)} m:to$i');
      }
      put('t:message f:X1BBBB d:X1MEEE ts:${ts(30)} m:from');
      put('t:message f:X1CCCC ts:${ts(31)} m:room');
      await a.flushNow();
      for (final (c, yes) in [('X1AAAA', true), ('X1BBBB', true), ('X1CCCC', false)]) {
        expect(a.hasExchanged('X1MEEE', c), yes, reason: c);
        expect(await a.hasExchangedLater('X1MEEE', c), yes, reason: c);
      }
    });

    test('a status answer never reads who shares this archive itself', () async {
      a
        ..selfCallsign = 'X3MEEE'
        ..keyResolver = (_) => XprsCrypto.publicKeyXOnly(key);
      addTearDown(() => a.keyResolver = null);
      a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:X1AAAA ts:${ts(1)} archive:X3MEEE,X3OTHR')!, key));
      await a.flushNow();
      // The next start: nothing was read yet.
      a.debugForgetCoHeld();
      expect(a.partners(), isEmpty);
      await a.coHeldReady();
      expect(a.partners(), ['X3OTHR']);
    });
  });

  test('what arrives while the mesh is wired is handed on after, in order', () async {
    PacketGateway.debugReset();
    final heard = <String>[];
    PacketGateway.onXprsPacket = (p, b, peer, rssi, wire) => heard.add(p['m']!);
    RxVerdict say(String m) => PacketGateway.instance.receive(
        Uint8List.fromList(
            utf8.encode('t:status f:X1AAAA ts:2027-01-01_10:00:00 m:$m')),
        bearer: 'lan', lane: RxLane.advert);
    PacketGateway.hold();
    expect(say('a'), RxVerdict.xprs);
    say('b');
    expect(heard, isEmpty);
    final done = PacketGateway.release();
    say('c');
    await done;
    expect(heard, ['a', 'b', 'c']);
    say('d');
    expect(heard, ['a', 'b', 'c', 'd'], reason: 'the door is open again');
    PacketGateway.debugReset();
  });

  group('an identity whose signature is not checked yet', () {
    final pub = XprsCrypto.publicKeyXOnly(key);
    final npub = NostrCrypto.encodeNpub(HEX.encode(pub));
    final heard = <String>[];
    setUp(() {
      PacketGateway.debugReset();
      heard.clear();
      PacketGateway.onXprsPacket =
          (p, b, peer, rssi, wire) => heard.add('${p['f']} ${p['m'] ?? p.type}');
      WappDelivery.verifyOffThread = true;
    });
    tearDown(() {
      WappDelivery.verifyOffThread = false;
      PacketGateway.debugReset();
    });
    void say(XprsPacket p) => PacketGateway.instance.receive(
        Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'lan', lane: RxLane.advert);
    XprsPacket identity(String ts) => xprsSign(
        XprsPacket.parse('t:identity f:X1AAAA ts:$ts k:$npub')!, key);
    XprsPacket words(String from, String m) =>
        XprsPacket.parse('t:status f:$from ts:2027-01-01_10:00:00 m:$m')!;

    test('what its author says after it waits behind it, others do not', () async {
      final id = identity('2027-01-01_09:00:00');
      say(id);
      say(words('X1AAAA', 'a'));
      say(identity('2027-01-01_09:30:00'));
      say(words('X1AAAA', 'b'));
      say(words('X1BBBB', 'other'));
      expect(heard, ['X1BBBB other'], reason: 'the signature is not checked here');
      for (var i = 0; i < 200 && heard.length < 5; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(heard.skip(1),
          ['X1AAAA identity', 'X1AAAA a', 'X1AAAA identity', 'X1AAAA b']);
      expect(xprsVerdictKnown(id, pub), isTrue);
      say(words('X1AAAA', 'later'));
      expect(heard.last, 'X1AAAA later', reason: 'nothing waits any more');
    });

    test('a receipt and a word that mail is kept wait the same way, in order', () async {
      final a = XprsArchive.instance;
      final was = a.keyResolver;
      addTearDown(() => a.keyResolver = was);
      a.keyResolver = (c) => c == 'X1AAAA' ? pub : null;
      XprsPacket signed(String w) => xprsSign(XprsPacket.parse(w)!, key);
      final receipt = signed('t:receipt f:X1AAAA d:X1ZZZZ ts:2027-01-01_09:00:00 r:abc123 s:ack');
      final held = signed('t:observation f:X1AAAA d:X1ZZZZ ts:2027-01-01_09:00:01 s:held r:abc124');
      say(receipt);
      say(held);
      say(words('X1AAAA', 'after'));
      // Nobody knows its key: nothing to wait for.
      say(signed('t:receipt f:X1NOKY d:X1ZZZZ ts:2027-01-01_09:00:02 r:abc125 s:ack'));
      // A beacon is not believed on a signature here: it does not wait.
      say(signed('t:observation f:X1BBBB ts:2027-01-01_09:00:03 hears:X1AAAA'));
      expect(heard, ['X1NOKY receipt', 'X1BBBB observation']);
      for (var i = 0; i < 200 && heard.length < 5; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(heard.skip(2), ['X1AAAA receipt', 'X1AAAA observation', 'X1AAAA after']);
      expect(xprsVerdictKnown(receipt, pub), isTrue);
      expect(xprsVerdictKnown(held, pub), isTrue);
    });

    test('a decoration, which names no key, and an ask of this station wait too', () async {
      final a = XprsArchive.instance;
      final was = (a.keyResolver, a.selfCallsign);
      addTearDown(() {
        a.keyResolver = was.$1;
        a.selfCallsign = was.$2;
      });
      a
        ..keyResolver = ((c) => c == 'X1AAAA' ? pub : null)
        ..selfCallsign = 'X1ZZZZ';
      XprsPacket signed(String w) => xprsSign(XprsPacket.parse(w)!, key);
      final face = signed('t:identity f:X1AAAA ts:2027-01-02_09:00:00 nick:Ann');
      final ask = signed('t:command f:X1AAAA d:X1ZZZZ ts:2027-01-02_09:00:01 cmd:history');
      say(face);
      say(ask);
      expect(heard, isEmpty);
      for (var i = 0; i < 200 && heard.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(heard, ['X1AAAA identity', 'X1AAAA command']);
      expect(xprsVerdictKnown(face, pub) && xprsVerdictKnown(ask, pub), isTrue);
      // Asked of somebody else: nothing here believes it, nothing is checked.
      say(signed('t:command f:X1AAAA d:X1OTHR ts:2027-01-02_09:00:02 cmd:history'));
      expect(heard, hasLength(3));
    });

    test('a signature that is wrong is handed on and known as wrong', () async {
      final good = identity('2027-01-01_11:00:00');
      final bad = XprsPacket.parse(good.encode().replaceFirst('11:00:00', '11:00:01'))!;
      say(bad);
      for (var i = 0; i < 200 && heard.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(heard, ['X1AAAA identity']);
      expect(xprsVerify(bad, pub), XprsSigState.forged);
    });
  });

  test('words from another device of mine are kept once their key was checked', () async {
    final d = XprsOwnDevices.instance..resetForTest();
    final was = (d.ownKey, d.held, d.keep, d.checkAway);
    addTearDown(() {
      d
        ..ownKey = was.$1
        ..held = was.$2
        ..keep = was.$3
        ..checkAway = was.$4
        ..resetForTest();
    });
    final kept = <String>[];
    d
      ..ownKey = (() => XprsCrypto.publicKeyXOnly(key))
      ..held = ((_) => false)
      ..keep = ((p, _) => kept.add(p['m']!))
      ..checkAway = xprsWarmVerdict;
    final p = xprsSign(
        XprsPacket.parse('t:status f:X1AAAA ts:2027-01-01_12:00:00 m:elsewhere')!, key);
    d
      ..heard(p, bearer: 'lan')
      ..heard(p, bearer: 'ble');
    expect(kept, isEmpty);
    for (var i = 0; i < 200 && kept.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    d.heard(p, bearer: 'rns');
    expect(kept, ['elsewhere']);
    final forged = XprsPacket.parse(p.encode().replaceFirst('m:elsewhere', 'm:else'))!;
    d.heard(forged, bearer: 'lan');
    for (var i = 0; i < 200 && d.notSigned == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect((kept.length, d.notSigned), (1, 1));
  });

  test('what the custody store holds, counted on its own thread', () async {
    final dir = Directory.systemTemp.createTempSync('xprs-counts');
    final store = MeshStore.instance..init('${dir.path}/mesh.zx');
    addTearDown(() {
      store.close();
      dir.deleteSync(recursive: true);
    });
    expect(await store.whenWorkerUp(), isTrue);
    await store.countsLater(); // the one of the start
    expect((store.pendingCount(), store.owesMail), (0, false));
    for (var i = 0; i < 3; i++) {
      store.offer(
          target: 'X1DEST', sender: 'X1AAAA',
          wire: Uint8List.fromList(utf8.encode('t:message f:X1AAAA d:X1DEST m:$i')),
          am: 'aaaa0$i');
    }
    // Known before anybody counted again, also when it is not committed yet.
    expect((store.pendingCount(), store.owesMail), (3, true));
    store.commitNow();
    final c = await store.countsLater(), here = store.counts();
    expect((c.inTransit, c.archived, c.bytes, c.receivedAms),
        (here.inTransit, here.archived, here.bytes, here.receivedAms));
    expect(c.inTransit, 3);
    expect(store.countsSeen().inTransit, 3);
    expect(store.pendingCount(), 3);
    for (var i = 0; i < 3; i++) {
      store.purgeAm('aaaa0$i');
    }
    // Released a moment ago: "nothing owed" is asked of the store itself.
    store.commitNow();
    await store.countsLater();
    expect((store.pendingCount(), store.owesMail, store.countPending()), (0, false, 0));
  });

  test('what aged out of the custody store goes on its own thread, nothing else',
      () async {
    final dir = Directory.systemTemp.createTempSync('xprs-sweep');
    final store = MeshStore.instance..init('${dir.path}/mesh.zx');
    addTearDown(() {
      store.close();
      dir.deleteSync(recursive: true);
    });
    expect(await store.whenWorkerUp(), isTrue);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final db = openStoreDb('${dir.path}/mesh.zx');
    void held(String am, int age, {int live = 0, int state = 0}) => db.execute(
        'INSERT INTO mesh_store(am, target, sender, wire, ts, size, urg, state, live) '
        "VALUES(?, 'X1DEST', 'X1AAAA', ?, ?, 10, 1, ?, ?)",
        [am, Uint8List.fromList(utf8.encode('w')), now - age, state, live]);
    db.transaction(() {
      held('fresh', 60);
      held('sixdays', 6 * 86400);
      held('old', MeshStore.retentionS + 60);
      held('oldgiven', MeshStore.retentionS + 60, state: 1);
      held('livenow', 30, live: 1);
      held('livepast', 600, live: 1);
      for (final (am, age) in [('seen', 3600), ('longago', MeshStore.receivedWindowS * 2 + 60)]) {
        db.execute('INSERT INTO received_ams(am, ts) VALUES(?, ?)', [am, now - age]);
      }
    });
    List<String> left(String table, List<String> of) => [
          for (final am in of)
            if (db.select('SELECT 1 FROM $table WHERE am = ?', [am]).isNotEmpty) am,
        ];
    await store.sweepSliced();
    expect(left('mesh_store', ['fresh', 'sixdays', 'old', 'oldgiven', 'livenow', 'livepast']),
        ['fresh', 'sixdays', 'livenow']);
    expect(left('received_ams', ['seen', 'longago']), ['seen']);
    expect(store.countPending(), 3);

    // More than it may hold: the oldest go, mail of a higher urgency last.
    db.transaction(() {
      for (var i = 0; i < MeshStore.pendingRowsMax + 20; i++) {
        held('m$i', 100 + i);
      }
    });
    await store.sweepSliced();
    expect(
        db.select('SELECT COUNT(*) c FROM mesh_store WHERE state = 0').first['c'],
        MeshStore.pendingRowsMax);
    expect(await store.whenWorkerUp(), isTrue, reason: 'done there, not by the steps here');
    db.dispose();
    expect(store.countPending(), MeshStore.pendingRowsMax);
    expect(store.pendingCount(), MeshStore.pendingRowsMax);
  });

  test('the file of the custody store is not written anew while somebody looks', () async {
    final dir = Directory.systemTemp.createTempSync('xprs-compact');
    final path = '${dir.path}/mesh.zx';
    final store = MeshStore.instance;
    final was = CoreHost.anyoneLooking;
    addTearDown(() {
      CoreHost.anyoneLooking = was;
      store.close();
      dir.deleteSync(recursive: true);
    });
    store.init(path);
    expect(await store.whenWorkerUp(), isTrue);
    await store.sweepSliced(); // the size it begins with
    final db = openStoreDb(path, autoCompact: false);
    db.execute('CREATE TABLE filler(id INTEGER PRIMARY KEY, b BLOB)');
    final rnd = Random(7);
    Uint8List noise() =>
        Uint8List.fromList([for (var i = 0; i < 1 << 20; i++) rnd.nextInt(256)]);
    for (var i = 0; i < 8; i++) {
      db.execute('INSERT OR REPLACE INTO filler VALUES(1, ?)', [noise()]);
    }
    int size() => File(path).lengthSync();
    final grown = size();
    expect(grown, greaterThan(7 << 20));
    CoreHost.anyoneLooking = () => true;
    await store.sweepSliced();
    expect(size(), greaterThanOrEqualTo(grown));
    CoreHost.anyoneLooking = () => false;
    await store.sweepSliced();
    expect(size(), lessThan(3 << 20));
    db.dispose();
  });
}
