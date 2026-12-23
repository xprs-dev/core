// A person changes address: a profile opened on another device, a reinstall,
// or an app that announced the new profile's name from the old profile's
// Reticulum identity (up to 1.17.28). A server went on looking for the
// pictures of a mail at the address the phone had left (2026-12-22).
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String _ts(DateTime t) =>
    t.toUtc().toIso8601String().substring(0, 19).replaceFirst('T', '_');

void main() {
  final rns = RnsService.instance;
  final people = XprsPeople.instance;
  final d = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);

  Future<(RnsIdentity, String)> device() async {
    final id = await RnsIdentity.generate();
    return (id, _hex(RnsDestination.hash(id, 'lxmf', ['delivery'])));
  }

  Future<void> announce(RnsIdentity id, String name) async {
    final pkt = await RnsAnnounceBuilder.build(id, 'xprs', ['chat'],
        appData: Uint8List.fromList(name.codeUnits));
    final ann = await validateAnnounce(RnsPacket.parse(pkt.pack())!);
    await rns.debugObserveAnnounce(ann!);
  }

  XprsPacket beacon(String call, String lx, DateTime at, {BigInt? key}) =>
      xprsSign(
          XprsPacket.parse('t:observation f:$call ts:${_ts(at)} '
              'link:lan lx:$lx')!,
          key ?? d);

  setUp(() {
    people.debugReset();
    XprsArchive.instance.keyResolver = (_) => XprsCrypto.publicKeyXOnly(d);
  });
  tearDown(() => XprsArchive.instance.keyResolver = null);

  test('an address that takes another name leaves the first person', () async {
    final (a, lxA) = await device();
    await announce(a, 'X1AAAA');
    expect(people.reachCall('X1AAAA', XprsIdType.reticulum), [a.hexHash]);
    // The same device, another profile.
    await announce(a, 'X1BBBB');
    expect(people.reachCall('X1BBBB', XprsIdType.reticulum), [a.hexHash]);
    expect(people.reachCall('X1AAAA', XprsIdType.reticulum), isEmpty);
    expect(people.reachCall('X1AAAA', XprsIdType.lxmf), isNot(contains(lxA)));
  });

  test('a signed address and the archive on the same device stay', () async {
    final (a, lxA) = await device();
    people.noteForCall('X3ARCH', XprsIdType.reticulum, a.hexHash,
        evidence: XprsIdEvidence.observed, via: 'rns');
    people.noteForCall('X1SIGN', XprsIdType.lxmf, lxA,
        evidence: XprsIdEvidence.signed);
    await announce(a, 'X1CCCC');
    expect(people.reachCall('X3ARCH', XprsIdType.reticulum), [a.hexHash]);
    expect(people.reachCall('X1SIGN', XprsIdType.lxmf), [lxA]);
  });

  test('the address signed last comes first; an old replay changes nothing',
      () async {
    final now = DateTime.now();
    final (oldId, oldLx) = await device();
    final (newId, newLx) = await device();
    // The old address was announced last, so by the announces alone it wins.
    await announce(newId, 'X1DDDD');
    await announce(oldId, 'X1DDDD');
    rns.noteSignedLx(
        beacon('X1DDDD', newLx, now.subtract(const Duration(minutes: 1))));
    expect(rns.identityForCallsign('X1DDDD')!.hexHash, newId.hexHash);
    expect([for (final i in rns.identitiesForCallsign('X1DDDD')) i.hexHash],
        [newId.hexHash, oldId.hexHash]);

    // An archive replays the beacon of an hour ago.
    rns.noteSignedLx(
        beacon('X1DDDD', oldLx, now.subtract(const Duration(hours: 1))));
    expect(rns.identityForCallsign('X1DDDD')!.hexHash, newId.hexHash);

    // It really goes back.
    rns.noteSignedLx(beacon('X1DDDD', oldLx, now));
    expect(rns.identityForCallsign('X1DDDD')!.hexHash, oldId.hexHash);
  });

  test('a beacon somebody else signed, or dated ahead, moves nobody', () async {
    final now = DateTime.now();
    final (mine, lx) = await device();
    final (other, otherLx) = await device();
    await announce(other, 'X1EEEE');
    await announce(mine, 'X1EEEE');
    rns.noteSignedLx(beacon('X1EEEE', lx, now));
    rns.noteSignedLx(beacon(
        'X1EEEE', otherLx, now.add(const Duration(seconds: 30)),
        key: BigInt.from(77)));
    rns.noteSignedLx(
        beacon('X1EEEE', otherLx, now.add(const Duration(days: 300))));
    expect(rns.identityForCallsign('X1EEEE')!.hexHash, mine.hexHash);
    // The true station still moves afterwards.
    rns.noteSignedLx(
        beacon('X1EEEE', otherLx, now.add(const Duration(seconds: 60))));
    expect(rns.identityForCallsign('X1EEEE')!.hexHash, other.hexHash);
  });
}
