/*
 * The archiver's side of collections: who holds which file (XPRS.md 12.9.2,
 * plan-collections §2d). An archiver is the index, never the holder.
 *
 * A holder announces a collection once per version: its own signed
 * `t:file f:<holder> file:<archive ref> size: count: tag:collection`. When
 * an archiver that indexes takes one, it notes the holder against the
 * collection and keeps the collection's catalog (the archive, which for a
 * collection listed by reference holds names, sizes and hashes, never the
 * files) by fetching what it lacks from the holder, the way a keeper fetches
 * a tail. Only for a collection that names this archive (XPRS.md 10.11, since
 * 2026-12-29): an X6 has three archives, as an X1 has, and they answer for its
 * files. Of every other one the record alone is kept, the X6, its key, its
 * archives and who holds it: an index of everything at every archive is work
 * nobody asked for, and in practice it was one server that had it. Each version it has not indexed yet adds its files to the index,
 * a version at a time. No file is served from that copy, only what there is
 * and who holds it ([listing]), and nothing is asked on a clock: the next
 * announcement is the reason to look again.
 *
 * Learns of change by: an announcement arriving (XprsFileIndex.offer, the
 * archive's funnel) and the copy growing (XprsCollectionFollows.changes).
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, NostrCrypto, PieceMask;

import '../log_service.dart';
import '../media/media_fetch.dart';
import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../../profile/storage_paths.dart' show activeProfileRoot;
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_file_index.dart';
import '../xprs/xprs_files.dart' show xprsFileSha;
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_holder_index.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show XprsKind, xprsKindOf;
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsParseTs, xprsVia;
import '../xprs/xprs_triplicate.dart';
import 'collection_book_io.dart';
import 'collection_follow_io.dart';
import 'collection_pool_io.dart';
import 'collection_served_io.dart' show XprsServedCollection, collectionCallsignOf;
import 'torrent_picture.dart';
import 'torrent_search_io.dart';
import 'collection.dart';
import '../../platform/off_thread.dart';

class XprsCollectionIndexer implements AsyncRangedFileSource {
  XprsCollectionIndexer._();
  static final XprsCollectionIndexer instance = XprsCollectionIndexer._();

  /// Whether this station indexes collections now: a public archiver that
  /// did not switch its file index off (the Archiver page, "file index").
  bool Function() enabled = () {
    final p = PreferencesService.instanceSync;
    return p != null && p.xprsPublicArchiver && p.archiverVolunteer != 'off';
  };

  /// Where the catalogs it indexes are kept.
  String? dir;

  /// Does this station answer for torrent [x6]: does its own declaration name
  /// this archive?
  bool Function(String x6) answersFor = (x6) =>
      XprsArchive.instance.ready && XprsArchive.instance.namesUs(x6);

  /// And without its callsign, for an announcement of before 2026-12-29 that
  /// does not carry it: has any torrent [holder] keeps named this archive?
  bool Function(String holder) sharesWith = (holder) =>
      XprsArchive.instance.ready &&
      XprsArchive.instance.sharedWith(holder).any((c) => c.startsWith('X6'));

  /// This station's own names: what it holds itself it always lists.
  bool Function(String call) isSelf = (c) {
    final b = c.split('-').first.toUpperCase(), a = XprsArchive.instance;
    return b == a.archiverName.split('-').first.toUpperCase() ||
        b == a.selfCallsign.split('-').first.toUpperCase();
  };

  /// Records of torrents whose archives are others.
  int elsewhere = 0, forgotten = 0;

  StreamSubscription<CollectionFollow>? _sub;
  final Set<String> _indexing = {};
  final Set<String> _again = {};

  /// Counters for a status page.
  int announced = 0, catalogs = 0, versions = 0, members = 0, refused = 0;

  /// A catalog its holder was not reached for (a phone asleep, no path to
  /// it yet) is asked again after these waits, the last one repeated while
  /// the index still lists that holder: a holder announces only when its
  /// collection changes, or once a day.
  static List<Duration> retryAfter = const [
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 30),
    Duration(hours: 2),
  ];

  /// At most this many catalogs wait to be asked again.
  static int maxWaiting = 1000;

  final Map<String, Timer> _retry = {};

  /// Who else may keep a catalog, by its ref: the archivers that handed the
  /// record here, nearest first (its `via:`). Asked after the holder.
  final Map<String, List<String>> _handedBy = {};

  /// Where the catalog [ref] may be read besides its holder: the archivers
  /// that handed its record here, then the ones a fetch here would ask. A
  /// catalog is checked against its ref, so any of them will do.
  List<String> keepersOf(String ref) => [
        // Only stations keep catalogs: a person's callsign in `via:` (a
        // visitor's copy relayed on its behalf) is not asked, and a visit
        // to one is answered by its device's X3 (bench 2026-12-10).
        ...?_handedBy[ref]?.where((c) => xprsKindOf(c) == XprsKind.station),
        ...?MediaFetch.instance.archivers?.call(),
      ];
  final Map<String, int> _tries = {};
  int retried = 0;

  /// Opens the holder index and starts indexing, in [root] (the profile's
  /// `index` folder when null). Every host calls it once (the app, the
  /// server): every verified holder record reaches the index from then on.
  Future<void> start({String? root}) async {
    final base = root ?? '${activeProfileRoot().basePath}/index';
    final dir = '$base/catalogs';
    this.dir = dir;
    await Directory(dir).create(recursive: true);
    if (XprsHolderIndex.instance == null) {
      final x = XprsHolderIndex('$base/file_holders.zx');
      if (x.open()) {
        XprsHolderIndex.instance = x;
        await x.startWorker();
        unawaited(x.prune());
        _prunedMs = DateTime.now().millisecondsSinceEpoch;
      }
    }
    if (TorrentSearchIndex.instance == null) {
      final s = TorrentSearchIndex('$base/torrent_words.zx');
      if (await s.start()) TorrentSearchIndex.instance = s;
    }
    XprsFileIndex.instance.onRecord = _record;
    XprsArchive.instance.onNamed = _named;
    torrentFileAt = (ref, shaHex) async {
      final at = XprsCollectionFollows.instance.indexed.where((f) => f.id == ref).firstOrNull?.keepPath;
      if (at == null) return (null, 0);
      return CollectionBookPool.instance.use(at, (b) async {
        final p = await b.pathOfSha(
            [for (var i = 0; i < 64; i += 2) int.parse(shaHex.substring(i, i + 2), radix: 16)]);
        return (p, p == null ? 0 : (await b.describe(p))?.file.size ?? 0);
      });
    };
    XprsTriplicate.instance
      ?..lists = _listsOf
      ..longerList = _longer;
    XprsHolderIndex.listOfKey = (key) => _byKey[key];
    XprsHistoryServer.instance.keptCollection = listing;
    // The catalogs kept here are served by ref on the files lane, as their
    // holders serve them: index data (names, sizes, hashes), never files.
    RnsService.instance.addFileSource(this);
    _sub ??= XprsCollectionFollows.instance.changes.listen((f) {
      if (f.indexOnly) _run(_index(f));
    });
    // What was announced before a restart: its catalog brought up to date
    // (it may never have arrived), then indexed.
    for (final f in XprsCollectionFollows.instance.indexed) {
      final at = f.keepPath;
      unawaited((at == null ? Future<void>.value() : _keep(f.id, f.holder, at))
          .then((_) => _index(f)));
    }
  }

  /// What is being read and indexed now: waited for when the index closes, so
  /// that nothing writes into stores that are gone.
  final Set<Future<void>> _work = {};
  void _run(Future<void> work) {
    late final Future<void> w;
    w = work.catchError((Object e) {
      LogService.instance.add('collections index: $e');
    }).whenComplete(() => _work.remove(w));
    _work.add(w);
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    for (final t in _retry.values) {
      t.cancel();
    }
    _retry.clear();
    _tries.clear();
    for (var k = 0; k < 4 && _work.isNotEmpty; k++) {
      await Future.wait(_work.toList()).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    }
    for (final t in _retry.values) {
      t.cancel();
    }
    _retry.clear();
    if (XprsFileIndex.instance.onRecord == _record) XprsFileIndex.instance.onRecord = null;
    if (XprsArchive.instance.onNamed == _named) XprsArchive.instance.onNamed = null;
    if (XprsHistoryServer.instance.keptCollection == listing) {
      XprsHistoryServer.instance.keptCollection = null;
    }
    _byX6.clear();
    _byKey.clear();
    XprsHolderIndex.listOfKey = null;
    _listed.clear();
    RnsService.instance.removeFileSource(this);
  }

  // ── Serving the catalogs kept here (plan-collections §2d) ──────────────

  /// The copy of the catalog whose ref hashes to [fileHash], if one is kept
  /// here and is not being fetched (a partial tail is never served).
  String? _copyOf(Uint8List fileHash) {
    final hex = _hex(fileHash);
    for (final f in XprsCollectionFollows.instance.indexed) {
      final p = f.keepPath;
      // By the hash of its first version, or by the torrent's key.
      if (p != null && (f.admin == hex || xprsFileSha(f.id) == hex)) return p;
    }
    return null;
  }

  static String _hex(Uint8List h) =>
      h.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  int served = 0;

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<Uint8List?> readRangeAsync(Uint8List fileHash, int offset, int length) async {
    final p = _copyOf(fileHash);
    if (p == null) return null;
    RandomAccessFile? raf;
    try {
      raf = await File(p).open();
      final size = await raf.length();
      if (offset >= size) return Uint8List(0);
      await raf.setPosition(offset);
      served++;
      return await raf.read(offset + length > size ? size - offset : length);
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final p = _copyOf(fileHash);
    if (p == null) return null;
    try {
      return PieceMask.full(await File(p).length(), pieceSize);
    } catch (_) {
      return null;
    }
  }

  // ── What a catalog kept here lists, for a reader ──────────────────────

  /// The catalog of each collection indexed here, and whose key signs it (hex).
  final Map<String, ({String ref, String key})> _byX6 = {};

  /// And by the whole key: two torrents may have the same X6.
  final Map<String, String> _byKey = {};

  /// The answers given last, by catalog, for the version they were read from.
  final Map<String, ({int generation, List<XprsPacket> lines, Map<String, XprsPacket> about})>
      _listed = {};

  /// A collection of more files than this is listed by its holder alone.
  static const int listMax = 5000;

  /// The files of public collection [x6] as its catalog here lists them
  /// (XprsHistoryServer.keptCollection). Null when none is kept, when its key
  /// is not the one [x6] is known by, and when the collection says it is
  /// private now: its identity then names nothing (plan-collections §2e).
  Future<({List<XprsPacket> lines, Map<String, XprsPacket> about})?> listing(String x6) async {
    final c = x6.toUpperCase(), had = _byX6[c];
    if (had == null || !enabled()) return null;
    final key = XprsArchive.instance.keyResolver?.call(c);
    if (key == null || _hex(key) != had.key) return null;
    final who = _identityOf(c, key);
    if (who == null || !who.has('nick')) return null;
    final f = XprsCollectionFollows.instance.indexed.where((f) => f.id == had.ref).firstOrNull;
    final path = f?.keepPath;
    final known = XprsHolderIndex.instance?.collection(had.ref);
    if (path == null || known == null || known.files > listMax || !await File(path).exists()) {
      return null;
    }
    try {
      return await CollectionBookPool.instance.use(path, (b) async {
        await b.catchUp();
        final was = _listed[had.ref];
        if (was != null && was.generation == b.generation) {
          return (lines: [who, ...was.lines], about: was.about);
        }
        final name = (await b.name()).name.trim().replaceAll(RegExp(r'\s+'), ' ');
        final lines = [
          XprsServedCollection.archiveLine(had.ref, name),
          for (final e in await b.entries())
            XprsServedCollection.lineOf(e.path, e.shaHex, e.size),
        ];
        final about = await XprsServedCollection.aboutIn(b);
        _listed.remove(had.ref);
        if (_listed.length >= 8) _listed.remove(_listed.keys.first);
        _listed[had.ref] = (generation: b.generation, lines: lines, about: about);
        return (lines: [who, ...lines], about: about);
      });
    } catch (e) {
      LogService.instance.add('collections index: $c not listed: ${e.runtimeType}');
      return null;
    }
  }

  /// The newest thing [x6] signed about itself.
  static XprsPacket? _identityOf(String x6, Uint8List key) {
    XprsPacket? best;
    var at = 0;
    for (final r in XprsArchive.instance.query(from: x6, types: const ['identity'], limit: 20)) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final ts = xprsParseTs(p?['ts']) ?? 0;
      if (p == null || p.has('idtype') || ts <= at) continue;
      if (xprsVerify(p, key) != XprsSigState.verified) continue;
      best = p;
      at = ts;
    }
    return best;
  }

  int _prunedMs = 0;

  /// A verified holder record (XprsFileIndex.offer): the holder index notes
  /// the file with its size and type; a collection's is indexed besides.
  void _record(XprsPacket p, String shaHex, String holder) {
    final x = XprsHolderIndex.instance;
    if (x == null) return;
    final size = int.tryParse(p['size'] ?? '');
    if (size != null) {
      final ref = p['file'] ?? '';
      final dot = ref.lastIndexOf('.');
      unawaited(x.noteLoose(shaHex, holder, size, ext: dot < 0 ? '' : ref.substring(dot + 1)));
    }
    offer(p);
    // Soft state: holders that stopped confirming leave, looked at when
    // records arrive and at most every six hours.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _prunedMs > const Duration(hours: 6).inMilliseconds) {
      _prunedMs = now;
      unawaited(_prune(x));
    }
  }

  /// A verified holder record [p] (12.9.2) that names a collection: its
  /// holder holds the collection whose archive it names.
  void offer(XprsPacket p) {
    if (!(p['tag'] ?? '').split(',').contains('collection')) return;
    final x = XprsHolderIndex.instance;
    final d = dir;
    final ref = (p['file'] ?? '').trim();
    final holder = (p['f'] ?? '').split('-').first.trim().toUpperCase();
    // An archive lists the torrents that name it. A device that is none for
    // others lists its own all the same: it is asked for them when no archive
    // of theirs is in reach.
    if (x == null || d == null || ref.isEmpty || holder.isEmpty) return;
    if (!enabled() && !isSelf(holder)) return;
    if (xprsFileSha(ref) == null) return;
    announced++;
    final hops = [
      for (final h in xprsVia(p).reversed)
        if (h.trim().isNotEmpty) h.split('-').first.trim().toUpperCase(),
    ];
    if (hops.isNotEmpty) {
      _handedBy.remove(ref);
      if (_handedBy.length >= maxWaiting) _handedBy.remove(_handedBy.keys.first);
      _handedBy[ref] = hops;
    }
    final size = int.tryParse(p['size'] ?? '') ?? 0;
    final count = int.tryParse(p['count'] ?? '') ?? 0;
    final name = (p['m'] ?? '').split(':').first.trim();
    final x6 = torrentInTags(p['tag']);
    _run(() async {
      final gen = await x.noteCollection(ref, holder,
          name: name, files: count, archiveBytes: size);
      if (gen < 0) {
        refused++;
        return;
      }
      if (!isSelf(holder) && !(x6 == null ? sharesWith(holder) : answersFor(x6))) {
        elsewhere++;
        return;
      }
      final path = '$d/${ref.replaceAll('.zx', '')}.zx';
      final have = await File(path).exists() ? await File(path).length() : 0;
      // The copy is as long as the archive the holder announced: nothing
      // to fetch, perhaps something left to index.
      final f = have >= size && size > 0
          ? XprsCollectionFollows.instance.indexed.where((f) => f.id == ref).firstOrNull
          : null;
      if (f != null) return _index(f);
      await _keep(ref, holder, path);
    }());
  }

  /// The callsign of the torrent a record is about, which its holder says as a
  /// tag beside `collection` (12.9.2): the record names the list by its hash,
  /// and whose list that is decides which archives take it.
  static String? torrentInTags(String? tag) {
    for (final t in (tag ?? '').split(',')) {
      final c = t.trim().toUpperCase();
      if (_x6.hasMatch(c)) return c;
    }
    return null;
  }

  static final RegExp _x6 = RegExp(r'^X6[A-Z0-9]{2,5}$');

  /// Is a declaration of torrent [x6] here, whomever it names?
  bool Function(String x6) declared = (x6) => XprsArchive.instance.holdersFor(x6).isNotEmpty;

  /// Ask where torrent [x6] keeps its things.
  void Function(String x6) askWhere = (x6) =>
      unawaited(XprsFetch.instance.requestMailbox(x6, reason: 'its list is kept here'));

  final Set<String> _namedSoon = {};

  /// Torrent [call] named this archive. Its declaration may arrive after the
  /// announcement of its holder, or years after it was made (a new archive in
  /// the place of one that is gone): what its holders announced is looked at
  /// again. A moment later, because declarations are filed on a thread.
  void _named(String call) {
    final c = call.split('-').first.toUpperCase();
    if (!_x6.hasMatch(c) || !enabled() || !_namedSoon.add(c)) return;
    Timer(const Duration(seconds: 3), () {
      _namedSoon.remove(c);
      if (dir == null || !answersFor(c)) return;
      // A list kept from before it was known whose it is.
      for (final f in XprsCollectionFollows.instance.indexed) {
        if (f.admin case final k? when collectionCallsignOf(k) == c) _run(_index(f));
      }
      for (final h in XprsArchive.instance.holdersFor(c).take(4)) {
        for (final r in XprsArchive.instance.query(from: h, types: const ['file'], limit: 200)) {
          final p = XprsPacket.parse('${r['wire'] ?? ''}');
          if (p == null || torrentInTags(p['tag']) != c) continue;
          offer(p);
          break; // the newest says it all
        }
      }
    });
  }

  /// How long the list of each of [x6s] is here: the archives of a torrent
  /// compare them, and the shorter one goes and gets the rest (12.9.9).
  Map<String, Object?> _listsOf(Set<String> x6s) => {
        for (final c in x6s)
          if (_byX6[c] case final had?)
            if (_length[had.ref] case final n? when n > 0) c: [had.ref, n]
      };

  /// The length of each list kept here, as of the last time it was read.
  final Map<String, int> _length = {};

  void _longer(String x6, String ref, int bytes, String partner) {
    final d = dir;
    if (d == null || !enabled() || !answersFor(x6) || xprsFileSha(ref) == null) return;
    _run(_keep(ref, partner, '$d/${ref.replaceAll('.zx', '')}.zx'));
  }

  /// A list kept here whose torrent does not name this archive (any more).
  Future<void> _forget(CollectionFollow f) async {
    final path = f.keepPath;
    _byX6.removeWhere((_, v) => v.ref == f.id);
    _byKey.removeWhere((_, v) => v == f.id);
    _retry.remove(f.id)?.cancel();
    _tries.remove(f.id);
    _listed.remove(f.id);
    _length.remove(f.id);
    await XprsCollectionFollows.instance.unfollow(f.key);
    await XprsHolderIndex.instance?.unlist(f.id);
    await TorrentSearchIndex.instance?.forget(f.id);
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
    forgotten++;
    LogService.instance.add('collections index: ${f.id} belongs to other archives, its files are forgotten here (12.9.2)');
  }

  /// Brings the catalog [ref] from [holder] up to date; not reached, it is
  /// asked again later ([retryAfter]).
  Future<void> _keep(String ref, String holder, String path) async {
    if (await XprsCollectionFollows.instance
        .index(ref, holder, path, also: keepersOf(ref))) {
      _tries.remove(ref);
      _retry.remove(ref)?.cancel();
      return;
    }
    if (_retry.containsKey(ref) || (_retry.length >= maxWaiting)) return;
    final n = _tries[ref] ?? 0;
    _tries[ref] = n + 1;
    _retry[ref] = Timer(retryAfter[n < retryAfter.length ? n : retryAfter.length - 1], () {
      _retry.remove(ref);
      // Forgotten meanwhile (its holders stopped confirming): not asked.
      if (XprsHolderIndex.instance?.collection(ref) == null || dir == null) {
        _tries.remove(ref);
        return;
      }
      retried++;
      _run(_keep(ref, holder, path));
    });
  }

  /// Indexes the versions of [f]'s copy that are not in the index yet.
  Future<void> _index(CollectionFollow f) async {
    final x = XprsHolderIndex.instance;
    final path = f.keepPath;
    if (x == null || path == null || !await File(path).exists()) return;
    if (!_indexing.add(f.id)) {
      _again.add(f.id);
      return;
    }
    var ours = true;
    try {
      _length[f.id] = await File(path).length();
      final done = x.collection(f.id)?.generation ?? 0;
      await CollectionBookPool.instance.use(path, (b) async {
        await b.catchUp();
        if (done == 0) {
          // Version 1's bytes are the collection's id: a copy that does not
          // hash to it is somebody else's archive under this name.
          if (await b.id() != f.id) {
            LogService.instance.add('collections index: ${f.holder} sent an archive '
                'that is not ${f.id}; dropped');
            await XprsCollectionFollows.instance.unfollow(f.key);
            await File(path).delete();
            refused++;
            return;
          }
          catalogs++;
        }
        if (await b.admin() case final npub?) {
          final key = NostrCrypto.decodeNpub(npub).toLowerCase();
          final x6 = collectionCallsignOf(key);
          if (!isSelf(f.holder) && !answersFor(x6)) {
            // No declaration of it is here (the archive was emptied, or it is
            // still on its way): whose list this is is not known, and what is
            // not known is not thrown away. [_named] looks again.
            if (declared(x6)) {
              ours = false;
            } else {
              askWhere(x6);
            }
            return;
          }
          _byX6[x6] = (ref: f.id, key: key);
          _byKey[key] = f.id;
        }
        for (var g = done + 1; g <= b.generation; g++) {
          final ms = await b.membersAt(g);
          await x.addMembers(f.id, g, [
            for (final m in ms)
              (shaHex: m.shaHex, size: m.size, ext: _ext(m.path), hasText: false),
          ]);
          versions++;
          members += ms.length;
        }
        await _words(f.id, b);
      });
    } catch (e) {
      LogService.instance.add('collections index: ${f.id} not indexed: $e');
    } finally {
      _indexing.remove(f.id);
      final again = _again.remove(f.id);
      if (!ours) {
        await _forget(f);
      } else if (again) {
        _run(_index(f));
      }
    }
  }

  /// The names in list [ref], for whoever looks for words (§2d.8). Also for
  /// one indexed before there was a search.
  Future<void> _words(String ref, XprsCollectionBook b) async {
    final s = TorrentSearchIndex.instance;
    if (s == null || await s.versionOf(ref) >= b.generation) return;
    final npub = await b.admin();
    if (npub == null) return;
    final all = await b.entries();
    await s.put(
        ref: ref,
        key: NostrCrypto.decodeNpub(npub).toLowerCase(),
        name: (await b.name()).name.trim().replaceAll(RegExp(r'\s+'), ' '),
        version: b.generation,
        files: [for (final e in all) (path: e.path, size: e.size)],
        pictures: await _pictures(b, all));
  }

  /// What the pictures of a list look like, from the small ones it carries:
  /// worked out on a worker, a few at a time.
  Future<List<({String path, int size, String hash})>> _pictures(
      XprsCollectionBook b, List<CollectionEntry> all) async {
    final small = await b.thumbedAll(max: TorrentSearchIndex.picturesMax);
    if (small.isEmpty) return const [];
    final of = [for (final e in all) if (small.contains(e.shaHex.toLowerCase())) e];
    final out = <({String path, int size, String hash})>[];
    for (var i = 0; i < of.length; i += 64) {
      final part = of.sublist(i, i + 64 > of.length ? of.length : i + 64);
      final jpgs = <Uint8List>[], from = <CollectionEntry>[];
      for (final e in part) {
        final j = await b.thumbOf(e.shaHex);
        if (j == null) continue;
        jpgs.add(j);
        from.add(e);
      }
      if (jpgs.isEmpty) continue;
      final h = await offThread(pictureHashes, jpgs, debugLabel: 'picture-hash');
      for (var k = 0; k < h.length; k++) {
        if (h[k] case final x?) out.add((path: from[k].path, size: from[k].size, hash: x));
      }
    }
    return out;
  }

  /// What no holder confirms any more is not found either.
  Future<void> _prune(XprsHolderIndex x) async {
    await x.prune();
    await TorrentSearchIndex.instance?.keepOnly({
      for (final f in XprsCollectionFollows.instance.indexed)
        if (x.collection(f.id) != null) f.id
    });
  }

  static String _ext(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    final e = name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,8}$').hasMatch(e) ? e : '';
  }

  Map<String, Object?> get json => {
        'enabled': enabled(),
        'announced': announced,
        'catalogs': catalogs,
        'versions': versions,
        'members': members,
        'refused': refused,
        'retried': retried,
        'elsewhere': elsewhere,
        'forgotten': forgotten,
        'served': served,
        'waiting': _retry.length,
        ...?XprsHolderIndex.instance?.counts,
      };
}
