/*
 * TerminalStats -- who comes to this terminal, how long they stay and who wins
 * in the games: the billboard of a bulletin board (app/docs/plan-ssh.md,
 * "Statistics"). Shown short after the login and whole in the folder /stats.
 *
 * Time counts while somebody does something: a key pressed counts what passed
 * since the one before, [idle] at most. A window left open all night wins
 * nothing.
 *
 * What is kept for a callsign is four numbers and its last month by days. Who
 * does not want to be on the lists sets /settings/listed to off: they are
 * counted then, never named.
 */
import 'dart:convert';

import '../../storage/kv_write_behind.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';
import '../xprs/xprs_profiles.dart';
import 'term_shell.dart';

/// The points of one game or other wapp, as it keeps them for everybody.
typedef TerminalBoard = ({
  String title,
  List<({String call, int points, int today, int day})> rows
});

/// One visit, from the login to the end.
class TerminalVisit {
  TerminalVisit._(this._of, this.call, this._at);
  final TerminalStats _of;
  final String call;
  int _at;
  int _unsaved = 0;

  /// They did something.
  void touch() {
    final now = _of.nowMs();
    final gap = now - _at;
    _at = now;
    _unsaved += gap < 0 ? 0 : gap > TerminalStats.idle.inMilliseconds ? 0 : gap;
    if (_unsaved >= 60000) _save();
  }

  void _save() {
    _of._add(call, seconds: _unsaved ~/ 1000);
    _unsaved %= 1000;
  }

  void end() {
    touch();
    _save();
    _of._here.remove(this);
  }
}

class TerminalStats {
  TerminalStats();
  static final TerminalStats instance = TerminalStats();

  static const Duration idle = Duration(minutes: 3);

  /// A visit shorter than this is no visit to tell about (somebody who looked
  /// whether the door opens).
  static const int leastSeconds = 30;
  static const int maxPeople = 5000, daysKept = 31;

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// The boards of the wapps this host runs; set by the host.
  List<TerminalBoard> Function() boards = () => const [];
  String Function(String call) nickOf =
      (c) => XprsProfiles.instance.nickFor(c) ?? '';

  ZxSqlDb? _db;
  KvWriteBehind? _kv;
  final Map<String, Map<String, dynamic>> _people = {};
  final Set<TerminalVisit> _here = {};

  /// Opens the store at [path] and reads what is kept.
  void init(String path) {
    close();
    try {
      final db = _db = openStoreDb(path);
      final kv = _kv = KvWriteBehind(db.kv('visits'));
      for (final (k, v) in kv.entries()) {
        _people[k] = (jsonDecode(v) as Map).cast<String, dynamic>();
      }
    } catch (e) {
      LogService.instance.add('terminal: no statistics are kept: $e');
    }
  }

  void close() {
    _kv?.flush();
    _db?.dispose();
    _db = null;
    _kv = null;
    _people.clear();
    _here.clear();
  }

  int get _day => nowMs() ~/ Duration.millisecondsPerDay;

  TerminalVisit enter(String call) {
    final v = TerminalVisit._(this, call, nowMs());
    _here.add(v);
    _add(call, logins: 1);
    return v;
  }

  void _add(String call, {int logins = 0, int seconds = 0}) {
    if (_people.length >= maxPeople && !_people.containsKey(call)) {
      final old = _people.entries.reduce((a, b) => _n(a.value, 'l') <= _n(b.value, 'l') ? a : b).key;
      _people.remove(old);
      _kv?.deleteString(old);
    }
    final p = _people.putIfAbsent(call, () => {'d': <String, dynamic>{}});
    p['n'] = _n(p, 'n') + logins;
    p['s'] = _n(p, 's') + seconds;
    p['l'] = nowMs() ~/ 1000;
    final days = p['d'] as Map;
    final today = days.putIfAbsent('$_day', () => [0, 0]) as List;
    today[0] = (today[0] as int) + logins;
    today[1] = (today[1] as int) + seconds;
    days.removeWhere((k, _) => int.parse('$k') <= _day - daysKept);
    _kv?.putString(call, jsonEncode(p));
  }

  /// When [call] did something here last, epoch ms; 0: never.
  int lastMs(String call) => _n(_people[call] ?? const {}, 'l') * 1000;

  bool knows(String call) => _people.containsKey(call);

