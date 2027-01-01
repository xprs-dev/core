/*
 * TorrentDesk -- the torrents of this computer as somebody at a terminal has
 * them: what is here and how far, a torrent looked into before it is wanted,
 * all files of one stopped or gone at once, and folders named as people type
 * them. On a phone the wapp puts these together from its screens; in a
 * terminal there is one line for each.
 *
 * It decides nothing of its own: the shelf, the follows and the downloads do.
 * What only the program behind it can answer (where torrents are kept, what is
 * shared on when nobody types, a program that shows a file) is injected.
 */
import 'dart:async';
import 'dart:io';

import '../../util/typed_path.dart';
import '../reticulum/rns_service.dart';
import 'collection_follow_io.dart';
import 'collection_ref.dart';
import 'collection_shelf_io.dart';
import 'torrent_downloads_io.dart';
import 'torrent_play_io.dart' show playTypeOf;
import 'torrent_search_io.dart' show TorrentFound;
import 'torrent_twin_io.dart';
import 'torrent_vault_io.dart';

/// Shows [what], a file or an address on this computer, with a program of the
/// person at the terminal; [type] when it is to be played (`video/mp4`). Answers
/// '' once one has it, else why not.
typedef TorrentShow = Future<String> Function(String what, {String type});

class TorrentDesk {
  TorrentDesk({
    required this.cwd,
    required this.home,
    required this.shared,
    required this.share,
    required this.place,
    this.inOrder,
    this.show,
    this.allHere = false,
    Future<bool> Function()? online,
  }) : online = online ?? (() async => RnsService.instance.isUp);

  /// Where the person is on their disk, and whose `~` it is.
  final String cwd, home;

  /// The torrents that are given to others also when nobody types.
  final Set<String> Function() shared;
  final void Function(String x6, bool on) share;

  /// Where torrents are kept: told, changed ([to]), and what lies elsewhere
  /// moved there ([move]; null asks how much that is).
  final Future<Map<String, Object?>> Function({String to, bool? move, void Function(int left)? each}) place;
  final Future<bool> Function() online;

  /// Puts the torrents that are here in the order they came, the newest last;
  /// null: as the shelf has them.
  final List<String> Function(List<String> here)? inOrder;

  /// Does what was taken for others count as here too? The program with the
  /// window takes the files of what it follows without being asked.
  final bool allHere;

  /// Null: there is nobody at a screen.
  final TorrentShow? show;

  XprsCollectionShelf get _shelf => XprsCollectionShelf.instance;
  XprsCollectionFollows get _follows => XprsCollectionFollows.instance;
  TorrentDownloads get _loads => TorrentDownloads.instance;

  String pathOf(String typed) => typedPath(typed, home: home, cwd: cwd);

  /// The file on this computer that somebody means with [typed]; null: none.
  Future<String?> fileOf(String typed) async {
    if (typed.isEmpty || typed.contains('\n')) return null;
    final p = pathOf(typed);
    return await File(p).exists() ? p : null;
  }

  CollectionFollow? _row(String x6) =>
      _follows.follows.where((f) => f.id == x6 && f.prefix.isEmpty).firstOrNull;

  bool _isOwn(String x6) => _shelf.list().any((r) => r.id == x6 && r.role == 'own');

  // ── What is here ─────────────────────────────────────────────────────────

  /// One line for each torrent that is wanted here, in the order they came.
  List<Map<String, Object?>> rows() {
    final all = _rows();
    final order = inOrder?.call([for (final r in all) '${r['id']}']);
    if (order == null) return all;
    final by = {for (final r in all) '${r['id']}': r};
    return [for (final id in order) ?by[id]];
  }

  /// Ours, and those of the other program of this person while it runs.
  List<Map<String, Object?>> _rows() {
    final twin = TorrentTwin.instance;
    final on = shared();
    return [
      ..._rowsOf([
        for (final r in _shelf.list())
          if (!twin.theirs(r.id))
            {
              ...r.toJson(),
              if (r.path == null) 'nolist': true,
              // Packed into archives, or here with another torrent.
              if (_shelf.hereAnyway(r.id) case final n when n > 0) 'anyway': n,
            }
      ], _loads.all, (r) => on.contains(r['id'])),
      // The program with the window gives what it has while it runs.
      ..._rowsOf(twin.rows, twin.loads, (r) => r['role'] == 'own' || r['role'] == 'kept', all: true),
    ];
  }

