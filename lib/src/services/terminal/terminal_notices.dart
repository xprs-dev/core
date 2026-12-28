/*
 * TerminalNotices -- the bell of the app for somebody logged in on a terminal
 * (app/docs/plan-ssh.md, "Notifications"): private messages, e-mail, likes,
 * answers, mentions and what happened in the games, in at most [atLogin] lines
 * after the login and whole in the folder /notifications.
 *
 * New is what was not shown to them before. What the login left out for want of
 * room stays new until they look; a message that came while they were here is
 * seen once they press a key after it, because it was said on the screen.
 */
import 'dart:async';

import '../people/xprs_notices.dart';
import '../people/xprs_persons.dart';
import '../xprs/xprs_groups.dart';
import '../wapps/text/wapp_text.dart' show WappText;
import 'term_shell.dart';
import 'terminal_stats.dart';

/// One line: one thing that happened, or several of a kind.
class TerminalNotice {
  TerminalNotice(this.kind, this.ts, this.fresh);

  /// `message`, `e-mail`, `like`, `answer`, `mention`, `game`.
  final String kind;

  /// Epoch seconds, of the newest.
  int ts;
  final bool fresh;
  final List<String> ids = [];
  final List<String> who = [];

  /// What was said, newest first, each with its time.
  final List<(int, String)> texts = [];

  /// Their own words it is about.
  String about = '';

  /// Where it happened: `global`, `#LISBOA`, or a post.
  String place = '';
  bool post = false;

  /// Written to them in the open: signed, but not sealed.
  bool open = false;
}

class TerminalNotices {
  TerminalNotices(this.me, {this.sinceMs = 0});
  final XprsPerson me;

  /// Their last visit, epoch ms; 0: none is known.
  final int sinceMs;

  static const String folder = 'notifications';
  static const int atLogin = 10, inFolder = 20;

  XprsNotices get _kept => XprsNotices.instance;
  int get _now => _kept.nowMs() ~/ 1000;

  /// Seen before this visit; null: nothing is known of that.
  late final Set<String>? _before = _kept.seen(me.call, me.key)?.toSet();

  /// All that is seen by now, in the order it was.
  late final Set<String> _seen = {...?_before};

  /// Shown or counted on the screen in this visit.
  final Set<String> _told = {};
  late final int _came = _now;

  Future<void>? _ready;

  /// What is held here has been read: their mail opened, the places in the
  /// games compared.
  Future<void> ready() => _ready ??= () async {
        _came;
        await me.mailHere();
        await _kept.firstLook(me.call);
        _games();
      }();

  bool _isNew(String id, int ts) {
    final b = _before;
    if (b != null) return !b.contains(id);
    return ts > (sinceMs > 0 ? sinceMs ~/ 1000 : _now - const Duration(days: 7).inSeconds);
  }

  static int _ts(Object? v) => v is int ? v ~/ 1000 : 0;

  static bool _isSaid(String topic, Map<String, dynamic> r) =>
      topic == 'xprs.message' &&
      r['own'] != true &&
      '${r['content'] ?? ''}'.isNotEmpty &&
      '${r['edit'] ?? ''}'.isEmpty &&
      '${r['remove'] ?? ''}'.isEmpty;

