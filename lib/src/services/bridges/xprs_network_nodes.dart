/*
 * A mesh of nodes that boards speak (Meshtastic, MeshCore) as a network of the
 * router (xprs_router.dart).
 *
 * This device has no such radio. A board that has one says a signed direct
 * message to a node it heard, and brings back what the node answers (XPRS.md
 * 9.11.5). So the words of somebody of a third network are a message of this
 * station to that node, with their writer named in the words.
 *
 * Off until the owner switches it on, and meant for one station of a place: two
 * would say everything twice on a channel the whole valley shares.
 */
import 'dart:convert';

import '../people/xprs_index.dart' show XprsWho;
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_monitor.dart';
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import 'xprs_router.dart';

class XprsNodesNetwork extends XprsNetwork {
  XprsNodesNetwork(this.rules, {required this.station, required this.on, required this.air, bool Function(String call)? heard})
      : _heard = heard;

  @override
  final XprsNetworkRules rules;
  final String Function() station;

  /// Did the owner switch it on?
  final bool Function() on;

  /// Air a wire of this station; the publisher signs it.
  final void Function(String wire) air;
  final bool Function(String call)? _heard;

  static const Duration heardFor = Duration(days: 1);
  static final RegExp _named = RegExp(r'^@([A-Z]{2}[0-9A-F]{8})[\s:,]+', caseSensitive: false);

  /// Was [call] heard here within a day?
  bool heard(String call) {
    final f = _heard;
    if (f != null) return f(call);
    final since = DateTime.now().millisecondsSinceEpoch - heardFor.inMilliseconds;
    if ((XprsMonitor.instance.stationOf(call)?.lastMs ?? 0) >= since) return true;
    // Before the last start: its newest packet kept here.
    final newest = XprsPacket.parse('${XprsArchive.instance.query(from: call, limit: 1).firstOrNull?['wire'] ?? ''}');
    return (xprsParseTs(newest?['ts']) ?? 0) >= since;
  }

  @override
  bool open({required bool own}) => on() && station().isNotEmpty;

  @override
  ({String to, String text})? addressed(String words, {String replyTo = ''}) {
    final text = words.trim(), named = _named.firstMatch(text);
    var to = named?.group(1)?.toUpperCase() ?? '';
    if (to.isEmpty && replyTo.isNotEmpty) to = _writerOf(replyTo.trim().toLowerCase());
    if (to.isEmpty || xprsNetworkOf(to) != rules.id) return null;
    final rest = named == null ? text : text.substring(named.end).trim();
    return rest.isEmpty ? null : (to: to, text: rest);
  }

  /// Who of this network wrote message [id], if it came in here.
  static String _writerOf(String id) {
    final p = XprsPacket.parse('${XprsArchive.instance.query(id: id, limit: 1).firstOrNull?['wire'] ?? ''}');
    if (p == null || DateTime.now().millisecondsSinceEpoch - (xprsParseTs(p['ts']) ?? 0) > heardFor.inMilliseconds) {
      return '';
    }
    return XprsOrigin.of(p).isForeign ? (p['f'] ?? '').trim().toUpperCase() : '';
  }

  @override
  String refuses(XprsWho who, String as, String to) => !on()
      ? 'Not switched on at this station'
      : !heard(to)
          ? '$to was not heard here'
          : '';

  @override
  bool say(XprsCrossing c) {
    final parts = wires(c, station());
    parts.forEach(air);
    return parts.isNotEmpty;
  }

  @override
  void tell(String to, String text) => air(XprsPacket.of({
        't': 'message', 'f': station(), 'd': to, 'ts': xprsNowTs(), 'scope': 'regional', 'm': text,
      }).encode());

  static const int partsMax = 3;

  /// [c] as messages of [station], each one packet with room for its signature: a
  /// node reads one frame at a time. Empty when it does not fit in [partsMax].
  static List<String> wires(XprsCrossing c, String station) {
    final who = '${c.as} (${xprsNetworkName(c.words.network)}): ';
    // In the room its node was heard in: that never goes over the internet.
    final head = XprsPacket.of({
      't': 'message', 'f': station, 'd': c.to, 'ts': xprsNowTs(), 'scope': 'regional', 'm': who,
    });
    // ` sig:` and sixty characters, and one more word separator to spare.
    final room = 250 - utf8.encode(head.encode()).length - 66;
    if (room < 20) return const [];
    var left = c.words.text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final out = <String>[];
    while (left.isNotEmpty) {
      if (out.length == partsMax) return const [];
      var end = 0, bytes = 0, space = 0;
      for (final r in left.runes) {
        final ch = String.fromCharCode(r);
        bytes += utf8.encode(ch).length;
        if (bytes > room) break;
        if (ch == ' ') space = end;
        end += ch.length;
      }
      if (end < left.length && space > end ~/ 2) end = space;
      out.add(head.with_('m', '$who${left.substring(0, end).trim()}').encode());
      left = left.substring(end).trimLeft();
    }
    return out;
  }
}
