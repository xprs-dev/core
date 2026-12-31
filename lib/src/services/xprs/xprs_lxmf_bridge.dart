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
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../bridges/xprs_account.dart';
import '../log_service.dart';
import '../people/xprs_people.dart';
import 'xprs_file_lift.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

/// What we know of one LXMF delivery address.
class LxmfPeer {
  LxmfPeer(this.address, this.publicKey, this.name, {this.stampCost = 0});

  /// The stamp cost their announce asks of a message to them (0: none).
  final int stampCost;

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

class XprsLxmfBridge extends XprsAccount {
  XprsLxmfBridge({this.heardCap = 4096, this.idCap = 4096});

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
  /// [fields] are LXMF's (a reply, a reaction); [onHash] is told the LXMF
  /// message hash once it is made, so a later reply to it can be matched.
  Future<bool> Function(String addressHex, String content,
          Map<int, Object?>? fields, void Function(Uint8List hash) onHash,
          int stampCost)
      sendLxmf = (_, _, _, _, _) async => false;

  /// The tick: XprsOutbox.noteReceipt(id, state: 'ack', peer:).
  void Function(String id, String peer) delivered = (_, _) {};

  @override
  String get network => 'lxmf';

  /// LXMF encrypts end to end.
  @override
  bool get seals => true;

  @override
  bool send(XprsPacket p, String id, {required String text, String replyTo = ''}) {
    unawaited(sendPacket(p['d'] ?? '', p, id));
    return true;
  }

  int translatedIn = 0, sentOut = 0, deliveredOut = 0, noAddress = 0;
  int reactionsIn = 0, unmatched = 0, notCarried = 0, leftWithNode = 0;

  /// LXMF field ids (LXMF.py).
  static const int fieldReplyTo = 0x30;
  static const int fieldReaction = 0x40;
  static const int reactionTo = 0x00;
  static const int reactionContent = 0x01;

  /// What a like is on LXMF: a reaction of one emoji.
  static const String likeEmoji = '\u{1F44D}';

  /// LXMF message hash (hex) <-> XPRS identifier, both ways, for replies and
  /// reactions. In memory and bounded: after a restart a reply to an older
  /// message arrives as a plain message, nothing is lost.
  final int idCap;
  final LinkedHashMap<String, String> _xidOf = LinkedHashMap();
  final Map<String, String> _lxOf = {};

  /// Who of this station's visitors wrote to an LXMF address last: their
  /// reply is addressed to them. In memory, bounded like [_heard]; after a
  /// restart a reply comes to the station itself.
  final LinkedHashMap<String, String> _writer = LinkedHashMap();

  /// Propagation nodes heard announcing (lxmf.propagation), by destination:
  /// where a message for somebody away is left (app/docs/lxmf.md 4). In
  /// memory and bounded; a node that announces itself disabled is dropped.
  final LinkedHashMap<String, LxmfNode> _nodes = LinkedHashMap();
  static const int nodeCap = 64;

  void noteNode(Uint8List dest, Uint8List publicKey, Uint8List appData,
      {int hops = 0}) {
    if (dest.length != 16 || publicKey.length != 64) return;
    final h = _hex(dest);
    LxmfPropAnnounce? a;
    try {
      a = LxmfPropAnnounce.parse(msgpackDecode(appData));
    } catch (_) {}
    final known = _nodes.remove(h) != null;
    if (a == null || !a.enabled) return;
    if (!known) {
      LogService.instance.add('LXMF: propagation node ${a.name.isEmpty ? h.substring(0, 8) : a.name} '
          'heard ($hops hops, stamp cost ${a.stampCost})');
    }
    final node = _nodes[h] = LxmfNode(Uint8List.fromList(dest),
        Uint8List.fromList(publicKey), a.stampCost.ceil(), hops, a.name);
    if (!known) onNodeHeard?.call(node);
    while (_nodes.length > nodeCap) {
      _nodes.remove(_nodes.keys.first);
    }
  }

  /// Messages from senders whose key we do not have yet, by sender address:
  /// verified and handed to [deliverVerified] when their announce arrives.
  /// Bounded both ways; the oldest sender goes first.
  final LinkedHashMap<String, List<LxmfMessage>> _unverified = LinkedHashMap();
  static const int unverifiedSenders = 64, unverifiedEach = 8;
  int heldUnverified = 0, releasedVerified = 0, forgedHeld = 0;

  /// Where a held message goes once it verifies (the router's onMessage).
  void Function(LxmfMessage m) deliverVerified = (_) {};

  void holdUnverified(LxmfMessage m) {
    final h = _hex(m.sourceHash);
    final list = _unverified.remove(h) ?? <LxmfMessage>[];
    if (list.any((x) => _hex(x.hash) == _hex(m.hash))) {
      _unverified[h] = list;
      return;
    }
    list.add(m);
    if (list.length > unverifiedEach) list.removeAt(0);
    _unverified[h] = list;
    heldUnverified++;
    while (_unverified.length > unverifiedSenders) {
      _unverified.remove(_unverified.keys.first);
    }
  }