  static List<Map<String, Object?>> _rowsOf(Iterable<Map<String, Object?>> list,
      Iterable<TorrentDownload> loads, bool Function(Map<String, Object?> row) on,
      {bool all = false}) {
    final sums = <String, TorrentSum>{};
    for (final d in loads) {
      if (d.hosted && !all) continue;
      (sums[d.x6] ??= TorrentSum()).add(d);
      for (final a in d.also) {
        (sums[a.x6] ??= TorrentSum()).add(d);
      }
    }
    return [
      for (final r in list)
        if (r['id'] != '' && (r['role'] != 'looked' || sums.containsKey(r['id'])))
          {
            'id': r['id'],
            'name': r['name'] == '' ? r['id'] : r['name'],
            'role': r['role'],
            'bytes': r['bytes'] ?? 0,
            'files': r['files'],
            'mode': r['mode'],
            'check': ?r['check'],
            if (r['private'] == true) 'private': true,
            'for': ?r['keptFor'],
            // One that is shared with us is given to nobody from here.
            if ((r['private'] != true || r['role'] == 'own') && on(r)) 'shared': true,
            if (r['nolist'] == true) 'list': false,
            if (r['job'] case final Map job) ...{
              'state': 'reading',
              'done': job['done'] ?? 0,
              'of': job['files'] ?? 0,
            } else if (r['role'] == 'own')
              'state': 'own'
            else
              ...((sums[r['id']] ?? TorrentSum())..more((r['anyway'] as num?)?.toInt() ?? 0))
                  .view((r['files'] as num?)?.toInt() ?? 0),
          },
    ];
  }

  /// How much of each folder of [level] (at [prefix] of torrent [x6]) is here.
  void weigh(String x6, String prefix, Map<String, Object?> level) {
    final p = prefix.isEmpty ? '' : '$prefix/';
    final here = <String, int>{};
    for (final (:d, path: at) in _loads.placesOf(x6)) {
      if ((d.hosted && !allHere) || d.have == 0 || !at.startsWith(p)) continue;
      final cut = at.indexOf('/', p.length);
      if (cut < 0) continue;
      final f = at.substring(p.length, cut);
      here[f] = (here[f] ?? 0) + d.have;
    }
    for (final f in (level['folders'] as List? ?? const [])) {
      if (f is! Map) continue;
      final n = (here[f['name']] ?? 0) + TorrentVault.instance.weight(x6, '$p${f['name']}/');
      if (n > 0) f['have'] = n;
    }
    // Where a file that is here lies, to open it with something else.
    for (final f in (level['files'] as List? ?? const [])) {
      final sha = f is Map && f['dl'] is Map ? (f['dl'] as Map)['sha'] : null;
      final d = sha == null ? null : _loads.byHash('$sha');
      if (d?.state == TorrentState.done) (f as Map)['at'] = d!.file;
    }
  }

  /// How long after the first hits a search is answered with what there is: one
  /// archive that is gone does not keep the others' answers waiting.
  static Duration hitsWithin = const Duration(seconds: 4);

  /// Torrents and files by words, or who has a file of this computer.
  Future<Map<String, Object?>> find(String q) async {
    if (!await online()) throw StateError('no Reticulum hub answers. Is this computer online');
    final file = await fileOf(q);
    if (file != null) return _shelf.lookForFile(file);
    final early = Completer<Map<String, Object?>>();
    var hits = const <TorrentFound>[];
    Timer? soon;
    final all = _shelf.lookFor(q, (l) {
      hits = l;
      if (l.isEmpty) return;
      soon ??= Timer(hitsWithin, () {
        early.complete({'rows': [for (final f in hits.take(XprsCollectionShelf.pageMax)) f.toJson()], 'answered': 1});
      });
    });
    try {
      return await Future.any([all, early.future]);
    } finally {
      soon?.cancel();
    }
  }

  // ── A torrent that is not here ───────────────────────────────────────────

  /// How long to look for a torrent nobody answers for, and how long whoever
  /// has one that is here may take to say that it has grown.
  static Duration findWithin = const Duration(minutes: 5);

  /// When a list that nobody gives openly is asked for at the door of whoever
  /// has it (a private one), and how often again.
  static Duration knockAfter = const Duration(seconds: 6);
  static Duration newsWithin = const Duration(seconds: 20);

