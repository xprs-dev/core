/*
 * xprs_lxmf_bridge — people on LXMF (Sideband, NomadNet, MeshChat) in XPRS
 * conversations, both ways (app/docs/lxmf.md 1 and 4).
 *
 * A person on LXMF is named `LX` + the first four bytes of their LXMF
 * delivery address, eight uppercase hex digits (`LX3F9A01C2`): a name for
 * people, like `MT…` (XPRS.md 3.2), never the address a message goes to. The
 * full 16-byte address and the 64-byte key their announce carried are kept
 * in XprsPeople under the keyless record `~lxmf:<address>`, so a reply goes
 * to the right device, encrypted to its key, after any restart.
 *
 *   in   an LXMF text from a person becomes `t:message f:LX… d:<us> ts:
 *        zmid: m: via:<us>`, unsigned (9.11.5), through the receive door
 *   out  XprsSend.post to `d:LX…` hands the words here; they leave as an
 *        LXMF message to the full address, and its delivery proof is the
 *        tick (XprsOutbox.noteReceipt)
 *
 * Announces are many (a hub hands over its whole table on connect), so they
 * land in a bounded table in memory; a person gets a record in people.zx only
 * once a message went either way. Strangers never push the people somebody
 * talks to out of that store.
 *
 * The sends and the door are injected, so the whole loop runs in a test.
 */
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../log_service.dart';
import '../people/xprs_people.dart';
import 'xprs_packet.dart';

/// What we know of one LXMF delivery address.
class LxmfPeer {
  LxmfPeer(this.address, this.publicKey, this.name);

  /// The full delivery address (16 bytes).
  final Uint8List address;

  /// The identity's public key (64 bytes), or null when only heard as a
  /// sender.
  final Uint8List? publicKey;

  /// The name its announce carried, or ''.
  final String name;

  String get short => XprsLxmfBridge.shortName(address);
  String get addressHex => _hex(address);
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List? _unhex(String h) {
  if (h.length.isOdd) return null;
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final v = int.tryParse(h.substring(i * 2, i * 2 + 2), radix: 16);
    if (v == null) return null;
    out[i] = v;
  }
  return out;
}

class XprsLxmfBridge {
  XprsLxmfBridge({this.heardCap = 4096});

  static final XprsLxmfBridge instance = XprsLxmfBridge();

  /// How many announced addresses are kept in memory.
  final int heardCap;

  /// The people store; injectable for tests.
  XprsPeople people = XprsPeople.instance;

  /// Our name toward [peer] (`d:` of what we translate, `f:` of what we
  /// send): XprsSelf.forPeer.
  String Function(String peer) selfFor = (_) => '';

  /// The station that translates (`via:`): this install's X3.
  String Function() gateway = () => '';

  /// The receive door (PacketGateway.receiveInternet).
  void Function(String fromHex, Uint8List wire) toDoor = (_, _) {};

  /// Send words as LXMF to a full address; true once the recipient's device
  /// proved delivery (RnsService.sendLxmf).
  Future<bool> Function(String addressHex, String content) sendLxmf =
      (_, _) async => false;

  /// The tick: XprsOutbox.noteReceipt(id, state: 'ack', peer:).
  void Function(String id, String peer) delivered = (_, _) {};

  int translatedIn = 0, sentOut = 0, deliveredOut = 0, noAddress = 0;

  // short name -> the newest address heard under it, and address -> peer.
  final LinkedHashMap<String, LxmfPeer> _heard = LinkedHashMap();
  final Map<String, String> _shortToAddr = {};

  /// `LX` and eight uppercase hex digits from [address].
  static String shortName(List<int> address) =>
      'LX${_hex(address.sublist(0, 4)).toUpperCase()}';

  static final RegExp _lx = RegExp(r'^LX[0-9A-F]{8}$');

  /// Is [call] an LXMF person's name (matched whole)?
  static bool isLx(String call) => _lx.hasMatch(call.trim());

  /// An `lxmf.delivery` announce: [address] announced by [publicKey] with
  /// [name]. Cheap: a map entry, and a store write only for a person a
  /// message already went to or came from.
  void noteAnnounce(Uint8List address, Uint8List publicKey, String name) {
    if (address.length != 16 || publicKey.length != 64) return;
    final peer = LxmfPeer(Uint8List.fromList(address),
        Uint8List.fromList(publicKey), name);
    final ah = peer.addressHex;
    _heard.remove(ah);
    _heard[ah] = peer;
    _shortToAddr[peer.short] = ah;
    while (_heard.length > heardCap) {
      final old = _heard.keys.first;
      final gone = _heard.remove(old);
      if (gone != null && _shortToAddr[gone.short] == old) {
        _shortToAddr.remove(gone.short);
      }
    }
    final holder = XprsPeople.unclaimed(XprsIdType.lxmf, ah);
    if (people.of(holder).isNotEmpty) _keep(peer);
  }

