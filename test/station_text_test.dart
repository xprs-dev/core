import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/person_kv_lock.dart';
import 'package:xprs_core/src/services/people/xprs_persons.dart';
import 'package:xprs_core/src/services/station/station_api.dart';
import 'package:xprs_core/src/services/terminal/station_text.dart';
import 'package:xprs_core/src/services/terminal/station_text_client.dart';
import 'package:xprs_core/src/services/terminal/term_screen.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_ast.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_parser.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';

/// A wapp with nothing in it: the shell around it is what is tested.
class _Empty implements TextWapp {
  @override
  String get name => 'games';
  @override
  String get title => 'Games';
  @override
  List<GeoUiBlock> get screens => const [];
  @override
  List<GeoUiBlock> get commands => const [];
  @override
  String words(String label) => label;
  @override
  void Function(Map<String, dynamic> msg)? onMessage;
  @override
  void Function(String why)? onEnd;
  bool closed = false;
  @override
  Future<void> send(Map<String, dynamic> command,
      {void Function(Map<String, dynamic> msg)? onMessage}) async {}
  @override
  void close() => closed = true;
}

/// A wapp that draws a page for whoever has a screen with buttons.
class _Pages extends _Empty {
  final ran = <String>[];
  bool told = false;
  static GeoUiBlock _c(Map<String, Object?> m) => GeoUiParser(jsonEncode([m])).parse().blocks.single;
  @override
  List<GeoUiBlock> get commands => [
        _c({r'$': 'command', 'name': 'games', 'folders': true, 'scenes': true}),
        _c({r'$': 'command', 'name': 'play'}),
        _c({r'$': 'command', 'name': 'choose'}),
      ];
  @override
  Future<void> send(Map<String, dynamic> command,
      {void Function(Map<String, dynamic> msg)? onMessage}) async {
    final out = onMessage ?? this.onMessage!;
    final scenes = command['scenes'] == '1';
    told |= scenes;
    void page(String key, String again) =>
        out({'type': 'cli.scene', 'value': {'key': key, 'again': again}});
    if (command['command'] == 'cli.open' && scenes) page('home', '');
    if (command['command'] != 'cli.run') return;
    ran.add('${command['cli']}:${command['args']}');
    if (scenes) page(ran.last, 'play dragon');
    out({'type': 'cli.next', 'keys': '', 'cli': 'choose', 'label': '> ', 'bye': ''});
  }
}