  /// The list of torrent [x6], from here or from whoever has it; it is only
  /// looked at until somebody wants it. False when the list is the one from
  /// before, and nobody could be asked for a newer one. [until]: given up.
  Future<bool> look(String x6, {String key = '', Future<void>? until, Duration? news}) async {
    final stop = until ?? Completer<void>().future;
    var stopped = false;
    unawaited(stop.then((_) => stopped = true));
    bool here() => _shelf.pathOf(x6) != null;
    final had = here();
    // One of our own.
    if (had && _row(x6) == null) return true;
    // Another one of the same short name was looked at here before: the one
    // asked for now takes over. One that is wanted here is not lost for it.
    if (_row(x6) case final f? when key.isNotEmpty && f.admin != null && f.admin != key && f.looked) {
      await _shelf.unfollow(f.key);
    }
    final f = _row(x6);
    if (f == null || f.looked || (key.isNotEmpty && !f.pinned)) {
      await _follows.follow(x6, '', key: key, looked: f?.looked ?? true);
    } else if (!had) {
      unawaited(_follows.askNow('$x6|'));
    }
    var fresh = true;
    if (had) {
      // It may have grown since: whoever has it is asked, for a moment.
      fresh = await Future.any<bool>([
        _follows.catalogNow(_row(x6)!),
        stop.then((_) => false),
        Future<bool>.delayed(news ?? newsWithin, () => false),
      ]);
    } else {
      final came = Completer<void>();
      final sub = _shelf.listChanges.listen((_) {
        if (here() && !came.isCompleted) came.complete();
      });
      Timer? door;
      void knock() {
        unawaited(_follows.knock('$x6|'));
        door = Timer(knockAfter * 4, knock); // while somebody waits here for it
      }

      door = Timer(knockAfter, knock);
      // Told no there: who gives it openly has some more time to say so.
      final shut = Completer<void>();
      Timer? soon;
      final said = _follows.changes.listen((f) {
        if (f.id == x6 && f.refused && f.check == 'closed') {
          soon ??= Timer(knockAfter * 5, shut.complete);
        }
      });
      try {
        if (!here()) {
          await Future.any([came.future, shut.future, stop]).timeout(findWithin, onTimeout: () {});
        }
      } finally {
        door?.cancel();
        soon?.cancel();
        await said.cancel();
        await sub.cancel();
      }
    }
    if (!here()) {
      final f = _row(x6);
      throw StateError(stopped
          ? 'stopped'
          : f != null && f.refused && f.check == 'closed'
              ? '$x6 is private, or nobody gives it now. Whoever shares it sees that you '
                  'asked, as ${_follows.self()}, and can let you in'
              : 'nobody who has $x6 was found in ${findWithin.inMinutes} minutes');
    }
    final now = _row(x6);
    if (now != null && now.disputed) {
      throw StateError('two torrents go by the short name $x6. Give the whole '
          'address of the one you want:\n  ${torrentAddressOf(now.admin!)}  '
          '(${_shelf.nameOf(x6)})\n  ${torrentAddressOf(now.rival!)}\n');
    }
    return fresh;
  }

  /// The path in torrent [x6] that a reference names.
  Future<String> placeIn(String x6, {List<String> names = const [], String version = ''}) async {
    if (names.isEmpty && version.isEmpty) return '';
    final ref = TorrentRef(x6, names: names, version: version);
    final r = await _shelf.answerTo((q) => _shelf.resolve(q, x6, '$ref'));
    if (r['whole'] == false) {
      throw StateError('$ref is not in ${_shelf.nameOf(x6)}: only '
          '"${r['path']}" of it was found');
    }
    return '${r['path'] ?? ''}'.replaceFirst(RegExp(r'/+$'), '');
  }

  /// What a person gave as an address, looked into: `{id, path, name}`.
  Future<Map<String, Object?>> lookInto(String text) async {
    final r = refOf(text);
    if (r == null) throw StateError('$text is not the address of a torrent');
    if (!await online()) throw StateError('no Reticulum hub answers. Is this computer online');
    await look(r.x6, key: r.key);
    return {
      'id': r.x6,
      'path': await placeIn(r.x6, names: r.names, version: r.version),
      'name': _shelf.nameOf(r.x6),
    };
  }

