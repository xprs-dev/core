import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/connections/internet/public_name/public_address_io.dart';

void main() {
  test('stableV6Addresses skips temporary and deprecated addresses', () {
    final dir = Directory.systemTemp.createTempSync('if_inet6');
    final f = File('${dir.path}/if_inet6')
      ..writeAsStringSync(
        // stable-privacy (flags 0x00), temporary (0x01), deprecated
        // temporary (0x21), stable deprecated (0x20), loopback.
        '2a020908261600000000000000000001 02 40 00 00 eth0\n'
        '2a020908261600000000000000000002 02 40 00 01 eth0\n'
        '2a020908261600000000000000000003 02 40 00 21 eth0\n'
        '2a020908261600000000000000000004 02 40 00 20 eth0\n'
        '00000000000000000000000000000001 01 80 10 80 lo\n',
      );
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(stableV6Addresses(path: f.path), {'2a02:908:2616::1', '::1'});
  });

  test('stableV6Addresses is empty without the file', () {
    expect(stableV6Addresses(path: '/nonexistent/if_inet6'), isEmpty);
  });
}
