/*
 * A closed group's founding and its chain of admins (XPRS.md 10.1, 10.6).
 *
 * A group has no key. A person founds it by signing one `t:identity` for it
 * with their own key:
 *
 *   t:identity f:X5A3F2 ts:<when> k:<founder's npub> nick:<name> hold:<archivers> sig:
 *
 * and the `X5` is derived from that founding: the characters section 3 takes
 * from a public key, taken from SHA-256 of `<k:> <ts:>`. Anyone holding the
 * founding recomputes the callsign and checks the signature against `k:`.
 *
 * Succession is a chain of signed handovers between personal keys:
 *
 *   t:moderate f:<admin> d:<X5> r:<newest link> grant:<next> role:admin
 *   t:moderate f:<next>  d:<X5> r:<that grant>  accept:admin
 *
 * The acceptance ends the previous admin's authority. Of two continuations
 * from one link the oldest wins (10.6.2). Only acts the group's chosen
 * archivers recorded count as the admin's (10.6.1); which acts those are is
 * the caller's to say ([ChainAct.witnessed]).
 *
 * Pure: facts in, the chain out, so it runs in a unit test and two
 * implementations reach the same answer from the same packets.
 */
library;

import 'package:reticulum/reticulum.dart';

import 'xprs_packet.dart';
import 'xprs_vocab.dart' show xprsParseTs;

/// The `X5` a founding with this [npub] and [ts] text names, [length]
/// characters after the prefix (XPRS.md 10.1, section 3's lengths).
String xprsFoundedCall(String npub, String ts, {int length = 4}) {
  final h = NostrCrypto.sha256Hash('${npub.trim()} ${ts.trim()}');
  return 'X5${NostrCrypto.deriveCallsign(h, length: length)}';
}

/// Whether [p] is the founding of the group in its `f:`: an identity whose
/// `k:` and `ts:` derive that callsign. The signature is the caller's to
/// check (against `k:`).
bool xprsIsFounding(XprsPacket p) {
  if (p.type != 'identity') return false;
  final f = (p['f'] ?? '').trim().toUpperCase();
  final k = (p['k'] ?? '').trim();
  final ts = (p['ts'] ?? '').trim();
  if (!f.startsWith('X5') || !k.startsWith('npub1') || ts.isEmpty) return false;
  // A statement (6.3.3) the founder signs in the founding second derives the
  // same callsign, and is still no founding: it names no archivers.
  if (p.has('idtype')) return false;
  final n = f.length - 2;
  if (n < NostrCrypto.kMinCallsignLength || n > NostrCrypto.kMaxCallsignLength) {
    return false;
  }
  try {
    return xprsFoundedCall(k, ts, length: n) == f;
  } catch (_) {
    return false;
  }
}

/// The chosen archivers a group identity names in `hold:`, in order.
List<String> xprsHoldOf(XprsPacket p) => [
      for (final c in (p['hold'] ?? '').split(','))
        if (c.trim().isNotEmpty) c.trim().toUpperCase()
    ];

/// A group's founding, as held.
class XprsFounding {
  const XprsFounding(
      this.group, this.id, this.keyHex, this.tsMs, this.nick, this.hold);

  final String group;

  /// Section 5 identifier: the first link of the chain (10.6).
  final String id;

  /// The founder's key, 64 hex characters: the first admin.
  final String keyHex;
  final int tsMs;
  final String nick;
  final List<String> hold;

  static XprsFounding? of(XprsPacket p, String id) {
    if (!xprsIsFounding(p)) return null;
    final ts = xprsParseTs(p['ts']);
    if (ts == null) return null;
    String hex;
    try {
      hex = NostrCrypto.decodeNpub(p['k']!.trim());
    } catch (_) {
      return null;
    }
    return XprsFounding((p['f'] ?? '').trim().toUpperCase(), id, hex, ts,
        (p['nick'] ?? '').trim(), xprsHoldOf(p));
  }
}

/// What the chain needs to know of one `t:moderate` act.
class ChainAct {
  const ChainAct({
    required this.id,
    required this.signer,
    required this.signerKey,
    required this.tsMs,
    this.grant = const [],
    this.role = '',
    this.accept = '',
    this.ref = '',
    this.witnessed = false,
  });

