/// Signing and verifying an XPRS packet.
///
/// `docs/XPRS.md` section 9.1: `sig:` covers the whole packet with the `sig:`
/// and `via:` fields removed, so position is not significant and a verifier
/// reconstructs the signed text by deletion.
///
/// That is the same canonical form the identifier is derived from (section 5),
/// which is not a coincidence: both have to survive relaying, and relaying only
/// ever touches `via:`.
///
/// The crypto is [XprsCrypto], unchanged. Its 48-byte short-Schnorr signature
/// encodes to exactly 60 base85 characters, which is what the XPRS `base85`
/// value type is (section 4.3) — so this file is a shim over a primitive that
/// already shipped, not a new implementation.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';

import '../../platform/off_thread.dart';
import '../../profile/profile_service.dart';
import 'package:reticulum/reticulum.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart' show xprsParseTs;

/// How a receiver should present the authorship of a packet (section 9.1).
enum XprsSigState {
  /// Signature present, valid, and the signer's key is known.
  verified,

  /// Signature present and invalid. The only state that is evidence of a lie.
  forged,

  /// Signature present but the signer's key is not held, so it cannot be checked.
  unverified,

  /// No signature. Common and legitimate: sensors and small stations do not sign.
  unsigned,
}

/// The canonical text a signature covers: the packet without `sig:` or `via:`.
///
/// Public because a verifier has to reconstruct it, and because disagreeing
/// about it is the kind of bug that only surfaces between two independent
/// implementations — by which time both are deployed.
String xprsSignedText(XprsPacket p) => p.without(kIdExcluded).encode();

/// The digest actually passed to the curve: sha256 of [xprsSignedText].
Uint8List xprsSignedDigest(XprsPacket p) =>
    NostrCrypto.sha256Bytes(Uint8List.fromList(utf8.encode(xprsSignedText(p))));

/// Sign [p] with the private scalar [d], returning the packet with `sig:` set.
///
/// `sig:` is written after the message and before any `via:` (section 4:
/// a packet ends `m:`, `sig:`, `via:`) — [XprsPacket.encode] does that.
XprsPacket xprsSign(XprsPacket p, BigInt d) {
  final later = _composing;
  if (later != null) {
    final q = p.with_('sig', _sigRoom);
    later[q.encode()] = (p, d);
    return q;
  }
  return p.with_('sig', XprsCrypto.b85encode(XprsCrypto.sign(xprsSignedDigest(p), d)));
}

/// Packets [xprsComposeAway] is composing: as written, with [_sigRoom] where the
/// signature goes, and what to sign. Set only within one synchronous call.
Map<String, (XprsPacket, BigInt)>? _composing;

/// As long as every signature is (48 bytes in base 85).
final String _sigRoom = '0' * 60;

/// What [compose] writes and signs with [xprsSign], the signatures made on the
/// crypto worker. The composers fit a packet to its size with the signature in
/// it, sometimes in several tries, so they run as they are, with the room of a
/// signature held free, and only what they return is signed. For what the device
/// says by itself: five of these in the turn it starts in held the thread that
/// draws for 110 ms (TANK2, 2027-01-01).
Future<List<String>> xprsComposeAway(Iterable<String?> Function() compose) async {
  final held = <String, (XprsPacket, BigInt)>{};
  final List<String> wires;
  final before = _composing;
  _composing = held;
  try {
    wires = [for (final w in compose()) ?w];
  } finally {
    _composing = before;
  }
  return [
    for (final w in wires)
      if (held[w] case (final p, final d)) (await xprsSignAway(p, d)).encode() else w
  ];
}

/// [xprsSign] on the crypto worker: a signature is tens of ms of pure Dart on a
/// phone, on the thread that draws. For what the device says by itself and nobody
/// sees being written; what a person sends is signed where it is written, because
/// its place in the conversation is decided there. Signed inline when the worker
/// is not there.
Future<XprsPacket> xprsSignAway(XprsPacket p, BigInt d) async {
  try {
    final sig = await RnsCrypto.xprsSign(
        Uint8List.fromList(HEX.decode(d.toRadixString(16).padLeft(64, '0'))), xprsSignedDigest(p));
    if (sig != null) return p.with_('sig', XprsCrypto.b85encode(sig));
  } catch (_) {}
  return xprsSign(p, d);
}

/// The NOSTR event kind XPRS.md 6.1.3 gives to a packet signature.
const int kXprsNostrKind = 24767;

