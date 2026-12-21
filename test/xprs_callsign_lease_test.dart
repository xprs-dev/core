// XPRS.md 6.4.2: a callsign is held by lease, issued or derived. One key
// holds it for a year after that key was last heard under it; any other key
// signing under it meanwhile is an impostor; after a year of silence it is
// free. One X1 (X2, X3, X4, X6) per key: a new one replaces the old. hub1
// (the primary directory) outranks what anybody else heard. Every time is
// when an archive heard, never the date a packet carries, and the hearing is
// moved forward by a weekly pass over the archive, not per packet.
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _a = BigInt.parse(
    '3f2a9c1d7e5b4a6c8d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e',
    radix: 16);
final _b = BigInt.parse(
    '1f2a9c1d7e5b4a6c8d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e',
    radix: 16);

Uint8List _pub(BigInt d) => XprsCrypto.publicKeyXOnly(d);
String _npub(BigInt d) => NostrCrypto.encodeNpub(HEX.encode(_pub(d)));

/// The X1 callsign of [chars] characters that key [d] derives.
String _x1(BigInt d, int chars) =>
    'X1${NostrCrypto.deriveCallsign(HEX.encode(_pub(d)), length: chars)}';

XprsPacket _msg(String from, BigInt key, String text,
        {String ts = '2026-11-22_10:00:00'}) =>
    xprsSign(XprsPacket.parse('t:message f:$from ts:$ts m:$text')!, key);

/// Two different keys whose two-character X1 callsigns are the same: about
/// one pair in a thousand shares one, so forty keys find one.
(BigInt, BigInt, String) _collidingPair() {
  final seen = <String, BigInt>{};
  for (var i = 1; i < 400; i++) {
    final d = BigInt.from(i * 7919 + 3) << 120;
    final c = _x1(d, 2);
    final was = seen[c];
    if (was != null) return (was, d, c);
    seen[c] = d;
  }
  throw StateError('no collision in 400 keys');
}

const _day = 24 * 60 * 60 * 1000;

