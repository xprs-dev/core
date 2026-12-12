// The station's administrator (spec/API-HTTP.md /api/admin): claimed once,
// from the station's own network, by a visitor who proved their key; and the
// settings it holds, enforced on what a visitor reads and posts.
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_shared_position.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _alice = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);
final _bob = BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16);

String _signed(String wire, BigInt key) =>
    xprsSign(XprsPacket.parse(wire)!, key).encode();

void main() {
  late Map<String, Uint8List> keys;
  late List<String> received;
  const lan = '192.168.178.20', internet = '203.0.113.7';

  WebChatApi make({Map<String, bool> switches = const {}, KeyValueStore? store,
          List<String> owners = const []}) => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [
          {'type': 'message', 'from': 'X1AAA', 'to': '', 'own': false,
           'wire': 't:message f:X1AAA ts:2026-10-15_12:00:00 scope:local m:near'},
          {'type': 'message', 'from': 'X1BBB', 'to': '', 'own': false,
           'wire': 't:message f:X1BBB ts:2026-10-15_12:00:01 m:far'},
        ],
        held: (t) => 2,
        receive: received.add,
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        stationOwners: () => owners,
        keyOf: (c) => keys[c],
        appPath: () => null,
        hostSwitches: switches,
        store: store,
      );

  setUp(() {
    keys = {
      'X1ALIC': XprsCrypto.publicKeyXOnly(_alice),
      'X1BOBB': XprsCrypto.publicKeyXOnly(_bob),
    };
    received = [];
  });

  Future<String> session(WebChatApi a, String call, BigInt key, String peer) async {
    final n = (await a.handle('GET', '/api/session', {}, '', peer: peer)).json['nonce'];
    final r = await a.handle('POST', '/api/session', {},
        _signed('t:session f:$call ts:2026-10-15_12:00:00 m:$n', key), peer: peer);
    return r.json['session'] as String;
  }

  Future<WebChatReply> act(WebChatApi a, String peer, Map<String, Object?> b) =>
      a.handle('POST', '/api/admin', {}, jsonEncode(b), peer: peer);

  test('private addresses are the station\'s network, public ones are not', () {
    for (final p in ['127.0.0.1', '10.1.2.3', '192.168.178.20', '172.20.0.1',
        '169.254.1.1', '100.64.0.9', '::1', 'fd88:41d1:1224::5', 'fe80::1%eth0',
        '::ffff:192.168.1.9']) {
      expect(isPrivateAddress(p), isTrue, reason: p);
    }
    for (final p in ['203.0.113.7', '2a02:908::1', '::ffff:8.8.8.8', '', 'x']) {
      expect(isPrivateAddress(p), isFalse, reason: p);
    }
  });

  test('services names the station and offers the admin page', () async {
    final r = await make().handle('GET', '/api/services', {}, '');
    expect(r.json['station'], 'X3PTZM');
    expect((r.json['page'] as Map)['admin'], true);
  });

  test('services says where the internet reaches the web chat when the host '
      'knows, and the page then gets its Station view', () async {
    final a = make();
    var r = await a.handle('GET', '/api/services', {}, '');
    expect(r.json.containsKey('urls'), isFalse);
    expect((r.json['page'] as Map)['tabs'], isNot(contains('station')));
    a.addresses = () => const WebAddresses(
        urls: ['https://1-2-3-4.nip.io/'], pending: ['2a02-1--5.nip.io'],
        rnsPort: 4242, rnsOpen: true, dial: 'x3ptzm.xprs.dev');
    r = await a.handle('GET', '/api/services', {}, '');
    expect(r.json['rns'], {'port': 4242, 'reachable': true, 'dial': 'x3ptzm.xprs.dev'});
    expect(r.json['urls'], ['https://1-2-3-4.nip.io/']);
    expect(r.json['urls_pending'], ['2a02-1--5.nip.io']);
    expect((r.json['page'] as Map)['tabs'], contains('station'));
  });

  test('anyone reads who the station belongs to, with no admin claimed', () async {
    final r = await make(owners: ['X1ALIC']).handle('GET', '/api/admin', {}, '', peer: internet);
    expect(r.json['admin'], isNull);
    expect(r.json['owners'], ['X1ALIC']);
    final none = await make().handle('GET', '/api/admin', {}, '', peer: internet);
    expect(none.json['owners'], isEmpty);
  });

  test('with no admin, a proven visitor on the network claims it', () async {
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, lan);
    var st = (await a.handle('GET', '/api/admin', {'session': s}, '', peer: lan)).json;
    expect(st['admin'], isNull);
    expect(st['claimable'], isTrue);
    final r = await act(a, lan, {'action': 'claim', 'session': s});
    expect(r.status, 200);
    expect(r.json['admin'], 'X1ALIC');
    expect(r.json['you'], isTrue);
    expect(r.json['settings'], {...WebChatApi.settingDefaults,
      'pos_share': false, 'pos_chosen': false, 'pos_at': '', 'pos_range': 100000});
    // Nobody else can claim it now.
    final b = await session(a, 'X1BOBB', _bob, lan);
    expect((await act(a, lan, {'action': 'claim', 'session': b})).status, 409);
    st = (await a.handle('GET', '/api/admin', {'session': b}, '', peer: lan)).json;
    expect(st['you'], isFalse);
    expect(st.containsKey('settings'), isFalse);
  });

  test('a claim from the internet, or without a session, is refused', () async {
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, internet);
    expect((await a.handle('GET', '/api/admin', {'session': s}, '', peer: internet))
        .json['claimable'], isFalse);
    expect((await act(a, internet, {'action': 'claim', 'session': s})).status, 403);
    expect((await act(a, lan, {'action': 'claim', 'session': 'made-up'})).status, 403);
    expect(a.adminCall, isNull);
  });

  test('a host switch (auto_update) is reported with its default and set '
      'like a setting; a station without it refuses the name', () async {
    final a = make(switches: {'auto_update': true});
    final s = await session(a, 'X1ALIC', _alice, lan);
    final claimed = await act(a, lan, {'action': 'claim', 'session': s});
    expect(claimed.json['settings']['auto_update'], isTrue);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'auto_update': 'off'}})).status, 400);
    final off = await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'auto_update': false}});
    expect(off.json['settings']['auto_update'], isFalse);
    expect(a.settings['auto_update'], isFalse);
    final plain = make();
    final s2 = await session(plain, 'X1ALIC', _alice, lan);
    await act(plain, lan, {'action': 'claim', 'session': s2});
    expect((await act(plain, lan, {'action': 'set', 'session': s2,
        'settings': {'auto_update': false}})).status, 400);
    expect(plain.settings.containsKey('auto_update'), isFalse);
  });

  test('settings: only the admin sets them, and only known values', () async {
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, lan);
    await act(a, lan, {'action': 'claim', 'session': s});
    final b = await session(a, 'X1BOBB', _bob, lan);
    expect((await act(a, lan, {'action': 'set', 'session': b,
        'settings': {'local_private': false}})).status, 403);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'who_may_post': 'admins'}})).status, 400);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'colour': 'red'}})).status, 400);
    final r = await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'local_private': false, 'who_may_post': 'local'}});
    expect(r.json['settings'], {
      'room_local_read': 'everyone', 'room_regional_read': 'everyone',
      'room_global_read': 'everyone', 'room_local_write': 'local',
      'room_regional_write': 'local', 'room_global_write': 'local',
      'who_may_alert': 'moderators',
      'reach_alerts': 'regional', 'reach_posts': 'regional', 'reach_chat': 'global',
      'follow': '', 'peers_mode': 'open', 'peers': '',
      'pos_share': false, 'pos_chosen': false, 'pos_at': '', 'pos_range': 100000,
    });
    // The mesh settings: a reach word, a mode, and lists of callsigns.
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'reach_alerts': 'far'}})).status, 400);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'peers': 'X3TOWN not-a-call'}})).status, 400);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'follow': 'npub1notlongenough'}})).status, 400);
    Map<String, Object>? told;
    a.onSettings = (m) => told = m;
    final npub = 'npub1${'q' * 58}';
    final mesh = await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'reach_alerts': 'global', 'peers_mode': 'named', 'peers': ' x3town, X3HUB ',
                     'follow': 'X1ALIC $npub'}});
    expect(mesh.json['settings']['peers'], 'X3TOWN X3HUB');
    expect(mesh.json['settings']['follow'], 'X1ALIC $npub');
    expect(told?['peers_mode'], 'named');
    // What the page defines for itself (page_<name>): a bounded string,
    // stored as given, reported under page on /api/services, gone when emptied.
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'page_css': 'x' * (WebChatApi.maxPageSettingChars + 1)}})).status, 400);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'page_': 'x'}})).status, 400);
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'page_banner': 1}})).status, 400);
    final set = await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'page_banner': '<b>Hill</b>', 'page_css': '.logo{color:red}'}});
    expect(set.json['settings']['page_banner'], '<b>Hill</b>');
    final page = (await a.handle('GET', '/api/services', {}, '', peer: lan)).json['page'] as Map;
    expect(page['banner'], '<b>Hill</b>');
    expect(page['css'], '.logo{color:red}');
    expect((await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'page_css': ''}})).json['settings'].containsKey('page_css'), false);
    // The admin manages from anywhere once claimed (the internet included).
    final far = await session(a, 'X1ALIC', _alice, internet);
    expect((await act(a, internet, {'action': 'set', 'session': far,
        'settings': {'who_may_post': 'everyone'}})).status, 200);
  });

  /// The app's location choice, in memory: what the page's card and the
  /// app's Settings > Location both set (XprsSharedPosition).
  void placeInMemory() {
    final sp = XprsSharedPosition.instance;
    var on = false, was = false, at = '', r = 100000;
    sp.enabled = () => on;
    sp.chosen = () => was;
    sp.fixed = () => at;
    sp.radiusM = () => r;
    sp.code = () => '';
    sp.announce = (_, __) {};
    sp.choose = ({bool? share, String? fixed, int? radiusM}) {
      if (share != null) {
        on = share;
        was = true;
      }
      if (fixed != null) at = fixed;
      if (radiusM != null) r = radiusM;
    };
    sp.debugReset();
    addTearDown(() {
      sp.enabled = () => false;
      sp.chosen = () => false;
      sp.fixed = () => '';
      sp.radiusM = () => 100000;
    });
  }

  test('where the station is: the app\'s own choice, shared only when its '
      'administrator says, aired as the app airs it', () async {
    placeInMemory();
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, lan);
    final st = await act(a, lan, {'action': 'claim', 'session': s});
    expect(st.json['settings']['pos_chosen'], false, reason: 'a server waits for its owner');
    expect(XprsSharedPosition.instance.current(), isNull);
    for (final bad in [
      {'pos_at': '91,0'}, {'pos_at': '38.7,-9.1,3'}, {'pos_at': '38.123456,-9.1'},
      {'pos_at': 'Lisbon'}, {'pos_at': 38.7}, {'pos_range': 25000}, {'pos_range': '100km'},
      {'pos_share': 'yes'}, {'pos': '39,-8'}, {'acc': 171000},
    ]) {
      expect((await act(a, lan, {'action': 'set', 'session': s, 'settings': bad})).status,
          400, reason: '$bad');
    }
    final set = await act(a, lan, {'action': 'set', 'session': s,
        'settings': {'pos_share': true, 'pos_at': '49.6317,8.6683', 'pos_range': 100000}});
    expect(set.json['settings']['pos_share'], true);
    expect(set.json['settings']['pos_chosen'], true);
    expect(set.json['settings']['pos_at'], '49.6317,8.6683');
    final c = XprsSharedPosition.instance.current()!;
    expect(c.pos, '49█████,8█████', reason: 'the square, as a phone airs it');
    expect(c.acc, 100000);
    final pub = (await a.handle('GET', '/api/services', {}, '', peer: internet)).json;
    expect(pub['page']['place'], {'pos': '49█████,8█████', 'acc': 100000});
    expect(jsonEncode(pub).contains('49.63'), isFalse, reason: 'the exact point stays here');
    await act(a, lan, {'action': 'set', 'session': s, 'settings': {'pos_share': false}});
    expect(XprsSharedPosition.instance.current(), isNull);
    expect((await a.handle('GET', '/api/services', {}, '', peer: internet)).json['page']['place'],
        isNull);
  });

  test('a place an older page set becomes the same choice, at 100 km for '
      '25 km', () async {
    placeInMemory();
    final kv = MemoryKeyValueStore();
    await kv.setString(WebChatApi.settingsKey, jsonEncode({
      'who_may_post': 'everyone',
      'pos': '49.6,8.7',
      'acc': 25000,
      'page_pos': '49.6317,8.6683,25',
    }));
    make(store: kv);
    final sp = XprsSharedPosition.instance;
    expect(sp.enabled(), isTrue, reason: 'its owner had chosen to share');
    expect(sp.fixed(), '49.63170,8.66830');
    expect(sp.radiusM(), 100000);
    expect(sp.current()!.pos, '49█████,8█████');
    final left = jsonDecode(kv.getString(WebChatApi.settingsKey)!) as Map<String, dynamic>;
    expect(left, {'who_may_post': 'everyone'}, reason: 'the old keys go, the rest stays');
  });

  test('released, the station can be claimed again', () async {
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, lan);
    await act(a, lan, {'action': 'claim', 'session': s});
    expect((await act(a, lan, {'action': 'release', 'session': s})).json['admin'], isNull);
    final b = await session(a, 'X1BOBB', _bob, lan);
    expect((await act(a, lan, {'action': 'claim', 'session': b})).json['admin'], 'X1BOBB');
  });

  test('a callsign whose key changed is not the admin any more', () async {
    final a = make();
    final s = await session(a, 'X1ALIC', _alice, lan);
    await act(a, lan, {'action': 'claim', 'session': s});
    keys['X1ALIC'] = XprsCrypto.publicKeyXOnly(_bob);
    expect((await a.handle('GET', '/api/admin', {'session': s}, '', peer: lan))
        .json['you'], isFalse);
  });

  group('the settings, enforced', () {
    Future<List> rows(WebChatApi a, String peer, [Map<String, String>? q]) async =>
        (await a.handle('GET', '/api/xprs/history', q ?? {}, '', peer: peer))
            .json['rows'] as List;

    test('the Local room is kept from the internet by default', () async {
      final a = make();
      expect(await rows(a, lan), hasLength(2));
      final far = await rows(a, internet);
      expect(far.map((r) => r['from']), ['X1BBB']);
      expect(await rows(a, internet, {'room': 'local'}), isEmpty);
    });

    test('an admin may open it', () async {
      final a = make();
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'claim', 'session': s});
      await act(a, lan, {'action': 'set', 'session': s,
          'settings': {'local_private': false}});
      expect(await rows(a, internet), hasLength(2));
    });

    test('who may post: everyone, the network, nobody', () async {
      final a = make();
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'claim', 'session': s});
      final w = _signed('t:message f:X1BOBB ts:2026-10-15_12:00:00 m:hi', _bob);
      Future<int> post(String peer) async =>
          (await a.handle('POST', '/api/xprs/send', {}, w, peer: peer)).status;
      expect(await post(internet), 403, reason: 'nobody writes until let in');
      await act(a, lan, {'action': 'set', 'session': s, 'settings': {'who_may_post': 'everyone'}});
      expect(await post(internet), 200);
      await act(a, lan, {'action': 'set', 'session': s, 'settings': {'who_may_post': 'local'}});
      expect(await post(internet), 403);
      expect(await post(lan), 200);
      await act(a, lan, {'action': 'set', 'session': s, 'settings': {'who_may_post': 'nobody'}});
      expect(await post(lan), 403);
    });
  });

  group('each room: who reads it, who writes in it, and asking', () {
    // Each from an address of its own: the pace a page is held to is not
    // what is tested here.
    var n = 0;
    Future<WebChatReply> send(WebChatApi a, String peer, String wire) =>
        a.handle('POST', '/api/xprs/send', {}, wire,
            peer: peer == internet ? '203.0.113.${100 + n++}' : peer);
    String msg(String scope, {String from = 'X1BOBB', BigInt? key}) => _signed(
        't:message f:$from ts:2026-10-15_12:00:00${scope.isEmpty ? '' : ' scope:$scope'} m:hi',
        key ?? _bob);
    Future<Map> rooms(WebChatApi a, String peer, String s) async =>
        (await a.handle('GET', '/api/admin', {'session': s}, '', peer: peer)).json['rooms'] as Map;

    test('by default a visitor reads Regional and Global, Local only on the '
        'network, and writes nowhere until let in', () async {
      final a = make();
      final b = await session(a, 'X1BOBB', _bob, internet);
      final r = await rooms(a, internet, b);
      expect(r['regional'], {'read': 'everyone', 'write': 'asked', 'may_read': true,
          'may_write': false, 'asked': false});
      expect(r['local']['may_read'], isFalse);
      for (final scope in ['local', 'regional', '']) {
        final st = await send(a, internet, msg(scope));
        expect(st.status, 403, reason: scope);
      }
      expect((await send(a, internet, msg('regional'))).json['error'],
          'ask to write in Regional first');
      expect(received, isEmpty, reason: 'nothing reached the radios');
    });

    test('a visitor asks, the administrator sees it and lets them in; '
        'taken back, they are refused again', () async {
      final a = make();
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'claim', 'session': s});
      final b = await session(a, 'X1BOBB', _bob, internet);
      expect((await act(a, internet, {'action': 'ask', 'session': b, 'room': 'attic'})).status, 400);
      expect((await act(a, internet, {'action': 'ask', 'session': 'made-up', 'room': 'regional'}))
          .status, 403);
      final asked = await act(a, internet, {'action': 'ask', 'session': b, 'room': 'regional'});
      expect(asked.json['rooms']['regional']['asked'], isTrue);
      await act(a, internet, {'action': 'ask', 'session': b, 'room': 'regional'});
      var adm = (await a.handle('GET', '/api/admin', {'session': s}, '', peer: lan)).json;
      expect((adm['asks'] as List).map((x) => '${x['call']} ${x['room']}'), ['X1BOBB regional'],
          reason: 'asked twice, listed once');
      // Only the administrator answers.
      expect((await act(a, internet, {'action': 'allow', 'session': b, 'room': 'regional',
          'call': 'X1BOBB'})).status, 403);
      final ok = await act(a, lan, {'action': 'allow', 'session': s, 'room': 'regional',
          'call': 'X1BOBB'});
      expect(ok.json['asks'], isEmpty);
      expect(ok.json['writers']['regional'], ['X1BOBB']);
      expect((await send(a, internet, msg('regional'))).status, 200);
      expect((await send(a, internet, msg(''))).status, 403, reason: 'Global is its own room');
      expect((await rooms(a, internet, b))['regional']['may_write'], isTrue);
      await act(a, lan, {'action': 'revoke', 'session': s, 'room': 'regional', 'call': 'X1BOBB'});
      expect((await send(a, internet, msg('regional'))).status, 403);
      // Refused: the ask goes, nobody is let in.
      await act(a, internet, {'action': 'ask', 'session': b, 'room': 'global'});
      adm = (await act(a, lan, {'action': 'refuse', 'session': s, 'room': 'global',
          'call': 'X1BOBB'})).json;
      expect(adm['asks'], isEmpty);
      expect(adm['writers']['global'], isEmpty);
    });

    test('let in by name means signed by their key: an unknown key is not '
        'enough', () async {
      final a = make();
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'claim', 'session': s});
      await act(a, lan, {'action': 'allow', 'session': s, 'room': 'regional', 'call': 'X1CARL'});
      final carl = BigInt.parse('abcdef0123456789abcdef0123456789', radix: 16);
      expect((await send(a, internet, msg('regional', from: 'X1CARL', key: carl))).status, 403);
      keys['X1CARL'] = XprsCrypto.publicKeyXOnly(carl);
      expect((await send(a, internet, msg('regional', from: 'X1CARL', key: carl))).status, 200);
    });

    test('the administrator and the station always write; a room closed to '
        'reading takes nothing and shows nothing', () async {
      final a = make();
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'claim', 'session': s});
      expect((await send(a, internet, msg('regional', from: 'X1ALIC', key: _alice))).status, 200);
      await act(a, lan, {'action': 'set', 'session': s, 'settings': {
          'room_global_read': 'nobody', 'room_global_write': 'everyone'}});
      expect((await send(a, internet, msg(''))).status, 403);
      final far = (await a.handle('GET', '/api/xprs/history', {}, '', peer: internet))
          .json['rows'] as List;
      expect(far, isEmpty, reason: 'Local kept to the network, Global closed');
      final shut = await a.handle('GET', '/api/xprs/history', {'room': 'global'}, '', peer: lan);
      expect(shut.json['private'], isTrue);
      final adm = await a.handle('GET', '/api/xprs/history', {'room': 'global', 'session': s},
          '', peer: lan);
      expect(adm.json['rows'], hasLength(2), reason: 'its administrator still reads it');
      expect((await act(a, lan, {'action': 'set', 'session': s,
          'settings': {'room_global_read': 'members'}})).status, 400);
      expect((await act(a, lan, {'action': 'set', 'session': s,
          'settings': {'room_local_write': 'friends'}})).status, 400);
    });

    test('a station whose administrator had chosen the old keys keeps the '
        'choice', () async {
      final kv = MemoryKeyValueStore();
      await kv.setString(WebChatApi.settingsKey,
          jsonEncode({'local_private': false, 'who_may_post': 'nobody'}));
      final a = make(store: kv);
      expect(a.settings['room_local_read'], 'everyone');
      expect(a.settings['room_regional_write'], 'nobody');
      final old = MemoryKeyValueStore();
      await old.setString(WebChatApi.settingsKey, jsonEncode({'who_may_post': 'everyone'}));
      expect(make(store: old).settings['room_regional_write'], 'asked',
          reason: '"everyone" was the old default, saved by any save');
    });
  });

  // A phone's station is its device (X3); the person on it (X1) runs it.
  group('a device station and the people it belongs to', () {
    test('its owner administers it without claiming it', () async {
      final a = make(owners: ['X1ALIC']);
      final s = await session(a, 'X1ALIC', _alice, lan);
      final r = await act(a, lan, {'action': 'set', 'session': s,
          'settings': {'who_may_post': 'everyone'}});
      expect(r.status, 200, reason: 'the person on the device is its operator');
      final b = await session(a, 'X1BOBB', _bob, lan);
      final no = await act(a, lan, {'action': 'set', 'session': b,
          'settings': {'who_may_post': 'nobody'}});
      expect(no.status, isNot(200), reason: 'a visitor is not');
    });

    test('nobody writes through it as its owner or as itself', () async {
      final a = make(owners: ['X1ALIC']);
      final s = await session(a, 'X1ALIC', _alice, lan);
      await act(a, lan, {'action': 'set', 'session': s, 'settings': {'who_may_post': 'everyone'}});
      for (final f in ['X1ALIC', 'X3PTZM']) {
        final w = _signed('t:message f:$f ts:2026-10-15_12:00:00 m:hi', _bob);
        final r = await a.handle('POST', '/api/xprs/send', {}, w, peer: internet);
        expect(r.status, 403, reason: f);
      }
    });
  });
}
