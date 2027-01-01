/*
 * The station behind the torrents of the `xprs` command: identity, network,
 * the shelf and the downloads, in a folder of its own beside the one of the
 * program with a window (two programs do not write one store). One process
 * has it at a time (torrent_keeper_io.dart).
 *
 * It fetches and shares what somebody asked for, and nothing else.
 */
import 'dart:async';
import 'dart:io';

import '../../../platform/core_host.dart';
import '../../../platform/file_key_value_store_io.dart';
import '../../../platform/heartbeat_keep_alive.dart';
import '../../../profile/device_identity.dart';
import '../../../profile/profile_service.dart';
import '../../../profile/storage_paths.dart';
import '../../collections/collection_follow_io.dart';
import '../../collections/collection_served_io.dart';
import '../../collections/collection_shelf_io.dart';
import '../../collections/torrent_desk_io.dart';
import '../../collections/torrent_downloads_io.dart';
import '../../collections/torrent_tracker.dart';
import '../../collections/xprs_keep_for.dart';
import '../../mesh/mesh_service.dart';
import '../../preferences_service.dart';
import '../../reticulum/hub_redial.dart';
import '../../reticulum/rns_service.dart';
import '../../station/station_host.dart';
import '../../xprs/xprs_catchup.dart';
import '../../xprs/xprs_lan.dart';
import '../../xprs/xprs_primary.dart' show xprsPrimaryCallsign;
import 'torrent_talk.dart';

class XprsTorrentStation {
  XprsTorrentStation(this.home);

  /// The folder of its stores and its identity.
  final String home;

  late final PreferencesService _prefs;
  bool _open = false;

  /// A torrent is followed here only to read its list, so its files are not
  /// taken for others as the app does (XPRS.md 12.9.2).
  static Future<void> onlyWhatIsAsked(PreferencesService prefs) async {
    await prefs.setXprsPublicArchiver(false);
    // The public rooms are not kept here: what is kept is given to whoever
    // asks, and strangers did ask (383 messages in 40 minutes, 2026-12-29).
    await prefs.setXprsCatchup(false);
    // Unless the person here gives room for it (`host 10 GB`).
    if (!prefs.xprsHostingSaid) prefs.xprsHosting = false;
    // It relays nothing for others and does not say that it would.
    prefs.hostEnabled = false;
    TorrentDownloads.instance.takesForOthers = prefs.xprsHosting;
    // Who is told of what is shared here, and asked for what is not.
    if (prefs.xprsArchivers.isEmpty) prefs.xprsArchivers = [xprsPrimaryCallsign];
  }

  /// Everything but the network.
  Future<void> open() async {
    if (_open) return;
    _open = true;
    await Directory(home).create(recursive: true);
    if (!Platform.isWindows) await Process.run('chmod', ['700', home]);
    final store = await FileKeyValueStore.open('$home/settings.json');
    CoreHost.openPreferences = () async => store;
    CoreHost.keepAlive = HeartbeatKeepAlive(every: const Duration(seconds: 2));
    await initStorageRoot();
    useStorageRoot(home);
    _prefs = await PreferencesService.instance();
    await onlyWhatIsAsked(_prefs);
    final who = ProfileService.instance;
    await who.load();
    if (who.activeProfile == null) {
      final seed = who.generatePreview();
      await who.saveAndActivate(
          who.buildFromNsec(seed.nsec, nickname: '', kind: CallsignKind.station),
          encrypt: false);
    }
    // Reticulum is the only way out of this program. What was on its way is
    // looked for as it opens, and the question went nowhere: a download that
    // was stopped went on after 44 s, with its source online (2026-12-29).
    TorrentTracker.instance.whenUp =
        () => RnsService.instance.awaitUp(TorrentTracker.askableWithin);
    // The program with the window answers the local network on this computer.
    XprsLan.enabled = false;
    RnsService.instance.mayBeHub = false;
    XprsCatchup.instance.reads = false;
    await MeshService.instance.start(canAdvertise: false);
    XprsCollectionFollows.instance.self = StationHost.instance.selfCall;
    XprsServedCollection.stays = _stays;
    TorrentDownloads.instance
      ..root = (() => folder)
      ..rootChosen = true
      ..rootSuggested = (() => chosen.isEmpty)
      ..wholeFolders = true;
    _drops = RnsService.instance.uplinkDowns.listen(_redial.lost);
    await XprsCollectionFollows.instance.start();
    await XprsCollectionShelf.instance.start();
    // Others may ask what is here of a torrent (its copies), as they ask any
    // holder: the part of the API an archive answers, and nothing else.
    StationHost.instance.api = torrentHolderApi();
    StationHost.isArchive = () => true;
    await StationHost.instance.serve(false);
    RnsService.instance
      ..announceEvery = const Duration(minutes: 10)
      ..identityPath = '$home/rns_identity.key'
      ..partialStoreDir = '$home/partials'
      ..callPeersPath = '$home/call_peers.json'
      ..observedStorePath = '$home/observed.zx';
  }

  Future<bool>? _dialling;

  /// Does something here need the network while nobody types? Set by the keeper.
  bool Function() wanted = () => false;

  /// A hub that dropped, or never answered: a computer comes online after this
  /// program was started, and a night without network ends too.
  late final HubRedial _redial = HubRedial(
      attempt: online,
      connected: () => RnsService.instance.connectedHubs,
      wanted: () => _open && wanted(),
      then: const Duration(minutes: 5));
  StreamSubscription<String>? _drops;