/// The id of the NOSTR event a 6.1.3 signature is over, rebuilt from the
/// packet: `[0, "<px>", <ts as epoch seconds>, 24767, [], "<digest hex>"]`
/// hashed with sha256. Null when the packet has no usable `ts:`, because this
/// form needs a time and a packet without one cannot use it.
Uint8List? xprsNostrEventId(XprsPacket p, Uint8List pubXonly) {
  final ms = xprsParseTs(p['ts']);
  if (ms == null) return null;
  final event = jsonEncode([
    0,
    HEX.encode(pubXonly),
    ms ~/ 1000,
    kXprsNostrKind,
    <Object>[],
    HEX.encode(xprsSignedDigest(p)),
  ]);
  return NostrCrypto.sha256Bytes(Uint8List.fromList(utf8.encode(event)));
}

/// Sign [p] in the second form (6.1.3) with [d]: what a NOSTR signer produces
/// for it. For tests and tools; a station that holds its key signs with
/// [xprsSign], and a browser extension makes this one itself.
XprsPacket xprsSignNostr(XprsPacket p, BigInt d, {Uint8List? aux}) {
  final id = xprsNostrEventId(p, XprsCrypto.publicKeyXOnly(d));
  if (id == null) return p;
  return p.with_('sig', XprsCrypto.b85encode(XprsCrypto.bip340Sign(id, d, aux: aux)));
}

/// The private scalar XPRS signs with: the active profile's nsec, decoded.
///
/// Null when there is no profile or the nsec does not decode — the caller
/// then transmits unsigned, which the spec permits (section 9.1). ONE
/// implementation of "which key signs XPRS": the courier and the publisher
/// both come here.
BigInt? xprsProfileScalar() {
  final nsec = ProfileService.instance.activeProfile?.nsec ?? '';
  if (nsec.isEmpty) return null;
  try {
    var d = BigInt.zero;
    for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
      d = (d << 8) | BigInt.from(b);
    }
    return d;
  } catch (_) {
    return null;
  }
}

String? _ownNsec;
Uint8List? _ownPub;

/// The active profile's 32-byte x-only public key, or null without one.
///
/// A station never hears its own packets, so the callsign→key map it learns
/// from the air may hold every key but its own. An act it signed itself (a
/// member's acceptance of a group's offer) is checked against this. Derived
/// once per profile: the point multiplication is not free.
Uint8List? xprsProfilePubXonly() {
  final nsec = ProfileService.instance.activeProfile?.nsec ?? '';
  if (nsec.isEmpty) return null;
  if (nsec == _ownNsec) return _ownPub;
  final d = xprsProfileScalar();
  if (d == null) return null;
  _ownNsec = nsec;
  return _ownPub = XprsCrypto.publicKeyXOnly(d);
}

/// Have [xprsProfilePubXonly] worked out on another thread, before the start
/// needs it on the one that draws.
Future<void> xprsPrimeProfilePub() async {
  final nsec = ProfileService.instance.activeProfile?.nsec ?? '';
  if (nsec.isEmpty || nsec == _ownNsec) return;
  final d = xprsProfileScalar();
  if (d == null) return;
  final pub = await offThread(_pubOf, d);
  if (ProfileService.instance.activeProfile?.nsec != nsec) return;
  _ownNsec = nsec;
  _ownPub = pub;
}

Uint8List _pubOf(BigInt d) => XprsCrypto.publicKeyXOnly(d);

/// The key that HOLDS the issued callsign in a packet's `f:`, when a caller's
/// resolver gave another or none. Set by the owner of the people record.
///
/// An issued callsign has no arithmetic tie to any key (XPRS.md 6.4.2), so
/// it is held by lease: one key, for a year after that key was last active
/// under it (XprsPeople.claimCallsign). A packet from an issued callsign is
/// good only under its holder's key; any other key using the callsign is an
/// impostor, however old the date it writes on its packets. A derived
/// callsign is leased too, but its resolver already answers with the
/// holder, so this returns nothing for one.
///
/// The year a holder keeps its callsign counts from the last time the
/// archive heard it, by a weekly pass (XprsArchive.lastHeardByCallsign),
/// not per packet here.
List<Uint8List> Function(String callsign)? xprsAlternateKeys;

