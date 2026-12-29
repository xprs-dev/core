/*
 * Downloads of torrent files: a file is known by its hash, the archives say
 * who has it ([TorrentTracker]), and its pieces come over Reticulum from all
 * of them at once ([PieceSwarm]) straight to disk ([TorrentPart]). What is
 * here already is served to others while the rest is on its way, so every
 * downloader is a source too.
 *
 *   - It goes on after a lost link, a source that left, a restart. Nothing
 *     verified is fetched twice.
 *   - While it runs, holders are looked for again when there is a reason to
 *     (an uplink came up, a relay peer was heard, a wait is over); a download
 *     nobody can feed waits and is not given up.
 *   - [PieceOrder.any] or in sequence, per download, changed at any time.
 *   - A small file has no piece list (TorrentLists.from): it is read from
 *     one holder at a time, resumed, and checked whole.
 *
 * Who uses it says where files go ([root]) and hears of changes on
 * [changes]; it never sees a lane or a holder it has to choose.
 */
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../../platform/core_host.dart';
import '../../platform/off_thread.dart';
import '../flash/flash_catalog_io.dart' show flashSha256OfFile;
import '../folders/folder_event.dart' show pieceSizeForFile;
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import 'collection_names.dart';
import 'collection_state_io.dart';
import 'collection_stats_io.dart';
import 'torrent_lists_io.dart';
import 'torrent_part_io.dart';
import 'torrent_play_io.dart';
import 'torrent_tracker.dart';

/// waiting: in the queue. finding: nobody who has it is reached yet.
/// loading, checking, done, paused; failed: the disk refused it.
enum TorrentState { waiting, finding, loading, checking, done, paused, failed }

class TorrentDownload {
  TorrentDownload({
    required this.x6,
    required this.name,
    required this.path,
    required this.shaHex,
    required this.size,
    required this.ext,
    required this.file,
    this.pieceList,
    this.order = PieceOrder.any,
    this.state = TorrentState.waiting,
    this.have = 0,
    this.hosted = false,
    int? addedMs,
  }) : addedMs = addedMs ?? DateTime.now().millisecondsSinceEpoch;

  /// The torrent, what it is called, and the file's path in it.
  final String x6, name, path;
  final String shaHex, ext;
  final int size;

  /// The hash of its piece list, as the torrent's owner signed it.
  final String? pieceList;

  /// Where it goes on this device.
  final String file;
  PieceOrder order;
  TorrentState state;

  /// Bytes here, verified (a small file's as they came).
  int have;
  final int addedMs;

  /// Taken for others, because the torrent is followed (torrent_hosting.dart),
  /// and not because somebody here asked for it: it goes with the follow.
  bool hosted;
  String? error;

  /// Bytes a second over the last few seconds, and who gives them.
  int speed = 0;
  List<SwarmSourceStatus> sources = const [];
  final Map<String, String> callOf = {}; // identity -> callsign

  String get key => shaHex;
  bool get over => state == TorrentState.done || state == TorrentState.failed;

  Map<String, Object?> toJson() => {
        'x6': x6,
        'name': name,
        'path': path,
        'sha': shaHex,
        'ext': ext,
        'size': size,
        if (pieceList != null) 'ph': pieceList,
        'file': file,
        'order': order.name,
        'state': state.name,
        'have': have,
        if (hosted) 'hosted': true,
        'at': addedMs,
      };

  static TorrentDownload? fromJson(Object? j) {
    if (j is! Map || j['sha'] is! String || j['file'] is! String) return null;
    final s = TorrentState.values
        .firstWhere((x) => x.name == j['state'], orElse: () => TorrentState.waiting);
    return TorrentDownload(
      x6: '${j['x6'] ?? ''}',
      name: '${j['name'] ?? ''}',
      path: '${j['path'] ?? ''}',
      shaHex: j['sha'] as String,
      ext: '${j['ext'] ?? ''}',
      size: (j['size'] as num?)?.toInt() ?? 0,
      pieceList: j['ph'] as String?,
      file: j['file'] as String,
      order: PieceOrder.values
          .firstWhere((x) => x.name == j['order'], orElse: () => PieceOrder.any),
      // What was under way when the app stopped starts again by itself.
      state: s == TorrentState.done || s == TorrentState.paused
          ? s
          : TorrentState.waiting,
      have: (j['have'] as num?)?.toInt() ?? 0,
      hosted: j['hosted'] == true,
      addedMs: (j['at'] as num?)?.toInt(),
    );
  }

