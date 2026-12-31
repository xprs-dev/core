// Does this device give now (app docs/plan-wake-a-holder.md, section 4)?
import 'package:reticulum/reticulum.dart' show NetKind;
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/files/giving.dart';

void main() {
  late XprsGiving g;
  var net = NetKind.wifi, powered = true, now = 1000000;
  final awake = <bool>[];
  const film = 'aa', other = 'bb', list = 'cc';
  String sha(String two) => two * 32;

  setUp(() {
    net = NetKind.wifi;
    powered = true;
    awake.clear();
    g = XprsGiving.debugFresh()
      ..net = (() => net)
      ..powered = (() => powered)
      ..prefs = (() => null)
      ..nowMs = (() => now)
      ..awake = awake.add
      ..about = ((s) => s == sha(film)
          ? (what: 'X6FILM', name: 'Films', bytes: 700)
          : s == sha(other)
              ? (what: 'X6OTHR', name: 'Other', bytes: 9)
              : null);
  });
  tearDown(() => g.debugStop());

  bool? wants(String who, [String f = film, void Function(bool)? later]) =>
      g.wants(who, sha(f), name: 'f.mp4', bytes: 5, later: later);

  test('what the owner accepted to start with', () {
    expect(g.rule, GiveRule.always);
    powered = false;
    expect(g.rule, GiveRule.always, reason: 'battery and Wi-Fi');
    net = NetKind.cellular;
    expect(g.rule, GiveRule.ask, reason: 'battery and mobile data');
    powered = true;
    expect(g.rule, GiveRule.ask, reason: 'power and mobile data');
    net = NetKind.ethernet;
    expect(g.rule, GiveRule.always);
  });

  test('on power and Wi-Fi: given, no question, nothing held', () {
    expect(wants('X3ASKR'), isTrue);
    expect(g.asks, isEmpty);
    expect(awake, isEmpty);
    expect(g.mayLeave(sha(film), 100), isNull);
  });

  test('ask me: one question for a person and a torrent; a yes holds for its files', () {
    net = NetKind.cellular;
    powered = false;
    final said = <bool>[];
    expect(wants('X3ASKR', film, said.add), isNull);
    expect(wants('X3ASKR', film, said.add), isNull);
    expect(g.asks, hasLength(1));
    expect(g.asks.single.name, 'Films');
    expect(g.asks.single.bytes, 700);
    expect(g.mayLeave(sha(film), 100), isNull, reason: 'nothing leaves before the answer');
    g.answer(g.asks.single.key, yes: true);
    expect(said, [true, true]);
    expect(g.asks, isEmpty);
    expect(wants('X3ASKR'), isTrue);
    expect(g.mayLeave(sha(film), 100), isTrue);
    expect(g.mayLeave(sha(list), 100), isTrue, reason: 'its piece list');
    expect(g.mayLeave(sha(other), 100), isNull, reason: 'another torrent');
    expect(wants('X3ELSE'), isNull, reason: 'another person is another question');
    expect(awake, [true]);
    now += XprsGiving.grantIdle.inMilliseconds + 1;
    expect(g.mayLeave(sha(film), 100), isNull, reason: 'over for a day');
  });

  test('no: told, and not asked again for a day', () {
    net = NetKind.cellular;
    final said = <bool>[];
    expect(wants('X3ASKR', film, said.add), isNull);
    g.answer(g.asks.single.key, yes: false);
    expect(said, [false]);
    expect(wants('X3ASKR'), isFalse);
    expect(g.asks, isEmpty);
    now += XprsGiving.refusedFor.inMilliseconds + 1;
    expect(wants('X3ASKR'), isNull);
  });

  test('nobody answered, and it comes on power and Wi-Fi: given', () {
    net = NetKind.cellular;
    final said = <bool>[];
    wants('X3ASKR', film, said.add);
    net = NetKind.wifi;
    powered = true;
    g.changed();
    expect(said, [true]);
    expect(g.asks, isEmpty);
  });

  test('given on Wi-Fi without a question: on mobile data the owner is asked', () {
    powered = false;
    expect(wants('X3ASKR'), isTrue);
    expect(g.mayLeave(sha(film), 100), isTrue, reason: 'past the budget of the day');
    net = NetKind.cellular;
    expect(g.mayLeave(sha(film), 100), isNull);
    expect(wants('X3ASKR'), isNull);
    expect(g.asks.single.when, GiveWhen.batteryCellular);
  });

  test('a small file of no torrent (a directory, a picture) is no question', () {
    net = NetKind.cellular;
    powered = false;
    expect(g.wants('X3ARCH', sha(list), name: 'directory.xdir', bytes: 201), isTrue);
    expect(g.asks, isEmpty);
    expect(g.mayLeave(sha(list), 201), isTrue);
    expect(g.wants('X3ARCH', sha('dd'), name: 'film.mp4', bytes: 5 << 20), isNull);
    expect(g.asks.single.name, 'film.mp4');
  });

  test('whoever is told yes finds a hub, also a moment after the last one', () {
    powered = false;
    final hubs = <String>[];
    CoreHost.requestHub = (why, _) async => hubs.add(why);
    addTearDown(() => CoreHost.requestHub = (_, _) async {});
    wants('X3ASKR');
    wants('X3ELSE');
    expect(hubs, ['giving', 'giving']);
    g.left(sha(film));
    expect(hubs, hasLength(2), reason: 'bytes that leave do not ask each time');
  });

  test('an ask that comes a quarter of an hour late is no question', () {
    net = NetKind.cellular;
    expect(g.wants('X3ASKR', sha(film), name: 'f', bytes: 5, late: true), isFalse);
    expect(g.asks, isEmpty);
    expect(wants('X3ASKR'), isNull, reason: 'nothing was refused for a day');
  });

  test('the list of a private torrent is one question with its files', () {
    net = NetKind.cellular;
    expect(g.wants('X1MEMB', 'X6FILM', of: 'X6FILM', name: 'Films', bytes: 700), isNull);
    expect(g.asks.single.name, 'Films');
    g.answer(g.asks.single.key, yes: true);
    expect(wants('X1MEMB'), isTrue, reason: 'a file of it');
  });

  test('whoever is told yes and does not come lets it sleep again', () async {
    powered = false;
    XprsGiving.awakeAfter = const Duration(milliseconds: 60);
    addTearDown(() => XprsGiving.awakeAfter = const Duration(minutes: 2));
    g.nowMs = () => DateTime.now().millisecondsSinceEpoch;
    wants('X3ASKR');
    expect(awake, [true]);
    // Bytes that leave push the end back, silence brings it.
    await Future<void>.delayed(const Duration(milliseconds: 40));
    g.left(sha(film));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(awake, [true]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(awake, [true, false]);
    expect(g.isAwake, isFalse);
  });

  test('asking again and again without coming does not keep it awake', () {
    powered = false;
    for (var i = 0; i < XprsGiving.vainMost; i++) {
      expect(wants('X3ASKR'), isTrue);
    }
    expect(wants('X3ASKR'), isFalse);
    now += XprsGiving.vainRest.inMilliseconds + 1;
    expect(wants('X3ASKR'), isTrue);
    g.left(sha(film));
    for (var i = 0; i < XprsGiving.vainMost; i++) {
      expect(wants('X3ASKR'), isTrue, reason: 'bytes left: from the start');
    }
  });
}
