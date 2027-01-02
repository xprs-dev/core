// The collections on this device for a screen (collection_shelf_io.dart):
// made from a folder, listed, browsed a level at a time, a file described
// with its companions, searched, added to; every result announced as
// {"ready":req} on core.collections and read once.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:reticulum/reticulum.dart' show MediaArchive, RnsIdentity;
import 'package:xprs_core/src/services/collections/hal_collections_io.dart';
import 'package:xprs_core/src/services/collections/torrent_change.dart';
import 'package:xprs_core/src/services/collections/torrent_desk_io.dart';
import 'package:xprs_core/src/services/collections/torrent_changes_io.dart';
import 'package:xprs_core/src/services/collections/torrent_tracker.dart';
import 'package:xprs_core/src/services/collections/torrent_vault_io.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show collectionCallsignOf;
import 'package:xprs_core/src/services/collections/collection_shelf_io.dart';
import 'package:xprs_core/src/services/collections/collection_stats_io.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_keys.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'dart:typed_data';
import 'package:xprs_core/src/services/power_state.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/collections/collection_door_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show XprsServedCollection;
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;
import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'dart:math' show Random;
import 'package:image/image.dart' as img;
import 'package:xprs_core/src/services/collections/collection_pool_io.dart';
import 'package:xprs_core/src/services/collections/collection.dart';
import 'package:xprs_core/src/storage/store_db.dart' show openStoreDb;

import 'support/founded_group.dart';

