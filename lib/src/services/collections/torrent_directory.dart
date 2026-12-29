/*
 * TorrentDirectory -- which archives answer for which torrents (XPRS.md 10.11,
 * 12.9.2; app/docs/plan-three-archives.md 5 and 7).
 *
 * A torrent (`X6`) names its device and three archives with its own signed
 * declaration (`t:mailbox`, 9.12). Every large archive holds those
 * declarations, as it holds the ones of people, and so can say whom to ask
 * about the files of any torrent. It holds no list of files for that.
 *
 *   names   the torrents known here by their name, without asking anybody
 *   cover   the fewest archives that together answer for all of them, so a
 *           search asks each once; [not] leaves out the ones that were not
 *           reached, and the others of the same torrents take their place
 */
library;

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archive_key.dart';
import '../xprs/xprs_packet.dart';
import 'torrent_words.dart';

/// One archive to ask, and for how many torrents nobody before it in the list
/// answers.
typedef TorrentKeeper = ({String call, int n});

/// The fewest of the archives in [where] (torrent -> its device, then its
/// archives) that together answer for every torrent: the one that answers for
/// the most first, then for the most of the rest. The device that holds a
/// torrent is asked only where no archive of it is left, because it is
/// somebody's phone. [rank]: among equals the higher first. Pure.
List<TorrentKeeper> torrentCover(Map<String, List<String>> where,
    {Set<String> not = const {}, int Function(String call)? rank, int max = 24}) {
  final by = <String, Set<String>>{};
  final open = <String>{};
  for (final e in where.entries) {
    final l = e.value;
    final archives = [for (final a in l.skip(1)) if (!not.contains(a)) a];
    final from = archives.isNotEmpty
        ? archives
        : [for (final a in l.take(1)) if (!not.contains(a)) a];
    if (from.isEmpty) continue;
    open.add(e.key);
    for (final a in from) {
      (by[a] ??= {}).add(e.key);
    }
  }
  final out = <TorrentKeeper>[];
  final left = {for (final e in by.entries) e.key: {...e.value}};
  while (open.isNotEmpty && out.length < max) {
    String? best;
    var n = 0, r = 0;
    for (final e in left.entries) {
      final m = e.value.length;
      if (m == 0 || m < n) continue;
      final k = rank?.call(e.key) ?? 0;
      if (best == null || m > n || k > r || (k == r && e.key.compareTo(best) < 0)) {
        best = e.key;
        n = m;
        r = k;
      }
    }
    if (best == null) break;
    out.add((call: best, n: n));
    final done = left.remove(best)!;
    open.removeAll(done);
    for (final s in left.values) {
      s.removeAll(done);
    }
  }
  return out;
}

class TorrentDirectory {
  TorrentDirectory({this.rows, this.identities, int Function()? nowMs})
      : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static TorrentDirectory instance = TorrentDirectory();

  /// The newest declaration of each torrent, and the newest identity of each
  /// (tests replace them).
  Iterable<XprsPacket> Function()? rows, identities;
  int Function() nowMs;

  /// Read again at most this often: a question comes with every search.
  static const Duration keptFor = Duration(minutes: 2);

  /// Torrents looked at, at most.
  static const int most = 20000;

  Map<String, List<String>>? _where;
  Map<String, ({String key, String name})>? _names;
  int _whereAt = 0, _namesAt = 0;

  /// Each torrent and whom it names: its device first, then its archives.
  Map<String, List<String>> where() {
    final now = nowMs();
    final had = _where;
    if (had != null && now - _whereAt < keptFor.inMilliseconds) return had;
    final out = <String, List<String>>{};
    for (final p in rows?.call() ?? XprsArchive.instance.torrentDeclarations(limit: most)) {
      final x6 = (p['f'] ?? '').trim().toUpperCase();
      if (!x6.startsWith('X6') || out.containsKey(x6)) continue;
      final l = [
        for (final a in xprsArchivesOf(p))
          if (NostrCrypto.bareCallsign(a).toUpperCase() case final b when b.isNotEmpty) b
      ];
      if (l.isNotEmpty) out[x6] = l;
    }
    _whereAt = now;
    return _where = out;
  }

  /// Every torrent known here by name, with its whole key.
  Map<String, ({String key, String name})> _known() {
    final now = nowMs();
    final had = _names;
    if (had != null && now - _namesAt < 5 * keptFor.inMilliseconds) return had;
    final out = <String, ({String key, String name})>{};
    for (final p in identities?.call() ?? XprsArchive.instance.torrentIdentities(limit: most)) {
      final x6 = (p['f'] ?? '').trim().toUpperCase();
      if (!x6.startsWith('X6') || out.containsKey(x6) || p.has('idtype')) continue;
      final nick = (p['nick'] ?? '').replaceAll('_', ' ').trim();
      try {
        // Made private since: its newest identity names nothing, and an older
        // one must not speak for it.
        out[x6] = (
          key: nick.isEmpty ? '' : NostrCrypto.decodeNpub(p['k'] ?? '').toLowerCase(),
          name: nick,
        );
      } catch (_) {}
    }
    _namesAt = now;
    return _names = out;
  }

  /// The torrents whose name has every word of [query]: this needs nobody
  /// else, so it works with no archive in reach.
  List<({String key, String name})> named(String query, {int n = 50}) {
    final q = torrentWords(query);
    if (q.isEmpty) return const [];
    final out = <({String key, String name})>[];
    for (final t in _known().values) {
      if (t.key.isEmpty) continue;
      final w = torrentWords(t.name);
      if (!q.every((x) => w.any((y) => y.startsWith(x)))) continue;
      out.add(t);
      if (out.length >= n) break;
    }
    return out;
  }

  /// What `GET /api/xprs/torrents?archives=1&not=` answers.
  Map<String, Object?> reply({Set<String> not = const {}, int Function(String call)? rank}) {
    final w = where();
    return {
      'ok': true,
      'torrents': w.length,
      'archives': [
        for (final k in torrentCover(w, not: not, rank: rank)) {'call': k.call, 'n': k.n}
      ],
    };
  }

  void forget() => _where = _names = null;
}