  /// Keep [peer] in people.zx: address, short name, key, name.
  void _keep(LxmfPeer peer) {
    final ah = peer.addressHex;
    final holder = XprsPeople.unclaimed(XprsIdType.lxmf, ah);
    const ev = XprsIdEvidence.observed;
    people.note(holder, XprsIdType.lxmf, ah, evidence: ev);
    people.note(holder, XprsIdType.lxshort, peer.short, evidence: ev);
    final pub = peer.publicKey;
    if (pub != null) {
      people.note(holder, XprsIdType.rnskey, _hex(pub), evidence: ev);
    }
    if (peer.name.isNotEmpty) {
      people.note(holder, XprsIdType.name, peer.name, evidence: ev);
    }
  }

  /// The address and key for [call] (`LX…`): the person's record first,
  /// then what was announced. Null when nothing is known.
  LxmfPeer? peerFor(String call) {
    final c = call.trim().toUpperCase();
    if (!isLx(c)) return null;
    for (final h in people.holders(XprsIdType.lxshort, c)) {
      final addr = people.valuesOf(h, XprsIdType.lxmf);
      if (addr.isEmpty) continue;
      final heard = _heard[addr.first];
      if (heard != null) return heard;
      final key = people.valuesOf(h, XprsIdType.rnskey);
      final names = people.valuesOf(h, XprsIdType.name);
      final a = _unhex(addr.first);
      if (a == null) continue;
      return LxmfPeer(a, key.isEmpty ? null : _unhex(key.first),
          names.isEmpty ? '' : names.first);
    }
    final ah = _shortToAddr[c];
    return ah == null ? null : _heard[ah];
  }

  /// The identity behind [address] from what is kept, for the router when
  /// the transport has no path (after a restart): a reply still goes out
  /// encrypted to the right key, and a message from them still verifies.
  RnsIdentity? identityFor(Uint8List address) {
    final ah = _hex(address);
    final heard = _heard[ah]?.publicKey;
    if (heard != null) return RnsIdentity.fromPublicKey(heard);
    final holder = XprsPeople.unclaimed(XprsIdType.lxmf, ah);
    final key = people.valuesOf(holder, XprsIdType.rnskey);
    if (key.isEmpty) return null;
    final pub = _unhex(key.first);
    if (pub == null || pub.length != 64) return null;
    final id = RnsIdentity.fromPublicKey(pub);
    // A key that does not make this address is somebody else's.
    final made = RnsDestination.hash(id, kLxmfApp, kLxmfDeliveryAspects);
    return _hex(made) == ah ? id : null;
  }

  /// An LXMF message from a person (not one of our stations, not an XPRS
  /// wire): translate it and hand it to the receive door. Returns the wire,
  /// or null when there was nothing to say.
  String? inbound({
    required Uint8List source,
    required String title,
    required String content,
    required double timestamp,
    required Uint8List hash,
  }) {
    if (source.length != 16) return null;
    final short = shortName(source);
    final self = selfFor(short);
    final words = _words(title, content);
    if (self.isEmpty || words.isEmpty) return null;
    final ah = _hex(source);
    _keep(_heard[ah] ?? LxmfPeer(Uint8List.fromList(source), null, ''));
    final via = gateway();
    final p = XprsPacket.of({
      't': 'message',
      'f': short,
      'd': self,
      'ts': _iso(timestamp),
      // The other network's own identifier (9.11.5): a copy fetched from a
      // propagation node and one delivered directly are one message.
      'zmid': _hex(hash.sublist(0, 8)),
      'm': words,
      if (via.isNotEmpty) 'via': via,
    });
    final wire = p.encode();
    translatedIn++;
    toDoor(ah, Uint8List.fromList(utf8.encode(wire)));
    return wire;
  }

  /// Send [text] (the `m:` of message [id]) to [call] as LXMF. False when no
  /// address is known for that name (nothing went out).
  Future<bool> send(String call, String text, String id) async {
    final peer = peerFor(call);
    if (peer == null) {
      noAddress++;
      LogService.instance.add('LXMF: no address known for $call yet');
      return false;
    }
    _keep(peer);
    sentOut++;
    final ok = await sendLxmf(peer.addressHex, _lines(text));
    if (ok) {
      deliveredOut++;
      delivered(id, call.trim().toUpperCase());
    }
    return true;
  }

  Map<String, Object> stats() => {
        'heard': _heard.length,
        'in': translatedIn,
        'out': sentOut,
        'delivered': deliveredOut,
        'noAddress': noAddress,
      };

  /// LXMF text as `m:` (XPRS.md 7.6 "Lines"): a paragraph break is U+2029,
  /// a line break U+2028, no other control character, the spaces around a
  /// break dropped. A title leads, as its own paragraph.
  static String _words(String title, String content) {
    String clean(String s) => s
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(RegExp(r'\n{2,}'), '\u2029')
        .replaceAll('\n', '\u2028')
        .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f\t]'), ' ')
        .replaceAllMapped(RegExp(' *([\u2028\u2029]) *'), (m) => m[1]!)
        .trim();
    final t = clean(title), c = clean(content);
    if (t.isEmpty) return c;
    if (c.isEmpty) return t;
    return '$t\u2029$c';
  }

  /// `m:` back to LXMF text.
  static String _lines(String m) =>
      m.replaceAll('\u2029', '\n\n').replaceAll('\u2028', '\n');

  static String _iso(double ts) {
    final t = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(),
            isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}_'
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}
