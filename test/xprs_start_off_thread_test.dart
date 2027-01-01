// The start of the app, off the thread that draws (app performance.md 8.69):
// signatures of what the device says by itself, who named this archive, the
// newest of what the wapps follow, and packets that arrive while the mesh is
// being wired.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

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
}