void main() {
  late Directory dir;
  final shelf = XprsCollectionShelf.instance;
  final events = <Map<String, dynamic>>[];
  final ready = StreamController<String>.broadcast();
  final listed = StreamController<void>.broadcast();

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('collection_shelf_');
    // A new collection mints its own X6 key into the group key store.
    XprsGroupKeys.instance.init('${dir.path}/groups.zx');
    shelf.publish = (topic, json) {
      final j = jsonDecode(json) as Map<String, dynamic>;
      events.add(j);
      if (j['ready'] is String) ready.add(j['ready'] as String);
      if (j.containsKey('list')) listed.add(null);
      return 1;
    };
    await XprsCollectionFollows.instance.start(path: '${dir.path}/follows.json');
    await shelf.start(dir: '${dir.path}/collections');
  });
  tearDown(() async {
    await shelf.stopForTest();
    await XprsCollectionFollows.instance.stopForTest();
    XprsGroupKeys.instance.close();
    dir.deleteSync(recursive: true);
  });

  /// Until no work runs on the shelf (a job ends with a forced word).
  Future<void> settled() async {
    if (shelf.jobs.isNotEmpty) {
      await shelf.jobChanges.firstWhere((_) => shelf.jobs.isEmpty).timeout(const Duration(minutes: 2));
    }
    expect(shelf.jobs, isEmpty, reason: 'the job ended');
  }

  Future<Map<String, dynamic>> result(String req) async {
    // A request that fails at once is answered before anyone listens.
    final now = shelf.takeResult(req);
    final String got;
    if (now != null) {
      got = now;
    } else {
      await ready.stream.firstWhere((r) => r == req).timeout(const Duration(minutes: 1));
      got = shelf.takeResult(req)!;
    }
    final j = jsonDecode(got) as Map<String, dynamic>;
    expect(shelf.takeResult(req), isNull, reason: 'a result is read once');
    return j;
  }

  /// The network of a test: whoever is asked gives [files] (by SHA-256, hex),
  /// a range at a time.
  Future<List<String>> givers(List<List<int>> files) async {
    final him = await RnsIdentity.generate();
    final by = {for (final f in files) sha256.convert(f).toString(): Uint8List.fromList(f)};
    final reached = <String>[];
    final dl = shelf.downloads;
    final wasTracker = dl.tracker, wasRange = dl.rangeOf, wasKnock = dl.knock;
    dl
      ..tracker = (TorrentTracker.debugFresh()
        ..self = (() => 'X3MEEEE')
        ..archives = (() => const [])
        ..tierOf = ((_) => 0)
        ..reach = (c, by) async {
          reached.add(c);
          return him;
        })
      ..knock = null
      ..rangeOf = (i, h, o, n) async {
        final f = by[[for (final x in h) x.toRadixString(16).padLeft(2, '0')].join()];
        return f == null ? null : (bytes: Uint8List.sublistView(f, o, o + n), size: f.length);
      };
    addTearDown(() => dl
      ..tracker = wasTracker
      ..knock = wasKnock
      ..rangeOf = wasRange);
    return reached;
  }

  /// Until nothing waits for a decision on [x6].
  Future<void> decided(String x6, {int left = 0}) async {
    final end = DateTime.now().add(const Duration(minutes: 1));
    while (shelf.submissions(x6).length > left && DateTime.now().isBefore(end)) {
      await listed.stream.first.timeout(const Duration(seconds: 2), onTimeout: () {});
    }
    expect(shelf.submissions(x6), hasLength(left));
    await settled();
  }

  String refOf(String words, String ext) =>
      xprsFileRefOf(sha256.convert(utf8.encode(words)).toString(), ext);

  test('names a torrent does not accept are left out, and it says which', () async {
    final src = Directory('${dir.path}/edge')..createSync();
    File('${src.path}/ok.txt').writeAsStringSync('generated');
    File('${src.path}/party 🎉.txt').writeAsStringSync('generated');
    File('${src.path}/Same.txt').writeAsStringSync('generated');
    File('${src.path}/same.txt').writeAsStringSync('generated');
    Directory('${src.path}/v1.2').createSync();
    File('${src.path}/v1.2/inside.txt').writeAsStringSync('generated');
    Directory('${src.path}/Música').createSync();
    File('${src.path}/Música/track (live).txt').writeAsStringSync('generated');
    shelf.create('n1', 'Edge', src.path);
    final id = (await result('n1'))['id'] as String;
    await settled();
    final row = shelf.list().single;
    expect(row.files, 3, reason: 'ok.txt, Same.txt and Música/track (live).txt');
    expect(row.left, 3);
    expect(row.leftSome.join(' | '), allOf(contains('party 🎉.txt'), contains('v1.2/'), contains('same.txt')));
    expect(row.toJson()['left'], 3);
    // A name in a catalog from before the rule (or somebody else's) is
    // flagged where it is listed.
    final key = XprsGroupKeys.instance.nsecFor(id)!;
    final b = await XprsCollectionBook.open(row.path!);
    await b.addRefs([(path: 'old ★.txt', size: 1, shaHex: List.filled(32, 'ab').join())], signKey: key);
    await b.close();
    shelf.browse('n0', id, '');
    final files = (await result('n0'))['files'] as List;
    final flagged = {for (final f in files) (f as Map)['name']: f['refused']};
    expect(flagged['old ★.txt'], 'unsupported character "★"');
    expect(flagged['ok.txt'], isNull);
    // Shared again once renamed: what that folder left out is forgotten.
    File('${src.path}/party 🎉.txt').renameSync('${src.path}/party.txt');
    File('${src.path}/same.txt').deleteSync();
    Directory('${src.path}/v1.2').renameSync('${src.path}/v1-2');
    shelf.add('n2', id, src.path);
    await result('n2');
    await settled();
    expect(shelf.list().single.left, 0);
    expect(shelf.list().single.files, 6, reason: 'five from the folder and old ★.txt listed by hand');
  });

  test('a collection made from a folder, browsed, described, searched and grown', () async {
    final src = Directory('${dir.path}/talks')..createSync();
    File('${src.path}/Talk.webm').writeAsStringSync('video');
    File('${src.path}/Talk.en.srt')
        .writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nthe hill digipeater\n');
    Directory('${src.path}/Old').createSync();
    File('${src.path}/Old/first.mp4').writeAsStringSync('old talk');
    File('${src.path}/.hidden').writeAsStringSync('not shared');

    shelf.create('c1', 'Field talks', src.path);
    final made = await result('c1');
    final id = made['id'] as String;
    // Its id is its own X6, whose key signs it (plan-collections §2b.1).
    expect(id, startsWith('X6'));
    expect(XprsGroupKeys.instance.nsecFor(id), isNotNull);
    expect(File(made['path'] as String).existsSync(), isTrue);
    await settled();
    expect(events.any((e) => e.containsKey('list')), isTrue);
    // Its progress was told, and the last word is that it is done.
    final told = [for (final e in events) if (e['progress'] == id) e];
    expect(told.last['state'], 'done');
    expect(told.last['done'], 3);
    expect(told.last['percent'], 100);

    final row = shelf.list().single;
    expect(row.role, 'own');
    expect(row.name, 'Field talks');
    expect(row.files, 3, reason: 'the hidden file is not shared');
    expect(row.version, greaterThanOrEqualTo(2));
    // Listed by reference: nothing copied, the archive is the catalog.
    expect(File(made['path'] as String).lengthSync(), lessThan(64 << 10));

    shelf.browse('b1', id, '');
    final top = await result('b1');
    expect(top['folders'], [
      {'name': 'Old', 'files': 1, 'bytes': 8}
    ]);
    expect([for (final f in top['files'] as List) f['name']], ['Talk.en.srt', 'Talk.webm']);
    expect(top['more'], isFalse);

    shelf.browse('b2', id, 'Old/');
    expect([for (final f in (await result('b2'))['files'] as List) f['path']], ['Old/first.mp4']);

    shelf.describe('d1', id, 'Talk.webm');
    final d = await result('d1');
    expect(d['file']['name'], 'Talk.webm');
    expect([for (final c in d['companions'] as List) c['name']], ['Talk.en.srt']);

    // Open hands the system the file where it is: nothing to copy.
    final handed = <String>[];
    final was = CoreHost.openFile;
    CoreHost.openFile = (p) async {
      handed.add(p);
      return true;
    };
    addTearDown(() => CoreHost.openFile = was);
    shelf.open('o1', id, 'Old/first.mp4');
    expect((await result('o1'))['opened'], isTrue);
    expect(handed.single, '${Directory(src.path).absolute.path}/Old/first.mp4');

    shelf.search('s1', id, 'first');
    expect([for (final f in (await result('s1'))['files'] as List) f['path']], ['Old/first.mp4']);

    final more = File('${dir.path}/notes.txt')..writeAsStringSync('notes');
    // The new version reaches the list by the book's own event.
    final grown = listed.stream
        .firstWhere((_) => shelf.list().single.files == 4)
        .timeout(const Duration(minutes: 1));
    shelf.add('a1', id, more.path, at: 'Docs');
    expect((await result('a1'))['queued'], isFalse);
    await grown;
    await settled();
    shelf.describe('d3', id, 'Docs/notes.txt');
    expect((await result('d3'))['file']['byref'], isTrue);
    // Found by the start of its hash, as a torrent reference names it.
    final notesSha = sha256.convert(utf8.encode('notes')).toString();
    shelf.describe('d4', id, '', sha: notesSha.substring(0, 12).toUpperCase());
    expect((await result('d4'))['file']['path'], 'Docs/notes.txt');
    shelf.describe('d5', id, '', sha: '000000000000');
    expect((await result('d5'))['error'], contains('no file'));

    shelf.describe('d2', 'nope.zx', 'x');
    expect((await result('d2'))['error'], contains('not available on this device'));
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('somebody submits a file; a moderator accepts one and refuses another', () async {
    final src = Directory('${dir.path}/days')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('a');
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    expect(await shelf.setSending(x6, true), isNull);
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    final reached = await givers([utf8.encode('the closing talk')]);
    final listBytes = File(shelf.list().single.path!).lengthSync();

    // Two files sent to the collection by somebody else (§2b.3).
    for (final w in [
      't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:00 file:${refOf('the closing talk', 'mp4')} size:16 name:closing.mp4 m:Videos/ the closing talk',
      't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:01 file:BBBB.mp4 size:9 name:spam.mp4 m:buy now',
    ]) {
      XprsIngest.dispatchHeard(XprsPacket.parse(w)!);
    }
    final waiting = shelf.submissions(x6);
    expect([for (final s in waiting) s['name']], ['closing.mp4', 'spam.mp4']);
    expect(shelf.list().single.news, 2);

    shelf.accept('a1', x6, waiting.first['sub'] as String);
    final took = await result('a1');
    expect(took['path'], 'Videos/closing.mp4');
    expect(took['taking'], isTrue, reason: 'fetched like any file, not while somebody waits');
    await decided(x6, left: 1);
    expect(reached, contains('X1OTHR'), reason: 'who sent it has it');
    shelf.browse('b1', x6, 'Videos/');
    expect([for (final f in (await result('b1'))['files'] as List) f['name']], ['closing.mp4']);
    // Listed by reference where it lies, never packed into the list every
    // follower downloads; and no download of the owner's any more.
    shelf.describe('d1', x6, 'Videos/closing.mp4');
    expect((await result('d1'))['file']['byref'], isTrue);
    final lies = File(shelf.diskOf(shelf.list().single.path!, 'Videos/closing.mp4')!);
    expect(lies.path, contains('Field days (received)/Videos/closing.mp4'));
    expect(lies.readAsStringSync(), 'the closing talk');
    expect(shelf.downloads.all, isEmpty);
    expect(File(shelf.list().single.path!).lengthSync() - listBytes, lessThan(64 << 10));
    // The collection says that it is decided: every moderator's list drops it.
    expect(sent.single, allOf(contains('t:moderate f:$x6'), contains('add:file'), contains('sig:')));
    sent.clear();
    // Looked at again, it stays (its folder is one of the torrent's sources).
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    expect(shelf.list().single.files, 2);

    final told = <String>[];
    shelf
      ..archivesOf = ((_) => ['X3ARCH'])
      ..handTo = (to, w) async {
        told.add('$to $w');
        return true;
      };
    expect(await shelf.refuse(x6, waiting.last['sub'] as String), isTrue);
    expect([for (final t in told) t.split(' ').first], ['X3ARCH', 'X1OTHR'],
        reason: 'each archive of the torrent, and who sent it');
    expect(sent.single, contains('t:moderate f:$x6 d:$x6'));
    expect(sent.single, contains('hide:message'));
    expect(sent.single, contains('sig:'));
    expect(shelf.submissions(x6), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a moderator decides a submission; the device with the key adds it', () async {
    final src = Directory('${dir.path}/days')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('a');
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    expect(await shelf.setSending(x6, true), isNull);
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    await givers([utf8.encode('the closing talk')]);

    // Appointed by its X6 (§2b.2): the grant is signed as the collection.
    final mod = NostrCrypto.generateKeyPair();
    Uint8List hex(String h) => Uint8List.fromList(
        [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
    shelf.keyFor = (c) => c == 'X1MODR' ? hex(mod.publicKeyHex) : null;
    expect(await shelf.appoint(x6, 'X1NOKY'), contains('public key'));
    expect(await shelf.appoint(x6, 'X1MODR'), isNull);
    expect(shelf.moderators(x6), [
      {'call': 'X1MODR', 'asked': true}
    ]);
    expect(sent.single, contains('t:moderate f:$x6 d:$x6'));
    expect(sent.single, contains('grant:X1MODR role:mod'));
    final grant = xprsIdentifier(XprsPacket.parse(sent.single)!);
    final d = BigInt.parse(mod.privateKeyHex, radix: 16);
    XprsPacket signed(String w) => xprsSign(XprsPacket.parse(w)!, d);

    XprsIngest.dispatchHeard(XprsPacket.parse(
        't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:00 file:${refOf('the closing talk', 'mp4')} size:16 name:closing.mp4 m:Videos/ talk')!);
    final sub = shelf.submissions(x6).single['sub'] as String;

    // Somebody else's "add" is nobody's decision.
    XprsIngest.dispatchHeard(
        XprsPacket.parse('t:moderate f:X1OTHR d:$x6 ts:2026-12-01_10:01:00 r:$sub add:file')!);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(shelf.submissions(x6), hasLength(1));

    // Nothing they decide counts before they accept (10.3.1).
    XprsIngest.dispatchHeard(signed('t:moderate f:X1MODR d:$x6 ts:2026-12-01_10:01:30 r:$sub add:file'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(shelf.submissions(x6), hasLength(1));
    XprsIngest.dispatchHeard(signed('t:moderate f:X1MODR d:$x6 ts:2026-12-01_10:01:40 r:$grant accept:mod'));
    expect(shelf.moderators(x6), [
      {'call': 'X1MODR'}
    ]);

    // The moderator's, signed with their key, adds it.
    XprsIngest.dispatchHeard(signed('t:moderate f:X1MODR d:$x6 ts:2026-12-01_10:02:00 r:$sub add:file'));
    expect((await result('mod:$sub'))['path'], 'Videos/closing.mp4');
    await decided(x6);

    expect(await shelf.dismiss(x6, 'X1MODR'), isTrue);
    expect(sent.last, contains('revoke:X1MODR'));
    expect(shelf.moderators(x6), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('an accepted file takes no name that is taken, goes on after a start, and comes once', () async {
    final src = Directory('${dir.path}/days')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('the file of the owner');
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    expect(await shelf.setSending(x6, true), isNull);
    shelf.send = (w) async {};
    void sends(String words, String name, int second) => XprsIngest.dispatchHeard(XprsPacket.parse(
        't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:0$second file:${refOf(words, 'txt')} size:${words.length} name:$name m:-')!);
    sends('another file called a', 'a.txt', 0);
    sends('the file of the owner', 'copy.txt', 1);
    String sub(String name) => shelf.submissions(x6).firstWhere((s) => s['name'] == name)['sub'] as String;

    // In the torrent already, under another name: nothing is fetched.
    shelf.accept('a1', x6, sub('copy.txt'));
    expect(await result('a1'), {'already': true, 'path': 'a.txt'});
    expect(shelf.submissions(x6), hasLength(1));

    // Nobody gives it now: it waits, says so, and is still wanted after a start.
    await givers(const []);
    shelf.accept('a2', x6, sub('a.txt'));
    expect((await result('a2'))['path'], 'a (2).txt');
    expect(shelf.submissions(x6).single['taking'], isTrue);
    await shelf.stopForTest();
    await givers([utf8.encode('another file called a')]);
    await shelf.start(dir: '${dir.path}/collections');
    expect(shelf.submissions(x6).single['taking'], isTrue);
    await decided(x6);
    shelf.browse('b1', x6, '');
    final files = {for (final f in (await result('b1'))['files'] as List) (f as Map)['name']: f['size']};
    expect(files, {'a.txt': 21, 'a (2).txt': 21});
    expect(File('${src.path}/a.txt').readAsStringSync(), 'the file of the owner');
    expect(Directory(src.path).listSync(), hasLength(1), reason: 'nothing is put among the files of the owner');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('what the collection says is decided leaves the list of a moderator', () async {
    final owner = NostrCrypto.generateKeyPair();
    final x6 = collectionCallsignOf(owner.publicKeyHex);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async {};
    fol.self = () => 'X1MODR';
    (await fol.follow(x6, 'X3HOLD')).admin = owner.publicKeyHex;
    shelf.self = () => 'X1MODR';
    shelf.send = (w) async {};
    final d = BigInt.parse(owner.privateKeyHex, radix: 16);
    XprsPacket own(String w) => xprsSign(XprsPacket.parse(w)!, d);
    XprsIngest.dispatchHeard(own('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:00:00 grant:X1MODR role:mod'));
    await shelf.answerAsked(x6, true);
    for (var i = 0; i < 2; i++) {
      XprsIngest.dispatchHeard(XprsPacket.parse(
          't:file f:X1OTHR d:$x6 ts:2026-12-01_10:01:0$i file:${refOf('file $i', 'txt')} size:6 name:f$i.txt m:-')!);
    }
    final subs = [for (final s in shelf.submissions(x6)) s['sub']];
    expect(subs, hasLength(2));
    // Nobody signed this one: it decides nothing.
    XprsIngest.dispatchHeard(XprsPacket.parse('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:02:00 r:${subs[0]} add:file')!);
    expect(shelf.submissions(x6), hasLength(2));
    XprsIngest.dispatchHeard(own('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:02:01 r:${subs[0]} add:file'));
    XprsIngest.dispatchHeard(own('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:02:02 r:${subs[1]} hide:message'));
    expect(shelf.submissions(x6), isEmpty);
  });

  test('a file sent from the disk is given from where it lies, and what became of it is heard', () async {
    final owner = NostrCrypto.generateKeyPair();
    final x6 = collectionCallsignOf(owner.publicKeyHex);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async {};
    fol.self = () => 'X1ME';
    (await fol.follow(x6, 'X3HOLD')).admin = owner.publicKeyHex;
    shelf.self = () => 'X1ME';
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    shelf.archivesOf = (_) => ['X3ARCH'];
    shelf.handTo = (_, _) async => true;
    final me = NostrCrypto.generateKeyPair();
    shelf.signMine = (w) async => xprsSign(XprsPacket.parse(w)!, BigInt.parse(me.privateKeyHex, radix: 16)).encode();
    final f = File('${dir.path}/my talk.mp4')..writeAsStringSync('spoken on the hill');
    expect(await shelf.addToOthers(x6, f.path, at: 'Videos', why: 'from saturday'), {'reading': true, 'waiting': true});
    await settled();
    final wire = XprsPacket.parse(sent.where((w) => w.startsWith('t:file')).single)!;
    expect(wire.encode(), startsWith('t:file f:X1ME d:$x6 '));
    expect((wire['tag'], wire['m']), ('collection', 'from saturday'));
    final it = shelf.sent(x6).single;
    expect((it['sub'], it['state'], it['files']), (xprsIdentifier(wire), 'waiting', 1));
    final content = (await TorrentChanges.instance.contentOf(wire['file']!))!;
    expect((content.steps.single.path, content.why), ('Videos/my talk.mp4', 'from saturday'));
    final sha = sha256.convert(utf8.encode('spoken on the hill')).toString();
    expect(content.steps.single.sha, sha);
    final held = XprsFileServer.instance.heldFile(sha);
    expect(utf8.decode((await held!.reader!(0, held.size))!), 'spoken on the hill');
    await expectLater(shelf.addToOthers(x6, '${dir.path}/nothing.mp4'), throwsA(isA<StateError>()));
    await expectLater(shelf.removeFrom(x6, 'Videos/my talk.mp4'), throwsA(isA<StateError>()));

    // The archives are asked what became of it, as the person who sent it.
    sent.clear();
    shelf.askArchives();
    expect(sent.single, startsWith('t:command f:X1ME d:X3ARCH '));
    expect(sent.single, contains('cmd:history only:$x6'));

    final d = BigInt.parse(owner.privateKeyHex, radix: 16);
    final act = XprsPacket.parse('t:moderate f:$x6 d:$x6 ts:2027-01-01_10:00:00 r:${it['sub']} hide:message m:we have this one')!;
    XprsIngest.dispatchHeard(act); // signed by nobody
    expect(shelf.sent(x6).single['state'], 'waiting');
    XprsIngest.dispatchHeard(xprsSign(act, d));
    expect((shelf.sent(x6).single['state'], shelf.sent(x6).single['why']), ('refused', 'we have this one'));
    expect(XprsFileServer.instance.heldFile(sha), isNull, reason: 'refused: nobody needs it from here');
    await shelf.stopForTest();
    await shelf.start(dir: '${dir.path}/collections');
    expect(shelf.sent().single['state'], 'refused');

    // Closed by its owner: said before anything is read.
    XprsIngest.dispatchHeard(xprsSign(XprsPacket.parse('t:moderate f:$x6 d:$x6 ts:2027-01-01_11:00:00 state:closed')!, d));
    await expectLater(shelf.addToOthers(x6, f.path), throwsA(predicate((e) => '$e'.contains('submissions are disabled'))));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('an own torrent with others: moved and removed stays so when its folder is looked at again', () async {
    final src = Directory('${dir.path}/days')..createSync();
    Directory('${src.path}/Talks').createSync();
    for (final (n, w) in [('Talks/one.txt', 'one'), ('Talks/two.txt', 'two'), ('readme.txt', 'read')]) {
      File('${src.path}/$n').writeAsStringSync(w);
    }
    shelf.self = () => 'X1ME';
    shelf.send = (w) async {};
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    Future<Set<String>> files() async => {
          for (final e in await CollectionBookPool.instance.use(shelf.list().single.path!, (b) => b.entries())) e.path
        };

    // A moderator, with the key they were named with, renames and removes.
    final mod = NostrCrypto.generateKeyPair();
    final d = BigInt.parse(mod.privateKeyHex, radix: 16);
    Uint8List hex(String h) => Uint8List.fromList(
        [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
    shelf.keyFor = (c) => c == 'X1MODR' ? hex(mod.publicKeyHex) : null;
    expect(await shelf.appoint(x6, 'X1MODR'), isNull);
    final shaTwo = sha256.convert(utf8.encode('two')).toString();
    final a = await TorrentChanges.instance.write(TorrentChange([
      const TorrentStep.move('Talks/', 'Videos/'),
      TorrentStep.remove('Videos/two.txt', was: shaTwo),
    ]));
    XprsIngest.dispatchHeard(xprsSign(
        XprsPacket.parse('t:file f:X1MODR d:$x6 ts:${xprsNowTs(DateTime.now().millisecondsSinceEpoch + 2000)} '
            'file:${a.ref.replaceFirst('file:', '')} size:${a.size} tag:collection')!, d));
    await TorrentChanges.instance.idle();
    expect(await files(), {'Videos/one.txt', 'readme.txt'});
    expect(shelf.list().single.files, 2);
    expect(shelf.diskOf(shelf.list().single.path!, 'Videos/one.txt'), '${src.path}/Talks/one.txt');
    expect(XprsFileServer.instance.heldFile(shaTwo), isNull, reason: 'taken out: not given any more');
    expect((await shelf.team(x6))['rows'], [containsPair('call', 'X1MODR')]);

    // The owner adds a file to the folder that is called otherwise now.
    File('${src.path}/Talks/three.txt').writeAsStringSync('three');
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    expect(await files(), {'Videos/one.txt', 'Videos/three.txt', 'readme.txt'});

    // The owner does the same, and takes back what the moderator did.
    await shelf.moveIn(x6, 'readme.txt', 'about.txt');
    await shelf.removeFrom(x6, 'Videos/three.txt', why: 'twice');
    var h = await shelf.historyOf(x6);
    expect([for (final x in h) (x['who'], x['why'], x['folder'])],
        [('', 'twice', null), ('', null, null), ('', null, true), ('X1MODR', null, null), ('', null, true)]);
    await shelf.undo(x6, h.first['id'] as String);
    expect(await files(), {'Videos/one.txt', 'Videos/three.txt', 'about.txt'});
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    expect(await files(), {'Videos/one.txt', 'Videos/three.txt', 'about.txt'});
    // After a start as well, and the one who has a role still has it.
    await shelf.stopForTest();
    await XprsCollectionFollows.instance.stopForTest();
    await XprsCollectionFollows.instance.start(path: '${dir.path}/collections/follows.json');
    await shelf.start(dir: '${dir.path}/collections');
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    expect(await files(), {'Videos/one.txt', 'Videos/three.txt', 'about.txt'});
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('kept in ZX: packed by itself, read without the originals, taken out again, and as one file on another device', () async {
    final src = Directory('${dir.path}/days')..createSync();
    Directory('${src.path}/Talks').createSync();
    final film = List.generate(200000, (i) => (i * 7919) & 255);
    File('${src.path}/Talks/one.mp4').writeAsBytesSync(film);
    File('${src.path}/readme.txt').writeAsStringSync('read me');
    shelf.send = (w) async {};
    shelf.self = () => 'X1ME';
    shelf.create('c1', 'Field days', src.path, zx: true);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    Future<void> packed(int files) async {
      final end = DateTime.now().add(const Duration(seconds: 40));
      int here() => TorrentVault.instance.archives(x6).fold(0, (n, a) => n + a.files);
      while ((here() != files || shelf.list().single.job != null) && DateTime.now().isBefore(end)) {
        await listed.stream.first.timeout(const Duration(milliseconds: 500), onTimeout: () {});
      }
      expect((here(), shelf.list().single.job), (files, null));
    }

    await packed(2);
    var how = await shelf.keptHow(x6);
    expect((how['zx'], (how['archives'] as List).single['files'], how['twice']), (true, 2, 200007));
    // The person deletes the originals: nothing is lost, and looking again takes
    // nothing out.
    File('${src.path}/Talks/one.mp4').deleteSync();
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    await packed(2);
    expect(shelf.list().single.files, 2);
    final sha = sha256.convert(film).toString();
    final held = XprsFileServer.instance.heldFile(sha)!;
    expect(await held.reader!(1000, 500), film.sublist(1000, 1500));
    String? opened;
    shelf.open('o1', x6, 'Talks/one.mp4', to: (p) async {
      opened = p;
      return true;
    });
    expect((await result('o1'))['opened'], isTrue);
    expect(File(opened!).readAsBytesSync(), film);

    // A changed file: the earlier content is kept, and comes back.
    File('${src.path}/readme.txt').writeAsStringSync('another text');
    expect(await shelf.rescan(x6, asked: true), isTrue);
    await settled();
    await packed(3);
    final old = (await shelf.contentsOf(x6, 'readme.txt'))['rows'] as List;
    expect(old.single['size'], 7);
    await shelf.bringBack(x6, 'readme.txt', old.single['sha'] as String);
    shelf.describe('d1', x6, 'readme.txt');
    expect((await result('d1'))['file']['size'], 7);

    // As one file, opened where nobody has heard of it and there is no network.
    final one = await shelf.saveAsOne(x6, dir.path);
    expect((one['files'], one['missing'], one['file']), (2, 0, '${dir.path}/Field days.zx'));
    expect((await shelf.freeRoom(x6))['files'], 1, reason: 'the content that is not in the torrent any more');

    // Out of ZX again: back where it was.
    expect(await shelf.keepFiles(x6, zx: false), {'zx': false});
    await packed(0);
    expect(File('${src.path}/Talks/one.mp4').readAsBytesSync(), film);
    expect(File('${src.path}/readme.txt').readAsStringSync(), 'another text', reason: 'a file of the person is not written over');
    expect(File('${src.path}/readme (2).txt').readAsStringSync(), 'read me', reason: 'nor is what the torrent had lost');
    expect((await shelf.keptHow(x6))['zx'], isFalse);

    // Removed while a file is only in an archive: it is written to its folder first,
    // and no archive is left behind.
    await shelf.keepFiles(x6, zx: true);
    await packed(2);
    File('${src.path}/Talks/one.mp4').deleteSync();
    how = await shelf.keptHow(x6);
    expect((how['only'], how['only_bytes']), (1, film.length));
    final zx = (how['archives'] as List).single['file'] as String;
    halCollectionsRequest({'op': 'forget', 'id': x6});
    final end = DateTime.now().add(const Duration(seconds: 40));
    while (shelf.list().isNotEmpty && DateTime.now().isBefore(end)) {
      await listed.stream.first.timeout(const Duration(milliseconds: 500), onTimeout: () {});
    }
    expect(shelf.list(), isEmpty);
    expect(File('${src.path}/Talks/one.mp4').readAsBytesSync(), film);
    expect(File(zx).existsSync(), isFalse);

    await shelf.stopForTest();
    await XprsCollectionFollows.instance.stopForTest();
    final other = Directory('${dir.path}/other')..createSync();
    XprsCollectionFollows.instance.sendOverride = (_) async {};
    await XprsCollectionFollows.instance.start(path: '${other.path}/collections/follows.json');
    await shelf.start(dir: '${other.path}/collections');
    final got = await shelf.openOne('${dir.path}/Field days.zx');
    expect((got['id'], got['name'], got['files'], got['wrong']), (x6, 'Field days', 2, null));
    shelf.browse('b1', x6, '');
    expect((await result('b1'))['files'], hasLength(1));
    final desk = TorrentDesk(
        cwd: dir.path, home: dir.path, shared: () => {}, share: (_, _) {},
        place: ({String to = '', bool? move, void Function(int left)? each}) async => {}, online: () async => false);
    halCollectionsRequest({'op': 'level', 'id': x6, 'path': '', 'req': 'L1'}, desk: desk);
    final top = await result('L1');
    expect((top['folders'] as List).single['have'], film.length);
    shelf.browse('b2', x6, 'Talks');
    expect(((await result('b2'))['files'] as List).single['dl']['state'], 'done');
    shelf.open('o2', x6, 'Talks/one.mp4', to: (p) async {
      opened = p;
      return true;
    });
    expect((await result('o2'))['opened'], isTrue);
    expect(File(opened!).readAsBytesSync(), film);
    await expectLater(shelf.openOne('${src.path}/readme.txt'), throwsA(isA<StateError>()));
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('asked to moderate a followed collection; accepting answers its X6', () async {
    final owner = NostrCrypto.generateKeyPair();
    final x6 = collectionCallsignOf(owner.publicKeyHex);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async {};
    fol.self = () => 'X1MODR';
    final f = await fol.follow(x6, 'X3HOLD');
    f.admin = owner.publicKeyHex; // its verified identity, as a holder's answer gives it
    shelf.self = () => 'X1MODR';
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    final d = BigInt.parse(owner.privateKeyHex, radix: 16);

    // A grant nobody signed is nothing; the X6's own is a question.
    XprsIngest.dispatchHeard(XprsPacket.parse('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:00:00 grant:X1MODR role:mod')!);
    expect(shelf.list().single.asked, isFalse);
    final g = xprsSign(XprsPacket.parse('t:moderate f:$x6 d:$x6 ts:2026-12-01_10:00:01 grant:X1MODR role:mod')!, d);
    XprsIngest.dispatchHeard(g);
    expect(shelf.list().single.asked, isTrue);
    expect(shelf.list().single.moderating, isFalse);

    expect(await shelf.answerAsked(x6, true), isTrue);
    expect(sent.single, startsWith('t:moderate f:X1MODR d:$x6 '));
    expect(sent.single, contains('r:${xprsIdentifier(g)} accept:mod'));
    expect(shelf.list().single.moderating, isTrue);
    expect(shelf.list().single.asked, isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('keeping a copy that has not arrived yet: still read from the news', () async {
    final owner = NostrCrypto.generateKeyPair();
    final x6 = collectionCallsignOf(owner.publicKeyHex);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async {};
    fol.rangeOverride = (h, ref, off, len) async => null; // the holder is not in reach
    final f = await fol.follow(x6, 'X3HOLD');
    expect(f.keepPath, '${dir.path}/collections/$x6.zx', reason: 'every follow has its list here');
    await shelf.keep(x6, 'X3HOLD');
    final row = shelf.list().single;
    expect(row.role, 'followed', reason: 'no copy here yet');
    expect(row.keeping, isTrue);
    shelf.browse('b1', x6, '');
    final r = await result('b1');
    expect(r['error'], isNull, reason: 'it reads the news, not a file that is not there');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a large folder is listed by reference, served from where it is, and can be cancelled',
      () async {
    final src = Directory('${dir.path}/big')..createSync();
    for (var i = 0; i < 30; i++) {
      File('${src.path}/clip$i.mp4').writeAsBytesSync(List.filled(200 << 10, i));
    }
    shelf.create('c1', 'Big', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();

    final zx = shelf.list().single.path!;
    // 6 MB of files; the archive stays a catalog.
    expect(File(zx).lengthSync(), lessThan(128 << 10));
    expect(shelf.list().single.files, 30);
    // Each file is served from its place on disk, by its hash.
    shelf.describe('d1', id, 'clip7.mp4');
    final ref = (await result('d1'))['file']['ref'] as String;
    final held = XprsFileServer.instance.heldFile(
        [for (final b in base64Url.decode('${ref.split('.').first}=')) b.toRadixString(16).padLeft(2, '0')].join());
    expect(held, isNotNull);
    // Read where it is (not copied, not registered one by one).
    expect(await held!.reader!(0, 4), [7, 7, 7, 7]);
    expect(held.size, 200 << 10);

    // Cancelled half way: what was listed stays listed.
    final more = Directory('${dir.path}/more')..createSync();
    for (var i = 0; i < 40; i++) {
      File('${more.path}/take$i.mp4').writeAsBytesSync(List.filled(400 << 10, i));
    }
    shelf.add('a1', id, more.path, at: 'More');
    await result('a1');
    expect(shelf.cancel(id), isTrue);
    await settled();
    final cancelled = [for (final e in events) if (e['progress'] == id) e].last;
    expect(cancelled['state'], 'cancelled');
    expect(shelf.list().single.files, inInclusiveRange(30, 70));

    // Added again: what is listed already is not read twice.
    shelf.add('a2', id, more.path, at: 'More');
    await result('a2');
    await settled();

    expect(shelf.list().single.files, 70);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a kept collection\'s file listed by reference is fetched from its '
      'holder when opened, and checked', () async {
    // Bench 2026-12-08: a desktop kept a phone's collection, whose files the
    // phone lists where they lie; Open looked for the phone's path on the
    // desktop and failed without a word.
    final src = Directory('${dir.path}/big')..createSync();
    for (var i = 0; i < 30; i++) {
      File('${src.path}/clip$i.mp4').writeAsBytesSync(List.filled(200 << 10, i));
    }
    shelf.create('c1', 'Big', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final own = shelf.list().single.path!;

    // Another device keeps a copy: same catalog, nothing of it on its disk.
    await shelf.stopForTest();
    final kept = '${dir.path}/kept/copy.zx';
    Directory('${dir.path}/kept').createSync();
    File(own).copySync(kept);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async {};
    fol.rangeOverride = (h, ref, off, len) async => null;
    await fol.keep(id, 'X3HOLD', kept);
    await shelf.start(dir: '${dir.path}/elsewhere');
    expect(shelf.list().single.role, 'kept');

    // Opened: known by its hash, read from whoever has it (the holder its
    // follow knows), kept on this device, and opened from there.
    var send = Uint8List.fromList(List<int>.filled(200 << 10, 7));
    final reached = <String>[];
    final him = await RnsIdentity.generate();
    final dl = shelf.downloads;
    final wasTracker = dl.tracker, wasRange = dl.rangeOf;
    dl
      ..tracker = (TorrentTracker.debugFresh()
        ..self = (() => 'X3MEEEE')
        ..archives = (() => const [])
        ..tierOf = ((_) => 0)
        ..reach = (c, by) async {
          reached.add(c);
          return him;
        })
      ..rangeOf = (i, h, o, n) async =>
          (bytes: Uint8List.sublistView(send, o, o + n), size: send.length);
    addTearDown(() => dl
      ..tracker = wasTracker
      ..rangeOf = wasRange);
    final opened = <String>[];
    final was = CoreHost.openFile;
    CoreHost.openFile = (p) async {
      opened.add(p);
      return true;
    };
    addTearDown(() => CoreHost.openFile = was);
    shelf.open('o1', id, 'clip7.mp4');
    expect((await result('o1'))['opened'], isFalse, reason: 'on its way');
    bool done(int i) => events.any((e) =>
        e['download'] is String &&
        e['path'] == 'clip$i.mp4' &&
        e['state'] == 'done');
    for (var i = 0; i < 200 && !done(7); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(reached.toSet(), {'X3HOLD'});
    shelf.open('o3', id, 'clip7.mp4');
    expect((await result('o3'))['opened'], isTrue);
    expect(File(opened.single).readAsBytesSync(), List.filled(200 << 10, 7));

    // A folder that is here already is no error (2026-12-29: `xprs get` said
    // " is not in the torrent" once it had everything, and could not keep it).
    const seven = 'clip7.mp4';
    shelf.download('d1', id, '');
    final all = await result('d1');
    expect([all['files'], all['here'], all['error']], [29, 1, null]);
    for (final d in dl.all.toList()) {
      if (d.path != seven && d.path != 'clip8.mp4') await dl.remove(d.shaHex);
    }
    shelf.download('d2', id, 'nothing here');
    expect((await result('d2'))['error'], contains('nothing here is not in'));

    // Bytes that are not the file listed are never taken for it.
    send = Uint8List.fromList(List<int>.filled(200 << 10, 9));
    shelf.open('o2', id, 'clip8.mp4');
    await result('o2');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(done(8), isFalse);
    expect(opened, hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the default fetch gives the bytes the archive holds', () async {
    // Bench 2026-12-08: it read the archive with `<b64u>.<ext>`, which the
    // archive does not take, and answered nothing for a file it held.
    final store = MediaArchive.forDirectory('${dir.path}/media');
    final bytes = Uint8List.fromList(List.generate(5000, (i) => i & 0xff));
    store.putBytes(bytes, 'bin');
    final sum = sha256.convert(bytes).toString();
    final wasA = CoreHost.mediaArchive, wasF = MediaFetch.instance.archive;
    CoreHost.mediaArchive = () => store;
    MediaFetch.instance.archive = () => store;
    addTearDown(() {
      CoreHost.mediaArchive = wasA;
      MediaFetch.instance.archive = wasF;
    });
    final fresh = XprsCollectionShelf.debugFresh();
    expect(await fresh.fetchFile(xprsFileRefOf(sum, 'bin'), 'X3HOLD', bytes.length),
        bytes);
  });

  test('an archive nothing names (an interrupted copy) is removed at start', () async {
    await shelf.stopForTest();
    final home = Directory('${dir.path}/collections')..createSync(recursive: true);
    final orphan = File('${home.path}/Half-made.zx')..writeAsBytesSync(List.filled(4096, 1));
    File('${orphan.path}.zx-lock').writeAsStringSync('');
    await shelf.start(dir: home.path);
    expect(orphan.existsSync(), isFalse);
    expect(File('${orphan.path}.zx-lock').existsSync(), isFalse);
    // The collections' own stores are not orphans.
    expect(File('${home.path}/collections.zx').existsSync(), isTrue);
  });

  test('its owner says what a file is, in a version every follower reads; the shelf sums what it shares',
      () async {
    final src = Directory('${dir.path}/films')..createSync();
    File('${src.path}/a.webm').writeAsStringSync('twelve bytes');
    File('${src.path}/Docs/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('four');
    shelf.create('c1', 'Films', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final before = shelf.list().single.version;

    shelf.describeAs('d1', id, 'a.webm',
        title: ' The hill ', description: 'From the top', tags: ['radio', ' ', 'hill']);
    final d = await result('d1');
    expect(d['file']['title'], 'The hill');
    expect(d['file']['description'], 'From the top');
    expect(d['file']['tags'], ['radio', 'hill']);
    await listed.stream.first.timeout(const Duration(seconds: 10));
    expect(shelf.list().single.version, greaterThan(before), reason: 'a new signed version');
    shelf.browse('b1', id, '');
    final top = await result('b1');
    expect([for (final f in top['files'] as List) f['title']], ['The hill']);
    // Cleared again with empty words.
    shelf.describeAs('d2', id, 'a.webm');
    expect((await result('d2'))['file']['title'], isNull);
    // Only an own collection's files are described here.
    shelf.describeAs('d3', 'X6NONE', 'a.webm', title: 'x');
    expect((await result('d3'))['error'], isNotNull);

    final st = shelf.stats();
    expect(st['own'], 1);
    expect(st['followed'], 0);
    expect(st['files'], 2);
    expect(st['bytes'], 16);
    expect((st['days'] as List).length, CollectionStats.days);
  });

  test('a folder of thousands shows progress at once, versions by the batch, jobs queue',
      () async {
    final src = Directory('${dir.path}/card')..createSync();
    for (var d = 0; d < 40; d++) {
      final sub = Directory('${src.path}/d$d')..createSync();
      for (var i = 0; i < 100; i++) {
        File('${sub.path}/f$i.jpg').writeAsStringSync('$d/$i');
      }
    }
    XprsCollectionShelf.batchMax = 1500;
    addTearDown(() => XprsCollectionShelf.batchMax = 20000);
    final versions = <int>[];
    final sub = XprsCollectionBook.versions.listen((v) => versions.add(v.generation));
    addTearDown(sub.cancel);
    final t = Stopwatch()..start();
    final firstWord = shelf.jobChanges.first;
    shelf.create('c1', 'Card', src.path);
    final id = (await result('c1'))['id'] as String;
    // Told before a single file is read: it is looking at the folder.
    final j = await firstWord;
    expect(t.elapsedMilliseconds, lessThan(1000));
    expect(j.state, anyOf('queued', 'running'));
    // A second collection waits for the first.
    final other = Directory('${dir.path}/other')..createSync();
    File('${other.path}/a.txt').writeAsStringSync('a');
    shelf.create('c2', 'Other', other.path);
    await result('c2');
    expect([for (final x in shelf.jobs) x.state], ['running', 'queued']);
    await settled();
    final row = shelf.list().firstWhere((r) => r.id == id);
    expect(row.files, 4000);
    // 4000 files at most 1500 a version: three versions, not twenty.
    expect(versions.length, inInclusiveRange(3, 6));
    // Browsing asks for one level: forty folders with their counts.
    shelf.browse('b1', id, '');
    final top = await result('b1');
    expect((top['folders'] as List).length, 40);
    // Each folder weighs what its files do ('0/0' to '0/99').
    final d0 = [for (var i = 0; i < 100; i++) '0/$i'.length].fold(0, (a, b) => a + b);
    expect((top['folders'] as List).first, {'name': 'd0', 'files': 100, 'bytes': d0});
    expect(row.bytes, isNotNull);
    shelf.browse('b2', id, 'd3/');
    expect(((await result('b2'))['files'] as List).length, 100);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('on battery a job reads its share, waits for the charger and goes on; '
      'the host hashes', () async {
    final src = Directory('${dir.path}/films')..createSync();
    // 100 files of 20 KiB: the host gets 64 a group, and the share on
    // battery (1 MiB) is read by the first.
    for (var i = 0; i < 100; i++) {
      File('${src.path}/film$i.mp4').writeAsBytesSync(List.filled(20 << 10, i));
    }
    final groups = <int>[];
    CoreHost.hashFiles = (paths) async {
      groups.add(paths.length);
      return [
        for (final p in paths) sha256.convert(File(p).readAsBytesSync()).toString(),
      ];
    };
    XprsCollectionShelf.batteryBytes = 1 << 20;
    PowerState.instance.debugPowered(false);
    addTearDown(() {
      CoreHost.hashFiles = null;
      XprsCollectionShelf.batteryBytes = 256 << 20;
      PowerState.instance.debugPowered(true);
    });

    final waiting = shelf.jobChanges.firstWhere((j) => j.waits == 'charger');
    shelf.create('c1', 'Films', src.path);
    final id = (await result('c1'))['id'] as String;
    final j = await waiting.timeout(const Duration(minutes: 1));
    expect(j.state, 'queued');
    expect(j.toJson()['waits'], 'charger');
    final part = shelf.list().single.files;
    expect(part, 64, reason: 'what was read on battery is listed');
    expect(groups, isNotEmpty, reason: 'hashed by the host, a group at a time');

    // Plugged in: it goes on from there, and reads nothing twice.
    final read = groups.fold(0, (a, b) => a + b);
    PowerState.instance.debugPowered(true);
    await settled();
    expect(shelf.list().single.files, 100);
    expect(groups.fold(0, (a, b) => a + b) - read, 100 - part, reason: 'nothing read twice');
    expect([for (final e in events) if (e['progress'] == id) e].last['state'], 'done');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a private collection: nothing on the open lanes; its door lets in its '
      'members alone, and an invitation goes sealed', () async {
    BigInt key(int seed) {
      final r = Random(seed);
      var d = BigInt.zero;
      for (var i = 0; i < 31; i++) {
        d = (d << 8) | BigInt.from(r.nextInt(256));
      }
      return d + BigInt.one;
    }

    final friend = key(11), stranger = key(12);
    final keys = {
      'X1FRND': XprsCrypto.publicKeyXOnly(friend),
      'X1STRG': XprsCrypto.publicKeyXOnly(stranger),
    };
    shelf.keyFor = (c) => keys[c];
    shelf.self = () => 'X1OWNR';
    final sealed = <(String, String)>[];
    shelf.sendPrivate = (to, text) {
      sealed.add((to, text));
      return 'x';
    };

    final src = Directory('${dir.path}/diary')..createSync();
    File('${src.path}/page1.txt').writeAsStringSync('the first page');
    File('${src.path}/page2.txt').writeAsStringSync('the second page');
    shelf.create('c1', 'Diary', src.path, private: true);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    final row = shelf.list().single;
    expect(row.private, isTrue);
    expect(row.toJson()['members'], 0);

    // Nothing of it on the open lanes: no catalog, no archive, no file.
    expect(await XprsServedCollection.historyAnswer(x6, '', null), isNull);
    shelf.describe('d1', x6, 'page1.txt');
    final ref = (await result('d1'))['file']['ref'] as String;
    final sha = xprsFileSha(ref)!;
    expect(XprsFileServer.instance.heldFile(sha), isNull);
    final served = XprsServedCollection.ofX6(x6)!;
    expect(await served.readRangeAsync(Uint8List.fromList([
      for (var i = 0; i < 64; i += 2) int.parse(sha.substring(i, i + 2), radix: 16)
    ]), 0, 4), isNull);

    Future<Map<String, Object?>> ask(BigInt d, String from, Map<String, String> f,
            {int off = 0, int len = 0}) =>
        CollectionDoor.handle([
          xprsSign(XprsPacket.of({'t': 'command', 'f': from, 'd': 'X1OWNR', 'ts': xprsNowTs(), ...f}), d)
              .encode(),
          off,
          len,
        ]);
    final history = {'cmd': 'history', 'only': x6};

    // Not a member yet: answered as if it were not here, and noted.
    expect((await ask(friend, 'X1FRND', history))['s'], 404);
    expect(shelf.members(x6)['asked'], [
      {'call': 'X1FRND', 'at': isA<int>()}
    ]);
    // A forged ask (the stranger's key under the friend's callsign) is nobody.
    expect((await ask(stranger, 'X1FRND', history))['s'], 404);

    // Invited: on the roster at once, its line sent sealed to them alone.
    expect(await shelf.invite(x6, 'X1FRND'), isNull);
    expect(sealed.single.$1, 'X1FRND');
    expect(sealed.single.$2, 'Shared with you: "Diary" @$x6');
    expect(shelf.members(x6)['asked'], isEmpty);
    expect(shelf.list().single.toJson()['members'], 1);

    final got = await ask(friend, 'X1FRND', history);
    expect(got['s'], 200);
    final lines = [for (final w in got['w'] as List) XprsPacket.parse(w as String)!];
    expect(lines.first.type, 'identity');
    expect(lines.first['f'], x6);
    expect(lines.any((l) => l['tag'] == 'collection'), isTrue);
    expect({for (final l in lines) if (l['m']?.endsWith('.txt') ?? false) l['m']},
        {'page1.txt', 'page2.txt'});

    // A file listed by reference, by range; and the archive by its id.
    final part = await ask(friend, 'X1FRND', {'cmd': 'file', 'file': ref}, off: 4, len: 5);
    expect(part['s'], 206);
    expect(String.fromCharCodes(part['b'] as Uint8List), 'first');
    expect(part['z'], 14);
    final archive = lines.firstWhere((l) => l['tag'] == 'collection')['file']!;
    final head = await ask(friend, 'X1FRND', {'cmd': 'file', 'file': archive}, len: 2);
    expect(head['s'], 206);
    expect(head['z'], File(row.path!).lengthSync());

    // The stranger, signed as themselves, is let into nothing.
    expect((await ask(stranger, 'X1STRG', {'cmd': 'file', 'file': ref}, len: 4))['s'], 404);

    // Somebody this holder never heard proves their key with their own
    // identity sent along: still not a member, but their ask is noted.
    final newcomer = key(13);
    final pubHex = [
      for (final b in XprsCrypto.publicKeyXOnly(newcomer)) b.toRadixString(16).padLeft(2, '0')
    ].join();
    final call = 'X1${NostrCrypto.deriveCallsign(pubHex)}';
    final identity = xprsSign(
            XprsPacket.of({'t': 'identity', 'f': call, 'ts': xprsNowTs(), 'k': NostrCrypto.encodeNpub(pubHex)}),
            newcomer)
        .encode();
    Future<Map<String, Object?>> askAs(BigInt d, String from, String id) => CollectionDoor.handle([
          xprsSign(XprsPacket.of({'t': 'command', 'f': from, 'd': 'X1OWNR', 'ts': xprsNowTs(), ...history}), d)
              .encode(),
          0,
          0,
          id,
        ]);
    expect((await askAs(newcomer, call, identity))['s'], 404);
    expect([for (final a in shelf.members(x6)['asked'] as List) (a as Map)['call']], [call]);
    // Another's identity proves nothing for the friend's callsign.
    expect((await askAs(newcomer, 'X1FRND', identity))['s'], 404);
    await shelf.invite(x6, call);
    expect((await askAs(newcomer, call, identity))['s'], 200,
        reason: 'a member whose key arrives with the ask');

    // Somebody changes it with the owner: the signed list names everybody who is in,
    // so that a moderator can let them in, and the door tells of the roles.
    expect(await shelf.appoint(x6, 'X1FRND', role: 'member'), isNull);
    final acts = await ask(friend, 'X1FRND', {...history, 'kind': 'moderate'});
    expect(acts['s'], 200);
    expect([for (final w in acts['w'] as List) ?XprsPacket.parse(w as String)!['grant']], ['X1FRND']);
    expect((await ask(stranger, 'X1STRG', {...history, 'kind': 'moderate'}))['s'], 404);
    Future<Set<String>> named() => CollectionBookPool.instance.use(
        row.path!, (b) async => {for (final r in await b.ask('SELECT who FROM xprs_members')) '${r[0]}'});
    final until = DateTime.now().add(const Duration(seconds: 20));
    while ((await named()).length < 3 && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await named(), containsAll(['X1OWNR', 'X1FRND', call]));

    // Taken out: the door closes at once.
    expect(await shelf.removeMember(x6, 'X1FRND'), isTrue);
    expect((await ask(friend, 'X1FRND', {'cmd': 'file', 'file': ref}, len: 4))['s'], 404);

    // A moderator would be granted in the open: not for a private one yet.
    expect(await shelf.appoint(x6, 'X1FRND'), contains('private'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a member let into one folder hears of and gets only what is under it; '
      'an invitation link lets a browser in until it is cancelled', () async {
    BigInt key(int seed) {
      final r = Random(seed);
      var d = BigInt.zero;
      for (var i = 0; i < 31; i++) {
        d = (d << 8) | BigInt.from(r.nextInt(256));
      }
      return d + BigInt.one;
    }

    final friend = key(21);
    shelf.keyFor = (c) => c == 'X1FRND' ? XprsCrypto.publicKeyXOnly(friend) : null;
    shelf.self = () => 'X1OWNR';
    final sealed = <String>[];
    shelf.sendPrivate = (to, text) {
      sealed.add(text);
      return 'x';
    };
    final src = Directory('${dir.path}/trip')..createSync();
    File('${src.path}/Photos/Saturday/one.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('saturday picture');
    File('${src.path}/Notes/plan.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('the secret plan');
    shelf.create('c1', 'Trip', src.path, private: true);
    final x6 = (await result('c1'))['id'] as String;
    await settled();
    Future<String> refOf(String path) async {
      shelf.describe('d$path', x6, path);
      return (await result('d$path'))['file']['ref'] as String;
    }

    final photo = await refOf('Photos/Saturday/one.txt'), plan = await refOf('Notes/plan.txt');

    Future<Map<String, Object?>> ask(Map<String, String> f, {int len = 0}) => CollectionDoor.handle([
          xprsSign(XprsPacket.of({'t': 'command', 'f': 'X1FRND', 'd': 'X1OWNR', 'ts': xprsNowTs(), ...f}),
                  friend)
              .encode(),
          0,
          len,
        ]);

    expect(await shelf.invite(x6, 'X1FRND', under: 'Photos/../x'), 'folder not found in the torrent');
    expect(await shelf.invite(x6, 'X1FRND', under: 'Photos'), isNull);
    expect(sealed.single, 'Shared with you: "Trip" @$x6/PHOTOS');
    expect((shelf.members(x6)['members'] as List).single['under'], 'Photos/');
    final got = await ask({'cmd': 'history', 'only': x6});
    expect(got['s'], 200, reason: LogService.instance.tail(400).where((e) => e.contains('collections')).join('\n'));
    final lines = [for (final w in got['w'] as List) XprsPacket.parse(w as String)!];
    expect({for (final l in lines) if (l['m']?.endsWith('.txt') ?? false) l['m']}, {'Photos/Saturday/one.txt'});
    expect((await ask({'cmd': 'file', 'file': photo}, len: 8))['s'], 206);
    expect((await ask({'cmd': 'file', 'file': plan}, len: 8))['s'], 404, reason: 'outside the folder');
    final archive = lines.firstWhere((l) => l['tag'] == 'collection')['file']!;
    expect((await ask({'cmd': 'file', 'file': archive}, len: 2))['s'], 404,
        reason: 'the archive holds everything: no whole copy for a folder guest');

    // Invited again to the whole: the folder limit goes.
    await shelf.invite(x6, 'X1FRND');
    expect((await ask({'cmd': 'file', 'file': plan}, len: 8))['s'], 206);

    // Whoever asks is known by their callsign: not on the list, they are
    // told nothing and the owner sees that they asked. No text lets them in.
    final web = XprsHistoryServer.instance.memberCollectionHistory!;
    expect(await web(x6, 'X1BRWS', null), isNull, reason: 'not on the list');
    expect([for (final m in shelf.members(x6)['asked'] as List) (m as Map)['call']], contains('X1BRWS'));
    expect(await shelf.invite(x6, 'X1BRWS', under: 'Notes'), isNull);
    final seen = await web(x6, 'X1BRWS', null);
    expect({for (final l in seen!) if (l['m']?.endsWith('.txt') ?? false) l['m']}, {'Notes/plan.txt'});
    expect([for (final m in shelf.members(x6)['asked'] as List) (m as Map)['call']],
        isNot(contains('X1BRWS')));
    final files = XprsFileServer.instance.memberFile!;
    expect(files(xprsFileSha(plan)!, 'X1BRWS'), isNotNull);
    expect(files(xprsFileSha(photo)!, 'X1BRWS'), isNull, reason: 'outside the folder');
    expect(files(xprsFileSha(plan)!, 'X1NOBD'), isNull);

    // Anything sent beside the signed ask changes nothing at the door.
    Future<int> knock(String who, [String more = '']) async => (await CollectionDoor.handle([
          xprsSign(XprsPacket.of({'t': 'command', 'f': who, 'd': 'X1OWNR', 'ts': xprsNowTs(),
              'cmd': 'history', 'only': x6}), friend).encode(),
          0, 0, '', if (more.isNotEmpty) more,
        ]))['s'] as int;
    expect(await knock('X1FRND'), 200);
    await shelf.removeMember(x6, 'X1FRND');
    expect(await knock('X1FRND'), 404);
    expect(await knock('X1FRND', 'aB3-_xYz0123456789AbCd'), 404);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the signed list of a private torrent whose reading broke off is read at the next answer, '
      'also when that one says nothing new', () async {
    final src = Directory('${dir.path}/diary')..createSync();
    File('${src.path}/page1.txt').writeAsStringSync('the first page');
    shelf.create('c1', 'Diary', src.path, private: true);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final own = File(shelf.list().single.path!).readAsBytesSync();
    final all = (await XprsServedCollection.memberHistory(id, null, under: ''))!;
    await shelf.stopForTest();
    await shelf.start(dir: '${dir.path}/elsewhere');
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async => fail('a private follow airs nothing');
    addTearDown(() => fol.doorHistoryOverride = null);
    var lines = all, reads = 0, breaks = true;
    fol.doorHistoryOverride = (h, x6, since) async => lines;
    fol.rangeOverride = (h, ref, off, len) async {
      reads++;
      if (breaks && len > 1) return null; // the link breaks
      final end = off + len > own.length ? own.length : off + len;
      return (Uint8List.sublistView(own, off, end), own.length);
    };
    final f = await fol.follow(id, 'X1OWNR', private: true);
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (reads < 2 && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(f.root, isNull);
    breaks = false;
    // Nothing new since: the identity and the line of the list, no file.
    lines = [for (final l in all) if (l.type == 'identity' || l['tag'] == 'collection') l];
    while (f.root == null && DateTime.now().isBefore(end)) {
      await fol.askNow(f.key);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(f.root, isNotNull);
    expect(File(f.keepPath!).readAsBytesSync(), own);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a kept private copy opens its files through the door, a range at a '
      'time, checked, and serves them to nobody', () async {
    final src = Directory('${dir.path}/diary')..createSync();
    final page = List<int>.generate(600 << 10, (i) => (i * 7) % 251);
    File('${src.path}/scan.bin').writeAsBytesSync(page);
    shelf.create('c1', 'Diary', src.path, private: true);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final own = shelf.list().single.path!;

    // A member's device keeps a copy of the catalog.
    await shelf.stopForTest();
    final kept = '${dir.path}/kept/copy.zx';
    Directory('${dir.path}/kept').createSync();
    File(own).copySync(kept);
    final fol = XprsCollectionFollows.instance;
    fol.sendOverride = (_) async => fail('a private follow airs nothing');
    fol.doorHistoryOverride = (h, x6, since) async => null;
    addTearDown(() => fol.doorHistoryOverride = null);
    fol.rangeOverride = (h, ref, off, len) async => null;
    await fol.follow(id, 'X1OWNR', private: true);
    await fol.keep(id, 'X1OWNR', kept);
    await shelf.start(dir: '${dir.path}/elsewhere');
    final row = shelf.list().single;
    expect(row.role, 'kept');
    expect(row.private, isTrue);
    expect(shelf.isPrivate(kept), isTrue, reason: 'served to nobody else');

    shelf.fetchFile = (ref, from, size) async => fail('not on the open lanes');
    final ranges = <int>[];
    shelf.doorRange = (h, ref, off, len) async {
      expect(h, 'X1OWNR');
      ranges.add(off);
      final end = off + len > page.length ? page.length : off + len;
      return (status: 206, lines: const <String>[], bytes: Uint8List.fromList(page.sublist(off, end)), size: page.length);
    };
    final opened = <String>[];
    final was = CoreHost.openFile;
    CoreHost.openFile = (p) async {
      opened.add(p);
      return true;
    };
    addTearDown(() => CoreHost.openFile = was);
    // The link breaks after the first range, three times running: the open
    // stops, and the next one goes on from where the first left off.
    var lost = 0;
    final serve = shelf.doorRange;
    shelf.doorRange = (h, ref, off, len) async {
      if (off > 0 && lost < 3) {
        lost++;
        return null;
      }
      return serve(h, ref, off, len);
    };
    shelf.open('o0', id, 'scan.bin');
    expect((await result('o0'))['error'], contains('could not be fetched'));
    expect(ranges, [0]);
    shelf.open('o1', id, 'scan.bin');
    expect((await result('o1'))['opened'], isTrue);
    expect(ranges, [0, 256 << 10, 512 << 10], reason: 'resumed, nothing read twice');
    expect(File(opened.single).readAsBytesSync(), page);

    // Removed from the people it is shared with: the door says no, and the
    // open says so at once (not asked three times as if out of reach).
    File(opened.single).deleteSync();
    final before = ranges.length;
    shelf.doorRange = (h, ref, off, len) async {
      ranges.add(off);
      return (status: 404, lines: const <String>[], bytes: null, size: 0);
    };
    shelf.open('o2', id, 'scan.bin');
    expect((await result('o2'))['error'], contains('revoked'));
    expect(ranges.length, before + 1);

    // Not followed any more: the kept copy is no longer served (nothing
    // would say it is private) and is gone from this device.
    final abs = File(kept).absolute.path;
    expect(XprsServedCollection.served.any((c) => c.path == abs), isTrue);
    await shelf.unfollow(fol.follows.single.key);
    expect(XprsServedCollection.served.any((c) => c.path == abs), isFalse);
    expect(File(kept).existsSync(), isFalse);
    expect(fol.follows, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a collection removed from the shelf leaves nothing in the file index '
      'at the next start: not its names, places nor hashes', () async {
    final src = Directory('${dir.path}/album')..createSync();
    File('${src.path}/a.jpg').writeAsStringSync('picture one');
    File('${src.path}/b.jpg').writeAsStringSync('picture two');
    shelf.create('c1', 'Album', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final index = '${dir.path}/collections/${XprsCollectionShelf.indexFile}';
    int rows() {
      final db = openStoreDb(index, pageSize: 4096);
      try {
        return db.select('SELECT COUNT(*) AS n FROM files').first['n'] as int;
      } finally {
        db.dispose();
      }
    }

    await shelf.forget(id);
    await shelf.stopForTest();
    expect(rows(), 2, reason: 'still there before the next start');
    await shelf.start(dir: '${dir.path}/collections');
    await shelf.stopForTest();
    expect(rows(), 0);
    await shelf.start(dir: '${dir.path}/collections');
  });

  test('shared by npub or with a group (its members let in by its record); '
      'a cut npub or a word is refused; who sees it changes after it was made', () async {
    BigInt key(int seed) {
      final r = Random(seed);
      var d = BigInt.zero;
      for (var i = 0; i < 31; i++) {
        d = (d << 8) | BigInt.from(r.nextInt(256));
      }
      return d + BigInt.one;
    }

    String hex(Uint8List b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
    final friend = key(21), member = key(22), stranger = key(23);
    final adm = TestPerson('X1ADMN');
    final friendNpub = NostrCrypto.encodeNpub(hex(XprsCrypto.publicKeyXOnly(friend)));
    final friendCall = NostrKeyGenerator.deriveCallsign(friendNpub);
    final keys = {
      friendCall: XprsCrypto.publicKeyXOnly(friend),
      'X1MEMB': XprsCrypto.publicKeyXOnly(member),
      'X1STRG': XprsCrypto.publicKeyXOnly(stranger),
      adm.call: adm.pub,
    };
    shelf.keyFor = (c) => keys[c];
    shelf.self = () => 'X1OWNR';
    final sealed = <String>[];
    shelf.sendPrivate = (to, text) {
      sealed.add(to);
      return 'x';
    };
    final groups = XprsGroups.instance
      ..clear()
      ..keyResolver = (c) => keys[c];
    addTearDown(() {
      groups.clear();
      groups.keyResolver = null;
    });

    final src = Directory('${dir.path}/club')..createSync();
    File('${src.path}/one.jpg').writeAsStringSync('picture one');
    shelf.create('c1', 'Club', src.path, private: true);
    final x6 = (await result('c1'))['id'] as String;
    await settled();

    // What the field could not hold, and words, are nobody.
    expect(await shelf.invite(x6, 'NPUB1HETMYG566TKSPTJ'), contains('not a valid callsign'));
    expect(await shelf.invite(x6, 'hello there'), contains('not a valid callsign'));
    expect(await shelf.invite(x6, 'X1OWNR'), 'you are the owner of this torrent');
    expect(sealed, isEmpty);

    // A whole npub: the callsign its key derives, sent the line sealed.
    expect(await shelf.invite(x6, friendNpub.toUpperCase()), isNull);
    expect(sealed, [friendCall]);
    expect([for (final m in shelf.members(x6)['members'] as List) (m as Map)['call']], [friendCall]);

    // A group this device has no record of cannot be checked: refused.
    expect(await shelf.invite(x6, 'X5CLUB'), contains('is unknown'));
    final club = TestGroup.found(adm);
    final clubCall = club.call;
    final ts = xprsNowTs();
    final grant = club.act('grant:X1MEMB', ts);
    groups.offer(grant);
    groups.offer(xprsSign(
        XprsPacket.parse('t:moderate f:X1MEMB d:$clubCall ts:$ts r:${xprsIdentifier(grant)} accept:member')!,
        member));
    expect(await shelf.invite(x6, clubCall.toLowerCase()), isNull);
    expect(sealed, [friendCall], reason: 'a group is sent nothing');
    final rows = {for (final m in shelf.members(x6)['members'] as List) (m as Map)['call']: m};
    expect(rows[clubCall]?['group'], isTrue);

    Future<int> door(BigInt d, String from) async => (await CollectionDoor.handle([
          xprsSign(XprsPacket.of({'t': 'command', 'f': from, 'd': 'X1OWNR', 'ts': xprsNowTs(),
                    'cmd': 'history', 'only': x6}), d)
              .encode(),
          0,
          0,
        ]))['s'] as int;
    expect(await door(member, 'X1MEMB'), 200, reason: 'in the group');
    expect(await door(friend, friendCall), 200, reason: 'named by npub');
    expect(await door(stranger, 'X1STRG'), 404);

    // Everyone now: on the open lanes, the roster gone. Private again: off.
    expect(await shelf.setPrivate(x6, false), isNull);
    expect(shelf.list().single.private, isFalse);
    expect(await XprsServedCollection.historyAnswer(x6, '', null), isNotNull);
    expect(shelf.members(x6)['members'], hasLength(2), reason: 'kept while it is public');
    expect(await shelf.setPrivate(x6, true), isNull);
    expect(shelf.list().single.private, isTrue);
    expect(await XprsServedCollection.historyAnswer(x6, '', null), isNull);
    expect(await door(member, 'X1MEMB'), 200, reason: 'the same people as before');
    expect(await door(stranger, 'X1STRG'), 404);
    // Kept across a restart, public or not.
    expect(await shelf.setPrivate(x6, false), isNull);
    await shelf.stopForTest();
    await shelf.start(dir: '${dir.path}/collections');
    expect(shelf.list().single.private, isFalse);
    expect(await shelf.setPrivate(x6, true), isNull);
    expect(shelf.members(x6)['members'], hasLength(2));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('two folders at the top of one torrent: both kept as its sources, each '
      "file opened from its own; Refresh lists what is new in either", () async {
    final a = Directory('${dir.path}/trips')..createSync();
    File('${a.path}/Lake/l1.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('lake one');
    final b = Directory('${dir.path}/more')..createSync();
    File('${b.path}/Hike/h1.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('hike one');
    shelf.create('c1', 'Trips', a.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    shelf.add('a1', id, b.path);
    await result('a1');
    await settled();
    expect(shelf.list().single.files, 2);
    expect({for (final s in shelf.sources(id)) s['disk']}, {a.absolute.path, b.absolute.path},
        reason: 'the second folder at the top does not replace the first');
    final zx = shelf.list().single.path!;
    expect(shelf.diskOf(zx, 'Lake/l1.jpg'), File('${a.path}/Lake/l1.jpg').absolute.path);
    expect(shelf.diskOf(zx, 'Hike/h1.jpg'), File('${b.path}/Hike/h1.jpg').absolute.path);

    // Just looked at: an open does not look again; Refresh does.
    expect(await shelf.rescan(id), isFalse);
    File('${a.path}/Lake/l2.jpg').writeAsStringSync('lake two');
    File('${b.path}/Hike/h2.jpg').writeAsStringSync('hike two');
    expect(await shelf.rescan(id, asked: true), isTrue);
    await settled();
    expect(shelf.list().single.files, 4);

    // Kept across a restart, under the new shape.
    await shelf.stopForTest();
    await shelf.start(dir: '${dir.path}/collections');
    expect(shelf.sources(id).length, 2);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('what its owner says a picture is reaches a browser beside its row (7.7.1)', () async {
    final src = Directory('${dir.path}/day')..createSync();
    File('${src.path}/a.jpg').writeAsStringSync('picture a');
    File('${src.path}/b.jpg').writeAsStringSync('picture b');
    shelf.create('c1', 'Day', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    shelf.describeAs('d1', id, 'a.jpg', title: 'Morning at the antenna', tags: ['radio']);
    await result('d1');
    // Served again after the change, a moment later on a slow machine (CI).
    XprsServedCollection? serving() => XprsServedCollection.served
        .where((c) => c.path == shelf.list().single.path && c.x6 != null)
        .firstOrNull;
    for (var i = 0; i < 200 && serving() == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    final x6 = serving()!.x6!;
    final about = await XprsServedCollection.aboutFiles(x6);
    final sha = sha256.convert(utf8.encode('picture a')).toString();
    expect(about.keys, [sha], reason: 'only the described file');
    expect(about[sha]!['m'], 'Morning at the antenna');
    expect(about[sha]!['tag'], 'radio');
    expect(about[sha]!.type, 'file');
  });

  test('what the owner does in the folder is in the history, one entry a look, and added files can be taken back', () async {
    final src = Directory('${dir.path}/days')..createSync();
    void put(String n, String w) => File('${src.path}/$n')
      ..createSync(recursive: true)
      ..writeAsStringSync(w);
    for (var i = 0; i < 5; i++) {
      put('a$i.txt', 'a$i');
    }
    XprsCollectionShelf.batchMax = 2;
    addTearDown(() => XprsCollectionShelf.batchMax = 20000);
    shelf.self = () => 'X1ME';
    shelf.send = (w) async {};
    shelf.create('c1', 'Days', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    Future<List<Map<String, Object?>>> history() => shelf.historyOf(id);
    Future<Set<String>> files() async => {
          for (final e in await CollectionBookPool.instance.use(shelf.list().single.path!, (b) => b.entries())) e.path
        };
    Future<void> look() async {
      expect(await shelf.rescan(id, asked: true), isTrue);
      await settled();
    }

    var h = await history();
    expect(h, hasLength(1), reason: 'three versions, one look');
    expect(h.single, allOf(containsPair('added', 5), containsPair('bytes', 10), containsPair('folder', true)));
    expect(h.single['who'], '', reason: 'the callsign of the owner is not published');
    expect(h.single['undo'], isNull, reason: 'taking it back would empty the torrent');

    await look();
    expect(await history(), hasLength(1), reason: 'nothing changed in the folder');

    put('new/b1.txt', 'b1');
    put('new/b2.txt', 'b2');
    put('new/b3.txt', 'b3');
    await look();
    h = await history();
    expect(h, hasLength(2));
    expect(h.first, allOf(containsPair('added', 3), containsPair('undo', true)));
    await shelf.undo(id, h.first['id'] as String);
    expect(await files(), {for (var i = 0; i < 5; i++) 'a$i.txt'});
    await look();
    expect(await files(), hasLength(5), reason: 'they still are in the folder, and stay out');
    h = await history();
    expect(h, hasLength(3));
    await shelf.undo(id, h.first['id'] as String);
    expect(await files(), hasLength(8));

    // Another content, one more and one less: one entry, not to be taken back.
    put('a0.txt', 'another');
    put('c.txt', 'c');
    File('${src.path}/a1.txt').deleteSync();
    await look();
    h = await history();
    expect(h, hasLength(5));
    expect(h.first, allOf(containsPair('added', 2), containsPair('updated', 1), containsPair('removed', 1)));
    expect(h.first['undo'], isNull);
    await expectLater(shelf.undo(id, h.first['id'] as String), throwsStateError);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Refresh takes out what was deleted from its folder, and followers are told', () async {
    final src = Directory('${dir.path}/event')..createSync();
    File('${src.path}/Day1/a.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('first');
    File('${src.path}/Day1/b.txt').writeAsStringSync('second');
    File('${src.path}/Day2/c.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('third');
    shelf.create('c1', 'Event', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    expect(shelf.list().single.files, 3);
    final zx = shelf.list().single.path!;
    final before = shelf.list().single.version;

    File('${src.path}/Day1/b.txt').deleteSync();
    Directory('${src.path}/Day2').deleteSync(recursive: true);
    expect(await shelf.rescan(id, asked: true), isTrue);
    await settled();
    expect(shelf.list().single.files, 1);
    shelf.browse('b1', id, '');
    final top = await result('b1');
    expect([for (final f in top['folders'] as List) (f as Map)['name']], ['Day1'],
        reason: 'an emptied folder goes');
    final changes = await CollectionBookPool.instance
        .use(zx, (b) async => b.changesSince(before));
    expect({for (final c in changes) if (c.kind == CollectionChangeKind.deleted) c.path},
        {'Day1/b.txt', 'Day2/c.txt'});

    // A source that is not there (a card taken out) takes nothing out.
    final moved = Directory('${dir.path}/event-away');
    src.renameSync(moved.path);
    expect(await shelf.rescan(id, asked: true), isFalse, reason: 'nothing there to look at');
    expect(shelf.list().single.files, 1);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('each picture gets a thumbnail in the catalog: the owner draws it, a '
      'browser gets it beside its row, a private one only with a session', () async {
    final src = Directory('${dir.path}/photos')..createSync();
    final big = img.Image(width: 1200, height: 800);
    img.fill(big, color: img.ColorRgb8(30, 90, 140));
    File('${src.path}/Trip/one.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(img.encodeJpg(big, quality: 80));
    File('${src.path}/Trip/two.png').writeAsBytesSync(img.encodePng(img.Image(width: 600, height: 900)));
    File('${src.path}/Trip/notes.txt').writeAsStringSync('not a picture');
    shelf.create('c1', 'Photos', src.path);
    final id = (await result('c1'))['id'] as String;
    await settled();
    final zx = shelf.list().single.path!;
    final shaOne = sha256.convert(File('${src.path}/Trip/one.jpg').readAsBytesSync()).toString();
    final t = await CollectionBookPool.instance.use(zx, (b) => b.thumbOf(shaOne));
    expect(t, isNotNull);
    final small = img.decodeJpg(t!)!;
    expect([small.width, small.height], [320, 213]);
    expect(await CollectionBookPool.instance.use(zx, (b) => b.thumbedAll()), hasLength(2));

    shelf.browse('b1', id, 'Trip/');
    final rows = {for (final f in (await result('b1'))['files'] as List) (f as Map)['name']: f};
    expect(File(rows['one.jpg']!['thumb'] as String).readAsBytesSync(), t);
    expect(rows['two.png']!['thumb'], isNotNull);
    expect(rows['notes.txt']!['thumb'], isNull);

    // Refreshed with nothing new: no thumbnail made twice.
    final v = shelf.list().single.version;
    await shelf.rescan(id, asked: true);
    await settled();
    expect(shelf.list().single.version, v);

    // Served from the catalog, public: anybody; private: nobody anonymous.
    expect(await XprsServedCollection.thumbFor(shaOne), t);
    await shelf.setPrivate(id, true);
    expect(await XprsServedCollection.thumbFor(shaOne), isNull);
    expect(await XprsServedCollection.thumbFor(shaOne, private: true), t);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
