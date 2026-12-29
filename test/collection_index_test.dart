// An archiver indexes a collection it never holds (plan-collections §2d,
// XPRS.md 12.9.2): the holder's announcement names it, the archiver keeps
// the catalog (names, sizes, hashes; no file), and the index then names the
// holder, with the size, for every file the collection lists. A second
// holder of the same collection adds itself, not another copy of the rows.
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_index_io.dart';
import 'package:xprs_core/src/services/collections/torrent_search_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show collectionCallsignOf;
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/xprs/xprs_holder_index.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:zx/zx.dart' show nsecEncode;

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 7));
  final keys = NostrKeyGenerator.generateKeyPair();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('collection_index_');
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
    // The torrents of these tests name this archive (12.9.2).
    XprsCollectionIndexer.instance
      ..answersFor = ((_) => true)
      ..sharesWith = ((_) => true);
  });
  tearDown(() async {
    await XprsCollectionIndexer.instance.stop();
    await XprsCollectionFollows.instance.stopForTest();
    XprsHolderIndex.instance?.close();
    XprsHolderIndex.instance = null;
    TorrentSearchIndex.instance?.close();
    TorrentSearchIndex.instance = null;
    DeviceIdentity.instance.resetForTest();
    dir.deleteSync(recursive: true);
  });

  Future<void> settle(bool Function() done) async {
    for (var i = 0; i < 600 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('an announced collection is indexed, never its files', () async {
    // The holder's collection, listed by reference (§2c): 300 files.
    final p = '${dir.path}/holder/films.zx';
    await Directory('${dir.path}/holder').create();
    final b = await XprsCollectionBook.create(p, name: 'Films', signKey: admin);
    String sha(int i) => 'f${i.toRadixString(16).padLeft(63, '0')}';
    await b.addRefs([
      for (var i = 0; i < 300; i++)
        (path: 'Films/f$i.mkv', size: 1000000 + i, shaHex: sha(i)),
    ], signKey: admin);
    final ref = (await b.id())!;

    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X3ARCH';
    fol.sendOverride = (_) async {};
    fol.rangeOverride = (h, r, off, len) async {
      if (h != 'X1HOLD' && h != 'X1TWOO') return null;
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        return (raf.readSync(off + len > size ? size - off : len), size);
      } finally {
        raf.closeSync();
      }
    };
    await fol.start(path: '${dir.path}/follows.json');
    final ix = XprsCollectionIndexer.instance..enabled = () => true;
    await ix.start(root: '${dir.path}/index');
    final x = XprsHolderIndex.instance!;

    XprsPacket announce(String holder, int size) => XprsPacket.parse(
        't:file f:$holder ts:2026-12-07_10:00:00 file:$ref size:$size count:300 '
        'tag:collection m:Films')!;

    ix.offer(announce('X1HOLD', File(p).lengthSync()));
    await settle(() => x.holdersOf(sha(299)).isNotEmpty);
    final c = x.collection(ref)!;
    expect(c.files, 300);
    expect(c.bytes, 300 * 1000000 + 299 * 300 ~/ 2);
    expect(c.holders, 1);
    final h = x.holdersOf(sha(42));
    expect(h.single.holder, 'X1HOLD');
    expect(h.single.size, 1000042);
    expect(h.single.ext, 'mkv');
    // The catalog is kept for indexing; nothing of it is a person's follow.
    expect(fol.follows, isEmpty);
    expect(fol.indexed.single.id, ref);

    // Its list is read here, once the collection said who it is.
    final d = BigInt.parse([for (var i = 0; i < 32; i++) (i + 7).toRadixString(16).padLeft(2, '0')].join(), radix: 16);
    final key = XprsCrypto.publicKeyXOnly(d);
    final hex = [for (final v in key) v.toRadixString(16).padLeft(2, '0')].join();
    final x6 = collectionCallsignOf(hex);
    final spool = XprsArchive.instance..init('${dir.path}/spool.zx');
    addTearDown(() {
      spool.keyResolver = null;
      spool.close();
    });
    Future<void> says(String ts, String more) async {
      final p = xprsSign(XprsPacket.parse('t:identity f:$x6 ts:$ts k:${NostrCrypto.encodeNpub(hex)}$more')!, d);
      spool.admit(p, bearer: 'rns', tier: Tier.followed);
      await spool.flushNow();
    }

    spool.keyResolver = (c) => c == x6 ? key : null;
    expect(await ix.listing(x6), isNull, reason: 'nothing says it is public');
    await says('2026-12-07_10:00:00', ' nick:Films');
    final got = (await ix.listing(x6))!;
    expect(got.lines.first.type, 'identity');
    expect(got.lines[1]['m'], 'Films');
    expect(got.lines.length, 302);
    expect(got.lines[2]['m'], 'Films/f0.mkv');
    expect(got.lines[2]['file'], xprsFileRefOf(sha(0), 'mkv'));
    spool.keyResolver = (c) => Uint8List(32);
    expect(await ix.listing(x6), isNull, reason: 'another key under the same callsign');
    spool.keyResolver = (c) => c == x6 ? key : null;
    await says('2026-12-07_11:00:00', '');
    expect(await ix.listing(x6), isNull, reason: 'private now: its identity has no name');
    await says('2026-12-07_12:00:00', ' nick:Films');
    expect(await ix.listing(x6), isNotNull);

    // A new version: only what it wrote is indexed.
    await b.addRefs([(path: 'Films/new.mkv', size: 5, shaHex: sha(999))], signKey: admin);
    ix.offer(announce('X1HOLD', File(p).lengthSync()));
    await settle(() => x.holdersOf(sha(999)).isNotEmpty);
    expect(x.collection(ref)!.files, 301);
    expect((await ix.listing(x6))!.lines.length, 303);

    // A second holder of the same collection: one more holder, the same rows.
    ix.offer(announce('X1TWOO', File(p).lengthSync()));
    await settle(() => x.holdersOf(sha(1)).length == 2);
    expect(x.holdersOf(sha(1)).map((e) => e.holder).toSet(), {'X1HOLD', 'X1TWOO'});
    expect(x.counts['members'], 301);
    expect(x.offeredBy('X1TWOO')!.files, 301);

    // The file server's miss names them (q:have, cmd:file 404 m:try).
    XprsFileServer.instance.holderIndex =
        (s) => [for (final e in x.holdersOf(s)) e.holder];
    final aired = <String>[];
    final code = XprsFileServer.instance.onCommand(
        XprsPacket.parse('t:command f:X1READ d:X3ARCH ts:2026-12-07_10:01:00 '
            'cmd:file file:${xprsFileRefOf(sha(7), 'mkv')}')!,
        selfBase: 'X3ARCH',
        from: 'X1READ',
        cmdId: 'abcdef',
        air: (c, {m}) => aired.add('$c ${m ?? ''}'));
    expect(code, 404);
    expect(aired.single, anyOf('404 try X1HOLD,X1TWOO', '404 try X1TWOO,X1HOLD'));
    await b.close();
  });

  test('an archive that is not the one announced is dropped', () async {
    final p = '${dir.path}/other.zx';
    final b = await XprsCollectionBook.create(p, name: 'Other', signKey: admin);
    await b.addRefs([(path: 'a.txt', size: 1, shaHex: 'b' * 64)], signKey: admin);
    await b.close();
    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X3ARCH';
    fol.sendOverride = (_) async {};
    fol.rangeOverride = (h, r, off, len) async {
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        return (raf.readSync(off + len > size ? size - off : len), size);
      } finally {
        raf.closeSync();
      }
    };
    await fol.start(path: '${dir.path}/follows.json');
    final ix = XprsCollectionIndexer.instance..enabled = () => true;
    await ix.start(root: '${dir.path}/index');
    final wrong = '${'Q' * 43}.zx';
    ix.offer(XprsPacket.parse('t:file f:X1LIAR ts:2026-12-07_10:00:00 file:$wrong '
        'size:${File(p).lengthSync()} count:1 tag:collection m:Other')!);
    await settle(() => ix.refused > 0);
    expect(ix.refused, 1);
    expect(XprsHolderIndex.instance!.holdersOf('b' * 64), isEmpty);
    expect(fol.indexed, isEmpty);
  });

  test('a holder not reached is asked again, and its catalog then indexed', () async {
    final p = '${dir.path}/holder/talks.zx';
    await Directory('${dir.path}/holder').create();
    final b = await XprsCollectionBook.create(p, name: 'Talks', signKey: admin);
    await b.addRefs([
      for (var i = 0; i < 20; i++)
        (path: 'Talks/t$i.ogg', size: 5000 + i, shaHex: 'e${i.toRadixString(16).padLeft(63, '0')}'),
    ], signKey: admin);
    final ref = (await b.id())!;
    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X3ARCH';
    fol.sendOverride = (_) async {};
    // Asleep for the first asks.
    var asleep = 3;
    fol.rangeOverride = (h, r, off, len) async {
      if (asleep > 0) {
        asleep--;
        return null;
      }
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        return (raf.readSync(off + len > size ? size - off : len), size);
      } finally {
        raf.closeSync();
      }
    };
    await fol.start(path: '${dir.path}/follows.json');
    final was = XprsCollectionIndexer.retryAfter;
    XprsCollectionIndexer.retryAfter = const [Duration(milliseconds: 100)];
    addTearDown(() => XprsCollectionIndexer.retryAfter = was);
    final ix = XprsCollectionIndexer.instance..enabled = () => true;
    await ix.start(root: '${dir.path}/index');
    ix.offer(XprsPacket.parse('t:file f:X1HOLD ts:2026-12-07_10:00:00 file:$ref '
        'size:${File(p).lengthSync()} count:20 tag:collection m:Talks')!);
    await settle(() => XprsHolderIndex.instance!.collection(ref)?.files == 20);
    expect(ix.retried, 3);
    expect(XprsHolderIndex.instance!.collection(ref)?.files, 20);
    expect(ix.json['waiting'], 0);
  });

  test('a holder behind another hub: its catalog is read from the archiver '
      'that handed the record, and served here in turn', () async {
    final p = '${dir.path}/holder/songs.zx';
    await Directory('${dir.path}/holder').create();
    final b = await XprsCollectionBook.create(p, name: 'Songs', signKey: admin);
    await b.addRefs([
      for (var i = 0; i < 42; i++)
        (path: 'Songs/s$i.ogg', size: 90000 + i, shaHex: 'c${i.toRadixString(16).padLeft(63, '0')}'),
    ], signKey: admin);
    final ref = (await b.id())!;
    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X3TTTT';
    fol.sendOverride = (_) async {};
    final asked = <String>[];
    // T reaches neither the holder nor X3FARR; S (X3SSSS), which handed it
    // the record, keeps the catalog.
    fol.rangeOverride = (h, r, off, len) async {
      asked.add(h);
      if (h != 'X3SSSS') return null;
      final raf = File(p).openSync();
      try {
        final size = raf.lengthSync();
        raf.setPositionSync(off);
        return (raf.readSync(off + len > size ? size - off : len), size);
      } finally {
        raf.closeSync();
      }
    };
    await fol.start(path: '${dir.path}/follows.json');
    final ix = XprsCollectionIndexer.instance..enabled = () => true;
    await ix.start(root: '${dir.path}/index');
    ix.offer(XprsPacket.parse('t:file f:X3ADKF ts:2026-12-07_10:00:00 file:$ref '
        'size:${File(p).lengthSync()} count:42 tag:collection via:X3FARR,X3SSSS,X1VISI '
        'm:Songs')!);
    final x = XprsHolderIndex.instance!;
    await settle(() => x.collection(ref)?.files == 42);
    expect(x.collection(ref)?.files, 42);
    expect(x.holdersOf('c${41.toRadixString(16).padLeft(63, '0')}').single.holder,
        'X3ADKF', reason: 'the holder is still who holds the files');
    expect(asked.take(2), ['X3ADKF', 'X3SSSS'],
        reason: 'the holder first, then the nearest archiver that handed it');
    expect(asked, isNot(contains('X3FARR')), reason: 'S answered first');
    expect(asked, isNot(contains('X1VISI')),
        reason: 'a person in via: keeps no catalog, and is not visited for one');

    // This archiver now serves its copy by the collection's ref, as S did.
    final hash = Uint8List.fromList([
      for (var i = 0; i < 64; i += 2)
        int.parse(xprsFileSha(ref)!.substring(i, i + 2), radix: 16)
    ]);
    final whole = File(p).readAsBytesSync();
    expect(await ix.readRangeAsync(hash, 10, 100), whole.sublist(10, 110));
    expect((await ix.pieceMaskAsync(hash, 1 << 20))!.size, whole.length);
    expect(await ix.readRangeAsync(Uint8List(32), 0, 10), isNull,
        reason: 'nothing else is served: no file, no other hash');
    await b.close();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a miss nobody is known to hold names a few other archivers', () {
    final fs = XprsFileServer.instance;
    final was = (fs.holderIndex, fs.otherArchivers);
    addTearDown(() => fs
      ..holderIndex = was.$1
      ..otherArchivers = was.$2);
    fs
      ..holderIndex = ((_) => const [])
      ..otherArchivers = (() => ['X3SSSS', 'X1READ', 'X3TTTT-2', 'X3SSSS', 'X3AAAA', 'X3BBBB', 'X3CCCC']);
    expect(fs.triesFor('a' * 64, asker: 'X1READ', self: 'X3TTTT'),
        ['X3SSSS', 'X3AAAA', 'X3BBBB'],
        reason: 'never the asker nor itself, no repeats, three at most');
    fs.holderIndex = ((_) => ['X3ADKF']);
    expect(fs.triesFor('a' * 64, asker: 'X1READ', self: 'X3TTTT'), ['X3ADKF'],
        reason: 'holders known: they are named, not archivers');
  });

  test('the files of a torrent that names other archives are not collected', () async {
    final p = '${dir.path}/holder/films.zx';
    await Directory('${dir.path}/holder').create();
    final b = await XprsCollectionBook.create(p, name: 'Films', signKey: admin);
    String sha(int i) => 'a${i.toRadixString(16).padLeft(63, '0')}';
    await b.addRefs([
      for (var i = 0; i < 30; i++) (path: 'Films/f$i.mkv', size: 1000 + i, shaHex: sha(i)),
    ], signKey: admin);
    final ref = (await b.id())!, x6 = collectionCallsignOf(NostrCrypto.decodeNpub((await b.admin())!));
    var reads = 0;
    final fol = XprsCollectionFollows.instance
      ..self = (() => 'X3ARCH')
      ..sendOverride = ((_) async {})
      ..rangeOverride = (h, r, off, len) async {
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
    await fol.start(path: '${dir.path}/follows.json');
    var named = false;
    final asked = <String>[];
    final ix = XprsCollectionIndexer.instance
      ..enabled = (() => true)
      ..answersFor = (c) {
        asked.add(c);
        return named;
      };
    await ix.start(root: '${dir.path}/index');
    final x = XprsHolderIndex.instance!, words = TorrentSearchIndex.instance!;
    XprsPacket said(String tag) => XprsPacket.parse(
        't:file f:X3HOLD ts:2026-12-29_10:00:00 file:$ref size:${File(p).lengthSync()} count:30 '
        'tag:$tag m:Films')!;

    // Its record is kept: that it exists, and who holds it.
    final elsewhere = ix.elsewhere;
    ix.offer(said('collection,${x6.toLowerCase()}'));
    await settle(() => ix.elsewhere > elsewhere);
    expect(asked, [x6]);
    expect(reads, 0, reason: 'nothing was fetched');
    expect(x.collection(ref)!.holders, 1);
    expect(x.collection(ref)!.files, 0);
    expect(x.holdersOf(sha(3)), isEmpty);
    expect(fol.indexed, isEmpty);

    // It names this archive now: the same announcement is taken up.
    named = true;
    ix.offer(said('collection,${x6.toLowerCase()}'));
    await settle(() => x.collection(ref)!.files == 30);
    expect(x.holdersOf(sha(3)).single.holder, 'X3HOLD');
    for (var i = 0; i < 100 && (await words.find('films')).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await words.find('films'), isNotEmpty);

    // Whose it is is not known (this archive was emptied): nothing is thrown
    // away, and it is asked for.
    named = false;
    var known = false;
    final where = <String>[];
    ix
      ..declared = ((_) => known)
      ..askWhere = where.add;
    ix.offer(said('collection'));
    await settle(() => where.isNotEmpty);
    expect(where.first, x6);
    expect(x.collection(ref)!.files, 30);
    expect(ix.forgotten, 0);

    // And names others now: the files are forgotten, the record stays.
    known = true;
    ix.offer(said('collection'));
    await settle(() => ix.forgotten > 0);
    expect(x.collection(ref)!.files, 0);
    expect(x.holdersOf(sha(3)), isEmpty);
    expect(await words.find('films'), isEmpty);
    expect(fol.indexed, isEmpty);
    expect(await File('${dir.path}/index/catalogs/${ref.replaceAll('.zx', '')}.zx').exists(), isFalse);
  });

  test('whose a record is, is said beside the word collection', () {
    expect(XprsCollectionIndexer.torrentInTags('collection,x6abcde'), 'X6ABCDE');
    expect(XprsCollectionIndexer.torrentInTags('collection'), isNull);
    expect(XprsCollectionIndexer.torrentInTags('collection,x3abcde,x6'), isNull);
    expect(XprsCollectionIndexer.torrentInTags(null), isNull);
  });
}
