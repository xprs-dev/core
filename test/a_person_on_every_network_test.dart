/// ONE PERSON, EVERY NETWORK. Read this before touching a bridge.
///
/// A person is an `X1`. A Meshtastic node, a MeshCore key, a Telegram account and
/// an issued callsign are identities OF that person (XPRS.md 6.3.3). So somebody
/// who writes on a mesh is looked up: account, then `X1`, then the identity they
/// have on the network the words go to. On APRS that is their issued callsign,
/// and with it they may speak there. Nobody types the `X1`, nobody chooses.
///
/// This was forgotten once (31 December 2026): the router refused every message
/// of a mesh "because nobody is proven there", although the person behind the
/// node was known and licensed. A bridge that refuses a network as such, and does
/// not ask whose account it is, is wrong, and this test says so.
///
/// Nothing is shortened here: statements signed by the person's key, packets as a
/// board writes them, the receive door, the index, the router, and a radio whose
/// frames become tones, FM and noise before a handheld reads them.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_nodes.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_xprs.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';
import 'package:xprs_core/src/services/radio/radio_capture.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/radio/simulated_air_io.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

import 'support/founded_group.dart' show TestPerson;

const _hz = 144800000;

/// A radio on the simulated air: what it is given goes out as samples, and what
/// others say is heard through the FM receiver and the modem.
class _OnAir implements RadioCapture {
  _OnAir(String dir) : _air = SimulatedAir(dir)..open();
  final SimulatedAir _air;
  final _rnd = math.Random(7);

  @override
  void send(Uint8List frame, String carrier, int hz) => _air.send(frame, carrier, hz);

  List<Uint8List> listen() {
    final got = <Uint8List>[];
    // Tuned a quarter of its rate below the channel, as FmReceiver reads it.
    for (final b in _air.heard(_hz - simulatedRate ~/ 4, simulatedRate, _rnd)) {
      final rx = FmReceiver(rate: simulatedRate, signed: false);
      final modem = PacketModem(got.add);
      for (var at = 0; at < b.length; at += 65536) {
        modem.take(rx.take(Uint8List.sublistView(b, at, math.min(at + 65536, b.length))));
      }
    }
    return got;
  }

