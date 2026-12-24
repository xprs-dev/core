/*
 * xprs_gateway_dedup — one message of another network, however many gateways
 * translated it.
 *
 * XPRS.md 9.11.5: a gateway dates what it translates to the minute and carries
 * the other network's own identifier of the message in a private key (`zmid:`),
 * so two gateways that hear one Meshtastic transmission compose the same
 * packet and the same section 5 identifier. Except across a minute boundary:
 * one gateway hears the frame at 12:03:59.8, another at 12:04:00.1 after a
 * relay, and the two packets differ in `ts:` and so in their identifier. The
 * section 5 dedup keeps both, and a person reads the same words twice.
 *
 * `zmid:` is the second line behind the identifier. The same `zmid:` under a
 * DIFFERENT identifier is the same message translated twice; the same one
 * under the same identifier is an ordinary repeat, which the identifier dedup
 * already handles and this does not count.
 *
 * Checked at the one receive door (PacketGateway), where a split
 * translation (6.6) still arrives as its parts. Every part carries the
 * message's `zmid:` and has an identifier of its own, so the key is `zmid:`
 * and the part number together: part 2 of one translation is not a repeat of
 * its part 1, and part 2 from two gateways is the same part twice.
 *
 * Pure and bounded: a map lookup per packet that carries the key, nothing for
 * one that does not, 256 entries and ten minutes at most.
 *
 * One translation is not like the others: the one this device made itself,
 * reading the person's own account of that network (`local`). A group that
 * an XPRS group states reaches such a device twice, from the account and
 * from the group's gateway, and the two can differ (the gateway adds a
 * link's card; a reply names what it answers only where that is held). The
 * gateway's is the copy every other member holds, the one their replies
 * and likes name, so it WINS in either order: it is let through after ours
 * and takes its place (`replacesOf`, said on the row as `replaces`), and
 * ours is dropped after it. 2,048 messages remembered, whatever their age:
 * an archive replays a gateway's copy days later.
 */
import 'dart:collection';

import 'xprs_id.dart';
import 'xprs_packet.dart';

class XprsGatewayDedup {
  XprsGatewayDedup({this.cap = 256, this.windowMs = 10 * 60 * 1000});

  /// The one table the wapp door and the courier share, so a translation that
  /// reached one of them is known to the other.
  static final XprsGatewayDedup instance = XprsGatewayDedup();

  final int cap;
  final int windowMs;

  final LinkedHashMap<String, ({String id, int ms})> _seen = LinkedHashMap();

  /// `zmid:` to the identifier of the translation this device made itself.
  final LinkedHashMap<String, String> _local = LinkedHashMap();

  /// `zmid:` of every message a gateway carried here, whole or in parts.
  final LinkedHashSet<String> _carried = LinkedHashSet();

  static const int _remembered = 2048;

  /// This device translated [zmid] itself, as [id] (its own account's copy,
  /// also one said again from what the device keeps).
  void noteLocal(String zmid, String id) {
    if (zmid.isEmpty || id.isEmpty) return;
    _local.remove(zmid);
    _local[zmid] = id;
    while (_local.length > _remembered) {
      _local.remove(_local.keys.first);
    }
  }

  /// The identifier of this device's own translation that [p], a gateway's
  /// copy of the same message, takes the place of; null when there is none
  /// or the two are one packet.
  String? replacesOf(XprsPacket p) {
    final zmid = (p['zmid'] ?? '').trim();
    if (zmid.isEmpty) return null;
    final mine = _local[zmid];
    return mine == null || mine == xprsIdentifier(p) ? null : mine;
  }

  /// Second translations dropped.
  int duplicates = 0;

  /// True when [p] is a message of another network that was already handed
  /// on under a different identifier. Remembers [p] otherwise.
  ///
  /// [local]: this device's own translation (see the head of this file).
  bool duplicate(XprsPacket p, {int? nowMs, bool local = false}) {
    final zmid = (p['zmid'] ?? '').trim();
    if (zmid.isEmpty) return false;
    final part = (p['n'] ?? '').trim();
    final z = part.isEmpty ? zmid : '$zmid/$part';
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final id = xprsIdentifier(p);
    if (local) {
      // A gateway's copy is here already: ours adds nothing.
      if (_carried.contains(zmid)) {
        if (_seen[z]?.id == id) return false;
        duplicates++;
        return true;
      }
      // Ours, maybe said better than before (its file fetched since): the
      // bridge says which one it replaces. Never held against a gateway's.
      noteLocal(zmid, id);
      return false;
    }
    _carried.remove(zmid);
    _carried.add(zmid);
    while (_carried.length > _remembered) {
      _carried.remove(_carried.first);
    }
    final had = _seen[z];
    if (had != null && now - had.ms <= windowMs) {
      if (had.id == id) return false;
      duplicates++;
      return true;
    }
    _seen.remove(z);
    _seen[z] = (id: id, ms: now);
    while (_seen.length > cap) {
      _seen.remove(_seen.keys.first);
    }
    return false;
  }

  void debugReset() {
    _seen.clear();
    _local.clear();
    _carried.clear();
    duplicates = 0;
  }
}
