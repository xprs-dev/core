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
 * a tail. Each version it has not indexed yet adds its files to the index,
 * a version at a time. Nothing is served from that copy and nothing is
 * asked on a clock: the next announcement is the reason to look again.
 *
 * Learns of change by: an announcement arriving (XprsFileIndex.offer, the
 * archive's funnel) and the copy growing (XprsCollectionFollows.changes).
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, PieceMask;

import '../log_service.dart';
import '../media/media_fetch.dart';
import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../../profile/storage_paths.dart' show activeProfileRoot;
import '../xprs/xprs_file_index.dart';
import '../xprs/xprs_files.dart' show xprsFileSha;
import '../xprs/xprs_holder_index.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show XprsKind, xprsKindOf;
import '../xprs/xprs_vocab.dart' show xprsVia;
import 'collection_follow_io.dart';
import 'collection_pool_io.dart';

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
    XprsFileIndex.instance.onRecord = _record;
    // The catalogs kept here are served by ref on the files lane, as their
    // holders serve them: index data (names, sizes, hashes), never files.
    RnsService.instance.addFileSource(this);
    _sub ??= XprsCollectionFollows.instance.changes.listen((f) {
      if (f.indexOnly) unawaited(_index(f));
    });
    // What was announced before a restart: its catalog brought up to date
    // (it may never have arrived), then indexed.
    for (final f in XprsCollectionFollows.instance.indexed) {
      final at = f.keepPath;
      unawaited((at == null ? Future<void>.value() : _keep(f.id, f.holder, at))
          .then((_) => _index(f)));
    }
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    for (final t in _retry.values) {
      t.cancel();
    }
    _retry.clear();
    _tries.clear();
    if (XprsFileIndex.instance.onRecord == _record) XprsFileIndex.instance.onRecord = null;
    RnsService.instance.removeFileSource(this);
  }

  // ── Serving the catalogs kept here (plan-collections §2d) ──────────────

  /// The copy of the catalog whose ref hashes to [fileHash], if one is kept
  /// here and is not being fetched (a partial tail is never served).
  String? _copyOf(Uint8List fileHash) {
    final hex = _hex(fileHash);
    for (final f in XprsCollectionFollows.instance.indexed) {
      final p = f.keepPath;
      final sha = xprsFileSha(f.id);
      if (p != null && sha == hex) return p;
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
      unawaited(x.prune());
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
    if (x == null || d == null || !enabled() || ref.isEmpty || holder.isEmpty) return;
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
    unawaited(() async {
      final gen = await x.noteCollection(ref, holder,
          name: name, files: count, archiveBytes: size);
      if (gen < 0) {
        refused++;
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
      unawaited(_keep(ref, holder, path));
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
    try {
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
        for (var g = done + 1; g <= b.generation; g++) {
          final ms = await b.membersAt(g);
          await x.addMembers(f.id, g, [
            for (final m in ms)
              (shaHex: m.shaHex, size: m.size, ext: _ext(m.path), hasText: false),
          ]);
          versions++;
          members += ms.length;
        }
      });
    } catch (e) {
      LogService.instance.add('collections index: ${f.id} not indexed: $e');
    } finally {
      _indexing.remove(f.id);
      if (_again.remove(f.id)) unawaited(_index(f));
    }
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
        'served': served,
        'waiting': _retry.length,
        ...?XprsHolderIndex.instance?.counts,
      };
}