/// Check the `sig:` on [p] against [pubXonly], the signer's 32-byte x-only key.
///
/// Pass a null key for a signer whose key is not held: the result is
/// [XprsSigState.unverified] rather than a guess. When the key given does
/// not verify the packet, or none was given, the key that holds the callsign
/// in `f:` is tried ([xprsAlternateKeys], issued callsigns only).
XprsSigState xprsVerify(XprsPacket p, Uint8List? pubXonly) {
  final first = _verifyOne(p, pubXonly);
  if (first == XprsSigState.unsigned) return first;
  if (first == XprsSigState.verified) return first;
  final others = xprsAlternateKeys?.call(p['f'] ?? '');
  if (others == null || others.isEmpty) return first;
  for (final k in others) {
    if (pubXonly != null && _sameBytes(k, pubXonly)) continue;
    if (_verifyOne(p, k) == XprsSigState.verified) return XprsSigState.verified;
  }
  return first;
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The `sig:` on [p] under exactly [pubXonly] and no other key: for a caller
/// whose authority is the KEY (a listed moderator, XPRS.md 10.10.3), where
/// [xprsVerify] falling back to whoever holds the callsign in `f:` would let
/// an unlisted key pass.
XprsSigState xprsVerifyUnder(XprsPacket p, Uint8List pubXonly) =>
    _verifyOne(p, pubXonly);

XprsSigState _verifyOne(XprsPacket p, Uint8List? pubXonly) {
  final s = p['sig'];
  if (s == null) return XprsSigState.unsigned;
  if (pubXonly == null) return XprsSigState.unverified;

  // Two forms, told apart by length (6.1.3): 60 characters, the short Schnorr
  // of 6.1.2, and 80, a BIP-340 signature over a NOSTR event. Any other length
  // is not a signature.
  final sig = XprsCrypto.b85decode(s);
  if (sig == null || (sig.length != 48 && sig.length != 64)) {
    return XprsSigState.forged;
  }

  // One packet is checked by the archive, by the ingest and by the delivery
  // to wapps, and again for every copy that arrives over another bearer or
  // relayed: each check was a curve operation in pure Dart on the UI
  // isolate. The verdict for these exact bytes under this key does not
  // change, so it is worked out once (docs/performance.md 3.2 and 8.12).
  final digest = xprsSignedDigest(p);
  final memo = '${HEX.encode(digest)}|$s|${HEX.encode(pubXonly)}';
  final known = _verdicts.remove(memo);
  if (known != null) {
    _verdicts[memo] = known;
    return known;
  }
  final bool good;
  if (sig.length == 48) {
    good = XprsCrypto.verify(digest, sig, pubXonly);
  } else {
    final id = xprsNostrEventId(p, pubXonly);
    good = id != null && XprsCrypto.bip340Verify(id, sig, pubXonly);
  }
  final state = good ? XprsSigState.verified : XprsSigState.forged;
  if (_verdicts.length >= 512) _verdicts.remove(_verdicts.keys.first);
  _verdicts[memo] = state;
  return state;
}

final Map<String, XprsSigState> _verdicts = {};

/// Whether [xprsVerify] for [p] under [pubXonly] is a lookup now (or needs
/// no curve at all): what decides if a caller that can wait should first
/// [xprsWarmVerdict] on the crypto worker.
bool xprsVerdictKnown(XprsPacket p, Uint8List? pubXonly) {
  final s = p['sig'];
  if (s == null || pubXonly == null || p.has('n')) return true;
  final digest = xprsSignedDigest(p);
  return _verdicts.containsKey('${HEX.encode(digest)}|$s|${HEX.encode(pubXonly)}');
}

/// Work out the verdict for [p] under [pubXonly] on the crypto worker, so a
/// later [xprsVerify] for the same packet is a lookup. For work that can
/// wait a moment and comes in bulk (the archive's periodic write): what must
/// be known now still calls [xprsVerify]. Completes when the verdict is
/// remembered, or at once when there is nothing to do or the worker shed it.
Future<void> xprsWarmVerdict(XprsPacket p, Uint8List? pubXonly) async {
  final s = p['sig'];
  if (s == null || pubXonly == null || p.has('n')) return;
  final sig = XprsCrypto.b85decode(s);
  if (sig == null || (sig.length != 48 && sig.length != 64)) return;
  final digest = xprsSignedDigest(p);
  final memo = '${HEX.encode(digest)}|$s|${HEX.encode(pubXonly)}';
  if (_verdicts.containsKey(memo)) return;
  final Uint8List over;
  if (sig.length == 48) {
    over = digest;
  } else {
    final id = xprsNostrEventId(p, pubXonly);
    if (id == null) return;
    over = id;
  }
  final good = await RnsCrypto.xprsVerify(pubXonly, over, sig);
  if (good == null) return; // shed: checked inline when it is needed
  xprsWarmed++;
  if (_verdicts.length >= 512) _verdicts.remove(_verdicts.keys.first);
  _verdicts[memo] = good ? XprsSigState.verified : XprsSigState.forged;
}

/// Verdicts worked out off the main isolate (for the diagnostic line).
int xprsWarmed = 0;
