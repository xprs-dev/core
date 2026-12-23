// Files by reference through the visitor API (spec/API-HTTP.md
// /api/xprs/file/<ref>, XPRS.md 7.7): stored only when the bytes hash to the
// reference, read back by anyone while public, refused when private.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';

String _ref(List<int> bytes, String ext) =>
    '${base64Url.encode(crypto.sha256.convert(bytes).bytes).replaceAll('=', '')}.$ext';

void main() {

  late Directory dir;
  late MediaArchive store;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('web_chat_file_');
    store = MediaArchive.forDirectory(dir.path);
  });
  tearDown(() {
    XprsFileServer.instance.authorize = null;
    dir.deleteSync(recursive: true);
  });

  WebChatApi make({bool files = true, int max = 1000}) => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
        held: (t) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        keyOf: (_) => null,
        appPath: () => null,
        fileStore: files ? () => store : null,
        fileMax: max,
      );

  final png = Uint8List.fromList(List.generate(300, (i) => i * 13 & 0xff));

  test('services says what files it serves, and a host without a store says nothing', () async {
    final sv = (await make().handle('GET', '/api/services', {}, '')).json;
    expect(sv['file'], {'get': true, 'put': true, 'max': 1000});
    expect((await make(files: false).handle('GET', '/api/services', {}, '')).json['file'], isNull);
    final r = await make(files: false).handle('GET', '/api/xprs/file/${_ref(png, 'png')}', {}, '');
    expect(r.status, 404);
  });

  test('services names the maps a shared folder holds, so a page draws one at once', () async {
    final sha = crypto.sha256.convert(png).toString();
    XprsFileServer.instance.hold(XprsHeldFile(
        path: '${dir.path}/world-z10-20261125.pmtiles', shaHex: sha, size: 300,
        name: 'world-z10-20261125.pmtiles', ext: 'pmtiles'));
    XprsFileServer.instance.hold(XprsHeldFile(
        path: '${dir.path}/notes.txt', shaHex: 'ab' * 32, size: 5, name: 'notes.txt', ext: 'txt'));
    try {
      final maps = (await make().handle('GET', '/api/services', {}, '')).json['maps'] as List;
      expect(maps, [
        {'ref': _ref(png, 'pmtiles'), 'name': 'world-z10-20261125.pmtiles', 'size': 300}
      ]);
    } finally {
      XprsFileServer.instance.drop(sha);
      XprsFileServer.instance.drop('ab' * 32);
    }
  });

  test('stored when the bytes match, then served with its type', () async {
    final api = make();
    final ref = _ref(png, 'png');
    expect((await api.handle('GET', '/api/xprs/file/$ref', {}, '')).status, 404);
    final put = await api.handle('POST', '/api/xprs/file/$ref', {}, '', peer: 'a', raw: png);
    expect(put.status, 200);
    expect(put.json['size'], 300);
    final got = await api.handle('GET', '/api/xprs/file/$ref', {}, '');
    expect(got.status, 200);
    expect(got.bytes, png);
    expect(got.contentType, 'image/png');
    expect(got.headers['Cache-Control'], contains('immutable'));
    // The 64-hex form names the same file.
    final hex = crypto.sha256.convert(png).toString();
    expect((await api.handle('GET', '/api/xprs/file/$hex.png', {}, '')).bytes, png);
  });

  test('refused: wrong bytes, too large, not a reference, no bytes', () async {
    final api = make();
    final other = Uint8List.fromList([1, 2, 3]);
    expect((await api.handle('POST', '/api/xprs/file/${_ref(png, 'png')}', {}, '', peer: 'a', raw: other)).status, 400);
    final big = Uint8List(1001);
    expect((await api.handle('POST', '/api/xprs/file/${_ref(big, 'bin')}', {}, '', peer: 'a', raw: big)).status, 413);
    expect((await api.handle('POST', '/api/xprs/file/hello.png', {}, '', peer: 'a', raw: png)).status, 400);
    expect((await api.handle('POST', '/api/xprs/file/${_ref(png, 'png')}', {}, '', peer: 'a')).status, 400);
    expect((await api.handle('GET', '/api/xprs/file/${_ref(png, 'png')}.', {}, '')).status, 400);
  });

  test('a private file is not served to a visitor who proved nothing', () async {
    final api = make();
    final ref = _ref(png, 'png');
    await api.handle('POST', '/api/xprs/file/$ref', {}, '', peer: 'a', raw: png);
    XprsFileServer.instance.authorize = (sha, who, {required bool sigVerified}) => sigVerified;
    expect((await api.handle('GET', '/api/xprs/file/$ref', {}, '')).status, 403);
  });

  test('streamed: an upload a piece at a time, a file read by range', () async {
    final a = make(max: 5000);
    final data = List<int>.generate(4000, (i) => i * 7 & 0xff);
    final ref = _ref(data, 'mp4');
    final up = a.beginFilePut(ref, const {}, '192.168.1.9', data.length);
    expect(up.reply, isNull);
    for (var at = 0; at < data.length; at += 700) {
      await up.add(data.sublist(at, (at + 700).clamp(0, data.length)));
    }
    expect((await up.finish()).status, 200);
    final f = a.openFile(ref);
    expect(f.reply, isNull);
    expect(f.size, data.length);
    expect(f.contentType, 'video/mp4');
    expect(await f.read(1000, 10), data.sublist(1000, 1010));
    // A stranger keeps the visitor's limit, said before a byte is read and
    // again if the body runs past it.
    final big = List<int>.filled(6000, 3);
    expect(a.beginFilePut(_ref(big, 'mp4'), const {}, '192.168.1.9', big.length).reply!.status, 413);
    final sneaky = a.beginFilePut(_ref(big, 'mp4'), const {}, '192.168.1.9', 10);
    await sneaky.add(big);
    expect((await sneaky.finish()).status, 413);
    final wrong = a.beginFilePut(_ref([1, 2], 'jpg'), const {}, '192.168.1.9', 2);
    await wrong.add([2, 1]);
    expect((await wrong.finish()).status, 400);
    expect(a.openFile(_ref([1, 2], 'jpg')).reply!.status, 404);
  });
}