  /// Everything, newest first.
  List<TerminalNotice> all() {
    final mail = me.mail.toList()
      ..sort((x, y) => XprsPerson.timeOf(x.$2).compareTo(XprsPerson.timeOf(y.$2)));
    final own = <String, String>{}, by = <String, TerminalNotice>{};
    TerminalNotice into(String key, String kind, String id, int ts) {
      final fresh = _isNew(id, ts);
      final day = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
      final n = by.putIfAbsent('$kind|$key|${fresh ? 'new' : '${day.year}-${day.month}-${day.day}'}',
          () => TerminalNotice(kind, ts, fresh));
      if (ts > n.ts) n.ts = ts;
      n.ids.add(id);
      return n;
    }

    for (final (topic, r) in mail) {
      if (topic == 'xprs.message' && r['own'] == true) own['${r['id']}'] = '${r['content'] ?? ''}';
    }
    // A like is on or off by the last word of who gave it.
    final likes = <String, (String, String, int)>{};
    for (final (topic, r) in mail) {
      final from = '${r['from'] ?? ''}', id = '${r['id'] ?? ''}';
      if (topic == 'xprs.reaction') {
        final p = r['packet'];
        if (p is! Map || from == me.call) continue;
        final key = '$from|${p['r'] ?? ''}';
        p['remove'] == 'like'
            ? likes.remove(key)
            : p['add'] == 'like' && own.containsKey(p['r'])
                ? likes[key] = (id, '${p['r']}', XprsPerson.timeOf(r) ~/ 1000)
                : null;
        continue;
      }
      if (!_isSaid(topic, r) || from.isEmpty) continue;
      final text = '${r['content']}', ts = _ts(r['ts']);
      final n = into(from, r['network'] == 'email' ? 'e-mail' : 'message', id, ts);
      if (n.who.isEmpty) n.who.add(from);
      n.texts.add((ts, text));
      if (r['sealed'] != true) n.open = true;
    }
    for (final MapEntry(key: k, value: (id, target, ts)) in likes.entries) {
      into(target, 'like', id, ts)
        ..who.add(k.split('|').first)
        ..about = own[target] ?? '';
    }
    for (final x in _kept.of(me.call)) {
      if (x.to.startsWith('X5') && !me.mayReadGroup(x.to)) continue;
      final kind = x.kind.name;
      final n = into(x.kind == XprsNoticeKind.like ? x.target : x.id, kind, x.id, x.ts);
      if (x.from.isNotEmpty) n.who.add(x.from);
      if (x.text.isNotEmpty) n.texts.add((x.ts, x.text));
      n
        ..about = x.about
        ..post = x.type == 'status'
        ..place = x.to.isNotEmpty ? x.to : x.type == 'status' ? '' : x.scope.isEmpty ? 'global' : x.scope;
    }
    // They were read oldest first.
    for (final n in by.values) {
      n.texts.setAll(0, n.texts.reversed.toList());
    }
    return by.values.toList()..sort((a, b) => b.ts.compareTo(a.ts));
  }

  // ---- the games ----

  /// Who passed them on a board since they were here last.
  void _games() {
    final was = _kept.places(me.call), now = <String, int>{};
    final stats = TerminalStats.instance;
    for (final b in stats.boards()) {
      final rows = [
        for (final r in b.rows)
          if (r.points > 0 && (r.call == me.call || stats.listed(r.call))) r
      ]..sort((x, y) => y.points.compareTo(x.points));
      final at = rows.indexWhere((r) => r.call == me.call) + 1;
      if (at == 0) continue;
      now[b.title] = at;
      final before = was?[b.title];
      if (before == null || at <= before) continue;
      final n = at - before;
      _kept.add(
          me.call,
          XprsNotice(
              id: 'game-${b.title.hashCode.toRadixString(36)}-$_now',
              kind: XprsNoticeKind.game,
              ts: _now,
              text: n == 1
                  ? '${stats.name(rows[at - 2].call)} passed you in ${b.title}. Your place is now $at.'
                  : '$n people passed you in ${b.title}. Your place is now $at.'));
    }
    if ('$now' != '$was') _kept.setPlaces(me.call, now);
  }

  // ---- seen ----

  void _show(Iterable<TerminalNotice> l) {
    final n = _seen.length;
    // What is older than their first visit is not news at the next one.
    if (_before == null) {
      for (final x in all()) {
        if (!x.fresh) _seen.addAll(x.ids);
      }
    }
    for (final x in l) {
      _seen.addAll(x.ids);
      _told.addAll(x.ids);
    }
    // The first look writes also when nothing is there, so that the next one
    // knows what came after it.
    if (_seen.length != n || _before == null) _kept.setSeen(me.call, me.key, _seen);
  }

  int _heard = -1;

  /// They pressed a key: what was said to them on the screen, they saw.
  void touched() {
    if (_ready == null || me.mail.length == _heard) return;
    _heard = me.mail.length;
    final ids = [
      for (final (topic, r) in me.mail)
        if (_isSaid(topic, r) && _ts(r['ts']) >= _came && !_seen.contains(r['id'])) '${r['id']}'
    ];
    if (ids.isEmpty) return;
    _seen.addAll(ids);
    _told.addAll(ids);
    _kept.setSeen(me.call, me.key, _seen);
  }

  final Map<String, int> _opened = {};