  /// What a list draws of it.
  Map<String, Object?> brief() => {
        'sha': shaHex,
        'state': state.name,
        'percent': size == 0 ? 100 : have * 100 ~/ size,
        if (speed > 0) 'speed': speed,
        if (sources.any((s) => s.connected))
          'from': sources.where((s) => s.connected).length,
        if (sources.any((s) => s.connected && s.direct))
          'direct': sources.where((s) => s.connected && s.direct).length,
      };

  /// For a screen or a remote reader.
  Map<String, Object?> view() => {
        ...toJson(),
        'speed': speed,
        if (error != null) 'error': error,
        'sources': [
          for (final s in sources)
            {
              'who': callOf[s.identity.hexHash] ?? s.identity.hexHash.substring(0, 8),
              'tier': s.tier,
              'connected': s.connected,
              'bytes': s.bytes,
              if (s.direct) 'direct': true,
              if (s.directBytes > 0) 'directBytes': s.directBytes,
            }
        ],
      };
}

class _Run {
  /// Who gave bytes of a small file, and who did when it came out wrong.
  final Set<String> givers = {}, wrong = {};

  bool stopped = false;
  PieceSwarm? swarm;
  final Set<int> pieces = {};
  Completer<void> wake = Completer<void>();
  void poke() {
    if (!wake.isCompleted) wake.complete();
  }
}

class TorrentDownloads implements AsyncRangedFileSource {
  TorrentDownloads._();
  static final TorrentDownloads instance = TorrentDownloads._();
  static TorrentDownloads debugFresh() => TorrentDownloads._();

  /// How many files are fetched at the same time.
  static int atOnce = 3;

