/*
 * TorrentTwin -- one list of torrents in two programs of one person: the one
 * with a window, and the keeper of the `xprs` command
 * (app/docs/plan-torrents-terminal.md 9). Each keeps its own store, its own key
 * and its own downloads, as before. While both run, each tells the other what
 * it has, shows that beside its own, and hands on what is asked of it.
 *
 * A torrent that both have is shown once, as the window has it; a file both
 * want is loaded by the window, and the other takes it from the disk after
 * that. When one of them goes, by itself or killed, the other goes on with what
 * is its own.
 *
 * What is said, one JSON object each, over whatever joins the two ([link]):
 *   {row, own?} {cut}        a torrent as the list has it; it is gone
 *   {load} {over}            a download, and one that is no longer here
 *   {ready}                  that was all of it; from here on changes
 *   {ask, req, at?} {ans, value}   a request of a wapp for the other one, from
 *                            somebody in the folder at[0], and its answer
 *   {show, type, n, for} {shown, why}   a file or an address, for a program at
 *                            the screen of whoever asked
 *   {claim} {claimed}        the window loads this file now
 */
import 'dart:async';
import 'dart:convert';

import '../../platform/core_host.dart';
import '../log_service.dart';
import 'collection_ref.dart' show TorrentRef;
import 'collection_shelf_io.dart';
import 'hal_collections_io.dart';
import 'torrent_desk_io.dart';
import 'torrent_downloads_io.dart';

class TorrentTwin {
  TorrentTwin({XprsCollectionShelf? shelf, TorrentDownloads? downloads})
      : _shelf = shelf ?? XprsCollectionShelf.instance,
        _mine = downloads ?? TorrentDownloads.instance;
  static TorrentTwin instance = TorrentTwin();

  final XprsCollectionShelf _shelf;
  final TorrentDownloads _mine;

  /// Is this the program with the window? It goes first where both have one.
  bool window = false;

  /// The torrents for somebody at a terminal, as this program has them.
  TorrentDesk Function(String cwd, String home, TorrentShow show)? deskFor;

  void Function(Map<String, Object?> m)? _send;
  bool get linked => _send != null;

  /// How long one waits for the other before it loads a file by itself.
  static Duration patience = const Duration(seconds: 10);

  /// The longest thing said at once (torrent_talk.dart kKeeperLine).
  static const int mostSaid = 900000;

  // ── What the other has ───────────────────────────────────────────────────

  final Map<String, Map<String, Object?>> _rows = {};
  final Map<String, Map<String, Object?>> _own = {};
  final Map<String, TorrentDownload> _loads = {};
  final Map<String, Map<String, Object?>> _views = {};
  final Set<String> _claimed = {};

  final StreamController<TorrentDownload> _changes = StreamController.broadcast();

  /// A download of the other moved.
  Stream<TorrentDownload> get changes => _changes.stream;

  Completer<void> _gone = Completer<void>()..complete();

  /// The other one has gone.
  Future<void> get whenGone => _gone.future;

  Iterable<Map<String, Object?>> get _theirRows =>
      _rows.values.where((r) => r['role'] != 'looked');

  /// How many torrents the other has.
  int get count => _theirRows.length;

  bool _has(String id) => _theirRows.any((r) => r['id'] == id);
  bool _here(String id) => _shelf.list().any((r) => r.id == id && r.role != 'looked');

  /// Is torrent [id] the business of the other one?
  bool theirs(String id) => linked && _has(id) && !(window && _here(id));
  bool _theirFile(String sha) =>
      linked && _loads.containsKey(sha) && !(window && _mine.byHash(sha) != null);

  String nameOf(String id) =>
      '${_theirRows.where((r) => r['id'] == id).firstOrNull?['name'] ?? id}';

  /// The torrents of the other that are not among ours, as [ShelfRow.toJson].
  List<Map<String, Object?>> get rows {
    if (!linked) return const [];
    final here = window ? {for (final r in _shelf.list()) if (r.role != 'looked') r.id} : const <String>{};
    return [for (final r in _theirRows) if (!here.contains(r['id'])) r];
  }