void main() {
  final people = XprsPeople.instance;
  var now = 1795300000000;

  setUp(() {
    people.debugReset();
    now = 1795300000000;
    people.nowMs = () => now;
    // The hook as RnsService wires it.
    xprsAlternateKeys = (call) {
      final npub = people.leaseHolder(call);
      return npub == null
          ? const []
          : [Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(npub)))];
    };
  });
  tearDown(() {
    xprsAlternateKeys = null;
    people.close();
    people.debugReset();
  });

  test('the first key heard claiming a callsign holds it; a second is refused',
      () {
    expect(people.claimCallsign(_npub(_a), 'CT1ABC'), XprsClaim.taken);
    expect(people.claimCallsign(_npub(_a), 'ct1abc-9'), XprsClaim.held,
        reason: 'a device suffix is the same callsign (3.1)');
    now += 30 * _day;
    expect(people.claimCallsign(_npub(_b), 'CT1ABC'), XprsClaim.refused);
    expect(people.leaseHolder('CT1ABC'), _npub(_a));
    expect(people.leasesRefused, 1);
  });

  test('a packet verifies under the holder\'s key and under no other', () {
    people.claimCallsign(_npub(_a), 'CT1ABC');
    people.claimCallsign(_npub(_b), 'CT1ABC'); // refused
    expect(xprsVerify(_msg('CT1ABC', _a, 'the holder'), null),
        XprsSigState.verified,
        reason: 'no key from the caller: the holder\'s is used');
    expect(xprsVerify(_msg('CT1ABC', _b, 'an impostor'), _pub(_a)),
        XprsSigState.forged);
    expect(xprsVerify(_msg('CT1ABC', _b, 'an impostor'), null),
        XprsSigState.unverified);
  });

  test('an unsigned packet is never refused: signing is optional (6.1)', () {
    people.claimCallsign(_npub(_a), 'CT1ABC');
    final p = XprsPacket.parse('t:message f:CT1ABC ts:2026-11-22_10:00:00 '
        'm:typed_by_hand')!;
    expect(xprsVerify(p, _pub(_a)), XprsSigState.unsigned);
  });

  test('a date written in a packet buys nothing: only hearing counts', () {
    people.claimCallsign(_npub(_a), 'CT1ABC');
    final since = people.leaseOf('CT1ABC')!.sinceMs;
    expect(since, now);
    now += _day;
    final old =
        _msg('CT1ABC', _b, 'I was here first', ts: '2024-01-01_00:00:00');
    expect(people.claimCallsign(_npub(_b), 'CT1ABC'), XprsClaim.refused);
    expect(xprsVerify(old, _pub(_a)), XprsSigState.forged);
    expect(people.leaseHolder('CT1ABC'), _npub(_a));
    expect(people.leaseOf('CT1ABC')!.sinceMs, since,
        reason: 'the holder\'s seniority is when this station heard it');
  });

  test('a year after the holder was last heard the callsign is free', () {
    people.claimCallsign(_npub(_a), 'CT1ABC');
    // The weekly pass reads the archive: heard two months later.
    now += 60 * _day;
    expect(people.heardAt({'CT1ABC': now}), 1);
    expect(people.leaseOf('CT1ABC')!.lastMs, now);
    now += 364 * _day;
    expect(people.leaseHolder('CT1ABC'), _npub(_a));
    expect(people.claimCallsign(_npub(_b), 'CT1ABC'), XprsClaim.refused);
    now += 2 * _day;
    expect(people.leaseHolder('CT1ABC'), isNull);
    expect(people.claimCallsign(_npub(_b), 'CT1ABC'), XprsClaim.taken);
    expect(people.leaseHolder('CT1ABC'), _npub(_b));
    expect(people.leaseOf('CT1ABC')!.sinceMs, now);
    expect(people.claimCallsign(_npub(_a), 'CT1ABC'), XprsClaim.refused,
        reason: 'the old holder is the impostor now');
    expect(people.leasesExpired, 1);
  });

  test('the weekly pass only moves a hearing forward, and never past now',
      () {
    people.claimCallsign(_npub(_a), 'CT1ABC');
    final last = people.leaseOf('CT1ABC')!.lastMs;
    expect(people.heardAt({'CT1ABC': last - 10 * _day, 'G0NONE': now}), 0,
        reason: 'older than the lease knows, and a callsign nobody holds');
    expect(people.leaseOf('CT1ABC')!.lastMs, last);
    now += _day;
    people.heardAt({'CT1ABC': now + 300 * _day});
    expect(people.leaseOf('CT1ABC')!.lastMs, now,
        reason: 'a clock ahead in the archive buys nothing');
  });

  group('derived callsigns', () {
    test('a derived callsign is leased to the key it derives from', () {
      final c = _x1(_a, 4);
      expect(people.claimCallsign(_npub(_a), c), XprsClaim.taken);
      expect(people.leaseHolder(c), _npub(_a));
    });

    test('a key that does not derive the callsign cannot claim it', () {
      final c = _x1(_a, 4);
      expect(NostrCrypto.callsignMatchesKey(c, HEX.encode(_pub(_b))), isFalse);
      expect(people.claimCallsign(_npub(_b), c), XprsClaim.refused);
      expect(people.leaseHolder(c), isNull);
    });

    test('two keys deriving the same short callsign: the first holds it',
        () {
      final (first, second, c) = _collidingPair();
      expect(first == second, isFalse);
      expect(NostrCrypto.callsignMatchesKey(c, HEX.encode(_pub(second))),
          isTrue,
          reason: 'arithmetic alone cannot tell them apart');
      expect(people.claimCallsign(_npub(first), c), XprsClaim.taken);
      expect(people.claimCallsign(_npub(second), c), XprsClaim.refused);
      expect(xprsVerify(_msg(c, second, 'me too'), null),
          XprsSigState.unverified,
          reason: 'never verified as the holder');
      expect(xprsVerify(_msg(c, first, 'mine'), null), XprsSigState.verified);
    });

    test('one X1 per key: a new one replaces the old', () {
      final short = _x1(_a, 3), long = _x1(_a, 5);
      expect(people.claimCallsign(_npub(_a), short), XprsClaim.taken);
      expect(people.claimCallsign(_npub(_a), long), XprsClaim.taken);
      expect(people.leaseHolder(short), isNull,
          reason: 'several X1 callsigns are several accounts');
      expect(people.heldOfKind(_npub(_a), 'X1'), long);
      expect(people.leasesMoved, 1);
    });

    test('the key refused moves to a longer label of itself (step 8)', () {
      final (first, second, c) = _collidingPair();
      expect(people.longerLabel(c, _npub(second)), isNull,
          reason: 'nothing contested yet');
      expect(people.claimCallsign(_npub(first), c), XprsClaim.taken);
      expect(people.longerLabel(c, _npub(first)), isNull,
          reason: 'the holder needs no way out');
      final out = people.longerLabel(c, _npub(second))!;
      expect(out, _x1(second, 3));
      expect(out.startsWith(c), isTrue, reason: 'the same key, grown');
      expect(people.claimCallsign(_npub(second), out), XprsClaim.taken);
      expect(people.heldOfKind(_npub(second), 'X1'), out,
          reason: 'still one X1 for the key');
      expect(xprsVerify(_msg(out, second, 'here now'), null),
          XprsSigState.verified);
      expect(people.leaseHolder(c), _npub(first), reason: 'untouched');
    });

    test('no way out when every longer label is held too', () {
      final (first, second, c) = _collidingPair();
      people.claimCallsign(_npub(first), c);
      // Somebody holds every longer label of the second key: a lease can
      // only be planted by a key that derives it, so hub1 testifies.
      for (var n = 3; n <= NostrCrypto.kMaxCallsignLength; n++) {
        people.witnessPrimary(_x1(second, n), _npub(_b),
            sinceMs: now - _day, lastMs: now);
      }
      expect(people.longerLabel(c, _npub(second)), isNull);
      expect(people.longerLabel('CT1ABC', _npub(second)), isNull,
          reason: 'an issued callsign has no longer label');
    });

    test('an X1 and issued callsigns ride on one key together', () {
      final x1 = _x1(_a, 4);
      expect(people.claimCallsign(_npub(_a), x1), XprsClaim.taken);
      expect(people.claimCallsign(_npub(_a), 'CT1ABC'), XprsClaim.taken);
      expect(people.claimCallsign(_npub(_a), 'G0ABC'), XprsClaim.taken);
      expect(people.leaseHolder(x1), _npub(_a));
      expect(people.leaseHolder('CT1ABC'), _npub(_a));
      expect(people.leaseHolder('G0ABC'), _npub(_a));
    });

    test('an X5 group is nobody\'s: not leased', () {
      expect(people.claimCallsign(_npub(_a), 'X5CLUB'), XprsClaim.derived);
      expect(people.leaseHolder('X5CLUB'), isNull);
    });
  });

  group('hub1 is the primary', () {
    test('what hub1 says outranks what this station heard', () {
      final (first, second, c) = _collidingPair();
      // This station heard the second key first.
      people.claimCallsign(_npub(second), c);
      expect(people.leaseHolder(c), _npub(second));
      // hub1 has the first one, heard long before.
      people.witnessPrimary(c, _npub(first),
          sinceMs: now - 200 * _day, lastMs: now - _day);
      expect(people.leaseHolder(c), _npub(first));
      expect(people.claimCallsign(_npub(second), c), XprsClaim.refused);
      expect(people.heldByAnother(c, _npub(second)), isTrue,
          reason: 'the Profile screen says so to its owner');
      expect(people.heldByAnother(c, _npub(first)), isFalse);
    });

    test('hub1 itself goes by what it heard', () {
      people.selfIsPrimary = true;
      people.claimCallsign(_npub(_a), 'CT1ABC');
      people.witnessPrimary('CT1ABC', _npub(_b),
          sinceMs: now - 200 * _day, lastMs: now - _day);
      expect(people.leaseHolder('CT1ABC'), _npub(_a));
    });

    test('a lapsed record from hub1 frees nothing it does not hold', () {
      people.witnessPrimary('CT1ABC', _npub(_b),
          sinceMs: now - 900 * _day, lastMs: now - 400 * _day);
      expect(people.leaseHolder('CT1ABC'), isNull);
      expect(people.claimCallsign(_npub(_a), 'CT1ABC'), XprsClaim.taken);
    });

    test('what hub1 said is kept across a restart', () {
      final tmp = Directory.systemTemp.createTempSync('xprsprimary');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final path = '${tmp.path}/people.zx';
      people.init(path);
      people.witnessPrimary('CT1ABC', _npub(_b),
          sinceMs: now - 100 * _day, lastMs: now - _day);
      people.flush();
      people.close();
      people.debugReset();
      people.nowMs = () => now;
      people.init(path);
      expect(people.primaryHolder('CT1ABC'), _npub(_b));
      expect(people.claimCallsign(_npub(_a), 'CT1ABC'), XprsClaim.refused);
    });
  });

  test('the lease is kept in people.zx and read back after a restart', () {
    final tmp = Directory.systemTemp.createTempSync('xprslease');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final path = '${tmp.path}/people.zx';
    people.init(path);
    people.claimCallsign(_npub(_a), 'CT1ABC');
    final since = now;
    people.flush();
    people.close();
    people.debugReset();
    people.nowMs = () => now;
    now += 5 * _day;
    people.init(path);
    expect(people.leaseHolder('CT1ABC'), _npub(_a));
    expect(people.leaseOf('CT1ABC')!.sinceMs, since);
    expect(people.claimCallsign(_npub(_b), 'CT1ABC'), XprsClaim.refused,
        reason: 'a restart does not free a callsign');
  });

  test('the first start seeds leases from the keys this record already tied',
      () {
    final early = _x1(_a, 4);
    people.claim(_npub(_a), XprsIdType.callsign, early,
        evidence: XprsIdEvidence.derived);
    // An observed callsign is not proof of anything.
    people.note(_npub(_b), XprsIdType.callsign, _x1(_b, 4),
        evidence: XprsIdEvidence.observed);
    expect(people.seedFromIdentities(), 1);
    expect(people.leaseHolder(early), _npub(_a));
    expect(people.leaseHolder(_x1(_b, 4)), isNull);
    expect(people.seedFromIdentities(), 0, reason: 'nothing leased moves');
  });

  group('agreement between stations', agreementTests);
}