  /// How long to wait before looking for holders again when nobody has it
  /// or nobody answers; an event that changes who can be reached cuts it
  /// short.
  static List<Duration> lookAgain = const [
    Duration(seconds: 15),
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  /// How often more holders are looked for while pieces are coming.
  static Duration lookWhileLoading = const Duration(minutes: 5);

  /// Where files are put: `<root>/<torrent>/<path>`. The host says (a
  /// phone's shared storage, a desktop's folder); [dir]`/files` else.
  String Function()? root;

  /// Does this program take files for others (torrent_hosting.dart)? The `xprs`
  /// command does not: what it had begun to take goes at its start, before
  /// anything is fetched.
  bool takesForOthers = true;

  String? dir;
  final List<TorrentDownload> _all = [];
  final Map<String, _Run> _runs = {};
  final Map<String, Timer> _pokes = {};
  final List<StreamSubscription<void>> _subs = [];
  final StreamController<TorrentDownload> _changes =
      StreamController.broadcast();
  bool _started = false;
  bool _held = false;
  Timer? _saveSoon;

  /// A download moved: state, bytes (a few times a second at most), sources.
  Stream<TorrentDownload> get changes => _changes.stream;

  /// The first verified bytes of a file of torrent [x6] are here: this
  /// device is a holder now (the shelf announces it).
  void Function(String x6)? onHolding;

  /// Who else may have it besides those the archives name: the holders the
  /// torrent's follow knows.
  List<String> Function(String x6)? knownHolders;

  // Seams for a test.
  TorrentTracker tracker = TorrentTracker.instance;
  String Function() self = () => TorrentTracker.instance.self();
  PieceSwarm? Function(
      {required Uint8List fileHash,
      required int size,
      required int pieceSize,
      required Uint8List hashes,
      required Future<bool> Function(int, Uint8List) verify,
      required Iterable<int> already,
      required PieceOrder order,
      required void Function() onProgress}) swarmFor = _swarmFor;
  Future<({Uint8List bytes, int size})?> Function(
          RnsIdentity id, Uint8List hash, int offset, int length) rangeOf =
      RnsService.instance.readRangeOf;

  static PieceSwarm? _swarmFor(
          {required Uint8List fileHash,
          required int size,
          required int pieceSize,
          required Uint8List hashes,
          required Future<bool> Function(int, Uint8List) verify,
          required Iterable<int> already,
          required PieceOrder order,
          required void Function() onProgress}) =>
      RnsService.instance.torrentSwarm(
          fileHash: fileHash,
          size: size,
          pieceSize: pieceSize,
          hashes: hashes,
          verify: verify,
          already: already,
          order: order,
          onProgress: onProgress);

  /// May files of torrent [x6] be given to others? Not of one followed
  /// privately (XPRS.md 16.2). Null: always.
  bool Function(String x6)? gives;

  List<TorrentDownload> get all => List.unmodifiable(_all);
  TorrentDownload? byHash(String shaHex) {
    for (final d in _all) {
      if (d.shaHex == shaHex.toLowerCase()) return d;
    }
    return null;
  }

  /// Of torrent [x6], in the order they were added.
  Iterable<TorrentDownload> of(String x6) => _all.where((d) => d.x6 == x6);
  bool holdsAny(String x6) => of(x6).any((d) => d.have > 0);

  String get _root => root?.call() ?? '$dir/files';

  Future<void> start(String dir) async {
    if (_started) return;
    _started = true;
    this.dir = dir;
    try {
      final st = CollectionState.at(dir);
      await st.open();
      for (final j in (st.get('downloads') as List? ?? const [])) {
        final d = TorrentDownload.fromJson(j);
        if (d != null) _all.add(d);
      }
    } catch (e) {
      LogService.instance.add('torrents: downloads not read: $e');
    }
    if (!takesForOthers) {
      for (final d in _all.where((d) => d.hosted && !d.over).toList()) {
        _all.remove(d);
        await _erase(d);
      }
      _save();
    }
    // A finished file its owner deleted or moved is not a download any more.
    for (final d in _all.toList()) {
      if (d.state == TorrentState.done && !await File(d.file).exists()) {
        _all.remove(d);
      }
    }
    RnsService.instance.addFileSource(this);
    _subs
      ..add(RnsService.instance.uplinkUps.listen((_) => _pokeAll()))
      ..add(RnsService.instance.relayPeerFound.listen((_) => _pokeAll()));
    _next();
  }

  Future<void> stop() async {
    player.stop();
    for (final r in _runs.values) {
      r
        ..stopped = true
        ..swarm?.cancel()
        ..poke();
    }
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    for (final t in _pokes.values) {
      t.cancel();
    }
    _pokes.clear();
    _saveSoon?.cancel();
    if (_started) _saveNow();
    _all.clear();
    RnsService.instance.removeFileSource(this);
    _started = false;
  }

  /// Adds a file to the downloads, or wakes it when it is there: [now] puts
  /// it before the others (somebody wants to open it).
  TorrentDownload add({
    required String x6,
    required String name,
    required String path,
    required String shaHex,
    required int size,
    String ext = '',
    String? pieceList,
    PieceOrder order = PieceOrder.any,
    bool now = false,
    bool hosted = false,
  }) {
    final sha = shaHex.toLowerCase();
    var d = byHash(sha);
    if (d == null) {
      final segments = [
        torrentSafeName(name.trim().isEmpty ? x6 : name),
        for (final s in path.split('/'))
          if (s.isNotEmpty) torrentSafeName(s)
      ];
      d = TorrentDownload(
          x6: x6,
          name: name,
          path: path,
          shaHex: sha,
          size: size,
          ext: ext,
          pieceList: pieceList,
          order: order,
          hosted: hosted,
          file: _free('$_root/${segments.join('/')}'));
      now ? _all.insert(0, d) : _all.add(d);
    } else {
      if (!hosted) d.hosted = false; // asked for now: it stays
      setOrder(sha, order);
      if (d.state == TorrentState.paused || d.state == TorrentState.failed) {
        d
          ..state = TorrentState.waiting
          ..error = null;
      }
      if (now && !_runs.containsKey(sha)) {
        _all
          ..remove(d)
          ..insert(0, d);
      }
      _runs[sha]?.poke();
    }
    _say(d);
    _save();
    _next(over: now ? d : null);
    return d;
  }

  /// A path nothing is at: `name (2).ext` when another file has it.
  String _free(String want) {
    var p = want;
    final slash = want.lastIndexOf('/');
    final dot = want.lastIndexOf('.');
    final cut = dot > slash + 1 ? dot : want.length;
    for (var n = 2;
        _all.any((d) => d.file == p) ||
            FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound;
        n++) {
      p = '${want.substring(0, cut)} ($n)${want.substring(cut)}';
    }
    return p;
  }

  void pause(String sha) {
    final d = byHash(sha);
    if (d == null || d.over) return;
    d
      ..state = TorrentState.paused
      ..speed = 0
      ..sources = const [];
    _runs[d.shaHex]
      ?..stopped = true
      ..swarm?.cancel()
      ..poke();
    _say(d);
    _save();
    _next();
  }

  void resume(String sha) {
    final d = byHash(sha);
    if (d == null) return;
    if (d.state != TorrentState.paused && d.state != TorrentState.failed) return;
    d
      ..state = TorrentState.waiting
      ..error = null;
    _say(d);
    _save();
    _next();
  }

  /// Takes [sha] off the list; what is not finished is deleted, a finished
  /// file only when [deleteFile].
  Future<void> remove(String sha, {bool deleteFile = false}) async {
    final d = byHash(sha);
    if (d == null) return;
    pause(sha);
    player.gone(d.shaHex);
    _all.remove(d);
    _saveNow();
    await _ended[d.shaHex]?.future;
    await _erase(d, whole: deleteFile);
    _say(d);
  }

  /// What is not finished of [d], and its finished file when [whole].
  static Future<void> _erase(TorrentDownload d, {bool whole = false}) async {
    for (final p in [
      '${d.file}.part',
      TorrentPart.haveOf('${d.file}.part'),
      if (whole) d.file
    ]) {
      try {
        await File(p).delete();
      } catch (_) {/* not there */}
    }
  }

  void setOrder(String sha, PieceOrder order, {int? fromByte}) {
    final d = byHash(sha);
    if (d == null) return;
    d.order = order;
    final s = _runs[d.shaHex]?.swarm;
    if (s != null) {
      s.order = order;
      if (fromByte != null) s.head = fromByte ~/ s.pieceSize;
    }
    _save();
  }

  /// The address a player on this device reads [sha] from, whether it is
  /// here or on its way: from now on it comes in order, from wherever the
  /// player is (torrent_play_io.dart). Null when it is not a download.
  Future<Uri?> play(String sha) async {
    final d = byHash(sha);
    if (d == null) return null;
    final p = player
      ..wanted ??= (sha, at) => setOrder(sha, PieceOrder.sequential, fromByte: at);
    if (d.state != TorrentState.done) {
      setOrder(sha, PieceOrder.sequential, fromByte: 0);
      resume(sha);
    }
    final part = '${d.file}.part';
    final had = d.pieceList == null
        ? const <int>{}
        : await TorrentPart.have(part, d.size);
    if (!await p.open(d.shaHex)) return null;
    // From here each piece is told; what came until now is said at once.
    final url = p.urlOf(PlayFile(
        sha: d.shaHex,
        name: d.file.split('/').last,
        file: d.file,
        size: d.size,
        pieceSize: pieceSizeForFile(d.size),
        pieces: d.state == TorrentState.done
            ? null
            : {...had, ...?_runs[d.shaHex]?.pieces}));
    if (d.pieceList == null && d.have > 0) p.upTo(d.shaHex, d.have);
    return url;
  }

  TorrentPlay player = TorrentPlay.instance;

  // ── The queue ───────────────────────────────────────────────────────────

  final Map<String, Completer<void>> _ended = {};

  void _next({TorrentDownload? over}) {
    if (!_started) return;
    // One that somebody waits for does not wait for the others.
    if (over != null &&
        over.state == TorrentState.waiting &&
        !_runs.containsKey(over.shaHex)) {
      _begin(over);
    }
    for (final d in _all) {
      // Those that only look for a holder do not take a place.
      final busy =
          _all.where((x) => _runs.containsKey(x.shaHex) && x.state != TorrentState.finding);
      if (busy.length >= atOnce) break;
      if (d.state != TorrentState.waiting || _runs.containsKey(d.shaHex)) {
        continue;
      }
      _begin(d);
    }
    final want = _runs.isNotEmpty;
    if (want != _held) {
      _held = want;
      unawaited(want
          ? CoreHost.keepAlive.hold('torrents')
          : CoreHost.keepAlive.release('torrents'));
    }
  }

  void _begin(TorrentDownload d) {
    final run = _runs[d.shaHex] = _Run();
    final ended = _ended[d.shaHex] = Completer<void>();
    unawaited(_fetch(d, run).catchError((Object e) {
      // The disk is what fails here: full, taken out, not allowed.
      LogService.instance.add('torrents: ${_tag(d)}: $e');
      if (!run.stopped) {
        d
          ..state = TorrentState.failed
          ..error = '$e';
      }
    }).whenComplete(() {
      _runs.remove(d.shaHex);
      _ended.remove(d.shaHex);
      ended.complete();
      d
        ..speed = 0
        ..sources = d.state == TorrentState.done ? d.sources : const [];
      _say(d);
      _save();
      _next();
    }));
  }

  static String _tag(TorrentDownload d) => d.shaHex.substring(0, 8);

  Future<void> _fetch(TorrentDownload d, _Run run) async {
    await CoreHost.requestHub(
        'torrent:${_tag(d)}', const Duration(minutes: 30));
    final part = '${d.file}.part';
    await File(d.file).parent.create(recursive: true);
    for (var n = 0; !run.stopped;) {
      if (d.state == TorrentState.waiting) d.state = TorrentState.finding;
      _say(d);
      final before = d.have;
      final done = d.pieceList == null
          ? await _whole(d, run, part)
          : await _pieces(d, run, part);
      if (run.stopped) return;
      if (done) {
        d.state = TorrentState.checking;
        _say(d);
        if (await _finish(d, part)) return;
        // Whoever gave it is asked last from now on.
        if (d.pieceList == null) run.wrong.addAll(run.givers);
        run.givers.clear();
        continue;
      }
      // Nobody left to ask: look again later, sooner when it had moved.
      if (d.have > before) n = 0;
      d
        ..state = TorrentState.finding
        ..speed = 0;
      _say(d);
      _next(); // it leaves its place to another meanwhile
      run.wake = Completer<void>();
      await run.wake.future.timeout(
          lookAgain[min(n++, lookAgain.length - 1)],
          onTimeout: () {});
    }
  }

  /// Looks for holders and adds each to [to] as soon as it can be reached.
  /// Completes when all that were named were tried.
  Future<void> _find(TorrentDownload d, _Run run, void Function(SwarmSource) to) async {
    final me = self().split('-').first.toUpperCase();
    final tries = <Future<void>>[];
    final seen = <String>{};
    void named(String call, String by) {
      if (run.stopped || call == me || !seen.add(call)) return;
      tries.add(() async {
        final id = await tracker.reach(call, by);
        if (id == null) {
          LogService.instance
              .add('torrents: ${_tag(d)}: $call has it, not reached');
          return;
        }
        d.callOf[id.hexHash] = call;
        if (!run.stopped) to(SwarmSource(id, tier: tracker.tierOf(call)));
      }()
          .catchError((Object e) {
        LogService.instance.add('torrents: ${_tag(d)}: $call: $e');
      }));
    }

    for (final h in knownHolders?.call(d.x6) ?? const <String>[]) {
      final c = h.split('-').first.trim().toUpperCase();
      if (c.isNotEmpty) named(c, '');
    }
    await tracker.holders(xprsFileRefOf(d.shaHex, d.ext), named);
    await Future.wait(tries);
  }

  // ── In pieces, from everybody ───────────────────────────────────────────

  Future<bool> _pieces(TorrentDownload d, _Run run, String part) async {
    final found = _Sources();
    PieceSwarm? swarm;
    final first = Completer<void>();
    void to(SwarmSource s) {
      found.add(s);
      swarm?.add([s]);
      if (!first.isCompleted) first.complete();
    }

    final finding = _find(d, run, to).whenComplete(found.end);
    await Future.any([first.future, finding]);
    if (run.stopped || found.all.isEmpty) return false;
    final hashes = await _listOf(d, found);
    if (run.stopped || hashes == null) return false;

    final pieceSize = pieceSizeForFile(d.size);
    run.pieces
      ..clear()
      ..addAll(await TorrentPart.have(part, d.size));
    final out = await TorrentPart.open(part, d.size, pieceSize, hashes);
    int bytesOf(int i) => min(pieceSize, d.size - i * pieceSize);
    d.have = run.pieces.fold(0, (n, i) => n + bytesOf(i));
    if (d.have > 0) onHolding?.call(d.x6);
    final rate = _Rate(d.have);
    try {
      final s = swarm = run.swarm = swarmFor(
          fileHash: _bytes(d.shaHex),
          size: d.size,
          pieceSize: pieceSize,
          hashes: hashes,
          already: run.pieces,
          order: d.order,
          verify: (i, bytes) async {
            if (!await out.put(i, bytes)) return false;
            if (run.pieces.add(i)) {
              if (player.plays(d.shaHex)) player.piece(d.shaHex, i);
              final had = d.have;
              d.have += bytes.length;
              d.state = TorrentState.loading;
              CollectionStats.instance.receivedBytes(bytes.length);
              if (had == 0) onHolding?.call(d.x6);
            }
            return true;
          },
          onProgress: () {
            d.speed = rate.at(d.have);
            d.sources = run.swarm?.sources ?? const [];
            _sayBytes(d);
          });
      if (s == null) return false; // Reticulum is not up
      s.add(found.all);
      // More holders, now and then and when the network changes.
      unawaited(() async {
        await finding;
        while (identical(run.swarm, s) && !run.stopped && !s.complete) {
          run.wake = Completer<void>();
          await run.wake.future.timeout(lookWhileLoading, onTimeout: () {});
          if (!identical(run.swarm, s) || run.stopped || s.complete) return;
          await _find(d, run, (x) => s.add([x]));
        }
      }());
      return await s.run(patience: const Duration(seconds: 20));
    } finally {
      run.swarm = null;
      run.poke();
      await out.close();
    }
  }

  /// The piece list of [d]: kept here, or read from whoever has it. Checked
  /// against the hash the torrent's owner signed.
  Future<Uint8List?> _listOf(TorrentDownload d, _Sources from) async {
    final ph = d.pieceList!;
    final want = pieceCountFor(d.size, pieceSizeForFile(d.size)) * 32;
    final at = File(TorrentLists.pathOf('$dir/pieces', ph));
    if (await at.exists() && await at.length() == want) {
      return TorrentLists.read(at.path, want);
    }
    final tried = <String>{};
    while (true) {
      final w = await _first(from, tried, ph, want, 0);
      if (w == null) return null;
      final b = BytesBuilder(copy: false)..add(w.$2);
      while (b.length < want) {
        final r = await rangeOf(
            w.$1.identity, _bytes(ph), b.length, min(1 << 20, want - b.length));
        if (r == null || r.bytes.isEmpty || r.size != want) break;
        b.add(r.bytes);
      }
      if (b.length != want) continue;
      final list = b.takeBytes();
      if (TorrentLists.keep('$dir/pieces', list) == ph) return list;
      LogService.instance.add('torrents: ${_tag(d)}: a piece list that is '
          'not the one its owner signed');
    }
  }

  /// How many sources are asked for the same first bytes at once, and how
  /// many bytes that are.
  static const int askedBeside = 4, firstBytes = 1 << 18;

  /// The first of [from] to answer for the bytes at [offset] of the file
  /// [shaHex] of [size], not in [tried], which it fills. Null when there is
  /// none and none is looked for any more.
  ///
  /// Several at once: a holder that has gone answers with silence, which
  /// takes a quarter of a minute to tell, and a file many people had is
  /// named by many who have gone. One after another, a picture of 2 MB was
  /// not here after three minutes, with its owner online (2026-12-28).
  Future<(SwarmSource, Uint8List)?> _first(_Sources from, Set<String> tried,
      String shaHex, int size, int offset) {
    final won = Completer<(SwarmSource, Uint8List)?>();
    var going = 0;
    void more() {
      if (won.isCompleted) return;
      for (final s in [...from.all]..sort((a, b) => a.tier.compareTo(b.tier))) {
        if (going >= askedBeside) break;
        if (!tried.add(s.identity.hexHash)) continue;
        going++;
        unawaited(() async {
          try {
            final r = await rangeOf(s.identity, _bytes(shaHex), offset,
                min(firstBytes, size - offset));
            if (r != null && r.bytes.isNotEmpty && r.size == size && !won.isCompleted) {
              won.complete((s, r.bytes));
            }
          } catch (_) {
            // Not this one.
          }
          going--;
          more();
        }());
      }
      if (going == 0 && from.ended && !won.isCompleted) won.complete(null);
    }

    from.onNew = more;
    more();
    return won.future;
  }

  // ── A small file, whole ─────────────────────────────────────────────────

  Future<bool> _whole(TorrentDownload d, _Run run, String part) async {
    final found = _Sources();
    unawaited(_find(d, run, found.add).whenComplete(found.end));
    final tried = {...run.wrong};
    final f = File(part);
    final rate = _Rate(d.have);
    while (!run.stopped) {
      var at = await f.exists() ? await f.length() : 0;
      if (at > d.size) {
        await f.delete();
        at = 0;
      }
      d.have = at;
      if (at == d.size) return true;
      final w = await _first(found, tried, d.shaHex, d.size, at);
      if (w == null) {
        run.wrong.clear(); // nobody else had it
        return false;
      }
      if (run.stopped) return false;
      run.givers.add(w.$1.identity.hexHash);
      final sink = f.openWrite(mode: FileMode.append);
      try {
        Uint8List? bytes = w.$2;
        while (bytes != null) {
          sink.add(bytes);
          at += bytes.length;
          d
            ..have = at
            ..state = TorrentState.loading
            ..speed = rate.at(at);
          if (player.plays(d.shaHex)) {
            await sink.flush();
            player.upTo(d.shaHex, at);
          }
          CollectionStats.instance.receivedBytes(bytes.length);
          _sayBytes(d);
          bytes = null;
          if (at < d.size && !run.stopped) {
            final r = await rangeOf(w.$1.identity, _bytes(d.shaHex), at,
                min(1 << 20, d.size - at));
            if (r != null && r.bytes.isNotEmpty && r.size == d.size) bytes = r.bytes;
          }
        }
      } finally {
        await sink.close();
      }
    }
    return false;
  }

  /// All the bytes are here: the whole file is hashed and takes its name.
  Future<bool> _finish(TorrentDownload d, String part) async {
    if (d.size == 0) await File(part).writeAsBytes(const []);
    final got = await offThread(flashSha256OfFile, part);
    if (got != d.shaHex) {
      LogService.instance.add('torrents: ${_tag(d)}: it does not hash to its '
          'name; what is wrong is fetched again');
      if (d.pieceList != null) {
        final list = await TorrentLists.read(
            TorrentLists.pathOf('$dir/pieces', d.pieceList!),
            pieceCountFor(d.size, pieceSizeForFile(d.size)) * 32);
        final n = await offThread(TorrentPart.recheck,
            (part: part, pieceSize: pieceSizeForFile(d.size), hashes: list));
        if (n * 32 == list.length) {
          // Every piece is what was signed and the file is not: the list is
          // not this file's, and no download can put that right.
          throw StateError('the torrent does not describe this file');
        }
      } else {
        await File(part).delete();
        d.have = 0;
      }
      return false;
    }
    await File(part).rename(d.file);
    try {
      await File(TorrentPart.haveOf(part)).delete();
    } catch (_) {/* a small file has none */}
    d
      ..state = TorrentState.done
      ..have = d.size;
    player.whole(d.shaHex);
    LogService.instance.add('torrents: ${d.path}: ${d.size} bytes, complete');
    onHolding?.call(d.x6);
    return true;
  }

  // ── Serving what is here, finished or not ───────────────────────────────

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final hex = _hex(fileHash);
    final d = byHash(hex);
    if (d != null && !(gives?.call(d.x6) ?? true)) return null;
    if (d == null) {
      final f = File(TorrentLists.pathOf('$dir/pieces', hex));
      return await f.exists()
          ? PieceMask.full(await f.length(), pieceSize)
          : null;
    }
    if (d.state == TorrentState.done) {
      return PieceMask.full(d.size, pieceSize);
    }
    if (d.pieceList == null || pieceSize != pieceSizeForFile(d.size)) {
      return null;
    }
    final have = _runs[d.shaHex]?.pieces ??
        await TorrentPart.have('${d.file}.part', d.size);
    if (have.isEmpty) return null;
    final m = PieceMask.empty(d.size, pieceSize);
    have.toList().forEach(m.set);
    return m;
  }