  final String id;
  final String signer;

  /// The key the act verified under, hex; empty when unknown.
  final String signerKey;
  final int tsMs;
  final List<String> grant;
  final String role;
  final String accept;

  /// `r:`.
  final String ref;

  /// Recorded by one of the group's chosen archivers (10.6.1).
  final bool witnessed;
}

/// One admin of the chain, from [fromMs] on.
class ChainLink {
  const ChainLink(this.id, this.keyHex, this.call, this.fromMs);

  /// The founding's identifier, or the acceptance's.
  final String id;
  final String keyHex;

  /// The admin's callsign; empty for a founder not heard signing yet.
  final String call;
  final int fromMs;
}

/// The chain as the acts held make it.
class XprsChain {
  const XprsChain(this.links, this.pending);

  /// Oldest first; the first is the founder's.
  final List<ChainLink> links;

  /// The newest handover nobody has accepted yet from the last link: the
  /// grant's identifier, who it names and when; null when none.
  final ({String id, String to, int ts})? pending;

  ChainLink get admin => links.last;

  /// The admin at [ms]: the last link that began at or before it.
  ChainLink adminAt(int ms) {
    var at = links.first;
    for (final l in links) {
      if (l.fromMs <= ms) at = l;
    }
    return at;
  }

  static int _order(ChainAct a, ChainAct b) =>
      a.tsMs != b.tsMs ? a.tsMs - b.tsMs : a.id.compareTo(b.id);

  /// Resolve the chain from [founding] through [acts] (10.6, 10.6.2).
  ///
  /// [founderCall]: the founder's callsign when known otherwise (an act it
  /// signed names it too). [upTo]: the chain as it stood at that moment.
  static XprsChain resolve(XprsFounding founding, Iterable<ChainAct> acts,
      {String founderCall = '', int? upTo}) {
    final all = [
      for (final a in acts)
        if (upTo == null || a.tsMs <= upTo) a
    ]..sort(_order);
    var call = founderCall;
    if (call.isEmpty) {
      for (final a in all) {
        if (a.signerKey == founding.keyHex) {
          call = a.signer;
          break;
        }
      }
    }
    final links = <ChainLink>[
      ChainLink(founding.id, founding.keyHex, call, founding.tsMs)
    ];
    final handovers = [
      for (final a in all)
        if (a.witnessed && a.role == 'admin' && a.grant.length == 1) a
    ];
    final accepts = [
      for (final a in all)
        if (a.witnessed && a.accept == 'admin') a
    ];
    final usedGrants = <String>{};
    // Each pass takes one link further. A chain is short, and each step
    // looks at the acts once, so this stays a walk over a few hundred acts.
    for (var guard = 0; guard < 1024; guard++) {
      final at = links.last;
      ChainAct? bestGrant;
      ChainAct? bestAccept;
      for (final g in handovers) {
        if (g.ref != at.id || g.signerKey != at.keyHex) continue;
        if (g.tsMs < at.fromMs || usedGrants.contains(g.id)) continue;
        final to = g.grant.first;
        ChainAct? acc;
        for (final a in accepts) {
          if (a.ref == g.id && a.signer == to && a.tsMs >= g.tsMs) {
            acc = a;
            break;
          }
        }
        if (acc == null) continue;
        // 10.6.2: the oldest continuation stands; the smaller identifier
        // breaks a tie.
        if (bestGrant == null || _order(g, bestGrant) < 0) {
          bestGrant = g;
          bestAccept = acc;
        }
      }
      if (bestGrant == null || bestAccept == null) break;
      usedGrants.add(bestGrant.id);
      links.add(ChainLink(bestAccept.id, bestAccept.signerKey,
          bestAccept.signer, bestAccept.tsMs));
    }
    // The offer still open from the last link: the newest of the admin's
    // handovers from it, which replaces any older one nobody accepted.
    final at = links.last;
    ChainAct? open;
    for (final g in handovers) {
      if (g.ref != at.id || g.signerKey != at.keyHex || g.tsMs < at.fromMs) {
        continue;
      }
      if (open == null || _order(g, open) > 0) open = g;
    }
    return XprsChain(links,
        open == null ? null : (id: open.id, to: open.grant.first, ts: open.tsMs));
  }
}
