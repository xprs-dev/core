// A follower and a holder in one process: the follower asks the holder's
// history server what changed under a folder, gets news, fetches it when its
// switch says so, asks again from the newest change it saw, and keeps its
// follows across a restart.
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_keys.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:zx/zx.dart' show nsecEncode, ZxArchive, ZxSource;

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
  final keys = NostrKeyGenerator.generateKeyPair();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('collection_follow_');
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
  });
  tearDown(() async {
    await XprsCollectionFollows.instance.stopForTest();
    XprsGroupKeys.instance.close();
    DeviceIdentity.instance.resetForTest();
    dir.deleteSync(recursive: true);
  });

  test('follow a folder: news, fetched by the switch, asked again from the newest',
      () async {
    File f(String n, String text) => File('${dir.path}/$n')..writeAsStringSync(text);
    // The collection's own key, an X6, held by the holder (§2b.1).
    XprsGroupKeys.instance.init('${dir.path}/groups.zx');
    final g = XprsGroupKeys.instance.create(nick: 'Talks', prefix: 'X6')!;
    final id = g.callsign;
    final admin = XprsGroupKeys.instance.nsecFor(id)!;
    final p = '${dir.path}/talks.zx';
    final b = await XprsCollectionBook.create(p, name: 'Talks', signKey: admin);
    await b.add([(f('a.mp4', 'talk a').path, 'Talks/a.mp4'),
      (f('n.txt', 'note').path, 'Notes/n.txt')], signKey: admin);
    await b.close();
    final served = XprsServedCollection(p);
    await served.start();

    // The holder's history server, wired to the follower through the ingest
    // hooks, as the radio would.
    final holder = DeviceIdentity.instance.callsign;
    final srv = XprsHistoryServer.instance..install();
    srv.txOverride = (key, bytes, ttl) async {
      final a = XprsPacket.parse(utf8.decode(bytes))!;
      if (a.type == 'file' || a.type == 'identity') XprsIngest.dispatchHeard(a);
      if (a.type == 'result') XprsIngest.dispatchResult(a);
      return true;
    };
    addTearDown(() => srv.txOverride = null);
    // A stranger may ask twice an hour (31.2); this follower asks more.
    XprsHistoryServer.trusted = (c) => c == 'X1FOLW';
    addTearDown(() => XprsHistoryServer.trusted = null);

    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X1FOLW';
    fol.sendOverride = (wire) async {
      XprsIngest.onCommand!(XprsPacket.parse(wire)!, selfBase: holder, bearer: 'lan');
    };
    fol.onWifiOverride = () async => true;
    // The holder's collection read by range, as a station visit would.
    var reads = 0;
    fol.rangeOverride = (h, ref, off, len) async {
      reads++;
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        return (raf.readSync(off + len > size ? size - off : len), size);
      } finally {
        raf.closeSync();
      }
    };
    final fetched = <String>[];
    fol.fetchOverride = (n, _) async {
      fetched.add(n.path);
      return true;
    };
    await fol.start(path: '${dir.path}/follows.json');

    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    final fw = await fol.follow(id, holder, prefix: 'Talks/', mode: CollectionFetchMode.wifi);
    await settle(() => fetched.isNotEmpty);
    expect([for (final n in fw.news) n.path], ['Talks/a.mp4']);
    expect(fw.name, 'Talks', reason: 'the X6 says what it is called');
    expect(fw.admin, isNotNull, reason: 'its signed identity was verified');
    expect(fw.archive, endsWith('.zx'));
    expect(fw.check, 'ok');
    expect(fw.root, isNotNull);
    expect(reads, greaterThan(0));
    expect(fetched, ['Talks/a.mp4']);
    final seen1 = fw.seen!;

    // A new version: only what changed under the folder since then.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final e = await XprsCollectionBook.open(p);
    await e.add([(f('b.mp4', 'talk b').path, 'Talks/b.mp4'),
      (f('x.txt', 'other').path, 'Notes/x.txt')], signKey: admin);
    await e.close();
    await served.refresh();
    await fol.clearNews(fw.key);
    fetched.clear();
    final root1 = fw.root;
    await fol.askNow(fw.key);
    await settle(() => fetched.isNotEmpty);
    expect(fw.seen, isNot(seen1));
    expect([for (final n in fw.news) n.path], ['Talks/b.mp4']);
    expect(fetched, ['Talks/b.mp4']);
    expect(fw.root, isNot(root1));

    // A version nobody signed: news is shown, nothing is fetched.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final arch = await ZxArchive.open(p);
    await arch.add([ZxSource(f('c.mp4', 'talk c').path, storedAs: 'Talks/c.mp4')]);
    await arch.close();
    await served.refresh();
    fetched.clear();
    await fol.askNow(fw.key);
    await settle(() => fw.check == 'broken');
    expect([for (final n in fw.news) n.path], contains('Talks/c.mp4'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fetched, isEmpty);

    // Only told, not fetched.
    await fol.setMode(fw.key, CollectionFetchMode.notify);

    // The follows survive a restart.
    await fol.stopForTest();
    await fol.start(path: '${dir.path}/follows.json');
    final again = fol.follows.single;
    expect(again.prefix, 'Talks/');
    expect(again.mode, CollectionFetchMode.notify);
    expect(again.seen, fw.seen);
    expect(again.name, 'Talks');
    await served.stop();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a keeper copies the collection, then only each new tail, checked', () async {
    File f(String n, String text) => File('${dir.path}/$n')..writeAsStringSync(text);
    final p = '${dir.path}/talks.zx';
    final b = await XprsCollectionBook.create(p, name: 'Talks', signKey: admin);
    await b.add([(f('a.mp4', 'talk a' * 1000).path, 'Talks/a.mp4')], signKey: admin);
    final ref = (await b.id())!;
    final adminHex = NostrCrypto.decodeNpub((await b.admin())!);

    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X1KEEP';
    fol.sendOverride = (_) async {};
    var read = 0;
    fol.rangeOverride = (h, ref, off, len) async {
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        final bytes = raf.readSync(off + len > size ? size - off : len);
        read += bytes.length;
        return (bytes, size);
      } finally {
        raf.closeSync();
      }
    };
    await fol.start(path: '${dir.path}/follows.json');
    final copy = '${dir.path}/kept/talks.zx';
    await Directory('${dir.path}/kept').create();
    final k = await fol.keep('X6TALK', 'X3HOLD', copy);
    // What the holder's answer and the X6's identity tell a keeper.
    k
      ..archive = ref
      ..admin = adminHex;
    // An archive another key signs is not kept.
    k.admin = 'ab' * 32;
    expect(await fol.keepNow(k.key), isFalse);
    expect(File(copy).existsSync() && File(copy).lengthSync() > 0, isFalse);
    k.admin = adminHex;
    expect(await fol.keepNow(k.key), isTrue);
    expect(File(copy).readAsBytesSync(), File(p).readAsBytesSync());

    // A new version: only the tail crosses.
    await b.add([(f('b.mp4', 'talk b' * 1000).path, 'Talks/b.mp4')], signKey: admin);
    final before = File(copy).lengthSync();
    read = 0;
    expect(await fol.keepNow(k.key), isTrue);
    expect(File(copy).readAsBytesSync(), File(p).readAsBytesSync());
    expect(read, lessThan(File(p).lengthSync() - before + 64));
    final kept = await XprsCollectionBook.open(copy);
    expect((await kept.entries()).map((e) => e.path), ['Talks/a.mp4', 'Talks/b.mp4']);
    await kept.close();

    // A version nobody signed is not kept.
    await b.close();
    final arch = await ZxArchive.open(p);
    await arch.add([ZxSource(f('c.mp4', 'talk c').path, storedAs: 'Talks/c.mp4')]);
    await arch.close();
    final len = File(copy).lengthSync();
    expect(await fol.keepNow(k.key), isFalse);
    expect(File(copy).lengthSync(), len);
    expect(k.check, 'broken');
    expect(File('$copy.tail').existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
