/*
 * XprsUsers -- the people of the network as folders of the terminal
 * (app/docs/plan-users.md):
 *
 *   /users                     those with something to read, newest first
 *   /users/available           an archive of theirs is in reach now
 *   /users/cached              none is: what this station kept of them
 *   /users/x1abcd              one person, by callsign, wherever they are listed
 *     about                    who they are and their own page
 *     status/                  their updates; like and reply
 *     blog/                    a file for each post
 *     chats/ forum/            their rooms, read and written
 *     files/                   photos, music and documents, as on their page;
 *                              a text is read with cat
 *     people/                  whom they follow and recommend, each a folder
 *
 * What is in them is XprsPersonSpace's. This lays it out for the text screen
 * every wapp uses (WappText), so a room here works as a room of Chat does.
 */
import 'dart:async';
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show MediaKind, MediaRef;

import '../people/xprs_person_space.dart';
import '../people/xprs_persons.dart';
import '../station/station_browse.dart';
import '../wapps/geoui/geoui_ast.dart';
import '../wapps/geoui/geoui_parser.dart';
import '../wapps/text/text_wapp.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archivers_known.dart';
import '../xprs/xprs_body.dart';
import '../xprs/xprs_files.dart' show xprsFileExt;
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart';
import '../xprs/xprs_vocab.dart';
import '../xprs/xprs_web_link.dart';
import 'term_shell.dart';

class XprsUsers implements TextWapp {
  XprsUsers(this.me);
  final XprsPerson me;

  static const String folder = 'users';
  static const String info = 'what people write and share: updates, posts, chats, files';

  @override
  String get name => folder;
  @override
  String get title => 'Users';

  static final List<GeoUiBlock> _screens = GeoUiParser(
          '[{"\$":"screen","name":"Users","children":[{"\$":"group","name":"rooms","\$type":"rooms"}]}]')
      .parse()
      .blocks;
  static final List<GeoUiBlock> _commands = GeoUiParser('''[
    {"\$":"command","name":"users","folders":true,"files":true,
     "tip":"Each person is a folder. Type cd and a callsign to look inside."},
    {"\$":"command","name":"say","words":true,"says":true},
    {"\$":"command","name":"find","tip":"searches people by name or callsign. Example: find anna","intro":true},
    {"\$":"command","name":"message","says":true,"plain":true,
     "tip":"writes to the person you are looking at. Only the two of you can read it. Example: message hello"},
    {"\$":"command","name":"reply","room":true,"says":true,"at":true,"tip":"reply 13:23:59 I agree. Tab shows the messages."},
    {"\$":"command","name":"like","room":true,"at":true,"tip":"like 13:23:59 or like 2026-12-21 13:23:59"},
    {"\$":"command","name":"unlike","room":true,"at":true,"tip":"unlike 13:23:59"}
  ]''').parse().blocks;

  @override
  List<GeoUiBlock> get screens => _screens;
  @override
  List<GeoUiBlock> get commands => _commands;
  @override
  String words(String label) => label;
  @override
  void Function(Map<String, dynamic> msg)? onMessage;
  @override
  void Function(String why)? onEnd;

  bool _closed = false;
  @override
  void close() {
    _closed = true;
    _again?.cancel();
    me.unlisten(this);
  }

  void Function(Map<String, dynamic> msg)? _to;
  void _emit(Map<String, dynamic> m) => (_to ?? onMessage)?.call(m);
  void _print(String s) => _emit({'type': 'cli.print', 'text': s});

  @override
  Future<void> send(Map<String, dynamic> c,
      {void Function(Map<String, dynamic> msg)? onMessage}) async {
    if (_closed) return;
    final was = _to;
    _to = onMessage ?? was;
    try {
      final args = '${c['args'] ?? ''}';
      switch ('${c['command']}') {
        case 'cli.ls':
          _where = args;
          final rows = await _ls([for (final p in args.split('/')) if (p.isNotEmpty) p]);
          _emit({'type': 'cli.ls', 'none': rows == null, 'rows': rows ?? const []});
        case 'cli.cat':
          final t = await _cat([for (final p in args.split('/')) if (p.isNotEmpty) p]);
          if (t != null) _emit({'type': 'cli.text', 'text': t});
        case 'cli.tab':
          _tab(args);
        case 'cli.run':
          await _run('${c['cli']}', args);
        case 'rooms_open':
          await _enter('${(c['fields'] as Map?)?['rooms_convo'] ?? ''}');
        case 'rooms_left':
          _leave();
      }
    } finally {
      _to = was;
    }
  }

