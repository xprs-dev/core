// The archive keeps the newest identity row per field of a station. A stated
// other identity (6.3.3: `idtype:` + `data:`) carries none of the classic
// fields, and an empty set counted as "all covered": every stated Reticulum
// identity was deleted as it was filed, so no reader could reach a holder by
// it (bench 2026-12-08). One row per idtype, the newest, is kept.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_chain.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  final now = DateTime.utc(2026, 12, 8, 12).millisecondsSinceEpoch;

  setUp(() => dir = Directory.systemTemp.createTempSync('xprs-idcollapse'));
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  test('a stated identity is kept, the newest per idtype', () {
    a.init('${dir.path}/a.zx');
    void say(String w) =>
        a.admit(XprsPacket.parse(w)!, bearer: 'lan', nowMs: now);
    say('t:identity f:X3HOLD ts:2026-12-08_11:00:00 k:npub1aaaa');
    say('t:identity f:X3HOLD ts:2026-12-08_11:00:01 idtype:reticulum data:00112233445566778899aabbccddeeff');
    say('t:identity f:X3HOLD ts:2026-12-08_11:00:02 idtype:reticulum data:ffeeddccbbaa99887766554433221100');
    say('t:identity f:X3HOLD ts:2026-12-08_11:00:03 idtype:lxmf data:0123456789abcdef0123456789abcdef');
    say('t:identity f:X3HOLD ts:2026-12-08_11:00:04 nick:holder');
    a.flush();

    final wires = [
      for (final r in a.query(only: 'X3HOLD', types: const ['identity']))
        '${r['wire']}'
    ];
    final ret = wires.where((w) => w.contains('idtype:reticulum')).toList();
    expect(ret, hasLength(1), reason: 'one per idtype: ${wires.join(' | ')}');
    expect(ret.single, contains('data:ffeeddcc'), reason: 'the newest');
    expect(wires.where((w) => w.contains('idtype:lxmf')), hasLength(1));
    expect(wires.where((w) => w.contains(' k:')), hasLength(1));
    expect(wires.where((w) => w.contains('nick:')), hasLength(1));
  });

  test("an archiver's announcements: one row per fact that takes turns", () {
    a.init('${dir.path}/b.zx');
    a.followedKinds = const {'service'}; // as the receive policy always has
    void say(String w) =>
        a.admit(XprsPacket.parse(w)!, bearer: 'lan', nowMs: now);
    const head = 't:service f:X3FRAG serve:archive count:9';
    say('$head pos:38.7,-9.1 acc:10000 ts:2026-12-08_11:00:00');
    say('$head backup:ups uplink:lan ts:2026-12-08_11:10:00');
    say('$head ts:2026-12-08_11:20:00');
    say('$head uplink:wifi ts:2026-12-08_11:30:00');
    say('$head ts:2026-12-08_11:40:00');
    say('$head ts:2026-12-08_11:50:00');
    a.flush();
    final wires = [
      for (final r in a.query(only: 'X3FRAG', types: const ['service']))
        '${r['wire']}'
    ];
    expect(wires, hasLength(5), reason: wires.join(' | '));
    expect(wires.first, contains('11:50:00'), reason: 'the newest two');
    expect(wires[1], contains('11:40:00'));
    expect(wires.where((w) => w.contains('pos:')), hasLength(1));
    expect(wires.where((w) => w.contains('backup:ups')), hasLength(1),
        reason: 'still the only backup:');
    expect(wires.where((w) => w.contains('uplink:wifi')), hasLength(1));
    expect(wires.where((w) => w.contains('11:20:00')), isEmpty,
        reason: 'it held nothing the others do not');
  });

  test("a group's founding outlives its renames", () {
    // Each folder of Embaixada lost its founding to its first rename: the
    // rename carries k: and nick:, which covered every field the founding
    // had, so no reader but the founder's own archive could verify the
    // folder (2026-12-22).
    a.init('${dir.path}/c.zx');
    final r = Random(7);
    var d = BigInt.zero;
    for (var i = 0; i < 31; i++) {
      d = (d << 8) | BigInt.from(r.nextInt(256));
    }
    d += BigInt.one;
    final pub = Uint8List.fromList(XprsCrypto.publicKeyXOnly(d));
    final npub = NostrCrypto.encodeNpub(HEX.encode(pub));
    final f = XprsGroupAct.found(
        npub: npub, scalar: d, hold: const ['X3N5K5'], nick: 'Folder')!;
    expect(xprsIsFounding(f), isTrue);
    final g = f['f']!;
    a.admit(f, bearer: 'lan', nowMs: now);
    for (final n in ['Cryptos', 'Cryptos and coins']) {
      final at = now + 60000 * n.length;
      final p = XprsGroupAct.named(
          group: g, npub: npub, scalar: d, nick: n, nowMs: at)!;
      a.admit(p, bearer: 'lan', nowMs: at);
    }
    a.flush();
    final wires = [
      for (final r in a.query(only: g, types: const ['identity'])) '${r['wire']}'
    ];
    expect(wires.where((w) => xprsIsFounding(XprsPacket.parse(w)!)),
        hasLength(1), reason: wires.join(' | '));
    expect(wires.where((w) => w.contains('nick:Cryptos_and_coins')),
        hasLength(1));
  });
}
