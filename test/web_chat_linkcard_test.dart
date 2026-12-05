// GET /api/linkcard: a station with the internet makes link cards for the web
// chat page, as the phone's Link cards wapp makes them for the app; only for
// a visitor who proved their key, at a bounded rate, and the page is told
// whether this station can (a board without the internet cannot).
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

final _alice = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);

void main() {
  const lan = '192.168.178.20';
  late List<String> asked;

  WebChatApi make({bool cards = true}) {
    final a = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3PTZM',
      keyOf: (c) => c == 'X1ALIC' ? XprsCrypto.publicKeyXOnly(_alice) : null,
      appPath: () => null,
    );
    if (cards) {
      a.linkCard = (url) async {
        asked.add(url);
        return {'ok': true, 'url': url, 'title': 'T', 'summary': 'S', 'site': 'example.com'};
      };
    }
    return a;
  }

  Future<String> session(WebChatApi a) async {
    final n = (await a.handle('GET', '/api/session', {}, '', peer: lan)).json['nonce'];
    final wire = xprsSign(
            XprsPacket.parse('t:session f:X1ALIC ts:2026-10-15_12:00:00 m:$n')!, _alice)
        .encode();
    final r = await a.handle('POST', '/api/session', {}, wire, peer: lan);
    return r.json['session'] as String;
  }

  setUp(() => asked = []);

  test('the page is told whether this station makes cards', () async {
    Future<Object?> flag(WebChatApi a) async =>
        ((await a.handle('GET', '/api/services', {}, '')).json['page'] as Map)['linkcard'];
    expect(await flag(make()), true);
    expect(await flag(make(cards: false)), false);
  });

  test('only for a visitor who proved their key', () async {
    final a = make();
    final r = await a.handle('GET', '/api/linkcard', {'url': 'https://example.com/'}, '', peer: lan);
    expect(r.status, 403);
    expect(asked, isEmpty, reason: 'nothing fetched for a stranger');
  });

  test('a proven visitor gets the card', () async {
    final a = make();
    final s = await session(a);
    final r = await a.handle('GET', '/api/linkcard',
        {'url': 'https://example.com/a', 'session': s}, '', peer: lan);
    expect(r.status, 200);
    expect(r.json['title'], 'T');
    expect(asked, ['https://example.com/a']);
  });

  test('at most twenty a minute per visitor', () async {
    final a = make();
    final s = await session(a);
    var last = 0;
    for (var i = 0; i < 21; i++) {
      last = (await a.handle('GET', '/api/linkcard',
              {'url': 'https://example.com/$i', 'session': s}, '', peer: lan))
          .status;
    }
    expect(last, 429);
    expect(asked.length, 20);
  });

  test('a station without the hook has no such endpoint', () async {
    final a = make(cards: false);
    final s = await session(a);
    final r = await a.handle('GET', '/api/linkcard',
        {'url': 'https://example.com/', 'session': s}, '', peer: lan);
    expect(r.status, isNot(200));
  });
}
