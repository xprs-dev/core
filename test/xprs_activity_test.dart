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
    XprsActivity.personOf = (_) => null;
    XprsActivity.onlineCalls = () => const [];
    XprsActivity.archiveSince = (_) => const [];
  });

  ({String call, int tsMs, String net}) said(String call, int ago, {String net = ''}) =>
      (call: call, tsMs: t - ago, net: net);

  test('online now and the last 24 h are one population, counted once', () {
    XprsActivity.onlineCalls = () => [
          (call: 'X1AAAA-2', heard: false),
          (call: 'X3BBBB', heard: true),
        ];
    XprsActivity.archiveSince = (since) {
      expect(since, t - 24 * h, reason: 'only the last day is asked for');
      return [
        said('X1AAAA', 2 * h), // online too: counted once
        said('X1CCCC', 5 * h),
        said('X5GROUP', h), // a group is nobody
        said('X4DDDD', -10 * h), // dated tomorrow: now, not later
        said('X1MINE-1', h), // the person using it: not counted
        said('X3MYDEV', h), // nor this device
        said('NOT A CALL', h), // garbage: nobody
        said('CT1ABC', 3 * h), // a licensed station counts
      ];
    };
    final a = XprsActivity.compute(t);
    expect(a.online, {'X1AAAA', 'X3BBBB'});
    expect(a.onlineCount, 2);
    expect([for (final r in a.day) r.call]..sort(),
        ['CT1ABC', 'X1AAAA', 'X1CCCC', 'X3BBBB', 'X4DDDD']);
    expect(a.dayCount, 5);
    expect(a.reachCount, 5);
    expect(a.day.firstWhere((r) => r.call == 'X4DDDD').tsMs, t);
    expect(a.day.firstWhere((r) => r.call == 'X1AAAA').tsMs, t,
        reason: 'online now is heard now');
    expect(a.day.last.call, 'X1CCCC', reason: 'newest first');
  });

  test('an announce alone is nobody active', () {
    // A phone listed 463 stations of which 280 were addresses still
    // announced and silent for days (2026-12-31).
    XprsActivity.onlineCalls = () => [
          (call: 'X1GHOST', heard: false), // announced, said nothing today
          (call: 'X1TODAY', heard: false), // announced, and active today
          (call: 'X1HEARD', heard: true), // a packet of its own, heard now
        ];
    XprsActivity.archiveSince = (_) => [said('X1TODAY', 6 * h)];
    final a = XprsActivity.compute(t);
    expect([for (final r in a.day) r.call]..sort(), ['X1HEARD', 'X1TODAY']);
    expect(a.online, {'X1HEARD', 'X1TODAY'});
  });

  test('each is on a network and of a kind; a torrent is nobody', () {
    XprsActivity.archiveSince = (_) => [
          said('X1AAAA', h),
          said('X1BBBB', 2 * h),
          said('X3CCCC', h),
          said('X2BOTT', h),
          said('X4DDDD', h),
          said('X6TORR', h), // a torrent: an address, not somebody
          said('CT1ABC', h), // an issued callsign, on XPRS itself
          said('CT2XYZ', h, net: 'aprs'), // brought in from APRS
          said('MT0C39F654', h),
          said('MT0C39F655', 2 * h),
          said('MCAABBCCDD', h),
          said('TG123456789', h),
          said('SOMEBODY@EXAMPLE.ORG', h),
        ];
    final a = XprsActivity.compute(t);
    expect(a.day.map((r) => r.call), isNot(contains('X6TORR')));
    expect(a.byNet, {
      'xprs': 6,
      'meshtastic': 2,
      'aprs': 1,
      'meshcore': 1,
      'telegram': 1,
      'email': 1,
    });
    expect(a.byKind, {'user': 2, 'station': 2, 'bot': 1, 'device': 1});
    expect(a.dayCount, 12);
    expect(a.reachCount, 10,
        reason: 'XPRS and the networks on the air; Telegram and e-mail are '
            'listed, and not added');
    final nets = {
      for (final n in a.totals()['nets'] as List) (n as Map)['id']: n,
    };
    expect(nets['meshtastic']!['name'], 'Meshtastic');
    expect(nets['meshtastic']!['reach'], true);
    expect(nets['telegram']!['reach'], false);
    expect(a.day.firstWhere((r) => r.call == 'CT2XYZ').net, 'aprs');
    expect(a.day.firstWhere((r) => r.call == 'CT1ABC').kind, 'station');
  });

  test('somebody on another network is heard now while their words are new', () {
    XprsActivity.archiveSince = (_) => [
          said('MT0C39F654', 2 * 60 * 1000),
          said('MT0C39F655', 3 * h),
          said('TG123456789', 60 * 1000),
        ];
    final a = XprsActivity.compute(t);
    expect(a.online, {'MT0C39F654'},
        reason: 'heard now, of those in reach');
  });

  test('a node whose person is active on XPRS is that person, once', () {
    XprsActivity.personOf =
        (c) => c == 'MT0C39F654' ? 'X1AAAA' : (c == 'MT0C39F655' ? 'X1AWAY' : null);
    XprsActivity.archiveSince = (_) => [
          said('X1AAAA', h),
          said('MT0C39F654', 2 * h), // the node of X1AAAA
          said('MT0C39F655', 2 * h), // the node of somebody not active here
        ];
    final a = XprsActivity.compute(t);
    expect([for (final r in a.day) r.call]..sort(), ['MT0C39F655', 'X1AAAA']);
  });

  test('one answer stands for a minute', () {
    var asked = 0;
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
    XprsActivity.onlineCalls = () => [(call: 'X1AAAA', heard: true)];
    XprsActivity.archiveReady = () => open;
    XprsActivity.archiveSince = (_) => open ? [said('X1CCCC', h)] : const [];
    expect(XprsActivity.now().dayCount, 1, reason: 'only who is heard now');
    open = true;
    expect(XprsActivity.now().dayCount, 2,
        reason: 'the day as soon as the archive opens, not a minute later');
  });

  test('the number of a pager is an address, not somebody heard', () {
    XprsActivity.archiveSince = (_) => [said('X1TODAY', 6 * h), said('PG1234567', h, net: 'pager')];
    expect(XprsActivity.compute(t).day.map((r) => r.call), ['X1TODAY']);
  });
}
