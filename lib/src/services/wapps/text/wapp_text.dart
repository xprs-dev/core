/*
 * WappText -- the screens of a wapp as text (apps/wapps.md 6, the CLI
 * column): the same wapp, the same commands, no second program.
 *
 *   folders          the wapp's own (`"folders": true`): it says what is in
 *                    each, asked anew at every `ls` (sdk/wapp_cli.h)
 *                    a row with `room` is a conversation of that id, one with
 *                    `writes: false` a page to read; `"files": true`: `cat` asks the
 *                    wapp for the whole of a file (`cli.cat`, `cli.text`)
 *   link             `"link": "/users"`: a folder of the terminal shown here too
 *   conversations    folders; going in opens one: what is written there is
 *                    said there, what others say appears, `ls` lists it
 *   command          a command of the wapp: declared by it, run by it, and it
 *                    answers Tab (apps/sdk/wapp_cli.h)
 *   screen           a folder; its fields are files (`cat`, `set`)
 *   list of people   rows
 *   action           green in `ls`, run by its name
 *   prompt           asked on the line, `[y/N]` when it is a yes or no
 *   notify           a line
 *   scene            where the person has a screen with pictures and buttons
 *                    (`TermShell.scene`) and the wapp draws pages for one
 *                    (`"scenes": true` beside `"folders"`): it is told so with every
 *                    command and answers with `cli.scene`; going in is `cli.open`
 *
 * It knows the words of the screen language, no wapp by name and no command
 * of one: what `like` does, and which message is meant, the wapp says. What a wapp
 * shows comes from other people, so every word of it is made safe for a
 * terminal before it is printed (TermShell.safe).
 */
import 'dart:async';
import 'dart:collection';

import 'package:reticulum/reticulum.dart' show MediaKind, MediaRef;

import '../../linkcards/xprs_card_line.dart';
import '../../terminal/term_line.dart';
import '../../terminal/term_shell.dart';
import '../geoui/geoui_ast.dart';
import 'text_wapp.dart';

class _Msg {
  _Msg(this.mid);
  final String mid;
  String from = '', text = '', time = '', date = '', parent = '', status = '', origin = '';
  bool out = false, sys = false, edited = false, sealed = false;
  int ts = 0;
  final Set<String> likes = {};
}

class _Room {
  _Room(this.id);
  final String id;
  String name = '', parent = '', last = '';
  int unread = 0;
  bool noPost = false;

  /// Only read here: `ls` lists it, a line typed is a command.
  bool feed = false;

  final LinkedHashMap<String, _Msg> msgs = LinkedHashMap();
}

class WappText {
  WappText(this.wapp, this.sh, {String Function(String call)? nameOf, this.pace, this.compose, this.newIn, this.onRoom})
      : _nameOf = nameOf ?? ((_) => '') {
    for (final s in wapp.screens) {
      void walk(GeoUiBlock b, GeoUiBlock screen) {
        if (b.keyword == 'field' && b.name != null) {
          _fieldAt[b.name!] = screen;
          final d = b.decls['default'];
          if (d != null) _values[b.name!] = _plain(d);
        }
        // A page of posts (Status): the wapp is one conversation itself.
        if (b.keyword == 'field' && b.type == 'chat' && b.getString('reactions') != null) {
          _feed ??= b.name;
        }
        // The conversations of the wapp: `<field>_open`, `<field>_send`.
        if (b.keyword == 'group' && b.type == 'rooms') _rooms = b.name ?? 'rooms';
        for (final c in b.children) {
          walk(c, screen);
        }
      }

      walk(s, s);
    }
    if (_home case final h?) _room(h).name = wapp.name;
    // Last: what it said so far is taken now, and its screens say what it is.
    wapp.onMessage = _take;
  }

  final TextWapp wapp;
  final TermShell sh;
  final String Function(String call) _nameOf;

  /// Seconds until the person may say something again; asked before their
  /// words are handed over, so they are not lost.
  final int Function()? pace;

  /// What the person says, as it is sent: the host adds the summary of a link,
  /// as the writing box on a phone does.
  /// [to] is the one person they are for, null in a room.
  final Future<String> Function(String words, {String? to})? compose;

  /// How many messages of a conversation came while the person was away: the
  /// wapp, opened a moment ago, reads them back as old ones.
  final int Function(String room)? newIn;

  /// They go into a conversation, or leave it. Going in waits for it.
  final Future<void> Function(String room, {required bool inside})? onRoom;

  int _unread(_Room r) {
    final n = newIn?.call(r.id) ?? 0;
    return r.unread > n ? r.unread : n;
  }

  String? _rooms, _feed;

  /// The feed a wapp without conversations opens on: its own folder is the
  /// place to talk.
  String? get _home => _rooms == null ? _feed : null;

  /// Posts sent to another field (a search), printed by the command that asked.
  final Map<String, List<_Msg>> _found = {};
  final Map<String, GeoUiBlock> _fieldAt = {};
  final Map<String, Object?> _values = {};
  final Map<String, _Room> _byId = {};
  List<String> _order = [];

  final Map<String, List<Map>> _people = {};

  /// Lists the wapp filled during the command being run.
  final Set<String> _fresh = {};
  final Queue<Map<String, dynamic>> _prompts = Queue();

  /// What the wapp says is in a folder of its own, or answers a command with;
  /// null: nothing said.
  List<Map>? _rows;
  bool _noFolder = false;

  /// The command block that gives the folders (`"folders": true`).
  late final GeoUiBlock? _tree =
      wapp.commands.where((c) => c.getBool('folders') == true).firstOrNull;

  /// The conversations among those folders, by path in lower case.
  final Map<String, String> _at = {};

  /// Folders of the terminal this wapp shows in its own.
  Map<String, List<String>> get links => {
        for (final c in wapp.commands)
          if (c.getString('link') case final l?)
            c.name ?? '': [for (final p in l.split('/')) if (p.isNotEmpty) p]
      };

  /// The whole of a file, as the wapp gave it.
  String? _whole;

  /// What the wapp waits for after its answer (`cli.next`): one key, or a line.
  Map<String, dynamic>? _next;

  /// What the wapp calls the folder they went into (`cli.at`), for the prompt.
  String placeName = '';

  /// Where in its own folders the wapp takes the person after a command
  /// (`cli.cd`): the next message, or back to the list.
  List<String>? _to;

