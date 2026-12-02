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
import 'dart:typed_data';

import '../../platform/core_host.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../events/wapp_event_broker.dart';
import '../log_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import '../media/media_fetch.dart';
import '../../platform/core_host.dart' show CoreHost;
import 'package:reticulum/reticulum.dart' show MediaRef;
import 'collection.dart';
import 'collection_book_io.dart';
import 'collection_follow_io.dart';
import 'collection_pool_io.dart';
import 'collection_hash_io.dart';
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
    this.moderating = false,
    this.asked = false,
    this.keeping = false,
    this.job,
  });

  /// The work on this collection now (making it, adding to it): what
  /// [CollectionJob.toJson] says, or null.
  final Map<String, Object?>? job;

  /// A whole copy is asked for and has not arrived yet.
  final bool keeping;

  /// Its `X6` asked this profile to moderate it, not answered yet (10.3.1).
  final bool asked;

  /// This profile is one of its moderators (it sees and decides submissions).
  final bool moderating;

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
        if (moderating) 'moderating': true,
        if (asked) 'asked': true,
        if (keeping) 'keeping': true,
        if (job != null) 'job': job,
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

  /// Mints a new collection's own key (its `X6`, plan-collections §2b.1)
  /// named [name]: its callsign and nsec, kept with the group keys. A test
  /// replaces it.
  ({String x6, String nsec})? Function(String name) mintKey = (name) {
    final keys = XprsGroupKeys.instance;
    final g = keys.create(nick: name, prefix: 'X6');
    final nsec = g == null ? null : keys.nsecFor(g.callsign);
    return nsec == null ? null : (x6: g!.callsign, nsec: nsec);
  };

  /// The nsec of an own collection's `X6`, or '' (a test replaces it).
  String Function(String x6) keyOf = (x6) => XprsGroupKeys.instance.nsecFor(x6) ?? '';

  /// How a wire leaves (a test replaces it).
  Future<void> Function(String wire) send =
      (w) => XprsPublisher.instance.publishWire(w);

  /// Fetches a submitted file from its contributor and gives its bytes
  /// (a test replaces it).
  Future<List<int>?> Function(String ref, String from, int size) fetchFile =
      (ref, from, size) async {
    final r = MediaRef.parse(ref.startsWith('file:') ? ref : 'file:$ref');
    if (r == null) return null;
    if (!await MediaFetch.instance.want(r, from: from, size: size, userTapped: true)) return null;
    return CoreHost.mediaArchive()?.get(ref);
  };

  /// This profile's callsign, the `f:` of what it submits (a test replaces it).
  String Function() self = () => ProfileService.instance.activeProfile?.wireCallsign ?? '';

  /// How an event reaches the wapps (a test replaces it).
  int Function(String topic, String json) publish =
      (t, j) => WappEventBroker.instance.publish('core', t, j);

  String? _dir;
  final List<String> _own = [];
  final Map<String, ({String name, int version, int files, String id})> _seen = {};
  final Map<String, String> _results = {};

  /// Where the files an own collection lists by reference are on this
  /// device: archive -> path in the collection ('' the top, a folder, or
  /// one file) -> its place on disk. Kept on the device only; the archive
  /// never says (plan-collections §2c).
  final Map<String, Map<String, String>> _roots = {};

  /// The work running now, by archive (absolute path).
  final Map<String, CollectionJob> _jobs = {};

  /// Each change of a job, for the host's notification (its text and bar).
  final StreamController<CollectionJob> _jobChanges = StreamController.broadcast();
  Stream<CollectionJob> get jobChanges => _jobChanges.stream;

  /// The jobs running now.
  List<CollectionJob> get jobs => List.of(_jobs.values);

  /// Hashes already worked out, by `<file on disk>|<size>|<modified ms>`,
  /// so a job resumed or a folder added again is not read twice.
  Map<String, String>? _hashes;

  /// Files listed by reference per version: a version per batch, so an
  /// interrupted job keeps what it did and a follower sees the collection
  /// grow.
  static const int refBatch = 200;

  /// Files people submitted to own collections, waiting for a moderator
  /// (plan-collections §2b.3), by `X6`, oldest first.
  final Map<String, List<Map<String, Object?>>> _submissions = {};

  /// The moderators of own collections: `X6` -> their callsign -> key (hex),
  /// appointed here (§2b.2). Their acts are checked against these keys.
  final Map<String, Map<String, String>> _moderators = {};

  /// Collections this profile moderates (granted by their `X6`): `X6` -> 1.
  final Map<String, int> _moderating = {};

  /// Appointed here but not accepted yet (10.3.1): `X6` -> callsign -> the
  /// grant's id. Their acts count once they accept.
  final Map<String, Map<String, String>> _offers = {};

  /// Collections whose `X6` asked this profile to moderate: `X6` -> the
  /// grant's id, until accepted or declined.
  final Map<String, String> _asked = {};

  /// At most this many waiting per collection, and per person a day (10.3).
  static const int submissionsMax = 200;
  static const int submissionsPerDay = 3;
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
        for (final e in ((j as Map)['roots'] as Map? ?? const {}).entries) {
          _roots['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
        _pending.addAll([
          for (final x in (j['jobs'] as List? ?? const []))
            if (x is Map) Map<String, String>.from(x)
        ]);
      }
    } catch (e) {
      LogService.instance.add('collections: shelf not read: $e');
    }
    final follows = XprsCollectionFollows.instance;
    final kept = [
      for (final f in follows.follows)
        if (f.keepPath case final p? when File(p).existsSync()) p,
    ];
    try {
      final f = File('${this.dir}/submissions.json');
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map;
        for (final e in j.entries) {
          _submissions['${e.key}'] = [
            for (final x in e.value as List) Map<String, Object?>.from(x as Map)
          ];
        }
      }
    } catch (e) {
      LogService.instance.add('collections: submissions not read: $e');
    }
    try {
      final f = File('${this.dir}/moderators.json');
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map;
        for (final e in (j['of'] as Map? ?? const {}).entries) {
          _moderators['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
        for (final x in (j['moderating'] as List? ?? const [])) {
          _moderating['$x'] = 1;
        }
        for (final e in (j['offers'] as Map? ?? const {}).entries) {
          _offers['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
        _asked.addAll(Map<String, String>.from(j['asked'] as Map? ?? const {}));
      }
    } catch (e) {
      LogService.instance.add('collections: moderators not read: $e');
    }
    XprsIngest.heardListeners.add(_onHeard);
    XprsServedCollection.stateDir ??= this.dir;
    XprsServedCollection.diskOf = diskOf;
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
    await _dropOrphans(kept);
    // Work cut short (the app stopped, the phone restarted) goes on.
    for (final j in List.of(_pending)) {
      final path = j['path'] ?? '';
      if (!_own.contains(path)) continue;
      unawaited(_filesUnder(j['from'] ?? '', at: j['at'] ?? '')
          .then((files) => _runJob(path, files, j['kind'] ?? 'add')));
    }
  }

  /// Archives in [dir] that nothing names (neither made here nor a kept
  /// copy): what a collection interrupted while it still copied its files
  /// left behind, gigabytes on a phone. Removed, with their lock files.
  Future<void> _dropOrphans(List<String> kept) async {
    final d = Directory(dir);
    if (!await d.exists()) return;
    final named = {
      for (final p in [..._own, ...kept]) File(p).absolute.path,
    };
    await for (final e in d.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.zx')) continue;
      if (named.contains(e.absolute.path)) continue;
      try {
        final size = await e.length();
        await e.delete();
        final lock = File('${e.path}.zx-lock');
        if (await lock.exists()) await lock.delete();
        LogService.instance.add('collections: removed ${e.path} ($size bytes), named by nothing');
      } catch (err) {
        LogService.instance.add('collections: ${e.path} not removed: $err');
      }
    }
  }

  /// Jobs not finished, as saved: `{path, from, at, kind}`.
  final List<Map<String, String>> _pending = [];

  Future<void> stopForTest() async {
    for (final j in _jobs.values) {
      j._cancel?.call();
    }
    await XprsServedCollection.stopAllForTest();
    _jobs.clear();
    _pending.clear();
    _roots.clear();
    _hashes = null;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    XprsIngest.heardListeners.remove(_onHeard);
    _submissions.clear();
    _moderators.clear();
    _moderating.clear();
    _offers.clear();
    _asked.clear();
    _own.clear();
    _seen.clear();
    _results.clear();
    _started = false;
  }

  /// Reads a collection's name, version, file count and id once per version.
  Future<void> _look(String path) async {
    final abs = File(path).absolute.path;
    try {
      await CollectionBookPool.instance.use(abs, (b) async {
        final was = _seen[abs];
        if (was != null && was.version == b.generation) return;
        _seen[abs] = (
          name: (await b.name()).name,
          version: b.generation,
          files: await b.count(),
          id: was?.id.isNotEmpty == true ? was!.id : await _x6Of(b),
        );
      });
    } catch (e) {
      LogService.instance.add('collections: $path not read: $e');
    }
  }

  /// The collection's `X6`, from the admin its seals name.
  static Future<String> _x6Of(XprsCollectionBook b) async {
    final admin = await b.admin();
    return admin == null ? '' : collectionCallsignOf(NostrCrypto.decodeNpub(admin));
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
          news: _submissions[s?.id ?? '']?.length ?? 0,
          job: _jobs[File(p).absolute.path]?.toJson(),
          path: p,
          version: s?.version ?? 0,
          files: s?.files ?? 0));
    }
    for (final f in XprsCollectionFollows.instance.follows) {
      // Kept once the copy is here: until its first bytes arrive it is
      // still read from the news, never from a file that is not there yet.
      final want = f.keepPath;
      final kp = want != null && File(want).existsSync() ? want : null;
      final s = kp == null ? null : _seen[File(kp).absolute.path];
      out.add(ShelfRow(
          id: f.id,
          role: kp != null ? 'kept' : 'followed',
          name: s?.name ?? f.name,
          holder: f.holder,
          prefix: f.prefix,
          path: kp,
          version: s?.version ?? 0,
          files: s?.files ?? 0,
          news: f.news.length,
          mode: f.mode.name,
          check: f.check,
          moderating: _moderating.containsKey(f.id),
          keeping: want != null && kp == null,
          asked: _asked.containsKey(f.id)));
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
  ///
  /// The files are listed by reference, never copied (plan-collections
  /// §2c): the archive holds the catalog and each file stays where it is.
  /// The collection is made at once, empty, and filled by a job whose
  /// progress the list shows; answered as soon as it exists.
  void create(String req, String name, String folder) => unawaited(() async {
        try {
          final files = await _filesUnder(folder);
          if (files.isEmpty) throw StateError('nothing to add in $folder');
          final minted = mintKey(name);
          if (minted == null) throw StateError('no key store for collections');
          final key = minted.nsec;
          await Directory(dir).create(recursive: true);
          var path = '$dir/${_safe(name)}.zx';
          for (var i = 2; await File(path).exists(); i++) {
            path = '$dir/${_safe(name)}-$i.zx';
          }
          final b = await XprsCollectionBook.create(path, name: name, signKey: key);
          await b.close();
          path = File(path).absolute.path;
          _own.add(path);
          _roots[path] = {'': Directory(folder).absolute.path};
          _pending.add({'path': path, 'from': folder, 'at': '', 'kind': 'create'});
          await _saveShelf();
          await XprsServedCollection.startAll([path]);
          await _look(path);
          // The job is on the shelf before the answer, so whoever asks next
          // sees it running.
          final run = _runJob(path, files, 'create');
          _answer(req, {'id': _seen[path]?.id ?? '', 'path': path, 'files': files.length});
          await run;
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Adds every file under [from] (a file or a folder) at [at] in own
  /// collection [id]. Answers `{"version":n}`.
  void add(String req, String id, String from, {String at = ''}) => unawaited(() async {
        try {
          final path = File(_ownPath(id)).absolute.path;
          if (keyOf(id).isEmpty) throw StateError('the key of $id is not on this device');
          if (_jobs.containsKey(path)) throw StateError('still working on it: wait or cancel');
          final files = await _filesUnder(from, at: at);
          if (files.isEmpty) throw StateError('nothing to add in $from');
          // Where these files are: the folder (or the one file) at [at].
          final base = at.replaceAll(RegExp(r'/+$'), '');
          final key = await FileSystemEntity.isDirectory(from)
              ? base
              : (base.isEmpty ? from.split('/').last : '$base/${from.split('/').last}');
          (_roots[path] ??= {})[key] = File(from).absolute.path;
          _pending.add({'path': path, 'from': from, 'at': at, 'kind': 'add'});
          await _saveShelf();
          final run = _runJob(path, files, 'add');
          _answer(req, {'files': files.length});
          await run;
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Stops the work on [id]; what was listed stays listed.
  bool cancel(String id) {
    final p = pathOf(id);
    final j = p == null ? null : _jobs[File(p).absolute.path];
    if (j == null) return false;
    j.cancelled = true;
    j._cancel?.call();
    return true;
  }

  /// Where the file at [collectionPath] of own collection [zxPath] is on
  /// this device, or null: the deepest place [_roots] knows for it.
  String? diskOf(String zxPath, String collectionPath) {
    final roots = _roots[File(zxPath).absolute.path];
    if (roots == null) return null;
    String? best;
    for (final k in roots.keys) {
      final hit = k.isEmpty || collectionPath == k || collectionPath.startsWith('$k/');
      if (hit && (best == null || k.length > best.length)) best = k;
    }
    if (best == null) return null;
    final at = roots[best]!;
    if (collectionPath == best) return at;
    return '$at/${best.isEmpty ? collectionPath : collectionPath.substring(best.length + 1)}';
  }

  /// Lists [files] (on disk, at a path in the collection) in [zxPath] by
  /// reference: each hashed once on a worker, in batches of [refBatch] per
  /// version; while it runs this device stays awake (the foreground service
  /// on a phone, performance.md §8.2) and its progress is told on
  /// [changedTopic] and [jobChanges].
  Future<void> _runJob(String zxPath, List<(String, String)> files, String kind) async {
    final id = _seen[zxPath]?.id ?? '';
    final key = keyOf(id);
    if (key.isEmpty) return;
    final job = CollectionJob(id: id, kind: kind, name: _seen[zxPath]?.name ?? '', files: files.length);
    _jobs[zxPath] = job;
    await CoreHost.keepAlive.hold('collections');
    try {
      // What is listed already with the same size (a job resumed).
      final listed = <String, int>{};
      await CollectionBookPool.instance.use(zxPath, (b) async {
        for (final e in await b.entries()) {
          listed[e.path] = e.size;
        }
      });
      final hashes = await _hashCache();
      final batch = <({String path, int size, String shaHex})>[];
      final todo = <(String, String, String)>[]; // disk, at, cache key
      for (final (disk, at) in files) {
        final st = await File(disk).stat();
        job.bytes += st.size;
        if (listed[at] == st.size) {
          job.done++;
          job.bytesDone += st.size;
          continue;
        }
        final ck = '$disk|${st.size}|${st.modified.millisecondsSinceEpoch}';
        final known = hashes[ck];
        if (known != null) {
          batch.add((path: at, size: st.size, shaHex: known));
          job.done++;
          job.bytesDone += st.size;
        } else {
          todo.add((disk, at, ck));
        }
      }
      _told(zxPath, job, force: true);
      Future<void> flush() async {
        if (batch.isEmpty) return;
        final out = List.of(batch);
        batch.clear();
        await CollectionBookPool.instance.use(zxPath, (b) => b.addRefs(out, signKey: key));
        await _saveHashes();
      }

      await flush();
      if (todo.isNotEmpty && !job.cancelled) {
        final done = Completer<void>();
        late final StreamSubscription<CollectionHashEvent> sub;
        sub = collectionHashFiles([for (final t in todo) t.$1]).listen((ev) {
          job.bytesDone += ev.bytes;
          final i = ev.index;
          if (i != null) {
            job.done++;
            job.current = todo[i].$2;
            if (ev.shaHex != null) {
              hashes[todo[i].$3] = ev.shaHex!;
              batch.add((path: todo[i].$2, size: ev.size ?? 0, shaHex: ev.shaHex!));
            } else {
              job.failed++;
              LogService.instance.add('collections: ${todo[i].$1} not read: ${ev.error}');
            }
            if (batch.length >= refBatch) {
              sub.pause();
              flush().whenComplete(sub.resume);
            }
          }
          _told(zxPath, job);
        }, onDone: () {
          if (!done.isCompleted) done.complete();
        });
        job._cancel = () {
          unawaited(sub.cancel());
          if (!done.isCompleted) done.complete();
        };
        await done.future;
      }
      await flush();
      job.state = job.cancelled ? 'cancelled' : 'done';
      _pending.removeWhere((p) => p['path'] == zxPath);
      await _saveShelf();
    } catch (e) {
      job.state = 'failed';
      job.error = '$e';
      LogService.instance.add('collections: work on $zxPath stopped: $e');
    } finally {
      // The list shows the new count before the job leaves it, and the job's
      // last word comes after: whoever waits on either sees it finished.
      await _look(zxPath);
      _jobs.remove(zxPath);
      _told(zxPath, job, force: true);
      _listChanged();
      if (_jobs.isEmpty) await CoreHost.keepAlive.release('collections');
    }
  }

  int _toldMs = 0;

  /// A job's progress, at most twice a second (and every change of state).
  void _told(String zxPath, CollectionJob job, {bool force = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _toldMs < 500) return;
    _toldMs = now;
    _jobChanges.add(job);
    publish(changedTopic, jsonEncode({'progress': job.id, ...job.toJson()}));
  }

  Future<Map<String, String>> _hashCache() async {
    final known = _hashes;
    if (known != null) return known;
    final out = <String, String>{};
    try {
      final f = File('$dir/hashes.json');
      if (await f.exists()) {
        out.addAll(Map<String, String>.from(jsonDecode(await f.readAsString()) as Map));
      }
    } catch (_) {}
    return _hashes = out;
  }

  Future<void> _saveHashes() async {
    final h = _hashes;
    if (h == null) return;
    await Directory(dir).create(recursive: true);
    final tmp = File('$dir/hashes.json.tmp');
    await tmp.writeAsString(jsonEncode(h));
    await tmp.rename('$dir/hashes.json');
  }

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
            await CollectionBookPool.instance.use(path, (b) async {
              for (final e in await b.entries(prefix: prefix)) {
                all.add((
                  path: e.path,
                  size: e.size,
                  ref: xprsFileRefOf(e.shaHex, e.ext),
                  title: e.title,
                ));
              }
            });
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
          await CollectionBookPool.instance.use(_localPath(id), (b) async {
            final d = await b.describe(filePath);
            if (d == null) throw StateError('$filePath is not in the collection');
            _answer(req, {
              'file': _entryJson(d.file),
              'companions': [for (final c in d.companions) _entryJson(c)],
            });
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Files of collection [id] (on this device) matching [query]. Answers
  /// `{"files":[..]}`.
  void search(String req, String id, String query) => unawaited(() async {
        try {
          await CollectionBookPool.instance.use(_localPath(id), (b) async {
            _answer(req, {
              'files': [
                for (final e in await b.search(query, n: pageMax)) _entryJson(e),
              ],
            });
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Copies handed to the system to open, kept a day (a viewer may still be
  /// reading one), then removed.
  Future<void> _pruneOpened() async {
    final d = Directory('$dir/.opened');
    if (!await d.exists()) return;
    final cut = DateTime.now().subtract(const Duration(days: 1));
    await for (final e in d.list(followLinks: false)) {
      try {
        if ((await e.stat()).modified.isBefore(cut)) await e.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Hands the file at [filePath] of collection [id] (on this device) to
  /// the system to open: copied out of the archive a MiB at a time into the
  /// app's own `.opened` folder, never whole in memory. Answers `{"opened":bool}`.
  void open(String req, String id, String filePath) => unawaited(() async {
        try {
          final zx = _localPath(id);
          final out = await CollectionBookPool.instance.use(zx, (b) async {
            final e = (await b.describe(filePath))?.file;
            if (e == null) throw StateError('$filePath is not in the collection');
            if (e.byRef) {
              // Where it is on this device: nothing to copy.
              final disk = diskOf(zx, filePath);
              if (disk == null || !await File(disk).exists()) {
                throw StateError('$filePath is no longer where it was on this device');
              }
              return disk;
            }
            // Inside the app's own folder, which it may hand to another app
            // (Android shares files from there; the system temp folder was
            // not among them, so every Open said nothing opens it).
            await _pruneOpened();
            final d = await Directory('$dir/.opened/${e.shaHex.substring(0, 16)}')
                .create(recursive: true);
            final to = '${d.path}/${filePath.split('/').last}';
            if (!(await File(to).exists() && await File(to).length() == e.size)) {
              final sink = File('$to.part').openWrite();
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
              await File('$to.part').rename(to);
            }
            return to;
          });
          _answer(req, {'opened': await CoreHost.openFile(out)});
        } catch (e) {
          _fail(req, e);
        }
      }());

  // ── Submissions (plan-collections §2b.3) ──

  /// A file somebody sends to an own collection: a `t:file` to its `X6`
  /// from someone else. Kept for a moderator; three a day per person.
  void _onHeard(XprsPacket p) {
    if (p.type == 'moderate') return _onAct(p);
    if (p.type != 'file') return;
    final x6 = (p['d'] ?? '').toUpperCase();
    final from = (p['f'] ?? '').toUpperCase();
    final ref = p['file'];
    if (!x6.startsWith('X6') || ref == null || from.isEmpty || from == x6) return;
    final path = pathOf(x6);
    if (!((path != null && _own.contains(path)) || _moderating.containsKey(x6))) return;
    final list = _submissions.putIfAbsent(x6, () => []);
    final id = xprsIdentifier(p);
    if (list.any((s) => s['sub'] == id)) return;
    final day = DateTime.now().millisecondsSinceEpoch - 86400000;
    if (list.where((s) => s['from'] == from && (s['at'] as int? ?? 0) > day).length >=
        submissionsPerDay) {
      return;
    }
    list.add({
      'sub': id,
      'from': from,
      'ref': ref,
      'size': int.tryParse(p['size'] ?? '') ?? 0,
      'name': p['name'] ?? ref,
      'm': p['m'] ?? '',
      'at': DateTime.now().millisecondsSinceEpoch,
    });
    if (list.length > submissionsMax) list.removeAt(0);
    unawaited(_saveSubmissions());
    _listChanged();
  }

  /// Saves one after another: two arriving together share one temp file.
  Future<void> _saving = Future.value();
  /// An act about a collection this profile keeps or moderates:
  /// - its `X6` granting or revoking this profile `role:mod` (checked against
  ///   the key its follow verified);
  /// - on the device that holds the key, a moderator's decision on a
  ///   submission (checked against the key they were appointed with):
  ///   `add:file` adds it, `hide:message` drops it.
  void _onAct(XprsPacket p) {
    final x6 = (p['d'] ?? '').toUpperCase();
    final from = (p['f'] ?? '').toUpperCase().split('-').first;
    if (!x6.startsWith('X6')) return;
    final me = self().toUpperCase().split('-').first;
    if (from == x6 && me.isNotEmpty) {
      final admin = XprsCollectionFollows.instance.follows
          .where((f) => f.id == x6 && f.admin != null)
          .firstOrNull
          ?.admin;
      if (admin == null || xprsVerify(p, _hexBytes(admin)) != XprsSigState.verified) return;
      final granted = (p['grant'] ?? '').toUpperCase().split(',').contains(me) && p['role'] == 'mod';
      final revoked = (p['revoke'] ?? '').toUpperCase().split(',').contains(me);
      // Nobody is a moderator without saying so (10.3.1): asked, until the
      // person accepts.
      if (granted && !_moderating.containsKey(x6)) _asked[x6] = xprsIdentifier(p);
      if (revoked) {
        _moderating.remove(x6);
        _asked.remove(x6);
      }
      if (granted || revoked) {
        unawaited(_saveModerators());
        _listChanged();
      }
      return;
    }
    final key = _moderators[x6]?[from];
    final sub = p['r'];
    if (key == null || sub == null || keyOf(x6).isEmpty) return;
    if (xprsVerify(p, _hexBytes(key)) != XprsSigState.verified) return;
    final offer = _offers[x6]?[from];
    if (offer != null) {
      if (p['accept'] == 'mod' && sub == offer) {
        _offers[x6]!.remove(from);
        unawaited(_saveModerators());
        _listChanged();
      }
      return; // nothing counts before they accept
    }
    if (p['add'] == 'file') {
      accept('mod:$sub', x6, sub);
    } else if (p['hide'] == 'message') {
      final list = _submissions[x6];
      if (list != null && list.any((x) => x['sub'] == sub)) {
        list.removeWhere((x) => x['sub'] == sub);
        unawaited(_saveSubmissions());
        _listChanged();
      }
    }
  }

  static Uint8List _hexBytes(String hex) => Uint8List.fromList([
        for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)
      ]);

  Future<void> _savingMods = Future.value();
  Future<void> _saveModerators() =>
      _savingMods = _savingMods.then((_) => _writeModerators()).catchError((Object e) {
        LogService.instance.add('collections: moderators not saved: $e');
      });

  Future<void> _writeModerators() async {
    await Directory(dir).create(recursive: true);
    final tmp = File('$dir/moderators.json.tmp');
    await tmp.writeAsString(jsonEncode({
      'of': _moderators,
      'moderating': _moderating.keys.toList(),
      'offers': _offers,
      'asked': _asked,
    }));
    await tmp.rename('$dir/moderators.json');
  }

  /// The moderators of own collection [x6]: `{call, asked}` (asked: not
  /// accepted yet), by callsign.
  List<Map<String, Object?>> moderators(String x6) {
    final c = x6.toUpperCase();
    final calls = (_moderators[c]?.keys.toList() ?? [])..sort();
    return [
      for (final w in calls) {'call': w, if (_offers[c]?.containsKey(w) == true) 'asked': true}
    ];
  }

  /// Answers [x6]'s request to moderate it: accepting sends `accept:mod`
  /// naming the grant (10.3.1), signed by this profile.
  Future<bool> answerAsked(String x6, bool yes) async {
    final c = x6.toUpperCase();
    final grant = _asked.remove(c);
    if (grant == null) return false;
    if (yes) {
      final me = self();
      if (me.isEmpty) return false;
      await send('t:moderate f:$me d:$c ts:${xprsNowTs()} r:$grant accept:mod');
      _moderating[c] = 1;
    }
    await _saveModerators();
    _listChanged();
    return true;
  }

  /// Makes [who] a moderator of own collection [x6] (§2b.2): their key, as
  /// this device knows it from their signed packets, is what their acts are
  /// checked against; the grant is signed as the collection and sent.
  Future<String?> appoint(String x6, String who) async {
    final c = x6.toUpperCase(), w = who.trim().toUpperCase();
    if (keyOf(c).isEmpty) return 'the key of $c is not on this device';
    final k = keyFor(w.split('-').first);
    if (k == null) return 'no signed packet heard from $w yet: ask them to say something first';
    _moderators.putIfAbsent(c, () => {})[w] = k.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final grant = await _actAsCollection(c, 'grant:$w role:mod');
    if (grant != null) _offers.putIfAbsent(c, () => {})[w] = grant;
    await _saveModerators();
    _listChanged();
    return null;
  }

  /// Ends [who]'s moderation of own collection [x6].
  Future<bool> dismiss(String x6, String who) async {
    final c = x6.toUpperCase(), w = who.trim().toUpperCase();
    if (_moderators[c]?.remove(w) == null) return false;
    _offers[c]?.remove(w);
    await _saveModerators();
    await _actAsCollection(c, 'revoke:$w');
    _listChanged();
    return true;
  }

  /// Answers [req] with an error, or `{"ok":true}` when [error] is null.
  void note(String req, String? error) =>
      _answer(req, error == null ? {'ok': true} : {'error': error});

  /// A callsign's key as this device knows it (a test replaces it).
  Uint8List? Function(String call) keyFor = (c) => XprsArchive.instance.keyResolver?.call(c);

  /// Sends an act signed as collection [c]; its id, or null.
  Future<String?> _actAsCollection(String c, String words) async {
    final d = XprsGroupKeys.instance.scalarFor(c);
    final p = XprsPacket.parse('t:moderate f:$c d:$c ts:${xprsNowTs()} $words');
    if (d == null || p == null) return null;
    final signed = xprsSign(p, d);
    await send(signed.encode());
    return xprsIdentifier(signed);
  }

  Future<void> _saveSubmissions() =>
      _saving = _saving.then((_) => _writeSubmissions()).catchError((Object e) {
        LogService.instance.add('collections: submissions not saved: $e');
      });

  Future<void> _writeSubmissions() async {
    await Directory(dir).create(recursive: true);
    final tmp = File('$dir/submissions.json.tmp');
    await tmp.writeAsString(jsonEncode(_submissions));
    await tmp.rename('$dir/submissions.json');
  }

  /// What waits for a moderator in own collection [x6].
  List<Map<String, Object?>> submissions(String x6) =>
      List.of(_submissions[x6.toUpperCase()] ?? const []);

  /// Sends the file [ref] (already in this device's archive, which serves
  /// it) to collection [x6]: where it should go ([at], a folder) and why.
  Future<bool> submit(String x6, String ref, int size, String name, String at,
      String note) async {
    final me = self();
    if (me.isEmpty || !x6.toUpperCase().startsWith('X6')) return false;
    final where = at.trim().isEmpty ? '' : '${at.trim().replaceAll(RegExp(r'/+$'), '')}/';
    final words = '$where ${note.trim()}'.trim().replaceAll(RegExp(r'\s+'), ' ');
    final file = ref.startsWith('file:') ? ref.substring(5) : ref;
    final wire = 't:file f:$me d:${x6.toUpperCase()} ts:${xprsNowTs()} file:$file '
        'size:$size name:${name.replaceAll(RegExp(r'\s+'), '_')}'
        '${words.isEmpty ? '' : ' m:$words'}';
    if (XprsPacket.parse(wire) == null) return false;
    await send(wire);
    return true;
  }

  /// Accepts submission [sub] of own collection [x6]: fetches the file from
  /// whoever sent it and adds it where they asked, in a version signed by
  /// the collection's key. Answers `{"version":n}`.
  void accept(String req, String x6, String sub) => unawaited(() async {
        try {
          final c = x6.toUpperCase();
          if (keyOf(c).isEmpty && _moderating.containsKey(c)) {
            // A moderator decides; the device with the collection's key adds
            // it (§2b.2): the act is signed by this profile.
            final me = self();
            final s = (_submissions[c] ?? const []).where((x) => x['sub'] == sub).firstOrNull;
            if (me.isEmpty || s == null) throw StateError('no such submission');
            await send('t:moderate f:$me d:$c ts:${xprsNowTs()} r:$sub add:file');
            _submissions[c]!.removeWhere((x) => x['sub'] == sub);
            await _saveSubmissions();
            _listChanged();
            _answer(req, {'sent': true, 'path': '${s['name']}'});
            return;
          }
          final s = (_submissions[c] ?? const []).where((x) => x['sub'] == sub).firstOrNull;
          if (s == null) throw StateError('no such submission');
          final path = _ownPath(c);
          final key = keyOf(c);
          if (key.isEmpty) throw StateError('the key of $c is not on this device');
          final bytes = await fetchFile('${s['ref']}', '${s['from']}', s['size'] as int? ?? 0);
          if (bytes == null) throw StateError('${s['from']} did not send it: try again when in reach');
          final m = '${s['m']}';
          final first = m.split(' ').first;
          final folder = first.endsWith('/') ? first : '';
          final at = '$folder${'${s['name']}'.replaceAll('_', ' ')}';
          final tmp = File('${Directory.systemTemp.path}/xprs-submit-${DateTime.now().microsecondsSinceEpoch}');
          await tmp.writeAsBytes(bytes);
          var version = 0;
          try {
            await CollectionBookPool.instance.use(path, (b) async {
              await b.add([(tmp.path, at)], signKey: key);
              version = b.generation;
            });
          } finally {
            if (await tmp.exists()) await tmp.delete();
          }
          _submissions[c]!.removeWhere((x) => x['sub'] == sub);
          await _saveSubmissions();
          _listChanged();
          _answer(req, {'version': version, 'path': at});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Refuses submission [sub]: `hide:message` signed as the collection
  /// (§10.3), so every moderator's queue drops it.
  Future<bool> refuse(String x6, String sub) async {
    final c = x6.toUpperCase();
    final list = _submissions[c];
    if (list == null || !list.any((x) => x['sub'] == sub)) return false;
    final d = XprsGroupKeys.instance.scalarFor(c);
    if (d != null) {
      final p = XprsPacket.parse('t:moderate f:$c d:$c ts:${xprsNowTs()} r:$sub hide:message');
      if (p != null) await send(xprsSign(p, d).encode());
    } else if (_moderating.containsKey(c) && self().isNotEmpty) {
      await send('t:moderate f:${self()} d:$c ts:${xprsNowTs()} r:$sub hide:message');
    }
    list.removeWhere((x) => x['sub'] == sub);
    await _saveSubmissions();
    _listChanged();
    return true;
  }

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
    await tmp.writeAsString(jsonEncode({'own': _own, 'roots': _roots, 'jobs': _pending}));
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
        if (e.byRef) 'byref': true,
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

/// The work on one collection: making it from a folder, or adding to it.
class CollectionJob {
  CollectionJob({required this.id, required this.kind, required this.name, required this.files});

  /// The collection's X6, `create` or `add`, its name.
  final String id, kind, name;

  /// Files and bytes to list, and those done (hashed, or known already).
  final int files;
  int done = 0, failed = 0, bytes = 0, bytesDone = 0;

  /// The path in the collection of the file read last.
  String current = '';

  /// running, done, cancelled or failed (with [error]).
  String state = 'running';
  String? error;
  bool cancelled = false;
  void Function()? _cancel;

  /// How far, 0 to 1, by bytes (a file of gigabytes moves the bar too).
  double get fraction => bytes <= 0 ? (files == 0 ? 1 : done / files) : bytesDone / bytes;

  Map<String, Object?> toJson() => {
        'kind': kind,
        'state': state,
        'files': files,
        'done': done,
        if (failed > 0) 'failed': failed,
        'bytes': bytes,
        'bytesDone': bytesDone,
        'percent': (fraction * 100).floor().clamp(0, 100),
        if (current.isNotEmpty) 'current': current,
        if (error != null) 'error': error,
      };
}
