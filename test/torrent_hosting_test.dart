import 'package:crypto/crypto.dart' show sha256;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_hosting.dart';

void main() {
  String sha(int i) => sha256.convert([i & 255, i >> 8]).toString();
  List<({String sha, int size})> files(int n, [int size = 100]) =>
      [for (var i = 0; i < n; i++) (sha: sha(i), size: size)];
  TorrentHeld holds(Iterable<int> l) => (whole: false, prefixes: {for (final i in l) heldPrefix(sha(i))});

  test('twenty followers with room for a tenth each hold a torrent whole', () {
    final all = files(200);
    final held = <TorrentHeld>[(whole: true, prefixes: const {})];
    final had = <Set<int>>[];
    for (var d = 0; d < 20; d++) {
      final p = torrentHostPick(all, holders: held, room: 20 * 100, seed: 'X3D$d');
      expect(p, hasLength(20));
      had.add(p.toSet());
      held.add(holds(p));
    }
    // The one that made it is gone.
    final count = [for (var i = 0; i < 200; i++) had.where((h) => h.contains(i)).length];
    expect(count.every((n) => n == 2), isTrue, reason: 'every file twice: $count');
  });

  test('alone, each begins with another file', () {
    final all = files(50);
    final a = torrentHostPick(all, holders: const [], room: 500, seed: 'X3A');
    final b = torrentHostPick(all, holders: const [], room: 500, seed: 'X3B');
    expect(a, isNot(b));
    expect(a, torrentHostPick(all, holders: const [], room: 500, seed: 'X3A'));
  });

  test('never more than its room, and a smaller file where a large one does not fit', () {
    final l = [(sha: sha(1), size: 900), (sha: sha(2), size: 50), (sha: sha(3), size: 60)];
    final p = torrentHostPick(l, holders: const [], room: 120, seed: 'X3A');
    expect(p.toSet(), {1, 2});
    expect(torrentHostPick(l, holders: const [], room: 0, seed: 'X3A'), isEmpty);
    expect(torrentHostPick(l, holders: const [], room: 5000, seed: 'X3A', have: {sha(1), sha(2)}), [2]);
  });

  test('a rare file before one many have', () {
    final p = torrentHostPick(files(10),
        holders: [holds([0, 1, 2, 3, 4, 5, 6, 7, 8]), holds([0, 1, 2, 3])], room: 100, seed: 'X3A');
    expect(p, [9]);
  });

  test('the room is shared between the torrents followed', () {
    expect(torrentHostRoom(total: 1000, torrents: 1, used: 0), 1000);
    expect(torrentHostRoom(total: 1000, torrents: 4, used: 0), 250);
    expect(torrentHostRoom(total: 1000, torrents: 4, used: 900), 100);
    expect(torrentHostRoom(total: 1000, torrents: 2, used: 1200), 0);
  });
}
