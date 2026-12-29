import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_directory.dart';
import 'package:xprs_core/src/services/xprs/xprs_hosting.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  var now = DateTime.utc(2026, 12, 29, 12).millisecondsSinceEpoch;
  const day = 86400000;

  /// A device that follows, and the archives it tells.
  ({XprsHosting h, Map<String, List<String>> left, Map<String, String> files}) device(Set<String> follows) {
    final left = <String, List<String>>{}, files = <String, String>{};
    final h = XprsHosting(nowMs: () => now)
      ..followed = (() => follows)
      ..gives = (() => true)
      ..lastHeard = ((_) => now - 5000)
      ..archivesOf = ((c) => switch (c) { 'X1ANA' => ['X3ONE', 'X3TWO'], 'X1BEN' => ['X3TWO', 'X3SIX'], _ => const [] })
      ..file = (b, sha) {
        files[sha] = utf8.decode(b);
        return XprsDirectory.keysRefOf(sha)!.replaceAll('.xkey', '.xdir');
      }
      ..sign = ((f) => 't:service f:X3DEV ts:2026-12-29_12:00:0${left.length % 10} serve:${f['serve']} file:${f['file']} sig:${'K' * 60}')
      ..leave = (a, w) async {
        (left[a] ??= []).add(w);
        return true;
      };
    return (h: h, left: left, files: files);
  }

  XprsHosting archive(Map<String, String> files, Set<String> mine) => XprsHosting(nowMs: () => now)
    ..answersFor = mine.contains
    ..verified = ((_) => true)
    ..fetch = (host, sha) async => files[sha];

  test('followed: served by name, and told to the archives of each', () async {
    final d = device({'X1ANA', 'X1BEN', 'X4LAMP'});
    expect(d.h.hosts('X1ANA'), isTrue);
    expect(d.h.hosts('X1ZOE'), isFalse);
    await d.h.announce();
    expect(d.left.keys, unorderedEquals(['X3ONE', 'X3TWO', 'X3SIX']));
    await d.h.announce();
    expect(d.left['X3ONE'], hasLength(1), reason: 'nothing changed, said today');
    final p = XprsPacket.parse(d.left['X3ONE']!.single)!;
    expect(XprsHosting.isHosting(p), isTrue);

    final one = archive(d.files, {'X1ANA'});
    one.heard(p);
    await pumpEventQueue();
    expect(one.hostsOf('X1ANA'), ['X3DEV']);
    expect(one.hostsOf('X1BEN'), isEmpty, reason: 'not one it answers for');
  });

  test('an archive for everybody says it over a link, and its card stays its card', () async {
    final d = device({'X1ANA', 'X1BEN'});
    final one = archive(const {}, {'X1ANA'}), two = archive(const {}, {'X1ANA', 'X1BEN'});
    var six = false;
    d.h
      ..isArchive = (() => true)
      ..tell = (a, calls) async {
        if (a == 'X3ONE') one.toldBy('X3DEV', calls);
        if (a == 'X3TWO') two.toldBy('X3DEV', calls);
        return a != 'X3SIX' || six;
      };
    await d.h.announce();
    expect(d.left, isEmpty, reason: 'no t:service beside its own');
    expect(one.hostsOf('X1ANA'), ['X3DEV']);
    expect(one.hostsOf('X1BEN'), isEmpty);
    expect(two.hostsOf('X1BEN'), ['X3DEV']);
    // One was not reached: said again in half an hour, not tomorrow.
    final was = d.h.told;
    six = true;
    d.h.sweep();
    await pumpEventQueue();
    expect(d.h.told, was);
    now += const Duration(minutes: 31).inMilliseconds;
    d.h.sweep();
    await pumpEventQueue();
    expect(d.h.told, was + 3);
    expect(one.toldBy('X1ANA', ['X1ANA']), 0, reason: 'a device says it, not a person');
  });

  test('followed privately: served to nobody, listed nowhere', () async {
    final d = device({'X1ANA', 'X1BEN'});
    var saved = <String>{};
    d.h.savePrivate = (l) => saved = {...l};
    d.h.setPrivate('x1ana', true);
    d.h.debugReset();
    expect(saved, {'X1ANA'});
    expect(d.h.hosts('X1ANA'), isFalse);
    expect(d.h.hides('X1ANA'), isTrue);
    await d.h.announce();
    expect(d.files.values.single, isNot(contains('X1ANA')));
    expect(d.left.keys, isNot(contains('X3ONE')));
    d.h.setPrivate('X1ANA', false);
    d.h.debugReset();
    expect(d.h.hosts('X1ANA'), isTrue);
  });

  test('unfollowed: the archives hear it, also when nothing is left', () async {
    final follows = {'X1ANA'};
    final d = device(follows);
    await d.h.announce();
    final one = archive(d.files, {'X1ANA'})..heard(XprsPacket.parse(d.left['X3ONE']!.single)!);
    await pumpEventQueue();
    expect(one.hostsOf('X1ANA'), ['X3DEV']);
    follows.clear();
    now += 60000;
    await d.h.announce();
    expect(d.left['X3ONE'], hasLength(2));
    one.heard(XprsPacket.parse(d.left['X3ONE']!.last.replaceFirst('12:00:0', '12:01:0'))!);
    await pumpEventQueue();
    expect(one.hostsOf('X1ANA'), isEmpty);
  });

  test('not said again for a week, it is off the list', () {
    final a = archive(const {}, {'X1ANA'})
      ..listing('X3DEV', [const XprsDirectoryEntry('X1ANA', 1)], now)
      ..listing('X3OLD', [const XprsDirectoryEntry('X1ANA', 1)], now - 6 * day);
    expect(a.hostsOf('X1ANA'), ['X3DEV', 'X3OLD'], reason: 'the one heard last first');
    final kept = archive(const {}, {'X1ANA'})..import(a.export());
    now += 2 * day;
    expect(kept.hostsOf('X1ANA'), ['X3DEV']);
    kept.import('nonsense');
  });

  test('nobody told us their archives: asked for once', () async {
    final d = device({'X1ZOE'}), asked = <String>[];
    d.h.askArchives = asked.add;
    await d.h.announce();
    await d.h.announce();
    expect(asked, ['X1ZOE']);
    expect(d.left, isEmpty);
    d.h.debugReset();
  });

  test('mobile data: nothing is given and nothing said', () async {
    final d = device({'X1ANA'});
    d.h.gives = () => false;
    expect(d.h.hosts('X1ANA'), isFalse);
    await d.h.announce();
    expect(d.left, isEmpty);
  });

  test('a directory that is not signed by the device, or not the one named, is nothing', () async {
    final d = device({'X1ANA'});
    await d.h.announce();
    final p = XprsPacket.parse(d.left['X3ONE']!.single)!;
    final forged = archive(d.files, {'X1ANA'})..verified = ((_) => false);
    forged.heard(p);
    final other = archive({for (final k in d.files.keys) k: 'XDIR1\nX1ANA 2026-12-29_12:00:00\n'}, {'X1ANA'})..heard(p);
    var known = false;
    final later = archive(d.files, {'X1ANA'})..verified = ((_) => known ? true : null);
    later.heard(p);
    await pumpEventQueue();
    expect(forged.hostsOf('X1ANA'), isEmpty);
    expect(other.hostsOf('X1ANA'), isEmpty);
    expect(later.hostsOf('X1ANA'), isEmpty);
    known = true;
    later.keyLearned('X3DEV');
    await pumpEventQueue();
    expect(later.hostsOf('X1ANA'), ['X3DEV']);
  });

  test('an archive for everybody is not taken for a host', () {
    expect(XprsHosting.isHosting(XprsPacket.parse(
        't:service f:X3ARC1 serve:archive,files file:qA7dTf2mWx9bK4pZcV0yLuJ3gRhN8sE5iDoQ6vXaB1M.xdir ts:2026-12-29_12:00:00')!), isFalse);
  });
}
