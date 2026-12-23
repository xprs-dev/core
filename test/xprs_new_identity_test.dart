/// A new identity never takes a callsign somebody holds, or one just given to
/// somebody else, and is entered in the directory only when it is claimed.
library;

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_new_identity.dart';
import 'package:xprs_core/src/services/xprs/xprs_callsign_free.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:hex/hex.dart';
import 'dart:typed_data';

void main() {
  const free = XprsCallsignVerdict.free, taken = XprsCallsignVerdict.taken;

  test('drawn again while the callsign is taken', () async {
    final asked = <String>[];
    final m = XprsNewIdentity(check: (c, _) async {
      asked.add(c);
      return asked.length < 3 ? taken : free;
    });
    final k = await m.make();
    expect(asked, hasLength(3));
    expect(asked.toSet(), hasLength(3), reason: 'a new key each time');
    expect(k.callsign, asked.last);
    expect(k.verdict, free);
    expect(k.callsign, startsWith('X1'));
    expect(NostrKeyGenerator.derivePublicKey(k.nsec), k.npub);
  });

  test('always taken: it says so after six, and never loops', () async {
    var n = 0;
    final k = await XprsNewIdentity(check: (_, __) async {
      n++;
      return taken;
    }).make();
    expect(n, XprsNewIdentity.draws);
    expect(k.verdict, taken);
  });

  test('a preview that is free is kept; the directory out of reach is said',
      () async {
    final mine = XprsIdentityKeys.draw();
    expect((await XprsNewIdentity(check: (_, __) async => free)
            .make(first: mine))
        .nsec, mine.nsec);
    final k = await XprsNewIdentity(
            check: (_, __) async => XprsCallsignVerdict.unknown)
        .make(first: mine);
    expect(k.nsec, mine.nsec);
    expect(k.verdict, XprsCallsignVerdict.unknown);
  });

  test('two at once never get the same callsign, until one is given up',
      () async {
    final a = XprsIdentityKeys.draw(), other = XprsIdentityKeys.draw();
    // Another key that derives the same callsign, one in a million.
    final twin = XprsIdentityKeys(
        callsign: a.callsign, npub: other.npub, nsec: other.nsec);
    final next = XprsIdentityKeys.draw();
    var now = 0;
    final draws = [twin, next];
    final m = XprsNewIdentity(
        check: (_, __) async => free,
        draw: () => draws.removeAt(0),
        nowMs: () => now);
    expect((await m.make(first: a)).callsign, a.callsign);
    expect((await m.make()).callsign, next.callsign);
    draws.add(twin);
    now += XprsNewIdentity.reserveFor.inMilliseconds;
    expect((await m.make()).callsign, a.callsign, reason: 'never claimed');
  });

  test('claimed: its signed identity, and never the key', () async {
    final said = <String>[];
    final m = XprsNewIdentity(
        check: (_, __) async => free, enter: (w) async => said.add(w));
    final k = await m.make();
    expect(said, isEmpty);
    await m.claim(k);
    final p = XprsPacket.parse(said.single)!;
    expect(p.type, 'identity');
    expect(p['f'], k.callsign);
    expect(p['k'], k.npub);
    expect(
        xprsVerify(p,
            Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(k.npub)))),
        XprsSigState.verified);
    expect(said.single, isNot(contains(k.nsec)));
  });
}