  /// Its folders are pages it draws itself (`"pages": true`): gone into, and at
  /// each `ls` there, it is asked with `cli.open`.
  bool get _pages => _tree?.getBool('pages') == true;

  /// It draws pages for a screen with buttons, and the person has one.
  bool get _scenes => sh.scene != null && _tree?.getBool('scenes') == true;
  List<String> _at0 = const [];

  Future<void> _draws({int most = 0}) async {
    await _send({
        'command': 'cli.open', 'cli': _tree!.name!, 'args': _at0.join('/'), 'room': '',
        if (most > 0) 'most': '$most',
        'cols': '${sh.width}', 'rows': '${sh.height}', 'colors': sh.color ? '256' : '0',
      });
    await _untilOver();
  }

  /// The wapp's answer to a Tab.
  List<Map> _tab = const [];

  String _open = '';
  String? _select;

  bool _working = false;

  /// The last command did not work, the wapp said (`cli.bad`).
  bool failed = false;

  /// The wapp said that its answer takes longer than the call (`cli.wait`): done
  /// when it says so (`cli.over`).
  Completer<void>? _over;

  /// How long that may be. A person can give up sooner, with Ctrl-C.
  static Duration longest = const Duration(minutes: 6);

  Future<void> _untilOver() async {
    final c = _over;
    if (c == null) return;
    final came = await sh.line.hold(c.future.timeout(longest, onTimeout: () {}));
    if (came) return;
    if (identical(_over, c)) _over = null;
    await wapp.send({'command': 'cli.stop'}); // it asks for nothing more
  }

  static Object? _plain(GeoUiValue v) => switch (v) {
        GeoUiString s => s.value,
        GeoUiNumber n => n.value == n.value.roundToDouble() ? n.value.toInt() : n.value,
        GeoUiBool b => b.value,
        _ => null,
      };

  String _w(String? label) => TermShell.safe(wapp.words(label ?? ''));

  static String _slug(String s) => TermShell.safe(s)
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll('/', '-');

  // ---- what the wapp says ----

  /// [quiet]: said in answer to a command that prints the outcome itself.
  void _take(Map<String, dynamic> m, {bool quiet = false}) {
    final waits = _held;
    if (waits != null && m['type'] != 'cli.tab') {
      waits.add((m, quiet));
      return;
    }
    String f(String k) => '${m[k] ?? ''}';
    switch (f('type')) {
      case 'ui.rooms.set':
        final rows = (m['rooms'] as List? ?? const []).whereType<Map>();
        _order = [];
        for (final r in rows) {
          final room = _room('${r['id']}');
          room.name = '${r['name'] ?? ''}';
          room.parent = '${r['parent'] ?? ''}';
          _order.add(room.id);
        }
      case 'ui.convo.upsert':
        final r = _room(f('id'));
        if (f('title').isNotEmpty) r.name = f('title');
        r.last = f('subtitle');
        r.unread = (m['unread'] as num?)?.toInt() ?? r.unread;
        r.noPost = m['nopost'] == true;
        if (m['select'] == true) _select = r.id;
      case 'ui.convo.msg':
        final r = _room(f('id'));
        final known = r.msgs[f('mid')];
        final x = known ?? _Msg(f('mid'));
        x
          ..from = f('from')
          ..text = f('text')
          ..time = f('time')
          ..date = f('date')
          ..parent = f('parent')
          ..status = f('status')
          ..origin = f('origin')
          ..out = f('dir') == 'out'
          ..sys = m['sys'] == true
          ..edited = m['edited'] == true
          ..sealed = m['enc'] == true
          ..ts = (m['ts'] as num?)?.toInt() ?? 0;
        r.msgs[x.mid] = x;
        while (r.msgs.length > 500) {
          r.msgs.remove(r.msgs.keys.first);
        }
        if (known == null && r.id == _open && !quiet) _line(_shown(r, x));
      case 'ui.convo.edit':
        final x = _byId[f('id')]?.msgs[f('mid')];
        if (x == null) return;
        x
          ..text = f('text')
          ..edited = m['edited'] == true
          ..status = f('status').isEmpty ? x.status : f('status');
        if (f('id') == _open && !quiet && x.edited) _line(_shown(_byId[_open]!, x));
      case 'ui.convo.remove':
        final r = _byId[f('id')];
        final x = r?.msgs.remove(f('mid').isNotEmpty ? f('mid') : f('key'));
        if (x != null && r!.id == _open && !quiet) _gone(r, x);
      case 'ui.convo.react':
        final x = _byId[f('id')]?.msgs[f('mid')];
        if (x == null) return;
        m['remove'] == true ? x.likes.remove(f('from')) : x.likes.add(f('from'));
        if (f('id') == _open && !quiet && m['remove'] != true) _liked(_byId[_open]!, x, f('from'));
      case 'ui.convo.clear':
        _byId[f('id')]?.msgs.clear();
      case 'ui.chat.append':
        final j = m['message'];
        if (j is! Map) return;
        final field = f('field'), home = field == _home, r = _room(home ? field : '');
        final mid = '${j['mid'] ?? ''}', had = home ? r.msgs[mid] : null;
        if (j['deleted'] == true) {
          if (had == null) return;
          r.msgs.remove(mid);
          if (_open == field && !quiet) _gone(r, had);
          return;
        }
        final x = had ?? _Msg(mid);
        final was = x.text;
        x
          ..from = '${j['from'] ?? ''}'
          ..text = '${j['text'] ?? ''}'
          ..parent = '${j['parent'] ?? ''}'
          ..out = j['dir'] == 'out'
          ..edited = j['edited'] == true
          ..ts = ((j['t'] as num?)?.toInt() ?? 0) ~/ 1000;
        if (!home) {
          _fresh.add(field);
          (_found[field] ??= []).add(x);
          return;
        }
        r.msgs[mid] = x;
        while (r.msgs.length > 500) {
          r.msgs.remove(r.msgs.keys.first);
        }
        if (_open == field && !quiet && (had == null || x.text != was)) _line(_shown(r, x));
      case 'ui.chat.clear':
        if (f('field') == _home) {
          _byId[_home]?.msgs.clear();
        } else {
          _found[f('field')] = [];
          _fresh.add(f('field'));
        }
      case 'ui.activity.react':
        final r = _byId[_home], x = r?.msgs[f('mid')];
        if (r == null || x == null) return;
        final on = m['like'] == true;
        final changed = on ? x.likes.add(f('from')) : x.likes.remove(f('from'));
        if (on && changed && _open == r.id && !quiet) _liked(r, x, f('from'));
      case 'cli.show':
        final r = _byId[_open];
        if (r == null) return;
        final l = [
          for (final id in (m['mids'] as List? ?? const []))
            if (r.msgs['$id'] case final x?) x
        ]..sort((a, b) => a.ts.compareTo(b.ts));
        for (final x in l) {
          _line(_shown(r, x));
        }
      case 'ui.people.set':
        _fresh.add(f('field'));
        _people[f('field')] = [
          for (final s in (m['sections'] as List? ?? const []).whereType<Map>())
            for (final i in ((s['items'] ?? s['rows']) as List? ?? const []).whereType<Map>()) i
        ];
      case 'ui.members.set':
        final rows = (m['rows'] as List? ?? const []).whereType<Map>().toList();
        final at = (m['offset'] as num?)?.toInt() ?? 0;
        _fresh.add(f('field'));
        _people[f('field')] = [...?(at == 0 ? null : _people[f('field')]), ...rows];
      case 'ui.field.set':
        _values[f('field')] = m['value'];
      case 'ui.prompt':
        _prompts.add(m);
        if (!_working) _line('* ${_safeWords(f('title'))}: type answer');
      case 'notify':
        final from = f('from'), body = _short(_safeWords(f('body')), 160);
        // Somebody wrote to the person, or named them, somewhere else: what is
        // said in the room they are in is on the screen already.
        if (from.isNotEmpty && f('title') == from && from == _open) return;
        if (_home != null && _open == _home && f('view').startsWith('post:')) return;
        _line(from.isEmpty
            ? '* $body'
            : f('title') == from
                ? '${sh.paint(TermShell.magenta, '*')} ${_named(from)} wrote to you: ${sh.rich(body)}  ${sh.paint(TermShell.green, '(cd /${wapp.name}/${TermShell.quote(_nameIn(_room(from)))})')}'
                : '* ${_safeWords(f('title'))}: $body');
      case 'cli.ls':
        _noFolder = m['none'] == true;
        (_rows ??= []).addAll((m['rows'] as List? ?? const []).whereType<Map>());
      case 'cli.text':
        _whole = TermShell.safe(f('text'));
      case 'cli.print':
        final ink = f('ink'), text = TermShell.safe(f('text'));
        _tall += [
          for (final l in (ink.isEmpty ? sh.wrap(text, 0) : text).split('\n'))
            l.isEmpty ? 1 : (l.runes.length + sh.width - 1) ~/ sh.width
        ].fold(0, (a, b) => a + b);
        ink.isEmpty ? _line(text) : sh.line.interject('${sh.inked(text, ink)}\n');
      case 'cli.pause':
        final ms = int.tryParse(f('ms')) ?? 0;
        if (ms <= 0) {
          _tall = 0;
        } else if (sh.color && _running) {
          _pause = (ms: ms.clamp(0, pauseMax), again: m['again'] == true);
          _held = [];
        }
      case 'cli.bad':
        failed = sh.told = true;
        _line(sh.paint(TermShell.red, sh.wrap(TermShell.safe(f('text')), 0)));
      case 'cli.wait':
        _over ??= Completer<void>();
        final t = _safeWords(f('text'));
        if (t.isNotEmpty && !quiet) _line(t);
      case 'cli.over':
        final c = _over;
        _over = null;
        if (c != null && !c.isCompleted) c.complete();
      case 'cli.next':
        _next = m;
      case 'cli.scene':
        if (m['value'] case final Map v) sh.scene?.call(v.cast<String, dynamic>());
      case 'cli.at':
        placeName = _short(_safeWords(f('text')).replaceAll('/', '-').trim(), 24);
      case 'cli.cd':
        _to = [for (final p in f('path').split('/')) if (p.isNotEmpty) p];
      case 'cli.tab':
        _tab = [for (final o in (m['options'] as List? ?? const []).whereType<Map>()) o];
      case 'log' || 'ui.log':
        _line(_safeWords(f('text').isEmpty ? f('message') : f('text')));
    }
  }