  @override
  Future<Uint8List?> readRangeAsync(
      Uint8List fileHash, int offset, int length) async {
    final hex = _hex(fileHash);
    final d = byHash(hex);
    if (d != null && !(gives?.call(d.x6) ?? true)) return null;
    var at = TorrentLists.pathOf('$dir/pieces', hex);
    if (d != null) {
      at = d.file;
      if (d.state != TorrentState.done) {
        if (d.pieceList == null) return null;
        // Only what was verified leaves this device.
        final size = pieceSizeForFile(d.size);
        final have = _runs[d.shaHex]?.pieces ??
            await TorrentPart.have('${d.file}.part', d.size);
        for (var i = offset ~/ size; i * size < offset + length; i++) {
          if (!have.contains(i)) return null;
        }
        at = '${d.file}.part';
      }
    }
    RandomAccessFile? raf;
    try {
      raf = await File(at).open();
      await raf.setPosition(offset);
      final b = await raf.read(length);
      if (d != null) CollectionStats.instance.sentBytes(b.length);
      return b;
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  // ── Telling and keeping ─────────────────────────────────────────────────

  void _pokeAll() {
    for (final r in _runs.values) {
      r.poke();
    }
  }

  void _say(TorrentDownload d) {
    _pokes.remove(d.shaHex)?.cancel();
    if (!_changes.isClosed) _changes.add(d);
  }

  /// Bytes came: said at most three times a second, once per file.
  void _sayBytes(TorrentDownload d) {
    _pokes[d.shaHex] ??= Timer(const Duration(milliseconds: 330), () {
      _pokes.remove(d.shaHex);
      if (!_changes.isClosed) _changes.add(d);
    });
    _save();
  }

  void _save() => _saveSoon ??= Timer(const Duration(seconds: 5), () {
        _saveSoon = null;
        _saveNow();
      });

  void _saveNow() {
    final at = dir;
    if (at == null) return;
    try {
      CollectionState.at(at)
          .put('downloads', [for (final d in _all) d.toJson()]);
    } catch (e) {
      LogService.instance.add('torrents: downloads not saved: $e');
    }
  }

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Uint8List _bytes(String hex) => Uint8List.fromList([
        for (var i = 0; i + 1 < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ]);
}

/// Bytes a second over the last ten seconds or so.
class _Rate {
  _Rate(int start) {
    _points.add((DateTime.now().millisecondsSinceEpoch, start));
  }
  final List<(int, int)> _points = [];

  int at(int bytes) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _points.add((now, bytes));
    while (_points.length > 2 && now - _points[1].$1 > 10000) {
      _points.removeAt(0);
    }
    final (t, b) = _points.first;
    return now - t < 200 ? 0 : (bytes - b) * 1000 ~/ (now - t);
  }
}

/// The holders found so far for one file, and whether more may come.
class _Sources {
  final List<SwarmSource> all = [];
  bool ended = false;

  /// Told of each new one, and of the end.
  void Function()? onNew;

  void add(SwarmSource s) {
    all.add(s);
    onNew?.call();
  }

  void end() {
    ended = true;
    onNew?.call();
  }
}
