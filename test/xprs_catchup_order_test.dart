// The order a catch-up sweep asks in, for its one ask slot (2026-12-20,
// bench: an archive with seventy announced archives ahead of its partner,
// most of them far-away phones that never answer, asked the partner only
// every eighty minutes, because each silent ask held the slot for its
// whole grace).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_catchup.dart';

void main() {
  List<String> order(List<String> s,
          {Set<String> mine = const {},
          Set<String> silent = const {},
          Set<String> near = const {}}) =>
      xprsCatchupOrder(s, (c) => c, mine: mine, silent: silent, near: near);

  test('named archives and partners go first, wherever they were', () {
    expect(
        order(['X3NEAR', 'X3FAR1', 'X3FAR2', 'X3PART'], mine: {'X3PART'}),
        ['X3PART', 'X3NEAR', 'X3FAR1', 'X3FAR2']);
  });

  test('the ones that never answered go last, the rest keep their order', () {
    expect(
        order(['X3MUTE', 'X3NEAR', 'X3GONE', 'X3FAR'],
            silent: {'X3MUTE', 'X3GONE'}),
        ['X3NEAR', 'X3FAR', 'X3MUTE', 'X3GONE']);
  });

  test('a partner that went silent is still asked first', () {
    // Its silence may be the path; it holds mail of people both hold for,
    // and asking it costs one grace a sweep, not seventy.
    expect(
        order(['X3A', 'X3B', 'X3PART'], mine: {'X3PART'}, silent: {'X3PART'}),
        ['X3PART', 'X3A', 'X3B']);
  });

  test('seventy silent stations in front: the partner is first', () {
    final crowd = [for (var i = 0; i < 70; i++) 'X3P$i'];
    final got = order([...crowd, 'X3N5K5'],
        mine: {'X3N5K5'}, silent: crowd.toSet());
    expect(got.first, 'X3N5K5');
    expect(got.length, 71);
  });

  test('a neighbour in earshot that answers goes before the partner', () {
    // It answers in a second, and a room somebody is looking at waits on
    // it; a partner across the internet may hold the slot a whole grace.
    expect(
        order(['X3NEAR', 'X3FAR', 'X3PART'],
            near: {'X3NEAR'}, mine: {'X3PART'}),
        ['X3NEAR', 'X3PART', 'X3FAR']);
  });

  test('a neighbour that stopped answering loses its place', () {
    expect(
        order(['X3NEAR', 'X3FAR', 'X3PART'],
            near: {'X3NEAR'}, mine: {'X3PART'}, silent: {'X3NEAR'}),
        ['X3PART', 'X3FAR', 'X3NEAR']);
  });

  test('nothing named, nothing silent: the order is unchanged', () {
    expect(order(['X3C', 'X3A', 'X3B']), ['X3C', 'X3A', 'X3B']);
  });
}
