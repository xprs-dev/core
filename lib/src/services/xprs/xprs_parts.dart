/*
 * Rejoining a message that arrived in parts (docs/XPRS.md section 6.6).
 *
 * The app has split long messages on the way out for a long time and has never
 * had anything that joins them on the way in, so a multi-part message -- which
 * a sealed body reaches sooner, being ~40% larger than the text it replaces
 * (13.6) -- simply could not be read.
 *
 * Section 6.6, in full, because every clause here is one of its rules:
 *
 *   - Reassembly is keyed on `(f, ts)`. The parts of one message share a
 *     timestamp, so no identifier has to be transmitted to bind them.
 *   - A receiver joins the values in order with exactly one space between them.
 *   - Incomplete sets are held for 10 minutes and then discarded. **A partial
 *     message is never displayed.**
 *   - Parts may arrive in any order. A repeated part number is ignored.
 *   - A set is limited to 9 parts.
 *   - The identifier is that of the packet the parts reassemble into: every
 *     field from the first part, the body replaced by the joined text, and `n:`
 *     removed.
 *
 * Sealed parts are each sealed separately (section 9.2 per packet), so this
 * table joins PLAINTEXT: the caller opens each part's `x:` as it arrives and
 * offers what it read. A part that cannot be opened is not a part that arrived,
 * because a hole in the middle of a message must not close silently.
 */
import 'xprs_body.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

/// The key section 6.6 reassembles on: the sender and the timestamp every part
/// of one message shares. Both stay in clear on a sealed packet (12.7), so a
/// station that cannot open a body can still tell which parts belong together
/// -- which is what lets a custodian park a split message as one set
/// (MeshStore.setk).
String? xprsSetKey(XprsPacket p) {
  final from = (p['f'] ?? '').trim().toUpperCase();
  final ts = (p['ts'] ?? '').trim();
  if (from.isEmpty || ts.isEmpty) return null;
  // Another network's author can say two things in one second, dated by that
  // network, not by a station that waits (Telegram's do): its own id of the
  // message (9.11.5) tells their parts apart.
  final z = p['zmid'] ?? '';
  return z.isEmpty ? '$from|$ts' : '$from|$ts|$z';
}

/// A message rebuilt from its parts.
class XprsReassembled {
  const XprsReassembled(this.packet, this.text, this.privacy,
      {this.sig, this.partIds = const []});

  /// The packet the parts reassemble into: the first part's fields with `n:`
  /// removed and the body replaced by the joined text. Its section 5 identifier
  /// is the message's identifier, and a reply names that, never a part's.
  final XprsPacket packet;
  final String text;

  /// The form the parts arrived in. A set never mixes forms — see
  /// [XprsPartTable.offer].
  final XprsPrivacy privacy;

  /// The `sig:` a part carried, if any. Section 9.1.1 signs a split PLAIN
  /// message once, on the last part, over the packet the parts reassemble
  /// into — so the packet it verifies against is [packet] with this value
  /// re-attached, and only the caller (who knows the sender's key) can hold
  /// it against anything. Null when no part carried one.
  final String? sig;

  /// The section 5 identifier of every part this set was built from.
  ///
  /// The caller records them all as delivered. Remembering only the part that
  /// happened to complete the set left its siblings unknown, so every replay
  /// re-opened a set that could never close, and the table churned at its cap
  /// for as long as an archiver kept replaying (`42 set(s) incomplete`, still
  /// climbing, on a phone in the field 2026-09-16).
  final List<String> partIds;
}

class _Set {
  _Set(this.total, this.first, this.privacy, this.at);
  final int total;
  final XprsPacket first;
  final XprsPrivacy privacy;
  final DateTime at;
  final Map<int, String> parts = {};

  /// The identifier of each part accepted, in arrival order.
  final List<String> ids = [];

  /// The signature seen on whichever part carried one (9.1.1: the last).
  String? sig;
}

/// Buffers the parts of incoming split messages until each set is complete.
class XprsPartTable {
  /// Section 6.6: "Incomplete sets are held for 10 minutes and then discarded."
  static const Duration hold = Duration(minutes: 10);

  /// A bound on how many part-sets may be in flight at once. Section 6.6 gives
  /// a set a 10-minute life and no limit on how many sets exist, so a stranger
  /// airing first-parts that never complete would otherwise grow this table for
  /// ten minutes at whatever rate they can transmit. The oldest set is dropped
  /// first, which is also the one closest to expiring anyway.
  static const int maxSets = 64;

  /// Section 6.6: "A set is limited to 9 parts".
  static const int maxParts = 9;

  final Map<String, _Set> _sets = {};

  int get pending => _sets.length;

