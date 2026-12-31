// What a login looks for, on a (copied) archive, asked as the main thread did
// and, with "later", on the reading thread; and the longest pause meanwhile:
//   dart run tool/login_time.dart <copy of xprs_archive.zx> <callsign> later
import 'dart:async';
import 'dart:io';

import 'package:xprs_core/src/services/xprs/xprs_archive.dart';

Future<void> main(List<String> a) async {
  final x = XprsArchive.instance..offThreadWrites = true;
  x.init(a[0]);
  var longest = 0;
  final beat = Stopwatch()..start();
  Timer.periodic(const Duration(milliseconds: 2), (_) {
    if (beat.elapsedMilliseconds > longest) longest = beat.elapsedMilliseconds;
    beat.reset();
  });
  await Future<void>.delayed(const Duration(milliseconds: 500));
  final later = a.contains('later');
  FutureOr<List<Map<String, dynamic>>> ask(
          {required List<String> types, List<String>? to, String? from, bool fromEmail = false, required int limit}) =>
      later
          ? x.queryLater(types: types, to: to, from: from, fromEmail: fromEmail, limit: limit)
          : x.query(types: types, to: to, from: from, fromEmail: fromEmail, limit: limit);
  const talk = ['message', 'reaction'];
  for (final (what, run) in [
    ('to them', () => ask(types: talk, to: [a[1]], limit: 60)),
    ('e-mail to them', () => ask(types: const ['message'], to: [a[1]], fromEmail: true, limit: 60)),
    ('from them', () => ask(types: talk, from: a[1], limit: 60)),
  ]) {
    longest = 0;
    beat.reset();
    final sw = Stopwatch()..start();
    final r = await run();
    final ms = sw.elapsedMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    stdout.writeln('$ms ms  others waited $longest ms  rows ${r.length}  '
        'same rows ${([for (final q in r) '${q['id']}']..sort()).join().hashCode} same times ${[for (final q in r) q['ts']].join().hashCode}  $what');
  }
  exit(0);
}
