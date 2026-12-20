// A publisher's files found and fetched without the web (XPRS.md 7.7.3,
// 12.6, 12.9.2): XprsFetch asks the archivers `kind:file only:<publisher>`,
// XprsFileCatalog believes only descriptions that verify, picks by tag and
// name, and asks the holders in order; the update service falls back to it
// when the web folder cannot be read.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_fetch.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_catalog.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_folder.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_update.dart' show xfwMeshMember;
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _pubKey = BigInt.parse('1f2e3d4c5b6a79881f2e3d4c5b6a7988', radix: 16);
final _pub = XprsCrypto.publicKeyXOnly(_pubKey);
final _other = BigInt.from(424242);

String _sha(String seed) =>
    List.generate(32, (i) => ((seed.codeUnitAt(i % seed.length) + i) & 0xff)
        .toRadixString(16)
        .padLeft(2, '0')).join();

String _desc(String name, String tag, String ts,
        {String? sha, int size = 1000, BigInt? key, String from = 'X1PUBL'}) =>
    xprsSign(
            XprsPacket.parse('t:file f:$from ts:$ts '
                'file:${xprsFileRefOf(sha ?? _sha(name), name.split('.').last)} '
                'size:$size tag:$tag name:$name')!,
            key ?? _pubKey)
        .encode();

Map<String, dynamic> _row(String wire) => {'wire': wire};

