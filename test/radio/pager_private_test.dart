// A call to one pager is private; what is sent to every pager is news (owner, 31 December).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/radio/pocsag.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_origin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';
import 'package:xprs_core/src/services/xprs/xprs_send.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  const dapnet = 439987500, other = 466075000;
  final s = RadioService.instance;
  final door = <XprsPacket>[], passed = <String>[];
  late String call;

  /// As the network sends it: every letter one up.
  String up(String a) => String.fromCharCodes([for (final c in a.codeUnits) c + 1]);
  void page(int pager, String text, {int hz = dapnet}) => s.hear('pg',
      PagerMessage(pager, 3, 1200, Pocsag.plain(text), raw: text).encode(),
      hz: hz, carrier: 'pocsag');
  Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
  String took() => '${(radio()['traffic'] as List).first['took']}';

  setUp(() {
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(NostrKeyGenerator.generateKeyPair().nsec);
    door.clear();
    passed.clear();
    s
      ..person = (() => 'X1ME')
      ..deliver = ((w, bearer, freq) => door.add(XprsPacket.parse(utf8.decode(w))!))
      ..pass = ((w) async => passed.add(w));
    call = s.debugAdd('pg');
    s.set({'radio': call, 'add': '439.9875'});
    s.set({'radio': call, 'add': '466.075'});
    s.set({'radio': call, 'freq': '466.075', 'protocol': 'pagers', 'listen': true});
  });
  tearDown(() {
    DeviceIdentity.instance.resetForTest();
    s
      ..pass = null
      ..debugRemove('pg');
  });

  test('somebody else is called: seen at the radio, and nothing comes of it', () {
    page(1234567, 'dinner is ready');
    expect((took(), door.length, passed.length), ('read', 0, 0));
    page(1234567, 'dinner is ready');
    expect(took(), 'repeated');
  });

  test('my pager: a one-to-one message for me, given to nobody else', () {
    expect(s.set({'radio': call, 'pager': '12 34567'}), '');
    expect(radio()['pagers'], [{'number': '1234567', 'whose': 'X1ME'}]);
    page(1234567, 'dinner is ready');
    expect(took(), 'toYou');
    final p = door.single;
    expect((p['f'], p['d'], p['m'], p['scope']), ('PG1234567', 'X1ME', 'dinner is ready', null));
    expect(passed, isEmpty, reason: 'not to the neighbours');
    expect(XprsOrigin.of(p).name, 'Pager');
    expect(XprsOrigin.of(p).freq, '439.9875MHz');
    expect(XprsMailbox.worthKeeping(p), isFalse, reason: 'no station carries it');
    expect(XprsArchive.isCopied(p), isFalse);
    page(7654321, 'not mine');
    expect(door, hasLength(1));
    expect(s.set({'radio': call, 'noPager': '1234567'}), '');
    page(1234567, 'after it was taken away');
    expect((took(), door.length), ('read', 1));
    for (final no in ['0', '2097152', 'abc', '']) {
      expect(s.set({'radio': call, 'pager': no}), contains('between'), reason: no);
    }
  });

  test('news to every pager is said in the Regional chat, once, by its channel', () {
    // Channel 80, the third of its news.
    page(4520, '${String.fromCharCode(80 + 0x1f)}#${up('Storm tonight, stay home')}');
    final p = door.single;
    expect((took(), p['f'], p['m'], p['scope'], p['d']), ('said', 'PG0001080', 'Storm tonight, stay home', 'regional', null));
    expect(passed, hasLength(1));
    // The same for the other kind of pager.
    page(1080, 'Storm tonight, stay home');
    expect((took(), door.length), ('repeated', 1));
    page(4512, '1${String.fromCharCode(80 + 0x1f)}*${up('Weather')}');
    expect((took(), door.last.type, door.last['f'], door.last['nick']), ('service', 'identity', 'PG0001080', 'Weather'));
    // Channel 1 begins with a blank.
    page(4520, '${String.fromCharCode(0x20)}!${up('First')}');
    expect((door.last['f'], door.last['m']), ('PG0001001', 'First'));
    // Its owner does not want them.
    s.set({'radio': call, 'news': false});
    final had = door.length;
    page(1080, 'More rain');
    expect((took(), door.length), ('off', had));
  });

  test('clocks are nobody, and those numbers mean nothing on another network', () {
    for (final n in [8, 200, 208, 216, 224, 2504]) {
      page(n, 'XTIME=1200311226 $n');
      expect(took(), 'service', reason: '$n');
    }
    expect(s.debugHeard('pg', dapnet), 0, reason: 'a clock is no reason to stay');
    page(4520, 'call the ward', hz: other);
    page(1080, 'call me', hz: other);
    expect((took(), door.length), ('read', 0));
  });

  test('read back by the person it is for, with their signature, and by nobody else', () {
    final tmp = Directory.systemTemp.createTempSync('pager');
    final a = XprsArchive.instance;
    Uint8List pub(String k) => Uint8List.fromList(HEX.decode(NostrCrypto.derivePublicKey(k * 32)));
    a.init('${tmp.path}/a.zx');
    a.keyResolver = (c) => c == 'X1ME' ? pub('11') : c == 'X1YOU' ? pub('22') : null;
    addTearDown(() {
      a.keyResolver = null;
      a.close();
      tmp.deleteSync(recursive: true);
    });
    s.set({'radio': call, 'pager': '1234567'});
    page(1234567, 'dinner is ready');
    a.admit(door.single, bearer: 'uhf', tier: Tier.self);
    a.flush();
    expect(a.query(types: ['message'], limit: 5), hasLength(1));
    List<String> ask(String from, String only, String? key, String bearer, {String of = 'X3GW'}) {
      final since = '${DateTime.now().toUtc().subtract(const Duration(days: 1))}'.substring(0, 19).replaceAll(' ', '_');
      final p = XprsPacket.parse('t:command f:$from d:$of ts:${since.substring(0, 10)}_09:00:00 cmd:history kind:message since:$since only:$only')!;
      final all = XprsHistoryServer.instance.serveInline(
          key == null ? p : xprsSign(p, BigInt.parse(key * 32, radix: 16)), selfBase: of, bearer: bearer);
      expect(all, isNotEmpty, reason: 'it was answered');
      return [
        for (final w in all)
          if (w.contains('dinner')) w
      ];
    }

    // The device of the person themselves, and a station that is somebody else's.
    for (final bearer in ['rns', 'lan', 'ble']) {
      for (final of in ['X1ME', 'X3GW']) {
        expect(ask('X1YOU', 'X1ME', '22', bearer, of: of), isEmpty, reason: '$bearer $of');
      }
      expect(ask('X1ME', 'X1ME', null, bearer, of: 'X1ME'), isEmpty, reason: bearer);
      expect(ask('X1YOU', 'PG1234567', '22', bearer), isEmpty, reason: bearer);
      expect(ask('X1ME', 'X1ME', null, bearer), isEmpty, reason: bearer);
    }
    expect(ask('X1ME', 'X1ME', '11', 'rns', of: 'X1ME'), hasLength(1), reason: 'on their other device');
  });

  test('nobody can be answered there, and it says so', () {
    expect(xprsKindOf('PG1234567'), XprsKind.foreign);
    expect(xprsNetworkOf('PG1234567'), 'pager');
    expect(XprsMonitor.instance.foreignNickOf('PG0001234'), 'Pager 1234');
    expect(xprsNetworkOf('PG1ABC'), isNull, reason: 'a callsign of the Netherlands');
    expect(XprsSend.instance.message('PG1234567', 'thank you', private: true).code, -5);
  });
}