  /// They are in the conversation with [call], or just left it.
  void opened(String call) {
    _opened[call] = _now;
    _show(all().where((n) => n.kind == 'message' && n.who.first == call));
  }

  /// Messages of [call] they have not seen.
  int newFrom(String call) {
    final since = _opened[call];
    var n = 0;
    for (final (topic, r) in me.mail) {
      if (r['from'] != call || r['network'] == 'email' || !_isSaid(topic, r)) continue;
      final ts = _ts(r['ts']);
      if (since == null ? _isNew('${r['id']}', ts) : ts > since) n++;
    }
    return n;
  }

  // ---- in words ----

  static String _people(List<String> who, {required String Function(String) name}) {
    final l = {...who}.toList();
    return switch (l.length) {
      0 => 'Somebody',
      1 => name(l[0]),
      2 => '${name(l[0])} and ${name(l[1])}',
      _ => '${name(l[0])} and ${l.length - 1} others',
    };
  }

  static String _name(String call) =>
      call.contains('@') ? TermShell.safe(call) : TerminalStats.instance.name(call);

  static String _placeName(String p) =>
      TermShell.safe(p.startsWith('X5') ? (XprsGroups.instance.nickOf(p).isEmpty ? p : XprsGroups.instance.nickOf(p)) : p);

