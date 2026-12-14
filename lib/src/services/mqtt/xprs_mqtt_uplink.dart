/*
 * xprs_mqtt_uplink — what a station's archiver puts on Meshtastic's broker.
 *
 * The archiver is the gateway (XPRS.md 1.1: a radio and the internet). The
 * stations around it have no internet of their own and need none: what they
 * say reaches the archiver over whichever XPRS bearer is there (Bluetooth to
 * a phone and the phone onto the LAN, a board on the LAN, LoRa through a
 * board), and the archiver republishes it onto the broker for the XPRS
 * listeners on it, in the shape a stock gateway uploads: a LongFast text DM
 * to the XPRS inbox node, from the author's node, under the default key.
 *
 * A gateway onto something that is not XPRS treats `scope:` as binding
 * (XPRS.md 9.11.3): only global packets go up, never Local or Regional, and
 * nothing that came from Meshtastic goes back (9.11.5: an MT callsign or a
 * `zmid:`). Only what people say crosses: words, receipts,
 * reactions, warnings and calls for help. Never presence, and never the
 * stations' own machinery (commands and their results: history asks, file
 * asks, settings), which is between two stations that already reach each
 * other. Never what this archiver itself signed: it is the gateway, not a
 * speaker. And old news does not cross (9.11.5): half an hour for a
 * broadcast, six hours for a direct message, so a replay from an archive is
 * not uploaded as new. Each packet once (by its section 5 identity, so
 * relays' copies are one), and at most [perHour] an hour: the broker is
 * everybody's.
 *
 * Pure: a heard packet in, an envelope or null out. The socket is
 * mqtt_client_io.dart; the wiring is xprs_mqtt_listener_io.dart.
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:xprs_core/src/services/mqtt/meshtastic_inbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

/// The largest wire one Meshtastic frame carries as a text payload (the
/// firmware's MT_MQTT_ONE_FRAME).
const int kMtOneFrameWire = 232;

/// The packet types that cross: what people say. Presence (observation,
/// identity, service, track, ping, pong, status) and the stations' own
/// machinery (command, result) never do.
const Set<String> kUplinkTypes = {
  'message',
  'receipt',
  'reaction',
  'warning',
  'sos',
};

/// How old a packet may be when it crosses (XPRS.md 9.11.5).
const Duration kUplinkMaxAgeBroadcast = Duration(minutes: 30);
const Duration kUplinkMaxAgeDirect = Duration(hours: 6);

enum UplinkVerdict {
  sent,
  notForUplink,
  own,
  stale,
  scope,
  fromMeshtastic,
  tooBig,
  seen,
  capped,
}

class XprsMqttUplink {
  XprsMqttUplink({
    required String gatewayCall,
    this.perHour = 60,
    int Function()? nowMs,
    Set<String> Function()? selfCalls,
  })  : gatewayNode = mtNodeOfCall(gatewayCall),
        _self = selfCalls ?? (() => {gatewayCall}),
        _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// This archiver's own node: the `!xxxxxxxx` a stock gateway puts in the
  /// topic and the envelope, so its uploads are told from everybody's.
  final int gatewayNode;
  String get gatewayId => '!${gatewayNode.toRadixString(16).padLeft(8, '0')}';

  final int perHour;
  final int Function() _now;

  /// Every callsign this station signs as (its table callsign and aliases).
  final Set<String> Function() _self;

  int _hourStart = 0, _inHour = 0;
  final Set<String> _seen = <String>{};
  static const int _seenMax = 1024;

  UplinkVerdict last = UplinkVerdict.notForUplink;
  int sent = 0, capped = 0, skipped = 0;

  /// The envelope for [p] (heard as [wire]), or null with [last] saying why.
  Uint8List? take(XprsPacket p, String wire) {
    final v = _judge(p, wire);
    last = v;
    if (v != UplinkVerdict.sent) {
      if (v == UplinkVerdict.capped) {
        capped++;
      } else if (v != UplinkVerdict.notForUplink) {
        skipped++;
      }
      return null;
    }
    sent++;
    final d = hash.sha256
        .convert(utf8.encode(p.without(kIdExcluded).encode()))
        .bytes;
    var id = (d[4] << 24) | (d[5] << 16) | (d[6] << 8) | d[7];
    if (id == 0) id = 1;
    return MeshtasticInbox.envelope(
      wire: Uint8List.fromList(utf8.encode(wire)),
      from: mtNodeOfCall(p['f']!),
      id: id,
      gateway: gatewayId,
      encrypted: true,
      channelHash: kLongFastHash,
    );
  }

  UplinkVerdict _judge(XprsPacket p, String wire) {
    final from = p['f'] ?? '';
    if (from.isEmpty || !kUplinkTypes.contains(p.type) || !p.has('sig')) {
      return UplinkVerdict.notForUplink;
    }
    if (p.has('zmid') || isMtCallsign(from)) {
      return UplinkVerdict.fromMeshtastic;
    }
    final bare = _bare(from);
    if (_self().any((c) => _bare(c) == bare)) return UplinkVerdict.own;
    // A group (`X5`, XPRS.md 3) is an address many read: its posts age as
    // broadcasts, and a read receipt in a group is chatter, not mail.
    final toGroup = _bare(p['d'] ?? '').startsWith('X5');
    if (toGroup && p.type == 'receipt') return UplinkVerdict.notForUplink;
    final ts = parseXprsTs(p['ts'] ?? '');
    final maxAge = p.has('d') && !toGroup
        ? kUplinkMaxAgeDirect
        : kUplinkMaxAgeBroadcast;
    if (ts == null ||
        _now() - ts.millisecondsSinceEpoch > maxAge.inMilliseconds) {
      return UplinkVerdict.stale;
    }
    final scope = (p['scope'] ?? '').trim().toLowerCase();
    if (scope.isNotEmpty && scope != 'global') return UplinkVerdict.scope;
    if (utf8.encode(wire).length > kMtOneFrameWire) return UplinkVerdict.tooBig;
    final key = xprsIdentifier(p);
    if (_seen.contains(key)) return UplinkVerdict.seen;
    final now = _now();
    if (now - _hourStart >= 3600 * 1000) {
      _hourStart = now;
      _inHour = 0;
    }
    if (_inHour >= perHour) return UplinkVerdict.capped;
    _inHour++;
    _seen.add(key);
    if (_seen.length > _seenMax) _seen.remove(_seen.first);
    return UplinkVerdict.sent;
  }

  Map<String, Object> status() => {
        'gateway': gatewayId,
        'sent': sent,
        'capped': capped,
        'skipped': skipped,
        'per_hour': perHour,
      };
}

/// `MT` and eight hex digits: a Meshtastic node written as a callsign.
bool isMtCallsign(String call) =>
    RegExp(r'^MT[0-9A-F]{8}$').hasMatch(call.toUpperCase());

String _bare(String call) => call.trim().toUpperCase().split('-').first;

/// `YYYY-MM-DD_HH:MM:SS` (UTC, XPRS.md 4.8), or null.
DateTime? parseXprsTs(String ts) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})_(\d{2}):(\d{2}):(\d{2})$')
      .firstMatch(ts.trim());
  if (m == null) return null;
  int g(int i) => int.parse(m.group(i)!);
  return DateTime.utc(g(1), g(2), g(3), g(4), g(5), g(6));
}
