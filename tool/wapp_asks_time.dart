// Time what the WAPPS ask of the archive (hal_xprs_history), the standing
// questions a phone's chat, social, alerts, check-in and devices pages put to
// it, against a real file (a copy: the archive is opened for writing):
//   dart tool/wapp_asks_time.dart <archive.zx> [rounds]
// Each ask is timed cold (first), then warm, then after a write lands from
// the writer thread (what a phone on a busy LAN sees on every packet burst).
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';

Future<void> main(List<String> a) async {
  final opening = Stopwatch()..start();
  final x = XprsArchive.instance
    ..offThreadWrites = true
    ..init(a.first);
  print('opened in ${opening.elapsedMilliseconds} ms');
  final built = Stopwatch()..start();
  while (!(x.typeIndexReady && x.callTypeIndexReady && x.heardByReady) &&
      built.elapsed.inSeconds < 300) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  print('indexes ready (${built.elapsedMilliseconds} ms)');
  final rounds = a.length > 1 ? int.parse(a[1]) : 2;
  final now = DateTime.now().millisecondsSinceEpoch;

  final asks = <(String, List<Map<String, Object?>> Function())>[
    for (final room in ['local', 'regional', 'global'])
      ('chat backfill $room (60 messages)',
          () => x.query(types: const ['message'], to: const [''], room: room, limit: 60)),
    ('chat backfill global, since a day',
        () => x.query(types: const ['message'], to: const [''], room: 'global',
            sinceMs: now - 86400000, limit: 60)),
    ('chat info, one id', () => x.query(id: 'deadbeefdeadbeef', limit: 1)),
    ('social mine (40 status)', () => x.query(types: const ['status'], limit: 40)),
    ('social from one author (200 status)',
        () => x.query(types: const ['status'], from: 'X1WATT', limit: 200)),
    ('checkin events (300)', () => x.query(types: const ['event'], limit: 300)),
    ('alerts backfill (80 warning+info)',
        () => x.query(types: const ['warning', 'info'], limit: 80)),
    ('stations identity+service (100, undirected)',
        () => x.query(types: const ['identity', 'service'], to: const [''], limit: 100)),
    ('devices X4 kind', () => x.query(fromKind: XprsKind.device, limit: 50)),
  ];

  for (var r = 0; r < rounds; r++) {
    print('-- round ${r + 1}');
    for (final (name, ask) in asks) {
      final sw = Stopwatch()..start();
      final n = ask().length;
      print('${sw.elapsedMilliseconds.toString().padLeft(6)} ms  $name ($n rows)');
    }
  }
  // A burst lands from the writer thread, then the next read on this
  // isolate: what every LAN burst costs a phone's main isolate.
  final wires = [
    for (final r in x.query(types: const ['observation'], limit: 200))
      '${r['wire']}'
  ];
  for (var b = 0; b < 6; b++) {
    var n = 0;
    for (final w in wires.skip(b * 32).take(32)) {
      final p = XprsPacket.parse(w);
      if (p == null) continue;
      x.admit(p, bearer: 'lan', nowMs: DateTime.now().millisecondsSinceEpoch);
      n++;
    }
    final f = Stopwatch()..start();
    await x.flushInSlices();
    final fl = f.elapsedMilliseconds;
    final sw = Stopwatch()..start();
    x.query(types: const ['identity'], sinceMs: 1, limit: 20);
    final first = sw.elapsedMilliseconds;
    sw.reset();
    x.query(types: const ['identity'], sinceMs: 1, limit: 20);
    print('burst $b: $n rows handed in $fl ms; next read $first ms, '
        'the one after ${sw.elapsedMilliseconds} ms');
  }
  x.close();
}
