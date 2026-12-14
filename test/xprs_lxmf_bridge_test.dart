// People on LXMF in XPRS conversations (app/docs/lxmf.md 1 and 4).
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_lxmf_bridge.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  late XprsLxmfBridge bridge;
  late RnsIdentity alice;
  late Uint8List addr;
  final door = <(String, String)>[];
  final sent = <(String, String, Map<int, Object?>?)>[];
  final costs = <int>[];
  var nextHash = 0;
  final ticks = <(String, String)>[];
  var deliver = true;

  setUp(() async {
    nextHash = 0;
    costs.clear();
    door.clear();
    sent.clear();
    ticks.clear();
    deliver = true;
    alice = await RnsIdentity.generate();
    addr = RnsDestination.hash(alice, kLxmfApp, kLxmfDeliveryAspects);
    bridge = XprsLxmfBridge(heardCap: 8)
      ..selfFor = ((_) => 'X1TEST')
      ..gateway = (() => 'X3GATE')
      ..toDoor = ((from, w) => door.add((from, utf8.decode(w))))
      ..sendLxmf = ((a, c, f, onHash, cost) async {
        sent.add((a, c, f));
        costs.add(cost);
        onHash(Uint8List(32)..fillRange(0, 32, 0xa0 + nextHash++));
        return deliver;
      })
      ..delivered = ((id, peer) => ticks.add((id, peer)));
  });

  String short() => XprsLxmfBridge.shortName(addr);

  test('LX names: two letters and eight digits, another network', () {
    expect(short(), matches(RegExp(r'^LX[0-9A-F]{8}$')));
    expect(short().substring(2), _hex(addr.sublist(0, 4)).toUpperCase());
    expect(XprsLxmfBridge.isLx(short()), isTrue);
    expect(XprsLxmfBridge.isLx('LX12345'), isFalse);
    expect(xprsNetworkOf(short()), 'lxmf');
    expect(xprsKindOf(short()), XprsKind.foreign);
    expect(xprsAddressKind(short()), 'foreign:lxmf');
  });

  test('a message from a person comes in as t:message from LX…', () {
    final w = bridge.inbound(
      source: addr,
      title: '',
      content: 'hello there\nsecond line\n\nnew paragraph',
      timestamp: 1797245132.4,
      hash: Uint8List.fromList(List.generate(32, (i) => i)),
    )!;
    final p = XprsPacket.parse(w)!;
    expect(p['t'], 'message');
    expect(p['f'], short());
    expect(p['d'], 'X1TEST');
    expect(p['via'], 'X3GATE');
    expect(p['zmid'], '0001020304050607');
    expect(p['m'], 'hello there\u2028second line\u2029new paragraph');
    expect(p.has('sig'), isFalse, reason: 'unsigned, 9.11.5');
    expect(door.single.$1, _hex(addr));
    expect(door.single.$2, w);
    // The same LXMF message twice is the same packet (one identifier).
    final again = bridge.inbound(
      source: addr,
      title: '',
      content: 'hello there\nsecond line\n\nnew paragraph',
      timestamp: 1797245132.4,
      hash: Uint8List.fromList(List.generate(32, (i) => i)),
    );
    expect(again, w);
  });

  test('a title leads as its own paragraph', () {
    final w = bridge.inbound(
        source: addr,
        title: 'Subject',
        content: 'body',
        timestamp: 1,
        hash: Uint8List(32))!;
    expect(XprsPacket.parse(w)!['m'], 'Subject\u2029body');
  });

  test('announces are kept in memory; a record only once a message went',
      () {
    final holder = XprsPeople.unclaimed(XprsIdType.lxmf, _hex(addr));
    XprsPeople.instance.forget(holder);
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    expect(XprsPeople.instance.of(holder), isEmpty);
    expect(bridge.peerFor(short())?.addressHex, _hex(addr));

    bridge.inbound(
        source: addr,
        title: '',
        content: 'hi',
        timestamp: 1,
        hash: Uint8List(32));
    expect(XprsPeople.instance.valuesOf(holder, XprsIdType.lxmf), [_hex(addr)]);
    expect(XprsPeople.instance.valuesOf(holder, XprsIdType.lxshort), [short()]);
    expect(XprsPeople.instance.valuesOf(holder, XprsIdType.rnskey),
        [_hex(alice.getPublicKey())]);
    expect(XprsPeople.instance.valuesOf(holder, XprsIdType.name), ['Alice']);
  });

  test('after a restart the kept key still names the device', () async {
    final holder = XprsPeople.unclaimed(XprsIdType.lxmf, _hex(addr));
    XprsPeople.instance.forget(holder);
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    bridge.inbound(
        source: addr, title: '', content: 'hi', timestamp: 1, hash: Uint8List(32));
    // A fresh bridge: nothing announced in memory, only people.zx.
    final cold = XprsLxmfBridge();
    final id = cold.identityFor(addr)!;
    expect(id.getPublicKey(), alice.getPublicKey());
    expect(cold.peerFor(short())?.addressHex, _hex(addr));
    // A key that does not make the address is not taken.
    final eve = await RnsIdentity.generate();
    XprsPeople.instance.note(holder, XprsIdType.rnskey, _hex(eve.getPublicKey()),
        evidence: XprsIdEvidence.derived);
    expect(cold.identityFor(addr), isNull);
  });

  XprsPacket ours(Map<String, String> f) => XprsPacket.of(
      {'t': 'message', 'f': 'X1TEST', 'd': short(), 'ts': '2026-12-14_12:00:00', ...f});

  test('sending: to the full address, line breaks back, the tick on proof',
      () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    final p = ours({'m': 'one two three'});
    expect(await bridge.sendPacket(short(), p, 'abc123'), isTrue);
    expect(sent.single.$1, _hex(addr));
    expect(sent.single.$2, 'one\ntwo\n\nthree');
    expect(sent.single.$3, isNull);
    expect(ticks.single, ('abc123', short()));

    deliver = false;
    await bridge.sendPacket(short(), ours({'m': 'again'}), 'def456');
    expect(ticks, hasLength(1), reason: 'no proof, no tick');
  });

  test('a name nobody announced sends nothing', () async {
    expect(await bridge.sendPacket('LX00000000', ours({'m': 'hi'}), 'abc123'),
        isFalse);
    expect(sent, isEmpty);
    expect(bridge.noAddress, 1);
  });

  test('replies both ways: LXMF reply_to <-> r:', () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    // Theirs, then our reply to it carries their LXMF hash.
    final theirHash = Uint8List(32)..fillRange(0, 32, 7);
    final w = bridge.inbound(
        source: addr, title: '', content: 'question?', timestamp: 10,
        hash: theirHash)!;
    final theirId = xprsIdentifier(XprsPacket.parse(w)!);
    await bridge.sendPacket(short(), ours({'r': theirId, 'm': 'answer'}), 'aaa111');
    expect(sent.single.$3, {XprsLxmfBridge.fieldReplyTo: theirHash});
    // Their reply to ours names the hash we made: it comes in as r:aaa111.
    final ourHash = Uint8List(32)..fillRange(0, 32, 0xa0);
    final r = XprsPacket.parse(bridge.inbound(
        source: addr, title: '', content: 'thanks', timestamp: 11,
        hash: Uint8List(32)..fillRange(0, 32, 8),
        fields: {XprsLxmfBridge.fieldReplyTo: ourHash})!)!;
    expect(r['r'], 'aaa111');
  });

  test('reactions both ways: an emoji is a like, a like is an emoji', () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    await bridge.sendPacket(short(), ours({'m': 'look'}), 'bbb222');
    final ourHash = Uint8List(32)..fillRange(0, 32, 0xa0);
    final w = bridge.inbound(
        source: addr, title: '', content: '', timestamp: 12,
        hash: Uint8List(32)..fillRange(0, 32, 9),
        fields: {
          XprsLxmfBridge.fieldReaction: {
            XprsLxmfBridge.reactionTo: ourHash,
            XprsLxmfBridge.reactionContent: utf8.encode('❤'),
          },
        })!;
    final p = XprsPacket.parse(w)!;
    expect(p['t'], 'reaction');
    expect(p['r'], 'bbb222');
    expect(p['add'], 'like');
    expect(p.has('m'), isFalse);

    // Ours on their message.
    final theirHash = Uint8List(32)..fillRange(0, 32, 5);
    final m = bridge.inbound(
        source: addr, title: '', content: 'news', timestamp: 13, hash: theirHash)!;
    final theirId = xprsIdentifier(XprsPacket.parse(m)!);
    sent.clear();
    final like = XprsPacket.of({'t': 'reaction', 'f': 'X1TEST', 'd': short(),
        'r': theirId, 'add': 'like'});
    expect(await bridge.sendPacket(short(), like, 'ccc333'), isTrue);
    final f = sent.single.$3![XprsLxmfBridge.fieldReaction] as Map;
    expect(f[XprsLxmfBridge.reactionTo], theirHash);
    expect(utf8.decode(f[XprsLxmfBridge.reactionContent] as List<int>),
        XprsLxmfBridge.likeEmoji);
  });

  test('what LXMF has no form for stays here', () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    expect(await bridge.sendPacket(short(),
        ours({'r': 'abc123', 'remove': 'message'}), 'ddd444'), isFalse);
    final unlike = XprsPacket.of({'t': 'reaction', 'f': 'X1TEST', 'd': short(),
        'r': 'abc123', 'remove': 'like'});
    expect(await bridge.sendPacket(short(), unlike, 'eee555'), isFalse);
    expect(sent, isEmpty);
    // A reaction to a message we cannot match is dropped, not shown.
    expect(bridge.inbound(source: addr, title: '', content: '', timestamp: 1,
        hash: Uint8List(32), fields: {
          XprsLxmfBridge.fieldReaction: {XprsLxmfBridge.reactionTo: Uint8List(32)},
        }), isNull);
    expect(bridge.unmatched, 1);
  });

  test('the stamp cost their announce asks for goes with the message',
      () async {
    final ad = msgpackEncode(['Alice', 12]);
    expect(XprsLxmfBridge.stampCostOf(ad), 12);
    expect(XprsLxmfBridge.stampCostOf(msgpackEncode(['Alice', null])), 0);
    expect(XprsLxmfBridge.stampCostOf(msgpackEncode(['Alice', 99])), 0);
    expect(XprsLxmfBridge.stampCostOf(Uint8List.fromList(utf8.encode('raw'))), 0);
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice', appData: ad);
    await bridge.sendPacket(short(), ours({'m': 'hi'}), 'fff666');
    expect(costs.single, 12);
  });

  test('a visitor of this station: words say who, the reply goes to them',
      () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    final v = XprsPacket.of({'t': 'message', 'f': 'X1VISIT', 'd': short(),
        'ts': '2026-12-14_12:00:00', 'm': 'hello from the page'});
    await bridge.sendPacket(short(), v, 'abc999');
    expect(sent.single.$2, 'X1VISIT: hello from the page');
    final r = XprsPacket.parse(bridge.inbound(source: addr, title: '',
        content: 'hi visitor', timestamp: 20, hash: Uint8List(32)..[0] = 3)!)!;
    expect(r['d'], 'X1VISIT');
    // Ours are sent as they are.
    sent.clear();
    await bridge.sendPacket(short(), ours({'m': 'plain'}), 'abc998');
    expect(sent.single.$2, 'plain');
  });

  test('propagation nodes: the nearest one, never our own, a disabled one gone',
      () async {
    Future<(Uint8List, Uint8List, Uint8List)> node(String name,
        {bool on = true}) async {
      final id = await RnsIdentity.generate();
      final n = LxmfPropagationNode(
          identity: id, store: LxmfMemoryPropagationStore(), name: name);
      return (n.destHash, id.getPublicKey(), n.appData(enabled: on));
    }

    final far = await node('far');
    final near = await node('near');
    final ours = await node('ours');
    bridge.noteNode(far.$1, far.$2, far.$3, hops: 4);
    bridge.noteNode(near.$1, near.$2, near.$3, hops: 1);
    bridge.noteNode(ours.$1, ours.$2, ours.$3, hops: 0);
    expect(bridge.nodeFor(except: ours.$1)!.name, 'near');
    expect(bridge.nodeFor(except: ours.$1)!.stampCost, 16);
    final off = await node('near', on: false);
    bridge.noteNode(near.$1, near.$2, off.$3, hops: 1);
    expect(bridge.nodeFor(except: ours.$1)!.name, 'far');
  });

  test('a message from an unknown sender is held until their key is heard',
      () async {
    final out = <LxmfMessage>[];
    bridge.deliverVerified = out.add;
    final me = await RnsIdentity.generate();
    final to = RnsDestination.hash(me, kLxmfApp, kLxmfDeliveryAspects);
    final m = await LxmfMessage.create(
        destinationHash: to, source: alice, content: 'from the node');
    bridge.holdUnverified(m);
    bridge.holdUnverified(m); // the same message twice is held once
    expect(out, isEmpty);
    // Somebody else's key announced for that address verifies nothing.
    final mallory = await RnsIdentity.generate();
    final forged = await LxmfMessage.create(
        destinationHash: to, source: mallory, content: 'not alice');
    bridge.holdUnverified(LxmfMessage.unpack(Uint8List.fromList(
        [...forged.packed.sublist(0, 16), ...addr, ...forged.packed.sublist(32)]))!);
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(out.map((x) => x.contentString), ['from the node']);
    expect(bridge.forgedHeld, 1);
  });

  test('the announce table is bounded', () async {
    for (var i = 0; i < 20; i++) {
      final id = await RnsIdentity.generate();
      bridge.noteAnnounce(
          RnsDestination.hash(id, kLxmfApp, kLxmfDeliveryAspects),
          id.getPublicKey(),
          'n$i');
    }
    expect(bridge.stats()['heard'], 8);
  });
}