  Iterable<TorrentDownload> get loads => _loads.values;
  TorrentDownload? load(String sha) => _loads[sha];

  /// The downloads of the other below [path] of torrent [x6].
  List<TorrentDownload> filesOf(String x6, String path) => {
        for (final d in _loads.values)
          for (final at in [
            if (d.x6 == x6) d.renamed ?? d.path,
            for (final a in d.also) if (a.x6 == x6) a.path,
          ])
            if (path.isEmpty || at == path || at.startsWith('$path/')) d
      }.toList();

  // ── Together ─────────────────────────────────────────────────────────────

  Completer<void>? _settling;

  /// The other one runs and is about to be here: nothing is loaded before it
  /// said what it has, for a while.
  void expect() {
    final c = _settling = Completer<void>();
    Timer(patience, () {
      if (!c.isCompleted) c.complete();
    });
  }

  void settle() {
    final c = _settling;
    if (c != null && !c.isCompleted) c.complete();
  }

  /// From now on the downloads of this program take turns with the other.
  void attach() {
    _mine
      ..before = _before
      ..othersFirst = _othersFirst
      ..wholeThere = (sha) {
        final d = _loads[sha];
        return d != null && d.state == TorrentState.done ? d.file : null;
      };
  }

  bool _othersFirst(String sha) =>
      !window && linked && (_claimed.contains(sha) || (_loads[sha] != null && _loads[sha]!.state != TorrentState.done));

  final Map<String, Completer<void>> _claims = {};
  Future<void> _before(String sha) async {
    await _settling?.future;
    if (!window || !linked) return;
    final c = _claims[sha] ??= Completer<void>();
    _say({'claim': sha});
    await c.future.timeout(patience, onTimeout: () {
      LogService.instance.add('torrents: the other program did not answer for ${sha.substring(0, 8)}');
    });
    _claims.remove(sha);
  }

  final List<StreamSubscription<Object?>> _subs = [];
  final Map<String, String> _sent = {};
  Timer? _rowsSoon, _toldSoon;
  bool _open = false;

  /// What this program has is read: the other may know of it.
  void opened() {
    _open = true;
    if (linked) unawaited(_tellAll());
  }

  /// The other one is there; [send] says something to it, [said] hears it.
  void link(void Function(Map<String, Object?> m) send) {
    if (linked) gone();
    _send = send;
    _gone = Completer<void>();
    _sent.clear();
    _subs
      ..add(_mine.changes.listen(_tellLoad))
      ..add(_shelf.listChanges.listen((_) => _tellRowsSoon()))
      ..add(_shelf.jobChanges.listen((_) => _tellRowsSoon()));
    if (_open) unawaited(_tellAll());
  }

  /// It has gone: nothing of it is shown, and what it had claimed is free.
  void gone() {
    if (!linked) return;
    _send = null;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _rowsSoon?.cancel();
    _rowsSoon = null;
    _rows.clear();
    _own.clear();
    _loads.clear();
    _views.clear();
    _claimed.clear();
    for (final c in [..._asks.values]) {
      c.answer.complete({'error': 'the program that manages your torrents was closed'});
    }
    _asks.clear();
    for (final c in _shows.values) {
      c.complete('The other program has ended');
    }
    for (final c in _claims.values) {
      if (!c.isCompleted) c.complete();
    }
    _claims.clear();
    _shows.clear();
    settle();
    _gone.complete();
    _mine.goOn();
    _listMoved();
  }

  void _say(Map<String, Object?> m) => _send?.call(m);

  // ── Telling what is here ─────────────────────────────────────────────────

  Future<void> _tellAll() async {
    var n = 0;
    final to = _send;
    for (final d in _mine.all) {
      if (!identical(to, _send)) return;
      _tellLoad(d);
      // Thousands of files: the thread that draws has its turn in between.
      if (++n % 100 == 0) await Future<void>.delayed(Duration.zero);
    }
    _tellRows();
    _say({'ready': true});
  }

