import 'dart:io';
import 'package:xprs_core/src/storage/store_db.dart';

/// Who an archive calls active in 24 h, and by what: for each author of the
/// day the type and bearer of the newest packet held of them, and how many
/// packets of each type they have in the day. Run on a COPY of an archive.
/// Prints no words anybody said.
void main(List<String> args) {
  final db = openStoreDb(args[0], autoCompact: false);
  final now = args.length > 1
      ? int.parse(args[1])
      : DateTime.now().millisecondsSinceEpoch;
  final since = now - 86400000;
  final rows = db.select(
      'SELECT fromc, pts FROM newest WHERE pts >= ? ORDER BY pts DESC',
      [since]);
  print('authors of the day: ${rows.length}');
  final byType = <String, int>{};
  final onlyType = <String, int>{};
  for (final r in rows) {
    final f = r['fromc'] as String;
    final p = db.select(
        'SELECT type, bearer, pts, ts, toc FROM packets WHERE fromc = ? AND pts >= ? '
        'ORDER BY pts DESC LIMIT 400',
        [f, since]);
    final types = <String, int>{};
    for (final x in p) {
      types[x['type'] as String] = (types[x['type'] as String] ?? 0) + 1;
    }
    final newest = p.isEmpty ? null : p.first;
    final age = (now - (r['pts'] as num).toInt()) ~/ 60000;
    final lag = newest == null
        ? 0
        : ((newest['ts'] as num).toInt() - (newest['pts'] as num).toInt()) ~/
            60000;
    print('$f age=${age}m newest=${newest?['type']} via=${newest?['bearer']} '
        'arrivedAfter=${lag}m $types');
    for (final t in types.keys) {
      byType[t] = (byType[t] ?? 0) + 1;
    }
    final key = (types.keys.toList()..sort()).join('+');
    onlyType[key] = (onlyType[key] ?? 0) + 1;
  }
  print('authors with each type: $byType');
  print('authors by the set of types they sent: $onlyType');
  db.dispose();
}
