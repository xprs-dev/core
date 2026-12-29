// A phone's X3 beacons the install's one `lx:` beside the person's X1. The
// address keeps naming the person (an inbound chat is theirs), and the X3 --
// the archiver -- still resolves to it.
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  const dest = '0123456789abcdef0123456789abcdef';
  final rns = RnsService.instance;

  test('the person first, then the device: the device is an alias', () {
    rns.noteLxmfCallsign(dest, 'X1PERSN');
    rns.noteLxmfCallsign(dest, 'X3DEVCE');
    expect(rns.callsignForLxmfDest(dest), 'X1PERSN');
    expect(rns.lxmfDestForCallsign('X3DEVCE'), dest);
  });

  test('the device first, then the person: the person takes the address', () {
    const d2 = 'fedcba9876543210fedcba9876543210';
    rns.noteLxmfCallsign(d2, 'X3DEVC2');
    rns.noteLxmfCallsign(d2, 'X1PERS2');
    expect(rns.callsignForLxmfDest(d2), 'X1PERS2');
    expect(rns.lxmfDestForCallsign('X3DEVC2'), d2);
  });

  test("a signed observation's lx: teaches where its X3 is; a forged one does not",
      () {
    final d = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);
    XprsArchive.instance.keyResolver = (_) => XprsCrypto.publicKeyXOnly(d);
    addTearDown(() => XprsArchive.instance.keyResolver = null);
    const lx = 'aaaabbbbccccddddaaaabbbbccccdddd';
    rns.noteLxmfCallsign(lx, 'X1OWNER');
    final obs = xprsSign(
        XprsPacket.parse('t:observation f:X3ARCHV ts:2026-11-18_00:00:00 '
            'link:lan serve:archive lx:$lx')!,
        d);
    final forged = XprsPacket.parse(
        obs.encode().replaceFirst('X3ARCHV', 'X3OTHER'))!;
    rns.noteSignedLx(forged);
    expect(rns.lxmfDestForCallsign('X3OTHER'), '');
    rns.noteSignedLx(obs);
    expect(rns.lxmfDestForCallsign('X3ARCHV'), lx);
    expect(rns.callsignForLxmfDest(lx), 'X1OWNER');
  });

  test('a device known by its station announce, with messages of its own: '
      'written to at the address its key gives, whichever came first', () async {
    Future<RnsAnnounce> say(
        RnsIdentity id, String app, List<String> aspects, List<int> data) async {
      final p = await RnsAnnounceBuilder.build(id, app, aspects,
          appData: Uint8List.fromList(data));
      return (await validateAnnounce(RnsPacket.parse(p.pack())!))!;
    }

    for (final (i, call) in ['X3FONE', 'X3FOND'].indexed) {
      final id = await RnsIdentity.generate();
      final both = [
        await say(id, 'xprs', ['wapp'], [
          4,
          ...utf8.encode('xprs'),
          ...utf8.encode('t:observation f:$call ts:2026-12-28_00:00:00')
        ]),
        await say(id, 'lxmf', ['delivery'], utf8.encode('X1NAME')),
      ];
      for (final a in i == 0 ? both : both.reversed) {
        await rns.debugObserveAnnounce(a);
      }
      expect(
          rns.lxmfDestForCallsign(call),
          RnsDestination.hash(id, 'lxmf', ['delivery'])
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join(),
          reason: call);
    }
  });
}
