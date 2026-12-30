// A follower and a holder in one process: the follower asks the holder's
// history server what changed under a folder, gets news, fetches it when its
// switch says so, asks again from the newest change it saw, and keeps its
// follows across a restart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_keys.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart' show xprsIdentifier;
import 'package:xprs_core/src/services/xprs/xprs_sig.dart' show xprsSign, xprsVerify, XprsSigState;
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsParseTs, xprsNowTs;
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

  test('a follow from before following was hosting gets its copy of the list', () async {
    final follows = XprsCollectionFollows.instance;
    await follows.start(path: '${dir.path}/follows.json');
    follows.catalogPath = null;
    final old = await follows.follow('X6OLDY', '');
    final part = await follows.follow('X6PART', '', prefix: 'Talks/');
    expect(old.keepPath, isNull);
    follows.catalogPath = (id) => '${dir.path}/$id.zx';
    await follows.giveLists();
    expect(old.keepPath, '${dir.path}/X6OLDY.zx');
    expect(part.keepPath, isNull, reason: 'one folder of it is no copy');
    follows.catalogPath = null;
    await follows.unfollow(old.key);
    await follows.unfollow(part.key);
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

    // Who to ask for it, said by its own key: an archiver checks it
    // against the X6's identity (callsignMatchesKey takes X6).
    final decl = XprsPacket.parse(collectionHolderDeclaration(id, holder)!)!;
    expect(decl.type, 'mailbox');
    expect(decl['f'], id);
    expect(decl['hold'], holder);
    final pub = Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(XprsGroupKeys.instance.npubFor(id)!)));
    expect(xprsVerify(decl, pub), XprsSigState.verified);
    expect(NostrCrypto.callsignMatchesKey(id, NostrCrypto.decodeNpub(XprsGroupKeys.instance.npubFor(id)!)), isTrue);

    // Followed by its X6 alone, as a link names it: an archiver is asked
    // where it is, and its 404 `try` (the X6's own `t:mailbox hold:`)
    // names the holder, which is asked next.
    final toArchiver = <String>[];
    final send = fol.sendOverride!;
    // The first archiver is a board that cannot answer for an X6: a bare
    // 404. The second names the holder.
    // The archiver names two holders; the first is gone (it never answers),
    // the second one's answer makes it the holder.
    fol.archivers = () => ['X3BORD', 'X3ARCH'];
    fol.answerWithin = const Duration(milliseconds: 300);
    final toGone = <String>[];
    fol.sendOverride = (wire) async {
      final q = XprsPacket.parse(wire)!;
      final to = q['d'];
      if (to == 'X3GONE') return toGone.add(wire);
      if (to != 'X3ARCH' && to != 'X3BORD') return send(wire);
      toArchiver.add(wire);
      XprsIngest.dispatchResult(XprsPacket.of({
        't': 'result', 'f': to!, 'd': 'X1FOLW', 'ts': xprsNowTs(),
        'r': xprsIdentifier(q), 'code': '404', if (to == 'X3ARCH') 'm': 'try X3GONE,$holder',
      }));
    };
    final fw = await fol.follow(id, '', prefix: 'Talks/', mode: CollectionFetchMode.wifi);
    await settle(() => fw.holder.isNotEmpty);
    expect(toArchiver, hasLength(2), reason: 'both archivers asked at once');
    expect(toArchiver.every((w) => w.contains('only:$id')), isTrue);
    await settle(() => fw.holder == holder);
    expect(toGone, hasLength(1), reason: 'both named holders are asked at once');
    expect(fw.alt, ['X3GONE'], reason: 'kept, behind the one that answered');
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
    // A station that answers with nothing has no list: the next is read, and
    // alone it is no success.
    final real = fol.rangeOverride!;
    var none = true;
    fol.rangeOverride = (h, ref, off, len) async =>
        h == 'X3HOLD' || none ? (Uint8List(0), 0) : await real(h, ref, off, len);
    expect(await fol.keepNow(k.key), isFalse);
    none = false;
    expect(await fol.keepNow(k.key, also: ['X3NEXT']), isTrue);
    fol.rangeOverride = real;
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

  test('the list of a torrent is read by its key: no question is sent to '
      'the holder, and nobody has to answer one', () async {
    XprsGroupKeys.instance.init('${dir.path}/groups.zx');
    final g = XprsGroupKeys.instance.create(nick: 'Films', prefix: 'X6')!;
    final id = g.callsign;
    final admin = XprsGroupKeys.instance.nsecFor(id)!;
    final keyHex = NostrCrypto.decodeNpub(XprsGroupKeys.instance.npubFor(id)!);
    final p = '${dir.path}/films.zx';
    File('${dir.path}/a.mp4').writeAsStringSync('a film');
    final b = await XprsCollectionBook.create(p, name: 'Films', signKey: admin);
    await b.add([('${dir.path}/a.mp4', 'Old/a.mp4')], signKey: admin);
    await b.close();
    final served = XprsServedCollection(p);
    await served.start();
    addTearDown(served.stop);
    // The holder's side: its own file is named by the torrent's key.
    final key = Uint8List.fromList(HEX.decode(keyHex));
    expect((await served.pieceMaskAsync(key, 65536))!.size,
        File(p).lengthSync());

    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X1FOLW';
    fol.archivers = () => ['X3ARCH'];
    fol.catalogPath = (id) => '${dir.path}/copy-$id.zx';
    final got = <String>[];
    fol.onCatalog = (f) => got.add(f.id);
    final learned = <String>[], reached = <String>[];
    fol.learnKey = (x6, from) async {
      learned.add('$x6 $from');
      XprsIngest.dispatchHeard(XprsPacket.parse(
          await XprsServedCollection.historyAnswer(x6, '', null).then((l) =>
              l!.firstWhere((p) => p.type == 'identity').encode()))!);
    };
    fol.reachHolder = (h, by) async => reached.add('$h $by');
    fol.rangeOverride = (h, ref, off, len) async {
      if (h != 'X3HOLD') return null; // the archive keeps no copy yet
      final sha = Uint8List.fromList(base64Url.decode('${ref.split('.').first}='));
      expect(sha, key);
      final bytes = await served.readRangeAsync(sha, off, len);
      return bytes == null ? null : (bytes, File(p).lengthSync());
    };
    final sent = <XprsPacket>[];
    fol.sendOverride = (wire) async {
      final q = XprsPacket.parse(wire)!;
      sent.add(q);
      if (q['d'] != 'X3ARCH') return; // the holder's answer never arrives
      XprsIngest.dispatchResult(XprsPacket.of({
        't': 'result', 'f': 'X3ARCH', 'd': 'X1FOLW', 'ts': xprsNowTs(),
        'r': xprsIdentifier(q), 'code': '404', 'm': 'try X3HOLD',
      }));
    };
    addTearDown(() => fol
      ..catalogPath = null
      ..onCatalog = null
      ..learnKey = null
      ..reachHolder = null
      ..rangeOverride = null);
    await fol.start(path: '${dir.path}/follows.json');
    final f = await fol.follow(id, '');
    for (var i = 0; i < 100 && got.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(got, isNotEmpty);
    expect(learned.first, '$id X3ARCH');
    expect(reached, contains('X3HOLD X3ARCH'));
    expect(f.name, 'Films');
    expect(f.check, 'ok');
    final copy = await XprsCollectionBook.open(f.keepPath!);
    expect([for (final e in await copy.filesUnder('')) e.path], ['Old/a.mp4']);
    await copy.close();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a private collection is followed through its door alone: never asked '
      'on the open lanes, and told when not let in', () async {
    XprsGroupKeys.instance.init('${dir.path}/groups.zx');
    final g = XprsGroupKeys.instance.create(nick: 'Diary', prefix: 'X6')!;
    final id = g.callsign;
    final admin = XprsGroupKeys.instance.nsecFor(id)!;
    final p = '${dir.path}/diary.zx';
    File('${dir.path}/p1.txt').writeAsStringSync('page one');
    final b = await XprsCollectionBook.create(p, name: 'Diary', signKey: admin);
    await b.add([('${dir.path}/p1.txt', 'p1.txt')], signKey: admin);
    await b.close();
    XprsServedCollection.isPrivate = (_) => true;
    addTearDown(() => XprsServedCollection.isPrivate = null);
    final served = XprsServedCollection(p);
    await served.start();
    addTearDown(served.stop);
    expect(await XprsServedCollection.historyAnswer(id, '', null), isNull,
        reason: 'nothing on the open lanes');

    final fol = XprsCollectionFollows.instance;
    fol.self = () => 'X1FOLW';
    final aired = <String>[];
    fol.sendOverride = (wire) async => aired.add(wire);
    var letIn = true;
    final asked = <String>[];
    fol.doorHistoryOverride = (h, x6, since) async {
      asked.add('$h $x6');
      return letIn ? XprsServedCollection.memberHistory(x6, xprsParseTs(since)) : const [];
    };
    fol.rangeOverride = (h, ref, off, len) async {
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

    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    // Followed from a bare reference (@X6...): the door is asked first, and
    // letting this person in settles it as private.
    final f = await fol.follow(id, 'X1OWNR', unsure: true);
    await settle(() => f.check == 'ok');
    expect(f.private, isTrue);
    expect(f.unsure, isFalse);
    expect(asked.first, 'X1OWNR $id');
    expect([for (final n in f.news) n.path], ['p1.txt']);
    expect(f.name, 'Diary');
    expect(f.admin, isNotNull);
    expect(f.archive, endsWith('.zx'));
    expect(f.check, 'ok');
    expect(aired, isEmpty, reason: 'a private follow asks at the door only');

    // Taken out by its owner: the next ask is told so.
    letIn = false;
    await fol.askNow(f.key);
    expect(f.check, 'closed');
    expect(aired, isEmpty);

    // Kept across a restart as private.
    await fol.stopForTest();
    await fol.start(path: '${dir.path}/follows.json');
    expect(fol.follows.single.private, isTrue);

    // A reference to an open torrent: the door refuses, so it is asked on
    // the open lanes, and stays open.
    letIn = false;
    final open = await fol.follow('X6OPEN', 'X1OWNR', unsure: true);
    await settle(() => aired.isNotEmpty);
    expect(open.private, isFalse);
    expect(open.unsure, isFalse);
    expect(aired.single, contains('only:X6OPEN'));

    // An address says neither: nobody gives it openly, so its holder is asked at
    // the door as well, also while the open lanes are still being asked.
    final unknown = await fol.follow(id, 'X1OWNR', prefix: 'p');
    expect(unknown.private, isFalse);
    letIn = true;
    await fol.knock(unknown.key);
    expect(unknown.private, isTrue);
    letIn = false;
    await fol.unfollow(unknown.key);

    // Or it is private, and the owner has yet to say yes: a message to this
    // person is reason to knock again, and then it opens.
    expect(open.check, 'closed');
    await fol.unfollow(open.key);
    await fol.unfollow(f.key);
    final late = await fol.follow(id, 'X1OWNR', unsure: true);
    await settle(() => late.check == 'closed');
    expect(late.private, isFalse);
    letIn = true;
    final before = asked.length;
    XprsIngest.heardListeners.toList().forEach((l) => l(XprsPacket.of(
        {'t': 'message', 'f': 'X1OWNR', 'd': 'X5CLUB', 'ts': xprsNowTs(), 'm': 'hi'})));
    expect(asked, hasLength(before), reason: 'a group talking is no answer');
    late.askedMs -= 5000;
    XprsIngest.heardListeners.toList().forEach((l) => l(XprsPacket.of(
        {'t': 'message', 'f': 'X1OWNR', 'd': 'X1FOLW', 'ts': xprsNowTs(), 'x': 'sealed'})));
    await settle(() => late.check == 'ok');
    expect((late.private, late.check, late.name), (true, 'ok', 'Diary'));
    fol.doorHistoryOverride = null;
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a private one whose holder is not known: found, and only its door is asked, '
      'one holder after another', () async {
    final fol = XprsCollectionFollows.instance;
    final was = (fol.self, fol.archivers, fol.reachable, fol.reachHolder);
    final aired = <XprsPacket>[], doors = <String>[];
    addTearDown(() {
      fol
        ..sendOverride = null
        ..doorHistoryOverride = null
        ..self = was.$1
        ..archivers = was.$2
        ..reachable = was.$3
        ..reachHolder = was.$4;
    });
    fol
      ..self = (() => 'X1FOLW')
      ..archivers = (() => ['X3ARCH'])
      ..reachable = ((_) => true)
      ..reachHolder = ((_, _) async {})
      ..doorHistoryOverride = ((h, x6, since) async {
        doors.add(h);
        return h == 'X3AWAY'
            ? null
            : [XprsPacket.of({'t': 'file', 'f': x6, 'ts': xprsNowTs(), 'file': '${'A' * 43}.zx'})];
      })
      ..sendOverride = ((wire) async {
        final q = XprsPacket.parse(wire)!;
        aired.add(q);
        // The archive names who holds it; an open question to one of those
        // would be answered with somebody else to try.
        XprsIngest.dispatchResult(XprsPacket.of({
          't': 'result', 'f': q['d'], 'd': 'X1FOLW', 'ts': q['ts'],
          'r': xprsIdentifier(q), 'code': '404',
          'm': q['d'] == 'X3ARCH' ? 'try X3AWAY,X3HOLD' : 'try X3ARCH',
        }));
      });
    await fol.start(path: '${dir.path}/follows.json');
    final f = await fol.follow('X6DEAR', '', private: true);
    for (var i = 0; i < 60 && !doors.contains('X3HOLD'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(f.private, isTrue);
    expect(doors, containsAllInOrder(['X3AWAY', 'X3HOLD']));
    expect(f.holder, 'X3HOLD');
    expect({for (final q in aired) q['d']}, {'X3ARCH'}, reason: 'no holder asked in the open');
  });

  test('where is it: asked again the moment the archive can be reached', () async {
    final fol = XprsCollectionFollows.instance;
    final path = Completer<bool>();
    final aired = <String>[];
    var there = false;
    final was = (fol.self, fol.archivers, fol.reachable, fol.untilReachable);
    addTearDown(() {
      fol
        ..sendOverride = null
        ..self = was.$1
        ..archivers = was.$2
        ..reachable = was.$3
        ..untilReachable = was.$4;
    });
    fol
      ..self = (() => 'X1FOLW')
      ..archivers = (() => ['X3ARCH'])
      ..reachable = ((_) => there)
      ..untilReachable = ((_) => path.future)
      ..sendOverride = (wire) async => aired.add(wire);
    await fol.start(path: '${dir.path}/follows.json');
    await fol.follow('X6WHER', '');
    await pumpEventQueue();
    expect(aired, hasLength(1));
    there = true;
    path.complete(true);
    await pumpEventQueue();
    expect(aired, hasLength(2));
    expect(aired.last, contains('only:X6WHER'));
    await pumpEventQueue();
    expect(aired, hasLength(2), reason: 'reached: not a third time');
  });

  test('a key heard before is used at once, nobody is asked first', () async {
    final hex = HEX.encode(XprsCrypto.publicKeyXOnly(BigInt.from(77777)));
    final id = collectionCallsignOf(hex);
    RnsService.instance.recordCallsignPubkey(id, hex);
    final fol = XprsCollectionFollows.instance;
    final was = (fol.self, fol.archivers);
    final read = <String>[];
    fol
      ..self = (() => 'X1FOLW')
      ..archivers = (() => ['X3ARCH'])
      ..catalogPath = ((id) => '${dir.path}/copy-$id.zx')
      ..learnKey = ((x6, from) => Completer<void>().future) // never answers
      ..reachHolder = ((h, by) async {})
      ..sendOverride = ((_) async {})
      ..rangeOverride = (h, ref, off, len) async {
        read.add('$h $ref');
        return null;
      };
    addTearDown(() => fol
      ..self = was.$1
      ..archivers = was.$2
      ..catalogPath = null
      ..learnKey = null
      ..reachHolder = null
      ..sendOverride = null
      ..rangeOverride = null);
    await fol.start(path: '${dir.path}/follows.json');
    await fol.follow(id, 'X3HOLD');
    for (var i = 0; i < 40 && read.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(read.first, startsWith('X3HOLD '));
  });

  test('two keys with one short name: a link with the key is never led astray, '
      'the short name says that it is in doubt', () async {
    // Made by trying keys, as somebody who wants to imitate would: here with
    // names of two characters, a thousand tries, not a million.
    String hexOf(BigInt d) => HEX.encode(XprsCrypto.publicKeyXOnly(d));
    final mine = BigInt.from(4242);
    final x6 = torrentX6Of(hexOf(mine));
    XprsPacket says(BigInt d, String nick) => xprsSign(
        XprsPacket.parse('t:identity f:$x6 ts:${xprsNowTs()} '
            'k:${NostrCrypto.encodeNpub(hexOf(d))} nick:$nick')!,
        d);
    final fol = XprsCollectionFollows.instance;
    final was = (fol.self, fol.archivers);
    fol
      ..self = (() => 'X1FOLW')
      ..archivers = (() => const [])
      ..learnKey = ((x6, from) async {})
      ..reachHolder = ((h, by) async {})
      ..sendOverride = ((_) async {});
    addTearDown(() => fol
      ..self = was.$1
      ..archivers = was.$2
      ..learnKey = null
      ..reachHolder = null
      ..sendOverride = null);
    await fol.start(path: '${dir.path}/follows.json');

    await expectLater(fol.follow(x6, '', key: hexOf(BigInt.from(5))),
        throwsArgumentError, reason: 'not of this key at all');
    final f = await fol.follow(x6, '', key: hexOf(mine));
    expect((f.admin, f.pinned), (hexOf(mine), true));
    // An identity of a key the name does not come from changes nothing.
    XprsIngest.dispatchHeard(says(BigInt.from(5), 'Fake'));
    expect((f.admin, f.disputed, f.name), (hexOf(mine), false, ''));
    XprsIngest.dispatchHeard(says(mine, 'Films'));
    expect(f.name, 'Films');
    f.rival = hexOf(BigInt.from(5));
    expect(f.disputed, isFalse, reason: 'the link named the key');
    f.pinned = false;
    expect(f.disputed, isTrue, reason: 'by the short name nobody can know');
    // Kept over a restart.
    final again = CollectionFollow.fromJson(jsonDecode(jsonEncode(f.toJson())))!;
    expect((again.rival, again.disputed), (f.rival, true));
  });
}
