// cmd:history file:<collection> only:<folder> since: (docs/plan-collections.md
// §3.1): the holder answers what changed under the folder since then, as
// signed t:file lines and a 200, from the collection, and 404 for a
// collection it does not hold. It does nothing until asked.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:zx/zx.dart' show nsecEncode;

String _ts(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  final u = t.toUtc();
  return '${u.year}-${two(u.month)}-${two(u.day)}_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
}

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
  final keys = NostrKeyGenerator.generateKeyPair();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('collection_history_');
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
  });
  tearDown(() {
    DeviceIdentity.instance.resetForTest();
    dir.deleteSync(recursive: true);
  });

  test('what changed under a folder since a time, answered from the collection',
      () async {
    File f(String n, String text) => File('${dir.path}/$n')..writeAsStringSync(text);
    final p = '${dir.path}/talks.zx';
    final b = await XprsCollectionBook.create(p, name: 'Talks', signKey: admin);
    await b.add([(f('a.mp4', 'talk a').path, 'Talks/a.mp4'),
      (f('n.txt', 'note').path, 'Notes/n.txt')], signKey: admin);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final seen = DateTime.now();
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await b.add([(f('b.mp4', 'talk b').path, 'Talks/Field Day/b.mp4'),
      (f('n2.txt', 'note 2').path, 'Notes/n2.txt')], signKey: admin);
    final id = await b.id();
    await b.close();
    expect(id, endsWith('.zx'));

    final served = XprsServedCollection(p);
    await served.start();
    expect(served.id, id);

    final dev = DeviceIdentity.instance;
    final srv = XprsHistoryServer.instance..install();
    final aired = <String>[];
    srv.txOverride = (key, bytes, ttl) async {
      aired.add(utf8.decode(bytes));
      return true;
    };
    addTearDown(() => srv.txOverride = null);

    Future<List<XprsPacket>> ask(String from, String file) async {
      aired.clear();
      final q = XprsPacket.parse('t:command f:$from d:${dev.callsign} '
          'ts:${_ts(DateTime.now())} cmd:history file:$file only:Talks/ since:${_ts(seen)}')!;
      XprsIngest.onCommand!(q, selfBase: dev.callsign, bearer: 'lan');
      for (var i = 0; i < 100 && !aired.any((w) => w.startsWith('t:result')); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return [for (final w in aired) XprsPacket.parse(w)!];
    }

    final got = await ask('X1ASKA', id!);
    // First the collection itself, by its name (a follower shows that,
    // never the hash), then what changed.
    final about = got.firstWhere((x) => x.type == 'file');
    expect(about['file'], id);
    expect(about['tag'], 'collection');
    expect(about['m'], 'Talks');
    final files = got.where((x) => x.type == 'file' && x['tag'] != 'collection').toList();
    expect(files, hasLength(1));
    expect(files.single['m'], 'Talks/Field Day/b.mp4');
    expect(files.single['name'], 'b.mp4');
    final sha = crypto.sha256.convert(utf8.encode('talk b')).bytes;
    expect(files.single['file'], '${base64Url.encode(sha).replaceAll('=', '')}.mp4');
    expect(xprsVerify(files.single, XprsCrypto.publicKeyXOnly(dev.scalar!)),
        XprsSigState.verified);
    expect(got.last['code'], '200');

    // The collection under its id: the newest version's bytes, by range.
    final idHex = [
      for (final x in base64Url.decode('${id.split('.').first}=')) x.toRadixString(16).padLeft(2, '0')
    ].join();
    final whole = XprsFileServer.instance.heldFile(idHex);
    expect(whole, isNotNull);
    expect(whole!.size, File(p).lengthSync());
    expect(crypto.sha256.convert(File(p).readAsBytesSync().sublist(0, 16)).toString(),
        crypto.sha256.convert((await served.readRangeAsync(
                Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(idHex.substring(i, i + 2), radix: 16)]),
                0, 16))!).toString());

    final none = await ask('X1ASKB', 'AAAAnotacollectionAAAAAAAAAAAAAAAAAAAAAAAA.zx');
    expect(none.where((x) => x.type == 'file'), isEmpty);
    expect(none.last['code'], '404');
    await served.stop();
  }, timeout: const Timeout(Duration(minutes: 3)));
}
