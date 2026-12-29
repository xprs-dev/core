/*
 * TorrentDesk -- the torrents of this computer as somebody at a terminal has
 * them: what is here and how far, a torrent looked into before it is wanted,
 * all files of one stopped or gone at once, and folders named as people type
 * them. On a phone the wapp puts these together from its screens; in a
 * terminal there is one line for each.
 *
 * It decides nothing of its own: the shelf, the follows and the downloads do.
 * What only the program behind it can answer (where torrents are kept, what is
 * shared on when nobody types) is injected.
 */
import 'dart:async';
import 'dart:io';

import '../../util/typed_path.dart';
import '../reticulum/rns_service.dart';
import 'collection_follow_io.dart';
import 'collection_ref.dart';
import 'collection_shelf_io.dart';
import 'torrent_downloads_io.dart';
import 'torrent_search_io.dart' show TorrentFound;

class TorrentDesk {
  TorrentDesk({
    required this.cwd,
    required this.home,
    required this.shared,
    required this.share,
    required this.place,
    this.inOrder,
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

  // ── What is here ─────────────────────────────────────────────────────────

  /// One line for each torrent that is wanted here, in the order they came.
  List<Map<String, Object?>> rows() {
    final all = _rows();
    final order = inOrder?.call([for (final r in all) '${r['id']}']);
    if (order == null) return all;
    final by = {for (final r in all) '${r['id']}': r};
    return [for (final id in order) ?by[id]];
  }

  List<Map<String, Object?>> _rows() {
    final sums = <String, TorrentSum>{};
    for (final d in _loads.all) {
      if (d.hosted) continue;
      (sums[d.x6] ??= TorrentSum()).add(d);
      for (final a in d.also) {
        (sums[a.x6] ??= TorrentSum()).add(d);
      }
    }
    final on = shared();
    return [
      for (final r in _shelf.list())
        if (r.id.isNotEmpty && (r.role != 'looked' || sums.containsKey(r.id)))
          {
            'id': r.id,
            'name': r.name.isEmpty ? r.id : r.name,
            'role': r.role,
            'bytes': r.bytes ?? 0,
            'files': r.files,
            'mode': r.mode,
            if (r.check != null) 'check': r.check,
            if (r.private) 'private': true,
            if (on.contains(r.id)) 'shared': true,
            if (r.path == null) 'list': false,
            if (r.job != null) ...{
              'state': 'reading',
              'done': r.job!['done'] ?? 0,
              'of': r.job!['files'] ?? 0,
            } else if (r.role == 'own')
              'state': 'own'
            else
              ...(sums[r.id] ?? TorrentSum()).view(r.files),
          },
    ];
  }

  /// How much of each folder of [level] (at [prefix] of torrent [x6]) is here.
  void weigh(String x6, String prefix, Map<String, Object?> level) {
    final p = prefix.isEmpty ? '' : '$prefix/';
    final here = <String, int>{};
    for (final (:d, path: at) in _loads.placesOf(x6)) {
      if (d.hosted || d.have == 0 || !at.startsWith(p)) continue;
      final cut = at.indexOf('/', p.length);
      if (cut < 0) continue;
      final f = at.substring(p.length, cut);
      here[f] = (here[f] ?? 0) + d.have;
    }
    for (final f in (level['folders'] as List? ?? const [])) {
      if (f is Map && here[f['name']] != null) f['have'] = here[f['name']];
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
      try {
        if (!here()) await Future.any([came.future, stop]).timeout(findWithin, onTimeout: () {});
      } finally {
        await sub.cancel();
      }
    }
    if (!here()) {
      throw StateError(stopped
          ? 'stopped'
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
  Future<Map<String, Object?>> open(String text) async {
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
          if (!d.hosted && (path.isEmpty || at == path || at.startsWith('$path/'))) d
      }.toList();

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
      if (on ? f.over || f.state == TorrentState.paused
             : f.state != TorrentState.paused && f.state != TorrentState.failed) {
        continue;
      }
      on ? _loads.pause(f.shaHex) : _loads.resume(f.shaHex);
      n++;
    }
    return n;
  }

  /// Torrent [x6] is not wanted here any more; [files]: nor what was loaded of
  /// it. One of our own is no longer shared, its folder stays.
  Future<Map<String, Object?>> drop(String x6, {bool files = false}) async {
    share(x6, false);
    if (_shelf.list().any((r) => r.id == x6 && r.role == 'own')) {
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
  Future<Map<String, Object?>> give(String folder) async {
    final at = pathOf(folder);
    if (!await Directory(at).exists()) {
      throw StateError('$folder is not a folder on this computer');
    }
    var x6 = _shelf.sharedFrom(at);
    if (x6 == null) {
      final r = await _shelf.answerTo((q) => _shelf.create(q, at.split('/').last, at));
      x6 = '${r['id']}';
    } else {
      final id = x6;
      await _shelf.answerTo((q) => _shelf.add(q, id, at));
    }
    share(x6, true);
    return {'id': x6, 'name': _shelf.nameOf(x6)};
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
    from.addAll([for (final s in d.sources) if (s.connected) s.identity.hexHash]);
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
        break;
    }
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
      };
}
