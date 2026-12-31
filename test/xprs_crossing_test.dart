// Words that name somebody of another network, from the packet as it came through
// the door to what is said there, and the answer back (XPRS.md 9.11.5).
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/bridge_identities.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_nodes.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_xprs.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_origin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

/// Amateur radio as a radio here would take part in it: who was heard, by name.
class _Ham extends XprsNetwork {
  final said = <String>[];
  @override
  XprsNetworkRules get rules => xprsNetworkRules('aprs');
  @override
  bool open({required bool own}) => true;
  @override
  bool simulated = false;
  @override
  ({String to, String text})? addressed(String words, {String replyTo = ''}) =>
      words.startsWith('@CT2XYZ-9 ') ? (to: 'CT2XYZ-9', text: words.substring(10)) : null;
  @override
  bool say(XprsCrossing c) {
    said.add('${c.as} > ${c.to}: ${c.words.text}');
    return true;
  }
}

const _npub = 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f';
const _mt = 'MT0C39F654', _mc = 'MC5F0E1A22', _us = 'X3DCK0';

void main() {
  late XprsRouter r;
  late XprsPeople people;
  late _Ham ham;
  late List<XprsPacket> air;
  var on = true, zmid = 100;
  final npub = NostrKeyGenerator.generateKeyPair().npub;
  final x1 = 'X1${NostrKeyGenerator.deriveStationCallsign(npub).trim().toUpperCase().substring(2)}';

  XprsNodesNetwork nodes(String id, String heard) => XprsNodesNetwork(xprsNetworkRules(id),
      station: () => _us, on: () => on, air: (w) => air.add(XprsPacket.parse(w)!), heard: (c) => c == heard);

  setUp(() {
    on = true;
    air = [];
    ham = _Ham();
    people = XprsPeople.debugFresh();
    r = XprsRouter(index: XprsIndex(people: people, askClaims: (_, _) async => false, askKeys: (_) async => false))
      ..station = (() => _us)
      ..join(XprsAsNetwork(station: () => _us, deliver: (_, _) {}))
      ..join(ham)
      ..join(nodes('meshtastic', _mt))
      ..join(nodes('meshcore', _mc));
  });

  Future<void> hears(Map<String, String> p, {String gateway = '', bool own = false}) async {
    r.overheard(XprsPacket.of({'t': 'message', 'ts': xprsNowTs(), ...p}), gateway: gateway, own: own);
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  Map<String, String> aprs(String m, {bool sim = false}) => {
        'f': 'CT1ABC-7', 'scope': 'regional', 'znet': 'aprs', 'link': 'vhf', if (sim) 'zsim': '1',
        'zmid': 'a1', 'm': m, 'via': 'X3OTHR',
      };

  test('from amateur radio to a node of a mesh, as words of this station', () async {
    await hears(aprs('@$_mt are you at the harbour?'));
    final p = air.single;
    expect((p['f'], p['d'], p['scope']), (_us, _mt, 'regional'));
    expect(p['m'], 'CT1ABC-7 (APRS): are you at the harbour?');
    expect(p.has('zmid') || p.has('znet') || p.has('via'), isFalse,
        reason: 'the boards refuse what a gateway wrote; this is a message of the station');
    // Their answer: nobody knows who that node is, so they are told what to do,
    // once.
    await hears({'f': _mt, 'd': _us, 'scope': 'regional', 'zmid': 'b2', 'm': 'yes', 'via': 'X3BRD0'});
    expect(ham.said, isEmpty);
    expect(air.last['d'], _mt);
    expect(air.last['m'], startsWith('Not sent to CT1ABC-7 on APRS. Add $_mt to your XPRS profile'));
    expect(utf8.encode(air.last.encode()).length + 65, lessThanOrEqualTo(250));
    await hears({'f': _mt, 'd': _us, 'scope': 'regional', 'zmid': 'b3', 'm': 'yes!', 'via': 'X3BRD0'});
    expect(air, hasLength(2));
    // Not mail for the owner of the station; what another node writes is.
    XprsPacket to(String f) => XprsPacket.of({'t': 'message', 'f': f, 'd': _us, 'ts': xprsNowTs(), 'zmid': 'z', 'm': 'yes', 'via': 'X3BRD0'});
    expect((r.isAnswer(to(_mt)), r.isAnswer(to('MTAAAAAAAA'))), (true, false));
  });

  test('from one mesh to another and back', () async {
    await hears({'f': _mc, 'scope': 'regional', 'zmid': 'c1', 'm': '@$_mt: hello', 'via': 'X3BRD0'});
    expect(air.single['m'], '$_mc (MeshCore): hello');
    await hears({'f': _mt, 'd': _us, 'scope': 'regional', 'zmid': 'c2', 'm': 'hello to you', 'via': 'X3BRD0'});
    expect((air.last['d'], air.last['m']), (_mc, '$_mt (Meshtastic): hello to you'));
    // Somebody else there who writes to the station is not in that conversation.
    await hears({'f': 'MTAAAAAAAA', 'd': _us, 'scope': 'regional', 'zmid': 'c3', 'm': 'who?', 'via': 'X3BRD0'});
    expect(air, hasLength(2));
  });

  test('not when it is switched off, not heard here, there already, simulated or old', () async {
    on = false;
    await hears(aprs('@$_mt hi'));
    on = true;
    await hears(aprs('@MTAAAAAAAA hi'));
    await hears(aprs('@$_mt hi', sim: true));
    await hears({...aprs('@$_mt hi'), 'ts': '2026-01-01_00:00:00'});
    await hears({...aprs('@$_mt hi'), 'scope': 'local'});
    // The boards put the Regional room there themselves.
    await hears({'f': 'X1QZ3N', 'scope': 'regional', 'm': '@$_mt hi', 'sig': 'a' * 60});
    // A mesh does not say into its own.
    await hears({'f': 'MTAAAAAAAA', 'scope': 'regional', 'zmid': 'd', 'm': '@$_mt hi', 'via': 'X3BRD0'});
    expect(air, isEmpty);
    await hears(aprs('@$_mt hi'));
    expect(air, hasLength(1));
  });

  /// The person: an `X1` that states its node and its issued callsign.
  void person({String licence = 'CT1ABC'}) {
    people
      ..note(npub, XprsIdType.callsign, x1, evidence: XprsIdEvidence.derived)
      ..claimCallsign(npub, x1)
      ..stated(npub, 'meshtastic', _mt, tsMs: 1);
    if (licence.isNotEmpty) {
      people
        ..stated(npub, XprsIdType.licence, licence, tsMs: 1)
        ..claimCallsign(npub, licence);
    }
  }

  Future<void> onMesh(String m, {String d = ''}) => hears({
        'f': _mt, if (d.isNotEmpty) 'd': d, 'scope': 'regional', 'zmid': '${zmid++}', 'm': m, 'via': 'X3BRD0'});

  test('a node, its X1, their issued callsign: from a mesh onto amateur radio and back', () async {
    person();
    var name = 'Max';
    r.index.nameThere = (_) => name;
    await onMesh('@CT2XYZ-9 hello');
    expect(ham.said, isEmpty, reason: 'the node has not said it is theirs');
    expect(air.last['m'], contains('Put your X1 callsign in your name here'));
    // Its name says it, as people write theirs.
    name = 'Max-$x1';
    await onMesh('@CT2XYZ-9 hello');
    expect(ham.said, ['CT1ABC > CT2XYZ-9: hello']);
    // The answer goes back to the node.
    expect(r.answer(XprsWords(network: 'aprs', account: 'CT2XYZ-9', to: 'CT1ABC', text: 'good', id: 'q', atMs: r.nowMs())), isTrue);
    expect((air.last['d'], air.last['m']), (_mt, 'CT2XYZ-9 (APRS): good'));
    // And what they answer to that crosses too, with no name written.
    await onMesh('see you', d: _us);
    expect(ham.said.last, 'CT1ABC > CT2XYZ-9: see you');
  });

  test('the issued callsign in the name of the node is enough, somebody elses is not', () async {
    person();
    r.index.nameThere = (_) => 'CT1ABC-boat';
    await onMesh('@CT2XYZ-9 hello');
    expect(ham.said, hasLength(1));
    // A node that calls itself by a callsign whose person does not state it.
    await hears({'f': 'MTAAAAAAAA', 'scope': 'regional', 'zmid': 'f1', 'm': '@CT2XYZ-9 it is me', 'via': 'X3BRD0'});
    expect(ham.said, hasLength(1));
  });

  test('or the node sends its X1 to the station, once', () async {
    await onMesh(x1, d: _us);
    expect(air.last['m'], contains('My other nodes'));
    person();
    await onMesh(x1.toLowerCase(), d: _us);
    expect(air.last['m'], 'Linked: here you are $x1.');
    await onMesh('@CT2XYZ-9 hello');
    expect(ham.said, ['CT1ABC > CT2XYZ-9: hello']);
  });

  test('a person with no issued callsign is told so', () async {
    person(licence: '');
    r.index.nameThere = (_) => x1;
    await onMesh('@CT2XYZ-9 hello');
    expect(ham.said, isEmpty);
    expect(air.last['m'], 'Not sent to CT2XYZ-9 on APRS. That profile has no licensed callsign.');
  });

  test('a long message goes in packets that hold their signature, or not at all', () {
    XprsCrossing c(String text) => XprsCrossing(
        XprsWords(network: 'aprs', account: 'CT1ABC-7', text: text, id: 'a', atMs: 0),
        as: 'CT1ABC-7', to: _mt, who: XprsWho.nobody);
    final text = List.filled(24, 'água fria').join(' ');
    final parts = XprsNodesNetwork.wires(c(text), _us);
    expect(parts.length, inInclusiveRange(2, 3));
    for (final w in parts) {
      expect(utf8.encode(w).length + 65, lessThanOrEqualTo(250));
    }
    expect(parts.map((w) => XprsPacket.parse(w)!['m']!.split('(APRS): ').last).join(' '), text);
    expect(XprsNodesNetwork.wires(c('x' * 400), _us), isEmpty);
  });

  test('rules are one list: what is private stays private, and names come from it', () async {
    for (final id in ['email', 'lxmf']) {
      expect(await r.cross(XprsWords(network: id, account: 'a', to: _mt, text: 'hi', id: 'x', atMs: r.nowMs()), into: 'meshtastic'),
          contains('private'));
    }
    expect((xprsNetworkName('email'), xprsNetworkName('pigeon'), xprsNetworkName('')), ('E-mail', 'PIGEON', ''));
    expect(BridgeNetwork.all.every(kXprsNetworks.containsKey), isTrue);
  });

  group('a group that a bot carries', () {
    final bots = XprsBots.instance;
    const tg = 'TG512345678';
    late String bot, group;
    late List<XprsPacket> group0;
    Object? stored;

    Map<String, dynamic> ask(Map<String, Object> q) =>
        jsonDecode(xprsBotGroup(bot, jsonEncode(q))) as Map<String, dynamic>;

    setUp(() async {
      XprsGroups.instance.clear();
      bots.resetForTest();
      group0 = [];
      bots
        ..read = (() async => stored as Map<String, dynamic>?)
        ..write = ((d) async => stored = jsonDecode(jsonEncode(d)))
        ..air = ((w) async {})
        ..airAsIs = ((w) async => group0.add(XprsPacket.parse(w)!))
        ..owners = (() => const [])
        ..bind = null
        ..lx = null
        ..onCarried = ((p, b) => r.overheard(p, gateway: b));
      r.sayInRoom = bots.answer;
      final b = (await bots.create(nick: 'Bridge'))!;
      await bots.update(b.callsign, on: true);
      bot = b.callsign;
      group = ask({'op': 'found', 'nick': 'Harbour'})['group'] as String;
      ask({'op': 'state', 'group': group, 'idtype': 'telegram', 'data': 'TG5234567890H'});
    });
    tearDown(() => bots.onCarried = null);

    Future<void> writes(String m) async {
      expect(bots.say('t:message f:$tg d:$group ts:${xprsNowTs()} zmid:5234567890-${group0.length + 1} m:$m', gateway: bot), 0);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    void linked() {
      people
        ..note(_npub, XprsIdType.callsign, 'X1QZ3N', evidence: XprsIdEvidence.derived)
        ..stated(_npub, 'telegram', tg, tsMs: 1)
        ..named('telegram', tg, _npub)
        ..stated(_npub, XprsIdType.licence, 'CT1ABC', tsMs: 1)
        ..claimCallsign(_npub, 'CT1ABC');
    }

    test('a linked member with a licence reaches amateur radio, and the answer comes back', () async {
      await writes('@CT2XYZ-9 on my way');
      expect(ham.said, isEmpty, reason: 'nobody knows yet who that account is');
      linked();
      await writes('@CT2XYZ-9 on my way');
      expect(ham.said, ['CT1ABC > CT2XYZ-9: on my way']);
      final asked = group0.last;
      expect(r.answer(XprsWords(network: 'aprs', account: 'CT2XYZ-9', to: 'CT1ABC', text: 'good', id: 'q1',
          atMs: r.nowMs(), link: 'vhf', hz: 144800000)), isTrue);
      final p = group0.last;
      expect((p['f'], p['d'], p['m'], p['via']), ('CT2XYZ-9', group, 'good', bot));
      expect((p['znet'], p['freq'], p['sig']), ('aprs', '144.800MHz', null));
      expect(p['r'], isNotNull);
      expect(asked['m'], '@CT2XYZ-9 on my way');
      // Any member of the group takes it: its gateway may post there.
      expect(WappDelivery.groupAuthorMayPost(group, 'CT2XYZ-9', gateway: bot, network: XprsOrigin.of(p).network), isTrue);
      expect(WappDelivery.groupAuthorMayPost(group, 'CT2XYZ-9', network: 'aprs'), isFalse, reason: 'nobody answers for it');
    });

    test('a simulated answer is shown here and goes nowhere', () async {
      linked();
      ham.simulated = true;
      await writes('@CT2XYZ-9 hello');
      final before = group0.length;
      expect(r.answer(XprsWords(network: 'aprs', account: 'CT2XYZ-9', to: 'CT1ABC', text: 'good', id: 'q2',
          atMs: r.nowMs(), simulated: true)), isTrue);
      expect(group0, hasLength(before));
    });

    test('a bot names the person behind an account only where it runs a group', () async {
      final was = XprsPeople.instance;
      expect(ask({'op': 'person', 'idtype': 'smoke', 'data': tg, 'call': 'X1QZ3N'})['ok'], isFalse);
      expect(ask({'op': 'person', 'idtype': 'telegram', 'data': tg, 'call': 'X1ZZZZ'})['error'], contains('nobody'));
      final npub = NostrKeyGenerator.generateKeyPair().npub;
      final x1 = 'X1${NostrKeyGenerator.deriveStationCallsign(npub).trim().toUpperCase().substring(2)}';
      was
        ..note(npub, XprsIdType.callsign, x1, evidence: XprsIdEvidence.derived)
        ..claimCallsign(npub, x1);
      final q = {'op': 'person', 'idtype': 'telegram', 'data': tg, 'call': x1};
      expect(ask(q), {'ok': true, 'linked': false}, reason: 'one half of the link');
      was.stated(npub, 'telegram', tg, tsMs: 1);
      expect(ask(q)['linked'], isTrue);
    });
  });
}
