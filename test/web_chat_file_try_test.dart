// A file this station does not hold: the 404 names who does (XPRS.md 8.1,
// 12.9.2), the same list a `q:have` miss names in `m:try`, by GET and by
// the streamed reader alike, and nobody when the index knows nobody.
import 'dart:io';

import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';

void main() {
  late Directory dir;
  late WebChatApi api;
  const ref = 'Zm9vYmFyZm9vYmFyZm9vYmFyZm9vYmFyZm9vYmFyZm8.mp4';
  final fs = XprsFileServer.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('file_try_');
    final store = MediaArchive.forDirectory(dir.path);
    api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      fileStore: () => store,
    );
  });
  tearDown(() {
    fs.holderIndex = null;
    fs.holderSize = null;
    fs.otherArchivers = null;
    dir.deleteSync(recursive: true);
  });

  test('names the holders the index knows, and the size they said', () async {
    fs.holderIndex = (_) => ['X3KEEP', 'X19M02'];
    fs.holderSize = (_) => 123456;
    final r = await api.handle('GET', '/api/xprs/file/$ref', const {}, '');
    expect(r.status, 404);
    expect(r.json['try'], ['X3KEEP', 'X19M02']);
    expect(r.json['size'], 123456);
    final f = api.openFile(ref);
    expect(f.reply!.status, 404);
    expect(f.reply!.json['try'], ['X3KEEP', 'X19M02']);
  });

  test('with no holder known, a few other archivers, never itself', () async {
    fs.otherArchivers = () => ['X3TEST', 'X3ARC1', 'X3ARC2'];
    final r = await api.handle('GET', '/api/xprs/file/$ref', const {}, '');
    expect(r.status, 404);
    expect(r.json['try'], ['X3ARC1', 'X3ARC2']);
  });

  test('nobody to name: a plain 404', () async {
    final r = await api.handle('GET', '/api/xprs/file/$ref', const {}, '');
    expect(r.status, 404);
    expect(r.json.containsKey('try'), isFalse);
  });
}