  void _gone(_Room r, _Msg x) => _line(
      '${sh.paint(TermShell.red, '*')} What ${_named(x.from)} said at ${sh.paint('33', _when(r, x))} was removed');

  void _liked(_Room r, _Msg x, String from) => _line(
      '${sh.paint(TermShell.red, '+')} ${_named(from)} likes ${sh.paint(TermShell.bold, _brief(x.from))} ${sh.paint('33', _when(r, x))}');

  String _safeWords(String s) => TermShell.safe(s).replaceAll('\n', ' ');

  _Room _room(String id) => _byId.putIfAbsent(id, () => _Room(id)..name = id);

  /// A line of news: broken at spaces and in colors, unless it has some (then
  /// it was laid out already).
  void _line(String s) => sh.line.interject('${s.contains('\x1b') || s.contains('\n')
      ? s
      : s.startsWith('* ')
          ? '${sh.paint(TermShell.magenta, '*')} ${sh.rich(sh.wrap(s.substring(2), 2))}'
          : sh.rich(sh.wrap(s, 0))}\n');

  void _note(String s) =>
      sh.say('${sh.paint(TermShell.yellow, '*')} ${sh.paint('33', sh.wrap(s, 2))}\n');

  Future<void> _send(Map<String, dynamic> m, {bool quiet = false}) =>
      wapp.send(m, onMessage: (x) => _take(x, quiet: quiet));

  /// A command as a screen sends it: every field value with it.
  Future<void> _command(String name, Map<String, Object?> fields, {bool quiet = false}) =>
      _send({
        'command': name,
        'fields': {..._values, ...fields},
      }, quiet: quiet);

  /// [what], then the questions it raised.
  Future<void> _work(FutureOr<void> Function() what) async {
    _working = true;
    try {
      await what();
      while (_prompts.isNotEmpty) {
        await _answer(_prompts.removeFirst());
      }
    } finally {
      _working = false;
    }
  }

