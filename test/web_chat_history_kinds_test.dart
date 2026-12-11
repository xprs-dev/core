// What GET /api/xprs/history hands a visitor by packet type (spec/API-HTTP.md):
// conversation by default, and a station's `t:service` announcements only
// when asked for by name, which is how a browser with no station of its own
// finds archivers to keep its mail (XPRS.md 12.9).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';

void main() {
  late List<List<String>> asked;

  WebChatApi make() => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) {
          asked.add(List.of(types));
          return <Map<String, dynamic>>[];
        },
        held: (_) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3PTZM',
        keyOf: (_) => null,
        appPath: () => null,
      );

  setUp(() => asked = []);

  Future<List<String>> typesFor(String? kind) async {
    asked = [];
    final r = await make().handle('GET', '/api/xprs/history', {if (kind != null) 'kind': kind}, '');
    expect(r.status, 200);
    return asked.single;
  }

  test('service announcements come when named', () async {
    expect(await typesFor('service'), ['service']);
    expect(await typesFor('identity,service'), ['identity', 'service']);
  });

  // A browser reading a group asks the station to keep and fetch it, as the
  // app does for a group it opens (the host decides whether it is new).
  test('a group read is told to the host; a room by range is not', () async {
    final read = <String>[];
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      roomRows: ({required room, sinceMs, untilMs, required types, required limit}) => [],
      held: (_) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3PTZM',
      keyOf: (_) => null,
      appPath: () => null,
    )..onGroupRead = read.add;
    await api.handle('GET', '/api/xprs/history', {'room': 'X5986A'}, '');
    await api.handle('GET', '/api/xprs/history', {'room': 'LISBOA'}, '');
    await api.handle('GET', '/api/xprs/history', {'room': 'global'}, '');
    expect(read, ['X5986A', 'LISBOA']);
  });

  test('and never in the default listing', () async {
    final none = await typesFor(null);
    expect(none, isNot(contains('service')));
    expect(none, contains('message'));
    expect(await typesFor('command'), isNot(contains('command')));
  });

  // A person's devices off, a visitor finds where their words are kept
  // (XPRS.md 12.9): one callsign read answers the archivers that keep it.
  test('one callsign read says which archivers keep it', () async {
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (_) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3PTZM',
      keyOf: (_) => null,
      appPath: () => null,
      keepersOf: (c) => c == 'X1WATT' ? ['X3N5K5', 'X3ARC1'] : [],
    );
    final one = await api.handle('GET', '/api/xprs/history', {'call': 'X1WATT', 'kind': 'status,blog'}, '');
    expect(one.json['try'], ['X3N5K5', 'X3ARC1']);
    final none = await api.handle('GET', '/api/xprs/history', {'call': 'X1NONE'}, '');
    expect(none.json['try'], isEmpty);
    final all = await api.handle('GET', '/api/xprs/history', const {}, '');
    expect(all.json.containsKey('try'), isFalse, reason: 'only for one callsign');
  });
}
