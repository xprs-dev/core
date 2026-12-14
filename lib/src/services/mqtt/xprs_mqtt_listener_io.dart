/*
 * xprs_mqtt_listener_io — an XPRS entry on Meshtastic's MQTT broker.
 *
 * A bearer (architecture.md §3, rule 1): it moves XPRS wires that stock
 * Meshtastic gateways uploaded from the broker into the receive door, and
 * nothing else. What enters is an XPRS wire its author signed; the door
 * verifies it, files it and carries mail for somebody else toward them
 * (XprsIngest.reticulum, `onCarry`), exactly as for a wire off Reticulum.
 *
 * And the other way: what the stations around this archiver said, heard
 * here on a bearer of our own, goes up as an XPRS listener expects it
 * (xprs_mqtt_uplink.dart decides what and how often). The archiver is the
 * gateway; the stations need no internet of their own (XPRS.md 12.8.3).
 * Our own uploads coming back are not taken in again.
 *
 * The Regional and Local rooms never cross the internet (XPRS.md 9.11), so a
 * wire scoped to either is dropped here even though a station should never
 * have sent it this way.
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/mesh/mesh_service.dart';
import 'package:xprs_core/src/services/mqtt/meshtastic_inbox.dart';
import 'package:xprs_core/src/services/mqtt/mqtt_client_io.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_uplink.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

/// Meshtastic's public broker and its published login.
const String kMeshtasticBroker = 'mqtt.meshtastic.org';
const String kMeshtasticUser = 'meshdev';
const String kMeshtasticPass = 'large4cats';

class XprsMqttListener {
  XprsMqttListener._();
  static final XprsMqttListener instance = XprsMqttListener._();

  /// Where the wire goes. The receive door by default; a test swaps it.
  void Function(String from, Uint8List wire) deliver =
      (from, wire) => PacketGateway.instance
          .receiveInternet(from, wire, bearer: 'mqtt');

  final MeshtasticInbox _inbox = MeshtasticInbox();
  XprsMqttUplink? uplink;
  int ownEcho = 0, upNotConnected = 0;
  MqttSubscriber? _client;
  String state = 'off';
  List<String> regions = const [];

  // Counters, for /api/status and the log.
  int envelopes = 0, forInbox = 0, injected = 0, duplicates = 0;
  int notText = 0, undecodable = 0, scopeRefused = 0, notXprs = 0;
  final Set<String> gateways = {};

  /// One packet arrives once per gateway that heard it (4.9 copies on the
  /// EU broker, measured 2026-12-14). Kept by (from, id), newest last.
  final Map<int, int> _seen = {};
  static const int _seenMax = 512;

  /// The topics for [regions]: LongFast under the region root, with and
  /// without one more level (gateways that put their country under it).
  static List<String> topicsFor(List<String> regions) => [
        for (final r in regions) ...[
          'msh/$r/2/e/LongFast/+',
          'msh/$r/+/2/e/LongFast/+',
        ],
      ];

  void start({
    required List<String> regions,
    String? gatewayCall,
    String host = kMeshtasticBroker,
    int port = 1883,
    String user = kMeshtasticUser,
    String pass = kMeshtasticPass,
  }) {
    if (regions.isEmpty || _client != null) return;
    this.regions = List.unmodifiable(regions);
    if (gatewayCall != null && gatewayCall.isNotEmpty) {
      final up = uplink = XprsMqttUplink(
        gatewayCall: gatewayCall,
        selfCalls: () => {
          MeshService.instance.tableCallsign,
          ...MeshService.instance.tableAliases,
          gatewayCall,
        },
      );
      PacketGateway.onHeardForGateway = (p, bearer, wire) => offer(p, wire);
      LogService.instance.add('mqtt: uploading as ${up.gatewayId}');
    }
    _client = MqttSubscriber(
      host: host,
      port: port,
      username: user,
      password: pass,
      topics: topicsFor(regions),
      onPublish: (topic, payload) => take(payload),
      onState: (s) {
        state = s;
        LogService.instance
            .add('mqtt: $host ${regions.join(",")}: $s');
      },
    )..start();
    state = 'connecting';
  }

  /// A packet heard here: up to the broker if the uplink takes it.
  void offer(XprsPacket p, String wire) {
    final up = uplink;
    final c = _client;
    if (up == null || c == null || regions.isEmpty) return;
    final env = up.take(p, wire);
    if (env == null) return;
    var ok = false;
    for (final r in regions) {
      ok = c.publish('msh/$r/2/e/LongFast/${up.gatewayId}', env) || ok;
    }
    if (!ok) upNotConnected++;
    final to = p['d'];
    LogService.instance.add('mqtt: up ${p.type} from ${p['f']}'
        '${to == null ? '' : ' to $to'}${ok ? '' : ' (not connected)'}');
  }

  Future<void> stop() async {
    PacketGateway.onHeardForGateway = null;
    final c = _client;
    _client = null;
    state = 'off';
    await c?.stop();
  }

  /// One envelope off the broker. Public so a test (or a recorded capture)
  /// can feed it without a socket.
  void take(Uint8List envelope) {
    envelopes++;
    final hit = _inbox.read(envelope);
    if (hit == null) {
      switch (_inbox.last) {
        case InboxVerdict.notText:
          forInbox++;
          notText++;
        case InboxVerdict.undecodable:
          forInbox++;
          undecodable++;
        default:
          break;
      }
      return;
    }
    forInbox++;
    if (uplink != null && hit.gateway == uplink!.gatewayId) {
      ownEcho++;
      return;
    }
    if (hit.gateway.isNotEmpty && gateways.length < 4096) {
      gateways.add(hit.gateway);
    }
    final key = (hit.from << 32) ^ hit.id;
    if (_seen.containsKey(key)) {
      duplicates++;
      _seen[key] = _seen[key]! + 1;
      return;
    }
    _seen[key] = 1;
    if (_seen.length > _seenMax) _seen.remove(_seen.keys.first);

    final p = XprsPacket.parse(utf8.decode(hit.wire, allowMalformed: true));
    if (p == null) {
      notXprs++;
      return;
    }
    final scope = (p['scope'] ?? '').trim().toLowerCase();
    if (scope == 'local' || scope == 'regional') {
      scopeRefused++;
      return;
    }
    injected++;
    final to = p['d'];
    LogService.instance.add('mqtt: ${p.type} from ${p['f'] ?? '?'}'
        '${to == null ? '' : ' to $to'} via gateway ${hit.gateway}');
    deliver('mqtt:${hit.gateway}', hit.wire);
  }

  Map<String, Object> status() => {
        'state': state,
        'regions': regions,
        'envelopes': envelopes,
        'for_inbox': forInbox,
        'injected': injected,
        'duplicates': duplicates,
        'not_text': notText,
        'undecodable': undecodable,
        'scope_refused': scopeRefused,
        'not_xprs': notXprs,
        'gateways': gateways.length,
        'own_echo': ownEcho,
        if (uplink != null)
          'up': {...uplink!.status(), 'not_connected': upNotConnected},
      };

  void debugReset() {
    envelopes = forInbox = injected = duplicates = 0;
    notText = undecodable = scopeRefused = notXprs = 0;
    ownEcho = upNotConnected = 0;
    gateways.clear();
    _seen.clear();
  }
}
