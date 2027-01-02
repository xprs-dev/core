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
import 'dart:isolate';
import 'dart:math' show min;
import 'dart:typed_data';

import '../../profile/device_identity.dart';
import '../../platform/core_host.dart';
import '../../platform/off_thread.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator, PieceOrder;
import '../people/xprs_people.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_groups.dart';

import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../../storage/store_db.dart';
import '../events/wapp_event_broker.dart';
import '../flash/flash_catalog_io.dart' show flashSha256OfFile;
import '../log_service.dart';
import '../power_state.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_directory.dart';
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_files.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf, xprsFileShaOf;
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_same_station.dart' show xprsLocalLaneOfStation;
import '../xprs/xprs_self.dart';
import '../xprs/xprs_send.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import '../media/media_fetch.dart';
import '../../platform/core_host.dart' show CoreHost;
import 'package:reticulum/reticulum.dart' show MediaRef;
import 'collection.dart';
import 'torrent_change.dart';
import 'torrent_changes_io.dart';
import 'torrent_fold_io.dart';
import 'torrent_vault_io.dart';
import 'package:crypto/crypto.dart' show Digest, sha256;

import '../files/capacity_governor.dart';
import '../files/giving.dart';
import 'torrent_log_io.dart';
import 'torrent_downloads_io.dart';
import 'torrent_search_io.dart';
import 'torrent_play_io.dart';
import 'collection_book_io.dart';
import 'collection_door_io.dart';
import 'collection_follow_io.dart';
import 'collection_pool_io.dart';
import 'collection_job_io.dart';
import 'collection_state_io.dart';
import 'collection_stats_io.dart';
import 'collection_names.dart';
import 'collection_thumb.dart';
import 'collection_ref.dart';
import 'collection_served_io.dart';
import 'torrent_hosting.dart';
import 'torrent_picture.dart';
import 'torrent_tracker.dart';
import 'xprs_keep_for.dart';
import '../preferences_service.dart';
import '../station/station_host.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_command_courier.dart';

part 'torrent_keep_io.dart';
part 'torrent_private_io.dart';
part 'torrent_team_io.dart';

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
    this.bytes,
    this.news = 0,
    this.mode = '',
    this.check,
    this.moderating = false,
    this.asked = false,
    this.keeping = false,
    this.private = false,
    this.alone = false,
    this.hosted = 0,
    this.keptFor = '',
    this.members = 0,
    this.askedToSee = 0,
    this.job,
    this.left = 0,
    this.leftSome = const [],
    this.changed = 0,
  });

  /// When it last changed (ms since the epoch; 0 not known): what a
  /// person is shown instead of how many versions it has had, which only
  /// syncing and signing use.
  final int changed;

  /// Names in the folders an own collection was made from that it does not
  /// accept (collection_names.dart), left out: how many, and the first
  /// ones with why.
  final int left;
  final List<String> leftSome;

  /// Seen by its members alone (plan-collections §2e).
  final bool private;

  /// Followed privately: nothing of it is given to others (XPRS.md 16.2).
  final bool alone;

  /// Bytes of it kept here for others, because it is followed.
  final int hosted;

  /// Whom this device keeps it for (XprsKeepFor), or ''.
  final String keptFor;

  /// How many people an own private collection is shared with, and how
  /// many asked to see it and are not let in yet.
  final int members, askedToSee;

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

  /// own, kept, followed, or looked (read, and nothing more:
  /// [CollectionFollow.looked]).
  final String role;
  String name;
  final String holder;
  final String prefix;
  final String? path;
  int version;
  int files;

  /// What its files weigh together; null while not known (a followed one
  /// knows only what its news named, a catalog from before 2026-12-09
  /// until it is weighed).
  int? bytes;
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
        if (bytes != null) 'bytes': bytes,
        'news': news,
        'mode': mode,
        if (check != null) 'check': check,
        if (moderating) 'moderating': true,
        if (asked) 'asked': true,
        if (keeping) 'keeping': true,
        if (private) 'private': true,
        if (alone) 'alone': true,
        if (hosted > 0) 'hosted': hosted,
        if (keptFor.isNotEmpty) 'keptFor': keptFor,
        if (private && role == 'own') 'members': members,
        if (askedToSee > 0) 'askedToSee': askedToSee,
        if (job != null) 'job': job,
        if (changed > 0) 'changed': changed,
        if (left > 0) 'left': left,
        if (left > 0) 'leftSome': leftSome,
        if (path != null && XprsCollectionShelf.instance._inZx.contains(id)) 'zx': true,
      };
}

class XprsCollectionShelf {
  XprsCollectionShelf._();
  static final XprsCollectionShelf instance = XprsCollectionShelf._();

  /// A shelf with every hook as the host has it, for a test of a default
  /// (the shared [instance]'s hooks are replaced by other tests).
  static XprsCollectionShelf debugFresh() => XprsCollectionShelf._();

  /// What a wapp subscribes to: `{"list":n}` and `{"ready":"<req>"}`.
  static const String changedTopic = 'core.collections';

  /// At most this many rows in one browse or search answer.
  static const int pageMax = 200;

  /// Results waiting to be read, by request tag (the oldest dropped).
  static const int resultsMax = 16;

  /// Mints a new collection's own key (its `X6`, plan-collections §2b.1)
  /// named [name]: its callsign and nsec, kept with the group keys. A test
  /// replaces it.
  Future<({String x6, String nsec})?> Function(String name) mintKey = (name) async {
    final keys = XprsGroupKeys.instance;
    final pair = await offThread((_) => NostrCrypto.generateKeyPair(), null, debugLabel: 'collection-key');
    final g = keys.create(nick: name, prefix: 'X6', pair: pair);
    final nsec = g == null ? null : keys.nsecFor(g.callsign);
    return nsec == null ? null : (x6: g!.callsign, nsec: nsec);
  };

  /// The nsec of an own collection's `X6`, or '' (a test replaces it).
  String Function(String x6) keyOf = (x6) => XprsGroupKeys.instance.nsecFor(x6) ?? '';

  /// How a wire leaves (a test replaces it).
  Future<void> Function(String wire) send =
      (w) => XprsPublisher.instance.publishWire(w);

  /// Fetches a small file to open and gives its bytes (a test replaces it).
  Future<List<int>?> Function(String ref, String from, int size) fetchFile =
      (ref, from, size) async {
    final r = MediaRef.parse(ref.startsWith('file:') ? ref : 'file:$ref');
    if (r == null) return null;
    if (!await MediaFetch.instance.want(r, from: from, size: size, userTapped: true)) return null;
    // By the parsed reference: the archive reads a token or a bare hash, and
    // `<b64u>.<ext>` is neither, so this answered null for every file it held.
    return CoreHost.mediaArchive()?.get(r.token);
  };

  /// [wire] signed by the person here (a test replaces it).
  Future<String> Function(String wire) signMine = (w) async => XprsPublisher.instance.signedAsk(w);

  /// The signed packet that says whose callsign [self] is (a test replaces it).
  String? Function() whoIAm = () {
    final p = XprsPublisher.instance;
    return XprsSelf.instance.isMine(XprsCollectionShelf.instance.self()) ? p.ownIdentityWire() : p.deviceIdentityWire();
  };

  /// The archives that were told, this run.
  final Set<String> _toldWho = {};

  /// What network this device is on (a test replaces it).
  Future<NetKind> Function() netNow = () => CapacityGovernor.instance.detectNetwork();

  /// This profile's callsign, the `f:` of what it submits (a test replaces it).
  String Function() self = () => ProfileService.instance.activeProfile?.wireCallsign ?? '';

  /// How an event reaches the wapps (a test replaces it).
  int Function(String topic, String json) publish =
      (t, j) => WappEventBroker.instance.publish('core', t, j);

  String? _dir;

  /// What moderators named otherwise or took out of own torrents (by `.zx`
  /// path): what a folder of this device has under the old name.
  final Map<String, Map<String, String>> _renamed = {};

  /// Torrents whose files are kept in ZX archives, by `X6`, and the work on those
  /// archives that runs now.
  final Set<String> _inZx = {};
  final Map<String, CollectionJob> _packs = {};

  /// Whose door gave the last piece of a file, by its hash.
  final Map<String, String> _gaveLast = {};

  /// When others were asked what they have of what this person gave (ms), by `X6`.
  final Map<String, int> _copiesMs = {};

  /// When what others did in a torrent was asked for last (ms), by `X6`.
  final Map<String, int> _freshMs = {};
  final Map<String, int> _rosterMs = {};

  /// The next try at the doors of a private torrent nobody answered for.
  final Map<String, Timer> _meeting = {};

  /// Lets go of what [_startTeam] took hold of.
  void Function()? _stopTeam;

  /// Torrents of others this person added files to: given from here.
  final Set<String> _gave = {};

  /// Who added files of a torrent, by `X6`: they have them.
  final Map<String, List<String>> _adders = {};

  /// Files being read to be added to a torrent of somebody else, by the path
  /// their work goes under: what becomes of them once they are read.
  final Map<String, _Draft> _drafts = {};
  final List<String> _own = [];
  final Map<String, ({String name, int version, int files, int? bytes, String id, int changed, String mark})> _seen = {};
  final Map<String, String> _results = {};

  /// Where the files an own collection lists by reference come from on
  /// this device: archive -> each source on disk (a folder or one file) ->
  /// its place in the collection ('' the top, a folder, or the file's own
  /// path). Keyed by the source, so two folders may fill the same place.
  /// What a rescan looks at again; kept on the device only, the archive
  /// never says (plan-collections §2c).
  final Map<String, Map<String, String>> _roots = {};

  /// When each own collection's sources were last looked at whole (ms,
  /// this run only): an open or a return to the app looks again only past
  /// [rescanAfter].
  final Map<String, int> _scannedMs = {};

  /// The work running now, by archive (absolute path).
  final Map<String, CollectionJob> _jobs = {};

  /// Each change of a job, for the host's notification (its text and bar).
  final StreamController<CollectionJob> _jobChanges = StreamController.broadcast();
  Stream<CollectionJob> get jobChanges => _jobChanges.stream;

  /// The jobs in hand: the one running first, then those waiting.
  List<CollectionJob> get jobs => List.of(_jobs.values);

  /// Files listed by reference per version: a version per batch of at most
  /// this many files or [batchMs] of work, so an interrupted job keeps what
  /// it did and a follower sees the collection grow without a version per
  /// handful of files (a version is a generation of the archive). Each
  /// version is signed, counted, served again and may be announced: one
  /// every 30 s was 100 an hour on a phone (Hotwav, 2026-12-08).
  static int batchMax = 20000;
  static int batchMs = 600000;

  /// What a job reads on battery between two charges; past it the job
  /// waits for the charger and goes on from there when one is plugged in.
  /// A folder of documents is done at once; one of films waits (a phone
  /// burned 12% an hour reading one, Hotwav, 2026-12-08).
  static int batteryBytes = 256 << 20;

  /// Bytes read on battery since the last charge, and the job's count when
  /// it was last told (-1: not yet).
  int _batteryRead = 0;
  int _lastBytes = -1;

  /// The worker of the job running now (one at a time: a card is read by
  /// one reader, and each job's progress is honest).
  SendPort? _worker;
  Isolate? _workerIso;

  /// The file index the job worker writes (collection_job_io.dart), read
  /// here by keyed lookups only: what a holder serves by hash.
  ZxSqlDb? _index;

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
  /// Own private collections (plan-collections §2e), by `.zx` path: who
  /// each is shared with (callsign -> since, ms) and who asked to see it
  /// at its door and was not let in (callsign -> when). A collection in
  /// [_members] is private, with no members or many.
  final Map<String, Map<String, int>> _members = {};

  /// Own collections made public again: their roster, asks and links are
  /// kept for when they are made private once more, and nothing of them is
  /// checked meanwhile.
  final Set<String> _public = {};

  /// Whether own collection [p] (its absolute path) is private now.
  bool _priv(String p) => _members.containsKey(p) && !_public.contains(p);
  final Map<String, Map<String, int>> _askedToSee = {};

  /// The folder a member of an own private collection was let into
  /// (`Photos/Saturday/`); a member not named here has the whole of it.
  final Map<String, Map<String, String>> _scopes = {};

