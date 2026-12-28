// A collection's files served by hash on every lane (collection_served_io.dart):
// held with a reader for HTTP and Bluetooth, an async source for Reticulum
// pieces, and what is served follows each new version.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/collections/torrent_tracker.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart' show xprsIdentifier;
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:zx/zx.dart' show nsecEncode;

class _Loop {
  late FileTransferNode node;
  final List<RnsPacket> _inbox = [];
  bool _pumping = false;
  void deliver(Uint8List raw) {
    final p = RnsPacket.parse(raw);
    if (p == null) return;
    _inbox.add(p);
    _pump();
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    while (_inbox.isNotEmpty) {
      final p = _inbox.removeAt(0);
      try {
        await node.handlePacket(p);
      } catch (_) {}
    }
    _pumping = false;
  }
}

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
  final rnd = Random(4);
  final film = Uint8List.fromList(List<int>.generate(3 << 20, (_) => rnd.nextInt(256)));
  final filmHex = crypto.sha256.convert(film).toString();
  String b64(String hex) => base64Url
      .encode([for (var i = 0; i < 64; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)])
      .replaceAll('=', '');

  setUp(() => dir = Directory.systemTemp.createTempSync('collection_served_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('files inside a collection are served by hash: HTTP ranges and Reticulum pieces',
      () async {
    final p = '${dir.path}/films.zx';
    final b = await XprsCollectionBook.create(p, name: 'Films', signKey: admin);
    final f = File('${dir.path}/film.mp4')..writeAsBytesSync(film);
    await b.add([(f.path, 'Docs/film.mp4')], signKey: admin);
    await b.close();

    final served = XprsServedCollection(p);
    await served.start();
    expect(served.files, 1);
    final held = XprsFileServer.instance.heldFile(filmHex);
    expect(held, isNotNull);
    expect(held!.path, isEmpty);
    expect(held.size, film.length);

    // HTTP, by range, as any held file.
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      fileStore: () => MediaArchive.forDirectory('${dir.path}/m'),
      fileMax: 1 << 20,
    );
    final srv = StationWebServer(api: api, page: Uint8List.fromList(utf8.encode('<html></html>')));
    await srv.start(port: 0, address: '127.0.0.1');
    final http = HttpClient();
    try {
      final rq = await http.getUrl(
          Uri.parse('http://127.0.0.1:${srv.port}/api/xprs/file/${b64(filmHex)}.mp4'));
      rq.headers.set(HttpHeaders.rangeHeader, 'bytes=2000000-2099999');
      final rs = await rq.close();
      final got = <int>[];
      await for (final c in rs) {
        got.addAll(c);
      }
      expect(rs.statusCode, 206);
      expect(got, film.sublist(2000000, 2100000));
      expect(rs.headers.value('etag'), '"$filmHex"');
    } finally {
      http.close(force: true);
      await srv.stop();
    }

    // Reticulum: the piece swarm assembles it from the collection.
    final provId = await RnsIdentity.generate();
    final fetchId = await RnsIdentity.generate();
    final pl = _Loop(), fl = _Loop();
    pl.node = FileTransferNode(identity: provId, source: CompositeFileSource([served]),
        send: (raw) => fl.deliver(raw));
    fl.node = FileTransferNode(identity: fetchId, source: const EmptyFileSource(),
        send: (raw) => pl.deliver(raw));
    const ps = 256 << 10;
    final hashes = [
      for (var o = 0; o < film.length; o += ps)
        Uint8List.fromList(crypto.sha256
            .convert(film.sublist(o, o + ps > film.length ? film.length : o + ps))
            .bytes),
    ];
    final whole = await fl.node.fetchFilePieces(
      fileHash: Uint8List.fromList(crypto.sha256.convert(film).bytes),
      size: film.length,
      pieceSize: ps,
      pieceHashes: hashes,
      providers: [RnsIdentity.fromPublicKey(provId.getPublicKey())],
      timeout: const Duration(minutes: 3),
    );
    expect(whole, isNotNull);
    expect(crypto.sha256.convert(whole!).toString(), filmHex);

    // The catalog by range, as an archiver reads it over Reticulum: asked by
    // its id (version 1's hash), answered with the size the holder has now.
    final prov = RnsIdentity.fromPublicKey(provId.getPublicKey());
    Uint8List hb(String hex) => Uint8List.fromList(
        [for (var i = 0; i < 64; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
    final idHash = hb(xprsFileSha(served.id!)!);
    final cat = File(p).readAsBytesSync();
    final head = await fl.node.readRange(prov, idHash, 0, 1000);
    expect(head, isNotNull);
    expect(head!.size, cat.length);
    expect(head.bytes, cat.sublist(0, 1000));

    // A new version: an added file is served, a removed one is not.
    final t = File('${dir.path}/n.txt')..writeAsStringSync('notes');
    final edit = await XprsCollectionBook.open(p);
    await edit.add([(t.path, 'Docs/n.txt')], signKey: admin);
    await edit.remove(['Docs/film.mp4'], signKey: admin);
    await edit.close();
    // The book's versions event made it look again; wait for that pass.
    await served.refresh();
    expect(served.generation, edit.generation);
    // The new version's tail, on the same link: the size has grown.
    final grown = File(p).readAsBytesSync();
    expect(grown.length, greaterThan(cat.length));
    final tail = await fl.node.readRange(prov, idHash, cat.length, grown.length - cat.length);
    expect(tail, isNotNull);
    expect(tail!.size, grown.length);
    expect(tail.bytes, grown.sublist(cat.length));
    expect(XprsFileServer.instance.heldFile(filmHex), isNull);
    final nHex = crypto.sha256.convert(utf8.encode('notes')).toString();
    final n = XprsFileServer.instance.heldFile(nHex);
    expect(n, isNotNull);
    expect(await n!.reader!(0, 100), utf8.encode('notes'));
    await served.stop();
    expect(XprsFileServer.instance.heldFile(nHex), isNull);
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('a question asked while the station opens its collections waits for them', () async {
    final a = '${dir.path}/a.zx', c = '${dir.path}/c.zx';
    final t = File('${dir.path}/t.txt')..writeAsStringSync('talk');
    for (final p in [a, c]) {
      final b = await XprsCollectionBook.create(p, name: p, signKey: admin);
      await b.add([(t.path, 'T/t.txt')], signKey: admin);
      await b.close();
    }
    final cb = await XprsCollectionBook.open(c);
    final cId = (await cb.id())!;
    await cb.close();
    // Asked before the second collection has even begun to open.
    final starting = XprsServedCollection.startAll([a, c]);
    final answer = XprsServedCollection.historyAnswer(cId, '', null);
    final lines = (await answer)?.map((p) => p.encode()).toList();
    expect(lines, isNotNull, reason: 'not "not here" while still starting');
    // First what the collection is called (a follower shows it, never the
    // hash), then the files.
    expect(lines!.first, 't:file file:$cId tag:collection m:$c');
    expect(lines.length, 2);
    expect(lines.last, contains('m:T/t.txt'));
    expect(await XprsServedCollection.historyAnswer('none.zx', '', null), isNull);
    for (final s in await starting) {
      await s.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a holder says its collection again: new version, a day on, or a new archiver', () {
    const day = 24 * 3600 * 1000;
    final t = 100 * day;
    bool due(Object? was, int g, int now, {bool force = false}) =>
        XprsServedCollection.announceDue(was, g, now, force: force);
    expect(due(null, 3, t), isTrue, reason: 'never said');
    expect(due({'g': 3, 'at': t}, 3, t + 3600 * 1000), isFalse, reason: 'said an hour ago');
    expect(due({'g': 3, 'at': t}, 4, t + 60 * 1000), isTrue, reason: 'a new version');
    expect(due({'g': 3, 'at': t}, 3, t + day), isTrue, reason: 'a day on: confirmed again');
    expect(due({'g': 3, 'at': t}, 3, t + 1000, force: true), isTrue,
        reason: 'an archiver adopted now never heard it');
    expect(due(3, 3, t), isTrue, reason: 'a bare version from before: long ago');
    expect(XprsServedCollection.reconfirmEvery.inMilliseconds,
        lessThan(const Duration(days: 7).inMilliseconds),
        reason: 'well inside the archivers\' maxAge');
  });

  test('an archiver is told once a run, when a path to it is held', () {
    final told = <String>{}, waiting = <String>{};
    bool ours(String c) =>
        XprsServedCollection.isOursToTell(c, const ['X3FXGS', 'x3d75h'], told, waiting);
    expect(ours('X3ABCD'), isFalse, reason: 'not an archiver of ours');
    expect(ours('x3fxgs'), isTrue, reason: 'ours, not told yet');
    waiting.add('X3FXGS');
    expect(ours('X3FXGS'), isFalse, reason: 'already waiting for its path');
    waiting.remove('X3FXGS');
    expect(ours('X3FXGS'), isTrue, reason: 'the wait ran out: its announce may come later');
    told.add('X3FXGS');
    expect(ours('X3FXGS'), isFalse, reason: 'told already this run');
    expect(ours('X3D75H'), isTrue, reason: 'the other one, named in lower case');
    expect(ours(''), isFalse);
  });

  test('a station\'s collection says what it is, signed by its own key beside it', () async {
    // What the server's `collection create` makes: the archive and its X6's
    // key in <file>.zx.key (a station keeps no group key store).
    final kp = NostrCrypto.generateKeyPair();
    final p = '${dir.path}/days.zx';
    File(collectionKeyFileOf(p)).writeAsStringSync(kp.nsec);
    final t = File('${dir.path}/t.txt')..writeAsStringSync('talk');
    final b = await XprsCollectionBook.create(p, name: 'Field days', signKey: kp.nsec);
    await b.add([(t.path, 'T/t.txt')], signKey: kp.nsec);
    await b.close();
    final served = XprsServedCollection(p);
    await served.start();
    final x6 = collectionCallsignOf(kp.publicKeyHex);
    expect(served.x6, x6);
    final lines = (await XprsServedCollection.historyAnswer(x6, '', null))!
        .map((p) => p.encode())
        .toList();
    final who = XprsPacket.parse(lines.first)!;
    expect(who.type, 'identity');
    expect(who['f'], x6);
    expect(who['nick'], 'Field_days');
    final pub = Uint8List.fromList([
      for (var i = 0; i < 64; i += 2) int.parse(kp.publicKeyHex.substring(i, i + 2), radix: 16)
    ]);
    expect(xprsVerify(who, pub), XprsSigState.verified);
    expect(lines[1], contains('tag:collection m:Field days'));
    await served.stop();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('said before there was a path is said again when there is one', () {
    const t = 1000000;
    const lost = (at: t, reached: <String>{});
    const heard = (at: t, reached: {'X3ARCH'});
    bool already(({int at, Set<String> reached})? s, int ms, [String? to]) =>
        XprsServedCollection.saidAlready(s, t + ms, to: to);
    expect(already(null, 0, 'X3ARCH'), isFalse, reason: 'never said');
    expect(already(lost, 2000, 'X3ARCH'), isFalse, reason: 'nobody got it');
    expect(already(heard, 2000, 'x3arch'), isTrue);
    expect(already(heard, 2000, 'X3SECD'), isFalse, reason: 'the other one did not');
    expect(already(lost, 2000), isTrue, reason: 'no new archiver: not twice at once');
    expect(already(heard, 130000), isFalse);
  });

  test('an announcement that got lost is said again until the archive knows it',
      () async {
    final keys = NostrKeyGenerator.generateKeyPair();
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
    final prefs = await PreferencesService.instance();
    final had = prefs.xprsArchivers;
    prefs.xprsArchivers = ['X3ARCH'];
    final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
    final p = '${dir.path}/day.zx';
    File('${dir.path}/a.txt').writeAsStringSync('a');
    final b = await XprsCollectionBook.create(p, name: 'Day', signKey: admin);
    await b.add([('${dir.path}/a.txt', 'a.txt')], signKey: admin);
    final id = (await b.id())!;
    await b.close();

    // The archive hears nothing at first; then what is said reaches it.
    final tracker = TorrentTracker.instance;
    final was = (tracker.self, tracker.send, XprsServedCollection.confirmAfter);
    var way = false, asked = 0, said = 0;
    final knows = <String>{};
    XprsPublisher.instance.depositTo = (call, wire) {
      final w = XprsPacket.parse(wire)!;
      if (w.type != 'file') return;
      said++;
      if (way) knows.add(w['file']!);
    };
    tracker
      ..self = (() => 'X3SELF')
      ..send = (wire) async {
        asked++;
        final q = XprsPacket.parse(wire)!;
        if (!way && asked.isOdd) return; // the question is lost too
        XprsIngest.dispatchResult(XprsPacket.of({
          't': 'result', 'f': 'X3ARCH', 'd': 'X3SELF', 'ts': q['ts'],
          'r': xprsIdentifier(q), 'code': '404',
          if (knows.contains(q['file'])) 'size': '77',
          // An archive that does not know it names other archives.
          if (!knows.contains(q['file'])) 'm': 'try X3OTHR',
        }));
      };
    TorrentTracker.within = const Duration(milliseconds: 50);
    XprsServedCollection.confirmAfter = const [Duration(milliseconds: 60)];
    XprsServedCollection.stateDir = dir.path;
    addTearDown(() {
      prefs.xprsArchivers = had;
      tracker
        ..self = was.$1
        ..send = was.$2;
      TorrentTracker.within = const Duration(seconds: 12);
      XprsServedCollection.confirmAfter = was.$3;
      XprsServedCollection.stateDir = null;
      XprsPublisher.instance.depositTo = null;
      DeviceIdentity.instance.resetForTest();
    });
    Map state() =>
        (jsonDecode(File('${dir.path}/collections-announced.json').readAsStringSync())
            as Map)[id] as Map;
    Future<void> until(bool Function() f) async {
      for (var i = 0; i < 200 && !f(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    final served = XprsServedCollection(p);
    await served.start();
    addTearDown(served.stop);
    await until(() => said >= 3);
    expect(said, greaterThanOrEqualTo(3), reason: 'nobody confirmed: said again');
    expect(state()['ok'], isFalse);
    way = true;
    await until(() => File('${dir.path}/collections-announced.json').existsSync() &&
        state()['ok'] == true);
    expect(state()['ok'], isTrue);
    final (n, a) = (said, asked);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect((said, asked), (n, a), reason: 'confirmed: silence');
  }, timeout: const Timeout(Duration(minutes: 1)));
}