  // ---- who there is ----

  /// Everybody with something to read or a name of their own, newest first, for
  /// all who are logged in; read again after a minute.
  static final Map<String, List<String>> _holders = {};
  static List<({String call, int ts, int said})> _all = const [];
  static int _allMs = 0;
  static void debugForget() => _allMs = 0;

  static List<({String call, int ts, int said})> _people() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _allMs < 60000) return _all;
    _allMs = now;
    final a = XprsArchive.instance;
    final ts = <String, int>{}, said = <String, int>{};
    void seen(String c, int t) {
      if (xprsKindOf(c) != XprsKind.user || t > now ~/ 1000 + 600) return;
      if (t > (ts[c] ?? 0)) ts[c] = t;
    }

    // The newest said to everybody of each type: a range of an index. Asked by
    // the kind of the author it read every packet anybody ever sent, and the
    // station stood still (2026-12-27).
    for (final r in [
      for (final t in const ['status', 'blog'])
        ...a.query(types: [t], to: const [''], limit: 250)
    ]) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || p.has('d') || p.has('remove')) continue;
      final c = (p['f'] ?? '').split('-').first.toUpperCase();
      seen(c, (xprsParseTs(p['ts']) ?? 0) ~/ 1000);
      if (ts.containsKey(c)) said[c] = (said[c] ?? 0) + 1;
    }
    for (final n in a.names(limit: 500)) {
      if (n.nick.isNotEmpty || said.containsKey(n.call)) seen(n.call, n.tsMs ~/ 1000);
    }
    _holders.clear();
    return _all = [
      for (final e in ts.entries) (call: e.key, ts: e.value, said: said[e.key] ?? 0)
    ]..sort((x, y) => y.ts.compareTo(x.ts));
  }

  /// The stations in reach now, as far as this one knows; nobody is asked.
  static Set<String> Function() reachable = () => {
        for (final d in StationBrowse.instance.presence())
          if (d.reachable) d.callsign.toUpperCase(),
        for (final k in xprsKnownArchivers())
          if (!k.stale) k.callsign.toUpperCase(),
      };

  Set<String> _up = const {};
  int _upMs = 0;

  /// One `cd` looks at every folder on its way.
  Set<String> _reachable() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _upMs > 5000 || _upMs == 0) {
      _up = reachable();
      _upMs = now;
    }
    return _up;
  }

  final Map<String, XprsPersonSpace> _spaces = {};
  XprsPersonSpace _space(String call) {
    final s = _spaces.remove(call) ?? XprsPersonSpace(call, me.archives, api: me.station);
    if (_spaces.length >= 24) _spaces.remove(_spaces.keys.first);
    return _spaces[call] = s;
  }

  bool _isHere(String call, Set<String> up) {
    final read = _spaces[call]?.from ?? '';
    return read.isNotEmpty ||
        (_holders[call] ??= me.archives.copies.holdersOf(call)).any((a) =>
            me.archives.copies.isHere(a) || up.contains(a.toUpperCase().split('-').first));
  }

  static String _ago(int ts) {
    if (ts <= 0) return '';
    final s = DateTime.now().millisecondsSinceEpoch ~/ 1000 - ts;
    String n(int v, String w) => '$v $w${v == 1 ? '' : 's'} ago';
    return s < 60
        ? 'now'
        : s < 3600
            ? n(s ~/ 60, 'minute')
            : s < 86400
                ? n(s ~/ 3600, 'hour')
                : n(s ~/ 86400, 'day');
  }

  Map<String, dynamic> _dir(String name, String info,
          {String type = 'folder', String who = '', bool news = false}) =>
      {'name': name, 'dir': true, 'type': type, 'who': who, 'info': info, 'news': news};

  Map<String, dynamic> _personRow(({String call, int ts, int said}) p) => _dir(
      p.call.toLowerCase(),
      [_ago(p.ts), if (p.said > 0) '${p.said} ${p.said == 1 ? 'text' : 'texts'}']
          .where((s) => s.isNotEmpty)
          .join('  '),
      type: 'person',
      who: p.call);

  /// How many the top of the folder names; every other one opens by callsign.
  static const int topMax = 40;

  Future<List<Map<String, dynamic>>?> _ls(List<String> path) async {
    final up = path.length < 2 ? _reachable() : const <String>{};
    if (path.isEmpty) {
      final all = _people();
      final here = all.where((p) => _isHere(p.call, up)).length;
      return [
        _dir('available', '$here with an archive in reach'),
        _dir('cached', '${all.length - here} as this station kept them'),
        for (final p in all.take(topMax)) _personRow(p),
      ];
    }
    final first = path.first.toLowerCase();
    if (first == 'available' || first == 'cached') {
      if (path.length > 1) return _ls(path.sublist(1));
      return [
        for (final p in _people())
          if (_isHere(p.call, up) == (first == 'available')) _personRow(p)
      ];
    }
    final call = path.first.toUpperCase();
    if (xprsKindOf(call) != XprsKind.user) return null;
    final s = _space(call);
    await _patiently(s.read());
    if (s.empty && s.holders.isEmpty && !_people().any((p) => p.call == call)) return null;
    if (path.length == 1) return _place(s);
    // Whom somebody names is a person like any other.
    if (path[1].toLowerCase() == 'people' && path.length > 2) return _ls(path.sublist(2));
    return switch (path[1].toLowerCase()) {
      'status' when path.length == 2 && s.updates.isNotEmpty => const [],
      'blog' when path.length == 2 => [
          for (final p in s.posts)
            {'name': p.title, 'type': 'post', 'info': '${_ago(p.ts)}  ${_line(p.text)}'}
        ],
      'people' => [
          for (final (list, what) in [(s.following, 'follows'), (s.recommends, 'recommends')])
            for (final c in list) _dir(c.toLowerCase(), what, type: 'person', who: c)
        ],
      'chats' when path.length == 2 => [
          for (final r in (await _patiently(s.rooms())).where((r) => r.kind == 'chat'))
            {..._dir(r.name, r.about, type: 'chat'), 'room': 'chat|$call|${r.call}'}
        ],
      'forum' => await _forum(s, path.sublist(2)),
      'files' => await _files(s, path.sublist(2)),
      _ => null,
    };
  }

  Future<List<Map<String, dynamic>>> _place(XprsPersonSpace s) async {
    final rooms = await _patiently(s.rooms());
    final chats = rooms.where((r) => r.kind == 'chat').length;
    final forums = rooms.where((r) => r.kind == 'forum').length;
    final up = s.shows('status') ? s.updates : const <SpaceLine>[];
    final posts = s.posts, people = {...s.following, ...s.recommends};
    String many(int n, String w) => '$n $w${n == 1 ? '' : 's'}';
    return [
      {
        'name': 'about',
        'type': 'text',
        'who': s.call,
        'info': [
          if (s.about.isNotEmpty) _line(s.about),
          s.from.isEmpty
              ? 'No archive of theirs answers now. This is what this station kept'
              : 'read from their archive ${s.from}',
        ].join('  '),
      },
      if (up.isNotEmpty)
        {
          ..._dir('status', '${many(up.length, 'update')}  ${_ago(up.last.ts)}'),
          'room': 'status|${s.call}|',
          'writes': false,
        },
      if (posts.isNotEmpty) _dir('blog', '${many(posts.length, 'post')}  ${_ago(posts.first.ts)}'),
      if (chats > 0) _dir('chats', many(chats, 'room')),
      if (forums > 0) _dir('forum', many(forums, 'forum')),
      if (_kinds(s) case final k when k.isNotEmpty) _dir('files', k.join(', ')),
      if (people.isNotEmpty) _dir('people', '${people.length} they follow or recommend'),
    ];
  }

  // ---- files ----

  static List<String> _kinds(XprsPersonSpace s) =>
      [for (final k in XprsPersonSpace.fileKinds) if (s.torrents(k).isNotEmpty) k];

  /// A name as the terminal shows it and hands it back.
  static String _plain(String s) =>
      TermShell.safe(s).trim().replaceAll(RegExp(r'\s+'), ' ').replaceAll('/', '-');

  /// The one of [all] called [name]: as it is written, else in any case.
  static T? _called<T>(Iterable<T> all, String name, String Function(T) of) =>
      all.where((x) => of(x) == name).firstOrNull ??
      all.where((x) => of(x).toLowerCase() == name.toLowerCase()).firstOrNull;

  /// The torrents of [kind] by the name of each, all asked at once; null for
  /// one that nobody in reach has.
  Future<Map<String, (String, SpaceFiles?)>> _torrents(XprsPersonSpace s, String kind) async {
    final ids = s.torrents(kind);
    final got = await Future.wait([for (final x in ids) s.files(x)]);
    final out = <String, (String, SpaceFiles?)>{};
    for (var i = 0; i < ids.length; i++) {
      final n = _plain(got[i]?.name ?? '');
      final taken = out.keys.any((k) => k.toLowerCase() == n.toLowerCase());
      out[n.isEmpty ? ids[i].toLowerCase() : taken ? '$n ${ids[i]}' : n] = (ids[i], got[i]);
    }
    return out;
  }

  /// The terminal speaks English, with no catalog of words loaded: `2.1 MB`.
  static String _size(int b) => b < 1024
      ? '$b B'
      : b < 1 << 20
          ? '${(b / 1024).toStringAsFixed(1)} KB'
          : b < 1 << 30
              ? '${(b / (1 << 20)).toStringAsFixed(1)} MB'
              : '${(b / (1 << 30)).toStringAsFixed(1)} GB';

  static String _count(int n) => '$n ${n == 1 ? 'file' : 'files'}';

  /// `files/photos/TORRENT/folder/...`
  Future<List<Map<String, dynamic>>?> _files(XprsPersonSpace s, List<String> path) async {
    final kinds = _kinds(s);
    if (path.isEmpty) {
      if (kinds.isEmpty) return null;
      return [
        for (final k in kinds)
          _dir(k, switch (s.torrents(k).length) { 1 => '1 folder', final n => '$n folders' })
      ];
    }
    final kind = path.first.toLowerCase();
    if (!kinds.contains(kind)) return null;
    final all = await _patiently(_torrents(s, kind));
    if (path.length == 1) {
      return [
        for (final MapEntry(key: name, value: (_, f)) in all.entries)
          _dir(name, f == null
              ? 'Nobody who has these files answers now'
              : '${_count(f.files.length)}  ${_size(f.bytes)}'
                  '${f.kept ? '  the device that has them does not answer now' : ''}')
      ];
    }
    final t = _called(all.entries, path[1], (e) => e.key)?.value.$2;
    if (t == null) return null;
    return _level(t, path.sublist(2));
  }

  /// What is directly in folder [path] of [t]; null when there is none.
  List<Map<String, dynamic>>? _level(SpaceFiles t, List<String> path) {
    final under = _under(t, path);
    if (under == null) return null;
    final folders = <String, (int, int)>{};
    final files = <Map<String, dynamic>>[];
    for (final f in under) {
      final at = f.path.split('/');
      final name = _plain(at[path.length]);
      if (at.length > path.length + 1) {
        final (n, b) = folders[name] ?? (0, 0);
        folders[name] = (n + 1, b + f.size);
        continue;
      }
      files.add({
        'name': name,
        'type': _kindOf(f),
        'info': [_size(f.size), if (f.about.isNotEmpty) _line(f.about)].join('  '),
      });
    }
    return [
      for (final MapEntry(key: n, value: (c, b)) in folders.entries)
        _dir(n, '${_count(c)}  ${_size(b)}'),
      ...files,
    ];
  }

  /// The files of [t] below [path]; null when there is no such folder.
  static List<SpaceFile>? _under(SpaceFiles t, List<String> path) {
    var l = t.files;
    for (var i = 0; i < path.length; i++) {
      final deeper = [for (final f in l) if (f.path.split('/').length > i + 1) f];
      final name = _called(deeper.map((f) => _plain(f.path.split('/')[i])), path[i], (x) => x);
      if (name == null) return null;
      l = [for (final f in deeper) if (_plain(f.path.split('/')[i]) == name) f];
    }
    return l;
  }

  static const Set<String> _texts = {
    'txt', 'text', 'md', 'markdown', 'rst', 'org', 'tex', 'csv', 'tsv', 'json', 'xml', 'yaml',
    'yml', 'toml', 'ini', 'conf', 'cfg', 'log', 'srt', 'vtt', 'html', 'htm', 'css', 'js', 'c',
    'h', 'cpp', 'py', 'sh', 'dart', 'java', 'go', 'rs', 'gpx', 'kml', 'adi', 'asc', 'nfo',
  };

  /// The most of a text that is read here.
  static const int textMax = 256 * 1024;

  static String _kindOf(SpaceFile f) => switch (MediaRef.classify(xprsFileExt(f.ref))) {
        MediaKind.image => 'picture',
        MediaKind.video => 'film',
        MediaKind.audio => 'sound',
        MediaKind.file => _texts.contains(xprsFileExt(f.ref)) ? 'text' : 'file',
      };

  /// A text itself; of any other file what it is and where it opens.
  Future<String?> _read(XprsPersonSpace s, List<String> path) async {
    if (path.length < 3 || !_kinds(s).contains(path.first.toLowerCase())) return null;
    final all = await _patiently(_torrents(s, path.first.toLowerCase()));
    final t = _called(all.entries, path[1], (e) => e.key)?.value.$2;
    if (t == null) return null;
    final dir = path.sublist(2, path.length - 1);
    final f = _called(
        (_under(t, dir) ?? const <SpaceFile>[])
            .where((f) => f.path.split('/').length == dir.length + 1),
        path.last,
        (f) => _plain(f.path.split('/').last));
    if (f == null) return null;
    String elsewhere(String why) => [
          '${_plain(f.path.split('/').last)}  ${_kindOf(f)}  ${_size(f.size)}',
          if (f.about.isNotEmpty) f.about,
          '$why You can open this folder in a browser: ${xprsWebLink(t.x6)}',
        ].join('\n');
    if (_kindOf(f) != 'text') return elsewhere('A terminal shows text only.');
    if (f.size > textMax) return elsewhere('This text is too long for a terminal.');
    final b = await _patiently(s.bytes(t, f, max: textMax));
    if (b == null) return 'Nobody who has this file answers now. Please try again later.';
    if (b.contains(0)) return elsewhere('A terminal shows text only.');
    return utf8.decode(b, allowMalformed: true);
  }

  /// `forum/NAME/TOPIC`; one forum alone shows its topics at once.
  Future<List<Map<String, dynamic>>?> _forum(XprsPersonSpace s, List<String> path) async {
    final all = [for (final r in await _patiently(s.rooms())) if (r.kind == 'forum') r];
    if (path.isEmpty) return [for (final r in all) _dir(r.name, r.about, type: 'forum')];
    final r = all.where((r) => r.name.toLowerCase() == path.first.toLowerCase()).firstOrNull;
    if (r == null || path.length > 1) return null;
    return [
      for (final t in await _patiently(s.topics(r)))
        {
          ..._dir(t.title, '${t.replies} ${t.replies == 1 ? 'answer' : 'answers'}  ${_ago(t.ts)}',
              type: 'topic', who: t.from),
          'room': 'forum|${s.call}|${r.call}|${t.id}',
        }
    ];
  }

  static String _line(String s) {
    final t = s
        .replaceAll(RegExp(r'^\s*#+\s*', multiLine: true), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return t.runes.length <= 80 ? t : '${String.fromCharCodes(t.runes.take(79))}\u2026';
  }

  /// [work], and a word when it takes a moment: other stations are asked.
  Future<T> _patiently<T>(Future<T> work) async {
    final t = Timer(const Duration(milliseconds: 1200), () {
      if (!_closed) onMessage?.call({'type': 'cli.print', 'text': 'Asking their archives.'});
    });
    try {
      return await work;
    } finally {
      t.cancel();
    }
  }

  Future<String?> _cat(List<String> path) async {
    var p = path;
    if (p.isNotEmpty && const {'available', 'cached'}.contains(p.first.toLowerCase())) p = p.sublist(1);
    while (p.length > 3 && p[1].toLowerCase() == 'people') {
      p = p.sublist(2);
    }
    if (p.length < 2) return null;
    final call = p.first.toUpperCase();
    if (xprsKindOf(call) != XprsKind.user) return null;
    final s = _space(call);
    await _patiently(s.read());
    if (p.length == 2 && p[1].toLowerCase() == 'about') {
      return [
        '${s.nick.isEmpty ? call : '${s.nick} ($call)'}',
        if (s.about.isNotEmpty) s.about,
        if (s.newest > 0) 'Last wrote ${_ago(s.newest)}.',
        s.holders.isEmpty
            ? 'They have not said where their words are kept.'
            : 'Their archives: ${s.holders.join(' ')}',
        if (s.home.isNotEmpty && s.shows('home')) '\n${s.home}',
      ].join('\n');
    }
    if (p[1].toLowerCase() == 'files') return _read(s, p.sublist(2));
    if (p.length == 3 && p[1].toLowerCase() == 'blog') {
      for (final x in s.posts) {
        if (x.title.toLowerCase() == p[2].toLowerCase()) return x.text;
      }
    }
    return null;
  }

  // ---- a place where things are said ----

  /// The one that is open: `status|X1|`, `chat|X1|X5`, `forum|X1|X5|topic`.
  String _open = '';

  /// The folder asked for last: whom `message` is for.
  String _where = '';
  List<SpaceLine> _lines = [];
  Timer? _again;

  Future<SpaceRoom?> _roomOf(XprsPersonSpace s, String x5) async =>
      (await s.rooms()).where((r) => r.call == x5).firstOrNull;

  Future<void> _enter(String id) async {
    _leave();
    _open = id;
    _lines = [];
    await _patiently(_load(quiet: true));
    if (id.startsWith('status')) return;
    // A room of this station tells what is said; another one is asked again
    // while somebody stands in it.
    me.listen(this, {'xprs.message'}, (_, row) {
      final x5 = _open.split('|').elementAtOrNull(2) ?? '';
      if (x5.isNotEmpty && '${row['to'] ?? row['d'] ?? ''}'.toUpperCase() == x5) unawaited(_load());
    });
    _again = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(_load()));
  }

  void _leave() {
    _again?.cancel();
    _again = null;
    me.unlisten(this);
    _open = '';
    _lines = [];
  }

  Future<void> _load({bool quiet = false}) async {
    final id = _open, part = id.split('|');
    if (part.length < 3) return;
    final s = _space(part[1]);
    final List<SpaceLine>? got;
    if (part[0] == 'status') {
      await s.read();
      got = s.updates;
    } else {
      final r = await _roomOf(s, part[2]);
      got = r == null ? null : await s.said(r, root: part.length > 3 ? part[3] : '');
    }
    if (_closed || _open != id) return;
    if (got == null) {
      if (quiet) _print('No archive of theirs answers now. Please try again later.');
      return;
    }
    for (final l in got) {
      final had = _lines.where((x) => x.id == l.id).firstOrNull;
      if (had != null && had.text == l.text) continue;
      _emit({
        'type': had == null ? 'ui.convo.msg' : 'ui.convo.edit',
        'id': id, 'mid': l.id, 'from': l.from, 'text': l.text, 'ts': l.ts,
        'parent': l.parent, 'edited': l.edited,
        'dir': l.from == me.call ? 'out' : 'in',
      });
    }
    _lines = got;
  }

  // ---- the commands ----

  static final RegExp _when =
      RegExp(r'^(?:(\d{4}-\d\d-\d\d)\s+)?(\d\d:\d\d(?::\d\d)?)(?:\s+(.*))?$', dotAll: true);

  static (String, String) _moment(int ts) {
    String two(int v) => '$v'.padLeft(2, '0');
    final t = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    return ('${t.year}-${two(t.month)}-${two(t.day)}',
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}');
  }

  static String _today() => _moment(DateTime.now().millisecondsSinceEpoch ~/ 1000).$1;

  /// What the time in [args] names here, and the words behind it.
  (SpaceLine, String)? _said(String args) {
    final m = _when.firstMatch(args.trim());
    if (m == null) {
      _print('Which one? Type its time like 13:23:59 or add the date like 2026-12-21 13:23:59. Tab shows them.');
      return null;
    }
    var hits = [for (final l in _lines) if (_moment(l.ts).$2.startsWith(m[2]!)) l];
    if (m[1] != null) {
      hits = [for (final l in hits) if (_moment(l.ts).$1 == m[1]) l];
    } else if (hits.length > 1) {
      final today = [for (final l in hits) if (_moment(l.ts).$1 == _today()) l];
      if (today.isNotEmpty) hits = today;
    }
    var rest = (m[3] ?? '').trim();
    if (hits.length > 1) {
      final named = [for (final l in hits) if (rest.toUpperCase().startsWith(l.from)) l];
      if (named.length == 1) {
        rest = rest.substring(named.single.from.length).trim();
        hits = named;
      }
    }
    if (hits.length == 1) return (hits.single, rest);
    if (hits.isEmpty) {
      _print('Nobody wrote anything here at that time.');
      return null;
    }
    _print('More than one message matches:');
    for (final l in hits) {
      final (d, t) = _moment(l.ts);
      _print('  $d $t ${l.from}  ${_line(l.text)}');
    }
    return null;
  }

  void _tab(String typed) => _emit({
        'type': 'cli.tab',
        'options': [
          for (final l in _lines.length > 30 ? _lines.sublist(_lines.length - 30) : _lines)
            if (_moment(l.ts) case (final d, final t))
              if ((d == _today() ? t : '$d $t') case final v when v.startsWith(typed))
                {'value': v, 'who': l.from, 'label': _line(l.text)}
        ],
      });

  Future<void> _run(String cmd, String args) async {
    switch (cmd) {
      case 'find':
        final q = args.trim().toLowerCase();
        if (q.isEmpty) return _print('Please add a name or a callsign. Example: find anna');
        final nick = {for (final n in XprsArchive.instance.names(limit: 2000)) n.call: n};
        final rows = [
          for (final n in nick.values)
            if (xprsKindOf(n.call) == XprsKind.user &&
                (n.call.toLowerCase().contains(q) ||
                    n.nick.replaceAll('-', ' ').toLowerCase().contains(q)))
              _personRow((call: n.call, ts: n.tsMs ~/ 1000, said: 0))
        ];
        return rows.isEmpty
            ? _print('Nobody matches.')
            : _emit({'type': 'cli.ls', 'rows': rows.take(40).toList()});
      case 'message':
        final to = _person();
        if (to.isEmpty) return _print('Please go to a person first. Example: cd /users/CALLSIGN');
        if (args.trim().isEmpty) return _print('Please add your text. Example: message hello');
        if (to == me.call) return _print('That is you.');
        final r = me.post({'to': to, 'text': args.trim(), 'want': 3});
        if (r.ok) _print('Sent to $to. The answer comes to your chat.');
        return;
      case 'like' || 'unlike':
        final l = _said(args)?.$1;
        if (l != null) await _react(l, cmd);
      case 'reply':
        final x = _said(args);
        if (x == null) return;
        if (x.$2.isEmpty) return _print('Please add your text. Example: reply 13:23:59 I agree');
        await _speak(x.$2, to: x.$1);
      case 'say':
        await _speak(args.trim());
    }
  }

  /// Whose place the reader stands in.
  String _person() {
    final open = _open.split('|');
    if (open.length > 1) return open[1];
    var call = '';
    for (final p in _where.split('/')) {
      if (xprsKindOf(p.toUpperCase()) == XprsKind.user) call = p.toUpperCase();
    }
    return call;
  }

  /// An update is answered and liked in public, under the reader's name, as in
  /// Status; one of the archives of whom it is for gets it at once.
  Future<void> _react(SpaceLine l, String what) async {
    final part = _open.split('|');
    if (part[0] != 'status') return _inRoom({'t': 'reaction', 'r': l.id, what == 'like' ? 'add' : 'remove': 'like'}, '');
    final r = me.post({'react': what, 'r': l.id, 'kind': 'status', 'scope': 'global'}, also: _leaveAt(part[1]));
    if (r.ok) {
      _emit({'type': 'ui.convo.react', 'id': _open, 'mid': l.id, 'from': me.call, 'remove': what != 'like'});
      _print(what == 'like' ? 'They see that you like it.' : 'Taken back.');
    }
  }

  Future<void> _speak(String text, {SpaceLine? to}) async {
    final part = _open.split('|');
    if (part.length < 3 || text.isEmpty) return;
    if (part[0] == 'status') {
      if (to == null) return;
      final r = me.post({'text': text, 'r': to.id, 'kind': 'status'}, also: _leaveAt(part[1]));
      if (r.ok) _print('Your answer is published in Status.');
      return;
    }
    if (part[0] == 'forum') return _inRoom({'t': 'blog', 'r': to?.id ?? part[3]}, text);
    return _inRoom({'t': 'message', 'r': to?.id}, text);
  }

  /// What a person says about somebody's words, handed to an archive of theirs.
  void Function(List<String> wires)? _leaveAt(String call) {
    final s = _space(call);
    if (s.from.isEmpty || me.archives.copies.isHere(s.from)) return null;
    return (wires) => unawaited(s.hand(s.from, wires).catchError((Object _) => null));
  }

  Future<void> _inRoom(Map<String, String?> what, String text) async {
    final part = _open.split('|');
    final s = _space(part[1]);
    final room = await _roomOf(s, part[2]);
    if (room == null) return _print('No archive of theirs answers now. Please try again later.');
    final words = text.isNotEmpty;
    if (words && me.wait > 0) {
      return _print('You can send one message per minute. Please wait ${me.wait} seconds.');
    }
    final built = xprsBuildDirect(
        head: XprsPacket.of({
          't': what['t'], 'f': me.call, 'd': room.call, 'ts': xprsNowTs(),
          for (final e in what.entries) if (e.key != 't' && e.value != null) e.key: e.value,
        }),
        text: text,
        private: false,
        signingKey: me.key);
    if (!built.ok) return _print('Your message is too long.');
    final wires = [for (final p in built.packets) p.encode()];
    final id = xprsIdentifier(built.rejoined ?? built.packets.first);
    // Its station, else any other archive of theirs that keeps the room.
    var answer = await _patiently(s.hand(room.station, wires));
    for (final a in s.holders) {
      if (answer != null) break;
      if (a != room.station) answer = await s.hand(a, wires);
    }
    if (answer == null || answer.status >= 300) {
      final why = answer?.json['error'];
      return _print(why == null
          ? 'Your message was not sent. No archive of theirs answers now.'
          : 'Your message was not sent: $why');
    }
    if (words) me.noteSaid();
    // The writer's own archives remember it too.
    unawaited(me.archives.copies.said(wires));
    if (!words) {
      _emit({'type': 'ui.convo.react', 'id': _open, 'mid': what['r'], 'from': me.call, 'remove': what['add'] == null});
      return;
    }
    final l = SpaceLine(id, me.call, text, DateTime.now().millisecondsSinceEpoch ~/ 1000,
        parent: what['t'] == 'blog' && what['r'] == part.elementAtOrNull(3) ? '' : what['r'] ?? '');
    _lines = [..._lines, l];
    _emit({
      'type': 'ui.convo.msg', 'id': _open, 'mid': id, 'from': me.call, 'text': text,
      'ts': l.ts, 'parent': l.parent, 'dir': 'out',
    });
  }
}
