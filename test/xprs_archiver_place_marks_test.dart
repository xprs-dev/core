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

  void wire({String? dial}) => a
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

  test('the facts take turns; every announcement is whole and fits',
      () async {
    wire(dial: 'x3w6zt.xprs.dev');
    final got = <XprsPacket>[];
    var t = 1765000000000;
    // The first announcement and the slices after it, one per sweep.
    for (var i = 0; i < 6; i++) {
      final w = await a.tick(nowMs: t, force: i == 0);
      t += 10 * 60 * 1000;
      if (w != null) got.add(XprsPacket.parse(w)!);
    }
    expect(got.length, greaterThan(1), reason: 'more than one slice');
    expect(got.length, lessThan(6), reason: 'then quiet until the hour');
    for (final p in got) {
      expect(p.fits, isTrue);
      expect(p['serve'], 'archive');
      expect(p['file'], isNotNull);
      expect(p['dial'], 'x3w6zt.xprs.dev');
    }
    final merged = xprsMergeServices(got.reversed.toList());
    expect(merged['pos'], '38.7,-9.1');
    expect(merged['acc'], '10000');
    for (final c in cond) {
      expect(merged[c.key], c.value, reason: c.key);
    }
  });

  test('a reader keeps each fact from the newest that carried it', () {
    XprsPacket s(String extra, String ts) =>
        XprsPacket.parse('t:service f:X3AAAA serve:archive $extra ts:$ts')!;
    final merged = xprsMergeServices([
      s('uplink:cellular', '2026-12-10_12:00:00'),
      s('pos:38.7,-9.1 acc:10000 uplink:lan', '2026-12-10_11:00:00'),
      s('pos:40.4,-3.7 backup:ups', '2026-12-10_10:00:00'),
    ]);
    expect(merged['uplink'], 'cellular', reason: 'the newest wins');
    expect(merged['pos'], '38.7,-9.1');
    expect(merged['acc'], '10000');
    expect(merged['backup'], 'ups');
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
