import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/station/station_host.dart';
import 'package:xprs_core/src/services/xprs/xprs_canonical.dart';

/// The network as seen by one station: when each announcement it holds was
/// made, and what the other archives answer.
class _Net {
  _Net(this.me);
  final String me;
  int now = DateTime.utc(2026, 12, 29, 12).millisecondsSinceEpoch;
  static const hour = 3600 * 1000;

  final announced = <String, int>{};
  final declared = <String, List<String>>{
    'X3N5K5': ['X3NEW', 'X3OLD', 'X3MID'],
  };
  final firstHeard = <String, int>{'X3NEW': 300, 'X3OLD': 100, 'X3MID': 200};

  /// What each archive answers when asked for hub1: its time, 0, or null.
  final answers = <String, int?>{};
  final asked = <String>[];

  late final c = XprsCanonical(
    self: () => me,
    nowMs: () => now,
    announcedMs: (x) => announced[x],
    holdersOf: (x) => declared[x] ?? const [],
    firstHeardMs: (x) => firstHeard[x],
    askAnnounced: (a, _) async {
      asked.add(a);
      return answers[a];
    },
  );

  void hears(Iterable<String> calls) {
    for (final x in calls) {
      announced[x] = now;
    }
  }
}

void main() {
  test('hub1 heard: it alone is asked, and nobody else is bothered', () async {
    final n = _Net('X3ME')..hears(['X3N5K5', 'X3OLD', 'X3MID', 'X3NEW']);
    await n.c.reconsider();
    expect(n.c.archives, ['X3N5K5']);
    expect(n.c.standIn, isNull);
    expect(n.asked, isEmpty);
  });

  test('the order is the age hub1 states, the same for everybody', () {
    final n = _Net('X3ME');
    expect(n.c.chain(), ['X3OLD', 'X3MID', 'X3NEW']);
    n.firstHeard.clear();
    expect(n.c.chain(), ['X3MID', 'X3NEW', 'X3OLD'], reason: 'no dates: by callsign');
  });

  test('gone for three hours, and the others say so too: the oldest stands in', () async {
    final n = _Net('X3ME')..hears(['X3N5K5']);
    n.now += 3 * _Net.hour + 1;
    n.hears(['X3OLD', 'X3MID', 'X3NEW']);
    n.answers.addAll({'X3OLD': 0, 'X3MID': 0, 'X3NEW': null});
    await n.c.reconsider();
    expect(n.c.standIn, 'X3OLD');
    expect(n.c.archives, ['X3OLD', 'X3N5K5']);
  });

  test('an archive that answers is there, whatever its last announcement says', () async {
    final n = _Net('X3ME'); // nobody was heard announcing
    n.answers.addAll({'X3OLD': null, 'X3MID': 0, 'X3NEW': 0});
    await n.c.reconsider();
    expect(n.c.standIn, 'X3MID', reason: 'the oldest of the two that answered');
  });

  test('a station that does not know the three asks for them, also while hub1 is there', () async {
    final asked = <String>[];
    final n = _Net('X3ME')..hears(['X3N5K5']);
    n.declared.remove('X3N5K5');
    n.c.askNamed = (c, _) async {
      if (c == 'X3N5K5') asked.add(c);
      if (c == 'X3OLD') n.declared[c] = ['X3FAR'];
    };
    await n.c.reconsider();
    await n.c.reconsider();
    expect(asked, ['X3N5K5'], reason: 'once, not at every sweep');
    n.now += XprsCanonical.askEvery.inMilliseconds;
    await n.c.reconsider();
    expect(asked, hasLength(2));
    n.declared['X3N5K5'] = ['X3OLD'];
    n.now += XprsCanonical.askEvery.inMilliseconds;
    await n.c.reconsider();
    expect(asked, hasLength(2), reason: 'it knows them now');
    n.now += XprsCanonical.learnEvery.inMilliseconds;
    n.hears(['X3N5K5']);
    await n.c.reconsider();
    expect(asked, hasLength(3), reason: 'once a day: hub1 may name others');
    await pumpEventQueue();
    expect(n.c.chain(), ['X3OLD', 'X3FAR'], reason: 'whom its archives named goes on after them');
  });

  test('gone: its newest declaration is asked for before anybody stands in', () async {
    final n = _Net('X3ME')..hears(['X3N5K5']);
    n.c.askNamed = (c, first) async {
      if (c != 'X3N5K5' || first.contains('X3N5K5')) return; // it is not there to say
      expect(first, unorderedEquals(['X3OLD', 'X3MID', 'X3NEW']));
      n.declared['X3N5K5'] = ['X3NEW', 'X3MID', 'X3FAR'];
    };
    n.answers.addAll({'X3OLD': 0, 'X3MID': 0, 'X3NEW': 0, 'X3FAR': null});
    n.now += 4 * _Net.hour;
    await n.c.reconsider();
    expect(n.c.standIn, 'X3MID', reason: 'X3OLD is none of its three any more');
  });

  test('one that cannot reach hub1 decides nothing: another still hears it', () async {
    final n = _Net('X3ME');
    n.hears(['X3OLD', 'X3MID', 'X3NEW']);
    n.answers.addAll({'X3OLD': 0, 'X3MID': n.now - _Net.hour, 'X3NEW': 0});
    await n.c.reconsider();
    expect(n.c.standIn, isNull);
    expect(n.c.primaryHeard, isTrue, reason: 'told by X3MID');
  });

  test('nobody in reach: nothing changes', () async {
    final n = _Net('X3ME')..hears(['X3OLD']);
    n.answers.addAll({'X3OLD': null, 'X3MID': null, 'X3NEW': null});
    await n.c.reconsider();
    expect(n.c.standIn, isNull);
    expect(n.c.archives, ['X3N5K5']);
  });

  test('the stand-in goes as well: the next oldest, then the ones they named', () async {
    final n = _Net('X3ME');
    n.answers.addAll({'X3OLD': 0, 'X3MID': 0, 'X3NEW': 0});
    n.hears(['X3OLD', 'X3MID', 'X3NEW']);
    await n.c.reconsider();
    expect(n.c.standIn, 'X3OLD');

    n.now += 4 * _Net.hour;
    n.answers['X3OLD'] = null;
    n.hears(['X3MID', 'X3NEW']);
    await n.c.reconsider();
    expect(n.c.standIn, 'X3MID');

    n.declared['X3MID'] = ['X3FAR', 'X3OLD'];
    n.now += 4 * _Net.hour;
    n.answers.addAll({'X3OLD': null, 'X3MID': null, 'X3NEW': null, 'X3FAR': 0});
    await n.c.reconsider();
    expect(n.c.standIn, 'X3FAR', reason: 'none of the three is left: whom they named');
  });

  test('hub1 back: it is hub1 again at once', () async {
    final n = _Net('X3OLD')..hears(['X3N5K5']);
    final heard = n.now;
    n.now += 5 * _Net.hour;
    final handed = <int>[];
    n.c.handBack = (since) async => handed.add(since);
    n.answers.addAll({'X3MID': 0, 'X3NEW': 0});
    await n.c.reconsider();
    expect(n.c.isStandIn, isTrue, reason: 'it is the oldest itself');
    expect(n.c.archives, ['X3N5K5'], reason: 'nobody deposits with itself');
    n.hears(['X3N5K5']);
    expect(n.c.standIn, isNull);
    await n.c.reconsider();
    expect(n.c.isStandIn, isFalse);
    await n.c.reconsider();
    expect(handed, [heard], reason: 'what came since it was last heard, once');
  });

  test('while hub1 is away the others are asked every ten minutes, not every minute', () async {
    final n = _Net('X3ME');
    for (var i = 0; i < 10; i++) {
      await n.c.reconsider();
      n.now += 60 * 1000;
    }
    expect(n.asked, hasLength(3));
    await n.c.reconsider();
    expect(n.asked, hasLength(6));
  });

  group('who holds a callsign', () {
    const a = 'npub1n5k53fd3csvu9gsj75yk9p6ccxhk2kdhasqj5am4na30gfhwp8ysn5669j';
    const b = 'npub16xk2u0g8r5fvn4vpnhax52txajfj50n4xhdsshz6npger9npz2dswmdf63';
    final t = DateTime.now().millisecondsSinceEpoch - 86400000;

    test('the stand-in answers for what hub1 does not name, and never against it', () {
      final p = XprsPeople.debugFresh();
      p.standIn = () => 'X3OLD';
      p.witness('X3OLD', 'CT1NEW', a, sinceMs: t, lastMs: t);
      p.witness('X3MID', 'CT1NEW', b, sinceMs: t - 5, lastMs: t);
      p.witness('X3NEW', 'CT1NEW', b, sinceMs: t - 5, lastMs: t);
      expect(p.leaseHolder('CT1NEW'), a);
      p.witnessPrimary('CT1OLD', b, sinceMs: t, lastMs: t);
      p.witness('X3OLD', 'CT1OLD', a, sinceMs: t - 999, lastMs: t);
      expect(p.leaseHolder('CT1OLD'), b);
    });

    test('hub1 takes over what was recorded while it was away', () {
      final p = XprsPeople.debugFresh();
      p
        ..selfIsPrimary = true
        ..deputies = () => {'X3OLD'};
      p.witness('X3XYZ', 'CT1NEW', b, sinceMs: t - 5, lastMs: t);
      expect(p.leaseOf('CT1NEW'), isNull, reason: 'not one it named');
      p.witness('X3OLD', 'CT1NEW', a, sinceMs: t, lastMs: t);
      expect(p.leaseOf('CT1NEW')?.holder, a);
      expect(p.leaseOf('CT1NEW')?.sinceMs, t, reason: 'the date it was first heard');
      expect([for (final l in p.ownLeases()) l.callsign], contains('CT1NEW'));
      p.witness('X3OLD', 'CT1NEW', b, sinceMs: t - 5, lastMs: t);
      expect(p.leaseOf('CT1NEW')?.holder, a, reason: 'held now, so not taken away');
    });
  });

  test('an archive answers archive questions, the page is its owner own', () {
    expect(StationHost.asksArchive({'m': 'GET', 'p': '/api/xprs/history'}), isTrue);
    expect(StationHost.asksArchive({'m': 'POST', 'p': '/api/session'}), isTrue);
    expect(StationHost.asksArchive({'m': 'GET', 'p': '/api/admin'}), isFalse);
    expect(StationHost.asksArchive({'m': 'GET', 'p': '/'}), isFalse);
    expect(StationHost.asksArchive('x'), isFalse);
  });
}