void main() {
  group('XprsFetch kind:file', () {
    late List<String> sent;
    setUp(() {
      sent = [];
      XprsFetch.instance
        ..debugReset()
        ..autoTick = false
        ..selfCallsign = (() => 'X1ME')
        ..archivers = (() => ['X3ARC'])
        ..send = ((w) async => sent.add(w));
    });
    tearDown(() => XprsFetch.instance.debugReset());

    test('asks the archivers for the publisher\'s descriptions, keeps them, '
        'and says when it is done', () async {
      final done = XprsFetch.instance
          .requestFiles('X1PUBL', first: const ['X3NEAR']);
      await XprsFetch.instance.tick();
      expect(sent, hasLength(1));
      final ask = XprsPacket.parse(sent.single)!;
      expect(ask['d'], 'X3NEAR', reason: 'the station named first is asked first');
      expect(ask['cmd'], 'history');
      expect(ask['kind'], 'file');
      expect(ask['only'], 'X1PUBL');

      final mine = XprsPacket.parse(_desc('tdeck-1.0.0.bin', 'beta', '2026-12-01_10:00:00'))!;
      expect(XprsFetch.instance.askedFor(mine), isTrue,
          reason: 'the publisher\'s description is a row we asked for');
      expect(
          XprsFetch.instance.askedFor(XprsPacket.parse(
              _desc('x.bin', 'beta', '2026-12-01_10:00:00', from: 'X1ELSE'))!),
          isFalse,
          reason: 'somebody else\'s is not');
      expect(
          XprsFetch.instance.askedFor(XprsPacket.parse(
              't:file f:X1PUBL d:X1ME ts:2026-12-01_10:00:00 file:aa.bin size:1')!),
          isFalse,
          reason: 'a file sent to somebody is mail, not a description');
      XprsFetch.instance.noteHeard(mine);
      XprsFetch.instance.onResult(XprsPacket.parse(
          't:result f:X3NEAR d:X1ME r:${xprsIdentifier(ask)} code:200')!);
      expect(await done, isTrue);
      expect(XprsFetch.instance.lastAnswered('X1PUBL'), 'X3NEAR');
      expect(await XprsFetch.instance.requestFiles('X1PUBL'), isFalse,
          reason: 'not asked again within ten minutes');
    });

    test('a holder may be asked about its own files; a station\'s words are '
        'never asked of itself', () async {
      // An app release mirror answers for the files it holds (12.9.2): the
      // finder names it first and the ask goes to it.
      unawaited(XprsFetch.instance
          .requestFiles('X3SRVA', first: const ['X3SRVA']));
      await XprsFetch.instance.tick();
      final ask = XprsPacket.parse(sent.first)!;
      expect(ask['d'], 'X3SRVA');
      expect(ask['only'], 'X3SRVA');
      expect(ask['kind'], 'file');
      // Its words are asked of its archives, not of it.
      sent.clear();
      XprsFetch.instance.archivers = () => ['X3SRVB', 'X3ARC'];
      expect(XprsFetch.instance.requestStation('X3SRVB'), isTrue);
      await XprsFetch.instance.tick();
      expect(sent, isNotEmpty);
      expect([for (final w in sent) XprsPacket.parse(w)!['d']],
          isNot(contains('X3SRVB')));
    });

    test('an archiver that stayed silent is asked again; one that said it has '
        'nothing is not', () async {
      var now = 1000000;
      XprsFetch.instance.nowMs = () => now;
      final done = XprsFetch.instance.requestFiles('X1PUBL');
      await XprsFetch.instance.tick();
      expect(sent, hasLength(1));
      now += XprsFetch.askGrace.inMilliseconds + 1000; // lost on the air
      await XprsFetch.instance.tick();
      expect(sent, hasLength(2), reason: 'the silent archiver is asked again');
      expect(XprsPacket.parse(sent.last)!['d'], 'X3ARC');
      final ask = XprsPacket.parse(sent.last)!;
      XprsFetch.instance.noteHeard(
          XprsPacket.parse(_desc('tdeck-1.0.0.bin', 'beta', '2026-12-01_10:00:00'))!);
      XprsFetch.instance.onResult(XprsPacket.parse(
          't:result f:X3ARC d:X1ME r:${xprsIdentifier(ask)} code:200')!);
      expect(await done, isTrue);
    });

    test('an archiver with nothing hands over to the next; nobody left is '
        'false', () async {
      final done = XprsFetch.instance.requestFiles('X1PUBL');
      await XprsFetch.instance.tick();
      final ask = XprsPacket.parse(sent.single)!;
      XprsFetch.instance.onResult(XprsPacket.parse(
          't:result f:X3ARC d:X1ME r:${xprsIdentifier(ask)} code:404')!);
      expect(await done, isFalse);
    });
  });

  group('XprsFileCatalog', () {
    final cat = XprsFileCatalog.instance;
    late List<Map<String, dynamic>> rows;
    late List<String> asked;
    setUp(() {
      rows = [];
      asked = [];
      cat
        ..rowsOf = ((_) => rows)
        ..ask = ((p, f) async {
          asked.add(p);
          return true;
        })
        ..holdersOf = ((_) => const ['X1PUBL', 'X3HOLD'])
        ..archivers = (() => const ['X3ARC'])
        ..selfCallsign = (() => 'X1ME')
        ..fetchFrom = null;
    });
    tearDown(() => cat
      ..rowsOf = null
      ..ask = null
      ..holdersOf = null
      ..archivers = null
      ..selfCallsign = null
      ..fetchFrom = null);

    test('believes only the publisher\'s signature, and picks by tag and name',
        () {
      rows = [
        _row(_desc('tdeck-0.7.5.bin', 'beta', '2026-11-01_10:00:00')),
        _row(_desc('tdeck-0.7.6.bin', 'beta', '2026-12-01_10:00:00')),
        _row(_desc('tdeck-0.7.0.bin', 'stable', '2026-11-20_10:00:00')),
        _row(_desc('tdeck-9.9.9.bin', 'beta', '2026-12-05_10:00:00', key: _other)),
        _row(_desc('heltec-v3-0.7.6.bin', 'beta', '2026-12-01_10:00:00')),
      ];
      final beta = cat.described('X1PUBL', _pub,
          tag: 'beta', name: (n) => n.startsWith('tdeck-'));
      expect(beta.map((f) => f.name), ['tdeck-0.7.6.bin', 'tdeck-0.7.5.bin'],
          reason: 'newest first; the forged 9.9.9 is not believed');
      expect(beta.first.ext, 'bin');
      expect(beta.first.size, 1000);
      expect(cat.described('X1PUBL', _pub, tag: 'stable').single.name,
          'tdeck-0.7.0.bin');
    });

    test('asks the archivers only when nothing here matches', () async {
      rows = [_row(_desc('tdeck-0.7.6.bin', 'beta', '2026-12-01_10:00:00'))];
      expect((await cat.newest('X1PUBL', _pub, tag: 'beta'))?.name,
          'tdeck-0.7.6.bin');
      expect(asked, isEmpty);
      expect(await cat.newest('X1PUBL', _pub, tag: 'stable'), isNull);
      expect(asked, ['X1PUBL']);
    });

    test('fetches from the holders in order, the publisher last', () async {
      rows = [_row(_desc('tdeck-0.7.6.bin', 'beta', '2026-12-01_10:00:00'))];
      final f = cat.described('X1PUBL', _pub).single;
      expect(cat.holders(f, first: const ['X3NEAR']),
          ['X3NEAR', 'X3HOLD', 'X3ARC', 'X1PUBL']);
      final tried = <String>[];
      cat.fetchFrom = (f, h, dir, t) async {
        tried.add(h);
        return h == 'X3HOLD' ? '/tmp/got' : null;
      };
      expect(await cat.fetch(f), '/tmp/got');
      expect(tried, ['X3HOLD'], reason: 'nobody named first; the holder answered');
    });
  });

  group('a station that holds a file keeps and serves its description', () {
    late Directory dir;
    final a = XprsArchive.instance;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('xprs-catalog');
      a
        ..init('${dir.path}/archive.zx')
        ..selfCallsign = 'X1ME';
      a.keyResolver = (c) => c == 'X1PUBL' ? _pub : null;
    });
    tearDown(() {
      a.keyResolver = null;
      a.close();
      dir.deleteSync(recursive: true);
    });

    test('keep() takes only a verified description, and the catalog reads it back',
        () {
      expect(
          XprsFileCatalog.instance
              .keep(_desc('tdeck-0.7.6.bin', 'beta', '2026-12-01_10:00:00'), _pub),
          isTrue);
      expect(
          XprsFileCatalog.instance.keep(
              _desc('tdeck-9.9.9.bin', 'beta', '2026-12-02_10:00:00', key: _other),
              _pub),
          isFalse);
      a.flush();
      final got = XprsFileCatalog.instance.described('X1PUBL', _pub);
      expect(got.map((f) => f.name), ['tdeck-0.7.6.bin']);
    });

    test('a private station serves a stranger the description of a file it '
        'holds, and of none it does not', () async {
      final held = _desc('tdeck-0.7.6.bin', 'beta', '2026-12-01_10:00:00');
      final notHeld = _desc('heltec-v3-0.7.6.bin', 'beta', '2026-12-01_10:00:00');
      XprsFileCatalog.instance
        ..keep(held, _pub)
        ..keep(notHeld, _pub);
      a.flush();
      final files = XprsFileServer.instance;
      final sha = xprsFileShaOf(XprsPacket.parse(held)!['file']!)!;
      files.hold(XprsHeldFile(
          path: '/nonexistent', shaHex: sha, size: 1000, name: 'tdeck-0.7.6.bin', ext: 'bin'));
      addTearDown(() => files.drop(sha));

      final srv = XprsHistoryServer.instance..install();
      final aired = <String>[];
      srv.txOverride = (key, bytes, ttl) async {
        aired.add(utf8.decode(bytes));
        return true;
      };
      addTearDown(() => srv.txOverride = null);
      final q = XprsPacket.parse('t:command f:X1ASKA d:X1ME '
          'ts:${xprsNowTs()} cmd:history kind:file only:X1PUBL '
          'since:2026-11-01_00:00:00')!;
      XprsIngest.onCommand!(q, selfBase: 'X1ME', bearer: 'lan');
      bool closed() => aired.any((w) =>
          w.startsWith('t:result') && !w.contains('code:202'));
      for (var i = 0; i < 200 && !closed(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final names = [
        for (final w in aired)
          if (w.startsWith('t:file')) XprsPacket.parse(w)!['name']
      ];
      expect(names, ['tdeck-0.7.6.bin'],
          reason: 'what it holds, with the publisher\'s description; nothing else');
    });
  });

  test('no web: the update finds the member and its approval through the '
      'catalog', () async {
    final cat = XprsFileCatalog.instance;
    const ts = '2026-12-06_00:19:40';
    final apv = 'heltec-v3-0.7.6.bin ${'h' * 60}\n'
        'sensecap-p1-pro-0.7.6.bin ${'p' * 60}\n';
    final rows = [
      _row(_desc('sensecap-p1-pro-0.7.5.bin', 'beta', '2026-12-01_10:00:00')),
      _row(_desc('sensecap-p1-pro-0.7.6.bin', 'beta', ts, size: 201074)),
      _row(_desc('sensecap-p1-pro-x-9.9.9.bin', 'beta', ts)),
      _row(_desc('approvals-beta.txt', 'beta', ts, size: apv.length)),
      _row(_desc('approvals-beta.txt', 'beta', '2026-12-01_10:00:00')),
    ];
    cat
      ..rowsOf = ((_) => rows)
      ..ask = ((p, f) async => true);
    addTearDown(() => cat
      ..rowsOf = null
      ..ask = null);
    final fetched = <String>[];
    final pubHex = _pub.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final (m, f) = await xfwMeshMember(cat, 'sensecap-p1-pro', '', 'beta',
        needsApproval: true,
        publisher: 'X1PUBL',
        keyHex: pubHex,
        fetch: (f) async {
          fetched.add(f.name);
          return Uint8List.fromList(utf8.encode(apv));
        });
    expect(m!.version, '0.7.6');
    expect(m.size, 201074);
    expect(m.sha256, f!.shaHex);
    expect(m.approval, 'p' * 60, reason: 'from the approvals of the same release');
    expect(fetched, ['approvals-beta.txt']);
    await expectLater(
        xfwMeshMember(cat, 'tdeck', '', 'stable',
            needsApproval: false,
            publisher: 'X1PUBL',
            keyHex: pubHex,
            fetch: (_) async => Uint8List(0)),
        throwsStateError,
        reason: 'nobody described it');
  });

  test('the approvals file names each member\'s approval', () {
    const text = 'heltec-v3-0.7.6.bin AAAA\nsensecap-p1-pro-0.7.6.bin BBBB\n';
    expect(xfwApprovalIn(text, 'sensecap-p1-pro-0.7.6.bin'), 'BBBB');
    expect(xfwApprovalIn(text, 'tdeck-0.7.6.bin'), '');
    expect(xfwApprovalsName('beta'), 'approvals-beta.txt');
    expect(utf8.encode(text), isA<Uint8List>());
  });
}