  Future<void> _release(List<LxmfMessage> held, Uint8List publicKey) async {
    final id = RnsIdentity.fromPublicKey(publicKey);
    for (final m in held) {
      if (await m.verify(id)) {
        releasedVerified++;
        deliverVerified(m);
      } else {
        forgedHeld++;
      }
    }
  }

  /// Told when a propagation node is heard for the first time (mail for us
  /// may be waiting there).
  void Function(LxmfNode node)? onNodeHeard;

  /// The [n] nearest nodes, never [except] (our own): where mail left for
  /// us by an LXMF client is most likely (each sender picks its own node).
  List<LxmfNode> nearestNodes({List<int>? except, int n = 3}) {
    final skip = except == null ? null : _hex(except);
    final all = [for (final x in _nodes.values) if (x.destHex != skip) x]
      ..sort((a, b) => a.hops.compareTo(b.hops));
    return all.take(n).toList();
  }

  /// The node to leave a message with: the fewest hops away, the most
  /// recently heard among those; never [except] (our own).
  LxmfNode? nodeFor({List<int>? except}) {
    final skip = except == null ? null : _hex(except);
    LxmfNode? best;
    for (final n in _nodes.values) {
      if (n.destHex == skip) continue;
      if (best == null || n.hops <= best.hops) best = n;
    }
    return best;
  }

  /// Addresses this bridge wrote to: LXMF clients, never an XPRS install,
  /// so they get LXMF's own single-packet form. Bounded by [_heard]'s cap.
  final Set<String> _standard = {};

  /// [address] reads LXMF's single-packet form (we wrote to it as an LX…).
  bool sendsStandard(List<int> address) =>
      _standard.isNotEmpty && _standard.contains(_hex(address));

  void _setWriter(String addrHex, String call) {
    _writer.remove(addrHex);
    _writer[addrHex] = call;
    while (_writer.length > heardCap) {
      _writer.remove(_writer.keys.first);
    }
  }

  void _link(List<int> lxHash, String xid) {
    final h = _hex(lxHash);
    _xidOf.remove(h);
    _xidOf[h] = xid;
    _lxOf[xid] = h;
    while (_xidOf.length > idCap) {
      final old = _xidOf.keys.first;
      final x = _xidOf.remove(old);
      if (x != null && _lxOf[x] == old) _lxOf.remove(x);
    }
  }

  String? _xidFor(Object? lxHash) {
    final b = _bytes(lxHash);
    return b == null ? null : _xidOf[_hex(b)];
  }

  static Uint8List? _bytes(Object? v) {
    if (v is Uint8List) return v;
    if (v is List<int>) return Uint8List.fromList(v);
    if (v is String) return Uint8List.fromList(utf8.encode(v));
    return null;
  }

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
  void noteAnnounce(Uint8List address, Uint8List publicKey, String name,
      {Uint8List? appData}) {
    if (address.length != 16 || publicKey.length != 64) return;
    final peer = LxmfPeer(Uint8List.fromList(address),
        Uint8List.fromList(publicKey), name,
        stampCost: appData == null ? 0 : stampCostOf(appData));
    final waiting = _unverified.remove(_hex(address));
    if (waiting != null) unawaited(_release(waiting, peer.publicKey!));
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

  /// The stamp cost in an `lxmf.delivery` announce's app data (msgpack
  /// `[name, cost]`), 0 when it asks for none or is not that shape. Capped:
  /// a cost past [maxStampCost] is a request nobody's phone can meet, and
  /// the message goes unstamped rather than not at all.
  static int stampCostOf(Uint8List appData) {
    try {
      final v = msgpackDecode(appData);
      if (v is List && v.length >= 2 && v[1] is int) {
        final c = v[1] as int;
        return c > 0 && c <= maxStampCost ? c : 0;
      }
    } catch (_) {}
    return 0;
  }

  static const int maxStampCost = 24;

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
    Map<Object?, Object?> fields = const {},
  }) {
    if (source.length != 16) return null;
    final short = shortName(source);
    final ah = _hex(source);
    final self = _writer[ah] ?? selfFor(short);
    if (self.isEmpty) return null;
    final via = gateway();
    final XprsPacket p;
    final reaction = fields[fieldReaction];
    if (reaction is Map) {
      // A reaction (any emoji) is a like (XPRS.md 7.5), on a message both
      // sides know; one we cannot match says nothing we could show.
      final to = _xidFor(reaction[reactionTo]);
      if (to == null) {
        unmatched++;
        return null;
      }
      p = XprsPacket.of({
        't': 'reaction',
        'f': short,
        'd': self,
        'r': to,
        'add': 'like',
        'ts': _iso(timestamp),
        'zmid': _hex(hash.sublist(0, 8)),
        if (via.isNotEmpty) 'via': via,
      });
      reactionsIn++;
    } else {
      final words = _words(title, content);
      if (words.isEmpty) return null;
      final parent = fields.containsKey(fieldReplyTo)
          ? _xidFor(fields[fieldReplyTo])
          : null;
      p = XprsPacket.of({
        't': 'message',
        'f': short,
        'd': self,
        'ts': _iso(timestamp),
        if (parent != null) 'r': parent,
        // The other network's own identifier (9.11.5): a copy fetched from
        // a propagation node and one delivered directly are one message.
        'zmid': _hex(hash.sublist(0, 8)),
        'm': words,
        if (via.isNotEmpty) 'via': via,
      });
      translatedIn++;
    }
    _keep(_heard[ah] ?? LxmfPeer(Uint8List.fromList(source), null, ''));
    _link(hash, xprsIdentifier(p));
    final wire = p.encode();
    toDoor(ah, Uint8List.fromList(utf8.encode(wire)));
    return wire;
  }

