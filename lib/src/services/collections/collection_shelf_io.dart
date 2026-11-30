/*
 * XprsCollectionShelf: the collections on this device, for a screen
 * (plan-collections-impl.md §4.2): the ones made here (own), the copies
 * kept, and the follows (XprsCollectionFollows), in one list.
 *
 * - Own collections live in `collections/` under the active profile, one
 *   `.zx` each, signed by the profile's key (its admin); `shelf.json`
 *   lists them. Kept copies are the follows' `keepPath`.
 * - Own and kept collections are served from this device as any station
 *   serves them (XprsServedCollection.startAll): the phone and the server
 *   are the same archiver.
 * - Anything that reads an archive (browse, describe, search, create, add)
 *   runs in zx's worker isolate and answers later: the caller passes a
 *   `req` tag, the result is kept here, and [changedTopic] says
 *   `{"ready":"<req>"}` (the wapp then reads it with [takeResult]). A
 *   change of the list says `{"list":n}`. Nobody polls.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../platform/core_host.dart';
import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../events/wapp_event_broker.dart';
import '../log_service.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import 'collection.dart';
import 'collection_book_io.dart';
import 'collection_follow_io.dart';
import 'collection_served_io.dart';

/// One collection on the shelf, as a screen lists it.
class ShelfRow {
  ShelfRow({
    required this.id,
    required this.role,
    this.name = '',
    this.holder = '',
    this.prefix = '',
    this.path,
    this.version = 0,
    this.files = 0,
    this.news = 0,
    this.mode = '',
    this.check,
  });

  /// `<b64u>.zx`, or '' for an own collection without seals yet.
  final String id;

  /// own, kept or followed.
  final String role;
  String name;
  final String holder;
  final String prefix;
  final String? path;
  int version;
  int files;
  final int news;
  final String mode;
  final String? check;

  Map<String, Object?> toJson() => {
        'id': id,
        'role': role,
        'name': name,
        'holder': holder,
        'prefix': prefix,
        'version': version,
        'files': files,
        'news': news,
        'mode': mode,
        if (check != null) 'check': check,
      };
}

class XprsCollectionShelf {
  XprsCollectionShelf._();
  static final XprsCollectionShelf instance = XprsCollectionShelf._();

  /// What a wapp subscribes to: `{"list":n}` and `{"ready":"<req>"}`.
  static const String changedTopic = 'core.collections';

  /// At most this many rows in one browse or search answer.
  static const int pageMax = 200;

  /// Results waiting to be read, by request tag (the oldest dropped).
  static const int resultsMax = 16;

  /// The key own collections are signed with: the profile's (a test
  /// replaces it).
  String Function() signKey = () => ProfileService.instance.activeProfile?.nsec ?? '';

  /// How an event reaches the wapps (a test replaces it).
  int Function(String topic, String json) publish =
      (t, j) => WappEventBroker.instance.publish('core', t, j);

  String? _dir;
  final List<String> _own = [];
  final Map<String, ({String name, int version, int files, String id})> _seen = {};
  final Map<String, String> _results = {};
  final List<StreamSubscription<Object?>> _subs = [];
  bool _started = false;

  /// Where own collections live.
  String get dir => _dir ?? '${activeProfileRoot().basePath}/collections';

  /// Loads the shelf and serves own and kept collections. [dir] for tests.
  Future<void> start({String? dir}) async {
    if (_started) return;
    _started = true;
    _dir = dir;
    try {
      final f = File('${this.dir}/shelf.json');
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString());
        for (final p in (j is Map ? j['own'] as List? : null) ?? const []) {
          if (p is String && await File(p).exists()) _own.add(p);
        }
      }
    } catch (e) {
      LogService.instance.add('collections: shelf not read: $e');
    }
    final follows = XprsCollectionFollows.instance;
    final kept = [
      for (final f in follows.follows)
        if (f.keepPath case final p? when File(p).existsSync()) p,
    ];
    XprsServedCollection.stateDir ??= this.dir;
    await XprsServedCollection.startAll([..._own, ...kept]);
    for (final p in [..._own, ...kept]) {
      await _look(p);
    }
    _subs
      ..add(follows.changes.listen((_) => _listChanged()))
      ..add(XprsCollectionBook.versions.listen((v) async {
        await _look(v.path);
        _listChanged();
      }));
    _listChanged();
  }

  Future<void> stopForTest() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _own.clear();
    _seen.clear();
    _results.clear();
    _started = false;
  }

  /// Reads a collection's name, version, file count and id once per version.
  Future<void> _look(String path) async {
    final abs = File(path).absolute.path;
    try {
      final b = await XprsCollectionBook.open(abs);
      try {
        final was = _seen[abs];
        if (was != null && was.version == b.generation) return;
        _seen[abs] = (
          name: (await b.name()).name,
          version: b.generation,
          files: await b.count(),
          id: was?.id.isNotEmpty == true ? was!.id : (await b.id() ?? ''),
        );
      } finally {
        await b.close();
      }
    } catch (e) {
      LogService.instance.add('collections: $path not read: $e');
    }
  }

  void _listChanged() => publish(changedTopic, jsonEncode({'list': list().length}));

  /// Own, kept and followed collections, own first.
  List<ShelfRow> list() {
    final out = <ShelfRow>[];
    for (final p in _own) {
      final s = _seen[File(p).absolute.path];
      out.add(ShelfRow(
          id: s?.id ?? '',
          role: 'own',
          name: s?.name ?? p.split('/').last,
          path: p,
          version: s?.version ?? 0,
          files: s?.files ?? 0));
    }
    for (final f in XprsCollectionFollows.instance.follows) {
      final kp = f.keepPath;
      final s = kp == null ? null : _seen[File(kp).absolute.path];
      out.add(ShelfRow(
          id: f.id,
          role: kp != null ? 'kept' : 'followed',
          name: s?.name ?? '',
          holder: f.holder,
          prefix: f.prefix,
          path: kp,
          version: s?.version ?? 0,
          files: s?.files ?? 0,
          news: f.news.length,
          mode: f.mode.name,
          check: f.check));
    }
    return out;
  }

  /// The file of an own or kept collection [id] on this device, or null.
  String? pathOf(String id) {
    for (final r in list()) {
      if (r.id == id && r.path != null) return r.path;
    }
    return null;
  }

  /// A result asked with [req], once: JSON, or null when not ready.
  String? takeResult(String req) => _results.remove(req);

  void _answer(String req, Object? value) {
    _results[req] = jsonEncode(value);
    while (_results.length > resultsMax) {
      _results.remove(_results.keys.first);
    }
    publish(changedTopic, jsonEncode({'ready': req}));
  }

  void _fail(String req, Object e) => _answer(req, {'error': '$e'});

  /// Makes a collection called [name] from every file under [folder],
  /// signed by this profile; it is served from here at once. Answers
  /// `{"id","path"}`.
  void create(String req, String name, String folder) => unawaited(() async {
        try {
          final key = signKey();
          if (key.isEmpty) throw StateError('no profile key');
          final files = await _filesUnder(folder);
          if (files.isEmpty) throw StateError('nothing to add in $folder');
          await Directory(dir).create(recursive: true);
          var path = '$dir/${_safe(name)}.zx';
          for (var i = 2; await File(path).exists(); i++) {
            path = '$dir/${_safe(name)}-$i.zx';
          }
          final b = await XprsCollectionBook.create(path, name: name, signKey: key);
          try {
            await b.add(files, signKey: key);
          } finally {
            await b.close();
          }
          _own.add(path);
          await _saveShelf();
          await XprsServedCollection.startAll([path]);
          await _look(path);
          _listChanged();
          _answer(req, {'id': _seen[File(path).absolute.path]?.id ?? '', 'path': path});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Adds every file under [from] (a file or a folder) at [at] in own
  /// collection [id]. Answers `{"version":n}`.
  void add(String req, String id, String from, {String at = ''}) => unawaited(() async {
        try {
          final path = _ownPath(id);
          final key = signKey();
          if (key.isEmpty) throw StateError('no profile key');
          final files = await _filesUnder(from, at: at);
          if (files.isEmpty) throw StateError('nothing to add in $from');
          final b = await XprsCollectionBook.open(path);
          try {
            await b.add(files, signKey: key);
            _answer(req, {'version': b.generation});
          } finally {
            await b.close();
          }
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// What is directly under [prefix] ('' or a folder ending in '/') of
  /// collection [id]: folders first, then files, at most [pageMax]. From
  /// the archive when it is on this device, else from the follow's news.
  /// It reads the catalog under [prefix] to fold it into one level; a
  /// catalog of millions wants zx's folder rows, with the zx performance
  /// work.
  /// Answers `{"folders":[{"name","files"}],"files":[{"path","name","size",
  /// "ref","title"}],"more":bool}`.
  void browse(String req, String id, String prefix) => unawaited(() async {
        try {
          final path = pathOf(id);
          final all = <({String path, int size, String ref, String? title})>[];
          if (path != null) {
            final b = await XprsCollectionBook.open(path);
            try {
              for (final e in await b.entries(prefix: prefix)) {
                all.add((
                  path: e.path,
                  size: e.size,
                  ref: xprsFileRefOf(e.shaHex, e.ext),
                  title: e.title,
                ));
              }
            } finally {
              await b.close();
            }
          } else {
            for (final f in XprsCollectionFollows.instance.follows) {
              if (f.id != id) continue;
              for (final n in f.news) {
                if (collectionPathUnder(n.path, prefix)) {
                  all.add((path: n.path, size: n.size, ref: n.ref, title: null));
                }
              }
            }
          }
          _answer(req, collectionLevel(all, prefix, max: pageMax));
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// The file at [filePath] of collection [id] (on this device) with its
  /// metadata and companions. Answers `{"file":{..},"companions":[..]}`.
  void describe(String req, String id, String filePath) => unawaited(() async {
        try {
          final b = await XprsCollectionBook.open(_localPath(id));
          try {
            final d = await b.describe(filePath);
            if (d == null) throw StateError('$filePath is not in the collection');
            _answer(req, {
              'file': _entryJson(d.file),
              'companions': [for (final c in d.companions) _entryJson(c)],
            });
          } finally {
            await b.close();
          }
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Files of collection [id] (on this device) matching [query]. Answers
  /// `{"files":[..]}`.
  void search(String req, String id, String query) => unawaited(() async {
        try {
          final b = await XprsCollectionBook.open(_localPath(id));
          try {
            _answer(req, {
              'files': [
                for (final e in await b.search(query, n: pageMax)) _entryJson(e),
              ],
            });
          } finally {
            await b.close();
          }
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Hands the file at [filePath] of collection [id] (on this device) to
  /// the system to open: copied out of the archive a MiB at a time into a
  /// temporary folder, never whole in memory. Answers `{"opened":bool}`.
  void open(String req, String id, String filePath) => unawaited(() async {
        try {
          final b = await XprsCollectionBook.open(_localPath(id));
          final String out;
          try {
            final e = (await b.describe(filePath))?.file;
            if (e == null) throw StateError('$filePath is not in the collection');
            final d = await Directory('${Directory.systemTemp.path}/xprs-collections/'
                    '${e.shaHex.substring(0, 16)}')
                .create(recursive: true);
            out = '${d.path}/${filePath.split('/').last}';
            if (!(await File(out).exists() && await File(out).length() == e.size)) {
              final sink = File('$out.part').openWrite();
              try {
                for (var at = 0; at < e.size; at += 1 << 20) {
                  final n = e.size - at < 1 << 20 ? e.size - at : 1 << 20;
                  final bytes = await b.readRange(filePath, at, n);
                  if (bytes == null) throw StateError('$filePath could not be read');
                  sink.add(bytes);
                }
              } finally {
                await sink.close();
              }
              await File('$out.part').rename(out);
            }
          } finally {
            await b.close();
          }
          _answer(req, {'opened': await CoreHost.openFile(out)});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Keeps a whole copy of [id] from [holder] in this device's folder.
  Future<void> keep(String id, String holder) async {
    await Directory(dir).create(recursive: true);
    await XprsCollectionFollows.instance.keep(id, holder, '$dir/${id.replaceAll('.zx', '')}.zx');
  }

  /// Removes own collection [id] from the shelf (the file stays).
  Future<void> forget(String id) async {
    final p = pathOf(id);
    if (p == null || !_own.contains(p)) return;
    _own.remove(p);
    await _saveShelf();
    _listChanged();
  }

  String _ownPath(String id) {
    final p = pathOf(id);
    if (p == null || !_own.contains(p)) throw StateError('not a collection made here');
    return p;
  }

  String _localPath(String id) =>
      pathOf(id) ?? (throw StateError('not on this device: follow and keep it first'));

  Future<void> _saveShelf() async {
    await Directory(dir).create(recursive: true);
    final tmp = File('$dir/shelf.json.tmp');
    await tmp.writeAsString(jsonEncode({'own': _own}));
    await tmp.rename('$dir/shelf.json');
  }

  static Map<String, Object?> _entryJson(CollectionEntry e) => {
        'path': e.path,
        'name': e.path.split('/').last,
        'size': e.size,
        'ref': xprsFileRefOf(e.shaHex, e.ext),
        if (e.title != null) 'title': e.title,
        if (e.description != null) 'description': e.description,
        if (e.tags.isNotEmpty) 'tags': e.tags,
      };

  static Future<List<(String, String)>> _filesUnder(String from, {String at = ''}) async {
    final out = <(String, String)>[];
    final base = at.replaceAll(RegExp(r'/+$'), '');
    if (await FileSystemEntity.isDirectory(from)) {
      final root = Directory(from).absolute.path;
      await for (final e in Directory(root).list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final rel = e.path.substring(root.length + 1);
        if (rel.split('/').any((s) => s.startsWith('.'))) continue; // hidden
        out.add((e.path, base.isEmpty ? rel : '$base/$rel'));
      }
    } else if (await File(from).exists()) {
      final name = from.split(Platform.pathSeparator).last;
      out.add((from, base.isEmpty ? name : '$base/$name'));
    }
    return out;
  }

  static String _safe(String name) {
    final s = name.trim().replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    return s.isEmpty ? 'collection' : (s.length > 48 ? s.substring(0, 48) : s);
  }
}

/// One folder level of a collection: the folders directly under [prefix]
/// with how many files each holds, then its files, together at most [max]
/// rows (`more` says some were left out). Pure: shared by the archive and
/// the follow's news.
Map<String, Object?> collectionLevel(
    Iterable<({String path, int size, String ref, String? title})> all, String prefix,
    {int max = 200}) {
  final p = prefix.isEmpty || prefix.endsWith('/') ? prefix : '$prefix/';
  final folders = <String, int>{};
  final files = <Map<String, Object?>>[];
  for (final e in all) {
    if (!e.path.startsWith(p)) continue;
    final rest = e.path.substring(p.length);
    final slash = rest.indexOf('/');
    if (slash > 0) {
      final f = rest.substring(0, slash);
      folders[f] = (folders[f] ?? 0) + 1;
    } else {
      files.add({
        'path': e.path,
        'name': rest,
        'size': e.size,
        'ref': e.ref,
        if (e.title != null) 'title': e.title,
      });
    }
  }
  final names = folders.keys.toList()..sort();
  final rows = <String, Object?>{
    'folders': [
      for (final n in names.take(max)) {'name': n, 'files': folders[n]},
    ],
  };
  final room = max - (rows['folders'] as List).length;
  files.sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
  rows['files'] = files.take(room < 0 ? 0 : room).toList();
  rows['more'] = names.length + files.length > max;
  return rows;
}