  @override
  void stop() {}
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

/// A mesh as this test has it: simulated like the radio, so that what was heard on
/// one may be said on the other (words of a simulated radio reach nothing real).
class _Mesh extends XprsNodesNetwork {
  _Mesh(super.rules, {required super.station, required super.on, required super.air});
  @override
  bool get simulated => true;
}

void main() {
  const station = 'X3DCK0', operator = 'CT7ME', ham = 'CT2XYZ-9';
  late Directory dir;
  late _OnAir radio, handheld;
  late List<XprsPacket> toBoards;
  late XprsRouter router;
  final wasRouter = XprsRouter.instance;
  final radios = RadioService.instance;
  final wasOperator = radios.operatorCall, wasDeliver = radios.deliver;
  final wasResolver = XprsArchive.instance.keyResolver;
  final wasIdentity = XprsIngest.onIdentity, wasHeard = XprsIngest.onHeardAny;
  var zmid = 1;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('air_');
    radio = _OnAir(dir.path);
    handheld = _OnAir(dir.path);
    toBoards = [];
    final keys = <String, Uint8List>{};
    XprsArchive.instance.keyResolver = (c) => keys[NostrCrypto.bareCallsign(c)];
    XprsIngest.onIdentity = (c, hex) => keys[c] = Uint8List.fromList(
        [for (var i = 0; i < 64; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
    PacketGateway.debugReset();
    router = XprsRouter.instance = XprsRouter(
        // Nobody else is reached: this station has what it heard, and no hub.
        index: XprsIndex(askClaims: (_, _) async => false, askKeys: (_) async => false))
      ..station = (() => station)
      ..join(XprsAsNetwork(station: () => station, deliver: (_, _) {}));
    for (final n in ['meshtastic', 'meshcore']) {
      router.join(_Mesh(xprsNetworkRules(n),
          station: () => station, on: () => true, air: (w) => toBoards.add(XprsPacket.parse(w)!)));
    }
    XprsIngest.onHeardAny = router.overheard;
    radios
      ..operatorCall = (() => operator)
      ..deliver = ((_, _, _) {})
      ..debugCapture = radio
      ..joinRouter();
    radios.set({'radio': radios.debugAdd('air', simulated: true), 'use': 'licensed'});
  });

  tearDown(() {
    radios
      ..debugRemove('air')
      ..debugCapture = null
      ..operatorCall = wasOperator
      ..deliver = wasDeliver;
    XprsIngest.onHeardAny = wasHeard;
    XprsIngest.onIdentity = wasIdentity;
    XprsArchive.instance.keyResolver = wasResolver;
    XprsRouter.instance = wasRouter;
    dir.deleteSync(recursive: true);
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

  /// A packet off the LAN, through the one door.
  Future<void> door(String wire) async {
    PacketGateway.instance.receive(Uint8List.fromList(utf8.encode(wire)), bearer: 'lan', lane: RxLane.datagram);
    await settle();
  }

  /// What a board writes of what it heard on its mesh (XPRS.md 9.11.5).
  Future<void> board(String node, String m, {String d = ''}) => door(
      't:message f:$node ${d.isEmpty ? '' : 'd:$d '}ts:${xprsNowTs()} scope:regional zmid:00${zmid++} m:$m via:X3BRD0');
  Future<void> named(String node, String nick) =>
      door('t:identity f:$node ts:${xprsNowTs()} scope:regional nick:$nick zmid:00${zmid++} via:X3BRD0');

  /// The radio amateur with a handheld says [info]; the station hears it.
  Future<void> amateurSays(String info) async {
    handheld.send(Ax25Frame(ham, 'APRS', const ['WIDE1-1'], Uint8List.fromList(utf8.encode(info))).encode(), 'ax25', _hz);
    for (final f in radio.listen()) {
      radios.hear('air', f, hz: _hz);
    }
    await settle();
  }

  /// What the handheld shows, without acknowledgements.
  List<String> amateurReads() => [
        for (final f in handheld.listen())
          if (!Ax25Frame.parse(f)!.text.contains(':ack')) Ax25Frame.parse(f)!.text,
      ];

  /// A person: their key, their `X1`, and what they say of themselves, signed.
  Future<String> person({required String idtype, required String node, String licence = ''}) async {
    final p = TestPerson('');
    final x1 = 'X1${NostrKeyGenerator.deriveStationCallsign(p.npub).trim().toUpperCase().substring(2)}';
    Future<void> bind(String call) => door(p.sign('t:identity f:$call ts:${xprsNowTs()} k:${p.npub}').encode());
    Future<void> state(String type, String value) => door(XprsPublisher.composeIdentityStatement(
        call: x1, idtype: type, values: [value], ts: xprsNowTs(), signingKey: p.d)!);
    await bind(x1);
    if (licence.isNotEmpty) {
      await bind(licence);
      await state('licence', licence);
    }
    await state(idtype, node);
    return x1;
  }

  for (final (net, node, licence) in [
    ('meshtastic', 'MTA1B2C3D4', 'CT1ABC'),
    ('meshcore', 'MC5F0E1A22', 'CT3DEF'),
  ]) {
    final network = xprsNetworkRules(net).name;

    test('$network: a node, the X1 behind it, the callsign of that X1, APRS, and all the way back', () async {
      final x1 = await person(idtype: net, node: node, licence: licence);
      await named(node, 'Max-$x1');
      await amateurSays(':CQ       :good morning');
      expect(router.index.known(net, node).call, '', reason: 'nobody was asked yet');

      // From the mesh. Only the node wrote; nobody said an X1 or a callsign.
      await board(node, '@$ham are you at the harbour?');
      final heard = amateurReads().single;
      expect(heard, startsWith('}$licence>'), reason: 'the author is the person, under the callsign they hold');
      expect(heard, contains(',$operator*::$ham :are you at the harbour?'), reason: 'and the operator answers for it');
      expect(router.index.known(net, node).call, x1);

      // The amateur answers that callsign; the person reads it on their mesh.
      await amateurSays(':${licence.padRight(9)}:yes, by the blue boat{4');
      expect((toBoards.single['d'], toBoards.single['m']), (node, '$ham (APRS): yes, by the blue boat'));

      // And they go on talking, each on their own network.
      amateurReads();
      await board(node, 'wait there', d: station);
      expect(amateurReads().single, startsWith('}$licence>'));
      await amateurSays(':${licence.padRight(9)}:will do{5');
      expect(toBoards.last['m'], '$ham (APRS): will do');
      expect(toBoards, hasLength(2), reason: 'nothing was refused on the way');
    });
  }

  test('what a simulated radio heard reaches no real mesh', () async {
    router.join(XprsNodesNetwork(xprsNetworkRules('meshtastic'),
        station: () => station, on: () => true, air: (w) => toBoards.add(XprsPacket.parse(w)!)));
    final x1 = await person(idtype: 'meshtastic', node: 'MT00000005', licence: 'CT5GHI');
    await named('MT00000005', x1);
    await amateurSays(':CQ       :good morning');
    await board('MT00000005', '@$ham hello');
    expect(amateurReads(), hasLength(1));
    await amateurSays(':CT5GHI   :hello{9');
    expect(toBoards, isEmpty);
  });

  test('a node of nobody does not speak on APRS, and is told what to do', () async {
    await amateurSays(':CQ       :good morning');
    await board('MT00000001', '@$ham hello');
    expect(amateurReads(), isEmpty);
    expect(toBoards.single['d'], 'MT00000001');
    expect(toBoards.single['m'], contains('XPRS profile'));
  });

  test('saying that a node is yours does not make it so: the node has to name you', () async {
    final forger = await person(idtype: 'meshtastic', node: 'MT00000002', licence: 'CT9BAD');
    await named('MT00000002', 'Ana');
    await amateurSays(':CQ       :good morning');
    await board('MT00000002', '@$ham hello');
    expect(amateurReads(), isEmpty);
    // Nor does a node that names somebody who never stated it.
    await named('MT00000003', 'Max-$forger');
    await board('MT00000003', '@$ham hello');
    expect(amateurReads(), isEmpty);
  });

  test('a person with no issued callsign is not on APRS, and reads why', () async {
    final x1 = await person(idtype: 'meshtastic', node: 'MT00000004');
    await named('MT00000004', x1);
    await amateurSays(':CQ       :good morning');
    await board('MT00000004', '@$ham hello');
    expect(amateurReads(), isEmpty);
    expect(toBoards.single['m'], contains('no licensed callsign'));
  });
}