  /// Send packet [p] (identifier [id]) of ours to [call] as LXMF: a
  /// message as its words (a reply with LXMF's reply field when the parent
  /// is known), a like as a reaction. A withdrawal, an edit and the other
  /// reactions have no LXMF form and stay here. False when nothing went.
  Future<bool> sendPacket(String call, XprsPacket p, String id) async {
    final to = call.trim().toUpperCase();
    String content;
    Map<int, Object?>? fields;
    final parent = _lxOf[(p['r'] ?? '').trim().toLowerCase()];
    if (p.type == 'message' && !p.has('remove') && !p.has('edit')) {
      content = _lines(p['m'] ?? '');
      if (parent != null) fields = {fieldReplyTo: _unhex(parent)};
    } else if (p.type == 'reaction' && p['add'] == 'like' && parent != null) {
      content = '';
      fields = {
        fieldReaction: {
          reactionTo: _unhex(parent),
          reactionContent: Uint8List.fromList(utf8.encode(likeEmoji)),
        },
      };
    } else {
      notCarried++;
      LogService.instance.add('LXMF: ${p.type} to $to has no LXMF form, '
          'kept here only');
      return false;
    }
    // Somebody else's words through this station (a visitor of its page):
    // the LXMF person sees one address, this station's, so the words say
    // who wrote them, and their reply goes back to that writer.
    final from = (p['f'] ?? '').trim().toUpperCase().split('-').first;
    final self = selfFor(to).split('-').first;
    final visitor = from.isNotEmpty && self.isNotEmpty && from != self;
    if (visitor && content.isNotEmpty) content = '$from: $content';
    final peer = peerFor(to);
    if (peer == null) {
      noAddress++;
      LogService.instance.add('LXMF: no address known for $to yet');
      return false;
    }
    _keep(peer);
    _standard.add(peer.addressHex);
    if (_standard.length > heardCap) _standard.remove(_standard.first);
    if (visitor) _setWriter(peer.addressHex, from);
    sentOut++;
    final ok = await sendLxmf(peer.addressHex, content, fields,
        (h) => _link(h, id), peer.stampCost);
    if (ok) {
      deliveredOut++;
      delivered(id, to);
    }
    return true;
  }

  Map<String, Object> stats() => {
        'heard': _heard.length,
        'in': translatedIn,
        'out': sentOut,
        'delivered': deliveredOut,
        'noAddress': noAddress,
        'reactionsIn': reactionsIn,
        'unmatched': unmatched,
        'notCarried': notCarried,
        'nodes': _nodes.length,
        'leftWithNode': leftWithNode,
        'heldUnverified': heldUnverified,
        'releasedVerified': releasedVerified,
        'forgedHeld': forgedHeld,
      };

  /// Another network's text as `m:` and back (XPRS.md 7.6 "Lines"), for
  /// every bridge that carries words (bridges/telegram too).
  static String wordsOf(String text) => _words('', text);
  static String textOf(String m) => _lines(m);

  /// LXMF text as `m:` (XPRS.md 7.6 "Lines"): a paragraph break is U+2029,
  /// a line break U+2028, no other control character, the spaces around a
  /// break dropped. A title leads, as its own paragraph.
  static String _words(String title, String content) {
    final t = xprsWireLines(title), c = xprsWireLines(content);
    if (t.isEmpty) return c;
    if (c.isEmpty) return t;
    return '$t\u2029$c';
  }

  /// `m:` back to LXMF text.
  static String _lines(String m) => xprsTypedLines(m);

  static String _iso(double ts) {
    final t = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(),
            isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}_'
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

/// A propagation node heard announcing: its key, the stamp it asks for, how
/// far it is and its name.
class LxmfNode {
  LxmfNode(this.dest, this.publicKey, this.stampCost, this.hops, this.name);
  final Uint8List dest;
  final Uint8List publicKey;
  final int stampCost;
  final int hops;
  final String name;
  String get destHex => _hex(dest);
}
