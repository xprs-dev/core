import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_activity.dart';

void main() {
  const t = 1796580000000;
  const h = 3600 * 1000;

  setUp(() {
    XprsActivity.reset();
    XprsActivity.nowMs = () => t;
    XprsActivity.me = () => ['X3MYDEV', 'X1MINE'];
    XprsActivity.archiveReady = () => true;
  });

  test('online now and the last 24 h are one population, counted once', () {
    XprsActivity.onlineCalls = () => ['X1AAAA-2', 'X3BBBB'];
    XprsActivity.archiveSince = (since) {
      expect(since, t - 24 * h, reason: 'only the last day is asked for');
      return [
        (call: 'X1AAAA', tsMs: t - 2 * h), // online too: counted once
        (call: 'X1CCCC', tsMs: t - 5 * h),
        (call: 'X5GROUP', tsMs: t - h), // a group is nobody
        (call: 'MT0C39F654', tsMs: t - h), // another network's node
        (call: 'X4DDDD', tsMs: t + 10 * h), // dated tomorrow: now, not later
        (call: 'X1MINE-1', tsMs: t - h), // the person using it: not counted
        (call: 'X3MYDEV', tsMs: t - h), // nor this device
        (call: 'NOT A CALL', tsMs: t - h), // garbage: nobody
        (call: 'CT1ABC', tsMs: t - 3 * h), // a licensed station counts
      ];
    };
    final a = XprsActivity.compute(t);
    expect(a.online, {'X1AAAA', 'X3BBBB'});
    expect(a.onlineCount, 2);
    expect([for (final r in a.day) r.call]..sort(),
        ['CT1ABC', 'X1AAAA', 'X1CCCC', 'X3BBBB', 'X4DDDD']);
    expect(a.dayCount, 5);
    expect(a.day.firstWhere((r) => r.call == 'X4DDDD').tsMs, t);
    expect(a.day.firstWhere((r) => r.call == 'X1AAAA').tsMs, t,
        reason: 'online now is heard now');
    expect(a.day.last.call, 'X1CCCC', reason: 'newest first');
  });

  test('one answer stands for a minute', () {
    var asked = 0;
    XprsActivity.onlineCalls = () => const [];
    XprsActivity.archiveSince = (_) {
      asked++;
      return const [];
    };
    var now = t;
    XprsActivity.nowMs = () => now;
    XprsActivity.now();
    now += 30 * 1000;
    XprsActivity.now();
    expect(asked, 1);
    now += 31 * 1000;
    XprsActivity.now();
    expect(asked, 2);
  });

  test('an answer from before the archive opened is not kept', () {
    var open = false;
    XprsActivity.onlineCalls = () => ['X1AAAA'];
    XprsActivity.archiveReady = () => open;
    XprsActivity.archiveSince =
        (_) => open ? [(call: 'X1CCCC', tsMs: t - h)] : const [];
    expect(XprsActivity.now().dayCount, 1, reason: 'only who is online');
    open = true;
    expect(XprsActivity.now().dayCount, 2,
        reason: 'the day as soon as the archive opens, not a minute later');
  });
}
