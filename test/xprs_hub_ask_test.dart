// When a phone on battery opens an internet hub for its own packets
// (performance.md 8.56): never for a receipt, and for somebody near only when
// they did not confirm.
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/xprs/xprs_hub_ask.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final a = XprsHubAsk.instance;
  final was = CoreHost.requestHub;
  late List<String> hub, left;
  late int now, takes;
  late Set<String> here;

  setUp(() {
    a.debugReset();
    hub = [];
    left = [];
    here = {};
    takes = 1;
    now = 1798300000000;
    CoreHost.requestHub = (why, hold) async => hub.add(why);
    a
      ..near = ((c) => here.contains(c))
      ..nowMs = (() => now)
      ..leaveCopy = (w) async {
        left.add(w);
        return takes;
      };
  });
  tearDown(() {
    a.debugReset();
    CoreHost.requestHub = was;
  });

  Future<bool> own(String w, {bool open = false}) {
    final p = XprsPacket.parse(w)!;
    return a.own(p, w, p['d']!, open: open);
  }

  const receipt = 't:receipt f:X1MINE d:X1THEM ts:2026-12-26_10:00:00 r:abcdef s:ack';
  const words = 't:message f:X1MINE d:X1THEM ts:2026-12-26_10:00:00 m:hi';

  test('a receipt is left with an archive and opens no hub', () async {
    expect(await own(receipt), isTrue);
    expect(left, [receipt]);
    expect(hub, isEmpty);
  });

  test('no archive takes it: the lane keeps it, still no hub', () async {
    takes = 0;
    expect(await own(receipt), isFalse,
        reason: 'the caller goes on to the queue that survives a restart');
    expect(hub, isEmpty);
    expect(a.receiptsKept, 1);
  });

  test('a receipt rides a hub that is open anyway', () async {
    expect(await own(receipt, open: true), isFalse);
    expect(left, isEmpty);
    expect(hub, isEmpty);
  });

  test('an archive that falls back to the fan-out is not asked for ever',
      () async {
    var depth = 0;
    a.leaveCopy = (w) async {
      depth++;
      expect(await own(w), isFalse);
      return 0;
    };
    expect(await own(receipt), isFalse);
    expect(depth, 1);
  });

  test('words to somebody far open one at once', () async {
    expect(await own(words), isFalse);
    expect(hub, ['directed:X1THEM']);
  });

  test('words to somebody near open none once they confirm', () async {
    here.add('X1THEM');
    expect(await own(words), isFalse);
    now += 5000;
    a.confirmed('X1THEM');
    now += 60000;
    a.due();
    expect(hub, isEmpty);
    expect(a.confirmedNear, 1);
  });

  test('near, and no confirmation: the internet is tried, once', () async {
    here.add('X1THEM');
    await own(words);
    now += 20000;
    await own(words); // said again: the first deadline stands
    a.confirmed('X1ELSE');
    a.due();
    expect(hub, isEmpty);
    now += 10000;
    a.due();
    a.due();
    expect(hub, ['directed:X1THEM']);
  });

  test('with the clock of the machine, the deadline comes by itself',
      () async {
    here.add('X1THEM');
    await own(words);
    now += XprsHubAsk.nearbyWait.inMilliseconds;
    await own(words); // arms the timer again, now due
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(hub, ['directed:X1THEM']);
  });

  test('a group is nobody near', () async {
    here.add('X5R00M');
    await own('t:message f:X1MINE d:X5R00M ts:2026-12-26_10:00:00 m:hi');
    expect(hub, ['directed:X5R00M']);
  });
}