  static int _n(Map p, String k) => (p[k] as num?)?.toInt() ?? 0;

  /// (logins, seconds) of [p] in the last [days] days, today included.
  (int, int) _within(Map p, int days) {
    var n = 0, s = 0;
    (p['d'] as Map).forEach((k, v) {
      if (int.parse('$k') > _day - days) {
        n += (v as List)[0] as int;
        s += v[1] as int;
      }
    });
    return (n, s);
  }

  bool listed(String call) => _people[call]?['off'] != true;
  void setListed(String call, bool on) {
    final p = _people.putIfAbsent(call, () => {'d': <String, dynamic>{}});
    on ? p.remove('off') : p['off'] = true;
    _kv?.putString(call, jsonEncode(p));
  }

  // ---- the lists ----

  int get here => {for (final v in _here) v.call}.length;

  /// Who was here last, newest first; [but] is left out (the one who reads).
  List<({String call, int agoSeconds, bool here})> last(int most, {String but = ''}) {
    final now = nowMs() ~/ 1000, inside = {for (final v in _here) v.call};
    final all = [
      for (final e in _people.entries)
        if (e.key != but && listed(e.key) && _n(e.value, 's') >= leastSeconds)
          (call: e.key, agoSeconds: now - _n(e.value, 'l'), here: inside.contains(e.key))
    ]..sort((a, b) => a.here != b.here ? (a.here ? -1 : 1) : a.agoSeconds.compareTo(b.agoSeconds));
    return all.take(most).toList();
  }

  /// Who spent the most time in the last [days] days, in seconds.
  List<(String, int)> time(int most, {int days = 7}) {
    final all = [
      for (final e in _people.entries)
        if (listed(e.key)) (e.key, _within(e.value, days).$2)
    ]..removeWhere((e) => e.$2 < 60);
    all.sort((a, b) => b.$2.compareTo(a.$2));
    return all.take(most).toList();
  }

  /// The points of all games together, of [today] or of all time.
  List<(String, int)> points(int most, {bool today = false, List<TerminalBoard>? of}) {
    final sum = <String, int>{};
    for (final b in of ?? boards()) {
      for (final r in b.rows) {
        final p = !today ? r.points : r.day == _day ? r.today : 0;
        if (p > 0 && listed(r.call)) sum[r.call] = (sum[r.call] ?? 0) + p;
      }
    }
    final all = [for (final e in sum.entries) (e.key, e.value)]
      ..sort((a, b) => b.$2.compareTo(a.$2));
    return all.take(most).toList();
  }

  ({int people, int logins, int seconds}) visits(int days) {
    var people = 0, logins = 0, seconds = 0;
    for (final p in _people.values) {
      final (n, s) = _within(p, days);
      if (s < leastSeconds) continue;
      people++;
      logins += n;
      seconds += s;
    }
    return (people: people, logins: logins, seconds: seconds);
  }

  // ---- in words ----

  static String span(int seconds) {
    final m = seconds ~/ 60, h = m ~/ 60;
    return m < 1 ? '$seconds s' : h < 1 ? '$m min' : h < 100 ? '$h h ${m % 60} min' : '$h h';
  }

  static String ago(int seconds) {
    String many(int n, String w) => '$n $w${n == 1 ? '' : 's'} ago';
    return seconds < 60
        ? 'just now'
        : seconds < 3600
            ? many(seconds ~/ 60, 'minute')
            : seconds < 86400
                ? many(seconds ~/ 3600, 'hour')
                : many(seconds ~/ 86400, 'day');
  }

  String name(String call) {
    final n = TermShell.safe(nickOf(call)).replaceAll(RegExp(r'\s+'), ' ').trim();
    return n.isEmpty || n == call ? call : '$n ($call)';
  }

  /// `1. Benny (X1ABCD) ....... 3 h 12 min`, in the width of the terminal.
  String _row(TermShell sh, int? place, String who, String what, {bool me = false}) {
    final lead = place == null ? '   ' : '${'$place'.padLeft(3)}. ';
    final room = (sh.width > 62 ? 60 : sh.width - 2) - lead.length - what.length - 2;
    final n = who.length > room && room > 8 ? '${who.substring(0, room - 1)}…' : who;
    final dots = room - n.length > 0 ? '.' * (room - n.length) : '';
    return '${sh.paint(TermShell.yellow, lead)}${sh.paint(me ? TermShell.green : TermShell.bold, n)} '
        '${sh.paint(TermShell.dim, dots)} ${sh.paint(TermShell.cyan, what)}\n';
  }