  /// Offer one part. Returns the finished message when [p] completed its set,
  /// null while the set is still short — which is also what a partial message
  /// must look like to everything above, since it is never displayed.
  ///
  /// [clear] is the part's text, already opened by the caller when the body was
  /// sealed. Pass null for a sealed part that could not be opened: the set then
  /// cannot complete, which is correct — half a message with a hole in it is
  /// not the message.
  XprsReassembled? offer(XprsPacket p, {String? clear, DateTime? now}) {
    final at = now ?? DateTime.now();
    sweep(at);
    final n = p['n'];
    if (n == null) return null;
    final slash = n.indexOf('/');
    if (slash < 0) return null;
    final i = int.tryParse(n.substring(0, slash));
    final total = int.tryParse(n.substring(slash + 1));
    // Section 4.3: a `ratio` is two digits 1 to 9. Section 6.6: "A set is
    // limited to 9 parts". Anything else is a malformed value and is skipped.
    if (i == null || total == null) return null;
    if (i < 1 || total < 1 || total > maxParts || i > total) return null;
    if (clear == null) return null;

    // Keyed on (f, ts) exactly as 6.6 says. Without `ts:` there is nothing to
    // bind parts with and two messages from one station would merge. One
    // derivation, shared with the custodian that parks a set (xprsSetKey).
    final key = xprsSetKey(p);
    if (key == null) return null;
    final privacy = p.has('x') ? XprsPrivacy.sealed : XprsPrivacy.plain;

    var set = _sets[key];
    if (set != null && (set.total != total || set.privacy != privacy)) {
      // The same (f, ts) arriving with a different part count, or switching
      // between sealed and plain mid-set, is not the message we were building.
      // Start again from what just arrived rather than joining two.
      set = null;
    }
    if (set == null) {
      if (_sets.length >= maxSets) {
        final oldest = _sets.entries
            .reduce((a, b) => a.value.at.isBefore(b.value.at) ? a : b)
            .key;
        _sets.remove(oldest);
        evicted++;
      }
      set = _Set(total, p, privacy, at);
      _sets[key] = set;
    }
    // "A repeated part number is ignored" — the first copy heard wins.
    final had = set.parts.containsKey(i);
    set.parts.putIfAbsent(i, () => clear);
    if (!had) set.ids.add(xprsIdentifier(p));
    // Keep the joined-packet signature for the caller (9.1.1).
    final psig = p['sig'];
    if (psig != null && psig.isNotEmpty) set.sig = psig;
    // Keep the lowest-numbered part as the envelope donor: 6.6 builds the
    // reassembled packet from "every field from the first part", and parts
    // arrive in any order.
    if (i == 1) _sets[key] = set = _adopt(set, p, at);
    if (set.parts.length < total) return null;

    _sets.remove(key);
    final joined = [
      for (var k = 1; k <= total; k++) set.parts[k]!,
    ].join(' ');
    final head = set.first.without({'n', 'sig', 'x', 'm'});
    return XprsReassembled(head.with_('m', joined), joined, set.privacy,
        sig: set.sig, partIds: List.unmodifiable(set.ids));
  }

  _Set _adopt(_Set old, XprsPacket first, DateTime at) {
    final s = _Set(old.total, first, old.privacy, old.at);
    s.parts.addAll(old.parts);
    s.ids.addAll(old.ids);
    s.sig = old.sig;
    return s;
  }

  /// Sets dropped because the table was full, and sets that timed out. A set
  /// that vanishes without a trace is a message nobody can explain the loss of.
  int evicted = 0;
  int expired = 0;

  /// Discard sets older than [hold]. Cheap and called on every offer, so no
  /// timer of its own (docs/performance.md section 8.3).
  void sweep([DateTime? now]) {
    if (_sets.isEmpty) return;
    final at = now ?? DateTime.now();
    final before = _sets.length;
    _sets.removeWhere((_, s) => at.difference(s.at) >= hold);
    expired += before - _sets.length;
  }

  void clear() => _sets.clear();
}

/// The parts (7.6) of [whole], a packet somebody else composed that outgrew
/// one packet when its parts were joined: what a station that keeps or
/// carries it sends on a lane of single packets. Empty when it cannot be cut
/// at its spaces into nine.
///
/// Every part carries the whole head, as the splitter of a message's author
/// writes it (joiners before 2026-12-23 took the fields of whichever part
/// came first when part 1 came last). A signed one keeps room for the
/// signature in each part too, so it is cut exactly where its author cut it,
/// and a part heard from the author and one from here are the same part; the
/// signature goes on the last. An unsigned one (another network's words,
/// 9.11.5) keeps room for its gateway, which it is judged by. The rest of
/// `via:` is left out of the sums, or each relay would cut it differently.
List<String> xprsPartsOf(XprsPacket whole) {
  final body = whole['m'] ?? '';
  if (body.isEmpty || whole.has('n')) return const [];
  final sig = whole['sig'];
  if (sig != null && sig.length > 60) return const [];
  final via = whole['via'] ?? '';
  final gateway = via.split(',').first;
  final head = whole.without(const {'m', 'sig', 'via'});
  var probe = head.with_('m', '').with_('n', '9/9');
  if (sig != null) {
    probe = probe.with_('sig', 'x' * 60);
  } else if (gateway.isNotEmpty) {
    probe = probe.with_('via', gateway);
  }
  final chunks =
      xprsChunkAtSpaces(body, XprsPacket.maxBytes - probe.byteLength);
  if (chunks.length < 2 || chunks.length > XprsPartTable.maxParts) {
    return const [];
  }
  // A word cut in two would not join into the same packet.
  if (chunks.join(' ') != body) return const [];
  final out = <String>[];
  for (var i = 0; i < chunks.length; i++) {
    var part =
        head.with_('m', chunks[i]).with_('n', '${i + 1}/${chunks.length}');
    if (sig != null && i == chunks.length - 1) part = part.with_('sig', sig);
    if (via.isNotEmpty) {
      final all = part.with_('via', via);
      final near = part.with_('via', gateway);
      // A signed part full to the brim goes without: it is its author's.
      part = all.fits ? all : (near.fits ? near : part);
    }
    out.add(part.encode());
  }
  return out;
}
