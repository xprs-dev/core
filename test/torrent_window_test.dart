// Torrents for somebody logged in to a station: searched and looked into, with
// what to type at home where something would be downloaded.
import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/collections/torrent_window_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final key = NostrCrypto.derivePublicKey('11' * 32), other = NostrCrypto.derivePublicKey('22' * 32);
  final x6 = torrentX6Of(key), address = torrentAddressOf(key);
  final lines = [
    for (final l in [
      't:identity f:$x6 nick:Harbour_tour',
      't:file size:29219 file:AbC.zx tag:collection,x66x8h m:Harbour tour',
      't:file size:140 file:AbD.mp4 m:Boats/Ferry.mp4',
      't:file size:40 file:AbE.mp4 m:Boats/Old ones/Tug.mp4',
      't:file size:41 file:AbF.txt m:Route.txt',
    ])
      XprsPacket.parse(l)!,
  ];
  late TorrentWindow w;
  late StreamController<String> ready;
  setUp(() {
    ready = StreamController.broadcast();
    w = TorrentWindow(ready.add,
        find: (q) async => q == 'x' ? throw StateError('two letters at least') : {'rows': [], 'answered': 1},
        level: (id, path) async => id == x6 ? torrentLevelOf(lines, path) : null,
        keyOf: (id) => id == x6 ? key : null);
  });
  var n = 0;
  Future<Map<String, Object?>> ask(Map<String, String> q) async {
    final req = 't${++n}';
    final told = ready.stream.firstWhere((r) => r == req);
    expect(w.request({...q, 'req': req}), (code: 0, value: null));
    await told;
    final a = w.request({'op': 'result', 'req': req});
    expect(w.request({'op': 'result', 'req': req}).code, -3, reason: 'read once');
    return (a.value as Map).cast();
  }

  test('a torrent is looked into as this station lists it', () async {
    for (final ref in [address, '@$x6', x6.toLowerCase()]) {
      expect(await ask({'op': 'look', 'ref': ref}), {'id': x6, 'path': '', 'name': 'Harbour tour'}, reason: ref);
    }
    expect((await ask({'op': 'look', 'ref': '$address/BOATS/OLD-ONES'}))['path'], 'Boats/Old ones');
    expect((await ask({'op': 'look', 'ref': '$address/BOATS/FERRY-MP4'}))['path'], 'Boats', reason: 'the folder it is in');
    final top = await ask({'op': 'level', 'id': x6, 'path': ''});
    expect(top['folders'], [{'name': 'Boats', 'files': 2, 'bytes': 180}]);
    expect([for (final f in top['files'] as List) f['name']], ['Route.txt']);
    expect(((await ask({'op': 'level', 'id': x6, 'path': 'Boats'}))['folders'] as List).single['name'], 'Old ones');
  });

  test('another torrent of the same short name is not shown for it', () async {
    final false_ = TorrentWindow(ready.add,
        level: (_, _) async => torrentLevelOf(lines, ''), keyOf: (_) => other);
    final told = ready.stream.first;
    false_.request({'op': 'look', 'ref': address, 'req': 'r'});
    await told;
    expect('${false_.request({'op': 'result', 'req': 'r'}).value}', contains('address:\n$address\n'));
  });

  test('nothing is downloaded, kept or shared; what to type at home is said', () async {
    expect(w.request({'op': 'caps'}).value, {'write': false});
    expect(w.request({'op': 'rows'}).value, isEmpty);
    expect(w.request({'op': 'hold', 'id': x6}).value, {'files': 0});
    expect((await ask({'op': 'place'}))['folder'], '-', reason: 'no folder is asked for');
    expect((await ask({'op': 'fetch', 'id': x6, 'path': 'Boats/Old ones'}))['error'],
        endsWith('\nxprs get $address/BOATS/OLD-ONES\n'));
    for (final op in ['give', 'drop', 'whole', 'create', 'add', 'follow', 'remove', 'copies', 'news', '', 'browse']) {
      expect((await ask({'op': op, 'id': x6, 'folder': '/etc', 'files': 'true'})),
          {'error': TorrentWindow.elsewhere}, reason: op);
    }
    expect((await ask({'op': 'place', 'to': '/tmp'}))['error'], TorrentWindow.elsewhere);
  });

  test('what it cannot say is said', () async {
    expect((await ask({'op': 'find', 'q': 'x'}))['error'], 'two letters at least');
    expect((await ask({'op': 'look', 'ref': 'hello'}))['error'], contains('not a valid torrent address'));
    expect((await ask({'op': 'level', 'id': 'X6ZZZZ', 'path': ''}))['error'], contains('\nX6ZZZZ\n'));
  });

  test('here: the list this station keeps for others, or a public one it holds', () async {
    final h = XprsHistoryServer.instance;
    addTearDown(() => h
      ..keptCollection = null
      ..collectionHistory = null);
    h
      ..keptCollection = ((id) async => id == x6 ? (lines: lines, about: const <String, XprsPacket>{}) : null)
      // A private one: a stranger is told nothing about it.
      ..collectionHistory = (_, _, _) async => null;
    w = TorrentWindow(ready.add, keyOf: (_) => null);
    expect((await ask({'op': 'level', 'id': x6, 'path': 'Boats'}))['files'], hasLength(1));
    expect((await ask({'op': 'level', 'id': 'X6PRIV', 'path': ''}))['error'], contains('not available on this station'));
  });
}
