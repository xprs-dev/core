// Bridges (app/docs/plan-bridges.md): this device's own identity on each
// network, the names each network shows, the person's other nodes, and the
// same state and actions through the administrator's API.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';
import 'package:xprs_core/src/services/bridges/bridge_identities.dart';
import 'package:xprs_core/src/services/bridges/xprs_bridges.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _alice = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);

void main() {
  group('names, as the firmware bridges write them', () {
    test('Meshtastic: nick and callsign, cut to 39 bytes, the nick first', () {
      expect(BridgeNames.meshtasticLong('Max', 'X1WATT'), 'Max X1WATT');
      expect(BridgeNames.meshtasticLong('', 'X1WATT'), 'X1WATT');
      final long = BridgeNames.meshtasticLong(
          'A very long nickname that does not fit at all', 'CT1ABC-9');
      expect(utf8.encode(long).length, lessThanOrEqualTo(39));
      expect(long, endsWith(' CT1ABC'));
      // A character is never split.
      final emoji = BridgeNames.meshtasticLong('🙂' * 20, 'X1WATT');
      expect(utf8.encode(emoji).length, lessThanOrEqualTo(39));
      expect(() => utf8.decode(utf8.encode(emoji)), returnsNormally);
      expect(BridgeNames.meshtasticShort('X1WATT'), 'WATT');
      expect(BridgeNames.meshtasticShort('CT1ABC-9'), '1ABC');
    });

    test('MeshCore: at most 19 characters of nick, 31 bytes in all', () {
      expect(BridgeNames.meshcore('Max', 'X1WATT'), 'Max X1WATT');
      final n = BridgeNames.meshcore('Twenty characters long!!', 'X1WATT');
      expect(n, 'Twenty characters l X1WATT');
      expect(utf8.encode(n).length, lessThanOrEqualTo(31));
    });

    test('a chosen name keeps the callsign, once', () {
      expect(BridgeNames.lxmf('Max', 'X1WATT', custom: 'Radio Max'),
          'Radio Max X1WATT');
      expect(BridgeNames.lxmf('Max', 'X1WATT', custom: 'Radio Max x1watt'),
          'Radio Max X1WATT');
      expect(BridgeNames.lxmf('Max', 'X1WATT', custom: 'X1WATT'), 'X1WATT');
      expect(BridgeNames.lxmf('Max', 'X1WATT', custom: '  '), 'Max X1WATT');
    });
  });

  group('identities', () {
    test('a node number as people type it', () {
      expect(BridgeIdentities.parseNodeNum('!a1b2c3d4'), 0xa1b2c3d4);
      expect(BridgeIdentities.parseNodeNum('MTA1B2C3D4'), 0xa1b2c3d4);
      expect(BridgeIdentities.parseNodeNum('a1b2c3d4'), 0xa1b2c3d4);
      expect(BridgeIdentities.parseNodeNum('2712847316'), 2712847316);
      expect(BridgeIdentities.parseNodeNum('!ffffffff'), isNull);
      expect(BridgeIdentities.parseNodeNum('2'), isNull);
      expect(BridgeIdentities.parseNodeNum('hello'), isNull);
    });

    test('a new Meshtastic node avoids the reserved numbers and has a key '
        'pair that agrees', () async {
      final id = await BridgeIdentities.newMeshtastic(
          random: Random(7), nowMs: 1);
      expect(BridgeIdentities.validNodeNum(id.nodeNum), isTrue);
      expect(id.id, matches(RegExp(r'^MT[0-9A-F]{8}$')));
      expect(id.bang, '!${id.id.substring(2).toLowerCase()}');
      expect(id.privateKey.length, 32);
      expect(id.publicKey.length, 32);
    });

    test('importing a Meshtastic key gives its public half (RFC 7748 vector)',
        () async {
      // RFC 7748 6.1, Alice.
      const priv =
          '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a';
      const pub =
          '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a';
      final b64 = base64.encode([
        for (var i = 0; i < priv.length; i += 2)
          int.parse(priv.substring(i, i + 2), radix: 16),
      ]);
      final (id, why) = await BridgeIdentities.importMeshtastic('!a1b2c3d4', b64,
          nowMs: 5);
      expect(why, isNull);
      expect(id!.nodeNum, 0xa1b2c3d4);
      expect(id.imported, isTrue);
      expect([for (final x in id.publicKey) x.toRadixString(16).padLeft(2, '0')]
          .join(), pub);
      expect((await BridgeIdentities.importMeshtastic('!a1b2c3d4', 'abc',
              nowMs: 5)).$2, isNotNull);
      expect((await BridgeIdentities.importMeshtastic('nope', b64, nowMs: 5))
          .$2, isNotNull);
    });

    test('a MeshCore node is named by the first four bytes of its key',
        () async {
      final id = await BridgeIdentities.newMeshcore(random: Random(3), nowMs: 1);
      expect(id.id, 'MC${id.publicKeyHex.substring(0, 8).toUpperCase()}');
      expect(id.publicKey.length, 32);
    });
  });

  group('XprsBridges', () {
    late Directory dir;
    late List<StatedIdentities> identities;
    var nick = 'Max';
    var announced = 0;

    XprsBridges make() => XprsBridges(
          pathOf: () => '${dir.path}/devices/X1WATT/bridges.zx',
          profileOf: () =>
              (nick: nick, callsign: 'X1WATT', identities: identities),
          saveIdentities: (l) async => identities = l,
          lxmfOf: () => (
            address: '3f9a01c2b4d5e6f708192a3b4c5d6e7f',
            identity: '00112233445566778899aabbccddeeff',
            lastAnnounceMs: 0,
            announceName: null,
          ),
          lxmfNameChanged: () => announced++,
          nowMs: () => 1000,
        );

    setUp(() {
      dir = Directory.systemTemp.createTempSync('bridges_');
      identities = [const StatedIdentities('email', ['max@example.org'])];
      nick = 'Max';
      announced = 0;
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('identities are made once on this device, kept, and renewed on '
        'request', () async {
      final a = make();
      var told = 0;
      a.revision.addListener(() => told++);
      await a.ensureIdentities();
      final mt = a.meshtastic!, mc = a.meshcore!;
      expect(told, greaterThan(0));
      await a.ensureIdentities();
      expect(a.meshtastic!.id, mt.id, reason: 'made once');

      final b = make();
      expect(b.meshtastic!.id, mt.id, reason: 'kept in the store');
      expect(b.meshcore!.id, mc.id);

      expect(await b.renew(BridgeNetwork.meshtastic), isNull);
      expect(b.meshtastic!.publicKeyBase64, isNot(mt.publicKeyBase64));
      expect(b.meshcore!.id, mc.id, reason: 'renewing one leaves the other');
      expect(await b.renew(BridgeNetwork.lxmf), isNotNull);
    });

    test('the state carries public halves only, never a private key',
        () async {
      final a = make();
      await a.ensureIdentities();
      final st = a.state();
      final text = jsonEncode(st);
      String hex(List<int> b) =>
          [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
      expect(text, isNot(contains(hex(a.meshtastic!.privateKey))));
      expect(text, isNot(contains(base64.encode(a.meshtastic!.privateKey))));
      expect(text, isNot(contains(hex(a.meshcore!.seed))));
      expect(st['meshtastic']['id'], a.meshtastic!.id);
      expect(st['meshtastic']['long_name'], 'Max X1WATT');
      expect(st['meshtastic']['short_name'], 'WATT');
      expect(st['meshcore']['name'], 'Max X1WATT');
      expect(st['lxmf']['name'], 'Max X1WATT');
      expect(st['lxmf']['announced_name'], 'Max X1WATT',
          reason: 'what the announce will carry while Reticulum is down');
      expect(st['lxmf']['address'], '3f9a01c2b4d5e6f708192a3b4c5d6e7f');
    });

    test('names follow the profile until one is chosen', () async {
      final a = make();
      expect(a.lxmfDisplayName(), 'Max X1WATT');
      nick = 'Maxi';
      expect(a.lxmfDisplayName(), 'Maxi X1WATT');
      expect(a.setCustomName(BridgeNetwork.lxmf, 'Station Max'), isTrue);
      expect(a.lxmfDisplayName(), 'Station Max X1WATT');
      expect(make().customName(BridgeNetwork.lxmf), 'Station Max',
          reason: 'kept');
      expect(a.meshcoreName(), 'Maxi X1WATT', reason: 'per network');
      a.setCustomName(BridgeNetwork.lxmf, '');
      expect(a.lxmfDisplayName(), 'Maxi X1WATT');
    });

    test('a new LXMF name is announced again, once per change', () {
      final a = make();
      a.setCustomName(BridgeNetwork.lxmf, 'Station Max');
      expect(announced, 1);
      a.setCustomName(BridgeNetwork.lxmf, 'Station Max');
      expect(announced, 1, reason: 'the same name is not announced again');
      a.setCustomName(BridgeNetwork.meshcore, 'Other');
      expect(announced, 1, reason: 'another network\'s name');
      a.setCustomName(BridgeNetwork.lxmf, null);
      expect(announced, 2);
    });

    test('other nodes are the profile\'s stated identities of the network\'s '
        'kinds; this device itself is not one', () async {
      final a = make();
      await a.ensureIdentities();
      expect(await a.addOtherNode(BridgeNetwork.meshtastic, 'meshtastic',
          'MT0C39F654'), isNull);
      expect(await a.addOtherNode(BridgeNetwork.meshtastic, 'meshtastic',
          'mt0c39f654'), isNull, reason: 'already there, no second copy');
      expect(a.otherNodes(BridgeNetwork.meshtastic).single.values,
          ['MT0C39F654']);
      expect(await a.addOtherNode(BridgeNetwork.meshtastic, 'meshtastic',
          a.meshtastic!.id), isNotNull);
      expect(await a.addOtherNode(BridgeNetwork.meshtastic, 'email', 'x@y.z'),
          isNotNull, reason: 'not a kind of that network');
      expect(identities.any((s) => s.type == 'email'), isTrue,
          reason: 'other kinds are left alone');
      await a.setScope('meshtastic', 'regional');
      expect(a.otherNodes(BridgeNetwork.meshtastic).single.scope, 'regional');
      await a.removeOtherNode('meshtastic', 'MT0C39F654');
      expect(a.otherNodes(BridgeNetwork.meshtastic), isEmpty);
    });

    test('a locked or missing profile store offers nothing and breaks '
        'nothing', () async {
      final a = XprsBridges(
          pathOf: () => null,
          profileOf: () => (nick: 'Max', callsign: 'X1WATT', identities: const []),
          lxmfOf: () => (
              address: null, identity: null, lastAnnounceMs: 0, announceName: null));
      await a.ensureIdentities();
      expect(a.available, isFalse);
      expect(a.meshtastic, isNull);
      expect(a.state()['available'], isFalse);
      expect(await a.renew(BridgeNetwork.meshtastic), isNotNull);
    });

    test('an owner who administers the station reads and changes the same '
        'through /api/admin; nobody else does', () async {
      final bridges = make();
      await bridges.ensureIdentities();
      final keys = {'X1ALIC': XprsCrypto.publicKeyXOnly(_alice)};
      var owners = <String>[];
      final api = WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room,
                required limit}) =>
            const [],
        held: (t) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        stationOwners: () => owners,
        keyOf: (c) => keys[c],
        appPath: () => null,
      )..bridges = bridges;
      const lan = '192.168.178.20';
      final n = (await api.handle('GET', '/api/session', {}, '', peer: lan))
          .json['nonce'];
      final s = (await api.handle('POST', '/api/session', {},
              xprsSign(XprsPacket.parse(
                      't:session f:X1ALIC ts:2026-10-15_12:00:00 m:$n')!,
                  _alice).encode(),
              peer: lan))
          .json['session'] as String;
      Future<WebChatReply> post(Map<String, Object?> b) => api.handle(
          'POST', '/api/admin', {}, jsonEncode({...b, 'session': s}),
          peer: lan);

      // Not the administrator yet: no state, no action.
      var st = (await api.handle('GET', '/api/admin', {'session': s}, '',
              peer: lan))
          .json;
      expect(st.containsKey('bridges'), isFalse);
      expect((await post({'action': 'bridges.renew', 'network': 'meshtastic'}))
          .status, 403);

      expect((await post({'action': 'claim'})).status, 200);
      // The administrator of the rooms, but not an owner of the station.
      st = (await api.handle('GET', '/api/admin', {'session': s}, '',
              peer: lan))
          .json;
      expect(st['you'], isTrue);
      expect(st.containsKey('bridges'), isFalse);
      expect((await post({'action': 'bridges.renew', 'network': 'meshtastic'}))
          .status, 403);

      owners = ['X1ALIC'];
      st = (await api.handle('GET', '/api/admin', {'session': s}, '',
              peer: lan))
          .json;
      expect(st['bridges']['meshtastic']['id'], bridges.meshtastic!.id);

      final was = bridges.meshtastic!.id;
      final r = await post({'action': 'bridges.renew', 'network': 'meshtastic'});
      expect(r.status, 200);
      expect(r.json['bridges']['meshtastic']['public_key'],
          bridges.meshtastic!.publicKeyBase64);
      expect(bridges.meshtastic!.publicKeyBase64, isNot(was));
      final named = await post(
          {'action': 'bridges.name', 'network': 'lxmf', 'name': 'Home Max'});
      expect(named.json['bridges']['lxmf']['name'], 'Home Max X1WATT');
      expect((await post({'action': 'bridges.add', 'network': 'meshcore',
              'kind': 'meshcore', 'value': 'nope'}))
          .status, 400);
      // Another action still reaches the ordinary admin.
      expect((await post({'action': 'release'})).status, 200);
    });
  });
}