  /// Asks to see a collection kept per collection (the oldest dropped).
  static const int askedMax = 50;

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
    final st = CollectionState.at(this.dir);
    try {
      await st.open();
      await CollectionStats.instance.attach(this.dir);
      final j = await st.getOrImport('shelf', '${this.dir}/shelf.json');
      for (final p in (j is Map ? j['own'] as List? : null) ?? const []) {
        if (p is String && await File(p).exists()) _own.add(p);
      }
      if (j is Map) {
        final sources = j['sources'] as Map?;
        for (final e in (sources ?? j['roots'] as Map? ?? const {}).entries) {
          final m = Map<String, String>.from(e.value as Map);
          // Saved before 2026-12-13 as place -> source, which kept one
          // source per place: the same, turned round.
          _roots['${e.key}'] = sources != null ? m : {for (final x in m.entries) x.value: x.key};
        }
        _pending.addAll([
          for (final x in (j['jobs'] as List? ?? const []))
            if (x is Map) Map<String, String>.from(x)
        ]);
        for (final e in (j['left'] as Map? ?? const {}).entries) {
          _left['${e.key}'] = {
            for (final f in (e.value as Map).entries) '${f.key}': Map<String, Object?>.from(f.value as Map),
          };
        }
      }
      for (final e in (st.get('renamed') as Map? ?? const {}).entries) {
        _renamed['${e.key}'] = Map<String, String>.from(e.value as Map);
      }
      for (final x in (st.get('inZx') as List? ?? const [])) {
        _inZx.add('$x');
      }
      for (final x in (st.get('gave') as List? ?? const [])) {
        _gave.add('$x');
      }
      for (final e in (st.get('anyway') as Map? ?? const {}).entries) {
        _hereAnyway['${e.key}'] = {for (final h in e.value as List) '$h'};
      }
      final subs = await st.getOrImport('submissions', '${this.dir}/submissions.json');
      for (final e in (subs is Map ? subs : const {}).entries) {
        _submissions['${e.key}'] = [
          for (final x in e.value as List) Map<String, Object?>.from(x as Map)
        ];
      }
      for (final x in (st.get('sent') as List? ?? const [])) {
        if (x is Map) _sent.add(Map<String, Object?>.from(x));
      }
      final mods = await st.getOrImport('moderators', '${this.dir}/moderators.json');
      if (mods is Map) {
        for (final e in (mods['of'] as Map? ?? const {}).entries) {
          _moderators['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
        for (final x in (mods['moderating'] as List? ?? const [])) {
          _moderating['$x'] = 1;
        }
        for (final e in (mods['offers'] as Map? ?? const {}).entries) {
          _offers['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
        _asked.addAll(Map<String, String>.from(mods['asked'] as Map? ?? const {}));
      }
      final priv = st.get('private');
      if (priv is Map) {
        for (final e in (priv['members'] as Map? ?? const {}).entries) {
          _members['${e.key}'] = Map<String, int>.from(e.value as Map);
        }
        _public.addAll([for (final x in (priv['public'] as List? ?? const [])) '$x']);
        for (final e in (priv['asked'] as Map? ?? const {}).entries) {
          _askedToSee['${e.key}'] = Map<String, int>.from(e.value as Map);
        }
        for (final e in (priv['scopes'] as Map? ?? const {}).entries) {
          _scopes['${e.key}'] = Map<String, String>.from(e.value as Map);
        }
      }
      // What the hash cache was before the file index: nothing reads it.
      final old = File('${this.dir}/hashes.json');
      if (await old.exists()) await old.delete();
    } catch (e) {
      LogService.instance.add('collections: state not read: $e');
    }
    TorrentVault.instance
      ..gives = ((x6) => !_isAlone(x6) && !_priv(_ownPathOf(x6) ?? '') && !_privateFollow(x6))
      ..start(this.dir);
    final follows = XprsCollectionFollows.instance;
    XprsFileServer.instance.addResolver(_heldByRef);
    XprsServedCollection.byRef = (sha) {
      final r = _byRef(sha) ?? _sentAs(sha);
      return r == null ? null : (path: r.path, disk: r.disk, size: r.size, mtime: r.mtime);
    };
    RnsService.instance.sharedOnPurpose =
        (sha) => _byRef(sha) != null || _sentAs(sha) != null || TorrentVault.instance.has(sha) || TorrentChanges.instance.gives(sha);
    XprsGiving.instance.about = _about;
    XprsServedCollection.isPrivate = isPrivate;
    XprsServedCollection.working = (p) => _jobs.containsKey(File(p).absolute.path);
    follows
      ..catalogPath = ((id) => '${this.dir}/${id.replaceAll('.zx', '')}.zx')
      ..onCatalog = _onCatalog;
    await follows.giveLists();
    final kept = [
      for (final f in follows.follows)
        if (f.keepPath case final p?) p,
    ];
    // A follower announces itself once it has something of the torrent.
    XprsServedCollection.holdsFiles = (p) =>
        _own.any((o) => File(o).absolute.path == p) ||
        downloads.holdsAny(_x6At(p)) ||
        _gave.contains(_x6At(p)) ||
        (_hereAnyway[_x6At(p)]?.isNotEmpty ?? false);
    downloads
      ..knownHolders = _knownHolders
      ..gives = ((x6) => !_isAlone(x6))
      ..atDoor = _privateRange
      ..doorOf = _doorOf
      ..onHolding = _onHolding;
    _startKeepFor();
    StationHost.torrentHeld = held;
    _subs.add(downloads.changes.listen(_onDownload));
    _subs.add(RnsService.instance.uplinkUps.listen((_) => _hostDue()));
    follows.askOwn = askArchives;
    _startTeam();
    await downloads.start(this.dir);
    CollectionDoor.serve(_atDoor, keyOf: (c) => keyFor(c), team: _teamAtDoor);
    // A browser reads a private collection through the station API with the
    // callsign its session proves, by the same rule as the door.
    XprsHistoryServer.instance.memberCollectionHistory = _memberHistory;
    XprsHistoryServer.instance.memberOf = (x6, who) {
      final path = _ownPathOf(x6);
      final s = path == null || !_priv(path) || _scopeOf(path, who) == null ? null : _seen[path];
      return s == null ? null : (name: s.name, bytes: s.bytes ?? 0);
    };
    XprsFileServer.instance.memberFile = _memberFile;
    XprsIngest.heardListeners.add(_onHeard);
    XprsIngest.resultListeners.add(_keepAnswered);
    XprsServedCollection.stateDir ??= this.dir;
    XprsServedCollection.diskOf = diskOf;
    await XprsServedCollection.startAll([..._own, ...kept]);
    for (final p in [..._own, ...kept]) {
      await _look(p);
    }
    PowerState.instance.powered.addListener(_onPower);
    PowerState.instance.profile.addListener(_onProfile);
    PowerState.instance.addForegroundListener(_onForeground);
    _subs
      ..add(follows.changes.listen((_) => _listChanged()))
      ..add(XprsCollectionBook.versions.listen((v) async {
        if (v.path.contains('/.shown/')) return; // a working copy (TorrentChanges)
        await _look(v.path);
        _listChanged();
      }))
      // The counters moved (at most once per CollectionStats.saveAfter): a
      // statistics screen draws them again.
      ..add(CollectionStats.instance.changes.listen((_) => publish(changedTopic, '{"stats":true}')));
    _listChanged();
    await _dropOrphans(kept);
    // Work cut short (the app stopped, the phone restarted) goes on where
    // it was: the worker kept what it had looked at and read.
    _pending.removeWhere((j) => !_own.contains(j['path']) && j['x6'] == null);
    for (final j in _pending) {
      _queue(j);
    }
    _next();
    unawaited(_takeUp());
    askArchives(soon: true);
    for (final x6 in _inZx.toList()) {
      unawaited(_pack(x6));
    }
  }

  static const _stores = {'collections.zx', indexFile, 'torrent_log.zx', 'vault.zx'};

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
      final base = e.path.split('/').last;
      // This folder's own stores are no torrents. The log of what people sent and
      // who has a role went at every start for want of its name here (2027-01-01).
      if (_stores.contains(base)) continue;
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
    // The file index forgets them too: its rows of a collection that is gone
    // still said which files were on this device, where and by which hash
    // (a private folder's names kept after the collection was removed).
    final own = {for (final p in _own) File(p).absolute.path};
    if (!await File('$dir/$indexFile').exists()) return;
    try {
      final db = _index ??= openStoreDb('$dir/$indexFile', pageSize: 4096);
      collectionFilesSchema(db);
      // The collections it names, one keyed step each along (zx, path):
      // never a scan of its rows, which may be millions.
      final gone = <String>[];
      String? at;
      for (var i = 0; i < 4096; i++) {
        final r = at == null
            ? db.select('SELECT zx FROM files ORDER BY zx LIMIT 1')
            : db.select('SELECT zx FROM files WHERE zx > ? ORDER BY zx LIMIT 1', [at]);
        if (r.isEmpty) break;
        final zx = at = r.first['zx'] as String;
        if (!own.contains(File(zx).absolute.path) && !_isDraft(zx)) gone.add(zx);
      }
      for (final zx in gone) {
        for (final t in const ['files', 'todo', 'walks']) {
          db.execute('DELETE FROM $t WHERE zx = ?', [zx]);
        }
      }
      if (gone.isNotEmpty) {
        LogService.instance.add('collections: the file index forgot ${gone.length} collection(s) named by nothing');
      }
    } catch (err) {
      LogService.instance.add('collections: file index not pruned: $err');
    }
  }

  /// Jobs not finished, as saved: `{path, from, at, kind}`.
  final List<Map<String, String>> _pending = [];

  /// Plugged in: what waited for the charger goes on.
  /// On the charger again: what was not fetched for others meanwhile.
  void _onProfile() {
    if (PowerState.instance.worksForOthers) _hostDue();
  }

  void _onPower() {
    if (!PowerState.instance.isPowered) return;
    for (final x6 in _inZx.toList()) {
      unawaited(_pack(x6));
    }
    _batteryRead = 0;
    _next();
  }

  Future<void> stopForTest() async {
    for (final t in _meeting.values) {
      t.cancel();
    }
    _meeting.clear();
    _stopTeam?.call();
    _stopTeam = null;
    _freshMs.clear();
    _copiesMs.clear();
    _gaveLast.clear();
    _toldWho.clear();
    for (final j in _packs.values) {
      j.cancelled = true;
    }
    TorrentVault.instance.stop();
    _inZx.clear();
    _packs.clear();
    CollectionStats.instance.flush();
    await downloads.stop();
    XprsServedCollection.holdsFiles = null;
    XprsServedCollection.working = null;
    XprsCollectionFollows.instance
      ..onCatalog = null
      ..askOwn = null;
    _askedLogMs.clear();
    PowerState.instance.powered.removeListener(_onPower);
    PowerState.instance.profile.removeListener(_onProfile);
    PowerState.instance.removeForegroundListener(_onForeground);
    _worker?.send('stop');
    _workerIso?.kill(priority: Isolate.immediate);
    _worker = null;
    _workerIso = null;
    if (_jobs.isNotEmpty) await CoreHost.keepAlive.release('collections');
    XprsFileServer.instance.removeResolver(_heldByRef);
    XprsFileServer.instance.memberFile = null;
    XprsHistoryServer.instance.memberCollectionHistory = null;
    XprsServedCollection.byRef = null;
    XprsGiving.instance.about = null;
    RnsService.instance.sharedOnPurpose = null;
    await XprsServedCollection.stopAllForTest();
    try {
      _index?.dispose();
    } catch (_) {}
    _index = null;
    CollectionState.closeAll();
    _jobs.clear();
    _pending.clear();
    _roots.clear();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    XprsIngest.heardListeners.remove(_onHeard);
    _submissions.clear();
    _sent.clear();
    _moderators.clear();
    _moderating.clear();
    _offers.clear();
    _asked.clear();
    _own.clear();
    _seen.clear();
    _results.clear();
    _hereAnyway.clear();
    _renamed.clear();
    _gave.clear();
    _adders.clear();
    _drafts.clear();
    _started = false;
  }

  /// Reads a collection's name, version, file count and id once per version.
  Future<void> _look(String path) async {
    final abs = File(path).absolute.path;
    try {
      await CollectionBookPool.instance.use(abs, (b) async {
        final was = _seen[abs];
        final shown = TorrentChanges.instance.shown(abs);
        final mark = shown == abs ? '${b.generation}' : '${b.generation}+${await File(shown).length()}';
        if (was != null && was.mark == mark) return;
        final id = was?.id.isNotEmpty == true ? was!.id : await _x6Of(b);
        // An own one counted before its folders were weighed is weighed
        // once, in a version of its own (its key is here); a kept copy
        // gets the weights with that version.
        if (_own.any((p) => File(p).absolute.path == abs) &&
            id.isNotEmpty &&
            !await b.weighed() &&
            keyOf(id).isNotEmpty) {
          try {
            await b.weigh(signKey: keyOf(id));
          } catch (e) {
            LogService.instance.add('collections: $path not weighed: $e');
          }
        }
        final name = (await b.name()).name;
        final (files, bytes, adders) = shown == abs
            ? (await b.count(), await b.bytes(), await TorrentFold.adders(b))
            : await CollectionBookPool.instance
                .use(shown, (s) async => (await s.count(), await s.bytes(), await TorrentFold.adders(s)));
        _adders[id] = adders;
        for (final f in XprsCollectionFollows.instance.follows) {
          if (f.id != id || !f.private) continue;
          final me = _call(self());
          for (final p in await TorrentFold.people(b)) {
            if (p.role == TorrentRole.moderator && p.until == null && p.who != me && p.who != f.holder && !f.alt.contains(p.who)) {
              f.alt.add(p.who);
            }
          }
        }
        _seen[abs] = (
          mark: mark,
          name: name,
          version: b.generation,
          files: files,
          bytes: bytes,
          id: id,
          changed: (await b.lastChanged())?.millisecondsSinceEpoch ?? 0,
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

  void _listChanged() {
    _lists.add(null);
    publish(changedTopic, jsonEncode({'list': list().length}));
  }

  /// The list of torrents here changed: one came, grew or went.
  Stream<void> get listChanges => _lists.stream;
  final StreamController<void> _lists = StreamController.broadcast();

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
          private: _priv(p),
          members: _members[p]?.length ?? 0,
          askedToSee: _askedToSee[p]?.length ?? 0,
          job: (_jobs[File(p).absolute.path] ?? _packs[s?.id])?.toJson(),
          left: _leftOf(p).count,
          leftSome: _leftOf(p).some,
          path: p,
          version: s?.version ?? 0,
          changed: s?.changed ?? 0,
          files: s?.files ?? 0,
          bytes: s?.bytes));
    }
    for (final f in XprsCollectionFollows.instance.follows) {
      // Kept once the copy is here (read once it arrived, [_look]): until
      // then it is still read from the news, never from a file that is not
      // there yet. No look at the disk while the list is drawn.
      final want = f.keepPath;
      final kp = want != null && _seen.containsKey(File(want).absolute.path) ? want : null;
      final s = kp == null ? null : _seen[File(kp).absolute.path];
      out.add(ShelfRow(
          id: f.id,
          role: f.looked ? 'looked' : f.keepFiles && kp != null ? 'kept' : 'followed',
          name: s?.name ?? f.name,
          holder: f.holder,
          prefix: f.prefix,
          path: kp,
          version: s?.version ?? 0,
          changed: s?.changed ?? 0,
          files: s?.files ?? 0,
          bytes: s?.bytes,
          news: f.news.length,
          mode: f.mode.name,
          check: f.disputed ? 'disputed' : f.check,
          moderating: _moderating.containsKey(f.id),
          private: f.private,
          alone: f.alone,
          hosted: [for (final d in downloads.of(f.id)) if (d.hosted && d.state == TorrentState.done) d.size]
              .fold(0, (n, x) => n + x),
          keptFor: f.keptFor,
          keeping: f.keepFiles && kp == null,
          job: (_packs[f.id] ?? _jobs.entries.where((e) => _isDraft(e.key) && e.value.id == f.id).firstOrNull?.value)
              ?.toJson(),
          asked: _asked.containsKey(f.id)));
    }
    return out;
  }

  /// What this device shares and what it cost (a statistics screen):
  /// how many collections it makes, keeps and follows, how many files and
  /// bytes it serves (made and kept), how many people the private ones are
  /// shared with, and [CollectionStats]' counters.
  Map<String, Object?> stats() {
    var own = 0, kept = 0, followed = 0, private = 0, files = 0, bytes = 0, members = 0, news = 0;
    var weighed = true;
    for (final r in list()) {
      switch (r.role) {
        case 'own':
          own++;
        case 'kept':
          kept++;
        case 'looked':
          continue;
        default:
          followed++;
      }
      if (r.private) private++;
      members += r.members;
      news += r.news;
      if (r.role == 'followed') continue;
      files += r.files;
      final b = r.bytes;
      if (b == null) {
        weighed = false;
      } else {
        bytes += b;
      }
    }
    return {
      ...CollectionStats.instance.toJson(),
      'own': own,
      'kept': kept,
      'followed': followed,
      'private': private,
      'files': files,
      'bytes': bytes,
      if (!weighed) 'bytesPartial': true,
      'members': members,
      'news': news,
      'working': _jobs.length,
    };
  }

  /// The file of an own or kept collection [id] on this device, or null.
  String? pathOf(String id) {
    for (final r in list()) {
      if (r.id == id && r.path != null) return r.path;
    }
    return null;
  }

  /// A result asked with [req], once: JSON, or null when not ready.
  String? takeResult(String req) => _results.remove(req) ?? _partly[req];

  final Map<String, Completer<Map<String, Object?>>> _inDart = {};
  int _asks = 0;

  /// The answer to one of the calls above for a caller in Dart: [call] is
  /// handed the request's name. What went wrong comes as a [StateError].
  Future<Map<String, Object?>> answerTo(void Function(String req) call) async {
    final req = 'dart:${++_asks}';
    final c = _inDart[req] = Completer();
    call(req);
    final a = await c.future;
    if (a['error'] case final e?) throw StateError('$e');
    return a;
  }

  /// [work] answers request [req], when it is done.
  Future<void> answerLater(String req, Future<Object?> Function() work) async {
    try {
      _answer(req, await work());
    } catch (e) {
      _fail(req, e);
    }
  }

  void _answer(String req, Object? value) {
    final here = _inDart.remove(req);
    if (here != null) {
      here.complete(value is Map ? value.cast<String, Object?>() : {'value': value});
      return;
    }
    _results[req] = jsonEncode(value);
    while (_results.length > resultsMax) {
      _results.remove(_results.keys.first);
    }
    publish(changedTopic, jsonEncode({'ready': req}));
  }

  /// A refusal said as itself: a [StateError]'s words without Dart's
  /// "Bad state:" in front, which reached the person's screen.
  void _fail(String req, Object e) =>
      _answer(req, {'error': e is StateError ? e.message : '$e'});

  /// Makes a collection called [name] from every file under [folder],
  /// signed by this profile; it is served from here at once. Answers
  /// `{"id","path"}`.
  ///
  /// The files are listed by reference, never copied (plan-collections
  /// §2c): the archive holds the catalog and each file stays where it is.
  /// The collection is made at once, empty, and filled by a job whose
  /// progress the list shows; answered as soon as it exists.
  ///
  /// [private]: seen only by the people it is shared with ([invite]),
  /// through its door (plan-collections §2e); never announced.
  /// [zx]: its files are kept in ZX archives once they are read.
  void create(String req, String name, String folder, {bool private = false, bool zx = false}) =>
      unawaited(() async {
        try {
          if (!await FileSystemEntity.isDirectory(folder) && !await File(folder).exists()) {
            throw StateError('folder not found: $folder');
          }
          final minted = await mintKey(name);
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
          // Private before anything serves it: not one announcement goes.
          if (private) {
            _members[path] = {};
            await _savePrivate();
          }
          if (zx) {
            _inZx.add(minted.x6);
            _saveInZx();
          }
          _own.add(path);
          _roots[path] = {File(folder).absolute.path: ''};
          await _look(path);
          // On the shelf, with its job, before the answer and before it is
          // served: whoever asks next sees it looking at the folder, before
          // a single file is touched.
          _start(path, {'from': folder, 'at': '', 'kind': 'create'});
          // Nobody sends files to it until its owner allows it.
          await setSending(minted.x6, false);
          _answer(req, {'id': _seen[path]?.id ?? '', 'path': path});
          await XprsServedCollection.startAll([path]);
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Adds every file under [from] (a file or a folder) at [at] in own
  /// collection [id]. Answers `{"queued":bool}` at once; the job tells the
  /// rest.
  void add(String req, String id, String from, {String at = ''}) => unawaited(() async {
        try {
          final path = File(_ownPath(id)).absolute.path;
          if (keyOf(id).isEmpty) throw StateError('the key of $id is not on this device');
          if (_jobs.containsKey(path)) throw StateError('another operation is in progress for this torrent');
          final isDir = await FileSystemEntity.isDirectory(from);
          if (!isDir && !await File(from).exists()) throw StateError('file not found: $from');
          // Where these files are: the folder (or the one file) at [at].
          final base = at.replaceAll(RegExp(r'/+$'), '');
          final key = isDir
              ? base
              : (base.isEmpty ? from.split('/').last : '$base/${from.split('/').last}');
          (_roots[path] ??= {})[File(from).absolute.path] = key;
          _start(path, {'from': from, 'at': at, 'kind': 'add'});
          _answer(req, {'queued': _jobs[path]?.state == 'queued'});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Stops the work on [id] (running or waiting); what was listed stays
  /// listed.
  bool cancel(String id) {
    final p = pathOf(id);
    final own = p == null ? null : File(p).absolute.path;
    final zx = _jobs.containsKey(own) ? own : _jobs.keys.where((k) => _jobs[k]!.id == id.toUpperCase()).firstOrNull;
    final j = zx == null ? _packs[id.toUpperCase()] : _jobs[zx];
    if (j == null) return false;
    if (zx == null) return j.cancelled = true;
    j.cancelled = true;
    if (j.state == 'queued' && j.waits.isNotEmpty) {
      // Paused half way: its worker runs once to forget what is left.
      j.waits = '';
      _pending.firstWhere((x) => x['path'] == zx, orElse: () => {}).remove('waits');
      _saveShelf();
      _next();
    } else if (j.state == 'queued') {
      _jobs.remove(zx);
      _pending.removeWhere((x) => x['path'] == zx);
      _saveShelf();
      j.state = 'cancelled';
      _told(zx, j, force: true);
      _listChanged();
    } else {
      _worker?.send('stop');
    }
    return true;
  }

  /// The name of the file index in [dir].
  static const String indexFile = 'collection_files.zx';

  /// Saves job [j] (`{from, at, kind}`) of [zxPath] and queues it. All it
  /// lists is one `entry` of the torrent's history, also after a break.
  void _start(String zxPath, Map<String, String> j) {
    final saved = {'path': zxPath, 'entry': 'own-${DateTime.now().microsecondsSinceEpoch}', ...j};
    _pending.add(saved);
    _saveShelf();
    _queue(saved);
    _next();
  }

  void _queue(Map<String, String> j) {
    final zx = j['path']!;
    if (_jobs.containsKey(zx)) return;
    final x6 = j['x6'];
    final job = CollectionJob(
        id: x6 ?? _seen[zx]?.id ?? '', kind: j['kind'] ?? 'add', name: x6 == null ? _seen[zx]?.name ?? '' : _nameOf(x6))
      ..state = 'queued'
      ..waits = j['waits'] ?? ''
      .._spec = j;
    _jobs[zx] = job;
    _told(zx, job, force: true);
    _listChanged();
  }

  /// Starts the first job waiting when none runs.
  void _next() {
    if (_worker != null || _starting) return;
    final powered = PowerState.instance.isPowered;
    final first = _jobs.entries
        .where((e) => e.value.state == 'queued' && (powered || e.value.waits.isEmpty))
        .firstOrNull;
    if (first == null) return;
    _starting = true;
    unawaited(_runJob(first.key, first.value).whenComplete(() => _starting = false));
  }

  bool _starting = false;

  /// Runs [job] on its worker (collection_job_io.dart): it looks at the
  /// folder, reads what it has not read, and hands batches here, each
  /// written into the collection as one version, signed. While it runs
  /// this device stays awake (the foreground service on a phone,
  /// performance.md §8.2); its progress is told on [changedTopic] and
  /// [jobChanges] from its first moment.
  Future<void> _runJob(String zxPath, CollectionJob job) async {
    final key = keyOf(job.id);
    if (key.isEmpty && !_isDraft(zxPath)) {
      _end(zxPath, job, 'failed', 'the key of ${job.id} is not on this device');
      return;
    }
    job.state = 'running';
    job.phase = 'looking';
    job.waits = '';
    job.pausing = false;
    _lastBytes = -1;
    _told(zxPath, job, force: true);
    if (_jobs.values.where((j) => j.state == 'running').length == 1) {
      await CoreHost.keepAlive.hold('collections');
    }
    final spec = job._spec ?? const {};
    final store = '$dir/$indexFile';
    try {
      final w = await collectionJobSpawn(
          store: store,
          secret: storeSecretFor(store),
          spec: CollectionJobSpec(zxPath, _sourcesOfSpec(spec)),
          batchMax: batchMax,
          batchMs: batchMs,
          renamed: _renamed[zxPath] ?? const {},
          // Deleted from its folder, it is still in an archive here.
          keepGone: _inZx.contains(job.id),
          hostHash: CoreHost.hashFiles != null,
          onMessage: (m) => _fromWorker(zxPath, job, key, m));
      _worker = w.to;
      _workerIso = w.iso;
      if (job.cancelled) _worker?.send('stop');
    } catch (e) {
      _end(zxPath, job, 'failed', '$e');
    }
  }

  /// The sources a saved job looks at: a rescan's list, else its one
  /// `from` at `at`.
  static List<(String, String)> _sourcesOfSpec(Map<String, String> spec) {
    final many = spec['sources'];
    if (many != null) {
      try {
        return [
          for (final x in jsonDecode(many) as List) ('${(x as List)[0]}', '${x[1]}'),
        ];
      } catch (_) {}
    }
    return [(spec['from'] ?? '', spec['at'] ?? '')];
  }

  /// What the worker of [job] says (see collection_job_io.dart).
  void _fromWorker(String zxPath, CollectionJob job, String key, List m) {
    // A worker's last words after the shelf stopped (a profile switch, a
    // test's tear-down): nobody to tell.
    if (!identical(_jobs[zxPath], job)) return;
    if (_isDraft(zxPath) && const {'batch', 'gone', 'thumbs', 'left'}.contains(m[0])) {
      return _draftSays(zxPath, job, m);
    }
    switch (m[0]) {
      case 'looking':
        job.phase = 'looking';
        job.files = m[1] as int;
        job.bytes = m[2] as int;
        job.done = m[3] as int;
        _told(zxPath, job);
      case 'reading':
        job.phase = 'reading';
        job.done = m[1] as int;
        job.files = m[2] as int;
        job.bytesDone = m[3] as int;
        job.bytes = m[4] as int;
        job.current = m[5] as String;
        // Hashed here by the worker: paused as soon as the share is read.
        // Hashed by the host: paused when the next group is asked for.
        if (_onBattery(job) && CoreHost.hashFiles == null) _pause(job);
        _told(zxPath, job);
      case 'hash':
        final id = m[1];
        final paths = [for (final p in m[2] as List) p as String];
        final host = CoreHost.hashFiles;
        if (_onBattery(job)) {
          _pause(job);
          return;
        }
        unawaited(() async {
          List<String?>? out;
          try {
            if (host != null) out = await host(paths);
          } catch (_) {
            out = null; // the worker hashes them itself
          }
          _worker?.send(['hashed', id, out]);
        }());
      case 'batch':
        final id = m[1];
        final refs = [
          for (final r in m[2] as List)
            (path: (r as List)[0] as String, size: r[1] as int, shaHex: r[2] as String),
        ];
        final lists = Map<String, String>.from(m[3] as Map);
        final entry = job._spec?['entry'];
        unawaited(() async {
          try {
            final t = DateTime.now().millisecondsSinceEpoch;
            await CollectionBookPool.instance.use(
                zxPath,
                (b) => b.addRefs(refs, signKey: key, pieceLists: lists,
                    note: entry == null
                        ? null
                        : (db, wrote, first) => TorrentFold.noteFolder(db, entry, t, wrote: wrote, first: first)));
            _perf['writeMs'] = (_perf['writeMs'] ?? 0) + DateTime.now().millisecondsSinceEpoch - t;
            _worker?.send(['ack', id]);
          } catch (e) {
            // Not listed: the worker keeps them to read again next time.
            job.error = '$e';
            _worker?.send('stop');
          }
        }());
      case 'gone':
        final id = m[1];
        final paths = [for (final p in m[2] as List) p as String];
        final entry = job._spec?['entry'];
        unawaited(() async {
          try {
            final t = DateTime.now().millisecondsSinceEpoch;
            final n = await CollectionBookPool.instance.use(
                zxPath,
                (b) => b.removeRefs(paths, signKey: key,
                    note: entry == null ? null : (db, n) => TorrentFold.noteFolder(db, entry, t, gone: n)));
            job.removed += n;
            _worker?.send(['ack', id]);
          } catch (e) {
            job.error = '$e';
            _worker?.send('stop');
          }
        }());
      case 'previews':
        job.phase = 'previews';
        job.thumbs = m[1] as int;
        job.current = m[3] as String;
        // Decoding pictures costs the battery like reading them does.
        final decoded = m[2] as int;
        if (!PowerState.instance.isPowered && decoded > job.thumbBytes) {
          _batteryRead += decoded - job.thumbBytes;
          if (_batteryRead >= batteryBytes && !job.cancelled) _pause(job);
        }
        job.thumbBytes = decoded;
        _told(zxPath, job);
      case 'thumbs':
        final id = m[1];
        final thumbs = [
          for (final t in m[2] as List)
            (
              shaHex: (t as List)[0] as String,
              width: t[1] as int,
              height: t[2] as int,
              jpg: t[3] as Uint8List,
            ),
        ];
        unawaited(() async {
          try {
            await CollectionBookPool.instance.use(zxPath, (b) => b.addThumbs(thumbs, signKey: key));
            _worker?.send(['ack', id]);
          } catch (e) {
            job.error = '$e';
            _worker?.send('stop');
          }
        }());
      case 'left':
        // A source looked at whole: what it left out replaces what the
        // same source left out before (renamed since, or not).
        final at = File(zxPath).absolute.path;
        final from = m[1] as String;
        final n = m[2] as int;
        if (n == 0) {
          _left[at]?.remove(from);
          if (_left[at]?.isEmpty ?? false) _left.remove(at);
        } else {
          (_left[at] ??= {})[from] = {'n': n, 'some': List<String>.from(m[3] as List)};
          LogService.instance.add('collections: ${job.name}: $n names left out, not accepted in a torrent');
        }
        unawaited(_saveShelf());
      case 'end':
        job.failed = m[2] as int;
        _lastPerf = Map<String, int>.from(m[4] as Map);
        job.added = _lastPerf['read'] ?? 0;
        _addPerf(_lastPerf);
        if (m[2] as int > 0) {
          LogService.instance.add('collections: ${job.name}: ${m[2]} files could not be read '
              '(the first: ${m[3]})');
        }
        _finished = (m[1] as String, m[1] == 'failed' ? m[3] as String? : job.error);
        if (m[1] == 'paused') _finished = ('paused', null);
      case 'exit':
        final (state, error) = _finished ?? ('failed', job.error ?? 'the work stopped');
        _finished = null;
        _worker = null;
        _workerIso = null;
        // Thumbnails were written without a version each: one now.
        if (job.thumbs > 0) {
          unawaited(CollectionBookPool.instance
              .use(zxPath, (b) => b.reload())
              .catchError((Object _) {}));
        }
        _end(zxPath, job, state, error);
    }
  }

  (String, String?)? _finished;

  /// What each source folder of an own collection left out (by the
  /// collection's absolute path, then the source): `{n, some}`.
  final Map<String, Map<String, Map<String, Object?>>> _left = {};

  ({int count, List<String> some}) _leftOf(String zxPath) {
    final by = _left[File(zxPath).absolute.path];
    if (by == null) return (count: 0, some: const []);
    var count = 0;
    final some = <String>[];
    for (final v in by.values) {
      count += (v['n'] as num?)?.toInt() ?? 0;
      for (final x in (v['some'] as List? ?? const [])) {
        if (some.length < 20) some.add('$x');
      }
    }
    return (count: count, some: some);
  }

  /// Counts what [job] read on battery since it last told; true when its
  /// share ([batteryBytes]) is read and it should wait for a charger
  /// ([_onPower]).
  bool _onBattery(CollectionJob job) {
    final last = _lastBytes;
    _lastBytes = job.bytesDone;
    if (PowerState.instance.isPowered) return false;
    if (last >= 0 && job.bytesDone > last) _batteryRead += job.bytesDone - last;
    return _batteryRead >= batteryBytes && !job.cancelled;
  }

  void _pause(CollectionJob job) {
    if (job.pausing) return;
    job.pausing = true;
    LogService.instance.add('collections: ${job.name} waits for the charger '
        '(${job.done} of ${job.files} files read)');
    _worker?.send('pause');
  }

  /// What the jobs cost since the last `perf:` line (performance.md §8.5),
  /// and the main isolate's share: writing each batch into the collection.
  final Map<String, int> _perf = {};
  bool _perfOn = false;
  void _addPerf(Map<String, int> m) {
    m.forEach((k, v) => _perf[k] = (_perf[k] ?? 0) + v);
    if (_perfOn) return;
    _perfOn = true;
    CoreHost.perfSources['collection-job'] = () {
      final out = Map<String, int>.of(_perf);
      _perf.clear();
      return out;
    };
  }

  /// The last job's costs, for a test or a tool (not cleared by the line).
  Map<String, int> get lastPerf => Map.of(_lastPerf);
  Map<String, int> _lastPerf = {};

  void _end(String zxPath, CollectionJob job, String state, String? error) => unawaited(() async {
        if (_isDraft(zxPath) && state != 'paused') {
          _pending.removeWhere((p) => p['path'] == zxPath);
          await _saveShelf();
          await _draftEnds(zxPath, job, state, error);
          _jobs.remove(zxPath);
          _told(zxPath, job, force: true);
          _listChanged();
          if (!_jobs.values.any((j) => j.state == 'running')) await CoreHost.keepAlive.release('collections');
          _next();
          return;
        }
        if (state == 'done') _scannedMs[File(zxPath).absolute.path] = DateTime.now().millisecondsSinceEpoch;
        if (state == 'paused') {
          // Waits for the charger, on the shelf: saved so a restart waits
          // too, and listed as it is so far.
          job
            ..state = 'queued'
            ..waits = 'charger'
            ..phase = ''
            ..pausing = false;
          _pending.firstWhere((p) => p['path'] == zxPath, orElse: () => {})['waits'] = 'charger';
          await _saveShelf();
          await _look(zxPath);
          _told(zxPath, job, force: true);
          _listChanged();
          if (!_jobs.values.any((j) => j.state == 'running')) {
            await CoreHost.keepAlive.release('collections');
          }
          _next();
          return;
        }
        job.state = state;
        job.error = state == 'done' ? null : error;
        if (state != 'failed') _pending.removeWhere((p) => p['path'] == zxPath);
        await _saveShelf();
        // The list shows the new count before the job leaves it, and the
        // job's last word comes after: whoever waits on either sees it done.
        await _look(zxPath);
        _jobs.remove(zxPath);
        // Its last version may have waited while the job ran: said now.
        for (final c in XprsServedCollection.served) {
          if (c.path == File(zxPath).absolute.path) unawaited(c.refresh());
        }
        _told(zxPath, job, force: true);
        _listChanged();
        if (!_jobs.values.any((j) => j.state == 'running')) {
          await CoreHost.keepAlive.release('collections');
        }
        // A failure is not tried again at once: with the next work, or start.
        await _takenListed(zxPath, again: state == 'done' && job.failed == 0);
        // What others changed while this work wrote the list.
        unawaited(TorrentChanges.instance.settle(job.id).whenComplete(() => _pack(job.id)));
        _next();
      }());

  /// A file listed by reference that this device holds, by its hash: looked
  /// up in the file index (one keyed read), served from where it is.
  XprsHeldFile? _heldByRef(String shaHex) {
    final r = _byRef(shaHex) ?? _sentAs(shaHex);
    if (r == null) {
      final w = TorrentVault.instance.where(shaHex);
      if (w == null || !TorrentVault.instance.gives(w.x6)) return null;
      return XprsHeldFile(
          reader: (o, n) => TorrentVault.instance.bytes(shaHex, o, n),
          shaHex: shaHex.toLowerCase(),
          size: w.size,
          name: w.entry,
          ext: w.entry.split('.').last);
    }
    final name = r.path.split('/').last;
    final dot = name.lastIndexOf('.');
    return XprsHeldFile(
        reader: (o, n) async =>
            await XprsServedCollection.readDisk(r.disk, r.size, r.mtime, o, n) ?? await TorrentVault.instance.bytes(shaHex, o, n),
        shaHex: shaHex.toLowerCase(),
        size: r.size,
        name: name,
        ext: dot > 0 ? name.substring(dot + 1).toLowerCase() : '');
  }

  /// The torrent the file with this hash is given with: one made here, or one
  /// it was downloaded for.
  ({String what, String name, int bytes})? _about(String shaHex) {
    final d = downloads.byHash(shaHex);
    if (d != null) return (what: d.x6, name: d.name, bytes: 0);
    if (_sentAs(shaHex) case final r?) return (what: r.zx, name: r.path.split('/').last, bytes: r.size);
    final r = _byRefIn(shaHex, (_, __) => true);
    final s = r == null ? null : _seen[r.zx];
    return s == null || s.id.isEmpty ? null : (what: s.id, name: s.name, bytes: s.bytes ?? 0);
  }

  /// Where the file with hash [shaHex] of an own collection is on this
  /// device (and its size and time when it was read), or null.
  ({String zx, String path, String disk, int size, int mtime})? _byRef(String shaHex) =>
      // A private collection's files are for its door alone.
      _byRefIn(shaHex, (zx, _) => !_priv(zx) && !(_isDraft(zx) && _isSecret(_draftOf(zx))));

  /// Where the file at [collectionPath] of own collection [zxPath] is on
  /// this device, or null: the file index's row for it (each file's own
  /// place, whichever folder it came from), else the deepest source whose
  /// place holds it.
  String? diskOf(String zxPath, String collectionPath) {
    final zx = File(zxPath).absolute.path;
    try {
      final db = _index ??= openStoreDb('$dir/$indexFile', pageSize: 4096);
      // Under the name its folder has it by, when a moderator gave it another.
      for (final at in _diskNames(zx, collectionPath)) {
        final r = db.select('SELECT disk FROM files WHERE zx = ? AND path = ? LIMIT 1', [zx, at]);
        if (r.isNotEmpty) return r.first['disk'] as String;
      }
    } catch (_) {}
    final roots = _roots[zx];
    if (roots == null) return null;
    String? best, bestAt;
    for (final e in roots.entries) {
      final k = e.value;
      final hit = k.isEmpty || collectionPath == k || collectionPath.startsWith('$k/');
      if (hit && (bestAt == null || k.length > bestAt.length)) {
        bestAt = k;
        best = e.key;
      }
    }
    if (best == null || bestAt == null) return null;
    if (collectionPath == bestAt) return best;
    return '$best/${bestAt.isEmpty ? collectionPath : collectionPath.substring(bestAt.length + 1)}';
  }

  /// [path] of own torrent [zx], and what its folder here may call it: others
  /// renamed it since.
  Iterable<String> _diskNames(String zx, String path) sync* {
    for (final e in (_renamed[zx] ?? const <String, String>{}).entries) {
      if (e.value == path) yield e.key;
      if (e.key.endsWith('/') && e.value.isNotEmpty && path.startsWith(e.value)) {
        yield '${e.key}${path.substring(e.value.length)}';
      }
    }
    yield path;
  }

  /// The sources of own collection [id] on this device: `[{disk, at}]`,
  /// what its Details show and a rescan looks at.
  List<Map<String, String>> sources(String id) {
    final p = _ownPathOf(id);
    final roots = p == null ? null : _roots[File(p).absolute.path];
    if (roots == null) return const [];
    return [
      for (final e in roots.entries) {'disk': e.key, 'at': e.value},
    ]..sort((a, b) => '${a['at']}${a['disk']}'.compareTo('${b['at']}${b['disk']}'));
  }

  /// How long after a look an open or a return to the app looks again.
  static const Duration rescanAfter = Duration(minutes: 15);

  /// The most files an own collection may list for an open or a return to
  /// the app to look at it by itself; a bigger one (a whole memory card)
  /// is looked at when its owner asks (Refresh).
  static const int rescanFilesMax = 20000;

  /// Looks at every source of own collection [id] again: files added or
  /// changed since are listed in a new version, as an Add would (the job
  /// reads only what it has not read). [asked]: its owner tapped Refresh,
  /// so it looks whatever its size and however recently it looked.
  /// Answers whether a look was queued (false: one is running, nothing to
  /// look at, or not due).
  Future<bool> rescan(String id, {bool asked = false}) async {
    final p = _ownPathOf(id);
    if (p == null) return false;
    final zx = File(p).absolute.path;
    if (_jobs.containsKey(zx) || keyOf(id).isEmpty) return false;
    if (!asked) {
      final last = _scannedMs[zx] ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - last < rescanAfter.inMilliseconds) return false;
      if ((_seen[zx]?.files ?? 0) > rescanFilesMax) return false;
    }
    final out = <List<String>>[];
    for (final e in (_roots[zx] ?? const <String, String>{}).entries) {
      final type = await FileSystemEntity.type(e.key);
      if (type == FileSystemEntityType.directory) {
        out.add([e.key, e.value]);
      } else if (type == FileSystemEntityType.file) {
        final at = e.value.contains('/') ? e.value.substring(0, e.value.lastIndexOf('/')) : '';
        out.add([e.key, at]);
      }
    }
    if (out.isEmpty) return false;
    _scannedMs[zx] = DateTime.now().millisecondsSinceEpoch;
    _start(zx, {'from': out.first[0], 'at': out.first[1], 'sources': jsonEncode(out), 'kind': 'rescan'});
    return true;
  }

  /// The owner is back in the app: own collections not looked at lately
  /// are looked at again ([rescan]), one job after another.
  void _onForeground() {
    askArchives(soon: true);
    for (final p in [..._own]) {
      final id = _seen[File(p).absolute.path]?.id ?? '';
      if (id.isNotEmpty) unawaited(rescan(id));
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

  /// What is directly under [prefix] ('' or a folder ending in '/') of
  /// collection [id]: folders first, then files, at most [pageMax]. From
  /// the archive when it is on this device (a grouped query, never the
  /// catalog in memory), else from the follow's news.
  /// Answers `{"folders":[{"name","files"}],"files":[{"path","name","size",
  /// "ref","title"}],"more":bool}`.
  void browse(String req, String id, String prefix) => unawaited(() async {
        try {
          final path = pathOf(id);
          // What others did in it meanwhile is said when it is here ([changedTopic]).
          if (prefix.isEmpty) unawaited(freshen(id));
          final all = <({String path, int size, String ref, String? title})>[];
          if (path != null) {
            _answer(
                req,
                _flagged(await CollectionBookPool.instance.use(TorrentChanges.instance.shown(path), (b) async {
                  final level = await b.level(prefix, max: pageMax);
                  await _thumbsOf(b, level);
                  return level;
                })));
            return;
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
          _answer(req, _flagged(collectionLevel(all, prefix, max: pageMax)));
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Each picture of [level] that has a thumbnail in its catalog gets
  /// `"thumb"`: the thumbnail, taken out of the catalog once into
  /// [thumbDir] (by its picture's hash), for a screen to draw.
  Future<void> _thumbsOf(XprsCollectionBook b, Map<String, Object?> level) async {
    final rows = [
      for (final e in (level['files'] as List? ?? const []))
        if (e is Map && collectionThumbable('${e['name']}')) e,
    ];
    if (rows.isEmpty) return;
    final dir = Directory(thumbDir);
    for (final e in rows) {
      final sha = xprsFileShaOf('${e['ref']}');
      if (sha == null) continue;
      final f = File('${dir.path}/$sha.jpg');
      if (await f.exists()) {
        e['thumb'] = f.path;
        continue;
      }
      final jpg = await b.thumbOf(sha);
      if (jpg == null) continue;
      try {
        await dir.create(recursive: true);
        final part = File('${f.path}.part');
        await part.writeAsBytes(jpg, flush: true);
        await part.rename(f.path);
        e['thumb'] = f.path;
      } catch (_) {}
    }
  }

  /// Where thumbnails taken out of catalogs are kept for screens: a cache,
  /// the catalogs keep them.
  String get thumbDir => '$dir/thumbs';

  /// A level as [browse] answers it, each name this device does not accept
  /// in a torrent (collection_names.dart: somebody else's, or made before
  /// the rule) flagged with `"refused": why`. Never written to disk as it
  /// is ([open] uses [torrentSafeName]).
  Map<String, Object?> _flagged(Map<String, Object?> level) {
    // Each file being fetched, or fetched, says how far it is.
    if (downloads.all.isNotEmpty || _inZx.isNotEmpty) {
      for (final e in (level['files'] as List? ?? const [])) {
        if (e is! Map) continue;
        final sha = xprsFileShaOf('${e['ref'] ?? ''}');
        final l = sha == null ? null : _loadOf(sha);
        if (l != null) e['dl'] = l;
      }
    }
    for (final (key, folder) in [('folders', true), ('files', false)]) {
      for (final e in (level[key] as List? ?? const [])) {
        if (e is! Map) continue;
        final why = torrentNameRefusal('${e['name']}', folder: folder);
        if (why != null) e['refused'] = why;
      }
    }
    return level;
  }

  /// How far the file with hash [sha] is here; one in an archive is whole. Null:
  /// nothing of it was asked for.
  Map<String, Object?>? _loadOf(String sha) =>
      downloads.byHash(sha)?.brief() ??
      (TorrentVault.instance.has(sha) ? {'sha': sha, 'state': TorrentState.done.name, 'percent': 100} : null);

  /// The reference to [path] in collection [id] (collection_ref.dart), a
  /// file's present content with [version]: answers `{"ref":"@X6..."}`,
  /// with `"exact":false` when another name beside it reads the same.
  void reference(String req, String id, String path, {bool version = false}) =>
      unawaited(() async {
        try {
          // [id] is the collection's X6, as the list names it.
          await CollectionBookPool.instance.use(_localPath(id), (b) async {
            final r = await b.refOf(id, path, version: version);
            _answer(req, {'ref': r.ref, 'address': r.address, if (!r.exact) 'exact': false});
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// What address [text] names, before anything is opened: `{"x6","whole",
  /// "place" (as it follows the X6: '', '/NAMES', '-VERSION'), "here"}` or
  /// null. `here`: `own` or `followed` when it is on this device already,
  /// `other` when a torrent of another key goes by the same X6 here.
  Map<String, Object?>? readRef(String text) {
    final r = parseTorrentRef(text);
    if (r == null) return null;
    var here = '';
    for (final row in list()) {
      if (row.id != r.x6) continue;
      final key = publicKeyOf(r.x6);
      here = r.key.isNotEmpty && key != null && key != r.key
          ? 'other'
          : row.role == 'own' ? 'own' : 'followed';
    }
    return {
      'x6': r.x6,
      // The address of the torrent itself, when the whole key was given.
      if (r.key.isNotEmpty) 'whole': torrentAddressOf(r.key),
      'place': '${TorrentRef(r.x6, names: r.names, version: r.version)}'.substring(r.x6.length + 1),
      'here': here,
    };
  }

  /// The whole public key (hex) of torrent [x6] on this device; null: not
  /// known (yet).
  String? publicKeyOf(String x6) {
    final nsec = _own.any((p) => _seen[File(p).absolute.path]?.id == x6) ? keyOf(x6) : '';
    if (nsec.isNotEmpty) {
      return NostrCrypto.derivePublicKey(NostrCrypto.decodeNsec(nsec)).toLowerCase();
    }
    return XprsCollectionFollows.instance.follows
        .where((f) => f.id == x6 && f.prefix.isEmpty)
        .firstOrNull
        ?.admin;
  }

  /// Where reference [ref] leads in collection [id]
  /// (XprsCollectionBook.resolveRef): `{"path":..,"whole":bool}` for a
  /// folder, with `"file":{..}` for a file. An error when nothing matches,
  /// or the version named is not in it any more.
  void resolve(String req, String id, String ref) => unawaited(() async {
        try {
          final r = parseTorrentRef(ref) ?? parseTorrentRef('@$ref');
          if (r == null) throw StateError('not a reference');
          await CollectionBookPool.instance.use(_localPath(id), (b) async {
            final at = await b.resolveRef(r);
            if (at == null) {
              // Only a file listed where it lies on disk loses its old
              // content; a packed one keeps every version (fileVersion).
              throw StateError(r.version.isNotEmpty
                  ? 'that version is not in it any more: the file was changed or removed on its owner\'s disk'
                  : 'nothing in it by that name');
            }
            final d = at.file && at.generation == 0 ? await b.describe(at.path) : null;
            _answer(req, {
              'path': at.path,
              'whole': at.whole,
              if (d != null) 'file': _entryJson(d.file),
              if (at.generation > 0) 'file': {'path': at.path},
              // An earlier version: open it with this (open's `generation`).
              if (at.generation > 0) 'generation': at.generation,
            });
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// The file at [filePath] of collection [id] (on this device) with its
  /// metadata and companions. Answers `{"file":{..},"companions":[..]}`.
  /// [sha], when [filePath] is empty: the file is found by the start of its
  /// SHA-256 in hex (a torrent reference's `-1F3A9C04B2E7`).
  void describe(String req, String id, String filePath, {String sha = ''}) => unawaited(() async {
        try {
          await CollectionBookPool.instance.use(_localPath(id), (b) async {
            var at = filePath;
            if (at.isEmpty && sha.isNotEmpty) {
              final hex = sha.toLowerCase();
              if (hex.length.isOdd || !RegExp(r'^[0-9a-f]{8,64}$').hasMatch(hex)) {
                throw StateError('not a file reference');
              }
              at = await b.pathOfSha([
                    for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
                  ]) ??
                  '';
              if (at.isEmpty) throw StateError('no file of the collection has this reference');
            }
            final d = await b.describe(at);
            if (d == null) throw StateError('$at is not in the collection');
            final v = await b.fileVersion(at);
            _answer(req, {
              'file': {..._entryJson(d.file), if (v != null) 'version': v},
              'companions': [for (final c in d.companions) _entryJson(c)],
              'dl': ?_loadOf(d.file.shaHex),
            });
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Says what the file at [filePath] of own collection [id] is: its
  /// [title], [description] and [tags] (XPRS.md 7.7.1), in a version signed
  /// by the collection's key, so every follower reads it too. Empty values
  /// clear them. Answers `{"file":{..}}` as [describe] has it now.
  void describeAs(String req, String id, String filePath,
          {String title = '', String description = '', List<String> tags = const []}) =>
      unawaited(() async {
        try {
          final path = _ownPathOf(id);
          if (path == null) {
            final now = await changeTorrent(id, TorrentChange([
              TorrentStep.describe(filePath, was: await _shaAt(id, filePath), title: title.trim(),
                  description: description.trim(), tags: [for (final t in tags) if (t.trim().isNotEmpty) t.trim()]),
            ]));
            _answer(req, {...now});
            return;
          }
          final key = keyOf(id);
          if (key.isEmpty) throw StateError('the key of $id is not on this device');
          await CollectionBookPool.instance.use(path, (b) async {
            await b.setMeta(
                filePath,
                CollectionMeta(
                  title: title.trim().isEmpty ? null : title.trim(),
                  description: description.trim().isEmpty ? null : description.trim(),
                  tags: [
                    for (final t in tags)
                      if (t.trim().isNotEmpty) t.trim(),
                  ],
                ),
                signKey: key);
            final d = await b.describe(filePath);
            _answer(req, {'file': d == null ? null : _entryJson(d.file)});
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Files of collection [id] (on this device) matching [query]. Answers
  /// `{"files":[..]}`.
  /// Looks for torrents and files called like [query] at the archives
  /// (TorrentFinder): answers `{"rows":[{address,x6,name,files,bytes,path?,size?
  /// }],"asked":n,"answered":n}` when all have answered or run out of time.
  /// What the first ones know is said meanwhile on the topic as
  /// `{"found":req,"rows":[..]}`.
  void find(String req, String query) => unawaited(() async {
        try {
          final r = await lookFor(query, (all) {
            publish(changedTopic, jsonEncode({'found': req, 'n': all.length}));
            _partly[req] = jsonEncode(
                {'rows': [for (final f in all.take(pageMax)) f.toJson()], 'more': true});
          });
          _partly.remove(req);
          _answer(req, r);
        } catch (e) {
          _partly.remove(req);
          _fail(req, e);
        }
      }());
  final Map<String, String> _partly = {};

  /// Torrents and files by words, at the archives: `{rows, asked, answered,
  /// silent?}`. [found]: what there is so far.
  Future<Map<String, Object?>> lookFor(String query, [void Function(List<TorrentFound> all)? found]) async {
    final q = query.trim();
    if (q.length < 2) throw StateError('enter at least two characters');
    var last = const <TorrentFound>[];
    final r = await TorrentFinder.instance.find(q, (all) {
      last = all;
      found?.call(all);
    });
    return {
      'rows': [for (final f in last.take(pageMax)) f.toJson()],
      'asked': r.asked,
      'answered': r.answered,
      if (r.silent.isNotEmpty) 'silent': r.silent.take(20).toList(),
    };
  }

  /// Who has the file at [path] of this device, and, for a picture, what looks
  /// like it (`alike`, the same shape).
  Future<Map<String, Object?>> lookForFile(String path) async {
    final file = File(path);
    final r = await lookFor(await offThread(flashSha256OfFile, path));
    if (await file.length() > 32 << 20) return r;
    final b = BytesBuilder(copy: false);
    await for (final part in file.openRead()) {
      b.add(part);
    }
    final like = await offThread(pictureHash, b.takeBytes(), debugLabel: 'picture-hash');
    return like == null ? r : {...r, 'alike': await lookFor('like:$like')};
  }

  /// What to search for pictures like [path] of torrent [id]: `{"q":"like:.."}`.
  void likeness(String req, String id, String path) => unawaited(() async {
        try {
          final jpg = await CollectionBookPool.instance.use(_localPath(id), (b) async {
            final f = (await b.describe(path))?.file;
            return f == null ? null : await b.thumbOf(f.shaHex);
          });
          final h = jpg == null ? null : await offThread(pictureHash, jpg, debugLabel: 'picture-hash');
          if (h == null) throw StateError('The file has no image to compare');
          _answer(req, {'q': 'like:$h'});
        } catch (e) {
          _fail(req, e);
        }
      }());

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
  ///
  /// [generation] above 0: the file as that version of the archive had it
  /// (an earlier content a pinned reference names, [resolve]).
  ///
  /// [to]: who opens it, the system of this device when not said.
  void open(String req, String id, String filePath,
          {int generation = 0, Future<bool> Function(String path)? to}) =>
      unawaited(() async {
        final openFile = to ?? CoreHost.openFile;
        try {
          final zx = _localPath(id);
          if (generation > 0) {
            final out = await CollectionBookPool.instance.use(zx, (b) async {
              await _pruneOpened();
              final d = await Directory('$dir/.opened/v$generation-${filePath.hashCode.toUnsigned(32)}')
                  .create(recursive: true);
              final to = '${d.path}/${torrentSafeName(filePath.split('/').last)}';
              if (await File(to).exists()) return to;
              if (!await b.saveAt(filePath, generation, to)) {
                throw StateError('this version of $filePath is not available');
              }
              return to;
            });
            _answer(req, {'opened': await openFile(out)});
            return;
          }
          final own = _own.any((p) => File(p).absolute.path == File(zx).absolute.path);
          CollectionEntry? elsewhere;
          var out = await CollectionBookPool.instance.use(zx, (b) async {
            final e = (await b.describe(filePath))?.file;
            if (e == null) throw StateError('$filePath is not in the collection');
            if (e.byRef && !own) {
              // Someone else's, listed where it lies on their device: the
              // bytes are theirs to send (below, with the book let go).
              elsewhere = e;
              return '';
            }
            if (e.byRef) {
              // Where it is on this device: nothing to copy.
              final disk = diskOf(zx, filePath);
              if (disk == null || !await File(disk).exists()) {
                if (await _outOfVault(e.shaHex, filePath.split('/').last) case final out?) return out;
                // Added by somebody else, and on their device so far.
                if ((await TorrentFold.addedBy(b, filePath)).isNotEmpty) {
                  elsewhere = e;
                  return '';
                }
                throw StateError('file not found: $filePath was moved or deleted');
              }
              return disk;
            }
            // Inside the app's own folder, which it may hand to another app
            // (Android shares files from there; the system temp folder was
            // not among them, so every Open said nothing opens it).
            await _pruneOpened();
            final d = await Directory('$dir/.opened/${e.shaHex.substring(0, 16)}')
                .create(recursive: true);
            final to = '${d.path}/${torrentSafeName(filePath.split('/').last)}';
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
          final e = elsewhere;
          if (e == null) {
            // here
          } else if (await _outOfVault(e.shaHex, filePath.split('/').last) case final there?) {
            out = there;
          } else if (_privateFollow(id)) {
            out = await _fetchToOpen(id, filePath, e);
          } else {
            // Known by its hash, taken from whoever has it.
            final d = await _download(id, e, now: true, order: PieceOrder.sequential);
            if (d.state != TorrentState.done) {
              _answer(req, {'opened': false, 'download': d.view()});
              return;
            }
            out = d.file;
          }
          _answer(req, {'opened': await openFile(out)});
        } catch (e) {
          _fail(req, e);
        }
      }());

  static String _sha256Hex(List<int> b) => sha256.convert(b).toString();

  // ── Downloads (torrent_downloads_io.dart) ──

  /// The files of open torrents being fetched here, and those fetched.
  TorrentDownloads downloads = TorrentDownloads.instance;

  bool _privateFollow(String id) => XprsCollectionFollows.instance.follows
      .any((f) => f.id == id && f.private);

  String _x6At(String path) => _seen[File(path).absolute.path]?.id ?? '';

  /// What [id] is called, for a caller in Dart.
  String nameOf(String id) => _nameOf(id);

  /// The own torrent made from [folder] (an absolute path), if there is one.
  String? sharedFrom(String folder) {
    for (final e in _roots.entries) {
      if (e.value.containsKey(folder) && _own.contains(e.key)) {
        return _seen[e.key]?.id;
      }
    }
    return null;
  }

  /// What is being done on own torrent [id] now.
  CollectionJob? jobOf(String id) {
    final p = pathOf(id);
    return p == null ? null : _jobs[File(p).absolute.path];
  }

  String _nameOf(String id) =>
      list().where((r) => r.id == id && r.name.isNotEmpty).firstOrNull?.name ?? id;

  /// Followed privately here (XPRS.md 16.2)?
  bool _isAlone(String x6) => XprsCollectionFollows.instance.follows
      .any((f) => f.alone && f.id == x6);

  List<String> _knownHolders(String x6) => [
        for (final f in XprsCollectionFollows.instance.follows)
          if (f.id == x6 && !f.private) ...[f.holder, ...f.alt],
        // Who added files has them, and who sent an accepted file.
        ...?_adders[x6],
        ...{
          for (final s in _submissions[x6] ?? const <Map<String, Object?>>[])
            if (s['taken'] != null && s['here'] == null) '${s['from']}',
        },
      ];

  Future<TorrentDownload> _download(String id, CollectionEntry e,
      {bool now = false, PieceOrder order = PieceOrder.any, bool hosted = false}) async {
    final door = _isSecret(id);
    final ph = door
        ? null
        : await CollectionBookPool.instance.use(_localPath(id), (b) => b.pieceListOf(e.path));
    await _calledAs(id, e);
    return downloads.add(
        x6: id,
        name: _nameOf(id),
        path: e.path,
        shaHex: e.shaHex,
        size: e.size,
        ext: e.ext,
        pieceList: ph,
        order: order,
        hosted: hosted,
        door: door,
        now: now);
  }

  /// Who shares private torrent [x6] with this person, and as whom they ask.
  ({String holder, String self})? _doorOf(String x6) {
    final f = XprsCollectionFollows.instance.follows
        .where((f) => f.id == x6 && f.private && f.holder.isNotEmpty)
        .firstOrNull;
    if (f != null) return (holder: f.holder, self: self());
    // One's own: whoever added files to it.
    final by = _priv(_ownPathOf(x6) ?? '') ? _adders[x6]?.firstOrNull : null;
    return by == null ? null : (holder: by, self: self());
  }

  /// A range of a file of a private torrent this person was let into, from
  /// whoever shares it.
  Future<({int status, Uint8List? bytes})?> _privateRange(TorrentDownload d, int offset, int length) async {
    final f = XprsCollectionFollows.instance.follows
        .where((f) => f.id == d.x6 && f.private && f.holder.isNotEmpty)
        .firstOrNull;
    // The owner's door, a moderator's, and who added the file: the one that gave the
    // last piece first.
    final by = pathOf(d.x6) == null
        ? ''
        : await CollectionBookPool.instance.use(_localPath(d.x6), (b) => TorrentFold.addedBy(b, d.renamed ?? d.path)).catchError((Object _) => '');
    final to = {?_gaveLast[d.shaHex], ?f?.holder, ...await _doorsOf(d.x6), if (by.isNotEmpty) by};
    ({int status, Uint8List? bytes})? said;
    for (final c in to) {
      final r = await doorRange(c, xprsFileRefOf(d.shaHex, d.ext), offset, length);
      if (r == null) continue;
      said = (status: r.status, bytes: r.bytes);
      if (r.status != 206) continue;
      _gaveLast[d.shaHex] = c;
      return said;
    }
    // Where several give, one that does not have it says nothing about the torrent:
    // it is looked for again.
    return to.length > 1 && said?.status == 404 ? null : said;
  }

  /// Downloads the file [path] of torrent [id], or every file under a folder
  /// ('' the whole torrent). Answers `{"files": n, "bytes": n}`: what was
  /// added.
  /// Plays a video or a song of a torrent, here or still on its way
  /// ([TorrentDownloads.play]).
  void play(String req, String id, String path,
          {Future<bool> Function(Uri url, {required String name, required String type})? to}) =>
      unawaited(() async {
        try {
          final e = await CollectionBookPool.instance
              .use(_localPath(id), (b) async => (await b.describe(path))?.file);
          if (e == null) throw StateError('$path is not in the torrent');
          final name = path.split('/').last;
          // In an archive: played out of it.
          if (TorrentVault.instance.where(e.shaHex) case final w? when downloads.byHash(e.shaHex) == null) {
            final url = await downloads.player.open(e.shaHex)
                ? downloads.player.urlOf(PlayFile(
                    sha: e.shaHex, name: name, file: '${TorrentPlay.inZx}${w.zx}|${w.entry}', size: e.size, pieceSize: 1 << 20, pieces: null))
                : null;
            _answer(req, {
              'opened': url != null && await (to ?? CoreHost.play)(url, name: name, type: playTypeOf(name))
            });
            return;
          }
          // This device's own file lies where its owner keeps it.
          final own = _byRef(e.shaHex);
          if (own != null && downloads.byHash(e.shaHex) == null) {
            open(req, id, path,
                to: to == null ? null : (f) => to(Uri.file(f), name: name, type: playTypeOf(name)));
            return;
          }
          await _download(id, e, now: true, order: PieceOrder.sequential);
          final url = await downloads.play(e.shaHex);
          _answer(req, {
            'opened': url != null &&
                await (to ?? CoreHost.play)(url, name: name, type: playTypeOf(name))
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  void download(String req, String id, String path, {String order = '', bool now = false}) =>
      unawaited(() async {
        try {
          final want = order == 'sequential' ? PieceOrder.sequential : PieceOrder.any;
          final one = path.isEmpty
              ? null
              : await CollectionBookPool.instance
                  .use(_localPath(id), (b) async => (await b.describe(path))?.file);
          if (one != null) {
            final d = await _download(id, one, now: now, order: want);
            _answer(req, {'files': 1, 'bytes': d.size, 'download': d.view()});
            return;
          }
          final n = await _downloadUnder(id, path, want);
          if (n.files == 0 && n.here == 0) {
            throw StateError(path.isEmpty ? 'there is nothing in the torrent yet' : '$path is not in the torrent');
          }
          _answer(req, {'files': n.files, 'bytes': n.bytes, if (n.here > 0) 'here': n.here});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// The most files one tap adds; a torrent of more is added again when
  /// those are done.
  static const int downloadMax = 5000;

  /// Files of a followed torrent this device has anyway, in a torrent of its
  /// own or downloaded with another: not fetched again, and held as much.
  final Map<String, Set<String>> _hereAnyway = {};

  /// How many files of [x6] are here, and which.
  Set<String> _filesHere(String x6) => {
        for (final d in downloads.of(x6))
          if (d.state == TorrentState.done) d.shaHex,
        for (final h in _hereAnyway[x6] ?? const <String>{})
          if (_hasAnyway(h, x6)) h,
      };

  /// Kept: nothing looks for them again after a restart.
  void _foundAnyway() {
    CollectionState.at(dir).put('anyway', {for (final e in _hereAnyway.entries) e.key: e.value.toList()});
    _listChanged();
  }

  /// How many files of torrent [x6] are here with another one, and are in no
  /// download of [x6].
  int hereAnyway(String x6) {
    final known = _hereAnyway[x6];
    if (known == null || known.isEmpty) return 0;
    final own = <String>{}, done = <String>{};
    for (final d in downloads.all) {
      if (d.x6 == x6 || d.also.any((a) => a.x6 == x6)) {
        own.add(d.shaHex);
      } else if (d.state == TorrentState.done) {
        done.add(d.shaHex);
      }
    }
    return known.where((h) => !own.contains(h) && (done.contains(h) || _byRef(h) != null || TorrentVault.instance.has(h))).length;
  }

  bool _hasAnyway(String shaHex, String x6) {
    final d = downloads.byHash(shaHex);
    return (d != null && d.x6 != x6 && d.state == TorrentState.done) || _byRef(shaHex) != null || TorrentVault.instance.has(shaHex);
  }

  /// The file [e] of torrent [id] is here, or on its way: under the name the
  /// torrent has for it now, and as often as the torrent lists it.
  Future<void> _calledAs(String id, CollectionEntry e) async {
    final d = downloads.byHash(e.shaHex);
    if (d == null || d.goesTo(id, e.path)) return;
    if (d.x6 != id || await _names(id, d.renamed ?? d.path, d.shaHex)) {
      await downloads.alsoAt(d, id, _nameOf(id), e.path);
    } else {
      await downloads.calledNow(d, e.path);
    }
  }

  Future<bool> _names(String id, String path, String shaHex) async =>
      (await CollectionBookPool.instance.use(_localPath(id), (b) => b.describe(path)))
          ?.file.shaHex.toLowerCase() ==
      shaHex;

  /// A new version of torrent [id]: what is here of it is called as it is there.
  Future<void> _namesOf(String id) async {
    for (final d in downloads.of(id).toList()) {
      if (await _names(id, d.renamed ?? d.path, d.shaHex)) continue;
      final to = await CollectionBookPool.instance.use(_localPath(id), (b) => b.pathOfSha([
            for (var i = 0; i + 1 < d.shaHex.length; i += 2)
              int.parse(d.shaHex.substring(i, i + 2), radix: 16)
          ]));
      if (to != null) {
        await downloads.calledNow(d, to);
      } else if (!d.over) {
        // Gone from the torrent: nobody keeps it any more, and it would be
        // looked for without end. What is here whole stays.
        await downloads.remove(d.shaHex);
      }
    }
  }

  /// What was added, and how many files were here already.
  Future<({int files, int bytes, int here})> _downloadUnder(
      String id, String prefix, PieceOrder order, {bool hosted = false}) async {
    var files = 0, bytes = 0, here = 0, after = '';
    var found = false;
    while (files < downloadMax) {
      final page = await CollectionBookPool.instance
          .use(_localPath(id), (b) => b.filesUnder(prefix, after: after));
      if (page.isEmpty) break;
      after = page.last.path;
      for (final e in page) {
        final had = downloads.byHash(e.shaHex);
        if (had?.x6 == id && had?.state == TorrentState.done) {
          if (!hosted) downloads.askedFor(had!);
          await _calledAs(id, e);
          here++;
          continue;
        }
        if (_hasAnyway(e.shaHex, id)) {
          await _calledAs(id, e);
          if ((_hereAnyway[id] ??= {}).add(e.shaHex)) found = true;
          here++;
          continue;
        }
        final d = await _download(id, e, order: order, hosted: hosted);
        files++;
        bytes += d.size;
      }
    }
    if (found) _foundAnyway();
    return (files: files, bytes: bytes, here: here);
  }

  /// The list of a followed torrent is here, or grew: what its follow
  /// downloads by itself is added. "Keep": everything; else the news, on
  /// Wi-Fi or on any network as its switch says.
  void _onCatalog(CollectionFollow f) => unawaited(() async {
        final path = f.keepPath;
        if (path == null) return;
        await _look(path);
        try {
          final was = f.version;
          unawaited(TorrentChanges.instance.settle(f.id));
          await _newsOf(f, path);
          if (f.version != was) await _namesOf(f.id);
          _listChanged();
          if (f.keepFiles) {
            if (_tooLarge(f)) {
              LogService.instance.add('collections: ${f.id} is larger than ${f.keptFor} may have here');
              await unfollow(f.key);
              return;
            }
            await _downloadUnder(f.id, '', PieceOrder.any, hosted: f.keptFor.isNotEmpty);
            if (_hereAnyway[f.id]?.isNotEmpty ?? false) _onHolding(f.id);
            _keptWhole(f.id);
            return;
          }
          unawaited(_hostNow(f));
          if (f.mode == CollectionFetchMode.notify || f.check == 'broken') return;
          if (f.mode == CollectionFetchMode.wifi) {
            final k = await CapacityGovernor.instance.detectNetwork();
            if (k != NetKind.wifi && k != NetKind.ethernet) return;
          }
          for (final n in f.news.toList()) {
            final e = await CollectionBookPool.instance
                .use(path, (b) async => (await b.describe(n.path))?.file);
            if (e != null) await _download(f.id, e);
          }
        } catch (e) {
          LogService.instance.add('collections: ${f.id}: not downloaded: $e');
        }
      }());

  // ── Following is hosting (XPRS.md 12.9.2, torrent_hosting.dart) ──

  /// Bytes this device gives to the torrents it follows, all together, on top
  /// of what somebody here asked for. 0: none.
  static int Function() hostRoom =
      () => (PreferencesService.instanceSync?.torrentHostMb ?? 0) * 1000000;

  /// May this device fetch for others now: on Wi-Fi or a cable, and its owner
  /// left hosting on. On battery a phone works for its owner only.
  static Future<bool> Function() hostsNow = () async {
    if (!PowerState.instance.worksForOthers) return false;
    if (!(PreferencesService.instanceSync?.xprsHosting ?? true)) return false;
    final k = await CapacityGovernor.instance.detectNetwork();
    return k == NetKind.wifi || k == NetKind.ethernet;
  };

  /// What a holder says it has of a torrent; null when it was not reached or
  /// does not know the question.
  static Future<TorrentHeld?> Function(String holder, String x6) askHeld = (holder, x6) async {
    final v = await StationVisits.instance.to(holder).timeout(const Duration(seconds: 45), onTimeout: () => null);
    final r = await v?.call('GET', '/api/xprs/torrents', {'holds': x6});
    if (r == null || r.status != 200) return null;
    return (
      whole: r.json['whole'] == true,
      prefixes: {for (final p in (r.json['have'] as List? ?? const []).take(20000)) if (p is String) p},
    );
  };

  /// The answer to that question here: null for a torrent this device does not
  /// hold, or does not speak of.
  Map<String, Object?>? held(String x6) {
    final c = x6.trim().toUpperCase();
    final path = pathOf(c);
    if (path != null && isPrivate(path)) return null;
    if (path != null && _own.contains(path)) {
      // What others added may not be here yet.
      final others = _adders[c]?.isNotEmpty ?? false;
      return {'ok': true, 'whole': !others, if (others) 'have': [for (final h in _filesHere(c)) heldPrefix(h)]};
    }
    final f = XprsCollectionFollows.instance.follows.where((f) => f.id == c).firstOrNull;
    if (f == null || f.private || f.alone) return null;
    final have = [for (final h in _filesHere(c)) heldPrefix(h)];
    final n = path == null ? 0 : _seen[path]?.files ?? 0;
    return {'ok': true, 'whole': n > 0 && have.length >= n, 'have': have.take(20000).toList()};
  }

  final Set<String> _hosting = {};

  /// Takes files of the followed torrent [f] for others, the rarest first, as
  /// far as this device's room goes.
  Future<void> _hostNow(CollectionFollow f) async {
    if (f.private || f.alone || f.looked || f.keepFiles || f.check == 'broken' || f.prefix.isNotEmpty) return;
    if (!_hosting.add(f.id)) return;
    try {
      if (hostRoom() <= 0 || !await hostsNow()) return;
      _hostedAt[f.key] = (DateTime.now().millisecondsSinceEpoch, f.version);
      final hosted = {
        for (final x in XprsCollectionFollows.instance.follows)
          if (!x.private && !x.alone && !x.looked && !x.keepFiles) x.id
      };
      var others = 0, mine = 0;
      for (final d in downloads.all) {
        if (!d.hosted) continue;
        d.x6 == f.id ? mine += d.size : others += d.size;
      }
      final room = torrentHostRoom(
              total: hostRoom(), torrents: hosted.length, used: others) - mine;
      if (room <= 0) return;
      final path = f.keepPath;
      if (path == null) return;
      final all = <CollectionEntry>[];
      for (var after = ''; all.length < hostLook;) {
        final page = await CollectionBookPool.instance.use(path, (b) => b.filesUnder('', after: after));
        if (page.isEmpty) break;
        after = page.last.path;
        all.addAll(page);
      }
      final asked = await Future.wait([
        for (final h in {f.holder, ...f.alt}.where((h) => h.isNotEmpty).take(8))
          askHeld(h, f.id).catchError((_) => null)
      ]);
      final pick = torrentHostPick(
          [for (final e in all) (sha: e.shaHex, size: e.size)],
          holders: asked.nonNulls.toList(),
          room: room,
          seed: XprsCollectionFollows.instance.self.call(),
          have: {
            for (final d in downloads.of(f.id)) d.shaHex.toLowerCase(),
            for (final e in all) if (_byRef(e.shaHex) != null) e.shaHex.toLowerCase(),
          });
      for (final i in pick.take(downloadMax)) {
        await _download(f.id, all[i], hosted: true);
      }
      final had = {
        for (final e in all)
          if (downloads.byHash(e.shaHex)?.x6 != f.id && _hasAnyway(e.shaHex, f.id)) e.shaHex
      };
      if (had.isNotEmpty) {
        _hereAnyway[f.id] = had;
        _foundAnyway();
        _onHolding(f.id);
      }
      if (pick.isNotEmpty) {
        LogService.instance.add('collections: ${f.id}: ${pick.length} of ${all.length} files '
            'taken to host (12.9.2)');
      }
    } catch (e) {
      LogService.instance.add('collections: ${f.id}: not hosted: $e');
    } finally {
      _hosting.remove(f.id);
    }
  }

  // ── Keeping somebody else's torrent whole (XPRS.md 11.2, XprsKeepFor) ──

  static CollectionFollow? _keptOf(String keyHex) => XprsCollectionFollows.instance.follows
      .where((f) => f.keptFor.isNotEmpty && f.admin == keyHex).firstOrNull;

  int _weightOf(CollectionFollow f) => _seen[File(f.keepPath ?? '').absolute.path]?.bytes ?? 0;

  void _startKeepFor() {
    final k = XprsKeepFor.instance;
    k
      ..import(PreferencesService.instanceSync?.xprsKeepFor ?? '')
      ..save = ((l) => PreferencesService.instanceSync?.xprsKeepFor = l)
      ..wantKey = ((c) {
        if (RnsService.instance.pubkeyForCallsign(c) != null) return;
        unawaited(XprsPublisher.instance.askIdentity(c));
        XprsFetch.instance.requestKey(c, reason: 'their torrents are kept here');
      })
      ..kept = (() => {
            for (final f in XprsCollectionFollows.instance.follows)
              if (f.keptFor.isNotEmpty && f.admin != null) f.admin!: f.keptFor
          })
      ..used = ((call, not) => [
            for (final f in XprsCollectionFollows.instance.follows)
              if (f.keptFor == call && f.admin != not) _weightOf(f)
          ].fold(0, (n, x) => n + x))
      ..keep = (call, key, room) async {
        final follows = XprsCollectionFollows.instance;
        final had = follows.follows.where((f) => f.admin == key).firstOrNull;
        final f = had ?? await follows.follow(torrentX6Of(key), '', key: key);
        // Followed by the person here already: whole now, and still theirs.
        f
          ..keepFiles = true
          ..alone = false
          ..keepPath ??= follows.catalogPath?.call(f.id)
          ..keptFor = had == null || had.keptFor.isNotEmpty ? call : ''
          ..check = f.check;
        _keepRoom[key] = room;
        await follows.save();
        unawaited(follows.askNow(f.key));
        _onCatalog(f);
        _listChanged();
      }
      ..drop = (call, key) async {
        final f = _keptOf(key);
        if (f != null && f.keptFor == call) await unfollow(f.key);
      };
  }

  /// What was left for each when it was asked for: its list says what it really
  /// weighs, whatever the ask said.
  final Map<String, int> _keepRoom = {};

  /// Is torrent [f], kept for somebody, larger than its owner may have here?
  bool _tooLarge(CollectionFollow f) {
    final call = f.keptFor, key = f.admin ?? '';
    if (call.isEmpty) return false;
    final room = _keepRoom[key] ??
        XprsKeepFor.instance.roomOf(call) - (XprsKeepFor.instance.used?.call(call, key) ?? 0);
    return _weightOf(f) > room;
  }

  /// The last file of a torrent kept for somebody arrived?
  void _keptWhole(String x6) {
    for (final f in XprsCollectionFollows.instance.follows) {
      if (f.id != x6 || f.keptFor.isEmpty || f.admin == null) continue;
      final n = _seen[File(f.keepPath ?? '').absolute.path]?.files ?? 0;
      if (n > 0 && _filesHere(x6).length >= n) {
        XprsHistoryServer.instance.keptWhole(f.admin!, XprsArchive.instance.archiverName);
      }
    }
  }

  /// Files of one torrent looked at when this device picks what to host.
  static const int hostLook = 50000;

  /// Every followed torrent once more: the network, the room or the switch of
  /// its owner changed.
  void hostAll() {
    for (final f in XprsCollectionFollows.instance.follows) {
      if (f.keepPath != null) unawaited(_hostNow(f));
    }
  }

  /// When each was looked at for files to host, and at which version. The way
  /// out came back: the ones not looked at for a while are, not all of them
  /// each time.
  final Map<String, (int at, int version)> _hostedAt = {};
  void _hostDue() {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final f in XprsCollectionFollows.instance.follows) {
      final was = _hostedAt[f.key];
      if (f.looked || f.keepPath == null || (was != null && was.$2 == f.version && now - was.$1 < 6 * 3600000)) continue;
      if (f.keepFiles) {
        // Kept whole: what is missing, and what is here with another torrent
        // (known only while the app runs).
        _hostedAt[f.key] = (now, f.version);
        _onCatalog(f);
        continue;
      }
      unawaited(_hostNow(f));
    }
  }

  // ── Whole copies elsewhere, as the person who shares sees them ──

  /// What each device asked to keep a torrent of ours answered: its code.
  final Map<String, Map<String, int>> _keptBy = {};
  final Map<String, (String x6, String device)> _keepAsks = {};

  /// Asks [device] to keep torrent [id] whole, or to give it up (XPRS.md 11.2):
  /// signed by the person here, whom its owner has to have allowed.
  void askKeep(String req, String id, String device, {bool on = true}) => unawaited(() async {
        try {
          final x6 = id.trim().toUpperCase(), to = _call(device);
          final path = pathOf(x6);
          final me = (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
          final key = xprsProfileScalar();
          if (path == null || !_own.contains(path)) throw StateError('Permission denied: only the owner can do this');
          if (isPrivate(path)) throw StateError('Private torrents cannot be stored on other devices');
          if (me.isEmpty || key == null || !to.startsWith('X3')) throw StateError('Enter the callsign of a device (X3)');
          final (npub, bytes) = await CollectionBookPool.instance
              .use(path, (b) async => (await b.admin(), await b.bytes() ?? 0));
          if (npub == null) throw StateError('This torrent has no key yet');
          final wire = xprsSign(
              XprsKeepFor.ask(
                  from: me,
                  device: to,
                  keyRef: xprsFileRefOf(NostrCrypto.decodeNpub(npub).toLowerCase(), 'zx'),
                  bytes: on ? (bytes < 1 ? 1 : bytes) : 0,
                  ts: xprsNowTs()),
              key);
          _keepAsks[xprsIdentifier(wire)] = (x6, to);
          (_keptBy[x6] ??= {})[to] = 0;
          XprsCommandCourier.instance.send(wire.encode());
          _answer(req, {'ok': true});
          _listChanged();
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// A device answered (its `t:result`).
  void _keepAnswered(XprsPacket p) {
    final a = _keepAsks[p['r'] ?? ''];
    final code = int.tryParse(p['code'] ?? '');
    if (a == null || code == null || _call(p['f'] ?? '') != a.$2) return;
    (_keptBy[a.$1] ??= {})[a.$2] = code;
    publish(changedTopic, jsonEncode({'copies': a.$1}));
  }

  /// The copies of torrent [id] this device knows of: each holder, whether it
  /// has all of it, else how many files of how many. Asked now.
  void copies(String req, String id) => unawaited(() async {
        try {
          final x6 = id.trim().toUpperCase();
          final path = pathOf(x6) ??
              XprsCollectionFollows.instance.follows.where((f) => f.id == x6).firstOrNull?.keepPath;
          final of = path == null ? 0 : _seen[File(path).absolute.path]?.files ?? 0;
          // An archive names the holders and holds nothing (12.9.2): none of the
          // torrent's own is asked, one more that is out of reach is no copy.
          final archives = {
            for (final a in XprsArchive.instance.holdersFor(x6)) _call(a),
          };
          final calls = <String>{
            ...?_keptBy[x6]?.keys,
            for (final c in _knownHolders(x6)) if (!archives.contains(c)) c,
          };
          if (path != null) {
            final ref = await CollectionBookPool.instance.use(path, (b) => b.id());
            if (ref != null) {
              await TorrentTracker.instance
                  .holders(ref, (call, _) => calls.add(_call(call)))
                  .timeout(const Duration(seconds: 8), onTimeout: () {})
                  .catchError((_) {});
            }
          }
          calls.removeWhere((c) => c.isEmpty || c == XprsArchive.instance.archiverName);
          final here = held(x6);
          final rows = await Future.wait([
            for (final c in calls.take(24))
              askHeld(c, x6)
                  .timeout(const Duration(seconds: 20), onTimeout: () => null)
                  .catchError((_) => null)
                  .then((h) => {
                    'call': c,
                    if (h == null) 'away': true,
                    if (h != null) 'whole': h.whole,
                    if (h != null && !h.whole) 'files': h.prefixes.length,
                    if (_keptBy[x6]?[c] != null) 'answer': _keptBy[x6]![c],
                  })
          ]);
          rows.removeWhere((r) =>
              r['away'] == true &&
              r['answer'] == null &&
              (archives.contains(r['call']) ||
                  XprsDirectoryConsumer.instance.archiveClaimMs('${r['call']}') != null));
          _answer(req, {
            'of': of,
            'here': {'whole': here?['whole'] == true, 'files': (here?['have'] as List?)?.length ?? 0},
            'rows': rows,
          });
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// What was taken for others of torrent [x6] is given back: it is not
  /// followed any more, or privately now.
  Future<void> _unhost(String x6) async {
    for (final d in downloads.of(x6).where((d) => d.hosted).toList()) {
      await downloads.remove(d.shaHex, deleteFile: true);
    }
  }

  /// Follow torrent [key] privately, or like everything else (XPRS.md 16.2).
  Future<void> setAlone(String key, bool alone) async {
    final follows = XprsCollectionFollows.instance;
    final f = follows.follows.where((x) => x.key == key).firstOrNull;
    if (f == null || f.alone == alone) return;
    await follows.setAlone(key, alone);
    if (alone) {
      await _unhost(f.id);
      final p = f.keepPath == null ? null : File(f.keepPath!).absolute.path;
      for (final c in [...XprsServedCollection.served]) {
        if (c.path == p) await c.stop();
      }
    } else {
      unawaited(_hostNow(f));
    }
    _listChanged();
  }

  /// What the catalog lists since the version its news was read up to.
  Future<void> _newsOf(CollectionFollow f, String path) async {
    final (now, fresh) = await CollectionBookPool.instance.use(path, (b) async {
      final out = <CollectionEntry>[];
      if (b.generation > f.version) {
        for (var after = ''; out.length < XprsCollectionFollows.newsMax;) {
          final page = await b.filesUnder(f.prefix, after: after);
          if (page.isEmpty) break;
          after = page.last.path;
          out.addAll(page.where((e) => e.sinceGeneration > f.version));
        }
      }
      return (b.generation, out);
    });
    if (now <= f.version) return;
    final have = {for (final n in f.news) n.path};
    for (final e in fresh.take(XprsCollectionFollows.newsMax)) {
      if (!have.add(e.path)) continue;
      f.news.add(CollectionNews(
          ref: xprsFileRefOf(e.shaHex, e.ext), size: e.size, path: e.path, ts: xprsNowTs()));
    }
    f.version = now;
    await XprsCollectionFollows.instance.save();
  }

  /// This device gives torrent [x6] to others from now on (a program that
  /// said nothing of it before, [XprsServedCollection.stays]).
  void sayHolding(String x6) => _onHolding(x6);

  /// This device has bytes of torrent [x6]: it serves its list too and says
  /// so to the archives, as every holder does.
  void _onHolding(String x6) => unawaited(() async {
        final path = pathOf(x6);
        if (path == null || _isAlone(x6)) return;
        final served = XprsServedCollection.ofX6(x6);
        if (served == null) {
          await XprsServedCollection.startAll([path]);
        } else {
          await XprsServedCollection.sayHolding(served);
        }
      }()
          .catchError((Object e) {
        LogService.instance.add('collections: $x6 not said as held: $e');
      }));

  void _onDownload(TorrentDownload d) {
    if (d.state == TorrentState.done) {
      _keptWhole(d.x6);
      _arrived(d);
      if (_inZx.contains(d.x6)) unawaited(_pack(d.x6));
    }
    publish(changedTopic, jsonEncode({
        'download': d.shaHex,
        'id': d.x6,
        'path': d.path,
        'state': d.state.name,
        'have': d.have,
        'size': d.size,
      }));
  }

  /// A file of a kept collection that its holder lists by reference (where
  /// it lies on their device, plan-collections §2c): fetched from the
  /// holder ([fetchFile], which reads it by ranges when the holder serves
  /// no whole file), checked, and put where [open] hands files on. Opening
  /// it used to look for the holder's path on this device and fail.
  Future<String> _fetchToOpen(String id, String filePath, CollectionEntry e) async {
    String? holder;
    var private = false;
    for (final f in XprsCollectionFollows.instance.follows) {
      if (f.id == id && f.holder.isNotEmpty) {
        holder = f.holder;
        private = f.private;
      }
    }
    if (holder == null) throw StateError('no source available for $filePath');
    await _pruneOpened();
    final d = await Directory('$dir/.opened/${e.shaHex.substring(0, 16)}')
        .create(recursive: true);
    final to = '${d.path}/${torrentSafeName(filePath.split('/').last)}';
    if (await File(to).exists() && await File(to).length() == e.size) return to;
    if (private) {
      await _fetchThroughDoor(holder, xprsFileRefOf(e.shaHex, e.ext), e, to);
      return to;
    }
    final bytes = await fetchFile(xprsFileRefOf(e.shaHex, e.ext), holder, e.size);
    if (bytes == null) throw StateError('$filePath could not be fetched from $holder');
    CollectionStats.instance.receivedBytes(bytes.length);
    final sum = bytes.length > 1 << 20
        ? await offThread(_sha256Hex, bytes)
        : _sha256Hex(bytes);
    if (sum != e.shaHex) {
      throw StateError('$filePath from $holder failed verification');
    }
    await File('$to.part').writeAsBytes(bytes, flush: true);
    await File('$to.part').rename(to);
    return to;
  }

  /// Reads a private collection's file at [holder]'s door, a range at a
  /// time into `<to>.part` (never whole in memory), checks its hash and
  /// puts it at [to].
  Future<void> _fetchThroughDoor(String holder, String ref, CollectionEntry e, String to) async {
    LogService.instance.add('collections: ${e.shaHex.substring(0, 8)} asked at the door of $holder');
    final part = File('$to.part');
    // Resumed where a break left it (performance.md 8.6): what is already
    // here is hashed again, the rest is read on.
    var at = await part.exists() ? await part.length() : 0;
    if (at > e.size) {
      await part.delete();
      at = 0;
    }
    final sum = _DigestSink();
    final hash = sha256.startChunkedConversion(sum);
    if (at > 0) {
      await for (final chunk in part.openRead()) {
        hash.add(chunk);
      }
    }
    final sink = part.openWrite(mode: FileMode.append);
    try {
      var tries = 0;
      while (at < e.size) {
        final n = min(CollectionDoor.rangeMax, e.size - at);
        final r = await doorRange(holder, ref, at, n);
        final b = r?.bytes;
        if (b != null) CollectionStats.instance.receivedBytes(b.length);
        if (r != null && b == null) {
          // The door said no: not shared with this person (any more).
          throw StateError('access to ${e.path} was revoked by $holder');
        }
        if (b == null || b.isEmpty) {
          // A range that got no answer is asked again on a fresh link; three
          // in a row and the open stops (the next one resumes from here).
          if (++tries >= doorTries) throw StateError('${e.path} could not be fetched from $holder');
          continue;
        }
        tries = 0;
        sink.add(b);
        hash.add(b);
        at += b.length;
      }
    } finally {
      await sink.close();
      hash.close();
    }
    if (sum.value?.toString() != e.shaHex) {
      await part.delete();
      throw StateError('${e.path} from $holder failed verification');
    }
    await part.rename(to);
  }

  /// How many times in a row a range is asked at the door before an open
  /// gives up.
  static const int doorTries = 3;

  /// A range of [ref] at [holder]'s door (a test replaces it).
  Future<CollectionDoorAnswer?> Function(String holder, String ref, int offset, int length) doorRange =
      CollectionDoor.read;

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
    if (TorrentLog.isChange(p)) return; // TorrentChanges takes it
    if (!TorrentLog.instance.takesFiles(x6) || TorrentLog.instance.stopped(x6, from)) return;
    final path = pathOf(x6);
    if (!((path != null && _own.contains(path)) || _moderating.containsKey(x6))) return;
    final list = _submissions.putIfAbsent(x6, () => []);
    final id = xprsIdentifier(p);
    // Decided before, and told again by an archive.
    if (list.any((s) => s['sub'] == id) || TorrentLog.instance.decided(x6, id)) return;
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
    if (from == x6) _heardOfSent(x6, p);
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
      // Decided, by the owner or another moderator: nobody's work any more.
      final about = p['r'];
      if (about != null && (p['add'] == 'file' || p['hide'] == 'message')) _decided(x6, about);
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
      // Said again by the collection itself: the other moderators check its
      // acts alone, and would go on showing what one of them decided.
      unawaited(refuse(x6, sub));
    }
  }

  /// Submission [sub] of [x6] is decided: it leaves this list.
  void _decided(String x6, String sub) {
    final list = _submissions[x6];
    if (list == null || !list.any((x) => x['sub'] == sub)) return;
    list.removeWhere((x) => x['sub'] == sub);
    unawaited(_saveSubmissions());
    _listChanged();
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
    await CollectionState.at(dir).open();
    CollectionState.at(dir).put('moderators', {
      'of': _moderators,
      'moderating': _moderating.keys.toList(),
      'offers': _offers,
      'asked': _asked,
    });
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
      await send(XprsPacket.of({
        't': 'moderate', 'f': me, 'd': c, 'ts': xprsNowTs(), 'r': grant, 'accept': 'mod',
      }).encode());
      _moderating[c] = 1;
    }
    await _saveModerators();
    _listChanged();
    return true;
  }

  /// Makes [who] a moderator of own collection [x6] (§2b.2): their key, as
  /// this device knows it from their signed packets, is what their acts are
  /// checked against; the grant is signed as the collection and sent.
  /// [role]: `mod`, or `member`, a contributor: adds files, and changes what they
  /// added. Those a moderator may name too.
  Future<String?> appoint(String x6, String who, {String role = 'mod'}) async {
    final c = x6.toUpperCase(), w = who.trim().toUpperCase().split('-').first;
    if (keyOf(c).isEmpty) {
      return role == 'member' ? _nameContributor(c, w) : 'permission denied: only the owner can add moderators';
    }
    // A private one says it at its doors alone (torrent_private_io.dart).
    final secret = _ownPathOf(c);
    if (secret != null && _priv(secret) && _scopeOf(secret, w) != '') {
      return '$w requires full access to this private torrent first';
    }
    final k = await _keyOfPerson(w);
    if (k == null) return 'the public key of $w was not found';
    if (role == 'member') {
      await _actAsCollection(c, {'grant': w, 'k': XprsTorrentTeam._npub(k)});
      _listChanged();
      return null;
    }
    _moderators.putIfAbsent(c, () => {})[w] = k.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final grant = await _actAsCollection(c, {'grant': w, 'role': 'mod', 'k': XprsTorrentTeam._npub(k)});
    if (grant != null) _offers.putIfAbsent(c, () => {})[w] = grant;
    await _saveModerators();
    _listChanged();
    return null;
  }

  /// Ends [who]'s moderation of own collection [x6].
  Future<bool> dismiss(String x6, String who) async {
    final c = x6.toUpperCase(), w = who.trim().toUpperCase().split('-').first;
    if (keyOf(c).isEmpty) return _actAsMe(c, {'revoke': w});
    if (_moderators[c]?.remove(w) == null &&
        await TorrentChanges.instance.roleOf(c, w) == TorrentRole.none) {
      return false;
    }
    _offers[c]?.remove(w);
    await _saveModerators();
    await _actAsCollection(c, {'revoke': w});
    _listChanged();
    return true;
  }

  /// Answers [req] with an error, or `{"ok":true}` when [error] is null.
  void note(String req, String? error) =>
      _answer(req, error == null ? {'ok': true} : {'error': error});

  /// The key of [who], asked for at the archives when it is not known here.
  Future<Uint8List?> _keyOfPerson(String who) async {
    final k = keyFor(who) ?? CollectionDoor.provenKey(who);
    if (k != null) return k;
    await learnKeyOf(who).timeout(const Duration(seconds: 20), onTimeout: () {}).catchError((Object _) {});
    return keyFor(who);
  }

  /// Asks at a door (a test replaces it).
  Future<Map?> Function(String holder, Map<String, String?> fields, List<Object?> give) atDoorOf =
      (holder, fields, give) => CollectionDoor.ask(holder, fields, give: give);

  /// Fetches the key of a callsign (a test replaces it).
  Future<void> Function(String call) learnKeyOf = (c) async {
    if (!RnsService.instance.isUp) return;
    await XprsFetch.instance.requestKeys(c, reason: 'somebody named for a torrent');
  };

  /// A callsign's key as this device knows it (a test replaces it).
  Uint8List? Function(String call) keyFor = (c) => XprsArchive.instance.keyResolver?.call(c);

  /// Sends an act signed as collection [c]; its id, or null.
  /// [to]: whoever it is about, told too.
  Future<String?> _actAsCollection(String c, Map<String, String?> act, {String to = ''}) async {
    final d = XprsGroupKeys.instance.scalarFor(c);
    if (d == null) return null;
    final p = XprsPacket.of({'t': 'moderate', 'f': c, 'd': c, 'ts': xprsNowTs(), ...act});
    final signed = xprsSign(p, d);
    if (_isSecret(c)) {
      TorrentLog.instance.keep(signed, atDoor: true);
      unawaited(_giveAtDoors(c, [signed.encode()]));
      return xprsIdentifier(signed);
    }
    // Here too: what is decided is not asked about again, and a role is known.
    TorrentLog.instance.keep(signed);
    await send(signed.encode());
    // And to each archive of the torrent: whoever asks one of them hears it.
    for (final a in {...archivesOf(c), if (to.isNotEmpty) to}) {
      unawaited(handTo(a, signed.encode()).catchError((Object _) => false));
    }
    return xprsIdentifier(signed);
  }

  Future<void> _saveSubmissions() =>
      _saving = _saving.then((_) => _writeSubmissions()).catchError((Object e) {
        LogService.instance.add('collections: submissions not saved: $e');
      });

  Future<void> _writeSubmissions() async {
    await CollectionState.at(dir).open();
    CollectionState.at(dir).put('submissions', _submissions);
  }

  /// What waits for a moderator in own collection [x6].
  /// One that was accepted and is on its way here has `taking` and how much of
  /// it came (`percent`).
  List<Map<String, Object?>> submissions(String x6) => [
        for (final s in _submissions[x6.toUpperCase()] ?? const <Map<String, Object?>>[])
          s['taken'] == null
              ? s
              : {
                  ...s,
                  'taking': true,
                  if (downloads.byHash('${s['sha']}') case final d?) ...{
                    'percent': d.size == 0 ? 100 : d.have * 100 ~/ d.size,
                    if (d.error != null) 'error': d.error,
                  },
                }
      ];

  // ── What this person sent to torrents of others ──

  /// Newest last: `{sub, x6, torrent, name, at, sha, ref, size, disk, mtime,
  /// ms, state}`; `state` is waiting, accepted or refused.
  final List<Map<String, Object?>> _sent = [];
  static const int sentMax = 500;

  /// A file sent and not refused is given from where it lies on this device.
  ({String zx, String path, String disk, int size, int mtime})? _sentAs(String shaHex) {
    for (final s in _sent) {
      if (s['sha'] != shaHex.toLowerCase() || s['state'] == 'refused') continue;
      return (
        zx: '${s['x6']}', path: '${s['name']}', disk: '${s['disk']}',
        size: s['size'] as int, mtime: s['mtime'] as int,
      );
    }
    return null;
  }

  /// What was sent to torrent [x6] ('' to all), the newest first.
  List<Map<String, Object?>> sent([String x6 = '']) {
    for (final c in {for (final s in _sent) if (x6.isEmpty || s['x6'] == x6.toUpperCase()) '${s['x6']}'}) {
      unawaited(_lookForCopies(c).catchError((Object e) {
        LogService.instance.add('collections: copies of what was sent to $c not looked for: $e');
      }));
    }
    return [
        for (final s in _sent.reversed)
          if (x6.isEmpty || s['x6'] == x6.toUpperCase()) s
      ];
  }

  /// How many of them wait for an answer and have to be given from here: for a
  /// month, then nobody is expected to come for them.
  int get sentWaiting {
    final cut = DateTime.now().millisecondsSinceEpoch - const Duration(days: 30).inMilliseconds;
    return _sent.where((s) => s['state'] == 'waiting' && (s['ms'] as int) > cut).length;
  }

  void _saveSent() => CollectionState.at(dir).put('sent', _sent);

  /// Torrent [x6] says what became of something: of what this person sent?
  void _heardOfSent(String x6, XprsPacket p) {
    final about = p['r'];
    final state = p['add'] == 'file' ? 'accepted' : p['hide'] == 'message' ? 'refused' : null;
    if (about == null || state == null) return;
    final s = _sent.where((s) => s['sub'] == about && s['x6'] == x6).firstOrNull;
    if (s == null || s['state'] == state) return;
    final admin = XprsCollectionFollows.instance.follows
        .where((f) => f.id == x6 && f.admin != null)
        .firstOrNull
        ?.admin;
    final key = admin != null ? _hexBytes(admin) : keyFor(x6);
    if (key == null || xprsVerify(p, key) != XprsSigState.verified) return;
    s['state'] = state;
    _saveSent();
    _listChanged();
    publish(changedTopic, jsonEncode({'sent': about, 'id': x6, 'name': s['name'], 'state': state}));
  }

  /// Accepts submission [sub] of own collection [x6]. The file is fetched like
  /// any file of a torrent (in pieces, to the disk, going on after a break and
  /// a restart) and then listed by reference where it lies. It used to be read
  /// whole into memory and packed into the archive of the list, which every
  /// follower downloads in full (2027-01-01).
  /// Answers `{"path"}` at once, with `taking` while it is on its way; the
  /// submission leaves the list when its file is in the torrent.
  void accept(String req, String x6, String sub) => unawaited(() async {
        try {
          final c = x6.toUpperCase();
          final s = (_submissions[c] ?? const []).where((x) => x['sub'] == sub).firstOrNull;
          if (s == null) throw StateError('no such submission');
          if (keyOf(c).isEmpty && _moderating.containsKey(c)) {
            // A moderator decides; the device with the collection's key adds
            // it (§2b.2): the act is signed by this profile.
            final me = self();
            if (me.isEmpty) throw StateError('no such submission');
            await send(XprsPacket.of({
              't': 'moderate', 'f': me, 'd': c, 'ts': xprsNowTs(), 'r': sub, 'add': 'file',
            }).encode());
            _decided(c, sub);
            _answer(req, {'sent': true, 'path': '${s['name']}'});
            return;
          }
          final path = _ownPath(c);
          if (keyOf(c).isEmpty) throw StateError('the key of $c is not on this device');
          if (s['taken'] != null) {
            unawaited(_take(c, s)); // asked for again: it is looked for again
            _answer(req, {'taking': true, 'path': s['at']});
            return;
          }
          final m = '${s['m']}';
          final first = m.split(' ').first;
          final folder = first.endsWith('/') ? first : '';
          var at = '$folder${'${s['name']}'.replaceAll('_', ' ')}';
          // Only a name a torrent accepts (collection_names.dart), checked
          // before anything is fetched.
          final refused = torrentPathRefusal(at);
          if (refused != null) throw StateError('unsupported name: $refused');
          final ref = '${s['ref']}';
          final digest = MediaRef.parse(ref.startsWith('file:') ? ref : 'file:$ref')?.sha256;
          final sha = digest == null ? null : MediaRef.b64uToHex(digest);
          if (sha == null) throw StateError('${s['from']} did not say which file it is');
          final here = await CollectionBookPool.instance.use(path, (b) => b.pathOfSha(_hexBytes(sha)));
          if (here != null) {
            await _tookIn(c, sub);
            _answer(req, {'already': true, 'path': here});
            return;
          }
          at = await _freeIn(c, path, at);
          s
            ..['sha'] = sha
            ..['at'] = at
            ..['taken'] = DateTime.now().millisecondsSinceEpoch;
          await _saveSubmissions();
          await _take(c, s);
          _listChanged();
          _answer(req, {'taking': true, 'path': at});
        } catch (e) {
          _fail(req, e);
        }
      }());

  /// Hands a wire to one station (a test replaces it).
  Future<bool> Function(String call, String wire) handTo =
      (c, w) => XprsPublisher.instance.handToOrHold(c, w);

  // ── What was sent while this device was away ──

  /// When the archives of each own torrent were asked last (ms, this run).
  final Map<String, int> _askedLogMs = {};
  static const Duration askLogEvery = Duration(hours: 6);
  static const Duration askLogSoon = Duration(minutes: 15);

  /// The devices torrent [x6] names, this one left out (a test replaces it).
  List<String> Function(String x6) archivesOf = (x6) => [
        for (final c in XprsArchive.instance.holdersFor(x6))
          if (!DeviceIdentity.instance.isDevice(c) && c != XprsArchive.instance.archiverName) c
      ];

  /// Asks the archives of the own torrents what was sent to them (TorrentLog):
  /// each keeps its own, a sender gives a copy to one of them. At a start, with
  /// the app in front, when somebody can be reached again, and every few hours.
  /// Only torrents people may send to: private ones have nobody at an archive.
  void askArchives({bool soon = false}) {
    _meetAll(soon: soon);
    final t = DateTime.now().millisecondsSinceEpoch;
    final dev = DeviceIdentity.instance.callsign;
    final asks = <String, String>{
      for (final path in _own)
        if (_seen[File(path).absolute.path]?.id case final x6?)
          if (x6.isNotEmpty && !_priv(File(path).absolute.path) && keyOf(x6).isNotEmpty)
            x6: dev.isNotEmpty ? dev : self(),
      // What became of what this person sent.
      for (final s in _sent)
        if (s['state'] == 'waiting' && sentWaiting > 0) '${s['x6']}': self(),
      // What others changed in the torrents of others, before their list has it.
      for (final f in XprsCollectionFollows.instance.follows)
        if (!f.private && !f.looked && f.prefix.isEmpty) f.id: self(),
    };
    for (final MapEntry(key: x6, value: me) in asks.entries) {
      if (me.isEmpty) continue;
      final last = _askedLogMs[x6];
      if (last != null && t - last < (soon ? askLogSoon : askLogEvery).inMilliseconds) continue;
      final at = archivesOf(x6);
      if (at.isEmpty) continue;
      _askedLogMs[x6] = t;
      for (final a in at) {
        if (keyOf(x6).isNotEmpty) unawaited(_tellStanding(x6, a));
        unawaited(send(XprsPacket.of({
          't': 'command', 'f': me, 'd': a, 'ts': xprsNowTs(), 'cmd': 'history', 'only': x6,
          if (last != null) 'since': xprsNowTs(last),
        }).encode()).catchError((Object e) {
          LogService.instance.add('collections: $a not asked about $x6: $e');
        }));
      }
    }
  }

  // ── What was accepted, until it is in the torrent ──

  /// A name for [at] no other file of [c] has: a file somebody sends never
  /// takes the place of one that is there.
  Future<String> _freeIn(String c, String zx, String at) async {
    final others = {
      for (final s in _submissions[c] ?? const <Map<String, Object?>>[])
        if (s['taken'] != null) '${s['at']}'.toLowerCase(),
    };
    final slash = at.lastIndexOf('/'), dot = at.lastIndexOf('.');
    final cut = dot > slash + 1 ? dot : at.length;
    var free = at;
    for (var n = 2; n < 1000; n++) {
      final want = free;
      final there = others.contains(want.toLowerCase()) ||
          await File('${_receivedIn(c)}/$want').exists() ||
          await CollectionBookPool.instance.use(zx, (b) => b.has(want));
      if (!there) return free;
      free = '${at.substring(0, cut)} ($n)${at.substring(cut)}';
    }
    throw StateError('$at is already in the torrent');
  }

  /// Where the accepted files of own collection [c] lie, and where they arrive
  /// first. Never a folder of the owner's own; what arrives is in a hidden
  /// one, which no look at a folder lists half done.
  String _receivedIn(String c) => '${downloads.root?.call() ?? '$dir/files'}/${torrentSafeName('${_nameOf(c)} (received)')}';
  String get _arriving => '${downloads.root?.call() ?? '$dir/files'}/.arriving';

  /// Fetches accepted submission [s] of [c], or goes on with it.
  Future<void> _take(String c, Map<String, Object?> s) async {
    final sha = '${s['sha']}';
    final d = downloads.byHash(sha);
    if (d != null && d.state == TorrentState.done) return _arrived(d);
    // A folder the person chose is never made here (its disk may be away):
    // the hidden one only inside it.
    final root = Directory(_arriving).parent;
    if (!downloads.rootChosen || downloads.rootSuggested() || await root.exists()) await Directory(_arriving).create(recursive: true);
    downloads.place(c, _arriving);
    final ext = '${s['at']}'.split('/').last;
    downloads.add(
        x6: c,
        name: c,
        path: '${s['at']}',
        shaHex: sha,
        size: s['size'] as int? ?? 0,
        ext: ext.contains('.') ? ext.split('.').last.toLowerCase() : '',
        now: true);
  }

  /// Accepted files on their way, by their hash: `(collection, submission)`.
  Iterable<(String, Map<String, Object?>)> _takenOf(String shaHex) sync* {
    for (final e in _submissions.entries) {
      for (final s in e.value) {
        if (s['taken'] != null && s['sha'] == shaHex) yield (e.key, s);
      }
    }
  }

  /// The file of [d] is here: put where the received files of its collection
  /// lie, and listed. One another torrent downloaded too is copied, it is that
  /// one's.
  void _arrived(TorrentDownload d) {
    // Said several times of one file; put there once.
    if (!_putting.add(d.shaHex)) return;
    unawaited(_putInPlace(d)
        .catchError((Object e) => LogService.instance
            .add('collections: an accepted file was not put in its place: $e'))
        .whenComplete(() => _putting.remove(d.shaHex)));
  }

  final Set<String> _putting = {};
  Future<void> _putInPlace(TorrentDownload d) async {
    for (final (c, s) in _takenOf(d.shaHex).toList()) {
      if (s['here'] != null) continue;
      final to = '${_receivedIn(c)}/${s['at']}';
      await File(to).parent.create(recursive: true);
      if (!await File(to).exists() || await File(to).length() != d.size) {
        final mine = d.file.startsWith('$_arriving/') && d.also.isEmpty;
        if (!mine) {
          await File(d.file).copy('$to.part');
          await File('$to.part').rename(to);
        } else {
          await File(d.file).rename(to);
        }
      }
      s['here'] = to;
      await _saveSubmissions();
      if (d.x6 == c) await downloads.remove(d.shaHex);
      _listTaken(c);
    }
  }

  /// Lists the accepted files of [c] that are here, in one version. While
  /// other work on it runs they wait for its end ([_end]).
  void _listTaken(String c) {
    final p = _ownPathOf(c);
    if (p == null) return;
    final zx = File(p).absolute.path;
    if (_jobs.containsKey(zx) || keyOf(c).isEmpty) return;
    final out = [
      for (final s in _submissions[c] ?? const <Map<String, Object?>>[])
        if (s['here'] case final String f) [f, _folderOf('${s['at']}')],
    ];
    if (out.isEmpty) return;
    // One source for all of them: a look at the torrent's folders sees them
    // again, and takes out what its owner deletes there.
    (_roots[zx] ??= {})[_receivedIn(c)] = '';
    _start(zx, {'from': out.first[0], 'at': out.first[1], 'sources': jsonEncode(out), 'kind': 'add'});
  }

  static String _folderOf(String at) => at.contains('/') ? at.substring(0, at.lastIndexOf('/')) : '';

  /// Work on [zx] ended: the accepted files that are listed now are decided,
  /// and said to be ([_tookIn]). [again]: those that came meanwhile are listed.
  Future<void> _takenListed(String zx, {required bool again}) async {
    final c = _seen[zx]?.id ?? '';
    final wait = [
      for (final s in _submissions[c] ?? const <Map<String, Object?>>[])
        if (s['here'] != null) s,
    ];
    if (wait.isEmpty) return;
    for (final s in wait) {
      final at = await CollectionBookPool.instance
          .use(zx, (b) => b.pathOfSha(_hexBytes('${s['sha']}')));
      if (at != null) await _tookIn(c, '${s['sub']}');
    }
    if (again) _listTaken(c);
  }

  /// Submission [sub] is in the torrent: said by the collection, so every
  /// moderator's list drops it.
  Future<void> _tookIn(String c, String sub) async {
    final by = _senderOf(c, sub);
    _decided(c, sub);
    await _actAsCollection(c, {'r': sub, 'add': 'file'}, to: by);
  }

  String _senderOf(String c, String sub) =>
      '${(_submissions[c] ?? const []).where((x) => x['sub'] == sub).firstOrNull?['from'] ?? ''}';

  /// After a start: what was accepted and is not listed yet goes on.
  Future<void> _takeUp() async {
    for (final e in _submissions.entries.toList()) {
      if (keyOf(e.key).isEmpty) continue;
      for (final s in e.value.toList()) {
        if (s['taken'] == null) continue;
        final here = s['here'];
        if (here is String && await File(here).exists()) {
          _listTaken(e.key);
        } else {
          s.remove('here');
          unawaited(_take(e.key, s));
        }
      }
    }
  }

  /// Refuses submission [sub]: `hide:message` signed as the collection
  /// (§10.3), so every moderator's queue drops it.
  Future<bool> refuse(String x6, String sub) async {
    final c = x6.toUpperCase();
    final list = _submissions[c];
    final was = list?.where((x) => x['sub'] == sub).firstOrNull;
    if (list == null || was == null) return false;
    // Accepted before and on its way: not any more.
    if (was['taken'] != null && downloads.byHash('${was['sha']}')?.x6 == c) {
      unawaited(downloads.remove('${was['sha']}'));
    }
    final d = XprsGroupKeys.instance.scalarFor(c);
    if (d != null) {
      await _actAsCollection(c, {'r': sub, 'hide': 'message'}, to: _senderOf(c, sub));
    } else if (_moderating.containsKey(c) && self().isNotEmpty) {
      await send(XprsPacket.of({
        't': 'moderate', 'f': self(), 'd': c, 'ts': xprsNowTs(), 'r': sub, 'hide': 'message',
      }).encode());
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
    // Its list may be here already.
    for (final f in XprsCollectionFollows.instance.follows) {
      if (f.id == id && f.keepFiles && _seen.containsKey(File(f.keepPath ?? '').absolute.path)) {
        _onCatalog(f);
      }
    }
  }

  /// Removes own collection [id] from the shelf (the file stays).
  Future<void> forget(String id) async {
    final p = pathOf(id);
    if (p == null || !_own.contains(p)) return;
    await _letGoOfFiles(id.toUpperCase());
    _own.remove(p);
    _left.remove(File(p).absolute.path);
    _roots.remove(File(p).absolute.path);
    _scopes.remove(p);
    _public.remove(p);
    final wasPrivate = _members.remove(p) != null;
    final hadAsks = _askedToSee.remove(p) != null;
    if (wasPrivate || hadAsks) await _savePrivate();
    await _saveShelf();
    _listChanged();
  }

  // ── Private collections (plan-collections §2e) ──

  /// Stops following [key]. A kept copy of a private collection goes with
  /// it: no longer served (without its follow nothing says it is private,
  /// and it would be said on the open lanes) and deleted, as the person is
  /// out of it. A public kept copy stays where it is, as before.
  Future<void> unfollow(String key) async {
    final follows = XprsCollectionFollows.instance;
    final f = follows.follows.where((x) => x.key == key).firstOrNull;
    final k = f?.keepPath;
    if (f != null && f.private && k != null) {
      final p = File(k).absolute.path;
      for (final c in [...XprsServedCollection.served]) {
        if (c.path == p) await c.stop();
      }
      CollectionBookPool.instance.forget(p);
      CollectionReaderPool.instance.forget(p);
      _seen.remove(p);
      final file = File(p);
      if (await file.exists()) await file.delete();
    }
    if (f != null) await _unhost(f.id);
    if (f != null && f.prefix.isEmpty) await _letGoOfFiles(f.id);
    await follows.unfollow(key);
  }

  /// Whether the collection at [zxPath] is private: an own one with a
  /// roster, or a kept copy of one shared with this person (served to
  /// nobody: its roster is its owner's).
  bool isPrivate(String zxPath) {
    final p = File(zxPath).absolute.path;
    if (_priv(p)) return true;
    for (final f in XprsCollectionFollows.instance.follows) {
      final k = f.keepPath;
      if (f.private && k != null && File(k).absolute.path == p) return true;
    }
    return false;
  }

  String? _ownPathOf(String id) {
    final p = pathOf(id);
    return p != null && _own.contains(p) ? p : null;
  }

  Future<void> _savePrivate() async {
    await CollectionState.at(dir).open();
    CollectionState.at(dir)
        .put('private', {'members': _members, 'public': _public.toList(), 'asked': _askedToSee, 'scopes': _scopes});
  }

  static String _call(String c) => c.trim().toUpperCase().split('-').first;

  /// A callsign as a roster keeps it: letters and digits, both, 3 to 12.
  static final RegExp _callShape = RegExp(r'^(?=.*[0-9])(?=.*[A-Z])[A-Z0-9]{3,12}$');

  /// [who] as a roster names them: a callsign as written, or the one an
  /// npub is known by here (the people's identities, XprsPeople), else the
  /// one its key derives. Null when it is neither (a word, a cut npub).
  static String? rosterCall(String who) {
    final t = who.trim();
    if (t.toLowerCase().startsWith('npub1')) {
      final npub = t.toLowerCase();
      try {
        NostrCrypto.decodeNpub(npub);
      } catch (_) {
        return null;
      }
      for (final c in XprsPeople.instance.valuesOf(npub, XprsIdType.callsign)) {
        final u = _call(c);
        if (_callShape.hasMatch(u)) return u;
      }
      return NostrKeyGenerator.deriveCallsign(npub);
    }
    final c = _call(t);
    return _callShape.hasMatch(c) ? c : null;
  }

  /// Whether [call] is a member of group [group] (an `X5`) by its verified
  /// record here: a member, a moderator or its admin. A group whose record
  /// this device cannot check lets nobody in (access is not display: it
  /// does not fail open as [XprsGroups.mayPost] does).
  static bool _inGroup(String group, String call) {
    final r = XprsGroups.instance.rosterOf(group);
    if (!r.verified) return false;
    final role = r.roles[call] ?? XprsRole.none;
    return role == XprsRole.member || role == XprsRole.mod || role == XprsRole.admin;
  }

  /// Who own private collection [id] is shared with, and who asked to see
  /// it: `{"members":[{call,since}],"asked":[{call,at}]}`.
  Map<String, Object?> members(String id) {
    final p = _ownPathOf(id);
    if (p == null || !_members.containsKey(p)) return const {'members': [], 'asked': []};
    List<Map<String, Object?>> rows(Map<String, int> m, String at) =>
        [for (final e in m.entries) {'call': e.key, at: e.value}]
          ..sort((a, b) => '${a['call']}'.compareTo('${b['call']}'));
    final under = _scopes[p] ?? const {};
    return {
      'members': [
        for (final r in rows(_members[p]!, 'since'))
          {
            ...r,
            if (under[r['call']] != null) 'under': under[r['call']],
            if ('${r['call']}'.startsWith('X5')) 'group': true,
          },
      ],
      'asked': rows(_askedToSee[p] ?? const {}, 'at'),
    };
  }

  /// Sends a private message (sealed, 6.2), set by the host; a test
  /// replaces it. Says what went: '' nothing.
  String Function(String to, String text) sendPrivate = (to, text) =>
      XprsSend.instance.message(to, text, private: true, holdForKey: true).form;

  /// Shares own private collection [id] with [who]: they join its roster
  /// at once, and are sent its line as a private message (sealed to them),
  /// which they follow it with. Answers [req] `{"ok":true}` or an error.
  /// [under]: only that folder and what is under it (`Photos/Saturday/`),
  /// '' the whole of it.
  Future<String?> invite(String id, String who, {String under = ''}) async {
    final p = _ownPathOf(id);
    final w = rosterCall(who) ?? '';
    if (p == null) return 'permission denied: you do not own this torrent';
    if (!_priv(p)) return 'access lists are only available for private torrents';
    if (w.isEmpty) return '"${who.trim()}" is not a valid callsign, group or npub';
    if (w == _call(self())) return 'you are the owner of this torrent';
    final group = w.startsWith('X5');
    if (group && !XprsGroups.instance.rosterOf(w).verified) {
      return 'group $w is unknown. Follow the group first';
    }
    final folder = _folder(under);
    if (folder == null) return 'folder not found in the torrent';
    _let(p, w, folder);
    await _savePrivate();
    unawaited(_signMembers(p).catchError((Object _) {}));
    _listChanged();
    // A group is not sent anything: its members open the torrent's link
    // wherever they find it, and the door lets them in.
    if (group) return null;
    final name = _seen[p]?.name ?? '';
    // The reference to what they may open: the torrent, or the folder.
    final ref = folder.isEmpty
        ? '@${id.toUpperCase()}'
        : await CollectionBookPool.instance.use(p, (b) async => (await b.refOf(id, folder)).ref);
    final form = sendPrivate(w,
        'Shared with you: ${name.isEmpty ? '' : '"$name" '}$ref');
    if (form.isEmpty) {
      return 'access granted to $w. The address was not sent: no public key available';
    }
    // Held until their key is heard (XprsKeyWait): it goes by itself then.
    if (form == 'h') return 'access granted to $w. The address will be sent when the public key is available';
    return null;
  }

  /// Takes [who] out of own private collection [id]: the door closes to
  /// them at once (what they fetched before stays theirs).
  Future<bool> removeMember(String id, String who) async {
    final p = _ownPathOf(id);
    final w = rosterCall(who) ?? _call(who);
    if (p == null) return false;
    final wasIn = _members[p]?.remove(w) != null;
    _scopes[p]?.remove(w);
    final hadAsked = _askedToSee[p]?.remove(w) != null;
    final gone = wasIn || hadAsked;
    if (!gone) return false;
    await _savePrivate();
    // Who is out does not change it any more either.
    if (await TorrentChanges.instance.roleOf(id.toUpperCase(), w) != TorrentRole.none) await dismiss(id, w);
    unawaited(_signMembers(p).catchError((Object _) {}));
    _listChanged();
    return true;
  }

  /// What of private collection [zxPath] [from] may see: '' the whole of
  /// it, a folder (`Photos/Saturday/`), null nothing.
  /// A group on the roster (`X5`) lets in each of its members, with the
  /// folder the group was let into.
  String? _scopeOf(String zxPath, String from) {
    if (from == _call(self())) return '';
    final roster = _members[zxPath];
    if (roster == null) return null;
    if (roster.containsKey(from)) return _scopes[zxPath]?[from] ?? '';
    for (final g in roster.keys) {
      if (g.startsWith('X5') && _inGroup(g, from)) return _scopes[zxPath]?[g] ?? '';
    }
    return null;
  }

  /// Makes own collection [id] private (seen only by the people and groups
  /// it is shared with) or public (anybody finds it, follows it and opens
  /// it in a browser). Made private: it is not announced again and its
  /// files are for its door alone; who fetched it before keeps what they
  /// fetched. Made public: its roster, asks and invitation links are kept,
  /// unused, and apply again when it is made private once more.
  /// Answers an error, or null.
  Future<String?> setPrivate(String id, bool private) async {
    final p = _ownPathOf(id);
    if (p == null) return 'permission denied: you do not own this torrent';
    if (private == _priv(p)) return null;
    if (private) {
      _members[p] ??= {};
      _public.remove(p);
    } else {
      _public.add(p);
    }
    await _savePrivate();
    for (final c in XprsServedCollection.served) {
      if (c.path == File(p).absolute.path) await c.refresh();
    }
    _listChanged();
    return null;
  }

  /// Lets [who] into private collection [zxPath], the whole of it or
  /// [under] (a folder ending in '/'): a later invitation replaces what an
  /// earlier one let them see.
  void _let(String zxPath, String who, String under) {
    _members[zxPath]![who] = DateTime.now().millisecondsSinceEpoch;
    _askedToSee[zxPath]?.remove(who);
    if (under.isEmpty) {
      _scopes[zxPath]?.remove(who);
    } else {
      (_scopes[zxPath] ??= {})[who] = under;
    }
  }

  /// [under] as a folder of a collection: '' the whole, else ending in
  /// '/'; null when it is not one (an empty name, '.' or '..').
  static String? _folder(String under) {
    final f = under.trim().replaceAll(RegExp(r'^/+'), '');
    if (f.isEmpty) return '';
    final d = f.endsWith('/') ? f : '$f/';
    final names = d.substring(0, d.length - 1).split('/');
    if (names.any((n) => n.isEmpty || n == '.' || n == '..')) return null;
    return d;
  }

  /// What a browser reads of private collection [x6] with the callsign its
  /// session proved: the door's answer to a member, the part they may see.
  /// Who is not on its list is noted as asking for access.
  Future<List<XprsPacket>?> _memberHistory(String x6, String who, int? sinceMs) async {
    final c = XprsServedCollection.ofX6(x6);
    if (c == null || !c.private || !_members.containsKey(c.path)) return null;
    final w = _call(who);
    final under = _scopeOf(c.path, w);
    if (under == null) {
      if (w.isNotEmpty) _noteAsked(c.path, w);
      return null;
    }
    return XprsServedCollection.memberHistory(c.x6 ?? x6, sinceMs, under: under);
  }

  /// The bytes of [shaHex] for [who], when an own private collection they
  /// may see lists it (within their folder): what a browser fetches.
  XprsHeldFile? _memberFile(String shaHex, String who) {
    final w = _call(who);
    final r = _byRefIn(shaHex, (zx, path) {
      final under = _members.containsKey(zx) ? _scopeOf(zx, w) : null;
      return under != null && collectionPathUnder(path, under);
    });
    if (r == null) return null;
    final name = r.path.split('/').last;
    final dot = name.lastIndexOf('.');
    return XprsHeldFile(
        reader: (o, n) => XprsServedCollection.readDisk(r.disk, r.size, r.mtime, o, n),
        shaHex: shaHex.toLowerCase(),
        size: r.size,
        name: name,
        ext: dot > 0 ? name.substring(dot + 1).toLowerCase() : '');
  }

  void _noteAsked(String zxPath, String from) {
    final m = _askedToSee[zxPath];
    if (m == null && !_members.containsKey(zxPath)) return; // a kept copy
    final asked = m ?? (_askedToSee[zxPath] = {});
    final fresh = !asked.containsKey(from);
    asked[from] = DateTime.now().millisecondsSinceEpoch;
    while (asked.length > askedMax) {
      asked.remove(asked.keys.first);
    }
    unawaited(_savePrivate());
    if (fresh) _listChanged();
  }

  /// The door's answer to [from] (signature already checked): a member's
  /// history of a private collection, or a range of its archive or one of
  /// its files. Anybody else is answered 404, as if it were not here.
  Future<CollectionDoorAnswer> _atDoor(String from, XprsPacket ask, int offset, int length) async {
    switch (ask['cmd']) {
      case 'history':
        final c = await XprsServedCollection.ofX6Started(ask['only'] ?? '');
        if (c == null || !c.private) {
          LogService.instance.add('collections: door: ${ask['only']} is no private collection held here');
          return CollectionDoor.no(404);
        }
        final under = _scopeOf(c.path, from);
        if (under == null) {
          _noteAsked(c.path, from);
          LogService.instance.add('collections: door: $from is not a member');
          return CollectionDoor.no(404);
        }
        final lines = await XprsServedCollection.memberHistory(
            c.x6 ?? '', xprsParseTs(ask['since']), under: under);
        if (lines == null) return CollectionDoor.no(404);
        return (status: 200, lines: [for (final l in lines) l.encode()], bytes: null, size: 0);
      case 'file':
        final sha = xprsFileSha(ask['file'] ?? '');
        if (sha == null) return CollectionDoor.no(400);
        await XprsServedCollection.whenStarted();
        // A member far away is given it as the owner set it for now (XprsGiving).
        final its = _byRefIn(sha, (zx, path) {
          final under = _members.containsKey(zx) ? _scopeOf(zx, from) : null;
          return under != null && collectionPathUnder(path, under);
        });
        if (its != null &&
            xprsLocalLaneOfStation(from) == null &&
            XprsGiving.instance.wants(from, sha,
                    name: its.path.split('/').last, bytes: its.size) !=
                true) {
          return CollectionDoor.no(429);
        }
        for (final c in XprsServedCollection.served) {
          final under = c.private ? _scopeOf(c.path, from) : null;
          if (under == null) continue;
          final r = await c.memberRange(sha, offset, length, under: under);
          if (r != null) return (status: 206, lines: const <String>[], bytes: r.$1, size: r.$2);
        }
        // Listed by reference: where the file is on this device.
        final at = its;
        if (at == null) return CollectionDoor.no(404);
        final n = offset >= at.size ? 0 : min(length, at.size - offset);
        final b = n == 0
            ? Uint8List(0)
            : await XprsServedCollection.readDisk(at.disk, at.size, at.mtime, offset, n) ??
                await TorrentVault.instance.bytes(sha, offset, n);
        if (b == null) return CollectionDoor.no(404);
        return (status: 206, lines: const <String>[], bytes: b, size: at.size);
    }
    return CollectionDoor.no(400);
  }

  /// Where the file with hash [shaHex] is on this device, in a collection
  /// [ok] lets through, or null.
  ({String zx, String path, String disk, int size, int mtime})? _byRefIn(
      String shaHex, bool Function(String zx, String path) ok) {
    if (shaHex.length != 64) return null;
    try {
      final db = _index ??= openStoreDb('$dir/$indexFile', pageSize: 4096);
      final rows = db.select(
          'SELECT zx, path, disk, size, mtime FROM files WHERE sha = ? LIMIT 8', [_hexBytes(shaHex)]);
      for (final r in rows) {
        final zx = r['zx'] as String;
        if (!_own.contains(zx) && !_isDraft(zx) || !ok(zx, r['path'] as String)) continue;
        // Refused: nobody needs it from here.
        if (_isDraft(zx) && _sent.any((s) => s['zx'] == zx && s['state'] == 'refused')) continue;
        // Taken out of it by a moderator: not given any more.
        if (collectionRenamed(_renamed[zx] ?? const {}, r['path'] as String).isEmpty) continue;
        return (
          zx: r['zx'] as String,
          path: r['path'] as String,
          disk: r['disk'] as String,
          size: r['size'] as int,
          mtime: r['mtime'] as int
        );
      }
    } catch (_) {}
    return null;
  }

  String _ownPath(String id) {
    final p = pathOf(id);
    if (p == null || !_own.contains(p)) throw StateError('permission denied: you do not own this torrent');
    return p;
  }

  /// The list of [id] to read: with what others changed and its owner has not
  /// signed yet.
  String _localPath(String id) => TorrentChanges.instance
      .shown(pathOf(id) ?? (throw StateError('the torrent is not available on this device')));

  Future<void> _saveShelf() async {
    await CollectionState.at(dir).open();
    CollectionState.at(dir).put('shelf', {'own': _own, 'sources': _roots, 'jobs': _pending, 'left': _left});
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

  static String _safe(String name) {
    final s = name.trim().replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    return s.isEmpty ? 'collection' : (s.length > 48 ? s.substring(0, 48) : s);
  }
}

/// One folder level of a collection: the folders directly under [prefix]
/// with how many files each holds and what they weigh, then its files, together at most [max]
/// rows (`more` says some were left out). Pure: shared by the archive and
/// the follow's news.
Map<String, Object?> collectionLevel(
    Iterable<({String path, int size, String ref, String? title})> all, String prefix,
    {int max = 200}) {
  final p = prefix.isEmpty || prefix.endsWith('/') ? prefix : '$prefix/';
  final folders = <String, int>{};
  final weights = <String, int>{};
  final files = <Map<String, Object?>>[];
  for (final e in all) {
    if (!e.path.startsWith(p)) continue;
    final rest = e.path.substring(p.length);
    final slash = rest.indexOf('/');
    if (slash > 0) {
      final f = rest.substring(0, slash);
      folders[f] = (folders[f] ?? 0) + 1;
      weights[f] = (weights[f] ?? 0) + e.size;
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
      for (final n in names.take(max)) {'name': n, 'files': folders[n], 'bytes': weights[n]},
    ],
  };
  final room = max - (rows['folders'] as List).length;
  files.sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
  rows['files'] = files.take(room < 0 ? 0 : room).toList();
  rows['more'] = names.length + files.length > max;
  return rows;
}

/// Files being read to be added to the torrent of somebody else.
class _Draft {
  final Map<String, String> lists = {};
  final List<TorrentThumb> thumbs = [];
  int thumbBytes = 0;
  List<String> left = const [];
}

/// The work on one collection: making it from a folder, or adding to it.
class CollectionJob {
  CollectionJob({required this.id, required this.kind, required this.name});

  /// The collection's X6, `create` or `add`, its name.
  final String id, kind, name;

  /// Files and bytes found so far (all of them once looked at), and those
  /// done (read, or known already).
  int files = 0, done = 0, failed = 0, bytes = 0, bytesDone = 0;

  /// Files taken out (gone from their folder), thumbnails made, and the
  /// bytes of pictures decoded whole for them.
  int removed = 0, thumbs = 0, thumbBytes = 0;

  /// Files read (new or changed), known when it ends.
  int added = 0;

  /// While running: `looking` at the folder (how much is not known yet),
  /// then `reading` what is new, then `previews` (thumbnails).
  String phase = '';

  /// The path in the collection of the file read last.
  String current = '';

  /// queued, running, done, cancelled or failed (with [error]).
  String state = 'running';
  String? error;
  bool cancelled = false;

  /// What a queued job waits for: '' its turn, `charger` a charger (it
  /// read its share on battery, CollectionShelf.batteryBytes).
  String waits = '';

  /// Asked to pause, not ended yet.
  bool pausing = false;
  Map<String, String>? _spec;

  /// How far, 0 to 1; 0 while it is still looking (how much there is is
  /// not known yet). Half by files, half by bytes: a card of 30,000
  /// pictures and six films sat at 0% by bytes alone while thousands of
  /// pictures were read, and one film of gigabytes does not move a count
  /// of files.
  double get fraction {
    if (phase == 'looking') return 0;
    if (phase == 'previews') return 1;
    final f = files == 0 ? 1.0 : done / files;
    final b = bytes <= 0 ? f : bytesDone / bytes;
    return (f + b) / 2;
  }

  Map<String, Object?> toJson() => {
        'kind': kind,
        'state': state,
        if (waits.isNotEmpty) 'waits': waits,
        if (phase.isNotEmpty) 'phase': phase,
        'files': files,
        'done': done,
        if (failed > 0) 'failed': failed,
        'bytes': bytes,
        'bytesDone': bytesDone,
        'percent': (fraction * 100).floor().clamp(0, 100),
        if (current.isNotEmpty) 'current': current,
        if (removed > 0) 'removed': removed,
        if (added > 0) 'added': added,
        if (thumbs > 0) 'thumbs': thumbs,
        if (error != null) 'error': error,
      };
}

/// Where a streamed hash lands (crypto's chunked conversion ends in a sink).
class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest d) => value = d;
  @override
  void close() {}
}
