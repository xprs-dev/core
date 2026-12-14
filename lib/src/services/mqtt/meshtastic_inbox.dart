/*
 * meshtastic_inbox — what an XPRS listener on Meshtastic's MQTT broker takes.
 *
 * A station with no internet of its own can still reach it through a stock
 * Meshtastic gateway somebody else runs: it airs its XPRS wire as a text
 * message on LongFast, addressed to one node nobody owns, the XPRS inbox
 * (docs/plan-mqtt.md in the app). A gateway uploads it like any user's DM;
 * a listener subscribed to the broker picks out the envelopes addressed to
 * the inbox and hands the wire to the receive door.
 *
 * Pure: bytes in, a hit or null out. The socket is mqtt_client_io.dart and
 * the wiring is xprs_mqtt_listener_io.dart.
 *
 * The rules mirror the firmware's (common/xprs_meshtastic, mt_wire.c):
 *  - the inbox node is derived like a callsign's node, from its own domain
 *    string, so every station and every listener agree without a table;
 *  - LongFast's default key is Meshtastic's published one ("AQ==");
 *  - AES-CTR with the packet id (u64 LE) and the sender (u32 LE) as the
 *    nonce, the counter in the last four bytes, big-endian.
 *
 * Nothing here trusts the gateway. The wire carries its author's signature,
 * and the receive door verifies it like a wire off any other bearer.
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:pointycastle/export.dart' as pc;

/// Meshtastic's broadcast address.
const int kMtBroadcast = 0xffffffff;

/// `TEXT_MESSAGE_APP`.
const int kMtPortText = 1;

/// `Data.bitfield` bit 0: the sender agrees to MQTT.
const int kMtOkToMqtt = 0x01;

/// The XPRS inbox: `sha256("XPRS/mqtt/inbox")`'s first four bytes,
/// big-endian, moved off 0..3 and the broadcast address exactly as
/// `mt_node_of_call` does for a callsign.
final int kXprsInboxNode = _deriveNode(utf8.encode('XPRS/mqtt/inbox'));

int _deriveNode(List<int> seed) {
  final d = hash.sha256.convert(seed).bytes;
  var n = (d[0] << 24) | (d[1] << 16) | (d[2] << 8) | d[3];
  if (n <= 3) n += 4;
  if (n == kMtBroadcast) n = 0xfffffffe;
  return n;
}

/// A callsign's Meshtastic node, as the firmware's `mt_node_of_call`:
/// sha256 of "XPRS/node" and the callsign (upper case, without its SSID).
int mtNodeOfCall(String call) {
  var c = call.trim().toUpperCase();
  final dash = c.indexOf('-');
  if (dash >= 0) c = c.substring(0, dash);
  if (c.length > 24) c = c.substring(0, 24);
  return _deriveNode(utf8.encode('XPRS/node$c'));
}

/// LongFast's channel hash: the xor of its name's bytes and its key's.
final int kLongFastHash = () {
  var h = 0;
  for (final b in utf8.encode('LongFast')) {
    h ^= b;
  }
  for (final b in kMtDefaultKey) {
    h ^= b;
  }
  return h;
}();

/// LongFast's key: Meshtastic's default PSK, what the one-byte key "AQ==" (1)
/// stands for in every stock firmware.
final Uint8List kMtDefaultKey = Uint8List.fromList(const [
  0xd4, 0xf1, 0xbb, 0x3a, 0x20, 0x29, 0x07, 0x59, //
  0xf0, 0xbc, 0xff, 0xab, 0xcf, 0x4e, 0x69, 0x01,
]);

/// One XPRS wire taken off the broker.
class MqttInboxHit {
  const MqttInboxHit({
    required this.wire,
    required this.from,
    required this.id,
    required this.gateway,
    required this.channel,
    required this.okToMqtt,
  });

  /// The XPRS wire, as its author signed it.
  final Uint8List wire;

  /// The Meshtastic sender node and packet id: one packet, however many
  /// gateways uploaded it.
  final int from;
  final int id;

  /// The gateway that uploaded this copy (`!abcd1234`), for the counters.
  final String gateway;

  /// The channel the envelope names (`LongFast`).
  final String channel;

  /// Whether the sender set the OK-to-MQTT bit. Ours always do.
  final bool okToMqtt;
}

/// What [MeshtasticInbox.read] made of one envelope.
enum InboxVerdict { notForUs, hit, undecodable, notText }

class MeshtasticInbox {
  MeshtasticInbox({int? inbox, Uint8List? key})
      : inbox = inbox ?? kXprsInboxNode,
        key = key ?? kMtDefaultKey;

  final int inbox;
  final Uint8List key;

  /// The last verdict, for the listener's counters.
  InboxVerdict last = InboxVerdict.notForUs;

  /// Reads one `ServiceEnvelope`. Returns a hit only for a packet addressed
  /// to the inbox that decrypts to a text payload. Everything else costs one
  /// header read: `to` is in clear, so the 99.9% that are not ours are never
  /// decrypted.
  MqttInboxHit? read(Uint8List envelope) {
    last = InboxVerdict.notForUs;
    final env = _Proto.fields(envelope);
    final packet = env.bytes(1);
    if (packet == null) return null;
    final p = _Proto.fields(packet);
    if (p.int32(2) != inbox) return null;
    final from = p.int32(1) ?? 0;
    final id = p.int32(6) ?? 0;
    if (from == 0 || id == 0) return null;

    Uint8List? data = p.bytes(4); // decoded: a gateway with encryption off
    if (data == null) {
      final enc = p.bytes(5);
      if (enc == null) {
        last = InboxVerdict.undecodable;
        return null;
      }
      data = ctr(key, from, id, enc);
    }
    final d = _Proto.fields(data);
    if (d.varint(1) != kMtPortText) {
      last = InboxVerdict.notText;
      return null;
    }
    final payload = d.bytes(2);
    if (payload == null || payload.isEmpty) {
      last = InboxVerdict.undecodable;
      return null;
    }
    last = InboxVerdict.hit;
    final gw = env.bytes(3);
    final ch = env.bytes(2);
    return MqttInboxHit(
      wire: payload,
      from: from,
      id: id,
      gateway: gw == null ? '' : utf8.decode(gw, allowMalformed: true),
      channel: ch == null ? '' : utf8.decode(ch, allowMalformed: true),
      okToMqtt: ((d.varint(9) ?? 0) & kMtOkToMqtt) != 0,
    );
  }

  /// Meshtastic's channel cipher (mt_crypt): AES-CTR, nonce = id (u64 LE),
  /// from (u32 LE), four zero bytes; the counter is the last four bytes,
  /// big-endian. The same call encrypts.
  static Uint8List ctr(Uint8List key, int from, int id, Uint8List input) {
    final aes = pc.AESEngine()..init(true, pc.KeyParameter(key));
    final block = Uint8List(16);
    final bd = ByteData.sublistView(block);
    bd.setUint32(0, id, Endian.little);
    bd.setUint32(8, from, Endian.little);
    final ks = Uint8List(16);
    final out = Uint8List(input.length);
    for (var off = 0; off < input.length; off += 16) {
      aes.processBlock(block, 0, ks, 0);
      final n = input.length - off < 16 ? input.length - off : 16;
      for (var i = 0; i < n; i++) {
        out[off + i] = input[off + i] ^ ks[i];
      }
      for (var i = 15; i >= 12; i--) {
        block[i] = (block[i] + 1) & 0xff;
        if (block[i] != 0) break;
      }
    }
    return out;
  }

  /// A `ServiceEnvelope` as a stock gateway publishes it, carrying [wire] to
  /// the inbox: for tests, and for a bench that plays the gateway's part.
  /// [encrypted] chooses the gateway's `encryption_enabled`.
  static Uint8List envelope({
    required Uint8List wire,
    required int from,
    required int id,
    int? to,
    String channel = 'LongFast',
    String gateway = '!00000000',
    bool encrypted = false,
    bool okToMqtt = true,
    int port = kMtPortText,
    Uint8List? key,
    int? channelHash,
  }) {
    final data = _Proto()
      ..varintField(1, port)
      ..bytesField(2, wire);
    if (okToMqtt) data.varintField(9, kMtOkToMqtt);
    final pkt = _Proto()
      ..fixed32Field(1, from)
      ..fixed32Field(2, to ?? kXprsInboxNode);
    if (channelHash != null) pkt.varintField(3, channelHash);
    if (encrypted) {
      pkt.bytesField(5, ctr(key ?? kMtDefaultKey, from, id, data.encode()));
    } else {
      pkt.bytesField(4, data.encode());
    }
    pkt.fixed32Field(6, id);
    return (_Proto()
          ..bytesField(1, pkt.encode())
          ..bytesField(2, Uint8List.fromList(utf8.encode(channel)))
          ..bytesField(3, Uint8List.fromList(utf8.encode(gateway))))
        .encode();
  }
}

/// The little protobuf this needs: first occurrence of each field, no
/// schema. A malformed buffer reads as whatever was before the damage.
class _Proto {
  _Proto();

  final Map<int, Object> _f = {};
  final BytesBuilder _out = BytesBuilder();

  static _Proto fields(Uint8List b) {
    final r = _Proto();
    var i = 0;
    int varint() {
      var v = 0, sh = 0;
      while (i < b.length) {
        final c = b[i++];
        v |= (c & 0x7f) << sh;
        if (c & 0x80 == 0) return v;
        sh += 7;
        if (sh > 63) break;
      }
      throw const FormatException('varint');
    }

    try {
      while (i < b.length) {
        final key = varint();
        final f = key >> 3, w = key & 7;
        Object v;
        switch (w) {
          case 0:
            v = varint();
          case 1:
            if (i + 8 > b.length) return r;
            v = ByteData.sublistView(b, i, i + 8).getUint64(0, Endian.little);
            i += 8;
          case 2:
            final n = varint();
            if (n < 0 || i + n > b.length) return r;
            v = Uint8List.sublistView(b, i, i + n);
            i += n;
          case 5:
            if (i + 4 > b.length) return r;
            v = ByteData.sublistView(b, i, i + 4).getUint32(0, Endian.little);
            i += 4;
          default:
            return r;
        }
        r._f.putIfAbsent(f, () => v);
      }
    } on FormatException {
      return r;
    }
    return r;
  }

  Uint8List? bytes(int f) {
    final v = _f[f];
    return v is Uint8List ? v : null;
  }

  int? int32(int f) {
    final v = _f[f];
    return v is int ? v & 0xffffffff : null;
  }

  int? varint(int f) {
    final v = _f[f];
    return v is int ? v : null;
  }

  void _varintRaw(int v) {
    while (v >= 0x80) {
      _out.addByte((v & 0x7f) | 0x80);
      v >>= 7;
    }
    _out.addByte(v);
  }

  void varintField(int f, int v) {
    _varintRaw(f << 3);
    _varintRaw(v);
  }

  void fixed32Field(int f, int v) {
    _varintRaw((f << 3) | 5);
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    _out.add(b.buffer.asUint8List());
  }

  void bytesField(int f, Uint8List v) {
    _varintRaw((f << 3) | 2);
    _varintRaw(v.length);
    _out.add(v);
  }

  Uint8List encode() => _out.toBytes();
}