  void _tellLoad(TorrentDownload d) {
    _say(identical(_mine.byHash(d.shaHex), d) ? {'load': d.view()} : {'over': d.shaHex});
    if (d.over) _tellRowsSoon(); // how much of its torrent is here changed
  }

  void _tellRowsSoon() => _rowsSoon ??= Timer(const Duration(milliseconds: 250), () {
        _rowsSoon = null;
        _tellRows();
      });

  void _tellRows() {
    final now = <String>{};
    for (final r in _shelf.list()) {
      if (r.id.isEmpty) continue; // its key comes in a moment
      final key = '${r.id}|${r.prefix}';
      now.add(key);
      final m = {
        'row': {
          ...r.toJson(),
          if (r.path == null) 'nolist': true,
          if (_shelf.hereAnyway(r.id) case final n when n > 0) 'anyway': n,
        },
        if (r.role == 'own')
          'own': {
            'submissions': _shelf.submissions(r.id),
            'moderators': _shelf.moderators(r.id),
            'members': _shelf.members(r.id),
            'sources': _shelf.sources(r.id),
          },
      };
      final text = jsonEncode(m);
      if (_sent[key] == text) continue;
      _sent[key] = text;
      _say(m);
    }
    for (final key in _sent.keys.where((k) => !now.contains(k)).toList()) {
      _sent.remove(key);
      _say({'cut': key});
    }
  }

  // ── Hearing what the other says ──────────────────────────────────────────

  void said(Map<String, Object?> m) {
    if (!linked) return;
    if (m['row'] case final Map r) {
      final key = '${r['id']}|${r['prefix'] ?? ''}';
      _rows[key] = r.cast<String, Object?>();
      if (m['own'] case final Map o) _own['${r['id']}'] = o.cast<String, Object?>();
      return _listMoved();
    }
    if (m['cut'] case final String key) {
      _rows.remove(key);
      _own.remove(key.split('|').first);
      return _listMoved();
    }
    if (m['load'] case final Map j) return _loaded(j.cast<String, Object?>());
    if (m['over'] case final String sha) {
      _views.remove(sha);
      _claimed.remove(sha);
      final d = _loads.remove(sha);
      if (d == null) return;
      _changes.add(d);
      _mine.goOn();
      return _listMoved();
    }
    if (m['ready'] == true) {
      settle();
      _mine.goOn();
      return;
    }
    if (m['claim'] case final String sha) {
      _claimed.add(sha);
      unawaited(_mine.letGo(sha).whenComplete(() => _say({'claimed': sha})));
      return;
    }
    if (m['claimed'] case final String sha) {
      final c = _claims.remove(sha);
      if (c != null && !c.isCompleted) c.complete();
      return;
    }
    if (m case {'ask': final int n, 'req': final Map req}) {
      unawaited(_asked(n, req.cast<String, dynamic>(), m['at'] as List?));
      return;
    }
    if (m['ans'] case final int n) {
      _asks.remove(n)?.answer.complete(switch (m['value']) {
        final Map v => v.cast<String, Object?>(),
        final v => {'value': v},
      });
      return;
    }
    if (m case {'show': final String what, 'n': final int n}) {
      unawaited(_showHere(what, '${m['type'] ?? ''}', _asks[m['for']]?.desk)
          .catchError((Object e) => '$e')
          .then((why) => _say({'shown': n, 'why': why})));
      return;
    }
    if (m['shown'] case final int n) _shows.remove(n)?.complete('${m['why'] ?? ''}');
  }