  static String _line(String s) =>
      WappText.plain(s).replaceAll('\n', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

  /// What happened, in one sentence.
  String say(TerminalNotice n) {
    final who = _people(n.who, name: _name), many = {...n.who}.length > 1;
    final what = n.texts.isEmpty ? '' : ': ${_line(n.texts.first.$2)}';
    final mine = n.post ? 'post' : 'message';
    final at = n.post ? '' : n.place.isEmpty ? '' : ' in ${_placeName(n.place)}';
    final own = n.about.isEmpty ? '' : ': ${_line(n.about)}';
    return switch (n.kind) {
      'message' => n.texts.length > 1 ? '$who wrote ${n.texts.length} messages to you$what' : '$who wrote to you$what',
      'e-mail' => n.texts.length > 1 ? '${n.texts.length} e-mails from $who$what' : 'E-mail from $who$what',
      'like' => '$who like${many ? '' : 's'} your $mine$at$own',
      'answer' => '$who answered your $mine$at$what',
      'mention' => '$who named you${n.post ? ' in a post' : at}$what',
      _ => _line(n.texts.firstOrNull?.$2 ?? ''),
    };
  }

  String age(int ts) {
    final s = _now - ts;
    return s < 60 ? 'now' : s < 3600 ? '${s ~/ 60} min' : s < 86400 ? '${s ~/ 3600} h' : '${s ~/ 86400} d';
  }

  String _cut(String s, int room) =>
      s.runes.length <= room ? s : '${String.fromCharCodes(s.runes.take(room - 1))}…';

  String _head(TermShell sh, String s) => '${sh.paint(TermShell.magenta, sh.wrap(s, 0))}\n';

  /// One line of the screen, whatever its width.
  String _row(TermShell sh, TerminalNotice n) =>
      '${sh.paint(TermShell.cyan, age(n.ts).padLeft(7))}  ${sh.rich(_cut(say(n), sh.width - 10))}\n';

  /// What stands at the end of the login: what is new, or else the last things
  /// that happened. '' for somebody to whom nothing ever did.
  String summary(TermShell sh) {
    final l = all(), news = [for (final n in l) if (n.fresh) n];
    final shown = news.isEmpty ? l.take(3).toList() : news.take(atLogin).toList();
    _show(shown);
    _told.addAll([for (final n in news) ...n.ids]);
    if (l.isEmpty) return '';
    final left = news.length - shown.length;
    return '${_head(sh, news.isEmpty ? ' Nothing new since your last visit. Before that:' : ' New since your last visit')}'
        // The newest last; what was left out is older than all of these.
        '${left > 0 ? '${sh.wrap('         And $left more. Type cd $folder to see all.', 9)}\n' : ''}'
        '${shown.reversed.map((n) => _row(sh, n)).join()}\n';
  }

  /// How many came in from their archives after the login was drawn.
  int late() {
    final l = [for (final n in all()) if (n.fresh && !n.ids.every(_told.contains)) n];
    _told.addAll([for (final n in l) ...n.ids]);
    if (_before == null) _show(const []);
    return l.length;
  }

  int get fresh => all().where((n) => n.fresh && !n.ids.every(_seen.contains)).length;

  List<TermEntry> entries() {
    final l = all();
    return [
      for (var i = 0; i < l.length; i++)
        TermEntry('${i + 1}', type: l[i].kind, news: l[i].fresh, info: say(l[i]))
    ];
  }

  /// `ls`, `ls -50`, `ls *anna*` in the folder. False: not this `ls`.
  bool list(TermShell sh, List<String> args) {
    var most = inFolder;
    RegExp? only;
    for (final a in args) {
      final k = int.tryParse(a.startsWith('-') ? a.substring(1) : a);
      if (k != null && a.startsWith('-')) {
        most = k.clamp(1, 500);
      } else if (!a.startsWith('-') && !a.contains('/') && TermShell.hasPattern(a)) {
        only = RegExp(TermShell.pattern(a).pattern, caseSensitive: false, dotAll: true);
      } else {
        return false;
      }
    }
    final l = all();
    if (l.isEmpty) {
      sh.tell('Nothing happened yet. Messages, likes, answers and news from the games are listed here.');
      return true;
    }
    final rows = [
      for (var i = 0; i < l.length; i++)
        if (only == null || only.hasMatch(say(l[i]))) (i + 1, l[i])
    ];
    if (rows.isEmpty) {
      sh.tell('No notification matches.');
      return true;
    }
    // The newest last, beside the line that is typed: that is where they look.
    for (final (i, n) in rows.take(most).toList().reversed) {
      final mark = n.fresh ? '*' : ' ';
      sh.say('${sh.paint(TermShell.green, mark)}${sh.paint(TermShell.yellow, '$i'.padLeft(3))}  '
          '${sh.paint(TermShell.cyan, age(n.ts).padRight(6))}  '
          '${sh.rich(sh.wrap(_cut(say(n), 160), 14))}\n');
    }
    final more = rows.length - most;
    sh.tell('${rows.any((r) => r.$2.fresh) ? '* is new. ' : ''}'
        '${more > 0 ? '$more older ones: type ls -${rows.length > 500 ? 500 : rows.length}. ' : ''}'
        'Type cat and the number to read one whole.');
    _show([for (final r in rows.take(most)) r.$2]);
    return true;
  }

  /// The whole of number [name], and where to go on. [chat], [mail], [posts]:
  /// the folders for messages, e-mail and posts.
  String? read(String name, TermShell sh, {String? chat, String? mail, String? posts}) {
    final l = all(), i = int.tryParse(name) ?? 0;
    if (i < 1 || i > l.length) return null;
    final n = l[i - 1];
    _show([n]);
    final private = n.kind == 'message';
    final to = private || (n.kind == 'like' && n.place.isEmpty && !n.post)
        ? (chat == null ? null : 'cd /$chat/${n.who.first}')
        : n.kind == 'e-mail'
            ? (mail == null ? null : 'cd /$mail')
            : n.kind == 'game'
                ? null
                : n.post
                    ? (posts == null ? null : 'cd /$posts')
                    : (chat == null ? null : 'cd /$chat');
    final names = {...n.who}.map(_name).join(', ');
    return [
      if (n.kind == 'like') '$names\n${sh.wrap('${{...n.who}.length > 1 ? 'like' : 'likes'} your ${n.post ? 'post' : 'message'}: ${WappText.plain(n.about)}', 0)}'
      else if (n.kind == 'game') sh.wrap(say(n), 0)
      else ...[
        '$names${n.place.isEmpty ? '' : ' in ${_placeName(n.place)}'}',
        if (n.about.isNotEmpty) sh.wrap('to your words: ${_cut(_line(n.about), 120)}', 0),
        // Several of them read in the order they were written.
        for (final (ts, t) in n.texts.reversed) '${sh.paint(TermShell.cyan, age(ts).padRight(6))}  ${sh.wrap(WappText.plain(t), 8)}',
        if (n.kind == 'message' && n.open) sh.wrap('Not sealed: other stations can read this message.', 0),
        if (n.texts.isEmpty) sh.wrap('This was said in a closed group.', 0),
      ],
      if (to != null) sh.rich('Go there: ${sh.paint(TermShell.green, to)}'),
    ].join('\n');
  }
}
