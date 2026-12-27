// GET /api/xprs/history?room=<X6>: a torrent this station holds, read by a
// browser (xprs.dev/in/x6…): its listing as the same lines the air gets for
// `cmd:history only:X6`, or 404 when it is not held here.
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _alice = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);

void main() {
  var clock = DateTime.utc(2026, 12, 9, 12);
  final Map<String, Uint8List> keys = {'X1ALIC': XprsCrypto.publicKeyXOnly(_alice)};
  WebChatApi make() => WebChatApi(
        fileStore: () => null,
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) =>
            <Map<String, dynamic>>[],
        held: (_) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        keyOf: (c) => keys[c],
        appPath: () => null,
        now: () => clock = clock.add(const Duration(seconds: 1)),
      );

  final asked = <String>[];
  setUp(() {
    asked.clear();
    XprsHistoryServer.instance.collectionHistory = (ref, only, since) async {
      asked.add(ref);
      if (ref != 'X6M9Q8') return null;
      return [
        XprsPacket.parse('t:file size:105707 file:AbC m:Photos/one.jpg')!,
        XprsPacket.parse('t:file size:183 file:DeF m:Notes.md')!,
      ];
    };
  });
  tearDown(() => XprsHistoryServer.instance.collectionHistory = null);

  test('a held torrent is listed, whatever case the link used', () async {
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'x6m9q8'}, '');
    expect(r.status, 200);
    expect(asked, ['X6M9Q8']);
    final rows = (r.json['rows'] as List).cast<Map>();
    expect(rows, hasLength(2));
    expect(rows.first['type'], 'file');
    expect('${rows.first['wire']}', contains('m:Photos/one.jpg'));
    expect(r.json['room'], 'X6M9Q8');
  });

  test('a described picture\'s row carries what it is (7.7.1), the others do not', () async {
    final sha = List.filled(32, 'ab').join();
    final ref = xprsFileRefOf(sha, 'jpg');
    XprsHistoryServer.instance.collectionHistory = (r, only, since) async => [
          XprsPacket.parse('t:file size:10 file:$ref m:Photos/one.jpg')!,
          XprsPacket.parse('t:file size:183 file:DeF m:Notes.md')!,
        ];
    XprsHistoryServer.instance.collectionAbout = (x6) async => {
          sha: XprsPacket.parse('t:file file:$ref tag:radio m:Morning at the antenna')!,
        };
    addTearDown(() => XprsHistoryServer.instance.collectionAbout = null);
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'X6M9Q8'}, '');
    final rows = (r.json['rows'] as List).cast<Map>();
    expect('${rows.first['about']}', contains('m:Morning at the antenna'));
    expect(rows.last.containsKey('about'), isFalse);
  });

  test('a picture with a thumbnail says so, and the thumbnail is served by its ref', () async {
    final sha = List.filled(32, 'cd').join();
    final ref = xprsFileRefOf(sha, 'jpg');
    XprsHistoryServer.instance.collectionHistory = (r, only, since) async => [
          XprsPacket.parse('t:file size:10 file:$ref m:Photos/one.jpg')!,
          XprsPacket.parse('t:file size:183 file:DeF m:Notes.md')!,
        ];
    XprsHistoryServer.instance.collectionThumbed = (x6) async => {sha};
    XprsHistoryServer.instance.collectionThumb =
        (s, {bool private = false}) async => s == sha && !private ? Uint8List.fromList([0xFF, 0xD8, 1]) : null;
    addTearDown(() {
      XprsHistoryServer.instance.collectionThumbed = null;
      XprsHistoryServer.instance.collectionThumb = null;
    });
    final a = make();
    final r = await a.handle('GET', '/api/xprs/history', {'room': 'X6M9Q8'}, '');
    final rows = (r.json['rows'] as List).cast<Map>();
    expect(rows.first['thumb'], 1);
    expect(rows.last.containsKey('thumb'), isFalse);
    final t = await a.handle('GET', '/api/xprs/file/$ref', {'thumb': '1'}, '');
    expect(t.status, 200);
    expect(t.bytes, [0xFF, 0xD8, 1]);
    final none = await a.handle('GET', '/api/xprs/file/${xprsFileRefOf(List.filled(32, 'ee').join(), 'jpg')}', {'thumb': '1'}, '');
    expect(none.status, 404);
  });

  test('the list an archive keeps is given to who asks for it, never as if it had the files', () async {
    XprsHistoryServer.instance.keptCollection = (x6) async => x6 != 'X6KEPT'
        ? null
        : (lines: [XprsPacket.parse('t:file size:9 file:GhI m:Notes/plan.txt')!], about: const <String, XprsPacket>{});
    addTearDown(() => XprsHistoryServer.instance.keptCollection = null);
    final a = make();
    Future<WebChatReply> ask(Map<String, String> q) => a.handle('GET', '/api/xprs/history', q, '');
    expect((await ask({'room': 'X6KEPT'})).status, 404);
    final r = await ask({'room': 'x6kept', 'kept': '1'});
    expect(r.status, 200);
    expect(r.json['kept'], true);
    expect(r.json['holders'], isEmpty);
    expect('${r.json['rows']}', contains('Notes/plan.txt'));
    expect((await ask({'room': 'X6M9Q8', 'kept': '1'})).json.containsKey('kept'), isFalse);
    expect((await ask({'room': 'X6ZZZZ', 'kept': '1'})).status, 404);
  });

  test('one not held here is a 404', () async {
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'X6ZZZZ'}, '');
    expect(r.status, 404);
  });

  test('a chat room is still a chat room', () async {
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'local'}, '');
    expect(r.status, 200);
    expect(asked, isEmpty);
  });

  test('a private one is read by a member with a proven session, and an '
      'invitation link\'s secret is handed on', () async {
    final calls = <String>[];
    XprsHistoryServer.instance.memberCollectionHistory = (x6, who, since, {String invite = ''}) async {
      calls.add('$x6 $who $invite');
      if (who != 'X1ALIC' || invite != 'S3CRET') return null;
      return [XprsPacket.parse('t:file size:9 file:GhI m:Notes/plan.txt')!];
    };
    addTearDown(() => XprsHistoryServer.instance.memberCollectionHistory = null);
    final a = make();
    const lan = '192.168.178.20';
    final n = (await a.handle('GET', '/api/session', {}, '', peer: lan)).json['nonce'];
    final proof = await a.handle('POST', '/api/session', {},
        xprsSign(XprsPacket.parse('t:session f:X1ALIC ts:2026-12-09_12:00:00 m:$n')!, _alice).encode(),
        peer: lan);
    final session = proof.json['session'] as String;

    // Without a session: as if it were not here, and nobody is asked.
    expect((await a.handle('GET', '/api/xprs/history', {'room': 'X6PRIV'}, '', peer: lan)).status, 404);
    expect(calls, isEmpty);
    final r = await a.handle(
        'GET', '/api/xprs/history', {'room': 'x6priv', 'session': session, 'invite': 'S3CRET'}, '',
        peer: lan);
    expect(r.status, 200);
    expect(calls, ['X6PRIV X1ALIC S3CRET']);
    expect('${(r.json['rows'] as List).single['wire']}', contains('m:Notes/plan.txt'));
  });

  test('a member\'s file is served to their session only, never cached as open', () async {
    final sha = List.filled(32, 'ab').join();
    XprsFileServer.instance.memberFile = (s, who) => s == sha && who == 'X1ALIC'
        ? XprsHeldFile(
            reader: (o, n) async => Uint8List.fromList(List.filled(n, 7)), shaHex: sha, size: 4, name: 'a.txt', ext: 'txt')
        : null;
    addTearDown(() => XprsFileServer.instance.memberFile = null);
    final a = make();
    const lan = '192.168.178.20';
    final n = (await a.handle('GET', '/api/session', {}, '', peer: lan)).json['nonce'];
    final session = (await a.handle('POST', '/api/session', {},
            xprsSign(XprsPacket.parse('t:session f:X1ALIC ts:2026-12-09_12:00:00 m:$n')!, _alice).encode(),
            peer: lan))
        .json['session'] as String;
    expect((await a.handle('GET', '/api/xprs/file/$sha.txt', {}, '', peer: lan)).status, 404);
    final r = await a.handle('GET', '/api/xprs/file/$sha.txt', {'session': session}, '', peer: lan);
    expect(r.status, 200);
    expect(r.headers['Cache-Control'], startsWith('private'));
  });
}
