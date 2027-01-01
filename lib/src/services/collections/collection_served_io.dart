/*
 * XprsServedCollection: a collection whose files this station serves, on
 * every lane, by hash (docs/plan-collections.md §2a). A file inside a
 * collection is answered exactly as one in a disk folder or the media
 * store: nothing on the wire says where it lives.
 *
 * - Each file is held in XprsFileServer with a reader (HTTP ranges,
 *   cmd:file over Bluetooth through the spool), and the collection is an
 *   AsyncRangedFileSource on Reticulum (GET_HAVE, GET_RANGE).
 * - Nothing stays open per collection: byte reads go through the
 *   process's CollectionReaderPool and catalog questions through its
 *   CollectionBookPool (a few of each open, least recently used closed
 *   first, idle ones closed). A station can serve hundreds of collections.
 *
 * Every lookup is a map of this collection's files. A collection of
 * millions of files wants the archive's own sorted SHA-256 table instead
 * (zx_files sha256 = ?), with the zx performance work.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, NostrCrypto, PieceMask;

import '../log_service.dart';
import '../preferences_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archiver_choice.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_files.dart';
import '../../profile/profile_service.dart';
import '../mesh/mesh_service.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf, xprsFileShaOf, xprsNameValue;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_history_server.dart';
import 'collection.dart';
import 'torrent_tracker.dart';
import 'collection_stats_io.dart';
import '../../platform/off_thread.dart';
import '../../profile/device_identity.dart';
import 'collection_book_io.dart';
import 'collection_pool_io.dart';
import 'torrent_vault_io.dart';

class XprsServedCollection implements AsyncRangedFileSource {
  XprsServedCollection(String path) : path = File(path).absolute.path;

  /// The collection's `.zx` file.
  final String path;

  StreamSubscription<({String path, int generation})>? _onVersion;
  bool _stopped = false;
  Future<void>? _refreshing;

  /// The version served.
  int generation = 0;

  /// How many files the version served lists (inside and by reference).
  int _count = 0;

  /// When this collection was last announced, and the one announcement of
  /// its newest version waiting for [announceEvery] to pass.
  DateTime? _announcedAt;
  Timer? _announceLater;

  /// At most one announcement per collection in this long: a card listed
  /// in batches makes a version every few thousand files, and each is not
  /// news for the mesh (the last one is announced when the time is up).
  static Duration announceEvery = const Duration(minutes: 10);

  /// Whether the collection at a `.zx` path is still being listed (the
  /// shelf's job): only then its versions wait for [announceEvery]. A new
  /// one, or one that is done, is said at once.
  static bool Function(String zxPath)? working;

  /// Whether this device has files of the collection at a `.zx` path, not
  /// only the list of them (a follower's catalog): who holds nothing does
  /// not announce itself. Null: it does.
  static bool Function(String zxPath)? holdsFiles;

  /// An unchanged collection is announced again after this long: an
  /// archiver keeps a holder only while it confirms (XprsHolderIndex.maxAge,
  /// a week), like a tracker's announce interval.
  static Duration reconfirmEvery = const Duration(days: 1);

  /// How often the served collections look whether that time has come.
  static Duration reconfirmLook = const Duration(hours: 6);

  static StreamSubscription<List<String>>? _archiversSub;
  static StreamSubscription<String>? _learnedSub;
  static StreamSubscription<void>? _upSub, _relaySub;
  static Timer? _lease;

  /// The archivers said everything to this run once a path to them was
  /// held, and those being waited for ([tellWhenReachable]).
  static final Set<String> _toldOnReach = {};
  static final Set<String> _waitingReach = {};

  /// How long one wait for a path to an archiver lasts; a path that comes
  /// later is caught by its announce ([RnsService.peerLearned]).
  static Duration reachWait = const Duration(minutes: 10);

  /// Is [call] one of the [archivers] this device leans on, neither told
  /// this run nor being waited for? Pure, for the test.
  static bool isOursToTell(String call, List<String> archivers, Set<String> told,
      Set<String> waiting) {
    final c = call.trim().toUpperCase();
    if (c.isEmpty || !archivers.any((a) => a.trim().toUpperCase() == c)) return false;
    return !told.contains(c) && !waiting.contains(c);
  }

  /// Says every served collection to [call] once this run, when a path to
  /// it is held. An announcement is one unacknowledged copy: the one at
  /// start leaves before the hub has passed the archiver's announce and is
  /// lost, and the state file still says "announced", so nothing said it
  /// again for a day (bench 2026-12-10: the archiver never heard of a
  /// collection announced 19 s before the path came).
  static void tellWhenReachable(String call) {
    final mine = PreferencesService.instanceSync?.xprsArchivers ?? const <String>[];
    if (!isOursToTell(call, mine, _toldOnReach, _waitingReach)) return;
    final c = call.trim().toUpperCase();
    _waitingReach.add(c);
    unawaited(RnsService.instance.awaitReachable(c, reachWait).then((ok) {
      _waitingReach.remove(c);
      if (ok && _toldOnReach.add(c)) {
        LogService.instance.add('collections: archiver $c reachable, said again');
        unawaited(reconfirmAll(force: true, to: c));
      }
    }, onError: (_) => _waitingReach.remove(c)));
  }

  /// [tellWhenReachable] for every archiver not told yet: at start, and
  /// again whenever a way out may have opened (an uplink came up, a relay
  /// peer was heard), since the start can come before Reticulum is up.
  static void _tellArchivers() {
    if (_byId.isEmpty) return;
    for (final a in PreferencesService.instanceSync?.xprsArchivers ?? const <String>[]) {
      tellWhenReachable(a);
    }
  }

  /// Says every served collection again: those last said [reconfirmEvery]
  /// ago, or all of them when [force] (an archiver this device leans on now
  /// never heard them; [to] names the one that can be reached now). One at
  /// a time.
  static Future<void> reconfirmAll({bool force = false, String? to}) async {
    for (final c in {..._byId.values}) {
      final myId = c.id;
      if (c._stopped || myId == null) continue;
      try {
        if (!await File(c.path).exists()) continue;
        await c._announce(myId, await File(c.path).length(), force: force, to: to);
      } catch (e) {
        LogService.instance.add('collection ${c.path}: not announced again: $e');
      }
    }
  }

  static final Set<String> _saidHolding = {};

  /// [c] is held here from now on (a follower got its first bytes): said to
  /// the archives once a run, not with every file.
  static Future<void> sayHolding(XprsServedCollection c) async {
    final myId = c.id;
    if (myId == null || c._stopped || !stays(c.path) || !_saidHolding.add(myId)) return;
    await c._announce(myId, await File(c.path).length());
  }

  /// Is a collection at [generation] to be announced, its last
  /// announcement being [was] (`{"g": version, "at": ms}`, or a bare
  /// version from before, read as long ago)? A new version is; the same one
  /// again after [reconfirmEvery], or at once when [force].
  static bool announceDue(Object? was, int generation, int nowMs, {bool force = false}) {
    if (force) return true;
    final wasGen = was is Map ? was['g'] : was;
    final wasAt = was is Map ? (was['at'] as num? ?? 0).toInt() : 0;
    return wasGen != generation || nowMs - wasAt >= reconfirmEvery.inMilliseconds;
  }

  /// The announcements' state file is read and written by one at a time.
  static Future<void> _stateTurn = Future<void>.value();

  /// The collection's id (`<b64u>.zx`, the hash of version 1), once known.
  String? id;

  /// Whether the collection at a `.zx` path is private (plan-collections
  /// §2e): its members alone see it, through [CollectionDoor]. Set by the
  /// shelf, which keeps the rosters. A private collection is not announced,
  /// not left with archivers, answers no `cmd:history`, and none of its
  /// bytes is held for the open lanes (cmd:file, ranges, the web API).
  static bool Function(String zxPath)? isPrivate;

  bool get private => isPrivate?.call(path) ?? false;

  /// The collection served here as [x6], or null.
  static XprsServedCollection? ofX6(String x6) => _byX6[x6.toUpperCase()];

  /// [ofX6], waiting for the collections still being started ([startAll])
  /// when it is not served yet: a member asking just after it was made or
  /// the station came up is answered, not told "not here" (the door; the
  /// open lanes wait the same way in [historyAnswer]).
  static Future<XprsServedCollection?> ofX6Started(String x6) async {
    final now = ofX6(x6);
    if (now != null) return now;
    await _startingAll;
    return ofX6(x6);
  }

  /// Done when every collection being started is served.
  static Future<void> whenStarted() => _startingAll;

  /// Every collection served here (each once).
  static Iterable<XprsServedCollection> get served => {..._byId.values, ..._byX6.values};

  /// The collections served here, by id: who answers `cmd:history file:`.
  static final Map<String, XprsServedCollection> _byId = {};

  /// Its key (x-only, hex): what its seals name as admin.
  String? key;

  /// The collection's `X6` (plan-collections §2b.1), from its admin key.
  String? x6;

  /// The same collections by their `X6`: who answers `cmd:history only:X6…`.
  static final Map<String, XprsServedCollection> _byX6 = {};

  /// The signed `t:identity` of an `X6` this device does not hold the key
  /// of (a kept copy): the one its follow verified. Set by the follows.
  static String? Function(String x6)? identityOf;

  /// sha256 hex -> the file's path in the collection, its size, and where
  /// it is on disk when the collection lists it by reference.
  final Map<String, ({String path, int size, String? disk})> _bySha = {};

  /// Where a file an own collection lists by reference is on this device
  /// (plan-collections §2c): set by the shelf, which alone knows.
  static String? Function(String zxPath, String collectionPath)? diskOf;

  /// Where a file listed by reference is on this device, by its hash (the
  /// shelf's file index); null when it is not one of them.
  static ({String path, String disk, int size, int mtime})? Function(String shaHex)? byRef;

  /// How many files are served.
  int get files => _bySha.length;

  /// The collection's name and description (its version-1 descriptor).
  ({String name, String description})? _about;

  /// Where the host keeps which version of each collection it announced
  /// (`collections-announced.json`), so a restart does not announce
  /// hundreds of collections again. Null: announced at every start.
  static String? stateDir;

  /// When each collection was last announced (ms), and which of this
  /// device's archivers there was a path to then.
  static final Map<String, ({int at, Set<String> reached})> _said = {};

  /// Was a collection last said as [said] heard already, now that it is to
  /// be said again at [nowMs]? Within two minutes it was, except by an
  /// archiver ([to]) there was no path to: what was said at start, two
  /// seconds before the path came, reached nobody, and this held the second
  /// one back, so the archive never heard of the torrent (2026-12-28).
  static bool saidAlready(({int at, Set<String> reached})? said, int nowMs, {String? to}) =>
      said != null &&
      nowMs - said.at < 120000 &&
      (to == null || said.reached.contains(to.toUpperCase()));

  /// The device's key binding and Reticulum identity, signed once for ten
  /// minutes: every collection's deposit carries them, and signing them
  /// again for each one cost two signatures a collection.
  static ({int at, List<String> wires})? _deviceWiresKept;
  static Future<List<String>> _deviceWires() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final kept = _deviceWiresKept;
    if (kept != null && now - kept.at < 600000) return kept.wires;
    final pub = XprsPublisher.instance;
    final w = await xprsComposeAway(
        () => [pub.deviceIdentityWire(), pub.deviceReticulumWire()]);
    _deviceWiresKept = (at: now, wires: w);
    return w;
  }

  /// Says what the collection is, once per new version: one signed
  /// `t:file` naming it by its id, its size and file count, its name and
  /// `tag:collection`, aired and left with the archivers (12.3) as a
  /// shared folder's description is. Archivers replay it for
  /// `cmd:history kind:file` (12.6), which is how somebody finds a
  /// collection this device never heard of (12.9.6: an archiver is asked
  /// for records, never to search). Its members are not announced: a
  /// follower reads them from the holder.
  Future<void> _announce(String myId, int size, {bool force = false, String? to}) {
    final turn = _stateTurn.then((_) => _announceNow(myId, size, force: force, to: to));
    _stateTurn = turn.catchError((_) {});
    return turn;
  }

  /// The archives a torrent made here names after its device (XPRS.md 10.11):
  /// those of the person who made it, three at most. A private one names its
  /// device alone, its list is nobody else's business.
  static List<String> Function() archives =
      () => PreferencesService.instanceSync?.xprsArchivers ?? const [];

  static List<String> archivesOf(String self) {
    final me = self.split('-').first.toUpperCase();
    return {
      for (final a in archives())
        if (a.split('-').first.trim().toUpperCase() case final c
            when c.startsWith('X3') && c != me)
          c
    }.take(XprsArchiverChoice.kAutoTarget).toList();
  }

  /// What a torrent made here says of itself is in the archive of this device
  /// too: it answers whom to ask about it like any other archive does.
  static void _fileOwn(List<String> declared) {
    for (final w in declared) {
      final p = XprsPacket.parse(w);
      if (p == null) continue;
      XprsArchive.instance.admit(p, bearer: 'none', own: true);
      if (p.type == 'mailbox') XprsArchive.instance.recordMailboxDecl(p);
    }
  }

  Future<void> _announceNow(String myId, int size, {required bool force, String? to}) async {
    // The device holds the bytes, so the device says so, as its X3 (what a
    // device offers to others is the device's, DeviceIdentity): that is the
    // callsign Reticulum reaches it by, and the one an archiver points a
    // reader at. A host with no device key (a server whose profile is its
    // X3) signs with its profile.
    final dev = DeviceIdentity.instance;
    final key = dev.ready ? dev.scalar : xprsProfileScalar();
    if (key == null) return;
    // Forced again right after another (the archivers learned at start, then
    // one of them reachable).
    final t0 = DateTime.now().millisecondsSinceEpoch;
    if (force && saidAlready(_said[myId], t0, to: to)) force = false;
    final state = stateDir == null ? null : File('$stateDir/collections-announced.json');
    Map<String, dynamic> done = {};
    try {
      if (state != null && await state.exists()) {
        done = Map<String, dynamic>.from(jsonDecode(await state.readAsString()) as Map);
      }
    } catch (_) {}
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // A private one says nothing per version: only who to ask, again now
    // and then.
    final closed = private;
    // Nothing to have yet (the folder is still being read): said when its
    // files are listed, or whoever looks finds an empty torrent.
    if (!closed && _count == 0) return;
    if (!closed && holdsFiles?.call(path) == false) return;
    if (!stays(path)) return;
    if (!announceDue(done[myId], closed ? 0 : generation, nowMs, force: force)) return;
    final self = dev.ready
        ? dev.callsign
        : (ProfileService.instance.activeProfile?.callsign ??
            MeshService.instance.tableCallsign); // derived-callsign: the station's own name signs it
    if (self.isEmpty) return;
    final about = _about ?? (name: path.split('/').last, description: '');
    // Who to ask for it (XPRS.md 10.11, 9.12): its own key names this
    // device in a `t:mailbox hold:`, after its identity, which an archiver
    // checks it against. A link names the X6 alone, and an archiver asked
    // about it answers `try <this device>`. A private one's identity carries
    // no name. Only where its key is (made here).
    final c6 = x6;
    final keyFile = collectionKeyFileOf(path);
    // Every signature of it on a worker, in one go (pure-Dart Schnorr, about
    // a tenth of a second each on a phone, five per announcement: it held
    // the main isolate for seconds at every start, performance.md 8.38).
    final k = c6 == null ? null : await _collectionKeyAsync(c6, keyFile);
    final wires = await offThread(_announcementWires, {
      'x6': c6,
      'd': k?.d,
      'npub': k?.npub,
      'nick': closed ? '' : about.name,
      'holder': [
        self,
        if (!closed) ...archivesOf(self),
      ].join(','),
      'closed': closed,
      'self': self,
      'id': myId,
      'size': size,
      'count': _count,
      'name': about.name,
      'description': about.description,
      'key': key,
      'ts': xprsNowTs(),
    }, debugLabel: 'collection-announce');
    final whoWire = wires[0], holdWire = wires[1];
    final declared = [?whoWire, ?holdWire];
    _said[myId] = (
      at: t0,
      reached: {
        for (final a in PreferencesService.instanceSync?.xprsArchivers ?? const <String>[])
          if (RnsService.instance.reachableByCallsign(a)) a.trim().toUpperCase()
      }
    );
    if (closed) {
      if (holdWire == null) return;
      final pub = XprsPublisher.instance;
      pub.depositArchivers([
        if (dev.ready) ...await _deviceWires(),
        ...declared,
      ], what: 'collection');
      _fileOwn(declared);
      done[myId] = {'g': 0, 'at': nowMs};
      try {
        if (state != null) {
          await state.parent.create(recursive: true);
          await _writeWhole(state, jsonEncode(done));
        }
      } catch (_) {}
      LogService.instance.add('collection $c6: its holder declared to the archivers');
      return;
    }
    final wire = wires[2];
    if (wire == null) return;
    await XprsPublisher.instance.publishWire(wire, verbatim: true);
    // The key goes first: an archiver checks the announcement against the
    // device's key binding, which a device on Reticulum alone leaves with it
    // nowhere else (the hears report carries it only when something is
    // heard on Bluetooth or the LAN); its Reticulum identity besides, so
    // the archivers it reaches the device through can reach it back.
    final pub = XprsPublisher.instance;
    final keyFirst = dev.ready ? await _deviceWires() : const <String>[];
    pub.depositArchivers([...keyFirst, ...declared, wire], what: 'collection');
    _fileOwn(declared);
    done[myId] = {'g': generation, 'at': nowMs, 'ok': false};
    try {
      if (state != null) {
        await state.parent.create(recursive: true);
        await _writeWhole(state, jsonEncode(done));
      }
    } catch (_) {}
    LogService.instance.add('collection ${about.name}: announced version $generation');
    _owed.add(myId);
    _confirmSoon();
  }

  // ── Did it arrive? ───────────────────────────────────────────────────────
  //
  // An announcement is a copy nobody acknowledges. One said while the hub was
  // away was written down as said and came again after a day: a folder shared
  // at that moment could be found by nobody (2026-12-28). So the archives are
  // asked whether they know it, and it is said again until one does.

  /// Announced, and no archive has confirmed it yet, by id.
  static final Set<String> _owed = {};

  /// Is the torrent whose catalog is at [path] here for others from now on?
  /// Not on a device that fetches something and leaves (`xprs get`): it names
  /// itself to nobody. The archives named eight such for a file, all of them
  /// gone, and not the one that was there (2026-12-28).
  static bool Function(String path) stays = _always;
  static bool _always(String path) => true;

  /// How long after an announcement it is asked for, then again after each
  /// that did not help; the last one repeats while any is owed.
  static List<Duration> confirmAfter = const [
    Duration(seconds: 15),
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 30),
    Duration(hours: 2),
  ];
  static int _confirmTry = 0;
  static Timer? _confirmTimer;
  static bool _confirming = false;

  static void _confirmSoon({bool fromStart = false}) {
    if (fromStart) _confirmTry = 0;
    if (_owed.isEmpty || _confirming) return;
    if (fromStart) _confirmTimer?.cancel();
    if (!fromStart && (_confirmTimer?.isActive ?? false)) return;
    final n = _confirmTry < confirmAfter.length ? _confirmTry : confirmAfter.length - 1;
    _confirmTimer = Timer(confirmAfter[n], () => unawaited(confirmOwed()));
  }

  /// Asks the archives of this device about everything [_owed], one after
  /// another, and says again what none of them knows.
  static Future<void> confirmOwed() async {
    if (_confirming) return;
    _confirming = true;
    _confirmTry++;
    try {
      for (final id in _owed.toList()) {
        final c = _byId[id];
        if (c == null || c._stopped || c.private) {
          _owed.remove(id);
          continue;
        }
        final to = PreferencesService.instanceSync?.xprsArchivers ?? const <String>[];
        var known = false;
        for (final a in to) {
          if (DeviceIdentity.instance.isDevice(a)) continue;
          if (await TorrentTracker.instance.known(a, id) == true) {
            known = true;
            break;
          }
        }
        if (known) {
          _owed.remove(id);
          await _noteConfirmed(id);
          LogService.instance.add('collection ${c._about?.name ?? id}: an archive knows it');
        } else if (to.isNotEmpty) {
          _said.remove(id);
          await c._announce(id, await File(c.path).length(), force: true);
        }
      }
    } catch (e) {
      LogService.instance.add('collections: not confirmed: $e');
    } finally {
      _confirming = false;
      _confirmSoon();
    }
  }

  /// [text] in [f], the old one or the new one at any moment.
  static Future<void> _writeWhole(File f, String text) async {
    final t = File('${f.path}.new');
    await t.writeAsString(text, flush: true);
    await t.rename(f.path);
  }

  static Future<void> _noteConfirmed(String id) {
    final turn = _stateTurn.then((_) async {
      final d = stateDir;
      if (d == null) return;
      final f = File('$d/collections-announced.json');
      try {
        final all = Map<String, dynamic>.from(jsonDecode(await f.readAsString()) as Map);
        if (all[id] is Map) all[id] = {...all[id] as Map, 'ok': true};
        await _writeWhole(f, jsonEncode(all));
      } catch (_) {}
    });
    return _stateTurn = turn.catchError((_) {});
  }

  /// What an earlier run announced and never saw confirmed is owed still.
  static Future<void> _readOwed() async {
    final d = stateDir;
    if (d == null) return;
    try {
      final all = jsonDecode(await File('$d/collections-announced.json').readAsString()) as Map;
      for (final id in _byId.keys) {
        final was = all[id];
        if (was is! Map || was['ok'] != true) _owed.add(id);
      }
    } catch (_) {}
    _confirmSoon();
  }

  /// The host's start of every collection it serves ([startAll]): a
  /// question about an id not known yet waits for it, so a station that
  /// is still opening its collections does not answer "not here".
  static Future<void> _startingAll = Future<void>.value();

  /// Starts serving each collection in [paths], one after another (one
  /// archive open at a time, for hundreds of them); a collection that
  /// does not open is logged and skipped. Questions asked meanwhile are
  /// answered once it is done.
  static Future<List<XprsServedCollection>> startAll(List<String> paths) {
    XprsHistoryServer.instance.collectionHistory ??= historyAnswer;
    XprsHistoryServer.instance.collectionAbout ??= aboutFiles;
    XprsHistoryServer.instance.collectionThumbed ??= thumbedFiles;
    XprsHistoryServer.instance.collectionThumb ??= thumbFor;
    _archiversSub ??= MeshService.instance.archiversChanged
        .listen((_) => unawaited(reconfirmAll(force: true)));
    _learnedSub ??= RnsService.instance.peerLearned.listen(tellWhenReachable);
    _upSub ??= RnsService.instance.uplinkUps.listen((_) {
      _tellArchivers();
      _confirmSoon(fromStart: true); // the way may be open again
    });
    _relaySub ??= RnsService.instance.relayPeerFound.listen((_) => _tellArchivers());
    _lease ??= Timer.periodic(reconfirmLook, (_) => unawaited(reconfirmAll()));
    final run = () async {
      final out = <XprsServedCollection>[];
      for (final p in paths) {
        final c = XprsServedCollection(p);
        try {
          await c.start();
          out.add(c);
        } catch (e) {
          LogService.instance.add('collection $p: not served: $e');
        }
      }
      // Each archiver hears them once this run, when there is a path to it.
      _tellArchivers();
      unawaited(_readOwed());
      return out;
    }();
    final before = _startingAll;
    _startingAll = Future.wait([before, run.then((_) {})]).then((_) {}, onError: (_) {});
    return run;
  }

  /// [XprsHistoryServer.collectionAbout]: each described file of the
  /// collection [x6] held here as [_aboutFile] says it (7.7.1), by hash.
  /// Who may read which of them is the caller's: it adds one only to a row
  /// its reader was already given.
  /// [XprsHistoryServer.collectionThumbed]: the pictures of torrent [x6]
  /// with a thumbnail in its catalog.
  static Future<Set<String>> thumbedFiles(String x6) async {
    await _startingAll;
    final c = _byX6[x6.toUpperCase()];
    if (c == null || c._stopped) return const {};
    return CollectionBookPool.instance.use(c.path, (b) => b.thumbedAll());
  }

  /// [XprsHistoryServer.collectionThumb]: the thumbnail of picture
  /// [shaHex] from a torrent held here (a private one only when [private]).
  static Future<Uint8List?> thumbFor(String shaHex, {bool private = false}) async {
    await _startingAll;
    for (final c in served) {
      if (c._stopped || (c.private && !private)) continue;
      final t = await CollectionBookPool.instance.use(c.path, (b) => b.thumbOf(shaHex));
      if (t != null) return t;
    }
    return null;
  }

  static Future<Map<String, XprsPacket>> aboutFiles(String x6) async {
    await _startingAll;
    final c = _byX6[x6.toUpperCase()];
    if (c == null || c._stopped) return const {};
    return CollectionBookPool.instance.use(c.path, aboutIn);
  }

  /// The described files of catalog [b], each as its `t:file` (7.7.1).
  static Future<Map<String, XprsPacket>> aboutIn(XprsCollectionBook b) async {
    final out = <String, XprsPacket>{};
    for (final d in await b.described()) {
      final f = d.meta;
      final about = [
        if ((f.title ?? '').trim().isNotEmpty) f.title!.trim(),
        if ((f.description ?? '').trim().isNotEmpty) f.description!.trim(),
      ].join(': ');
      if (about.isEmpty) continue;
      final tags = [for (final t in f.tags) _label(t)].where((t) => t.isNotEmpty);
      out[d.shaHex] = XprsPacket.of({
        't': 'file',
        'file': xprsFileRefOf(d.shaHex, _ext(d.path)),
        if (tags.isNotEmpty) 'tag': tags.join(','),
        'm': about.replaceAll(RegExp(r'\s+'), ' '),
      });
    }
    return out;
  }

  /// The line of one file of a listing: its content, size, name and path.
  static XprsPacket lineOf(String path, String shaHex, int size, {String? ts}) => XprsPacket.of({
        't': 'file',
        'ts': ?ts,
        'file': xprsFileRefOf(shaHex, _ext(path)),
        'size': '$size',
        'name': _name(path),
        'm': path,
      });

  /// The line of the archive itself, named.
  static XprsPacket archiveLine(String id, String name) => XprsPacket.of({
        't': 'file',
        'file': id,
        'tag': 'collection',
        'm': name.isEmpty ? 'collection' : name,
      });

  Future<void> start() async {
    XprsHistoryServer.instance.collectionHistory ??= historyAnswer;
    XprsHistoryServer.instance.collectionAbout ??= aboutFiles;
    XprsHistoryServer.instance.collectionThumbed ??= thumbedFiles;
    XprsHistoryServer.instance.collectionThumb ??= thumbFor;
    _onVersion = XprsCollectionBook.versions
        .where((v) => v.path == path)
        .listen((_) => unawaited(refresh()));
    await refresh();
    RnsService.instance.addFileSource(this);
  }

  /// Serves the newest version: holds its files, drops the gone ones. The
  /// archive is opened for this and closed again. Asked while a pass runs,
  /// one more pass follows it (the version may have moved since it began),
  /// and the answer waits for that one.
  Future<void> refresh() {
    final running = _refreshing;
    if (running != null) {
      return _again ??= running.then((_) {
        _again = null;
        return refresh();
      });
    }
    return _refreshing = _refresh().catchError((Object e) async {
      // The archive went away while it was being read: stop serving it.
      // Whatever the error says (zx's notFound, the file system's, or one
      // wrapped on the way, as the reader pool does), the file decides.
      if (_stopped) return;
      if (!await File(path).exists()) {
        await stop();
        return;
      }
      throw e;
    }).whenComplete(() => _refreshing = null);
  }

  Future<void>? _again;

  /// Stops every collection served in this process (a test's tear-down).
  static Future<void> stopAllForTest() async {
    _lease?.cancel();
    _lease = null;
    await _archiversSub?.cancel();
    _archiversSub = null;
    await _learnedSub?.cancel();
    _learnedSub = null;
    await _upSub?.cancel();
    _upSub = null;
    await _relaySub?.cancel();
    _relaySub = null;
    _toldOnReach.clear();
    _waitingReach.clear();
    for (final c in {..._byId.values, ..._byX6.values}) {
      await c.stop();
    }
  }

  Future<void> _refresh() async {
    if (_stopped) return;
    // Its archive deleted (by its owner, a test's folder) since it was
    // served: nothing to serve, so it stops instead of failing each version.
    if (!await File(path).exists()) {
      LogService.instance.add('collection $path: gone; no longer served');
      await stop();
      return;
    }
    final entries = await CollectionBookPool.instance.use(path, (b) async {
      // Only the files inside the archive: those listed by reference (a
      // card of millions) are found by hash when asked (byRef).
      final all = await b.entries(packedOnly: true);
      generation = b.generation;
      id ??= await b.id();
      _about ??= await b.name();
      _count = await b.count();
      if (x6 == null) {
        final admin = await b.admin();
        if (admin != null) {
          key = NostrCrypto.decodeNpub(admin);
          x6 = collectionCallsignOf(key!);
        }
      }
      return all;
    });
    final now = <String, CollectionEntry>{for (final e in entries) e.shaHex: e};
    final closed = private;
    for (final gone in _bySha.keys.where((k) => closed || !now.containsKey(k)).toList()) {
      if (!now.containsKey(gone)) _bySha.remove(gone);
      XprsFileServer.instance.drop(gone);
    }
    for (final e in now.values) {
      final at = e.path;
      _bySha[e.shaHex] = (path: at, size: e.size, disk: null);
      if (closed) continue; // its members read it through the door alone
      XprsFileServer.instance.hold(XprsHeldFile(
          reader: (o, n) => _read(at, o, n),
          shaHex: e.shaHex,
          size: e.size,
          name: at.split('/').last,
          ext: e.ext));
    }
    if (x6 case final c?) _byX6[c] = this;
    final myId = id;
    if (myId != null && closed) {
      _byId[myId] = this;
      XprsFileServer.instance.drop(_idHex(myId));
      _announceLater?.cancel();
      _announceLater = null;
      // Nothing of it is announced; archivers are told only who to ask.
      await _announce(myId, 0);
    } else if (myId != null) {
      _byId[myId] = this;
      // The collection itself, under its id: range reads answer from the
      // newest version of the file (a follower reads its catalog, a keeper
      // fetches the tail). Past version 1 the bytes are checked by the Seal
      // chain, not by the id's hash (plan-collections-impl.md §8.3).
      // The size as of this version: a holder that is read past it looks
      // again (refresh) when asked about the collection.
      final size = await File(path).length();
      XprsFileServer.instance.hold(XprsHeldFile(
          path: path,
          shaHex: _idHex(myId),
          size: size,
          name: path.split('/').last,
          ext: 'zx'));
      final since = _announcedAt == null ? null : DateTime.now().difference(_announcedAt!);
      if (_count > 0 &&
          (since == null || since >= announceEvery || working?.call(path) != true)) {
        _announceLater?.cancel();
        _announceLater = null;
        _announcedAt = DateTime.now();
        await _announce(myId, size);
      } else if (_count > 0 && since != null) {
        // A one-shot deadline: the newest version is announced once the
        // time is up (a later refresh moves nothing, the timer stands).
        _announceLater ??= Timer(announceEvery - since, () {
          _announceLater = null;
          if (!_stopped) unawaited(refresh());
        });
      }
    }
    await CollectionReaderPool.instance.reload(path);
    LogService.instance.add('collection ${path.split('/').last}: serving '
        '${_bySha.length} files (version $generation)');
  }

  /// The lines of a `cmd:history file:<id> only:<folder> since:` answer:
  /// one per file added or changed under the folder after that time, its
  /// newest content, oldest first, as packets the history server addresses
  /// and signs (a `t:file` without `f:`/`d:`) or airs as they are (one that
  /// carries its own `sig:`). Null when the collection is not served here.
  /// Removals are read from the collection's catalog.
  static Future<List<XprsPacket>?> historyAnswer(
      String fileRef, String only, int? sinceMs) async {
    final byX6 = fileRef.startsWith('X6');
    var c = byX6 ? _byX6[fileRef] : _byId[fileRef];
    if (c == null) {
      await _startingAll;
      c = byX6 ? _byX6[fileRef] : _byId[fileRef];
    }
    if (c == null) return _aboutFile(fileRef);
    // A private collection says nothing on the open lanes: an ask about it
    // is answered as one about a collection not here.
    if (c._stopped || c.private) return null;
    return _history(c, fileRef, only, sinceMs);
  }

  /// What a member asks through the door ([CollectionDoor]): the same
  /// lines as [historyAnswer], always led by the collection's identity and
  /// archive line (a member who is up to date still learns its archive).
  /// Null when [x6] is not served here.
  /// [under]: a member let into one folder hears of what is under it only.
  static Future<List<XprsPacket>?> memberHistory(String x6, int? sinceMs, {String under = ''}) async {
    await _startingAll;
    final c = _byX6[x6.toUpperCase()];
    if (c == null || c._stopped) return null;
    return _history(c, x6, under, sinceMs, whole: true);
  }

  static Future<List<XprsPacket>?> _history(
      XprsServedCollection served, String fileRef, String only, int? sinceMs,
      {bool whole = false}) {
    return CollectionBookPool.instance.use(served.path, (b) async {
      // Another process wrote a version (the CLI, a keeper): the question is
      // the event that says so; serve it before answering.
      await b.catchUp();
      if (b.generation != served.generation) await served.refresh();
      // `since:` has whole seconds: the second it names is seen whole
      // (a version written at 12:00:00.7 is not new to "since 12:00:00").
      final since = sinceMs == null
          ? 0
          : await b.generationAt(
              DateTime.fromMillisecondsSinceEpoch(sinceMs + 999, isUtc: true));
      final changes = await b.changesSince(since, prefix: only);
      final last = <String, CollectionChange>{};
      for (final ch in changes) {
        if (ch.kind == CollectionChangeKind.deleted) {
          last.remove(ch.path);
        } else {
          last[ch.path] = ch;
        }
      }
      // Each line carries the time of the version that wrote it (`ts:`):
      // the record is the file as of then, and a follower paging on asks
      // `since:` the newest it got.
      final lines = [
        for (final ch in last.values)
          if (ch.shaHex != null)
            lineOf(ch.path, ch.shaHex!, ch.size ?? 0, ts: _tsOf(ch.time)),
      ];
      if (lines.isEmpty && !whole) return lines;
      // First what the collection is: the X6's own signed identity (its key,
      // which every seal is checked against, and its name), then the archive
      // by its ref (`tag:collection`, `m:` the name), which a follower reads
      // by range. A follower shows the name, never a hash.
      served._about ??= await b.name();
      final name = served._about!.name.trim().replaceAll(RegExp(r'\s+'), ' ');
      final x6 = served.x6;
      final who = x6 == null
          ? null
          : (collectionIdentity(x6, name, keyFile: collectionKeyFileOf(served.path)) ??
              identityOf?.call(x6));
      final signed = who == null ? null : XprsPacket.parse(who);
      return [
        if (signed != null) signed,
        archiveLine(served.id ?? fileRef, name),
        ...lines,
      ];
    });
  }

  /// A question about one file (`cmd:history file:<its hash>`) that a
  /// served collection lists: the file's `t:file` with what the collection
  /// knows about it (`name:`, `tag:`, the title and description in `m:`,
  /// XPRS.md 7.7.1), then each companion as a `t:file` of its own (the
  /// subtitles, the cover; plan-collections.md §2a). The line whose
  /// `file:` is the one asked is the file; the others are its companions.
  /// Null when no served collection lists it: a file in a bare folder gets
  /// the plain answer elsewhere.
  static Future<List<XprsPacket>?> _aboutFile(String fileRef) async {
    final sha = xprsFileShaOf(fileRef);
    if (sha == null) return null;
    for (final c in _byId.values) {
      final at = c._bySha[sha];
      if (at == null || c._stopped || c.private) continue;
      final lines = await CollectionBookPool.instance.use(c.path, (b) async {
        final d = await b.describe(at.path);
        if (d == null) return null;
        final f = d.file;
        final tags = [for (final t in f.tags) _label(t)].where((t) => t.isNotEmpty);
        final about = [
          if ((f.title ?? '').trim().isNotEmpty) f.title!.trim(),
          if ((f.description ?? '').trim().isNotEmpty) f.description!.trim(),
        ].join(': ');
        return [
          XprsPacket.of({
            't': 'file',
            'file': xprsFileRefOf(f.shaHex, f.ext),
            'size': '${f.size}',
            'name': _name(f.path),
            'tag': tags.join(','),
            'm': about.isEmpty
                ? f.path
                : about.replaceAll(RegExp(r'\s+'), ' '),
          }),
          for (final e in d.companions)
            XprsPacket.of({
              't': 'file',
              'file': xprsFileRefOf(e.shaHex, e.ext),
              'size': '${e.size}',
              'name': _name(e.path),
              'm': e.path,
            }),
        ];
      });
      if (lines != null) return lines;
    }
    return null;
  }

  /// A label as `tag:` takes it (XPRS.md 4.5): lowercase, no space.
  static String _label(String t) =>
      t.trim().toLowerCase().replaceAll(RegExp(r'[\s,]+'), '-');

  static String _tsOf(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)}_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
  }

  static String _ext(String path) {
    final n = path.split('/').last;
    final d = n.lastIndexOf('.');
    return d <= 0 ? '' : n.substring(d + 1).toLowerCase();
  }

  /// `name:` is 1 to 64 characters with no space (XPRS.md 7.7.1).
  static String _name(String path) {
    var n = path.split('/').last.replaceAll(RegExp(r'\s+'), '_');
    if (n.length > 64) n = n.substring(n.length - 64);
    return n.isEmpty ? 'file' : n;
  }

  Future<Uint8List?> _read(String item, int offset, int length) async {
    if (_stopped) return null;
    return CollectionReaderPool.instance.read(path, item, offset, length);
  }

  static String _idHex(String ref) {
    final b64 = ref.split('.').first;
    final pad = '=' * ((4 - b64.length % 4) % 4);
    return _hex(Uint8List.fromList(base64Url.decode('$b64$pad')));
  }

  /// Whether [sha] names this collection's own file: its id, or the
  /// torrent's key, which stays the same for as long as it exists.
  bool _isCatalog(String sha) {
    final myId = id;
    return sha == key || (myId != null && sha == _idHex(myId));
  }

  /// Raw bytes of the collection file (its id's reads).
  Future<Uint8List?> _rawRange(int offset, int length) async {
    final raf = await File(path).open();
    try {
      final size = await raf.length();
      if (offset >= size) return Uint8List(0);
      await raf.setPosition(offset);
      return await raf.read(offset + length > size ? size - offset : length);
    } finally {
      await raf.close();
    }
  }

  static String _hex(Uint8List h) =>
      h.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<Uint8List?> readRangeAsync(Uint8List fileHash, int offset, int length) async {
    final b = await _rangeAsync(fileHash, offset, length);
    if (b != null) CollectionStats.instance.sentBytes(b.length);
    return b;
  }

  Future<Uint8List?> _rangeAsync(Uint8List fileHash, int offset, int length) async {
    if (private) return null; // anonymous ranges: never a private byte
    final sha = _hex(fileHash);
    if (_isCatalog(sha)) return _rawRange(offset, length);
    final at = _bySha[sha];
    if (at == null) {
      final r = byRef?.call(sha);
      return r == null
          ? null
          : await readDisk(r.disk, r.size, r.mtime, offset, length) ?? await TorrentVault.instance.bytes(sha, offset, length);
    }
    return _read(at.path, offset, length);
  }

  /// A range of this collection's archive (asked by its id) or of a file
  /// inside it, with the whole size, for a member at the door. Files listed
  /// by reference are read by the shelf, which knows where they are. Null:
  /// not this collection's.
  /// [under]: a member let into one folder gets the files under it only,
  /// and never the archive (it holds everything).
  Future<(Uint8List, int)?> memberRange(String shaHex, int offset, int length, {String under = ''}) async {
    if (_stopped) return null;
    final myId = id;
    if (myId != null && shaHex == _idHex(myId)) {
      if (under.isNotEmpty) return null;
      final b = await _rawRange(offset, length);
      return b == null ? null : (b, await File(path).length());
    }
    final at = _bySha[shaHex];
    if (at == null || !collectionPathUnder(at.path, under)) return null;
    if (offset >= at.size) return (Uint8List(0), at.size);
    final b = await _read(at.path, offset, offset + length > at.size ? at.size - offset : length);
    return b == null ? null : (b, at.size);
  }

  /// A range of a file listed by reference, read where it is: null when it
  /// is not there any more or not as it was read (moved, changed, a card
  /// taken out), so another file's bytes are never served under its hash.
  static Future<Uint8List?> readDisk(String disk, int size, int mtime, int offset, int length) async {
    RandomAccessFile? raf;
    try {
      final f = File(disk);
      final st = await f.stat();
      if (st.size != size || st.modified.millisecondsSinceEpoch != mtime) return null;
      raf = await f.open();
      await raf.setPosition(offset);
      return await raf.read(length);
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    if (private) return null;
    final sha = _hex(fileHash);
    if (_isCatalog(sha)) {
      return PieceMask.full(await File(path).length(), pieceSize);
    }
    final size = _bySha[sha]?.size ?? byRef?.call(sha)?.size;
    if (size == null) return null;
    return PieceMask.full(size, pieceSize);
  }

  Future<void> stop() async {
    _stopped = true;
    _announceLater?.cancel();
    _announceLater = null;
    final myId = id;
    if (myId != null) {
      _byId.remove(myId);
      XprsFileServer.instance.drop(_idHex(myId));
    }
    if (x6 case final c?) _byX6.remove(c);
    await _onVersion?.cancel();
    RnsService.instance.removeFileSource(this);
    for (final sha in _bySha.keys) {
      XprsFileServer.instance.drop(sha);
    }
    _bySha.clear();
    CollectionReaderPool.instance.forget(path);
  }
}

/// A collection's `X6` from its admin's key (x-only, hex): the callsign
/// that key produces (plan-collections §2b.1, XPRS.md §3).
String collectionCallsignOf(String adminHex) =>
    'X6${NostrCrypto.deriveCallsign(adminHex)}';

/// The key file of a collection a station made (`<file>.zx.key`, its
/// nsec): a station keeps no group key store, so the collection's own key
/// lives beside its archive, readable by the station's user only.
String collectionKeyFileOf(String zxPath) => '$zxPath.key';

/// The signed `t:identity` of a collection whose key this device holds:
/// `k:` its key, `nick:` its name (XPRS.md §10.1, a space as `_`). The key
/// is the group key store's (the app) or [keyFile]'s (a station). Null when
/// the key is not here.
/// An empty [name] leaves `nick:` out (a private collection's name is its
/// members' business).
String? collectionIdentity(String x6, String name, {String? keyFile}) {
  final k = _collectionKey(x6, keyFile);
  if (k == null) return null;
  final nick = name.trim().replaceAll(RegExp(r'\s+'), '_').replaceAll(':', '');
  final p = XprsPacket.of(
      {'t': 'identity', 'f': x6, 'ts': xprsNowTs(), 'k': k.npub, if (nick.isNotEmpty) 'nick': nick});
  final w = xprsSign(p, k.d);
  return w.fits ? w.encode() : null;
}

/// Who to ask for collection [x6]: `t:mailbox f:<x6> hold:<holder>`, signed
/// by the collection's key (XPRS.md 9.12; a collection is a callsign, and
/// what is said to it or asked of it goes to its holder). Archivers record
/// it and answer `try <holder>` to whoever asks about the X6, so a link
/// needs to name nothing but the X6. Null when the key is not here.
String? collectionHolderDeclaration(String x6, String holder, {String? keyFile}) {
  final k = _collectionKey(x6, keyFile);
  final h = holder.trim().toUpperCase();
  if (k == null || h.isEmpty) return null;
  final w = xprsSign(XprsPacket.of({'t': 'mailbox', 'f': x6, 'ts': xprsNowTs(), ...xprsArchiveFields(h)}), k.d);
  return w.fits ? w.encode() : null;
}

/// Collection keys already worked out, by X6: reading a key file and
/// deriving its public key is a curve multiplication, done once.
final Map<String, ({BigInt d, String npub})> _collectionKeys = {};

/// [_collectionKey] without blocking: the key file read and its public key
/// derived on a worker, the first time only.
Future<({BigInt d, String npub})?> _collectionKeyAsync(String x6, String? keyFile) async {
  final kept = _collectionKeys[x6];
  if (kept != null) return kept;
  final keys = XprsGroupKeys.instance;
  final d = keys.scalarFor(x6), npub = keys.npubFor(x6);
  if (d != null && npub != null && npub.isNotEmpty) return _collectionKeys[x6] = (d: d, npub: npub);
  if (keyFile == null) return null;
  final r = await offThread(_keyOfFile, [x6, keyFile], debugLabel: 'collection-key');
  if (r == null) return null;
  return _collectionKeys[x6] = (d: BigInt.parse(r[0], radix: 16), npub: r[1]);
}

/// A collection's key file (an nsec) read: its secret (hex) and npub when
/// it is the key of [a] = [x6, keyFile]; null otherwise. Runs on a worker.
List<String>? _keyOfFile(List<String> a) {
  try {
    final f = File(a[1]);
    if (!f.existsSync()) return null;
    final hex = NostrCrypto.decodeNsec(f.readAsStringSync().trim());
    final pub = NostrCrypto.derivePublicKey(hex);
    if (collectionCallsignOf(pub) != a[0]) return null;
    return [hex, NostrCrypto.encodeNpub(pub)];
  } catch (_) {
    return null;
  }
}

/// What a collection's announcement signs, on a worker: its identity, its
/// holder declaration (both with the collection's key, when here) and the
/// `t:file` that says what it is ([collectionAnnouncement], the device's
/// key; not for a private one). Plain values in, wires (or null) out.
List<String?> _announcementWires(Map<String, Object?> a) {
  final x6 = a['x6'] as String?, d = a['d'] as BigInt?, npub = a['npub'] as String?;
  String? who, hold;
  if (x6 != null && d != null && npub != null) {
    final nick = (a['nick'] as String).trim().replaceAll(RegExp(r'\s+'), '_').replaceAll(':', '');
    final w = xprsSign(
        XprsPacket.of({'t': 'identity', 'f': x6, 'ts': a['ts'] as String, 'k': npub, if (nick.isNotEmpty) 'nick': nick}), d);
    who = w.fits ? w.encode() : null;
    final h = (a['holder'] as String).trim().toUpperCase();
    if (h.isNotEmpty) {
      // Both keys, or the one everybody reads where they do not fit.
      for (final both in const [true, false]) {
        final m = xprsSign(
            XprsPacket.of({'t': 'mailbox', 'f': x6, 'ts': a['ts'] as String, ...xprsArchiveFields(h, both: both)}), d);
        if (!m.fits) continue;
        hold = m.encode();
        break;
      }
    }
  }
  final file = a['closed'] == true
      ? null
      : collectionAnnouncement(
          self: a['self'] as String,
          id: a['id'] as String,
          x6: x6,
          size: a['size'] as int,
          count: a['count'] as int,
          name: a['name'] as String,
          description: a['description'] as String,
          ts: a['ts'] as String,
          key: a['key'] as BigInt);
  return [who, hold, file];
}

/// The key of collection [x6] when this device holds it: the group key
/// store's (the app) or [keyFile]'s (a station).
({BigInt d, String npub})? _collectionKey(String x6, String? keyFile) {
  final kept = _collectionKeys[x6];
  if (kept != null) return kept;
  final keys = XprsGroupKeys.instance;
  var d = keys.scalarFor(x6);
  var npub = keys.npubFor(x6);
  if (d == null && keyFile != null) {
    try {
      final f = File(keyFile);
      if (f.existsSync()) {
        final hex = NostrCrypto.decodeNsec(f.readAsStringSync().trim());
        final pub = NostrCrypto.derivePublicKey(hex);
        if (collectionCallsignOf(pub) == x6) {
          d = BigInt.parse(hex, radix: 16);
          npub = NostrCrypto.encodeNpub(pub);
        }
      }
    } catch (_) {}
  }
  if (d == null || npub == null || npub.isEmpty) return null;
  return _collectionKeys[x6] = (d: d, npub: npub);
}

/// The signed `t:file` that says what a collection is (XPRS.md 7.7.1):
/// `file:<id>.zx size: count: name: tag:collection m:<name: description>`.
/// When that does not fit one packet, `name:` goes first (optional, and
/// `m:` starts with the name anyway), then the description; null when
/// even the bare record does not fit. [x6] is said as a tag beside
/// `collection`: which archives take its list is decided by whose it is
/// (12.9.2), and `file:` names it by its hash alone.
String? collectionAnnouncement({
  required String self,
  required String id,
  String? x6,
  required int size,
  required int count,
  required String name,
  String description = '',
  required String ts,
  required BigInt key,
}) {
  final base = XprsPacket.of({
    't': 'file', 'f': self, 'ts': ts, 'file': id, 'size': '$size',
    'count': '$count',
    'tag': x6 == null ? 'collection' : 'collection,${x6.toLowerCase()}',
  });
  final named = base.with_(
      'name', xprsNameValue('${name.trim().isEmpty ? 'collection' : name.trim()}.zx'));
  final words = [name.trim(), description.trim()].where((w) => w.isNotEmpty).join(': ');
  for (final (p0, m) in [
    (named, words),
    (base, words),
    (base, name.trim()),
    (base, ''),
  ]) {
    final p = xprsSign(m.isEmpty ? p0 : p0.with_('m', m.replaceAll(RegExp(r'\s+'), ' ')), key);
    if (p.fits) return p.encode();
  }
  return null;
}
