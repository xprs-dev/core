// DesecDns (lib/src/services/names/desec_dns_io.dart) and the names keeper
// against a pretend deSEC on this machine: an API that keeps the records and
// a name server that shows them. As the real one did on 2026-12-28, it can
// lose a record on the way to the name server, and publishes only changes.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/names/desec_dns_io.dart';
import 'package:xprs_core/src/services/names/names_keeper.dart';

class PretendDesec {
  late HttpServer api;
  late RawDatagramSocket dns;
  final Map<String, List<String>> kept = {}, shown = {};
  bool mute = false;

  Future<void> start() async {
    api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    api.listen((q) async {
      final body = await utf8.decodeStream(q);
      if (q.method == 'PUT') {
        for (final r in jsonDecode(body) as List) {
          final k = '${r['subname']} ${r['type']}';
          final now = (r['records'] as List).cast<String>();
          if ((kept[k] ?? const []).join() == now.join()) continue;
          kept[k] = shown[k] = now;
        }
      } else {
        q.response.write('{}'); // a CAA is there
      }
      await q.response.close();
    });
    dns = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    dns.listen((_) {
      final d = dns.receive();
      if (d == null || mute) return;
      final q = d.data, n = q[12];
      final label = ascii.decode(q.sublist(13, 13 + n));
      final type = q[q.length - 3];
      final rows = shown['$label ${type == 1 ? 'A' : 'AAAA'}'] ?? const [];
      final b = BytesBuilder()
        ..add([q[0], q[1], 0x84, 0, 0, 1, 0, rows.length, 0, 0, 0, 0])
        ..add(q.sublist(12));
      for (final a in rows) {
        final raw = InternetAddress(a).rawAddress;
        b
          ..add([0xc0, 12, 0, type, 0, 1, 0, 0, 3, 132, 0, raw.length])
          ..add(raw);
      }
      dns.send(b.takeBytes(), d.address, d.port);
    });
  }

  Future<void> stop() async {
    dns.close();
    await api.close(force: true);
  }
}

void main() {
  late PretendDesec d;
  late DesecDns dns;
  setUp(() async {
    d = PretendDesec();
    await d.start();
    dns = DesecDns(
      zone: 'xprs.dev',
      token: 't',
      api: 'http://127.0.0.1:${d.api.port}',
      nameServers: const ['127.0.0.1'],
      dnsPort: d.dns.port,
    );
  });
  tearDown(() async {
    dns.close();
    await d.stop();
  });

  test('shown: what the name server says, both, one or none', () async {
    await dns.set('x3aaaa', v4: '93.184.216.1', v6: '2a02:908:1::1');
    expect(await dns.shown('x3aaaa'), [('93.184.216.1', '2a02:908:1::1')]);
    await dns.set('x3aaaa', v6: '2a02:908:1::1');
    expect(await dns.shown('x3aaaa'), [(null, '2a02:908:1::1')]);
    expect(await dns.shown('x3bbbb'), [(null, null)]);
  });

  test('a morning without IPv4, and a record lost at the provider', () async {
    var clock = DateTime.utc(2026, 12, 28, 8);
    final log = <String>[];
    final k = NamesKeeper(
      zone: 'xprs.dev',
      store: MemoryNamesStore(),
      dns: dns,
      ownCallsign: 'X3N5K5',
      ownKeyHex: '11' * 32,
      now: () => clock,
      log: log.add,
    );
    Future<void> minutes(int n) async {
      for (var i = 0; i < n; i++) {
        clock = clock.add(const Duration(minutes: 1));
        await k.sweep();
      }
    }

    const v4 = '93.184.216.1', v6 = '2a02:908:1::1';
    await k.keepOwn(v4: v4, v6: v6);
    await minutes(10);
    await k.keepOwn(v6: v6); // the line loses IPv4
    await minutes(10);
    expect(d.shown['x3n5k5 A'], [v4]);
    d.shown['x3n5k5 A'] = []; // the provider forgets it, its API does not
    await k.keepOwn(v4: v4, v6: v6);
    expect(d.kept['x3n5k5 A'], [v4]);
    await minutes(7);
    expect(d.shown['x3n5k5 A'], [v4]);
    expect(d.shown['x3n5k5 AAAA'], [v6]);
    await minutes(10);
    expect(log.last, contains('shown right again'));
  });

  test('a name server that does not answer says nothing', () async {
    await dns.set('x3aaaa', v4: '93.184.216.1');
    d.mute = true;
    expect(await dns.shown('x3aaaa'), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
