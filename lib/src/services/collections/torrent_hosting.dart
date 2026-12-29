/*
 * Following a torrent is hosting it (XPRS.md 12.9.2; plan-three-archives.md 9):
 * which of its files a device takes, when it has not room for all of them.
 *
 * The ones the fewest others have. So many small followers, who know nothing
 * of each other but what each says it has, hold a large torrent several times
 * over between them. Among files that are equally rare each device goes by an
 * order of its own, or all would begin with the same one.
 */
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

/// What a holder of a torrent says it has: all of it, or the files whose hash
/// begins with one of [prefixes].
typedef TorrentHeld = ({bool whole, Set<String> prefixes});

/// Characters of a file's hash that name it in such an answer.
const int kHeldPrefix = 10;

String heldPrefix(String shaHex) => shaHex.toLowerCase().substring(0, kHeldPrefix);

/// The files of a torrent this device takes for others: rarest first, up to
/// [room] bytes, none of [have]. [seed]: this device's name. Pure.
List<int> torrentHostPick(List<({String sha, int size})> files,
    {required List<TorrentHeld> holders,
    required int room,
    required String seed,
    Set<String> have = const {}}) {
  final count = <String, int>{};
  var whole = 0;
  for (final h in holders) {
    if (h.whole) {
      whole++;
      continue;
    }
    for (final p in h.prefixes) {
      count[p] = (count[p] ?? 0) + 1;
    }
  }
  final order = <(int, String, int)>[
    for (var i = 0; i < files.length; i++)
      if (!have.contains(files[i].sha.toLowerCase()))
        (
          whole + (count[heldPrefix(files[i].sha)] ?? 0),
          sha256.convert(utf8.encode('$seed ${files[i].sha}')).toString(),
          i,
        )
  ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  final out = <int>[];
  var left = room;
  for (final o in order) {
    final n = files[o.$3].size;
    // One that is too large is passed over: smaller ones may still fit.
    if (n > left) continue;
    left -= n;
    out.add(o.$3);
  }
  return out;
}

/// The room one torrent gets of [total] shared by [torrents] of them, [used]
/// by the others now.
int torrentHostRoom({required int total, required int torrents, required int used}) {
  final free = total - used;
  if (free <= 0) return 0;
  final share = total ~/ (torrents < 1 ? 1 : torrents);
  return share < free ? share : free;
}