  /// On Reticulum? Tried again when asked again.
  Future<bool> online() => _dialling ??= _dial().whenComplete(() {
        _dialling = null;
        // Its own attempt has the next one planned already.
        if (RnsService.instance.connectedHubs.isEmpty && !_redial.trying) {
          for (final (host, port) in _hubs) {
            _redial.lost('$host:$port');
          }
        }
      });

  Iterable<(String, int)> get _hubs sync* {
    for (final s in _prefs.rnsBootstrapServers) {
      final at = s.lastIndexOf(':');
      yield at < 0
          ? (s, 4242)
          : (s.substring(0, at), int.tryParse(s.substring(at + 1)) ?? 4242);
    }
  }

  Future<bool> _dial() async {
    final rns = RnsService.instance;
    final name = DeviceIdentity.instance.callsign.isNotEmpty
        ? DeviceIdentity.instance.callsign
        : 'xprs';
    for (final (host, port) in _hubs) {
      if (rns.isUp) {
        unawaited(rns.connectUplink(host, port));
      } else {
        await rns.start(
            mode: 'tcpclient',
            host: host,
            port: port,
            announceName: name,
            localGateway: false);
      }
    }
    return rns.isUp;
  }

  Future<void> close() async {
    _open = false;
    _redial.close();
    await _drops?.cancel();
    await TorrentDownloads.instance.stop();
    await RnsService.instance.stop();
  }

  // ── The folder ───────────────────────────────────────────────────────────

  /// Where torrents go; '' while nobody chose.
  String get chosen => _prefs.torrentsFolder;
  String get folder => chosen.isEmpty ? suggested : chosen;

  /// What a person is offered: where the program with the window has them.
  static String get suggested {
    final e = Platform.environment;
    final me = e['HOME'] ?? e['USERPROFILE'] ?? '.';
    final termux = (e['PREFIX'] ?? '').contains('com.termux');
    return keeperFolderFor(me,
        termux: termux,
        shared: termux && FileSystemEntity.isLinkSync('$me/storage/shared'));
  }

  /// Torrents go to [to] from now on. It is made here, once: later its absence
  /// means that its disk is away.
  Future<void> choose(String to) async {
    await Directory(to).create(recursive: true);
    // May this program write there? Told now, not at the first download.
    final probe = File('$to/.xprs-${DateTime.now().microsecondsSinceEpoch}');
    await probe.writeAsString('');
    await probe.delete();
    _prefs.torrentsFolder = to;
  }

  /// Tells where torrents are kept, or changes it: what [TorrentDesk.place]
  /// answers.
  Future<Map<String, Object?>> place(
      {String to = '', bool? move, void Function(int left)? each}) async {
    if (to.isEmpty) return {'folder': chosen, 'suggested': suggested};
    if (chosen != to) await choose(to);
    // What lies where it was before, now or since an earlier change.
    final there = TorrentDownloads.instance.elsewhere;
    if (there.isEmpty || move == false) return {'folder': to};
    if (move == null) {
      return {
        'folder': to,
        'move': there.length,
        'bytes': there.fold<int>(0, (n, f) => n + f.have),
        'from': {for (final f in there) f.under}.join(' and '),
      };
    }
    final left = await TorrentDownloads.instance.moveAll(there, to, each: each);
    return {'folder': to, 'moved': there.length - left.length, if (left.isNotEmpty) 'left': left};
  }

  /// The torrents for somebody at a terminal in the folder [cwd].
  TorrentDesk deskFor(String cwd, String home, {TorrentShow? show}) => TorrentDesk(
      cwd: cwd,
      home: home,
      shared: () => on,
      share: share,
      place: place,
      inOrder: _inOrder,
      show: show,
      online: online);

  /// How many torrents the program with the window had when it closed.
  int get inWindow => _prefs.torrentsInWindow;
  set inWindow(int n) => _prefs.torrentsInWindow = n;

  List<String> _inOrder(List<String> here) {
    final had = _prefs.torrentsOrder;
    final now = [
      for (final id in had) if (here.contains(id)) id,
      for (final id in here) if (!had.contains(id)) id,
    ];
    if (now.join(' ') != had.join(' ')) _prefs.torrentsOrder = now;
    return now;
  }

  // ── What is given to others also when nobody types ───────────────────────

  Set<String> get on => _prefs.torrentsOn.toSet();

  /// Gives this computer room for the torrents of others? Then it stays on for
  /// them (`host`, `allow`).
  bool get givesRoom =>
      (_prefs.xprsHosting && _prefs.torrentHostMb > 0) || XprsKeepFor.instance.allowed.isNotEmpty;

  bool _stays(String path) {
    final here = on;
    return here.isNotEmpty &&
        XprsCollectionShelf.instance.list().any((r) =>
            here.contains(r.id) &&
            r.path != null &&
            File(r.path!).absolute.path == File(path).absolute.path);
  }

  /// Torrent [x6] is shared on, or not any more.
  void share(String x6, bool yes) {
    final now = on;
    if (yes ? !now.add(x6) : !now.remove(x6)) return;
    _prefs.torrentsOn = now.toList();
    if (yes) XprsCollectionShelf.instance.sayHolding(x6);
  }
}
