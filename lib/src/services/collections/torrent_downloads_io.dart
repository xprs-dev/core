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
 *   - The folder looks like the torrent: a file that lies at its place
 *     already with the right hash is taken as it is, one the torrent calls
 *     something else now is called that here, and one it lists twice is here
 *     twice ([calledNow], [alsoAt]).
 *
 * Who uses it says where files go ([root], [place]) and hears of changes on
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
import '../power_state.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import '../xprs/xprs_knock.dart';
import '../xprs/xprs_monitor.dart';
import 'collection_door_io.dart' show CollectionDoor;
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

/// Why nobody gives a download yet, when a holder is known: it is asked to come
/// up; its owner is asked; its owner said no; it does not answer.
enum TorrentWait { waking, asking, refused, away }

typedef TorrentAlso = ({String x6, String name, String path, String file});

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
    this.door = false,
    int? addedMs,
  }) : addedMs = addedMs ?? DateTime.now().millisecondsSinceEpoch;

  /// The torrent, what it is called, and the file's path in it.
  String x6, name, path;
  final String shaHex, ext;
  final int size;

  /// The hash of its piece list, as the torrent's owner signed it.
  final String? pieceList;

  /// Where it goes on this device.
  String file;

  /// What the torrent calls it since it was added: its place once it is whole.
  String? renamed;

  /// Where else it is on this device, because this torrent lists it twice or
  /// another one that is here lists it too: the torrent, its name, the path in
  /// it, the file ('' until it is there).
  List<TorrentAlso> also = const [];

  /// Its path in torrent [x6] is [path] here already, or will be.
  bool goesTo(String x6, String path) =>
      (x6 == this.x6 && path == (renamed ?? this.path)) ||
      also.any((a) => a.x6 == x6 && a.path == path);

  /// The folder its torrent's folder lies in: [file] without the torrent and
  /// the path.
  String get under {
    var at = file;
    final up = path.split('/').where((s) => s.isNotEmpty).length + 1;
    for (var i = 0; i < up; i++) {
      final cut = at.lastIndexOf('/');
      if (cut <= 0) return at;
      at = at.substring(0, cut);
    }
    return at;
  }
  PieceOrder order;
  TorrentState state;

  /// Bytes here, verified (a small file's as they came).
  int have;
  final int addedMs;

  /// Taken for others, because the torrent is followed (torrent_hosting.dart),
  /// and not because somebody here asked for it: it goes with the follow.
  bool hosted;

  /// Of a private torrent: it comes through the door of whoever shares it
  /// ([TorrentDownloads.atDoor]), nobody else is asked for it, and this device
  /// gives it to nobody.
  bool door;
  String? error;

  /// While it is [TorrentState.finding]: what its holders said to a request
  /// ([TorrentDownloads.knock]), by callsign.
  final Map<String, TorrentWait> _waits = {};

  /// The best of them; null when nobody who has it is known.
  ({TorrentWait why, String who})? get waits {
    for (final w in TorrentWait.values) {
      for (final e in _waits.entries) {
        if (e.value == w) return (why: w, who: e.key);
      }
    }
    return null;
  }

  /// Nothing comes, and it is not over: a holder may be connected and wait for
  /// its owner.
  bool get _waiting => !over && state != TorrentState.paused && state != TorrentState.checking && speed == 0;

  /// What another program of this person says of it ([told]).
  void waitsFor(String? why, String who) {
    _waits.clear();
    for (final w in TorrentWait.values) {
      if (w.name == why) _waits[who] = w;
    }
  }

  /// Bytes a second over the last few seconds, and who gives them.
  int get speed => DateTime.now().millisecondsSinceEpoch - _speedAt < 6000 ? _speed : 0;
  set speed(int v) {
    _speed = v;
    _speedAt = DateTime.now().millisecondsSinceEpoch;
  }

  /// Said when bytes come, so nothing says it when none do.
  int _speed = 0, _speedAt = 0;
  List<SwarmSourceStatus> sources = const [];
  final Map<String, String> callOf = {}; // identity -> callsign

  /// Who gives it, when another program of this person loads it and says so
  /// (torrent_twin_io.dart); else [sources] has them.
  List<({String who, bool direct})>? told;

  /// Whoever gives bytes of it now, each once.
  Map<String, bool> get givers => {
        for (final s in sources) if (s.connected) s.identity.hexHash: s.direct,
        for (final t in told ?? const <({String who, bool direct})>[]) t.who: t.direct,
      };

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
        if (door) 'door': true,
        if (renamed != null) 'renamed': renamed,
        if (also.isNotEmpty) 'also': [for (final a in also) [a.x6, a.name, a.path, a.file]],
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
      door: j['door'] == true,
      addedMs: (j['at'] as num?)?.toInt(),
    )
      ..renamed = j['renamed'] as String?
      ..also = [
        for (final a in (j['also'] as List? ?? const []))
          if (a is List && a.length == 4)
            (x6: '${a[0]}', name: '${a[1]}', path: '${a[2]}', file: '${a[3]}')
      ];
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
        if (_waiting)
          if (waits case final w?)
            ...{'wait': w.why.name, 'who': w.who, 'words': torrentWaitWords(w.why, w.who)},
      };

  /// For a screen or a remote reader.
  Map<String, Object?> view() => {
        ...toJson(),
        'speed': speed,
        if (error != null) 'error': error,
        if (_waiting)
          if (waits case final w?)
            ...{'wait': w.why.name, 'who': w.who, 'words': torrentWaitWords(w.why, w.who)},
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

  /// Whoever gave bytes of it, as they are asked again for the next file.
  final Map<String, SwarmSource> gave = {};

  bool stopped = false;
  PieceSwarm? swarm;

  /// Holders being asked to come up now, each once at a time.
  final Set<String> knocking = {};

  /// Puts a holder that was named before to work again, by callsign: it said yes
  /// while this run was busy with others.
  final Map<String, void Function()> back = {};
  final Set<int> pieces = {};
  Completer<void> wake = Completer<void>();
  void poke() {
    if (!wake.isCompleted) wake.complete();
  }

  final Completer<void> _halt = Completer<void>();

  /// Ends it, whatever it waits for: a holder that says nothing kept a file
  /// that was paused, removed or moved busy for a minute and a half.
  void stop() {
    stopped = true;
    swarm?.cancel();
    poke();
    if (!_halt.isCompleted) _halt.complete();
  }

  /// [answer], or null as soon as this run was stopped.
  Future<T?> or<T>(Future<T?> answer) =>
      Future.any([answer, _halt.future.then((_) => null)]);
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

  /// Is [root] a folder a person chose? Then it is never made here: when it is
  /// missing its disk is not there, and nothing goes to the disk under it.
  bool rootChosen = false;

  /// Is [root] only what would be taken, with nobody asked yet? Then it may be
  /// made, though [rootChosen].
  bool Function() rootSuggested = () => false;

  /// Is a file that is here with one torrent put into the folder of another
  /// that lists it too (the same bytes, or a copy where the disk knows no
  /// links)? A phone does not: its shared storage knows none.
  bool wholeFolders = false;

  /// Torrents that lie somewhere else than in [root].
  final Map<String, String> _places = {};

  String? dir;
  final List<TorrentDownload> _all = [];
  final Map<String, _Run> _runs = {};

  /// Who gave a file of a torrent lately, by torrent: asked first for its next
  /// ones. A folder of many small files took a search of its own for each, and
  /// a try at everybody who has gone (2026-12-29).
  final Map<String, Map<String, ({SwarmSource source, String call})>> _gave = {};

  /// How many of them are kept for a torrent, and how long they have to answer
  /// before the archives are asked as well.
  static const int gaveMost = 4;
  static Duration gaveWithin = const Duration(seconds: 2);

  void _gaveOne(TorrentDownload d, _Run run) {
    if (run.gave.isEmpty) return;
    final now = _gave[d.x6] ??= {};
    run.gave.forEach((id, s) {
      now.remove(id); // the latest is the last one
      now[id] = (source: s, call: d.callOf[id] ?? '');
    });
    while (now.length > gaveMost) {
      now.remove(now.keys.first);
    }
  }

  /// Those of the torrent of [d] that gave another file, the latest first.
  List<SwarmSource> _gaveBefore(TorrentDownload d, _Run run) => [
        for (final e in [...?_gave[d.x6]?.entries].reversed)
          if (!run.wrong.contains(e.key))
            () {
              if (e.value.call.isNotEmpty) d.callOf[e.key] = e.value.call;
              return e.value.source;
            }(),
      ];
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

  // ── In turns with another program of this person (torrent_twin_io.dart) ──

  /// Waited for before a file is looked for or loaded.
  Future<void> Function(String sha)? before;

  /// Does the other program have this file on its way? Then it waits here.
  bool Function(String sha)? othersFirst;

  /// Where a file lies that the other one has whole.
  String? Function(String sha)? wholeThere;

  /// What waited goes on when it can.
  void goOn() => _next();

  /// Stops loading [sha] here, without a word in the list: the other one has it
  /// now. Done when nothing of it is written any more.
  Future<void> letGo(String sha) async {
    final d = byHash(sha), run = _runs[sha];
    if (d == null || run == null) return;
    if (!d.over && d.state != TorrentState.paused) d.state = TorrentState.waiting;
    run.stop();
    await _ended[sha]?.future;
  }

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

  /// [length] bytes at [offset] of a private torrent's file, at the door of
  /// whoever shares it. Null: it did not answer; no bytes: it said no.
  Future<({int status, Uint8List? bytes})?> Function(TorrentDownload d, int offset, int length)? atDoor;

  /// Who shares private torrent [x6] with this person, and the callsign they
  /// are let in by.
  ({String holder, String self})? Function(String x6)? doorOf;

  /// Asks a holder that gave nothing by itself for a file: a phone asleep comes
  /// up for it (XprsKnock). Null: nobody is asked.
  Future<KnockAnswer> Function(String holder,
      {required String self,
      required String ref,
      String namedBy,
      void Function(KnockAnswer)? later})? knock = XprsKnock.instance.ask;

  /// How long a holder has to give by itself before it is asked, how often it
  /// is asked about one torrent, and how long it has to appear after a yes.
  static Duration knockAfter = const Duration(seconds: 4);
  static Duration knockEvery = const Duration(minutes: 5);
  static Duration upWithin = const Duration(seconds: 40);

  /// What a holder said about a torrent, and when: a question is about the
  /// torrent, not about each of its files.
  final Map<String, ({KnockAnswer? said, int at, Completer<KnockAnswer> done})> _said = {};

  /// Waits for a way to [holder] that is newer than its yes.
  Future<bool> Function(String holder, Duration within) whenThere =
      (c, d) => RnsService.instance.filesPathAnew(c, d);

  /// [holder] is asked for [d] when it gives nothing by itself. True: it said
  /// yes, and is there.
  Future<bool> _wake(TorrentDownload d, _Run run, String holder, String by,
      {String? as, bool now = false}) async {
    final ask = knock;
    if (ask == null || d.hosted || !run.knocking.add(holder)) return false;
    void waits(TorrentWait? w) {
      if (d._waits[holder] == w) return;
      w == null ? d._waits.remove(holder) : d._waits[holder] = w;
      if (!run.stopped) _say(d);
    }

    try {
      final had = d.have;
      if (!now) {
        await run.or(Future<void>.delayed(knockAfter));
        if (run.stopped || d.have > had || d.state == TorrentState.loading) return false;
      }
      final key = '$holder|${d.x6}';
      final at = DateTime.now().millisecondsSinceEpoch;
      final before = _said[key];
      final again = before == null || at - before.at > knockEvery.inMilliseconds;
      Completer<KnockAnswer> done = again ? Completer<KnockAnswer>() : before.done;
      if (again) {
        void said(KnockAnswer a) {
          _said[key] = (said: a, at: DateTime.now().millisecondsSinceEpoch, done: done);
          if (!done.isCompleted) done.complete(a);
        }

        _said[key] = (said: null, at: at, done: done);
        if (_said.length > 512) _said.remove(_said.keys.first);
        waits(TorrentWait.waking);
        unawaited(ask(holder,
            self: as ?? self(),
            ref: xprsFileRefOf(d.shaHex, d.ext),
            namedBy: by,
            later: (a) {
              // The owner answered, or an answer came late: every file of the
              // torrent that waits looks again.
              _said[key] = (said: a, at: DateTime.now().millisecondsSinceEpoch, done: Completer()..complete(a));
              for (final x in _all) {
                if (x.x6 != d.x6 || !_runs.containsKey(x.shaHex)) continue;
                _saidOf(x, holder, a);
                final r = _runs[x.shaHex]!..poke();
                if (a != KnockAnswer.gives) continue;
                unawaited(whenThere(holder, upWithin).then((_) {
                  if (!r.stopped) r.back[holder]?.call();
                }, onError: (_) {}));
              }
            }).then(said, onError: (Object e) {
          LogService.instance.add('torrents: ${_tag(d)}: $holder not asked: $e');
          said(KnockAnswer.silent);
        }));
      } else if (!done.isCompleted) {
        waits(TorrentWait.waking);
      }
      final fresh = !done.isCompleted;
      final a = await run.or<KnockAnswer>(done.future);
      if (a == null || run.stopped) return false;
      _saidOf(d, holder, a);
      _say(d);
      if (a != KnockAnswer.gives) return false;
      waits(TorrentWait.waking);
      final there = await run.or(whenThere(holder, upWithin)) ?? false;
      if (!there) waits(TorrentWait.away);
      // The round it was asked in may be over: the next one begins now.
      if (there && fresh) scheduleMicrotask(run.poke);
      return there;
    } finally {
      run.knocking.remove(holder);
    }
  }

  static void _saidOf(TorrentDownload d, String holder, KnockAnswer a) {
    final w = switch (a) {
      KnockAnswer.gives => TorrentWait.waking,
      KnockAnswer.asking => TorrentWait.asking,
      KnockAnswer.refuses => TorrentWait.refused,
      KnockAnswer.busy || KnockAnswer.silent => TorrentWait.away,
      KnockAnswer.hasNot => null,
    };
    w == null ? d._waits.remove(holder) : d._waits[holder] = w;
  }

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

  /// Every place of torrent [x6] a download is for: one file may be in it twice,
  /// or have come with another torrent.
  Iterable<({TorrentDownload d, String path})> placesOf(String x6) sync* {
    for (final d in _all) {
      if (d.x6 == x6) yield (d: d, path: d.renamed ?? d.path);
      for (final a in d.also) {
        if (a.x6 == x6) yield (d: d, path: a.path);
      }
    }
  }

  String get _root => root?.call() ?? '$dir/files';

  /// The folder the folder of torrent [x6] is made in.
  String rootOf(String x6) => _places[x6] ?? _root;

  /// The downloads that lie in another folder than [root] now, and were not
  /// sent there ([place]).
  List<TorrentDownload> get elsewhere => [
        for (final d in _all)
          if (d.under != _root && d.under != _places[d.x6]) d
      ];

  /// Torrent [x6] goes to [folder] from now on; null: where all of them go.
  /// What is here of it stays where it is.
  void place(String x6, String? folder) {
    folder == null || folder == _root ? _places.remove(x6) : _places[x6] = folder;
    _save();
  }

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
      for (final e in (st.get('places') as Map? ?? const {}).entries) {
        _places['${e.key}'] = '${e.value}';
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
    // A finished file its owner deleted or moved is not a download any more;
    // one on a disk that is not there now still is.
    for (final d in _all.toList()) {
      if (d.state == TorrentState.done &&
          !await File(d.file).exists() &&
          (!rootChosen || await Directory(d.under).exists())) {
        _all.remove(d);
      }
    }
    RnsService.instance.addFileSource(this);
    PowerState.instance.profile.addListener(_onProfile);
    _subs
      ..add(RnsService.instance.uplinkUps.listen((_) => _pokeAll()))
      ..add(RnsService.instance.relayPeerFound.listen((_) => _pokeAll()));
    _next();
  }

  Future<void> stop() async {
    PowerState.instance.profile.removeListener(_onProfile);
    player.stop();
    for (final r in _runs.values) {
      r.stop();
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
    _places.clear();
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
    bool door = false,
  }) {
    final sha = shaHex.toLowerCase();
    var d = byHash(sha);
    if (d == null) {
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
          door: door,
          // What lies there on the disk is looked at first (_there).
          file: _free(_placeOf(rootOf(x6), x6, name, path), disk: false));
      now ? _all.insert(0, d) : _all.add(d);
    } else {
      if (!hosted) d.hosted = false; // asked for now: it stays
      if (!door) d.door = false; // in an open torrent too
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

  /// [d] was taken for others and somebody here wants it now: it does not go
  /// with the follow any more.
  void askedFor(TorrentDownload d) {
    if (!d.hosted) return;
    d.hosted = false;
    _say(d);
    _save();
  }

  /// The folder of [file] below [root]. A [rootChosen] that is missing is a
  /// disk that is away: nothing goes to the disk under it.
  Future<void> _folderFor(String file, String root) async {
    if (rootChosen && !rootSuggested() && !await Directory(root).exists()) {
      throw StateError('the folder $root is not there');
    }
    await File(file).parent.create(recursive: true);
  }

  static String _placeOf(String root, String x6, String name, String path) => [
        root,
        torrentSafeName(name.trim().isEmpty ? x6 : name),
        for (final s in path.split('/'))
          if (s.isNotEmpty) torrentSafeName(s)
      ].join('/');

  /// A path nothing is at: `name (2).ext` when another file has it. [but]:
  /// this one's own place counts as free; [disk]: also what lies there and is
  /// no download.
  String _free(String want, {TorrentDownload? but, bool disk = true}) {
    var p = want;
    final slash = want.lastIndexOf('/');
    final dot = want.lastIndexOf('.');
    final cut = dot > slash + 1 ? dot : want.length;
    for (var n = 2;
        _all.any((d) => !identical(d, but) && (d.file == p || d.also.any((a) => a.file == p))) ||
            (disk && FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound);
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
    _runs[d.shaHex]?.stop();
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

  /// Holders of [sha] are looked for now, not when the wait is over.
  void lookNow(String sha) => _runs[sha.toLowerCase()]?.poke();

  /// Takes [sha] off the list; what is not finished is deleted, a finished
  /// file only when [deleteFile].
  Future<void> remove(String sha, {bool deleteFile = false}) async {
    final d = byHash(sha);
    if (d == null) return;
    // Another torrent has it here too: it stays, as that one's.
    final others = [for (final a in d.also) if (a.x6 != d.x6) a];
    final other = others.where((a) => a.file.isNotEmpty).firstOrNull;
    if (d.state == TorrentState.done && other != null) {
      final gone = [d.file, for (final a in d.also) if (a.x6 == d.x6) a.file];
      d
        ..also = [for (final a in d.also) if (a.x6 != d.x6 && a != other) a]
        ..x6 = other.x6
        ..name = other.name
        ..path = other.path
        ..file = other.file;
      _saveNow();
      // Two torrents of one name have it at one place.
      if (deleteFile) await _deleteFrom(d, gone.toSet().difference({d.file, for (final a in d.also) a.file}));
      _say(d);
      return;
    }
    pause(sha);
    player.gone(d.shaHex);
    _all.remove(d);
    _saveNow();
    await _ended[d.shaHex]?.future;
    await _erase(d, whole: deleteFile);
    if (deleteFile) await _leaveEmpty(d.file, d.under);
    _say(d);
    if (others.isEmpty) return;
    // It was on its way for another torrent too.
    final (:x6, :name, :path, file: _) = others.first;
    add(x6: x6, name: name, path: path, shaHex: d.shaHex, size: d.size, ext: d.ext,
        pieceList: d.pieceList, order: d.order, hosted: d.hosted)
      .also = others.sublist(1);
    _saveNow();
  }

  /// Nothing of torrent [x6] is wanted here any more: how many files that were.
  /// What another torrent has too stays with that one.
  Future<int> removeFrom(String x6, {bool deleteFile = false}) async {
    final n = placesOf(x6).length;
    for (final d in [for (final p in placesOf(x6)) p.d].toSet()) {
      if (d.x6 == x6) {
        await remove(d.shaHex, deleteFile: deleteFile);
        continue;
      }
      final gone = {for (final a in d.also) if (a.x6 == x6) a.file};
      d.also = [for (final a in d.also) if (a.x6 != x6) a];
      if (deleteFile) await _deleteFrom(d, gone.difference({d.file, for (final a in d.also) a.file}));
      _say(d);
    }
    _saveNow();
    return n;
  }

  /// What is not finished of [d], and its finished file when [whole].
  static Future<void> _erase(TorrentDownload d, {bool whole = false}) => _delete([
        '${d.file}.part',
        TorrentPart.haveOf('${d.file}.part'),
        if (whole) d.file,
        if (whole)
          for (final a in d.also) a.file
      ]);

  /// The files [gone] of another torrent [d] is in, and the folders they leave
  /// empty.
  Future<void> _deleteFrom(TorrentDownload d, Set<String> gone) async {
    await _delete(gone);
    for (final p in gone) {
      if (p.startsWith('${d.under}/')) await _leaveEmpty(p, d.under);
    }
  }

  static Future<void> _delete(Iterable<String> paths) async {
    for (final p in paths) {
      if (p.isEmpty) continue;
      try {
        await File(p).delete();
      } catch (_) {/* not there */}
    }
  }

  // ── The folder looks like the torrent ───────────────────────────────────

  /// Torrent [d] is of calls the file [path] now: it is called that here.
  Future<void> calledNow(TorrentDownload d, String path) async {
    d.renamed = path == d.path ? null : path;
    if (d.state == TorrentState.done) {
      try {
        final root = d.under, was = d.file, to = _named(d);
        if (to != was) await _move(was, to, root);
        _nameIs(d, to);
        await _leaveEmpty(was, root);
      } catch (e) {
        LogService.instance.add('torrents: ${_tag(d)}: not called $path here: $e');
      }
    }
    // One on its way takes the name when it is whole (_finish).
    _save();
    _say(d);
  }

  /// The place of [d] by the name its torrent has for it now.
  String _named(TorrentDownload d) =>
      _free(_placeOf(d.under, d.x6, d.name, d.renamed ?? d.path), but: d);
  static void _nameIs(TorrentDownload d, String file) => d
    ..path = d.renamed ?? d.path
    ..renamed = null
    ..file = file;

  /// Torrent [x6], called [name], lists the file of [d] at [path] too.
  Future<void> alsoAt(TorrentDownload d, String x6, String name, String path) async {
    if (!wholeFolders || d.goesTo(x6, path)) return;
    d.also = [...d.also, (x6: x6, name: name, path: path, file: '')];
    if (d.state == TorrentState.done) await _putAlso(d);
    _save();
  }

  Future<void> _putAlso(TorrentDownload d) async {
    for (final a in d.also) {
      if (a.file.isNotEmpty) continue;
      final root = a.x6 == d.x6 ? d.under : rootOf(a.x6);
      final want = _placeOf(root, a.x6, a.name, a.path);
      var to = want;
      try {
        if (await _same(want, d)) {
          // It lies there already.
        } else {
          to = _free(want);
          await _folderFor(to, root);
          await _link(d.file, to);
        }
        d.also = [
          for (final x in d.also)
            x == a ? (x6: a.x6, name: a.name, path: a.path, file: to) : x
        ];
      } catch (e) {
        LogService.instance.add('torrents: ${_tag(d)}: not at ${a.path} too: $e');
      }
    }
  }

  /// The same bytes under a second name, or a copy where the disk has no links.
  static Future<void> _link(String from, String to) async {
    if (!Platform.isWindows) {
      try {
        final r = await Process.run('ln', [from, to]);
        if (r.exitCode == 0) return;
      } on ProcessException {
        // No such program: a copy.
      }
    }
    await File(from).copy('$to.part');
    await File('$to.part').rename(to);
  }

  /// Moves a file to its place below [root], also to another disk.
  Future<void> _move(String from, String to, String root) async {
    await _folderFor(to, root);
    try {
      await File(from).rename(to);
    } on FileSystemException {
      if (!await File(from).exists()) rethrow;
      await File(from).copy('$to.new');
      await File('$to.new').rename(to);
      await File(from).delete();
    }
  }

  /// The folders [file] lay in below [root], when nothing is in them any more.
  static Future<void> _leaveEmpty(String file, String root) async {
    for (var at = File(file).parent; at.path.length > root.length && at.path.startsWith(root); at = at.parent) {
      try {
        await at.delete();
      } on FileSystemException {
        return; // something else is in it
      }
    }
  }

  /// Is the file at [path] the one [d] is?
  static Future<bool> _same(String path, TorrentDownload d) async {
    final f = File(path);
    if (!await f.exists() || await f.length() != d.size) return false;
    return await offThread(flashSha256OfFile, path) == d.shaHex;
  }

  /// The downloads [which] go to [folder], one file after another:
  /// killed in between, each is where its download says. What could not be
  /// moved stays, and is answered with the reason. [each]: how many are left.
  Future<List<String>> moveAll(Iterable<TorrentDownload> which, String folder,
      {void Function(int left)? each}) async {
    final mine = [...which];
    final kept = <String>[];
    var left = mine.length;
    for (final d in mine) {
      each?.call(left--);
      if (_placeOf(folder, d.x6, d.name, d.path) == d.file) continue; // it is there
      final went = _runs.containsKey(d.shaHex);
      if (went) {
        pause(d.shaHex);
        await _ended[d.shaHex]?.future;
      }
      try {
        final from = d.under, was = d.file;
        final want = _placeOf(folder, d.x6, d.name, d.path);
        final done = d.state == TorrentState.done;
        final there = done && await _same(want, d);
        final to = there ? want : _free(want, but: d);
        for (final end in done ? const [''] : const ['.part', '.part.have']) {
          if (there || !await File('$was$end').exists()) continue;
          await _move('$was$end', '$to$end', folder);
        }
        if (there) await _delete([was]);
        d.file = to;
        _saveNow();
        await _leaveEmpty(was, from);
        final also = <TorrentAlso>[];
        for (final a in d.also) {
          if (a.file.startsWith('$from/')) {
            await _delete([a.file]);
            await _leaveEmpty(a.file, from);
            also.add((x6: a.x6, name: a.name, path: a.path, file: ''));
          } else {
            also.add(a);
          }
        }
        d.also = also;
        await _putAlso(d);
      } catch (e) {
        kept.add('${d.file}: ${torrentDiskFault(e)}');
      }
      if (went) resume(d.shaHex);
    }
    _saveNow();
    return kept;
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

  /// Files taken for others wait while the device runs on its battery.
  bool Function() worksForOthers = () => PowerState.instance.worksForOthers;

  void _onProfile() {
    if (!worksForOthers()) {
      for (final d in _all.where((d) => d.hosted && _runs.containsKey(d.shaHex)).toList()) {
        d
          ..state = TorrentState.waiting
          ..speed = 0
          ..sources = const [];
        _runs[d.shaHex]?.stop();
        _say(d);
      }
      _save();
    }
    _next();
  }

  void _next({TorrentDownload? over}) {
    if (!_started) return;
    // One that somebody waits for does not wait for the others.
    if (over != null &&
        over.state == TorrentState.waiting &&
        !(othersFirst?.call(over.shaHex) ?? false) &&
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
      if (othersFirst?.call(d.shaHex) ?? false) continue;
      if (d.hosted && !worksForOthers()) continue;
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
          ..error = torrentDiskFault(e);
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
    if (before case final f?) {
      await run.or(f(d.shaHex));
      if (run.stopped || (othersFirst?.call(d.shaHex) ?? false)) return;
    }
    await CoreHost.requestHub(
        'torrent:${_tag(d)}', const Duration(minutes: 30));
    if (await _there(d, run)) return;
    if (run.stopped) return;
    final part = '${d.file}.part';
    await _folderFor(d.file, d.under);
    for (var n = 0; !run.stopped;) {
      if (d.state == TorrentState.waiting) d.state = TorrentState.finding;
      _say(d);
      final before = d.have;
      final done = d.door
          ? await _throughDoor(d, run, part)
          : d.pieceList == null
              ? await _whole(d, run, part)
              : await _pieces(d, run, part);
      if (run.stopped) return;
      if (done) {
        d
          ..state = TorrentState.checking
          ..speed = 0;
        _say(d);
        if (await _finish(d, part)) return _gaveOne(d, run);
        // Whoever gave it is asked last from now on.
        if (d.pieceList == null) {
          run.wrong.addAll(run.givers);
          _gave[d.x6]?.removeWhere((id, _) => run.givers.contains(id));
        }
        run.givers.clear();
        run.gave.clear();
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

  /// Lies [d] at its place already (the program with the window put it there,
  /// a disk was plugged in again)? Then nothing is fetched. A different file
  /// that has the name keeps it.
  Future<bool> _there(TorrentDownload d, _Run run) async {
    if (await FileSystemEntity.type(d.file) == FileSystemEntityType.notFound) {
      // The other program of this person has it, in a folder of its own.
      final other = wholeThere?.call(d.shaHex);
      if (other == null || other == d.file || !await _same(other, d) || run.stopped) return false;
      await _folderFor(d.file, d.under);
      await _link(other, d.file);
    }
    d.state = TorrentState.checking;
    _say(d);
    if (await _same(d.file, d)) {
      if (run.stopped) return true;
      await _delete(['${d.file}.part', TorrentPart.haveOf('${d.file}.part')]);
      LogService.instance.add('torrents: ${d.path}: here already');
      await _isHere(d);
      return true;
    }
    final was = d.file;
    d.file = _free(was);
    for (final end in const ['.part', '.part.have']) {
      if (await File('$was$end').exists()) await _move('$was$end', '${d.file}$end', d.under);
    }
    if (!run.stopped) d.state = TorrentState.waiting;
    return false;
  }

  /// [d] is here, whole and checked.
  Future<void> _isHere(TorrentDownload d) async {
    d
      ..state = TorrentState.done
      ..have = d.size;
    player.whole(d.shaHex);
    await _putAlso(d);
    if (!d.door) onHolding?.call(d.x6);
  }

  /// Looks for holders and adds each to [to] as soon as it can be reached.
  /// Completes when all that were named were tried.
  Future<void> _find(TorrentDownload d, _Run run, void Function(SwarmSource) to) async {
    await tracker.whenUp();
    if (run.stopped) return;
    final me = self().split('-').first.toUpperCase();
    final tries = <Future<void>>[];
    final seen = <String>{};
    void named(String call, String by) {
      if (run.stopped || call == me || !seen.add(call)) return;
      tries.add(() async {
        var id = await tracker.reach(call, by);
        void there() {
          final i = id;
          if (i == null || run.stopped) return;
          d.callOf[i.hexHash] = call;
          to(SwarmSource(i, tier: tracker.tierOf(call)));
        }

        run.back[call] = there;
        there();
        // It gives by itself, or it is asked to come up and give.
        if (await _wake(d, run, call, by, now: id == null)) {
          id ??= await tracker.reach(call, by);
          return there();
        }
        if (id == null) {
          LogService.instance
              .add('torrents: ${_tag(d)}: $call has it, not reached');
        }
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
      found.add(s); // named again: it is there now
      swarm?.add([s]);
      if (!first.isCompleted) first.complete();
    }

    _gaveBefore(d, run).forEach(to);
    final finding = _find(d, run, to).whenComplete(found.end);
    await run.or(Future.any([first.future, finding]));
    if (run.stopped || found.all.isEmpty) return false;
    final hashes = await run.or(_listOf(d, found));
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
    Object? refused;
    try {
      final s = swarm = run.swarm = swarmFor(
          fileHash: _bytes(d.shaHex),
          size: d.size,
          pieceSize: pieceSize,
          hashes: hashes,
          already: run.pieces,
          order: d.order,
          verify: (i, bytes) async {
            try {
              if (!await out.put(i, bytes)) return false;
            } catch (e) {
              refused = e; // the disk, not whoever gave the piece
              rethrow;
            }
            if (run.pieces.add(i)) {
              if (player.plays(d.shaHex)) player.piece(d.shaHex, i);
              final had = d.have;
              d.have += bytes.length;
              // A piece that was under way when it was paused does not start it again.
              if (!run.stopped) d.state = TorrentState.loading;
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
      final whole = await s.run(patience: const Duration(seconds: 20));
      if (refused case final e? when !run.stopped) throw e;
      return whole;
    } finally {
      for (final s in run.swarm?.sources ?? const <SwarmSourceStatus>[]) {
        if (s.bytes > 0) run.gave[s.identity.hexHash] = SwarmSource(s.identity, tier: s.tier);
      }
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
  /// none and none is looked for any more. [not] hears of each that did not.
  ///
  /// Several at once: a holder that has gone answers with silence, which
  /// takes a quarter of a minute to tell, and a file many people had is
  /// named by many who have gone. One after another, a picture of 2 MB was
  /// not here after three minutes, with its owner online (2026-12-28).
  Future<(SwarmSource, Uint8List)?> _first(_Sources from, Set<String> tried,
      String shaHex, int size, int offset, {void Function(SwarmSource)? not}) {
    final won = Completer<(SwarmSource, Uint8List)?>();
    var going = 0;
    void more() {
      if (won.isCompleted) return;
      for (final s in [...from.all]..sort((a, b) => a.tier.compareTo(b.tier))) {
        if (going >= askedBeside) break;
        if (from.again.remove(s.identity.hexHash)) tried.remove(s.identity.hexHash);
        if (!tried.add(s.identity.hexHash)) continue;
        going++;
        unawaited(() async {
          try {
            final r = await rangeOf(s.identity, _bytes(shaHex), offset,
                min(firstBytes, size - offset));
            if (r != null && r.bytes.isNotEmpty && r.size == size) {
              if (!won.isCompleted) won.complete((s, r.bytes));
            } else {
              not?.call(s);
            }
          } catch (_) {
            not?.call(s);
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

  // ── A file of a private torrent ─────────────────────────────────────────

  /// In order from the one door it comes through, going on where a break left
  /// it (performance.md 8.6).
  Future<bool> _throughDoor(TorrentDownload d, _Run run, String part) async {
    final ask = atDoor;
    if (ask == null) return false;
    await tracker.whenUp();
    final f = File(part);
    var at = await f.exists() ? await f.length() : 0;
    if (at > d.size) {
      await f.delete();
      at = 0;
    }
    d.have = at;
    final rate = _Rate(at);
    final sink = f.openWrite(mode: FileMode.append);
    try {
      var woken = false;
      for (var silent = 0; at < d.size;) {
        final r = await run.or(ask(d, at, min(CollectionDoor.rangeMax, d.size - at)));
        if (run.stopped) return false;
        final b = r?.bytes;
        // Not now: its owner is asked, or does not give it the way they are
        // connected.
        if (r == null || r.status == 429) {
          final o = doorOf?.call(d.x6);
          if (o != null && !woken && (woken = true) &&
              await _wake(d, run, o.holder, '', as: o.self, now: true)) continue;
          if (run.stopped || r != null) return false;
        }
        if (r != null && b == null) throw StateError('it is not shared with you any more');
        if (b == null || b.isEmpty) {
          // Asked again on a fresh link; three in a row and it is looked for later.
          if (++silent >= 3) return false;
          continue;
        }
        silent = 0;
        sink.add(b);
        at += b.length;
        d
          ..have = at
          ..state = run.stopped ? d.state : TorrentState.loading
          ..speed = run.stopped ? 0 : rate.at(at);
        if (player.plays(d.shaHex)) {
          await sink.flush();
          player.upTo(d.shaHex, at);
        }
        CollectionStats.instance.receivedBytes(b.length);
        _sayBytes(d);
      }
      return true;
    } finally {
      await sink.close();
    }
  }

  // ── A small file, whole ─────────────────────────────────────────────────

  Future<bool> _whole(TorrentDownload d, _Run run, String part) async {
    final found = _Sources();
    var searched = false;
    void search() {
      if (searched) return;
      searched = true;
      unawaited(_find(d, run, found.add).whenComplete(found.end));
    }

    final before = _gaveBefore(d, run)..forEach(found.add);
    final left = {for (final s in before) s.identity.hexHash};
    final late = left.isEmpty ? null : Timer(gaveWithin, search);
    if (left.isEmpty) search();
    void not(SwarmSource s) {
      if (!left.remove(s.identity.hexHash)) return;
      _gave[d.x6]?.remove(s.identity.hexHash);
      if (left.isEmpty) search();
    }

    try {
      return await _wholeFrom(found, search, not, d, run, part);
    } finally {
      late?.cancel();
    }
  }

  Future<bool> _wholeFrom(_Sources found, void Function() search,
      void Function(SwarmSource) not, TorrentDownload d, _Run run, String part) async {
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
      final w = await run.or(_first(found, tried, d.shaHex, d.size, at, not: not));
      if (run.stopped) return false;
      if (w == null) {
        run.wrong.clear(); // nobody else had it
        return false;
      }
      if (run.stopped) return false;
      run.givers.add(w.$1.identity.hexHash);
      run.gave[w.$1.identity.hexHash] = w.$1;
      final sink = f.openWrite(mode: FileMode.append);
      try {
        Uint8List? bytes = w.$2;
        while (bytes != null) {
          sink.add(bytes);
          at += bytes.length;
          d
            ..have = at
            ..state = run.stopped ? d.state : TorrentState.loading
            ..speed = run.stopped ? 0 : rate.at(at);
          if (player.plays(d.shaHex)) {
            await sink.flush();
            player.upTo(d.shaHex, at);
          }
          CollectionStats.instance.receivedBytes(bytes.length);
          _sayBytes(d);
          bytes = null;
          if (at < d.size && !run.stopped) {
            final r = await run.or(rangeOf(w.$1.identity, _bytes(d.shaHex), at,
                min(1 << 20, d.size - at)));
            if (r != null && r.bytes.isNotEmpty && r.size == d.size) bytes = r.bytes;
            if (bytes == null) search(); // it left half way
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
    // Where the torrent has it now, and never over a file that came to lie
    // there meanwhile.
    final root = d.under, was = d.file, to = _named(d);
    await _folderFor(to, root);
    await File(part).rename(to);
    await _delete([TorrentPart.haveOf(part)]); // a small file has none
    _nameIs(d, to);
    if (to != was) await _leaveEmpty(was, root);
    LogService.instance.add('torrents: ${d.path}: ${d.size} bytes, complete');
    await _isHere(d);
    return true;
  }

  // ── Serving what is here, finished or not ───────────────────────────────

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final hex = _hex(fileHash);
    final d = byHash(hex);
    if (d != null && (d.door || !(gives?.call(d.x6) ?? true))) return null;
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
    if (d != null && (d.door || !(gives?.call(d.x6) ?? true))) return null;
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
        ..put('downloads', [for (final d in _all) d.toJson()])
        ..put('places', _places);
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

/// What a person reads while [who] has the file and does not give it yet.
String torrentWaitWords(TorrentWait why, String who) => switch (why) {
      TorrentWait.waking => 'waking the device',
      TorrentWait.asking => 'waiting for the owner to allow it',
      TorrentWait.refused => 'refused by the owner',
      TorrentWait.away => 'not reachable${_lastHeard(who)}',
    };

String _lastHeard(String who) {
  final at = XprsMonitor.instance.stations[who]?.lastMs;
  if (at == null) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(at), now = DateTime.now();
  String two(int n) => '$n'.padLeft(2, '0');
  final day = t.year == now.year && t.month == now.month && t.day == now.day;
  return ', last heard ${day ? '' : '${t.year}-${two(t.month)}-${two(t.day)} '}${two(t.hour)}:${two(t.minute)}';
}

/// What a person reads when the disk refuses a file.
String torrentDiskFault(Object e) {
  if (e is StateError) return e.message;
  if (e is! FileSystemException) return '$e';
  return switch (e.osError?.errorCode) {
    28 || 122 || 112 => 'the disk is full',
    30 => 'the disk is read only',
    1 || 13 => 'this program may not write there',
    5 => 'the disk reports an error',
    _ => e.osError?.message ?? e.message,
  };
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

  /// Named a second time after it gave nothing: it came up since.
  final Set<String> again = {};

  void add(SwarmSource s) {
    if (all.any((o) => o.identity.hexHash == s.identity.hexHash)) {
      again.add(s.identity.hexHash);
    } else {
      all.add(s);
    }
    onNew?.call();
  }

  void end() {
    ended = true;
    onNew?.call();
  }
}