  Future<void> _answer(Map<String, dynamic> p) async {
    final chips = (p['chips'] as List? ?? const []).whereType<Map>().toList();
    final input = p['input'] is Map ? p['input'] as Map : null;
    final toggle = p['toggle'] is Map ? p['toggle'] as Map : null;
    sh.say('${sh.paint(TermShell.cyan, _safeWords('${p['title'] ?? ''}'))}\n');
    if ('${p['body'] ?? ''}'.isNotEmpty) sh.tell(TermShell.safe('${p['body']}'));
    var value = '', typed = '';
    bool? on;
    if (chips.isNotEmpty) {
      for (var i = 0; i < chips.length; i++) {
        sh.say('  ${sh.paint(TermShell.yellow, '${i + 1}')}  ${_safeWords('${chips[i]['label'] ?? chips[i]['value']}')}\n');
      }
      final a = await sh.line.askLine(sh.paint(TermShell.yellow, 'Number (Enter to cancel): '));
      final n = int.tryParse((a ?? '').trim()) ?? 0;
      if (n < 1 || n > chips.length) return sh.tell('Cancelled.');
      value = '${chips[n - 1]['value'] ?? ''}';
    }
    if (input != null) {
      final max = (input['max'] as num?)?.toInt() ?? 200;
      final hint = _safeWords('${input['hint'] ?? ''}');
      final a = await sh.line.askLine(sh.paint(TermShell.yellow, '${hint.isEmpty ? 'Text' : hint}: '));
      if (a == null || (a.trim().isEmpty && chips.isEmpty)) return sh.tell('Cancelled.');
      typed = a.runes.length > max ? String.fromCharCodes(a.runes.take(max)) : a;
    }
    if (toggle != null) {
      on = await _yes('${_safeWords('${toggle['label'] ?? ''}')}?');
    }
    if (chips.isEmpty && input == null) {
      if (!await _yes('${_safeWords('${p['confirm'] ?? 'OK'}')}?')) return sh.tell('Cancelled.');
      value = 'yes';
    }
    await _send({
      'command': 'prompt',
      'prompt_id': '${p['id'] ?? ''}',
      'prompt_value': value,
      'prompt_input': typed,
      'prompt_toggle': ?on,
    });
    await _untilOver();
  }

  Future<bool> _yes(String q) async {
    final a = (await sh.line.askLine('$q ${sh.paint(TermShell.yellow, '[y/N]')} ') ?? '').trim().toLowerCase();
    return a == 'y' || a == 'yes';
  }

  // ---- folders ----

  /// The name of [r] in its folder: a folder of a group says only its own.
  String _nameIn(_Room r) {
    var n = r.name;
    if (r.parent.isNotEmpty) n = n.split(' › ').last;
    n = _slug(n);
    return n.isEmpty ? _slug(r.id) : n;
  }

  Map<String, _Room> _in(String parent) {
    final here = [
      for (final id in _order)
        if (_byId[id] case final r? when r.parent == parent) r
    ];
    final count = <String, int>{};
    for (final r in here) {
      count.update(_nameIn(r).toLowerCase(), (n) => n + 1, ifAbsent: () => 1);
    }
    return {
      for (final r in here)
        count[_nameIn(r).toLowerCase()]! > 1 ? _slug(r.id) : _nameIn(r): r
    };
  }

  _Room? _roomAt(List<String> path) {
    if (path.isEmpty && _home != null) return _byId[_home];
    if (_at[path.join('/').toLowerCase()] case final id?) return _byId[id];
    _Room? at;
    for (final n in path) {
      at = _in(at?.id ?? '')[n];
      if (at == null) return null;
    }
    return at;
  }

  /// Screens with something to set, by folder name.
  Map<String, GeoUiBlock> get _forms => {
        for (final s in wapp.screens)
          if (s.getBool('terminal') != false && _fields(s).isNotEmpty) _slug(_w(s.name)).toLowerCase(): s
      };

  static const _settable = {
    'string', 'text', 'bool', 'int', 'float', 'enum' //
  };

  Iterable<GeoUiBlock> _fields(GeoUiBlock b) sync* {
    for (final c in b.children) {
      if (c.keyword == 'field' &&
          _settable.contains(c.type) &&
          _values['${c.name}__hidden'] != true) {
        yield c;
      }
      yield* _fields(c);
    }
  }

  /// The wapp's own folder at [path]; null when it has none there.
  Future<List<TermEntry>?> _ownFolder(List<String> path) async {
    final t = _tree;
    if (t == null) return null;
    _rows = null;
    _noFolder = false;
    await _cli('cli.ls', t.name!, path.join('/'), quiet: true);
    final rows = _rows;
    _rows = null;
    if (rows == null || _noFolder) return null;
    for (final x in rows) {
      final id = '${x['room'] ?? ''}';
      if (id.isEmpty) continue;
      _at[[...path, _slug('${x['name'] ?? ''}')].join('/').toLowerCase()] = id;
      _room(id)
        ..name = '${x['name'] ?? ''}'
        ..feed = x['writes'] == false;
    }
    return _entries(rows);
  }