// ── Agreement between stations ──────────────────────────────────────────────
// A station that has heard nothing learns who holds a callsign from the
// archives that were there (their keys file). One of them may lie.
void agreementTests() {
  final people = XprsPeople.instance;
  var now = 1795300000000;
  const day = 24 * 60 * 60 * 1000;
  String npub(BigInt d) =>
      NostrCrypto.encodeNpub(HEX.encode(XprsCrypto.publicKeyXOnly(d)));
  final real = npub(BigInt.from(11) << 200),
      fake = npub(BigInt.from(13) << 200);

  setUp(() {
    people.debugReset();
    now = 1795300000000;
    people.nowMs = () => now;
  });
  tearDown(people.debugReset);

  void says(String archiver, String who, {int since = 300, int last = 1}) =>
      people.witness(archiver, 'CT1ABC', who,
          sinceMs: now - since * day, lastMs: now - last * day);

  test('a fresh station takes the holder its archives agree on', () {
    expect(people.leaseHolder('CT1ABC'), isNull);
    says('X3ARC1', real);
    says('X3ARC2', real);
    expect(people.leaseHolder('CT1ABC'), real);
    expect(people.claimCallsign(fake, 'CT1ABC'), XprsClaim.refused);
    expect(people.claimCallsign(real, 'CT1ABC'), XprsClaim.taken);
  });

  test('one lying archive among three does not decide', () {
    says('X3ARC1', real, since: 300);
    says('X3ARC2', real, since: 280);
    says('X3LIAR', fake, since: 3000);
    final a = people.agreedHolder('CT1ABC')!;
    expect(a.holder, real);
    expect(people.leaseHolder('CT1ABC'), real);
    expect(a.sinceMs, now - 280 * day);
  });

  test('archives split evenly: no agreement, and the station decides by '
      'what it hears itself', () {
    says('X3ARC1', real);
    says('X3LIAR', fake);
    expect(people.agreedHolder('CT1ABC'), isNull);
    expect(people.leaseHolder('CT1ABC'), isNull);
    expect(people.claimCallsign(real, 'CT1ABC'), XprsClaim.taken);
  });

  test('what this station heard first is not talked out of it', () {
    now -= 100 * day;
    people.claimCallsign(real, 'CT1ABC');
    now += 100 * day;
    people.heardAt({'CT1ABC': now});
    says('X3ARC1', fake, since: 10);
    says('X3ARC2', fake, since: 10);
    expect(people.leaseHolder('CT1ABC'), real);
    says('X3ARC1', fake, since: 400);
    says('X3ARC2', fake, since: 400);
    expect(people.leaseHolder('CT1ABC'), fake);
  });

  test('testimony that cannot be true is not testimony', () {
    people.witness('X3LIAR', 'CT1ABC', fake,
        sinceMs: now + 30 * day, lastMs: now + 40 * day); // the future
    people.witness('X3LIAR', 'CT1ABC', fake,
        sinceMs: now - day, lastMs: now - 30 * day); // ends before it began
    people.witness('X3LIAR', 'X5CLUB', fake,
        sinceMs: now - 30 * day, lastMs: now - day); // a group: not leased
    expect(people.witnessed, 0);
    expect(people.agreedHolder('CT1ABC'), isNull);
  });

  test('testimony older than a year says the callsign is free', () {
    says('X3ARC1', real, since: 900, last: 400);
    says('X3ARC2', real, since: 900, last: 380);
    expect(people.agreedHolder('CT1ABC'), isNull);
    expect(people.claimCallsign(fake, 'CT1ABC'), XprsClaim.taken);
  });

  test('what archives said is kept across a restart', () {
    final tmp = Directory.systemTemp.createTempSync('xprswitness');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final path = '${tmp.path}/people.zx';
    people.init(path);
    says('X3ARC1', real);
    says('X3ARC2', real);
    says('X3LIAR', fake, since: 3000);
    says('X3ARC1', real);
    people.flush();
    people.close();
    people.debugReset();
    people.nowMs = () => now;
    people.init(path);
    expect(people.agreedHolder('CT1ABC')?.holder, real,
        reason: 'the gap after a restart is the one an impostor needs');
    expect(people.claimCallsign(fake, 'CT1ABC'), XprsClaim.refused);
    expect(people.agreedHolder('CT1ABC')!.sinceMs, now - 300 * day);
    people.close();
  });

  test('a station publishes only what it heard itself', () {
    people.claimCallsign(real, 'CT1ABC');
    says('X3ARC1', fake);
    people.witness('X3ARC1', 'G0XYZ', fake,
        sinceMs: now - 30 * day, lastMs: now - day);
    final own = people.ownLeases();
    expect(own.map((l) => l.callsign), ['CT1ABC']);
    expect(own.single.holder, real);
  });
}