  void _loaded(Map<String, Object?> j) {
    final now = TorrentDownload.fromJson(j);
    if (now == null) return;
    final sha = now.shaHex;
    final state = TorrentState.values.where((s) => s.name == j['state']).firstOrNull ?? TorrentState.waiting;
    // The one a command waits for stays the same object.
    final d = (_loads[sha] ??= now)
      ..x6 = now.x6
      ..name = now.name
      ..path = now.path
      ..file = now.file
      ..renamed = now.renamed
      ..also = now.also
      ..have = now.have
      ..hosted = now.hosted
      ..door = now.door
      ..state = state
      ..error = j['error'] as String?
      ..speed = (j['speed'] as num?)?.toInt() ?? 0
      ..told = [
        for (final s in (j['sources'] as List? ?? const []))
          if (s is Map && s['connected'] == true) (who: '${s['who']}', direct: s['direct'] == true)
      ];
    d.waitsFor(j['wait'] as String?, '${j['who'] ?? ''}');
    _views[sha] = j;
    _claimed.remove(sha);
    if (state == TorrentState.done) {
      _mine.goOn();
    } else if (!window) {
      unawaited(_mine.letGo(sha));
    }
    _changes.add(d);
    _shelf.publish(XprsCollectionShelf.changedTopic, jsonEncode({
      'download': sha,
      'id': d.x6,
      'path': d.path,
      'state': state.name,
      'have': d.have,
      'size': d.size,
    }));
  }

  void _listMoved() => _toldSoon ??= Timer(const Duration(milliseconds: 250), () {
        _toldSoon = null;
        _shelf.publish(XprsCollectionShelf.changedTopic,
            jsonEncode({'list': _shelf.list().length + rows.length}));
      });

  // ── Asked for the other one ──────────────────────────────────────────────

  /// Requests with a torrent or a file in them that are not about one here.
  static const Set<String> _always = {
    'result', 'caps', 'stats', 'place', 'sharing', 'give', 'create', 'find', 'likeness', 'rows',
  };

  /// What is done in both programs where both have it: one would go on with
  /// what the person stopped or took away.
  static const Set<String> _inBoth = {
    'download_pause', 'download_resume', 'download_remove', 'hold', 'drop', 'unfollow', 'forget',
  };

  /// Answers [req] with what both have, or hands it to the other one; null: it
  /// is about something here.
  ({int code, Object? value})? route(Map<String, dynamic> req, TorrentDesk? desk) {
    if (!linked) return null;
    String s(String k) => (req[k] ?? '').toString();
    final op = s('op');
    if (_always.contains(op)) return null;
    var id = s('id');
    final sha = s('sha').toLowerCase();
    switch (op) {
      case 'list':
        return (code: 0, value: [
          for (final r in _shelf.list()) if (!theirs(r.id)) r.toJson(),
          ...rows,
        ]);
      case 'downloads':
        bool of(String x6) => id.isEmpty || id == x6;
        final here = window ? {for (final d in _mine.all) d.shaHex} : const <String>{};
        return (code: 0, value: [
          for (final d in _mine.all) if (of(d.x6) && (window || !_loads.containsKey(d.shaHex))) d.view(),
          for (final d in _loads.values) if (of(d.x6) && !here.contains(d.shaHex)) _views[d.shaHex],
        ]);
      case 'read':
        final r = _shelf.readRef(s('ref'));
        final x6 = '${r?['x6'] ?? ''}';
        if (r == null || !theirs(x6)) return null;
        final own = _theirRows.any((t) => t['id'] == x6 && t['role'] == 'own');
        return (code: 0, value: {...r, 'here': own ? 'own' : 'followed'});
      case 'look':
        id = TorrentDesk.refOf(s('ref'))?.x6 ?? '';
    }
    final file = op.startsWith('download_');
    final away = file ? _theirFile(sha) : id.isNotEmpty && theirs(id);
    if (_inBoth.contains(op) &&
        (file ? _loads.containsKey(sha) && _mine.byHash(sha) != null : _has(id) && _here(id))) {
      final quiet = {...req, 'req': 'twin'};
      if (!away) {
        _say({'ask': 0, 'req': quiet, if (desk != null) 'at': [desk.cwd, desk.home]});
        return null;
      }
      halCollectionsRequest(quiet, desk: desk, local: true);
    }
    if (!away) return null;
    switch (op) {
      // Answered at once, from what the other said of its own ones.
      case 'submissions' || 'moderators' || 'sources':
        return (code: 0, value: _own[id]?[op] ?? const []);
      case 'members':
        return (code: 0, value: _own[id]?[op] ?? const {'members': [], 'asked': []});
      case 'hold':
        final on = s('on') == 'true';
        final n = filesOf(id, s('path')).where((f) => TorrentDesk.movedBy(f, on: on)).length;
        _say({'ask': 0, 'req': req, 'at': [desk?.cwd ?? '/', desk?.home ?? '/']});
        return (code: 0, value: {'files': n});
    }
    final tag = s('req');
    if (tag.isEmpty) {
      _say({'ask': 0, 'req': req, if (desk != null) 'at': [desk.cwd, desk.home]});
    } else {
      unawaited(_shelf.answerLater(tag, () => ask(req, desk: desk)));
    }
    return (code: 0, value: null);
  }