  /// [paths]: a row may name a folder further in (`internet/X3ABCD`), as `cd`
  /// takes it from the wapp's own.
  List<TermEntry> _entries(List<Map> rows, {bool paths = false}) => [
        for (final r in rows)
          if ((paths
                  ? '${r['name'] ?? ''}'.split('/').map(_slug).join('/')
                  : _slug('${r['name'] ?? ''}'))
              case final n when n.isNotEmpty)
            TermEntry(n,
                dir: r['dir'] == true,
                news: r['news'] == true,
                // A list of stations is one line each; what a folder is, whole.
                whole: r['dir'] != true || '${r['who'] ?? ''}'.isEmpty,
                type: _safeWords('${r['type'] ?? ''}'),
                // Whose it is: the name, where one is known, before the rest.
                info: [
                  if (_safeWords(_nameOf('${r['who'] ?? ''}')) case final w when w.isNotEmpty) w,
                  _safeWords('${r['info'] ?? ''}'),
                ].where((s) => s.isNotEmpty).join('  '))
      ];

  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isEmpty) {
      return [
        ...?await _ownFolder(path),
        for (final c in wapp.commands)
          if (c.getString('link') != null)
            TermEntry(c.name!, dir: true, type: 'folder', info: _w(c.getString('tip')), whole: true),
        ..._folders(''),
        for (final f in _forms.keys) TermEntry(f, dir: true, type: 'folder', info: 'options'),
        for (final e in _actions().entries)
          TermEntry(e.key, runs: true, type: 'action', info: _w(e.value.getString('label'))),
      ];
    }
    final r = _roomAt(path);
    if (r != null) return _folders(r.id);
    final form = path.length == 1 ? _forms[path.first] : null;
    if (form == null) return _ownFolder(path);
    return [
      for (final f in _fields(form))
        TermEntry(f.name!,
            type: switch (f.type) {
              'bool' => 'on/off',
              'int' || 'float' => 'number',
              'enum' => 'choice',
              _ => 'text',
            },
            editable: !_fixed(f),
            info: '${_show(f)}${f.type == 'bool' ? '  ${_w(f.getString('label'))}' : ''}')
    ];
  }

  List<TermEntry> _folders(String parent) => [
        for (final e in _in(parent).entries)
          TermEntry(e.key,
              dir: true,
              news: _unread(e.value) > 0,
              type: e.value.id.startsWith('#') ? 'room' : 'person',
              info: [
                if (_unread(e.value) case final n when n > 0) '$n new',
                if (_lastOf(e.value) case final l when l.isNotEmpty) l,
              ].join('  '))
      ];

  String _lastOf(_Room r) {
    if (r.last.isNotEmpty) return _safeWords(r.last);
    if (r.msgs.isEmpty) return '';
    final m = r.msgs.values.reduce((x, y) => x.ts >= y.ts ? x : y);
    return '${_who(m.from)}: ${_said(m.text).replaceAll('\n', ' ')}';
  }

  bool _fixed(GeoUiBlock f) =>
      _values['${f.name}__readonly'] == true || f.getBool('readonly') == true;

  static String _short(String s, [int max = 50]) => s.runes.length <= max
      ? s
      : '${String.fromCharCodes(s.runes.take(max - 1))}\u2026';

  String _show(GeoUiBlock f) {
    final v = _values[f.name];
    return f.type == 'bool' ? (v == true ? 'on' : 'off') : _safeWords('${v ?? ''}');
  }

  /// Where the person is, to be there again after the wapp was lost.
  String get openId => _open;

  /// Into [id] as before, by the command that opens (`"opens": true`), with
  /// nothing explained a second time.
  Future<void> again(String id) async {
    _met = true;
    final c = wapp.commands.where((c) => c.getBool('opens') == true).firstOrNull;
    if (id.isEmpty || c == null || _byId.containsKey(id)) return;
    await _cli('cli.run', c.name!, id, quiet: true);
    _select = null;
  }

  /// The commands a wapp wants known first (`"intro": true`), said once.
  bool _met = false;

  /// Nothing is explained: a program asked for one command, no person came in.
  void meet() => _met = true;
  Set<String> get intro => {
        for (final c in wapp.commands)
          if (c.getBool('intro') == true) c.name ?? ''
      };

  /// What to do first, before the commands (`"hint": true`, no command): its
  /// `tip`, a line each.
  Iterable<String> get _hints => [
        for (final c in wapp.commands)
          if (c.getBool('hint') == true) ..._w(c.getString('tip')).split('\n')
      ];

  /// The person went to [path] inside this wapp, or out of it (null).
  Future<void> entered(List<String>? path) async {
    if (path != null && path.isEmpty && !_met && intro.isNotEmpty) {
      _met = true;
      if (_tree case final t? when t.getString('tip') != null) sh.tell(_w(t.getString('tip')));
      for (final h in _hints) {
        sh.say('${sh.rich(sh.wrap(h, 0)).replaceAllMapped(RegExp(r'\b(?:cd \w+|ls|help)\b'), (m) => sh.paint(TermShell.green, m[0]!))}\n');
      }
      for (final c in intro) {
        sh.say('  ${sh.paint(TermShell.green, c.padRight(9))}${sh.rich(sh.wrap(help[c] ?? '', 11))}\n');
      }
    }
    placeName = '';
    if (_pages && path != null) {
      _at0 = path;
      return _work(_draws);
    }
    if (_scenes && path != null && path.isEmpty) {
      await _cli('cli.open', _tree!.name!, '', quiet: true);
    }
    final r = path == null ? null : _roomAt(path);
    if (r?.id == _open) return;
    if (_open.isNotEmpty && _rooms != null) {
      await _command('${_rooms}_left', {'${_rooms}_convo': _open}, quiet: true);
    }
    if (_open.isNotEmpty) await onRoom?.call(_open, inside: false);
    _open = r?.id ?? '';
    if (r == null) return;
    await onRoom?.call(r.id, inside: true);
    await _work(() async {
      if (_rooms != null) await _command('${_rooms}_open', {'${_rooms}_convo': r.id}, quiet: true);
      _read(r, 20);
      if (r.noPost) _note('Only moderators can write here.');
    });
  }

  String _who(String call) {
    final c = TermShell.safe(call);
    final n = _safeWords(_nameOf(call));
    return n.isEmpty || n == c ? c : '$n ($c)';
  }

  /// The name alone, where the callsign was shown a moment ago.
  String _brief(String call) {
    final n = _safeWords(_nameOf(call));
    return n.isEmpty ? TermShell.safe(call) : n;
  }

  /// The words of a message: links, times, groups and people stand out, what a
  /// link card quotes is set apart, and a picture is named in its place.
  String _lit(String s) => [
        for (final l in s.split('\n'))
          l.contains('\u2502 ')
              ? l.replaceFirstMapped(RegExp('\u2502 (.*)'),
                  (m) => '${sh.paint(TermShell.cyan, '\u2502')} ${sh.paint('36', m[1]!)}')
              : sh.rich(l).replaceAllMapped(
                  RegExp(r'\[(picture|file \.\w+)\]'), (m) => sh.paint(TermShell.magenta, m[0]!))
      ].join('\n');

  /// Everybody keeps one color.
  static const _colors = ['36', '32', '35', '33', '34'];
  String _named(String call) => sh.paint(
      '1;${_colors[call.codeUnits.fold(0, (n, c) => (n * 31 + c) & 0xffff) % _colors.length]}',
      _who(call));

  /// Day and time to the second, as the wapp reckons them
  /// (hal_time_utc_offset): the name a message is called by.
  static (String, String) _moment(int ts) {
    String two(int v) => '$v'.padLeft(2, '0');
    final t = DateTime.fromMillisecondsSinceEpoch(ts * 1000, isUtc: true)
        .add(DateTime.now().timeZoneOffset);
    return ('${t.year}-${two(t.month)}-${two(t.day)}',
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}');
  }

  static String _when(_Room r, _Msg m) {
    final (day, time) = _moment(m.ts);
    return day == _moment(DateTime.now().millisecondsSinceEpoch ~/ 1000).$1 ? time : '$day $time';
  }

  String _shown(_Room r, _Msg m, {int indent = 0}) {
    final to = m.parent.isEmpty ? null : r.msgs[m.parent];
    final head = '${_moment(m.ts).$2}  ';
    if (m.sys) return sh.paint(TermShell.dim, '$head${sh.wrap(_said(m.text), head.length + indent)}');
    final reply = '${m.origin.isEmpty ? '' : ' (${m.origin})'}'
        '${to == null ? '' : ' to ${_brief(to.from)} ${_when(r, to)}'}';
    // The first line begins after the name; the next ones under the name.
    final lead = '${_who(m.from)}$reply: ';
    final whole = sh.wrap(
        '$lead${_said(m.text)}'
        '${m.edited ? ' (edited)' : ''}'
        '${m.likes.isEmpty ? '' : ' +${m.likes.length}'}',
        head.length + indent);
    return '${sh.paint('33', head)}'
        '${whole.startsWith(lead) ? '${_named(m.from)}${sh.paint(TermShell.dim, '$reply:')} ${_lit(whole.substring(lead.length))}' : whole.startsWith(_who(m.from)) ? '${_named(m.from)}${_lit(whole.substring(_who(m.from).length))}' : whole}';
  }

  void _read(_Room r, int n, {RegExp? only, bool long = false}) {
    final all = [
      for (final m in r.msgs.values)
        if (only == null || only.hasMatch('${_who(m.from)} ${m.text}')) m
    ]..sort((a, b) => a.ts.compareTo(b.ts));
    if (all.isEmpty) {
      if (r.feed && only == null) return sh.tell('Nothing here yet.');
      return sh.tell(only == null ? 'There are no messages here yet. Write the first one!' : 'No message matches.');
    }
    var day = '';
    for (final m in all.sublist(all.length > n ? all.length - n : 0)) {
      final d = _moment(m.ts).$1;
      if (long) {
        sh.say('${sh.paint('36', d)} ${_shown(r, m, indent: 11)}\n');
        continue;
      }
      if (d != day) sh.say('${sh.paint(TermShell.cyan, '-- ${day = d} ${'-' * (sh.width - 15).clamp(3, 40)}')}\n');
      sh.say('${_shown(r, m)}\n');
    }
  }

  // ---- commands ----

  _Room? _here() {
    final r = _byId[_open];
    if (r == null) sh.bad('Please go into a room first. Example: cd /${wapp.name}/${TermShell.quote(_in('').keys.firstOrNull ?? 'room')}');
    return r;
  }

  bool _paced() {
    final s = pace?.call() ?? 0;
    if (s > 0) _note('You can send one message per minute. Please wait $s seconds. The up key brings your text back.');
    return s > 0;
  }

  static const _own = {'answer': 'answers a question that is waiting.'};

  GeoUiBlock? _declared(String name) =>
      wapp.commands.where((c) => c.name == name || c.getString('short') == name).firstOrNull;

  /// The commands of the wapp, its actions, and the one every wapp has.
  Map<String, TermCommand> get commands => {
        for (final c in help.keys) c: (sh, args) => _work(() => _run(c, args, sh.rest)),
        for (final c in wapp.commands)
          if (c.getString('short') case final s?)
            s: (sh, args) => _work(() => _run(c.name!, args, sh.rest)),
      };

  /// The forms of a whole line that make it a command here (`"bare"`): a
  /// number alone picks a choice of a game.
  List<(RegExp, String)> get bare => [
        for (final c in wapp.commands)
          if (c.getString('bare') case final f?) (RegExp(f), c.name!)
      ];

  Map<String, String> get help => {
        for (final c in wapp.commands)
          if (c.getBool('words') != true && c.getBool('folders') != true &&
              c.getBool('hint') != true && c.getString('link') == null)
            c.name ?? '': _w(c.getString('tip')),
        // What `ls` shows in green: an action is run by its name.
        for (final e in _actions().entries)
          if (_declared(e.key) == null) e.key: _w(e.value.getString('label')),
        ..._own,
      };

  Future<void> _cli(String what, String name, String args,
      {bool quiet = false, bool next = false}) async {
    await _send({
        'command': what, 'cli': name, 'args': args, 'room': _open,
        // An answer to what the wapp asked for, not a command typed anew.
        if (next) 'next': '1',
        if (_scenes) 'scenes': '1',
        // How large the terminal is and whether it has colors, for a wapp
        // that draws (`cli.print` with `ink`).
        'cols': '${sh.width}', 'rows': '${sh.height}', 'colors': sh.color ? '256' : '0',
      }, quiet: quiet);
    await _untilOver();
  }

  /// Run a command of the wapp. As long as each answer says what comes next
  /// (`cli.next`, sdk/wapp_cli.h) the person stays with the wapp: a key or a
  /// line is the argument of the command it names, until they leave.
  Future<void> _runs(String name, String args) async {
    _next = null;
    await _runOnce(name, args);
    while (_next != null) {
      final n = _next!;
      _next = null;
      final to = _declared('${n['cli'] ?? ''}');
      if (to == null) return;
      while (_prompts.isNotEmpty) {
        await _answer(_prompts.removeFirst());
      }
      final keys = '${n['keys'] ?? ''}';
      final label = sh.paint(TermShell.yellow, _safeWords('${n['label'] ?? '> '}'));
      final a = keys.isEmpty ? await sh.line.askLine(label) : await sh.line.askKey(label, keys);
      if (a == null) {
        final bye = _safeWords('${n['bye'] ?? ''}');
        return bye.isEmpty ? null : sh.tell(bye);
      }
      await _runOnce(to.name!, a, next: true);
    }
  }

  // ---- a wapp that takes its time (`cli.pause`, sdk/wapp_cli.h) ----

  /// The longest one pause, and all of them in one answer, in milliseconds.
  static const int pauseMax = 10000, pausesMax = 30000;

  /// What the wapp said after a pause, until it is over; null: none is on.
  List<(Map<String, dynamic>, bool)>? _held;
  ({int ms, bool again}) _pause = (ms: 0, again: false);

  /// Rows of the screen printed since the picture began.
  int _tall = 0;
  bool _running = false;

  /// Shows what was held, each part after its pause. Only this person waits:
  /// the wapp has finished, and is free for others.
  Future<void> _play() async {
    var left = pausesMax;
    while (_held != null) {
      final p = _pause, ms = p.ms < left ? p.ms : left;
      left -= ms;
      await sh.line.rest(Duration(milliseconds: ms));
      if (p.again && _tall > 0 && _tall < sh.height) sh.out('\x1b[${_tall}A\r\x1b[J');
      _tall = 0;
      final then = _held!;
      _held = null;
      for (final (m, quiet) in then) {
        _take(m, quiet: quiet); // the next pause holds what comes after it
      }
    }
  }

  /// One command, and what it filled or asked to show.
  Future<void> _runOnce(String name, String args, {bool next = false}) async {
    _fresh.clear();
    _select = null;
    _rows = null;
    _tall = 0;
    _running = true;
    failed = false;
    try {
      await _cli('cli.run', name, args, next: next);
      await _play();
    } finally {
      _running = false;
      _held = null;
    }
    // Rows in answer to a command (`find`) are shown as `ls` shows a folder.
    if (_rows case final rows?) sh.show(_entries(rows, paths: true));
    _rows = null;
    for (final f in _fresh.toList()) {
      _list(f);
    }
    if (_select != null) await _goTo(_select!);
    if (_to case final to?) {
      _to = null;
      await sh.go([wapp.name, ...to]);
    }
  }

  static final RegExp _moment0 =
      RegExp(r'^$|^(\d{4}-\d\d-\d\d\s+)?\d\d:\d\d(:\d\d)?(\s|$)');

  /// The room the person is in, as a place to talk; null when they are in none
  /// or the wapp takes no words.
  TermTalk? get talk {
    final r = _byId[_open];
    final say = wapp.commands.where((c) => c.getBool('words') == true).firstOrNull;
    if (r == null || say == null || r.feed) return null;
    return TermTalk(
      prompt: _nameIn(r),
      // The wapp says which of its commands name a moment (`"at": true`).
      bare: {
        for (final c in wapp.commands)
          if (c.getBool('at') == true) c.name!: _moment0
          // The form that makes a line this command and not words: `message` always,
          // or what was for one person would be said to everybody.
          else if (c.getString('form') case final f?)
            for (final n in [c.name!, ?c.getString('short')]) n: RegExp(f)
      },
      timed: {
        for (final c in wapp.commands)
          if (c.getBool('at') == true) c.name!
      },
      say: (t) => _work(() => _speak(r, say, t)),
      list: (args) => _listed(r, args),
      complete: (t) => options(say.name!, t),
    );
  }

  /// `ls` on a page of posts, which are published with a command of the wapp.
  Future<bool> Function(List<String> args)? get posts {
    if (_pages) {
      return (args) async {
        final n = args.length == 1 ? int.tryParse(args.first) ?? 0 : 0;
        if (args.isNotEmpty && n >= 0) return false;
        await _work(() => _draws(most: -n));
        return true;
      };
    }
    final r = _home != null && _open == _home
        ? _byId[_home]
        : _byId[_open]?.feed == true
            ? _byId[_open]
            : null;
    return r == null ? null : (args) => _listed(r, args);
  }

  Future<void> _speak(_Room r, GeoUiBlock c, String words) async {
    if (r.noPost) return _note('Only moderators can write here.');
    final s = pace?.call() ?? 0;
    if (s > 0) {
      // Not left on the line: the next thing typed would be glued to it.
      return _note('You can send one message per minute. Please wait $s seconds. The up key brings your text back.');
    }
    sh.line.unwrite();
    await _runs(c.name!, await _composed(words));
  }

  Future<String> _composed(String words) async {
    final f = compose;
    if (f == null) return words;
    if (xprsFirstUrl(words) != null) {
      _note('Reading the page of the link');
    }
    return f(words, to: _open.isEmpty || _open.startsWith('#') ? null : _open);
  }

  static final RegExp _breaks = RegExp('[\u2028\u2029]');
  static final RegExp _file =
      RegExp(r'\s*file:[A-Za-z0-9_-]{43}\.([a-z0-9]{1,18})');

  /// Words as a terminal can show them: line breaks, what a link card quotes
  /// under a bar, and a word where a phone shows a picture or a file.
  /// The words of a message for a terminal: safe, a file named in its place.
  static String plain(String text) => _said(text);

  static String _said(String text) => TermShell.safe(text
          .replaceAll(_breaks, '\n')
          .replaceAllMapped(
              _file,
              (m) => MediaRef.classify(m[1]!) == MediaKind.image
                  ? '\n[picture]'
                  : '\n[file .${m[1]}]'))
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .map((l) => l.startsWith(kCardQuote)
          ? '\u2502 ${l.substring(kCardQuote.length)}'
          : l)
      .join('\n');

  /// `ls`, `ls -100`, `ls -l` (with the day on each line), `ls *radio*`.
  Future<bool> _listed(_Room r, List<String> args) async {
    var n = 20;
    var long = false;
    RegExp? only;
    for (final a in args) {
      final k = int.tryParse(a.startsWith('-') ? a.substring(1) : a);
      if (k != null) {
        n = k.clamp(1, 500);
      } else if (a == '-l') {
        long = true;
      } else if (!a.startsWith('-') && !a.contains('/') && TermShell.hasPattern(a)) {
        only = RegExp(TermShell.pattern(a).pattern, caseSensitive: false, dotAll: true);
        if (args.length == 1) n = 500;
      } else {
        return false;
      }
    }
    final kids = _folders(r.id);
    if (kids.isNotEmpty && only == null) {
      sh.say('${[for (final k in kids) sh.paint(TermShell.blue, '${TermShell.quote(k.name)}/')].join('  ')}\n');
    }
    // The wapp hands older ones over a page at a time.
    for (var had = _rooms == null ? r.msgs.length : -1; r.msgs.length < n && r.msgs.length != had && r.msgs.isNotEmpty;) {
      had = r.msgs.length;
      final first = r.msgs.values.reduce((x, y) => x.ts <= y.ts ? x : y);
      await _command('${_rooms}_older', {'${_rooms}_convo': r.id, '${_rooms}_older': first.mid}, quiet: true);
    }
    _read(r, n, only: only, long: long);
    return true;
  }

  /// Tab after one of [commands]: the wapp says how the arguments may go on.
  Future<TermCompletion?> options(String command, String args) async {
    final c = _declared(command);
    if (c == null) return null;
    _tab = const [];
    await _cli('cli.tab', c.name!, args, quiet: true);
    final o = <String>[];
    final labels = <String, String>{};
    for (final x in _tab) {
      final v = _safeWords('${x['value'] ?? ''}');
      final who = '${x['who'] ?? ''}', label = _safeWords('${x['label'] ?? ''}');
      if (v.isEmpty) continue;
      o.add(v);
      // On one row of the terminal, whatever its width.
      final room = sh.width - v.length - (who.isEmpty ? 0 : _who(who).length + 2) - 3;
      final beside = [
        if (who.isNotEmpty) _named(who),
        if (label.isNotEmpty && room > 5) _short(label, room.clamp(6, 60)),
      ].join(': ');
      if (beside.isNotEmpty) labels[v] = beside;
    }
    return TermCompletion(0, o, labels: labels);
  }

  List<String> choices(List<String> path) {
    final f = _fileAt(path);
    return switch (f?.type) {
      'bool' => const ['on', 'off'],
      'enum' => [for (final o in f!.childrenOf('option')) o.name ?? ''],
      _ => const [],
    };
  }

  /// Does this line say something to others? `"says": true` when it has any
  /// words, or the form that it has then: `message CALLSIGN` alone only opens.
  bool _says(GeoUiBlock c, String rest) => switch (c.getString('says')) {
        final f? => RegExp(f).hasMatch(rest),
        null => c.getBool('says') == true && rest.isNotEmpty,
      };

  Future<void> _run(String cmd, List<String> a, String rest) async {
    final c = _declared(cmd);
    if (c != null) {
      if (c.getBool('room') == true && _here() == null) return;
      if (_says(c, rest) && _paced()) return;
      if (c.getBool('confirm') == true &&
          rest.isNotEmpty &&
          !await _yes(_w(c.getString('confirm-label')))) {
        return;
      }
      return _runs(cmd, c.getBool('says') == true && c.getBool('plain') != true
          ? await _composed(rest)
          : rest);
    }
    if (cmd == 'answer') {
      return _prompts.isEmpty ? sh.tell('No question is waiting.') : null;
    }
    final act = _actions()[cmd];
    if (act == null) return;
    if (act.getBool('confirm') == true &&
        !await _yes('${_w(act.getString('confirm-label') ?? act.getString('label'))}?')) {
      return;
    }
    _select = null;
    _fresh.clear();
    await _command(act.name!, const {});
    for (final f in _fresh.toList()) {
      _list(f);
    }
    if (_select != null) await _goTo(_select!);
  }

  Map<String, GeoUiBlock> _actions() {
    final out = <String, GeoUiBlock>{};
    void walk(GeoUiBlock b) {
      // A whole screen a terminal has commands for instead.
      if (b.keyword == 'screen' && b.getBool('terminal') == false) return;
      // `"terminal": false`: a button that has a command of its own here.
      if (b.keyword == 'action' && b.name != null && b.getBool('terminal') != false && _values['${b.name}__hidden'] != true) {
        // `rooms_newgroup` is `newgroup` to a person.
        final n = b.name!;
        out[_rooms != null && n.startsWith('${_rooms}_') ? n.substring(_rooms!.length + 1) : n] = b;
      }
      b.children.forEach(walk);
    }

    wapp.screens.forEach(walk);
    return out;
  }

  void _list(String field) {
    final posts = _found.remove(field);
    if (posts != null) {
      if (posts.isEmpty) return sh.tell('Nothing was found.');
      final r = _byId[_home] ?? _room('');
      for (final x in (posts..sort((a, b) => a.ts.compareTo(b.ts))).skip(posts.length > 30 ? posts.length - 30 : 0)) {
        sh.say('${sh.paint('36', _moment(x.ts).$1)} ${_shown(r, x, indent: 11)}\n');
      }
      return;
    }
    final rows = _people[field] ?? const [];
    if (rows.isEmpty) return sh.tell('Nobody.');
    for (final r in rows.take(40)) {
      final sub = _safeWords('${r['subtitle'] ?? ''}');
      sh.say('  ${sh.paint(TermShell.green, _safeWords('${r['title'] ?? r['id']}'))}${sub.isEmpty ? '' : '  ${sh.paint(TermShell.dim, sub)}'}\n');
    }
    if (rows.length > 40) sh.tell('  and ${rows.length - 40} more');
  }

  Future<void> _goTo(String id) async {
    final path = <String>[];
    for (String? at = id; at != null && at.isNotEmpty; at = _byId[at]?.parent) {
      final r = _byId[at];
      if (r == null) break;
      final name = _in(r.parent).entries.where((e) => e.value.id == at).firstOrNull?.key;
      if (name == null) return sh.bad('This room is not in the list yet.');
      path.insert(0, name);
    }
    await sh.go([wapp.name, ...path]);
  }

  // ---- files ----

  GeoUiBlock? _fileAt(List<String> path) {
    final form = path.length == 2 ? _forms[path.first] : null;
    return form == null ? null : _fields(form).where((f) => f.name == path.last).firstOrNull;
  }

  Future<String?> read(List<String> path) async {
    final f = _fileAt(path);
    if (f != null) return _show(f);
    if (path.isEmpty) return null;
    if (_tree?.getBool('files') == true) {
      _whole = null;
      await _cli('cli.cat', _tree!.name!, path.join('/'), quiet: true);
      return _whole;
    }
    // A file in a folder of the wapp's own.
    final beside = await _ownFolder(path.sublist(0, path.length - 1));
    return beside?.where((e) => !e.dir && e.name == path.last).firstOrNull?.info;
  }

  /// Null when set, else why not.
  Future<String?> write(List<String> path, String value) async {
    final f = _fileAt(path);
    if (f == null) return 'No such file';
    if (_fixed(f)) return 'this cannot be changed';
    final Object v;
    switch (f.type) {
      case 'bool':
        final t = value.toLowerCase();
        if (!const {'on', 'off', 'yes', 'no', 'true', 'false'}.contains(t)) return 'please type on or off';
        v = t == 'on' || t == 'yes' || t == 'true';
      case 'int' || 'float':
        final n = num.tryParse(value);
        if (n == null) return 'please type a number';
        v = n;
      case 'enum':
        final names = [for (final o in f.childrenOf('option')) o.name];
        if (!names.contains(value)) return 'please choose one of these: ${names.join(' ')}';
        v = value;
      default:
        v = value;
    }
    _values[f.name!] = v;
    // A field that applies itself says with what; the rest wait for the
    // action of their screen (`do save`).
    final apply = f.getString('apply');
    if (apply != null) await _work(() => _command(apply, const {}));
    return null;
  }

  void close() => wapp.close();
}
