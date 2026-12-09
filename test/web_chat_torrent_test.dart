// GET /api/xprs/history?room=<X6>: a torrent this station holds, read by a
// browser (xprs.dev/in/x6…): its listing as the same lines the air gets for
// `cmd:history only:X6`, or 404 when it is not held here.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  WebChatApi make() => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) =>
            <Map<String, dynamic>>[],
        held: (_) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        keyOf: (_) => null,
        appPath: () => null,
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

  test('one not held here is a 404', () async {
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'X6ZZZZ'}, '');
    expect(r.status, 404);
  });

  test('a chat room is still a chat room', () async {
    final r = await make().handle('GET', '/api/xprs/history', {'room': 'local'}, '');
    expect(r.status, 200);
    expect(asked, isEmpty);
  });
}
