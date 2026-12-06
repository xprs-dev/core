// The owner's station API (firmware docs/station-api.md, XprsStationApi):
// who may ask, what each command answers, how a long answer is paged, and
// that the `zd:` items survive any text.
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/xprs/xprs_device_admin.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_station_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

void main() {
  final keys = NostrKeyGenerator.generateKeyPair();
  final api = XprsStationApi.instance;
  late String dev;
  final now = DateTime.utc(2026, 11, 29, 21, 4).millisecondsSinceEpoch;

  XprsPacket cmd(String c, {String from = 'X1OWNR', String zd = '', int? at}) =>
      XprsPacket.parse('t:command f:$from d:$dev ts:${xprsNowTs(at ?? now)} '
          'cmd:$c${zd.isEmpty ? '' : ' zd:$zd'}')!;

  Future<List<XprsPacket>> ask(XprsPacket c, {bool verified = true}) async => [
        for (final w in await api.onCommand(c,
            verified: verified, bearer: 'lan', nowMs: now))
          XprsPacket.parse(w)!,
      ];

  Map<String, List<List<String>>> items(List<XprsPacket> pages) {
    final out = <String, List<List<String>>>{};
    for (final p in pages) {
      for (final e in xprsZdParse(p['zd'])) {
        out.putIfAbsent(e.key, () => []).add(e.value);
      }
    }
    return out;
  }

  setUp(() {
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
    dev = DeviceIdentity.instance.callsign;
    XprsDeviceAdmin.instance
      ..debugReset()
      ..load = (() => null)
      ..save = ((_) {});
    DeviceIdentity.instance.addedOwners = const ['X1OWNR'];
    api.debugReset();
  });
  tearDown(() {
    api.debugReset();
    XprsDeviceAdmin.instance.debugReset();
    DeviceIdentity.instance.resetForTest();
  });

  test('zd: items keep spaces, commas, slashes and accents', () {
    final item = xprsZdItem('wifi', ['Casa do Mar, 2/3 = ok', 'Café']);
    expect(item, isNot(contains(' ')));
    expect(item.split(',').length, 1);
    final back = xprsZdParse('$item,port=web/8510');
    expect(back[0].key, 'wifi');
    expect(back[0].value, ['Casa do Mar, 2/3 = ok', 'Café']);
    expect(back[1].value, ['web', '8510']);
    // IPv6 keeps its colons, unescaped.
    expect(xprsZdItem('ip', ['wifi', 'wlan0', 'fe80::1', 64]),
        'ip=wifi/wlan0/fe80::1/64');
  });

  test('interfaces are told by name; virtual ones are left out', () {
    expect(xprsNetKind('eth0'), 'cable');
    expect(xprsNetKind('enp3s0'), 'cable');
    expect(xprsNetKind('wlan0'), 'wifi');
    expect(xprsNetKind('ap0'), 'hotspot');
    expect(xprsNetKind('tailscale0'), 'vpn');
    expect(xprsNetKind('wg0'), 'vpn');
    expect(xprsNetKind('rmnet_data0'), 'cell');
    expect(xprsNetKind('rndis0'), 'usb');
    expect(xprsNetKind('docker0'), isNull);
    expect(xprsNetKind('veth12ab'), isNull);
    expect(xprsNetKind('lo'), isNull);
    expect(xprsIsCgnat('100.72.1.9'), isTrue);
    expect(xprsIsCgnat('192.168.1.9'), isFalse);
  });

  test('only an owner, signed, now', () async {
    expect((await ask(cmd('znet', from: 'X1EVIL'))).single['code'], '403');
    expect((await ask(cmd('znet'), verified: false)).single['code'], '403');
    // Sat in a mailbox overnight: refused, not acted on.
    final late = await ask(cmd('zrestart', at: now - 8 * 3600 * 1000));
    expect(late.single['code'], '400');
    // Relayed: answered like a direct ask (11.4), back the way it came.
    final relayed = XprsPacket.parse(
        't:command f:X1OWNR d:$dev ts:${xprsNowTs(now)} cmd:znet via:X3RELAY')!;
    final back = await ask(relayed);
    expect(back, isNotEmpty);
    for (final r in back) {
      expect(r['relay'], 'X3RELAY');
    }
    expect((await ask(cmd('znet'))).first['relay'], isNull);
  });

  test('znet: every address, paged when it does not fit one packet', () async {
    api
      ..addresses = (() async => [
            xprsZdItem('ip', ['cable', 'eth0', '192.168.1.148', 24]),
            xprsZdItem('ip', ['wifi', 'wlan0', '192.168.1.148', 24]),
            xprsZdItem('ip', ['wifi', 'wlan0', '2001:db8:85a3::8a2e:370:7334', 64]),
            xprsZdItem('ip', ['wifi', 'wlan0', 'fe80::1ff:fe23:4567:890a', 64]),
            xprsZdItem('ip', ['vpn', 'tailscale0', '100.101.102.103', 32]),
          ])
      ..netExtras = (() async => [
            xprsZdItem('wifi', ['Casa do Mar']),
            xprsZdItem('port', ['web', 8510]),
            xprsZdItem('port', ['rns', 4242]),
            xprsZdItem('pub', ['178.202.105.29', 8510]),
            xprsZdItem('name', ['x3ptzm.xprs.dev']),
          ]);
    final pages = await ask(cmd('znet'));
    expect(pages.length, greaterThan(1));
    for (final p in pages) {
      expect(p.encode().length, lessThanOrEqualTo(XprsPacket.maxBytes - 65));
      expect(p['r'], xprsIdentifier(cmd('znet')));
    }
    expect([for (final p in pages) p['code']],
        [...List.filled(pages.length - 1, '206'), '200']);
    final got = items(pages);
    expect(got['ip']!.length, 5);
    expect(got['ip']![2][2], '2001:db8:85a3::8a2e:370:7334');
    expect(got['wifi']!.single.single, 'Casa do Mar');
    expect(got['name']!.single.single, 'x3ptzm.xprs.dev');
  });

  test('znet on no network says so', () async {
    api.addresses = (() async => const <String>[]);
    final got = items(await ask(cmd('znet')));
    expect(got['none'], isNotNull);
  });

  group('zstore', () {
    var limitMb = 500;
    var cleared = 0;
    var others = [1000, 300 * 1024 * 1024];
    setUp(() {
      limitMb = 500;
      cleared = 0;
      others = [1000, 300 * 1024 * 1024];
      api
        ..volumes = (() async => [
              xprsZdItem('vol', ['data', 200 << 30, 2 << 30]),
            ])
        ..shares = (() => {
              'mine': [10, 4000],
              'followed': [20, 8000],
              'others': others,
              'mail': [3, 1200],
            })
        ..limitBytes = (() => limitMb << 20)
        ..setLimit = ((mb) => limitMb = mb)
        ..clearOthers = (() async {
          cleared++;
          others = [0, 0];
        });
    });

    test('says how the space is used and how much more fits', () async {
      final got = items(await ask(cmd('zstore')));
      expect(got['vol']!.single, ['data', '${200 << 30}', '${2 << 30}']);
      expect(got['limit']!.single.single, '${500 << 20}');
      expect(got['mine']!.single, ['10', '4000']);
      expect(got['mail']!.single, ['3', '1200']);
      expect(got['others']!.single, ['1000', '${300 << 20}']);
      // 200 MB left within the limit, at 400 bytes a message.
      expect(got['fit']!.single.single, '${(200 << 20) ~/ 400}');
    });

    test('sets the limit, refusing more than the disk can give', () async {
      final ok = await ask(cmd('zstore', zd: 'limit=1000'));
      expect(ok.last['code'], '200');
      expect(limitMb, 1000);
      // Free 2 GB plus the 300 MB others already use: 2348 MB at most.
      final no = await ask(cmd('zstore', zd: 'limit=900000'));
      expect(no.single['code'], '400');
      expect(no.single['m'], contains('at most 2348 MB'));
      expect(limitMb, 1000);
      expect((await ask(cmd('zstore', zd: 'limit=lots'))).single['code'], '400');
      // Decimals are MB too; this station keeps whole MB.
      expect((await ask(cmd('zstore', zd: 'limit=0.5'))).last['code'], '200');
      expect(limitMb, 1);
      expect((await ask(cmd('zstore', zd: 'limit=0'))).single['code'], '400');
    });

    test('clears other people\'s messages: taken, then what is left', () async {
      final pages = await ask(cmd('zstore', zd: 'clear=others'));
      expect(pages.first['code'], '202');
      expect(pages.last['code'], '200');
      expect(cleared, 1);
      final got = items(pages);
      expect(got['others']!.single, ['0', '0']);
      expect(got['mail']!.single, ['3', '1200']);
      expect((await ask(cmd('zstore', zd: 'clear=mine'))).single['code'], '400');
    });
  });

  test('zrestart: a phone cannot; a server answers first, then restarts',
      () async {
    final phone = await ask(cmd('zrestart'));
    expect(phone.single['code'], '501');
    final caps = items(await ask(cmd('zcaps')));
    expect([for (final c in caps['cmd']!) c.single], isNot(contains('zrestart')));
    var restarted = false;
    api.restart = () => restarted = true;
    final server = await ask(cmd('zrestart'));
    expect(server.single['code'], '202');
    expect(restarted, isFalse);
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(restarted, isTrue);
    final caps2 = items(await ask(cmd('zcaps')));
    expect([for (final c in caps2['cmd']!) c.single], contains('zrestart'));
    expect(caps2['api']!.single.single, '1');
  });
}