  /// A reference as people have it: the address, `@X6ABCD/Films`, or the short
  /// name alone.
  static TorrentRef? refOf(String text) {
    final s = text.trim();
    return parseTorrentRef(s) ??
        parseTorrentRef('@${s.replaceFirst(RegExp(r'^(xprs://|@)', caseSensitive: false), '').toUpperCase()}');
  }

  /// Offers the file [from] of this computer to torrent [x6] of somebody else,
  /// for folder [at] of it: `{sub, name, size}`.
  Future<Map<String, Object?>> offer(String x6, String from, {String at = '', String note = ''}) =>
      _shelf.addToOthers(x6, pathOf(from), at: at, why: note);

  // ── What somebody does with one ──────────────────────────────────────────

  /// Downloads [path] of torrent [x6] ('' all of it), into [to] when that is
  /// said: `{files, bytes, here, under}`.
  Future<Map<String, Object?>> fetch(String x6, String path, {String to = ''}) async {
    await _follows.want('$x6|');
    if (to.isNotEmpty) {
      await Directory(to).create(recursive: true);
      _loads.place(x6, to);
    }
    final n = await _shelf.answerTo((q) => _shelf.download(q, x6, path));
    return {
      'files': n['files'] ?? 0,
      'bytes': n['bytes'] ?? 0,
      'here': n['here'] ?? 0,
      'under': {
        for (final f in filesOf(x6, path)) f.x6 == x6 ? f.under : _loads.rootOf(x6)
      }.join(' and '),
    };
  }

  /// The downloads of [path] of torrent [x6] that somebody asked for.
  List<TorrentDownload> filesOf(String x6, String path) => {
        for (final (:d, path: at) in _loads.placesOf(x6))
          if ((allHere || !d.hosted) && (path.isEmpty || at == path || at.startsWith('$path/'))) d
      }.toList();

  /// Would [hold] do anything with [f]?
  static bool movedBy(TorrentDownload f, {required bool on}) => on
      ? !f.over && f.state != TorrentState.paused
      : const {TorrentState.finding, TorrentState.paused, TorrentState.failed}.contains(f.state);

  /// Stops [path] of torrent [x6], or lets it go on. How many files that were.
  int hold(String x6, String path, {required bool on}) {
    var n = 0;
    for (final f in filesOf(x6, path)) {
      if (!on && f.state == TorrentState.finding) {
        // Nobody had it when it was looked for last: again, now.
        _loads.lookNow(f.shaHex);
        n++;
        continue;
      }
      if (!movedBy(f, on: on)) continue;
      on ? _loads.pause(f.shaHex) : _loads.resume(f.shaHex);
      n++;
    }
    return n;
  }

  /// Torrent [x6] is not wanted here any more; [files]: nor what was loaded of
  /// it. One of our own is no longer shared, its folder stays.
  Future<Map<String, Object?>> drop(String x6, {bool files = false}) async {
    // The archives of one's own may be all there is of its files.
    if (files && !_isOwn(x6)) await TorrentVault.instance.forget(x6, files: true);
    share(x6, false);
    if (_isOwn(x6)) {
      await _shelf.forget(x6);
      return const {'own': true};
    }
    final f = _row(x6);
    final n = await _loads.removeFrom(x6, deleteFile: files);
    _loads.place(x6, null);
    if (f != null) await _shelf.unfollow(f.key);
    return {'files': n};
  }

  /// A whole copy of [x6] stays here with every change, or only what was
  /// fetched.
  Future<void> whole(String x6, bool on) async {
    final f = _row(x6);
    if (f == null) throw StateError('this torrent is your own');
    await _follows.want(f.key);
    share(x6, on);
    if (on) {
      await _shelf.keep(x6, f.holder);
    } else {
      f.keepFiles = false;
      await _follows.save();
    }
  }

  /// Shares [folder] of this computer; the same folder again is looked at anew.
  /// [private]: only with the people who are let in, from the first moment.
  Future<Map<String, Object?>> give(String folder, {bool private = false}) async {
    final at = pathOf(folder);
    if (!await Directory(at).exists()) {
      throw StateError('$folder is not a folder on this computer');
    }
    var x6 = _shelf.sharedFrom(at);
    if (x6 == null) {
      final r = await _shelf.answerTo((q) => _shelf.create(q, at.split('/').last, at, private: private));
      x6 = '${r['id']}';
    } else {
      final id = x6;
      if (private) await _shelf.setPrivate(id, true);
      await _shelf.answerTo((q) => _shelf.add(q, id, at));
    }
    share(x6, true);
    return {'id': x6, 'name': _shelf.nameOf(x6)};
  }

  /// The file or the folder [from] of this computer, into [at] of a torrent of
  /// one's own. It stays where it is and is read from there.
  Future<Map<String, Object?>> add(String x6, String from, {String at = ''}) async {
    if (!_isOwn(x6)) return {...await _shelf.addToOthers(x6, pathOf(from), at: at), 'name': from.split('/').last};
    final p = pathOf(from);
    final type = await FileSystemEntity.type(p);
    if (type != FileSystemEntityType.file && type != FileSystemEntityType.directory) {
      throw StateError('$from is not on this computer');
    }
    final name = p.split('/').last;
    // A folder comes in as a folder, not as what is in it.
    final to = type == FileSystemEntityType.file ? at : at.isEmpty ? name : '$at/$name';
    await _shelf.answerTo((q) => _shelf.add(q, x6, p, at: to));
    return {'name': name};
  }

  /// Lets [who] into a private torrent of one's own, the whole of it or the
  /// folder [under]: `{call}`, with a `note` when their message has to wait.
  Future<Map<String, Object?>> invite(String x6, String who, {String under = ''}) async {
    final said = await _shelf.invite(x6, who, under: under);
    final call = XprsCollectionShelf.rosterCall(who);
    final isIn = (_shelf.members(x6)['members'] as List).any((m) => (m as Map)['call'] == call);
    if (said != null && !isIn) throw StateError(said);
    return {'call': call, 'note': ?said};
  }

  // ── Looked at with a program of the person ───────────────────────────────

  static String _name(String path) => path.split('/').last;

  Future<void> _show(String what, String file, {String type = ''}) async {
    final to = show;
    final why = to == null ? 'There is no screen here to show it on' : await to(what, type: type);
    if (why.isNotEmpty) throw StateError(file.isEmpty ? why : '$why. The file is\n$file\n');
  }

  /// The file [path] of torrent [x6], once it is here.
  Future<Map<String, Object?>> open(String x6, String path) async {
    if (_isOwn(x6) || (_row(x6)?.private ?? false)) {
      // From where its owner keeps it, or from the door of a private one.
      var at = '';
      await _shelf.answerTo((q) => _shelf.open(q, x6, path, to: (f) async {
            at = f;
            return true;
          }));
      await _show(at, at);
      return {'name': _name(path)};
    }
    final d = filesOf(x6, path).where((d) => d.state == TorrentState.done).firstOrNull;
    if (d == null) {
      throw StateError('${_name(path)} is not here yet. get loads it'
          '${playTypeOf(path).isEmpty ? '' : ', play plays it while it loads'}');
    }
    await _show(d.file, d.file);
    return {'name': _name(path)};
  }

  /// A film or a song, also while it loads: from now on it comes in order.
  Future<Map<String, Object?>> play(String x6, String path) async {
    if (playTypeOf(path).isEmpty) {
      throw StateError('${_name(path)} is not a film or a song. open shows a file that is here');
    }
    await _follows.want('$x6|');
    (Uri, String)? at;
    await _shelf.answerTo((q) => _shelf.play(q, x6, path, to: (url, {required name, required type}) async {
          at = (url, type);
          return true;
        }));
    final (url, type) = at ?? (throw StateError('${_name(path)} cannot be played now'));
    await _show(url.isScheme('file') ? url.toFilePath() : '$url', '', type: type);
    return {'name': _name(path)};
  }
}

/// What is on its way of one torrent.
class TorrentSum {
  int files = 0, done = 0, paused = 0, failed = 0, loading = 0, checking = 0;
  int size = 0, have = 0, speed = 0;
  String error = '';
  final Set<String> from = {};

  void add(TorrentDownload d) {
    files++;
    size += d.size;
    have += d.have;
    speed += d.speed;
    from.addAll(d.givers.keys);
    switch (d.state) {
      case TorrentState.done:
        done++;
      case TorrentState.paused:
        paused++;
      case TorrentState.failed:
        failed++;
        error = d.error ?? '';
      case TorrentState.loading:
        loading++;
      case TorrentState.checking:
        checking++;
      case TorrentState.waiting || TorrentState.finding:
        if (d.waits case final w? when wait == null || w.why.index < wait!.why.index) wait = w;
    }
  }

  /// What the holders of those nobody gives said, the best of it.
  ({TorrentWait why, String who})? wait;

  /// [n] files that are here with another torrent.
  void more(int n) {
    files += n;
    done += n;
  }

  Map<String, Object?> view(int all) => {
        'state': files == 0
            ? 'none'
            : done == files
                ? (done >= all && all > 0 ? 'whole' : 'part')
                : loading + checking > 0
                    // All of it came, and a big file takes a while to check.
                    ? (loading == 0 && have >= size ? 'checking' : 'loading')
                    : failed > 0
                        ? 'failed'
                        : paused + done == files
                            ? 'paused'
                            : 'finding',
        'asked': files,
        'done': done,
        'size': size,
        'have': have,
        if (speed > 0) 'speed': speed,
        if (from.isNotEmpty) 'from': from.length,
        if (error.isNotEmpty) 'error': error,
        if (loading == 0)
          if (wait case final w?)
            ...{'wait': w.why.name, 'who': w.who, 'words': torrentWaitWords(w.why, w.who)},
      };
}