/// The way to [st] with nothing between.
class _Visit implements StationVisit {
  _Visit(this.st);
  final StationText st;
  @override
  Future<String?> session() async => 'token';
  @override
  Future<StationReply?> call(String method, String path,
      [Map<String, String> query = const {}, Uint8List? body, Map<String, String> headers = const {}]) async {
    final (code, json) = await st.ask('X1ABCD', (jsonDecode(utf8.decode(body!)) as Map).cast<String, dynamic>());
    return StationReply(code, json: (jsonDecode(jsonEncode(json)) as Map).cast<String, dynamic>());
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  final pub = Uint8List.fromList(List.filled(32, 7));
  final seen = <XprsPerson>[];
  final wapps = <_Empty>[];

  StationText station({bool Function(String)? allow}) => StationText(
        wapps: (who) {
          seen.add(who);
          return [
            TextWappOffer('games', 'text games', () async {
              final w = _Empty();
              wapps.add(w);
              return w;
            }),
            TextWappOffer('chat', 'talk', () async => _Empty()),
          ];
        },
        allow: allow ?? (_) => true,
        host: () => 'X3TEST',
        keyOf: (c) => c == 'X1NOKEY' ? null : pub,
      );

  setUp(() {
    seen.clear();
    wapps.clear();
    StationText.first = const Duration(milliseconds: 300);
    StationText.settle = const Duration(milliseconds: 20);
    StationText.idle = const Duration(minutes: 3);
  });

  String plain(Object? out) => (TermScreen(cols: 80, rows: 24)..write('$out')).text;

  test('a visitor stands in the folder of the one wapp, with no key', () async {
    final st = station();
    final lock = 'ab' * 32;
    final (code, a) = await st.ask('x1abcd', {'wapp': 'games', 'lock': lock, 'cols': 40, 'rows': 20});
    expect(code, 200);
    expect(a['ended'], isFalse);
    expect(plain(a['out']), contains('x1abcd@x3test:/games\$'));
    final me = seen.last;
    expect(me.call, 'X1ABCD');
    expect(me.hasKey, isFalse);
    expect(me.kvLock, hasLength(32));
    expect(me.kvLock![0], 0xab);
    expect(() => me.key, throwsStateError);
    // Nothing but that wapp is there.
    final (_, up) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'cd /\rls\r'});
    final t = plain(up['out']);
    expect(t, contains('games'));
    expect(t, isNot(contains('settings')));
    expect(t, isNot(contains('chat')));
    expect(t, isNot(contains('users')));
    final (_, no) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'cd /settings\r'});
    expect(plain(no['out']), isNot(contains('/settings\$')));
    expect(st.sessions, 1);
    st.closeAll();
    expect(wapps.every((w) => w.closed), isTrue);
  });

  test('what is typed is echoed and run; exit ends the screen', () async {
    final st = station();
    final (_, a) = await st.ask('X1ABCD', {'wapp': 'games'});
    final (_, b) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'pwd\r'});
    expect(plain(b['out']), contains('/games'));
    final (_, c) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'exit\r'});
    expect(c['ended'], isTrue);
    expect(st.sessions, 0);
    // The id of a screen that ended opens a new one.
    final (_, d) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id']});
    expect(d['id'], isNot(a['id']));
    expect(d['ended'], isFalse);
    st.closeAll();
  });

  test('who may not, what is not run here, whose key is not known', () async {
    final st = station(allow: (c) => c != 'X1OUT');
    expect((await st.ask('X1OUT', {'wapp': 'games'})).$1, 403);
    expect((await st.ask('X1ABCD', {'wapp': 'nothere'})).$1, 404);
    expect((await st.ask('X1ABCD', {'wapp': '../x'})).$1, 400);
    expect((await st.ask('X1NOKEY', {'wapp': 'games'})).$1, 404);
    expect(st.sessions, 0);
  });

  test('a screen is its visitor\'s: another callsign with its id gets its own', () async {
    final st = station();
    final (_, a) = await st.ask('X1ABCD', {'wapp': 'games'});
    final (_, b) = await st.ask('X1OTHER', {'wapp': 'games', 'id': a['id']});
    expect(b['id'], isNot(a['id']));
    expect(plain(b['out']), contains('x1other@'));
    expect(st.sessions, 2);
    // A second device of the same person takes the screen over.
    final (_, c) = await st.ask('X1ABCD', {'wapp': 'games'});
    expect(c['id'], isNot(a['id']));
    expect(st.sessions, 2);
    st.closeAll();
  });

  test('a call that waits answers when something is typed, and at its deadline', () async {
    final st = station();
    final (_, a) = await st.ask('X1ABCD', {'wapp': 'games'});
    final t0 = DateTime.now();
    final held = st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'wait': 5000});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final typed = st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'pwd\r'});
    final both = await Future.wait([held, typed]);
    expect(DateTime.now().difference(t0), lessThan(const Duration(seconds: 3)));
    expect(both.map((r) => plain(r.$2['out'])).join(), contains('/games'));
    final t1 = DateTime.now();
    final (_, quiet) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'wait': 200});
    expect(quiet['out'], '');
    expect(DateTime.now().difference(t1), greaterThanOrEqualTo(const Duration(milliseconds: 150)));
    st.closeAll();
  });

  test('a screen nobody calls is closed', () async {
    StationText.idle = const Duration(milliseconds: 80);
    final st = station();
    await st.ask('X1ABCD', {'wapp': 'games'});
    expect(st.sessions, 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(st.sessions, 0);
    expect(wapps.single.closed, isTrue);
  });

  test('what the wapp says as a visitor goes to their device, which signs it', () async {
    final st = station();
    final (_, a) = await st.ask('X1WRIT', {'wapp': 'games'});
    final me = seen.last;
    // As hal_xprs_post answers a wapp: on its way (4), not refused.
    final r = me.post({'to': 'X1OTHER', 'want': 3, 'text': 'well fought'});
    expect(r.ok, isTrue);
    expect(r.code, 4);
    final (_, b) = await st.ask('X1WRIT', {'wapp': 'games', 'id': a['id']});
    expect(b['post'], [
      {'to': 'X1OTHER', 'want': 3, 'text': 'well fought'}
    ]);
    // Handed over once.
    final (_, c) = await st.ask('X1WRIT', {'wapp': 'games', 'id': a['id']});
    expect(c.containsKey('post'), isFalse);
    // A call that waits is answered when there is something to say.
    final held = st.ask('X1WRIT', {'wapp': 'games', 'id': a['id'], 'wait': 5000});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final t0 = DateTime.now();
    me.post({'to': 'X1OTHER', 'react': 'like', 'r': 'abc'});
    final (_, d) = await held;
    expect(DateTime.now().difference(t0), lessThan(const Duration(seconds: 2)));
    expect((d['post'] as List).single['react'], 'like');
    st.closeAll();
    // With no device there (a visitor of the page), it is refused as before.
    final alone = XprsPerson.visitor('X1WRIT', '00' * 32);
    final notices = <String>[];
    alone.onNotice = notices.add;
    expect(alone.post({'to': 'X1OTHER', 'text': 'x'}).ok, isFalse);
    expect(notices, hasLength(1));
  });

  group('pages for a screen with buttons', () {
    StationText drawn(List<_Pages> made) => StationText(
          wapps: (who) => [
            TextWappOffer('games', 'text games', () async {
              final w = _Pages();
              made.add(w);
              return w;
            }, commands: const {'play': 'begins a game'}),
          ],
          allow: (_) => true,
          host: () => 'X3TEST',
          keyOf: (_) => pub,
        );

    test('the page of the wapp is in the answer, and a tap is a line', () async {
      final made = <_Pages>[], st = drawn(made);
      final (_, a) = await st.ask('X1ABCD', {'wapp': 'games', 'scenes': true});
      expect((a['scene'] as Map)['key'], 'home');
      final (_, b) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'scenes': true, 'in': 'play dragon\r'});
      expect((b['scene'] as Map)['key'], 'play:dragon');
      final (_, c) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'scenes': true, 'in': '12\r'});
      expect((c['scene'] as Map)['key'], 'choose:12');
      // Handed over once.
      final (_, d) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'scenes': true});
      expect(d.containsKey('scene'), isFalse);
      // What was tapped on a page that is gone with its session is not for the new one.
      st.closeAll();
      final (_, e) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'scenes': true, 'in': '3\r'});
      expect((e['scene'] as Map)['key'], 'home');
      expect(made.last.ran, isEmpty);
      st.closeAll();
    });

    test('a terminal gets no page, and the wapp is not told of one', () async {
      final made = <_Pages>[], st = drawn(made);
      final (_, a) = await st.ask('X1ABCD', {'wapp': 'games'});
      final (_, b) = await st.ask('X1ABCD', {'wapp': 'games', 'id': a['id'], 'in': 'play dragon\r'});
      expect(a.containsKey('scene') || b.containsKey('scene'), isFalse);
      expect(made.single.ran, ['play:dragon']);
      expect(made.single.told, isFalse);
      st.closeAll();
    });

    test('a lost session is come back to where the person was', () async {
      final made = <_Pages>[], st = drawn(made);
      final pages = <String>[], states = <String>[];
      final c = StationTextClient('games',
          onOut: (_) {},
          onState: (s, _) => states.add(s),
          onScene: (s) => pages.add('${s['key']}'),
          visit: (_) async => _Visit(st),
          leave: (_) {},
          station: () => 'X3TEST',
          lock: () => '',
          uplinkUps: () => const Stream.empty());
      Future<void> till(String page) async {
        for (var i = 0; i < 100 && pages.lastOrNull != page; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(pages.lastOrNull, page);
      }

      c.open(80, 24);
      await till('home');
      c.type('play dragon\r');
      await till('play:dragon');
      st.closeAll();
      final before = made.length;
      pages.clear();
      c.type('7\r');
      await till('play:dragon');
      // Never the list of games in between, and the tap went to nobody.
      expect(pages, ['play:dragon']);
      c.type('2\r');
      await till('choose:2');
      // Two calls were under way, so the station may have begun two sessions:
      // one of them is used, and the other never hears anything.
      expect([for (final w in made.skip(before)) ...w.ran], ['play:dragon', 'choose:2']);

      // The station ends it while nobody does anything: the next tap is back
      // at the page, not at the list of games.
      st.closeAll();
      for (var i = 0; i < 100 && states.last != 'ended'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(states.last, 'ended');
      pages.clear();
      c.type('\r');
      await till('play:dragon');
      expect(pages, ['play:dragon']);
      expect(states.last, 'open');
      c.close();
      st.closeAll();
    });
  });

  test('the lock is the one the station makes from the key', () {
    final hex = '00' * 31 + '01';
    expect(personKvLock(hex), personKvLock('1'));
    expect(personKvLock(hex), hasLength(32));
    expect(personKvLock(hex), isNot(personKvLock('00' * 31 + '02')));
  });

  group('the client', () {
    late StationText st;
    var reach = true, answers = true;
    final calls = <Map<String, dynamic>>[];

    StationVisit visit() => StationVisit('X3TEST',
            (method, path, query, body, {headers = const {}}) async {
          if (!answers) return null;
          if (path == '/api/session' && method == 'GET') {
            return const StationReply(200, json: {'nonce': 'n1'});
          }
          if (path == '/api/session') {
            return const StationReply(200, json: {'session': 'tok'});
          }
          final j = (jsonDecode(utf8.decode(body!)) as Map).cast<String, dynamic>();
          calls.add(j);
          if (j['session'] != 'tok') return const StationReply(403, json: {'error': 'prove your key first'});
          final (code, a) = await st.ask('X1ABCD', j);
          return StationReply(code, json: a);
        },
        visitor: StationVisitor(call: 'X1ABCD', identityWire: () => null, sign: (w) => w));

    setUp(() {
      st = station();
      reach = answers = true;
      calls.clear();
    });
    tearDown(() => st.closeAll());

    test('opens, types, reads; the lock goes with every call', () async {
      final screen = TermScreen(cols: 60, rows: 20);
      final states = <String>[];
      final said = <Map<String, dynamic>>[];
      final told = <String>[];
      StationTextClient.forgetSaid();
      final ups = StreamController<void>.broadcast();
      final c = StationTextClient('games',
          onOut: screen.write,
          onState: (s, why) => states.add(s),
          visit: (_) async => reach ? visit() : null,
          leave: (_) {},
          station: () => 'X3TEST',
          lock: () => 'cd' * 32,
          uplinkUps: () => ups.stream,
          say: (p) {
            said.add(p);
            return 'h';
          },
          onSaid: (to, how) => told.add('$to $how'));
      c.open(60, 20);
      await pumpUntil(() => screen.text.contains('/games\$'));
      expect(states, ['connecting', 'open']);
      c.type('pwd\r');
      await pumpUntil(() => screen.text.contains('/games\n'));
      // A letter the wapp wrote for them comes down and is said here.
      seen.last.post({'to': 'X1OTHER', 'want': 3, 'text': 'see you in the tavern'});
      await pumpUntil(() => said.isNotEmpty);
      expect(said.single['text'], 'see you in the tavern');
      expect(told, ['X1OTHER h']);
      // The device keeps its own measure: a second one in the same minute,
      // or one that is not words to a person, is not said.
      seen.last.post({'to': 'X1THIRD', 'want': 3, 'text': 'again'});
      seen.last.post({'scope': 'global', 'text': 'to everybody'});
      c.type('pwd\r');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(said, hasLength(1));
      expect(calls.every((j) => j['lock'] == 'cd' * 32 && j['wapp'] == 'games'), isTrue);
      expect(seen.last.kvLock![0], 0xcd);
      c.type('exit\r');
      await pumpUntil(() => states.last == 'ended');
      // A key after the end opens it again.
      c.type('\r');
      await pumpUntil(() => states.last == 'open');
      c.close();
      await ups.close();
    });

    test('no way to the station: offline, and again when an uplink comes up', () async {
      final states = <String>[];
      final ups = StreamController<void>.broadcast();
      reach = false;
      final c = StationTextClient('games',
          onOut: (_) {},
          onState: (s, why) => states.add('$s $why'.trim()),
          visit: (_) async => reach ? visit() : null,
          leave: (_) {},
          station: () => 'X3TEST',
          lock: () => '',
          uplinkUps: () => ups.stream);
      c.open(40, 20);
      await pumpUntil(() => states.length == 2);
      expect(states, ['connecting', 'offline no way to X3TEST now']);
      reach = true;
      ups.add(null);
      await pumpUntil(() => states.last == 'open');
      // The station stops answering: said, not waited for.
      answers = false;
      c.type('pwd\r');
      await pumpUntil(() => states.last.startsWith('offline'));
      c.close();
      await ups.close();
    });

    test('a station that does not run the wapp refuses', () async {
      final states = <String>[];
      final c = StationTextClient('nothere',
          onOut: (_) {},
          onState: (s, why) => states.add(s),
          visit: (_) async => visit(),
          leave: (_) {},
          station: () => 'X3TEST',
          lock: () => '',
          uplinkUps: () => const Stream.empty());
      c.open(40, 20);
      await pumpUntil(() => states.last == 'refused');
      c.close();
    });

    test('the folder of a wapp is its title in small letters', () {
      expect(StationTextClient.folderOf('Games'), 'games');
      expect(StationTextClient.folderOf('Check in'), 'check-in');
    });
  });
}

/// Waits for [done] while events run; fails after five seconds.
Future<void> pumpUntil(bool Function() done) async {
  final c = Completer<void>();
  final t0 = DateTime.now();
  void look() {
    if (done()) return c.complete();
    if (DateTime.now().difference(t0) > const Duration(seconds: 5)) {
      return c.completeError(StateError('not reached in time'));
    }
    Timer(const Duration(milliseconds: 10), look);
  }

  look();
  return c.future;
}
