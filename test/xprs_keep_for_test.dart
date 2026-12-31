import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/collections/xprs_keep_for.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  const gb = 1 << 30;
  final key = 'ab' * 32, other = 'cd' * 32;
  late XprsKeepFor k;
  late Map<String, String> kept;
  late Map<String, int> weigh;
  setUp(() {
    kept = {};
    weigh = {};
    k = XprsKeepFor()
      ..kept = (() => kept)
      ..used = ((call, not) => [
            for (final e in kept.entries) if (e.value == call && e.key != not) weigh[e.key] ?? 0
          ].fold(0, (n, x) => n + x))
      ..keep = (call, h, room) async {
        kept[h] = call;
      }
      ..drop = (call, h) async {
        kept.remove(h);
      };
  });
  XprsPacket put(String keyHex, int bytes, String ts, {String from = 'X1ANA'}) => XprsPacket.parse(XprsKeepFor.ask(
          from: from, device: 'X3HOME', keyRef: xprsFileRefOf(keyHex, 'zx'), bytes: bytes, ts: '2026-12-29_$ts')
      .encode())!;
  Future<int> ask(XprsPacket p, {bool verified = true}) async =>
      (await k.asked(p, from: p['f']!, verified: verified, cmdId: 'c1')).code;

  test('nobody is allowed by default', () async {
    expect(XprsKeepFor.isAbout(put(key, gb, '10:00:00')), isTrue);
    expect(await ask(put(key, gb, '10:00:00')), 403);
    expect(kept, isEmpty);
  });

  test('allowed up to a size: taken, and no more than that', () async {
    k.allow('x1ana', 3 * gb);
    expect(await ask(put(key, 2 * gb, '10:00:00')), 202);
    weigh[key] = 2 * gb;
    expect(kept, {key: 'X1ANA'});
    final r = await k.asked(put(other, 2 * gb, '10:00:01'), from: 'X1ANA', verified: true, cmdId: 'c2');
    expect((r.code, r.size), (429, gb), reason: 'and how much is left');
    expect(await ask(put(other, gb, '10:00:02')), 202);
    expect(await ask(put(other, gb, '10:00:03', from: 'X1BEN')), 403, reason: 'somebody else');
  });

  test('whoever is given room signs what they ask: their key is looked for at once', () {
    final looked = <String>[];
    k.wantKey = looked.add;
    k.allow('x1ana', gb);
    k.allow('X1BEN', 0);
    expect(looked, ['X1ANA']);
  });

  test('not signed by them: nothing', () async {
    k.allow('X1ANA', gb);
    expect(await ask(put(key, 5, '10:00:00'), verified: false), 403);
    expect(kept, isEmpty);
  });

  test('allowed, but their key is not known yet: no no, and yes once it is', () async {
    final me = NostrKeyGenerator.generateKeyPair(), ana = NostrKeyGenerator.generateKeyPair();
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(me.nsec);
    final was = (XprsArchive.instance.keyResolver, XprsKeepFor.instance);
    final srv = XprsHistoryServer.instance..install();
    final aired = <String>[], looked = <String>[];
    srv.txOverride = (key, bytes, ttl) async {
      aired.add(utf8.decode(bytes));
      return true;
    };
    Uint8List? known;
    XprsArchive.instance.keyResolver = (c) => c == ana.callsign ? known : null;
    XprsKeepFor.instance = k;
    addTearDown(() {
      srv.txOverride = null;
      XprsArchive.instance.keyResolver = was.$1;
      XprsKeepFor.instance = was.$2;
      DeviceIdentity.instance.resetForTest();
    });
    k
      ..wantKey = looked.add
      ..allow(ana.callsign, gb);
    looked.clear();
    final d = BigInt.parse(NostrCrypto.decodeNsec(ana.nsec), radix: 16);
    final said = xprsSign(
        XprsKeepFor.ask(from: ana.callsign, device: DeviceIdentity.instance.callsign,
            keyRef: xprsFileRefOf(key, 'zx'), bytes: 5, ts: xprsNowTs()),
        d);
    Future<void> hear() async {
      XprsIngest.onCommand!(XprsPacket.parse(said.encode())!, selfBase: 'X1OWNR', bearer: 'rns');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    await hear();
    await hear(); // the same one over another way
    expect(aired, isEmpty);
    expect(looked, [ana.callsign]);
    // The courier says the same again; by now the key is here.
    known = XprsCrypto.publicKeyXOnly(d);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await hear();
    // Checked and signed on the crypto worker: longer than a moment on a busy
    // machine.
    for (var i = 0; i < 100 && aired.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(XprsPacket.parse(aired.single)!['code'], '202');
    expect(kept, {key: ana.callsign});
  });

  test('ended by the person, and an old ask does not bring it back', () async {
    k.allow('X1ANA', gb);
    final first = put(key, 5, '10:00:00');
    expect(await ask(first), 202);
    expect(await ask(put(key, 0, '11:00:00')), 200);
    expect(kept, isEmpty);
    expect(await ask(first), 408);
    expect(await ask(put(key, 0, '11:00:01')), 404);
  });

  test('200 once it is whole, once', () async {
    k.allow('X1ANA', gb);
    await ask(put(key, 5, '10:00:00'));
    expect(k.whole(key), ('X1ANA', 'c1'));
    expect(k.whole(key), isNull);
  });

  test('the owner takes it back; kept between starts', () {
    k.allow('X1ANA', gb);
    final again = XprsKeepFor()..import(k.export());
    expect(again.roomOf('X1ANA'), gb);
    again.allow('X1ANA', 0);
    expect(again.allowed, isEmpty);
    again.import('no');
  });

  test('the torrent is named by its whole key', () {
    expect(parseTorrentRef(torrentAddressOf(key))!.key, key);
  });
}
