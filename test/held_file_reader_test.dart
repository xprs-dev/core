// A file held only through an async reader (a collection's file, read in a
// worker): served by HTTP whole and by range, and staged into the Bluetooth
// spool a part at a time, where its windows read back synchronously.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/mesh/mesh_bulk_spool.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';

void main() {
  late Directory dir;
  final data = Uint8List.fromList(List<int>.generate(3 << 20, (i) => i * 7 & 0xff));
  final hex = crypto.sha256.convert(data).toString();
  final ref = '${base64Url.encode(crypto.sha256.convert(data).bytes).replaceAll('=', '')}.mp4';
  var reads = 0;

  Future<Uint8List?> reader(int o, int n) async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    reads++;
    if (o >= data.length) return Uint8List(0);
    return Uint8List.sublistView(data, o, (o + n).clamp(0, data.length));
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('held_reader_');
    reads = 0;
    XprsFileServer.instance.hold(XprsHeldFile(
        reader: reader, shaHex: hex, size: data.length, name: 'film.mp4', ext: 'mp4'));
  });
  tearDown(() {
    XprsFileServer.instance.drop(hex);
    dir.deleteSync(recursive: true);
  });

  test('HTTP serves a reader-held file by range and refuses it whole past the limit',
      () async {
    final store = MediaArchive.forDirectory(dir.path);
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      fileStore: () => store,
      fileMax: 1 << 20,
    );
    final srv = StationWebServer(api: api, page: Uint8List.fromList(utf8.encode('<html></html>')));
    await srv.start(port: 0, address: '127.0.0.1');
    final http = HttpClient();
    try {
      Future<(int, List<int>)> get(String range) async {
        final r = await http.getUrl(Uri.parse('http://127.0.0.1:${srv.port}/api/xprs/file/$ref'));
        r.headers.set(HttpHeaders.rangeHeader, range);
        final res = await r.close();
        final out = <int>[];
        await for (final c in res) {
          out.addAll(c);
        }
        return (res.statusCode, out);
      }

      final (st, part) = await get('bytes=2000000-2000099');
      expect(st, 206);
      expect(part, data.sublist(2000000, 2000100));
      final (st2, all) = await get('bytes=0-');
      expect(st2, 206);
      expect(all.length, data.length);
      expect(crypto.sha256.convert(all).toString(), hex);
      expect(reads, greaterThan(1));
      // Whole without a range: the page's limit (1 MiB) applies, as on disk.
      final whole = await api.handle('GET', '/api/xprs/file/$ref', const {}, '');
      expect(whole.status, 413);
    } finally {
      http.close(force: true);
      await srv.stop();
    }
  });

  test('the Bluetooth spool stages a reader-held file and serves its windows', () async {
    MeshBulkSpool.instance.init('${dir.path}/spool', MediaArchive.forDirectory('${dir.path}/m'));
    final ok = await MeshBulkSpool.instance.enqueueFromReader(reader, hex, data.length,
        target: 'X1PEER', origin: 'X3TEST', name: 'film.mp4', ext: 'mp4');
    expect(ok, isTrue);
    expect(MeshBulkSpool.instance.holds(hex), isTrue);
    final sha = MeshBulkSpool.hexSha(hex);
    expect(MeshBulkSpool.instance.readAt(sha, 1 << 20, 4096), data.sublist(1 << 20, (1 << 20) + 4096));
    // Asked again while spooled: nothing new is staged.
    expect(await MeshBulkSpool.instance.enqueueFromReader(reader, hex, data.length,
        target: 'X1PEER', origin: 'X3TEST'), isFalse);
    expect(File('${dir.path}/spool/$hex.part.staging').existsSync(), isFalse);
  });
}