  String _head(TermShell sh, String s) => '${sh.paint(TermShell.magenta, sh.wrap(s, 0))}\n';

  String _places(TermShell sh, String head, List<(String, int)> of,
          String Function(int) say, String me, String none) =>
      _head(sh, head) +
      (of.isEmpty
          ? '  $none\n'
          : [
              for (var i = 0; i < of.length; i++)
                _row(sh, i + 1, name(of[i].$1), say(of[i].$2), me: of[i].$1 == me)
            ].join());

  /// What stands under the greeting: who was here, and who is winning.
  String billboard(TermShell sh, String me) {
    final seen = last(3, but: me), best = points(3, today: true);
    final time_ = best.isEmpty ? time(3) : const <(String, int)>[];
    if (seen.isEmpty && best.isEmpty && time_.isEmpty) return '';
    return [
      if (seen.isNotEmpty) ...[
        _head(sh, ' Last visitors'),
        for (final v in seen)
          _row(sh, null, name(v.call), v.here ? 'here now' : ago(v.agoSeconds)),
      ],
      if (best.isNotEmpty)
        _places(sh, ' Best players today', best, (n) => '$n points', me, ''),
      if (time_.isNotEmpty)
        _places(sh, ' Most time here this week', time_, span, me, ''),
      '\n',
    ].join();
  }

  // ---- the folder /stats ----

  static const Map<String, String> files = {
    'numbers': 'how many people come here, and how long they stay',
    'visitors': 'who was here last',
    'time': 'who spends the most time here',
    'games': 'the best players, today and ever',
  };

  /// What is in the file [name]; null when there is none.
  String? read(String name, TermShell sh, String me) => switch (name) {
        'numbers' => _numbers(sh),
        'visitors' => _head(sh, 'Last visitors') +
            [
              for (final v in last(20))
                _row(sh, null, this.name(v.call), v.here ? 'here now' : ago(v.agoSeconds), me: v.call == me)
            ].join(),
        'time' => _places(sh, 'Most time here, last 7 days', time(10), span, me, 'Nobody yet.') +
            _places(sh, 'Most time here, last 30 days', time(10, days: 30), span, me, 'Nobody yet.'),
        'games' => _games(sh, me),
        _ => null,
      };

  String _numbers(TermShell sh) {
    String line(String what, String n) => _row(sh, null, what, n);
    final d = visits(1), w = visits(7), m = visits(30);
    return _head(sh, 'This station in numbers') +
        line('Here now', '$here') +
        line('People today', '${d.people}') +
        line('Logins today', '${d.logins}') +
        line('People in 7 days', '${w.people}') +
        line('Logins in 7 days', '${w.logins}') +
        line('Time spent in 7 days', span(w.seconds)) +
        line('People in 30 days', '${m.people}') +
        line('Time spent in 30 days', span(m.seconds));
  }

  String _games(TermShell sh, String me) {
    final all = boards();
    return _places(sh, 'Best players today, all games', points(10, today: true, of: all),
            (n) => '$n points', me, 'No points yet. Be the first!') +
        [
          for (final b in all)
            _places(sh, '${b.title}, best of all time', points(5, of: [b]), (n) => '$n points', me, 'Nobody yet.')
        ].join();
  }

  /// All of it short, for who goes into the folder.
  String overview(TermShell sh, String me) {
    final d = visits(1), w = visits(7);
    return _head(sh, 'Today: ${d.people} people, ${d.logins} logins, ${span(d.seconds)}. '
            'Here now: $here.') +
        _head(sh, 'In 7 days: ${w.people} people, ${w.logins} logins, ${span(w.seconds)}.') +
        '\n' +
        _places(sh, 'Best players today', points(5, today: true), (n) => '$n points', me,
            'No points yet. Be the first!') +
        _places(sh, 'Most time here, last 7 days', time(5), span, me, 'Nobody yet.') +
        _head(sh, 'Last visitors') +
        [
          if (last(1).isEmpty) '   Nobody yet.\n',
          for (final v in last(5))
            _row(sh, null, name(v.call), v.here ? 'here now' : ago(v.agoSeconds), me: v.call == me)
        ].join();
  }
}
