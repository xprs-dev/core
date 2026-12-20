// Copies stored before the codec put damaged via: back together
// (xprs_packet.dart, 2026-12-14) are put right once by the archive: dropped
// where the signed copy is held, else rewritten to it, and never scanned for
// again.
import 'dart:io';

import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/storage/store_db.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  final d = BigInt.parse('2f2e3d4c5b6a79881f2e3d4c5b6a79881f2e3d4c5b6a79881f2e3d4c5b6a7988', radix: 16);
  XprsCrypto.publicKeyXOnly(d);

  setUp(() => dir = Directory.systemTemp.createTempSync('xprs-via-fix'));
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  XprsPacket signed(String ts, String m) => xprsSign(
      XprsPacket.parse('t:message f:X1TEST ts:$ts m:$m')!, d);

  // What the parser before the repair kept of a cut copy: via: ahead of m:,
  // and the signature with a ' vi' inside the words, under an id of its own.
  XprsPacket damaged(XprsPacket p) => XprsPacket([
        for (final f in p.fields)
          if (f.key != 'm' && f.key != 'sig') f,
        const MapEntry('via', 'X3SQS6'),
        MapEntry('m', '${p['m']} sig:${p['sig']} vi'),
      ], oldOrder: true);

  test('dropped where the signed copy is held, rewritten where it is not, once', () {
    a.init('${dir.path}/a.zx');
    final held = signed('2026-12-10_12:04:40', 'held here too');
    final alone = signed('2026-12-10_12:05:00', 'only the damaged copy');
    final bad1 = damaged(held), bad2 = damaged(alone);
    expect(bad1.encode(), endsWith(' vi'));
    expect(xprsIdentifier(bad1), isNot(xprsIdentifier(held)));
    // Admitted now, a damaged copy is put right on the way in; the old
    // code stored it as it was, so those rows are written here directly.
    a.admit(held, bearer: 'lan');
    a.admit(alone, bearer: 'lan');
    a.flush();
    final aloneId = xprsIdentifier(alone);
    a.close();
    final db = openStoreDb('${dir.path}/a.zx');
    for (final (bad, from) in [(bad1, xprsIdentifier(held)), (bad2, aloneId)]) {
      db.execute(
          'INSERT INTO packets SELECT ?, ts, pts, type, fromc, toc, bearer, rssi, '
          'mine, own, sig, viac, heard, last, tier, ? FROM packets WHERE id = ?',
          [xprsIdentifier(bad), bad.encode(), from]);
    }
    db.execute('DELETE FROM packets WHERE id = ?', [aloneId]);
    db.execute('DELETE FROM fixes');
    db.dispose();
    a.init('${dir.path}/a.zx');
    expect(a.wireById(xprsIdentifier(bad1)), bad1.encode());

    expect(a.repairViaNow(), 2);
    expect(a.wireById(xprsIdentifier(bad1)), isNull);
    expect(a.wireById(xprsIdentifier(held)), held.encode());
    expect(a.wireById(xprsIdentifier(bad2)), isNull);
    final fixed = a.wireById(xprsIdentifier(alone));
    expect(fixed, '${alone.encode()} via:X3SQS6');
    expect(xprsVerify(XprsPacket.parse(fixed!)!, XprsCrypto.publicKeyXOnly(d)),
        XprsSigState.verified);

    expect(a.repairViaNow(), 0, reason: 'remembered as done');
  });

  // 2026-12-20, Global: a Bluetooth hop sent the tail of an earlier copy
  // after the real end. The old parser kept the signature and the path as
  // words, so the row was unsigned and had an identifier of its own.
  test('a copy with an old tail after via: is dropped or rewritten', () {
    a.init('${dir.path}/b.zx');
    final held = signed('2026-12-20_04:28:03', 'i mean donating is great');
    final alone = signed('2026-12-20_04:28:09', 'nobody else has this one');
    XprsPacket tailed(XprsPacket p) => XprsPacket([
          for (final f in p.fields)
            if (f.key != 'sig') f,
        ]).with_('m', '${p['m']} sig:${p['sig']} via:X3PTZM,X333SM\x00K9Y4,X333SM via:X3K9Y4');
    final bad1 = tailed(held), bad2 = tailed(alone);
    expect(bad1.has('sig'), isFalse);
    a.admit(held, bearer: 'rns');
    a.admit(alone, bearer: 'rns');
    a.flush();
    final aloneId = xprsIdentifier(alone);
    a.close();
    final db = openStoreDb('${dir.path}/b.zx');
    for (final (bad, from) in [(bad1, xprsIdentifier(held)), (bad2, aloneId)]) {
      db.execute(
          'INSERT INTO packets SELECT ?, ts, pts, type, fromc, toc, bearer, rssi, '
          'mine, own, ?, viac, heard, last, tier, ? FROM packets WHERE id = ?',
          [xprsIdentifier(bad), XprsSigState.unsigned.index, bad.encode(), from]);
    }
    db.execute('DELETE FROM packets WHERE id = ?', [aloneId]);
    db.execute('DELETE FROM fixes');
    db.dispose();
    a.init('${dir.path}/b.zx');

    expect(a.repairViaNow(), 2);
    expect(a.wireById(xprsIdentifier(bad1)), isNull);
    expect(a.wireById(xprsIdentifier(held)), held.encode());
    final fixed = a.wireById(aloneId);
    expect(fixed, '${alone.encode()} via:X3PTZM,X333SM');
    expect(a.repairViaNow(), 0, reason: 'remembered as done');
  });
}
