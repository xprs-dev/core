// Where a station named as a holder is reached (torrents, 2026-12-27): an
// archive hands on what others signed, unchanged, over its own address. What
// it hands on never says where its author is, and what came before the
// author's key is read when the key is learned.
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

void main() {
  final rns = RnsService.instance;
  final d = BigInt.parse('77aa1234567890abcdef1234567890abcdef', radix: 16);
  final pub = XprsCrypto.publicKeyXOnly(d);
  const archive = '764d3b9a41fb8a29806f7fead253f159';
  String now() => xprsNowTs(DateTime.now().millisecondsSinceEpoch);
  final keys = <String, Uint8List>{};
  setUp(() {
    keys.clear();
    XprsArchive.instance.keyResolver = (c) => keys[c];
    XprsProfiles.instance.keyResolver = (c) => keys[c];
  });
  tearDown(() {
    XprsArchive.instance.keyResolver = null;
    XprsProfiles.instance.keyResolver = null;
  });

  test('a replayed announcement does not give its author the archive address',
      () {
    keys['X3HOLDA'] = pub;
    for (final t in ['service', 'identity', 'file', 'observation']) {
      rns.noteStationSender(
          archive,
          xprsSign(
                  XprsPacket.of({
                    't': t,
                    'f': 'X3HOLDA',
                    'ts': now(),
                    'serve': 'archive'
                  }),
                  d)
              .encode());
    }
    expect(rns.lxmfDestForCallsign('X3HOLDA'), '');
  });

  test('its own fresh answer does; an old one does not', () {
    keys['X3HOLDB'] = pub;
    String answer(String ts) => xprsSign(
            XprsPacket.of({
              't': 'result',
              'f': 'X3HOLDB',
              'd': 'X1ASKER',
              'ts': ts,
              'r': 'aaaaaa',
              'code': '200'
            }),
            d)
        .encode();
    rns.noteStationSender(archive, answer('2026-01-01_00:00:00'));
    expect(rns.lxmfDestForCallsign('X3HOLDB'), '');
    const own = 'aabbccddeeff00112233445566778899';
    rns.noteStationSender(own, answer(now()));
    expect(rns.lxmfDestForCallsign('X3HOLDB'), own);
  });

  test('a stated Reticulum identity counts when it came before the key', () {
    final npub = NostrCrypto.encodeNpub(HEX.encode(pub));
    final call = 'X3${NostrCrypto.deriveCallsign(HEX.encode(pub))}';
    const identity = '55a512939b751d80cbfa2017e796afa1';
    final said = xprsSign(
        XprsPacket.of({
          't': 'identity',
          'f': call,
          'ts': now(),
          'idtype': 'reticulum',
          'data': identity
        }),
        d);
    List<String> held() => XprsPeople.instance.reachCall(
        call, XprsIdType.reticulum,
        min: XprsIdEvidence.signed);
    XprsProfiles.instance.offer(call, said);
    expect(held(), isEmpty, reason: 'nothing proves it yet');
    XprsPeople.instance.claim(npub, XprsPeople.callType(call), call,
        evidence: XprsIdEvidence.derived);
    keys[call] = pub;
    XprsProfiles.instance.keyLearned(call);
    expect(held(), [identity]);
  });
}
