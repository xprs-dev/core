// People on LXMF in XPRS conversations (app/docs/lxmf.md 1 and 4).
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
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
  final sent = <(String, String)>[];
  final ticks = <(String, String)>[];
  var deliver = true;

  setUp(() async {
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
      ..sendLxmf = ((a, c) async {
        sent.add((a, c));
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

  test('sending: to the full address, line breaks back, the tick on proof',
      () async {
    bridge.noteAnnounce(addr, alice.getPublicKey(), 'Alice');
    expect(await bridge.send(short(), 'one\u2028two\u2029three', 'abc123'),
        isTrue);
    expect(sent.single, (_hex(addr), 'one\ntwo\n\nthree'));
    expect(ticks.single, ('abc123', short()));

    deliver = false;
    await bridge.send(short(), 'again', 'def456');
    expect(ticks, hasLength(1), reason: 'no proof, no tick');
  });

  test('a name nobody announced sends nothing', () async {
    expect(await bridge.send('LX00000000', 'hi', 'abc123'), isFalse);
    expect(sent, isEmpty);
    expect(bridge.noAddress, 1);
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