  final Map<int, ({Completer<Map<String, Object?>> answer, TorrentDesk? desk})> _asks = {};
  int _n = 0;

  /// The answer of the other one to [req]; a refusal is a [StateError].
  Future<Map<String, Object?>> ask(Map<String, dynamic> req, {TorrentDesk? desk}) async {
    if (!linked) throw StateError('the program that manages your torrents was closed');
    final n = ++_n;
    final c = Completer<Map<String, Object?>>();
    _asks[n] = (answer: c, desk: desk);
    _say({'ask': n, 'req': req, if (desk != null) 'at': [desk.cwd, desk.home]});
    final a = await c.future;
    if (a['error'] case final e?) throw StateError('$e');
    return a;
  }

  /// The other one asks for [req]; 0: it waits for no answer.
  Future<void> _asked(int n, Map<String, dynamic> req, List<Object?>? at) async {
    Future<String> show(String what, {String type = ''}) => _showThere(n, what, type);
    final TorrentDesk? desk =
        at == null || at.length != 2 ? null : (deskFor ?? _plainDesk)('${at[0]}', '${at[1]}', show);
    if (n == 0) {
      halCollectionsRequest({...req, 'req': 'twin'}, desk: desk, show: show, local: true);
      return;
    }
    Object? value;
    try {
      value = await _shelf.answerTo((q) {
        final r = halCollectionsRequest({...req, 'req': q}, desk: desk, show: show, local: true);
        if (r.value == null && r.code >= 0) return; // it answers later
        unawaited(_shelf.answerLater(
            q, () async => r.value ?? (throw StateError('operation not available'))));
      });
      if (jsonEncode(value).length > mostSaid) throw StateError('the response is too large');
    } on StateError catch (e) {
      value = {'error': e.message};
    }
    _say({'ans': n, 'value': value});
  }

  /// The program with the window at somebody's terminal: what it gives to
  /// others and where it keeps things is set in the window.
  static TorrentDesk _plainDesk(String cwd, String home, TorrentShow show) => TorrentDesk(
      cwd: cwd,
      home: home,
      show: show,
      allHere: true,
      shared: () => const {},
      share: (_, _) {},
      place: ({to = '', move, each}) => throw StateError('change this setting in the app'));

  // ── Shown to whoever asked ───────────────────────────────────────────────

  final Map<int, Completer<String>> _shows = {};
  Future<String> _showThere(int asked, String what, String type) {
    if (!linked) return Future.value('The other program has ended');
    final n = ++_n;
    final c = _shows[n] = Completer<String>();
    _say({'show': what, 'type': type, 'n': n, 'for': asked});
    return c.future.timeout(const Duration(seconds: 30), onTimeout: () {
      _shows.remove(n);
      return 'No response from the program';
    });
  }

  static Future<String> _showHere(String what, String type, TorrentDesk? desk) async {
    if (desk?.show case final show?) return show(what, type: type);
    final url = Uri.tryParse(what);
    final ok = type.isEmpty
        ? await CoreHost.openFile(what)
        : await CoreHost.play(url != null && url.hasScheme ? url : Uri.file(what),
            name: what.split('/').last, type: type);
    return ok ? '' : 'Nothing here opens it';
  }

  /// The reference `look` takes, for torrent [x6].
  static String refOf(String x6, {String key = '', List<String> names = const [], String version = ''}) =>
      TorrentRef(x6, key: key, names: names, version: version).address;
}
