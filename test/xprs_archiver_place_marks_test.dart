// An archiver's announcement (t:service) carries where it is and what keeps
// it going when they fit (XPRS.md 13.0.4, 15.1), so a station far away can
// put archivers in order of distance and show three marks for each.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archivers_known.dart';
import 'package:xprs_core/src/services/xprs/xprs_directory.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final key = BigInt.parse(
      '4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318',
      radix: 16);
  final a = XprsDirectoryAnnouncer.instance;
  const cond = [
    MapEntry('source', 'grid'),
    MapEntry('backup', 'ups'),
    MapEntry('uplink', 'lan'),
    MapEntry('plan', 'unlimited'),
  ];

  Future<XprsPacket> announce({String? dial}) async {
    a
      ..debugReset()
      ..isPublic = (() => true)
      ..entries = (() => const [])
      ..count = (() => 54275)
      ..selfCallsign = (() => 'X3W6ZT')
      ..signingKey = (() => key)
      ..dial = (() => dial)
      ..size = (() => '500MB')
      ..place = (() => (pos: '38.7,-9.1', acc: 10000))
      ..conditions = (() => cond);
    final wire = await a.tick(nowMs: 1765000000000, force: true);
    return XprsPacket.parse(wire!)!;
  }

  test('a short announcement carries the place and the conditions', () async {
    final p = await announce();
    expect(p.fits, isTrue);
    expect(p['pos'], '38.7,-9.1');
    expect(p['acc'], '10000');
    expect(p['uplink'], 'lan');
    expect(p['backup'], 'ups');
    expect(p['source'], isNull, reason: 'the grid is assumed');
    expect(p['plan'], isNull, reason: 'unlimited is assumed on a line');
  });

  test('a long one keeps the place and leaves the conditions out', () async {
    final p = await announce(dial: 'x3w6zt-long.xprs.dev');
    expect(p.fits, isTrue);
    expect(p['pos'], '38.7,-9.1');
    expect(p['backup'], isNull);
  });

  XprsKnownArchiver read(String extra) => XprsKnownArchiver.from(
      XprsPacket.parse('t:service f:X3AAAA serve:archive $extra '
          'ts:2026-12-10_10:00:00')!,
      null,
      nowMs: 1765360800000)!;

  test('the place and conditions are read from the announcement', () {
    final k = read('size:200GB pos:38.7,-9.1 acc:10000 source:grid '
        'backup:ups uplink:lan plan:unlimited');
    expect(k.country?.code, 'PT');
    expect(k.accM, 10000);
    expect(k.marks, (power: true, internet: true, storage: true));
    expect(k.metresFrom((lat: 38.72, lon: -9.14)), lessThan(10000));
    expect(k.metresFrom(null), isNull);
  });

  test('a phone on its battery and mobile data, and a full one, get fewer',
      () {
    final phone = read('size:5GB source:grid backup:battery uplink:cellular '
        'plan:limited');
    expect(phone.marks, (power: false, internet: false, storage: true));
    expect(phone.markCount, 1);
    final small = read('size:500MB source:solar backup:none uplink:wifi');
    expect(small.marks, (power: true, internet: true, storage: false));
    final full = read('size:50GB room:no');
    expect(full.marks.storage, isFalse);
    expect(read('').markCount, 0, reason: 'unknown is not a yes');
  });
}
