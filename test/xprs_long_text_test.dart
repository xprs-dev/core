// A stranger's text of megabytes: read in one pass, and refused at the doors
// that take a packet. A letter a person wrote is not refused for its length.
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/web_chat_rns.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  const head = 't:message f:X1QZ3N m:hi';
  final sig = 'A' * 60;

  test('megabytes of trailer words are read in one pass', () {
    for (final unit in [' via:X3AAAA', ' sig:$sig', ' sig:$sig via:X3AAAA K9 x', ' v', '\n']) {
      final w = '$head${unit * (2300000 ~/ unit.length)} x';
      final sw = Stopwatch()..start();
      expect(XprsPacket.parse(w), isNotNull);
      // One pass takes a fraction of a second; one pass for every word took
      // 26 seconds for a megabyte.
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)), reason: unit.trim());
    }
  });

  test('the trailer is still found behind many words that look like one', () {
    final p = XprsPacket.parse('$head${' via:X3AAAA x' * 500} sig:$sig via:X3BBBB,X3CCCC K9Y4,X3')!;
    expect(p['sig'], sig);
    expect(p['via'], 'X3AAAA,X3BBBB,X3CCCC');
    expect(p['m'], 'hi${' x' * 500}');
  });

  test('a frame longer than a door reads is no packet', () {
    PacketGateway.debugReset();
    addTearDown(PacketGateway.debugReset);
    final v = PacketGateway.instance.receive(
        Uint8List.fromList(utf8.encode('$head ${'a' * XprsPacket.maxReadBytes}')),
        bearer: 'lan', lane: RxLane.datagram);
    expect(v, RxVerdict.ignored);
    expect(PacketGateway.xprsFrames, 0);
  });

  test('over a link: a long body or value is refused, a file goes up to its own limit', () async {
    final asked = <String>[];
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (w) => asked.add(w),
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      fileStore: () => null,
      fileMax: 100000,
    );
    Future<int> ask(String m, String p, {Object? b, Map<String, String> q = const {}}) async =>
        ((await webChatLinkAnswer(api, {'m': m, 'p': p, 'q': q, 'b': b}, 'rns:1'))! as Map)['s'] as int;
    final long = '$head ${'a' * WebChatApi.maxBody}';
    expect(await ask('POST', '/api/xprs/packet', b: long), 413);
    expect(await ask('POST', '/api/xprs/packet', b: utf8.encode(long)), 413);
    expect(await ask('GET', '/api/xprs/history', q: {'room': long}), 413);
    expect(await ask('GET', '/api/xprs/history'), 200);
    expect(await ask('POST', '/api/xprs/file/x.png', b: Uint8List(100001)), 413);
    expect(await ask('POST', '/api/xprs/file/x.png', b: Uint8List(50000)), isNot(413));
    expect(asked, isEmpty);
  });
}
