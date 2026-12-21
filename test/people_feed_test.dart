// What feeds XprsPeople, and the reader that closes the wait measured on
// 2026-11-21: a station that knew an archiver's LXMF announce but not its
// chat announce could not fetch a file from it.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';

void main() {
  final people = XprsPeople.instance;
  setUp(people.debugReset);
  tearDown(people.debugReset);

  test('a callsign is filed under its keyless record until the key arrives',
      () {
    const rns = '3e2c78de1f4eb606116c218493594745';
    expect(people.holderOfCall('x3ptzm'), '~callsign:X3PTZM');
    people.noteForCall('X3PTZM', XprsIdType.reticulum, rns,
        evidence: XprsIdEvidence.observed, via: 'rns');
    expect(people.reachCall('X3PTZM', XprsIdType.reticulum), [rns]);
    expect(people.personWith(XprsIdType.callsign, 'X3PTZM'), isNull);

    // Its t:identity verifies: the key takes the record over.
    const npub =
        'npub1ptzm5k5zv9v3sjyjxv9u3pxa7n66ppl4zfa8w3e7f7lpc0eshfsqfhe4hf';
    people.claim(npub, XprsIdType.callsign, 'X3PTZM',
        evidence: XprsIdEvidence.derived);
    expect(people.holderOfCall('X3PTZM'), npub);
    expect(people.reachCall('X3PTZM', XprsIdType.reticulum), [rns],
        reason: 'what was learned before the key is the person\'s now');
    expect(people.of('~callsign:X3PTZM'), isEmpty);
  });

  test('an issued callsign is a licence, a derived one a callsign', () {
    expect(XprsPeople.callType('X1QZ3N'), XprsIdType.callsign);
    expect(XprsPeople.callType('x5grup'), XprsIdType.callsign);
    expect(XprsPeople.callType('CT1ABC'), XprsIdType.licence);
    expect(XprsPeople.callType('EA/CT1ABC'), XprsIdType.licence);
    expect(people.holderOfCall('CT1ABC'), '~licence:CT1ABC');
  });

  test('a hardware address is a station\'s own once it has kept answering; '
      'one that rotates never is', () {
    var now = 1795000000000;
    people.nowMs = () => now;
    const board = 'A4:CF:12:0B:7E:31';
    // A board: the same address for an hour.
    expect(people.noteAddress('X3VGAZ', XprsIdType.ble, board), isFalse,
        reason: 'the first sighting proves nothing');
    now += 10 * 60 * 1000;
    expect(people.noteAddress('X3VGAZ', XprsIdType.ble, board), isFalse);
    now += 25 * 60 * 1000;
    expect(people.noteAddress('X3VGAZ', XprsIdType.ble, board), isTrue);
    expect(people.reachCall('X3VGAZ', XprsIdType.ble), [board]);
    expect(people.holders(XprsIdType.ble, board), ['~callsign:X3VGAZ']);
    // A phone: a new address every quarter of an hour.
    for (var i = 0; i < 12; i++) {
      now += 15 * 60 * 1000;
      final rotating = '5A:00:00:00:00:${i.toRadixString(16).padLeft(2, '0')}';
      people.noteAddress('X1PHONE', XprsIdType.ble, rotating);
      now += 5 * 60 * 1000;
      people.noteAddress('X1PHONE', XprsIdType.ble, rotating);
    }
    expect(people.reachCall('X1PHONE', XprsIdType.ble), isEmpty);
  });

  test('an announce heard again files nothing again: one piece of work a '
      'node, not one a packet', () async {
    final rns = RnsService.instance;
    final id = await RnsIdentity.generate();
    final pkt = await RnsAnnounceBuilder.build(id, 'lxmf', const ['delivery'],
        appData: Uint8List.fromList('X3BUSY'.codeUnits));
    final ann = await validateAnnounce(RnsPacket.parse(pkt.pack())!);
    await rns.debugObserveAnnounce(ann!);
    final after = people.noted;
    expect(after, greaterThan(0));
    // A public hub repeats it hundreds of times a minute.
    for (var i = 0; i < 200; i++) {
      await rns.debugObserveAnnounce(ann);
    }
    expect(people.noted, after,
        reason: 'the same words from the same node cost one comparison');
    expect(people.reachCall('X3BUSY', XprsIdType.reticulum), hasLength(1));
  });

  test('a packet from the same address is settled by one lookup', () {
    var now = 1795000000000;
    people.nowMs = () => now;
    const mac = 'A4:CF:12:0B:7E:31';
    people.noteAddress('X3VGAZ', XprsIdType.ble, mac);
    final after = people.noted;
    // Beacons every few seconds for four minutes.
    for (var i = 0; i < 80; i++) {
      now += 3000;
      people.noteAddress('X3VGAZ', XprsIdType.ble, mac);
    }
    expect(people.noted, after);
    // And the rule still holds: half an hour on, it is the station's own.
    now += 31 * 60 * 1000;
    expect(people.noteAddress('X3VGAZ', XprsIdType.ble, mac), isTrue);
  });

  test('a node on another mesh is a record with no key until somebody says '
      'it is theirs', () {
    final node = XprsPeople.unclaimed(XprsIdType.meshtastic, 'MTA1B2C3D4');
    people.note(node, XprsIdType.meshtastic, 'MTA1B2C3D4',
        evidence: XprsIdEvidence.relayed, via: 'X3DCK0');
    expect(people.of(node).single.via, 'X3DCK0');
    expect(people.personWith(XprsIdType.meshtastic, 'MTA1B2C3D4'), isNull);
    // The person states it (6.3.3): theirs now, as their signed word.
    const npub =
        'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f';
    people.stated(npub, 'meshtastic', 'MTA1B2C3D4', tsMs: 1795000000000);
    expect(people.personWith(XprsIdType.meshtastic, 'MTA1B2C3D4'), npub);
  });

  test('after a restart a callsign\'s key is answered from the record: a '
      'derived one by arithmetic, an issued one by who holds its lease', () {
    final rns = RnsService.instance;
    final kp = NostrCrypto.generateKeyPair();
    final call = 'X1${NostrCrypto.deriveCallsign(kp.publicKeyHex)}';
    final npub = NostrCrypto.encodeNpub(kp.publicKeyHex);
    // What an earlier run filed: the key's own callsign, by arithmetic, and
    // an issued callsign the same key bound.
    people.claim(npub, XprsIdType.callsign, call,
        evidence: XprsIdEvidence.derived);
    people.claim(npub, XprsIdType.licence, 'CT1ZZZ',
        evidence: XprsIdEvidence.signed);
    // This run has heard no identity packet.
    expect(rns.pubkeyForCallsign(call), kp.publicKeyHex);
    expect(rns.pubkeyForCallsign('$call-2'), kp.publicKeyHex,
        reason: 'a device suffix is the same person (3.1)');
    expect(rns.pubkeyForCallsign('CT1ZZZ'), isNull,
        reason: 'signing for an issued callsign is not holding it');
    // It holds the lease (6.4.2, xprs_issued_callsign_keys_test).
    people.claimCallsign(npub, 'CT1ZZZ');
    expect(rns.pubkeyForCallsign('CT1ZZZ'), kp.publicKeyHex);
    // An issued callsign somebody was only seen beside is not theirs.
    people.note(npub, XprsIdType.licence, 'CT9SEEN',
        evidence: XprsIdEvidence.observed);
    expect(rns.pubkeyForCallsign('CT9SEEN'), isNull);
    // A callsign only OBSERVED beside a key is not proof of it.
    final other = NostrCrypto.generateKeyPair();
    people.note(NostrCrypto.encodeNpub(other.publicKeyHex),
        XprsIdType.callsign, 'X1FAKE9',
        evidence: XprsIdEvidence.observed);
    expect(rns.pubkeyForCallsign('X1FAKE9'), isNull);
  });

  test('the peer file of older builds is moved into the record once, and '
      'removed', () async {
    final rns = RnsService.instance;
    final tmp = Directory.systemTemp.createTempSync('xprspeers');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final id = await RnsIdentity.generate();
    final pubHex = id
        .getPublicKey()
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final f = File('${tmp.path}/call_peers.json')
      ..writeAsStringSync(jsonEncode({'X3OLDY': pubHex, 'junk': 'zz'}));
    rns.callPeersPath = f.path;
    addTearDown(() => rns.callPeersPath = null);
    rns.debugImportCallPeers();
    expect(f.existsSync(), isFalse, reason: 'nothing writes it any more');
    final got = rns.identityForCallsign('x3oldy');
    expect(got, isNotNull);
    expect(got!.hexHash, RnsIdentity.fromPublicKey(id.getPublicKey()).hexHash);
    rns.debugImportCallPeers(); // no file: nothing to do, nothing thrown
  });

  test('a station named only by its LXMF announce is reachable by callsign',
      () async {
    final rns = RnsService.instance;
    final id = await RnsIdentity.generate();
    expect(rns.identityForCallsign('X3ARCH'), isNull);
    // Its lxmf.delivery announce, carrying its name; no chat announce.
    final pkt = await RnsAnnounceBuilder.build(id, 'lxmf', const ['delivery'],
        appData: Uint8List.fromList('X3ARCH'.codeUnits));
    final ann = await validateAnnounce(RnsPacket.parse(pkt.pack())!);
    await rns.debugObserveAnnounce(ann!);
    final got = rns.identityForCallsign('X3ARCH');
    expect(got, isNotNull,
        reason: 'every destination of a node hangs off one identity');
    expect(got!.hexHash, RnsIdentity.fromPublicKey(id.getPublicKey()).hexHash);
    expect(
        people.reachCall('X3ARCH', XprsIdType.reticulum), [got.hexHash]);
    expect(people.reachCall('X3ARCH', XprsIdType.lxmf), hasLength(1));
  });

  group('a station is bound only to its own wires on the xprs/wapp lane', () {
    // An archiver answers a history ask by replaying stored wires as they
    // were signed, and a relay passes wires on: taking each `f:` as the
    // carrier's tied every author to the archiver, and a reader linked to
    // the archiver for a file only the author held (bench 2026-12-08).
    Future<RnsIdentity> chat(String call) async {
      final id = await RnsIdentity.generate();
      final pkt = await RnsAnnounceBuilder.build(id, 'xprs', const ['chat'],
          appData: Uint8List.fromList(call.codeUnits));
      await RnsService.instance
          .debugObserveAnnounce((await validateAnnounce(RnsPacket.parse(pkt.pack())!))!);
      return id;
    }

    Future<void> wapp(RnsIdentity id, String wire) async {
      final tag = 'xprs'.codeUnits;
      final pkt = await RnsAnnounceBuilder.build(id, 'xprs', const ['wapp'],
          appData: Uint8List.fromList([tag.length, ...tag, ...utf8.encode(wire)]));
      await RnsService.instance
          .debugObserveAnnounce((await validateAnnounce(RnsPacket.parse(pkt.pack())!))!);
    }

    String hexOf(RnsIdentity id) =>
        RnsIdentity.fromPublicKey(id.getPublicKey()).hexHash;

    test('its own wire binds it; another station\'s does not', () async {
      final rns = RnsService.instance;
      final arch = await chat('X3ARCV');
      await wapp(arch, 't:result f:X3ARCV d:X1READ ts:2026-12-08_12:00:00 code:200');
      expect(rns.identityForCallsign('X3ARCV')?.hexHash, hexOf(arch));
      // A replayed holder's wire, no via:
      await wapp(arch, 't:file f:X3HOLD ts:2026-12-08_12:00:01 file:abc.zx size:5');
      expect(rns.identityForCallsign('X3HOLD'), isNull,
          reason: 'the archiver carried it; it is not the holder');
      // A relayed one.
      await wapp(arch, 't:identity f:X3HLD2 ts:2026-12-08_12:00:02 nick:x via:X3ARCV');
      expect(rns.identityForCallsign('X3HLD2'), isNull);
    });

    test('a signed statement outranks a guess, and a contradicting guess is '
        'no answer', () async {
      final rns = RnsService.instance;
      // An identity that never announced a chat callsign carries the wire.
      final carrier = await RnsIdentity.generate();
      await wapp(carrier, 't:post f:X3SAID ts:2026-12-08_12:00:03 m:hi');
      expect(rns.identityForCallsign('X3SAID')?.hexHash, hexOf(carrier),
          reason: 'with nothing better known, the carrier is the guess');
      // The station states its own Reticulum identity, signed (6.3.3).
      final own = await RnsIdentity.generate();
      people.noteForCall('X3SAID', XprsIdType.reticulum, hexOf(own),
          evidence: XprsIdEvidence.signed, via: XprsPeople.said);
      expect(rns.identityForCallsign('X3SAID'), isNull,
          reason: 'its key is not heard yet: reachIdentity asks for a path');
      await rns.debugObserveAnnounce((await validateAnnounce(RnsPacket.parse(
          (await RnsAnnounceBuilder.build(own, 'xprs', const ['files']))
              .pack())!))!);
      expect(rns.identityForCallsign('X3SAID')?.hexHash, hexOf(own));
    });

    test('a holder known only by its identity can be read from', () async {
      // A phone's device callsign has no LXMF: reachableByCallsign said no,
      // and a tap on a file it held never asked it (bench 2026-12-08).
      final rns = RnsService.instance;
      expect(rns.filesReachable('X3DEVC'), isFalse);
      final dev = await RnsIdentity.generate();
      people.noteForCall('X3DEVC', XprsIdType.reticulum, hexOf(dev),
          evidence: XprsIdEvidence.signed, via: XprsPeople.said);
      expect(rns.reachableByCallsign('X3DEVC'), isFalse);
      expect(rns.filesReachable('X3DEVC'), isTrue);
    });
  });
}
