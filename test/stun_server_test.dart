// The one question of a direct lane our hub answers (stun_server_io.dart).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/stun_server_io.dart';

Uint8List _question({int len = 0}) => Uint8List.fromList([
      0, 1, 0, len, 0x21, 0x12, 0xA4, 0x42, //
      1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, ...List.filled(len, 0),
    ]);

void main() {
  test('an address is answered as RFC 8489 writes it', () {
    // RFC 5769 2.2: 192.0.2.1 port 32853 under this transaction.
    final q = Uint8List.fromList([
      0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42, //
      0xb7, 0xe7, 0xa7, 0x01, 0xbc, 0x34, 0xd6, 0x86, 0xfa, 0x87, 0xdf, 0xae,
    ]);
    final a = stunAnswer(q, InternetAddress('192.0.2.1'), 32853)!;
    expect(a.sublist(0, 4), [1, 1, 0, 12]);
    expect(a.sublist(4, 20), q.sublist(4));
    expect(a.sublist(20),
        [0, 0x20, 0, 8, 0, 1, 0xa1, 0x47, 0xe1, 0x12, 0xa6, 0x43]);
    // The same client on a socket that hears both.
    expect(stunAnswer(q, InternetAddress('::ffff:192.0.2.1'), 32853), a);
    // RFC 5769 2.3: IPv6.
    final six = stunAnswer(
        q, InternetAddress('2001:db8:1234:5678:11:2233:4455:6677'), 32853)!;
    expect(six.sublist(20), [
      0, 0x20, 0, 20, 0, 2, 0xa1, 0x47, //
      0x01, 0x13, 0xa9, 0xfa, 0xa5, 0xd3, 0xf1, 0x79,
      0xbc, 0x25, 0xf4, 0xb5, 0xbe, 0xd2, 0xb9, 0xd9,
    ]);
  });

  test('what is not the question gets silence', () {
    final from = InternetAddress('192.0.2.1');
    expect(stunAnswer(Uint8List(0), from, 1), isNull);
    expect(stunAnswer(_question()..[1] = 3, from, 1), isNull);
    expect(stunAnswer(_question()..[4] = 0, from, 1), isNull);
    expect(stunAnswer(_question()..[3] = 8, from, 1), isNull);
    expect(stunAnswer(_question(len: 8), from, 1), isNotNull);
  });

  test('over a socket, and not more than it should in a second', () async {
    final s = (await StunServer.start(0, on: [InternetAddress.loopbackIPv4]))!;
    addTearDown(s.close);
    final c = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(c.close);
    var got = 0;
    final first = Completer<Uint8List>();
    c.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = c.receive()) != null;) {
        got++;
        if (!first.isCompleted) first.complete(d!.data);
      }
    });
    StunServer.perSecond = 3;
    addTearDown(() => StunServer.perSecond = 200);
    for (var i = 0; i < 40; i++) {
      c.send(_question(), InternetAddress.loopbackIPv4, s.port);
    }
    final a = await first.future.timeout(const Duration(seconds: 5));
    expect((a[26] << 8 | a[27]) ^ 0x2112, c.port);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(got, lessThanOrEqualTo(6)); // two seconds may be touched
  });
}
