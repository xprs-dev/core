/*
 * Torrents from a command line: `xprs files`, `xprs get`, `xprs share`.
 *
 * The same engine as the program with a window (collections/): a torrent is
 * asked for by its callsign, the archives say who has it, and the files come
 * over Reticulum from all of them, directly where there is a way. This
 * process is a small station of its own while it runs, with a folder of its
 * own beside the desktop program's: two programs do not write one store.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../../../platform/core_host.dart';
import '../../../platform/off_thread.dart';
import '../../../platform/file_key_value_store_io.dart';
import '../../../platform/heartbeat_keep_alive.dart';
import '../../../profile/device_identity.dart';
import '../../../profile/profile_service.dart';
import '../../../profile/storage_paths.dart';
import '../../collections/collection_follow_io.dart';
import '../../collections/collection_ref.dart';
import '../../collections/collection_served_io.dart';
import '../../collections/collection_shelf_io.dart';
import '../../collections/torrent_downloads_io.dart';
import '../../collections/torrent_picture.dart';
import '../../collections/torrent_search_io.dart';
import '../../log_service.dart';
import '../../mesh/mesh_service.dart';
import '../../preferences_service.dart';
import '../../reticulum/rns_service.dart';
import '../../station/station_host.dart';
import '../../xprs/xprs_catchup.dart';
import '../../xprs/xprs_lan.dart';
import '../../xprs/xprs_primary.dart' show xprsPrimaryCallsign;
import 'xprs_command.dart';

class XprsTorrents {
  XprsTorrents(this.home, {IOSink? out, IOSink? err, this.verbose = false})
      : _out = out ?? stdout,
        _err = err ?? stderr;

  /// This program's own folder.
  final String home;
  final IOSink _out, _err;
  final bool verbose;

  /// How long to look for a torrent nobody answers for.
  static Duration findWithin = const Duration(minutes: 5);

  /// How long whoever has it may take to say that it has grown.
  static const Duration newsWithin = Duration(seconds: 20);

  final Completer<void> _enough = Completer<void>();

  Future<int> run(TorrentWords w) async {
    if (w.verb == 'share' && !await Directory(w.folder).exists()) {
      _err.writeln('xprs: ${w.folder} is not a folder on this computer.');
      return 1;
    }
    final ctrlC = ProcessSignal.sigint.watch().listen((_) {
      if (!_enough.isCompleted) _enough.complete();
    });
    if (verbose) {
      final t = Stopwatch()..start();
      LogService.instance.onLine = (l) =>
          _err.writeln('${(t.elapsedMilliseconds / 1000).toStringAsFixed(1)} $l');
    }
    try {
      // Fetched and gone: nobody is told that it is here.
      XprsServedCollection.stays = w.keep;
      _busy('Connecting');
      if (!await _start(w)) {
        _clear();
        _err.writeln('xprs: no Reticulum hub answers. Is this computer online?');
        return 2;
      }
      return await switch (w.verb) {
        'share' => _share(w.folder),
        'files' => _files(w),
        'find' => _look(w.path),
        _ => _get(w),
      };
    } on StateError catch (e) {
      _clear();
      _err.writeln('xprs: ${e.message}.');
      return 1;
    } finally {
      _clear();
      LogService.instance.onLine = null;
      await ctrlC.cancel();
      await TorrentDownloads.instance.stop();
      await RnsService.instance.stop();
    }
  }

  // ── A line that says what is going on ────────────────────────────────────

  bool get _tty => identical(_out, stdout) && stdout.hasTerminal;
  bool _shown = false;
  int _saidMs = 0;

  void _busy(String s) {
    if (_tty) {
      final w = stdout.terminalColumns - 1;
      _out.write('\r\x1b[K${s.length > w ? s.substring(0, w) : s}');
      _shown = true;
      return;
    }
    // Into a file: now and then a line of it.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _saidMs < 10000) return;
    _saidMs = now;
    _out.writeln(s);
  }

  void _clear() {
    if (_shown) _out.write('\r\x1b[K');
    _shown = false;
  }

  void _say(String s) {
    _clear();
    _out.writeln(s);
  }

  // ── The station ──────────────────────────────────────────────────────────

  /// It fetches and shares what it was asked to, and keeps nothing else: a
  /// torrent is followed here only to read its list, so its files are not
  /// taken for others as the app does (XPRS.md 12.9.2).
  static Future<void> onlyWhatIsAsked(PreferencesService prefs) async {
    await prefs.setXprsPublicArchiver(false);
    prefs.xprsHosting = false;
    TorrentDownloads.instance.takesForOthers = false;
    // Who is told of what is shared here, and asked for what is not.
    if (prefs.xprsArchivers.isEmpty) prefs.xprsArchivers = [xprsPrimaryCallsign];
  }

  Future<bool> _start(TorrentWords w) async {
    await Directory(home).create(recursive: true);
    if (!Platform.isWindows) await Process.run('chmod', ['700', home]);
    final store = await FileKeyValueStore.open('$home/settings.json');
    CoreHost.openPreferences = () async => store;
    CoreHost.keepAlive = HeartbeatKeepAlive(every: const Duration(seconds: 2));
    await initStorageRoot();
    useStorageRoot(home);
    final prefs = await PreferencesService.instance();
    await onlyWhatIsAsked(prefs);
    final who = ProfileService.instance;
    await who.load();
    if (who.activeProfile == null) {
      final seed = who.generatePreview();
      await who.saveAndActivate(
          who.buildFromNsec(seed.nsec, nickname: '', kind: CallsignKind.station),
          encrypt: false);
    }
    // The program with the window answers the local network on this computer.
    XprsLan.enabled = false;
    RnsService.instance.mayBeHub = false;
    XprsCatchup.instance.reads = false;
    await MeshService.instance.start(canAdvertise: false);
    XprsCollectionFollows.instance.self = StationHost.instance.selfCall;
    TorrentDownloads.instance.root = () => w.folder.isEmpty
        ? Directory.current.path
        : Directory(w.folder).absolute.path;
    await XprsCollectionFollows.instance.start();
    await XprsCollectionShelf.instance.start();
    final rns = RnsService.instance;
    rns
      ..identityPath = '$home/rns_identity.key'
      ..partialStoreDir = '$home/partials'
      ..callPeersPath = '$home/call_peers.json'
      ..observedStorePath = '$home/observed.zx';
    final name = DeviceIdentity.instance.callsign.isNotEmpty
        ? DeviceIdentity.instance.callsign
        : 'xprs';
    for (final s in prefs.rnsBootstrapServers) {
      final at = s.lastIndexOf(':');
      final host = at < 0 ? s : s.substring(0, at);
      final port = at < 0 ? 4242 : int.tryParse(s.substring(at + 1)) ?? 4242;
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

  // ── What is in it ────────────────────────────────────────────────────────

  final XprsCollectionShelf _shelf = XprsCollectionShelf.instance;

  /// The list of torrent [x6], from here or from whoever has it.
  Future<void> _find(String x6, {String key = ''}) async {
    final follows = XprsCollectionFollows.instance;
    bool here() => _shelf.pathOf(x6) != null;
    final had = here();
    CollectionFollow? row() =>
        follows.follows.where((f) => f.id == x6).firstOrNull;
    // Another one of the same short name was fetched here before: this
    // program keeps no list for a person, so the one asked for now takes over.
    if (key.isNotEmpty && row()?.admin != null && row()!.admin != key) {
      await _shelf.unfollow(row()!.key);
    }
    if (row() == null || (key.isNotEmpty && !row()!.pinned)) {
      await follows.follow(x6, '', key: key);
    } else if (!had) {
      unawaited(follows.askNow('$x6|'));
    }
    _busy('Looking for $x6');
    if (had) {
      // It may have grown since: whoever has it is asked, for a moment.
      await Future.any<void>([
        follows.catalogNow(row()!),
        _enough.future,
        Future<void>.delayed(newsWithin),
      ]);
    } else {
      final until = DateTime.now().add(findWithin);
      final sub = _shelf.listChanges.listen((_) => _poke());
      try {
        while (!_enough.isCompleted && !here() && DateTime.now().isBefore(until)) {
          await Future.any([
            _woken.future,
            _enough.future,
            Future<void>.delayed(until.difference(DateTime.now()))
          ]);
        }
      } finally {
        await sub.cancel();
      }
    }
    if (!here()) {
      throw StateError(_enough.isCompleted
          ? 'stopped'
          : 'nobody who has $x6 was found in ${findWithin.inMinutes} minutes');
    }
    final f = row();
    if (f != null && f.disputed) {
      throw StateError('two torrents go by the short name $x6. Give the whole '
          'address of the one you want:\n  ${torrentAddressOf(f.admin!)}  '
          '(${_shelf.nameOf(x6)})\n  ${torrentAddressOf(f.rival!)}\n');
    }
  }

  Completer<void> _woken = Completer<void>();
  void _poke() {
    final c = _woken;
    _woken = Completer<void>();
    c.complete();
  }

  /// The path in the torrent that was asked for.
  Future<String> _place(TorrentWords w) async {
    if (w.path.isNotEmpty || (w.names.isEmpty && w.version.isEmpty)) {
      return w.path;
    }
    final ref = TorrentRef(w.x6, names: w.names, version: w.version);
    final r = await _shelf.answerTo((q) => _shelf.resolve(q, w.x6, '$ref'));
    if (r['whole'] == false) {
      throw StateError('$ref is not in ${_shelf.nameOf(w.x6)}: only '
          '"${r['path']}" of it was found');
    }
    return '${r['path'] ?? ''}';
  }

  /// Torrents and files by words, at the archives; each line ends with the
  /// address `get` takes.
  Future<int> _look(String q) async {
    // A picture or a file of this computer: who has it, and what looks like it.
    final file = File(q);
    if (await file.exists()) {
      final sha = (await sha256.bind(file.openRead()).first).toString();
      final n = await _search(sha, 'Looking for the file ${file.uri.pathSegments.last}');
      if (n == 0 || await file.length() > (32 << 20)) return n;
      final b = BytesBuilder(copy: false);
      await for (final part in file.openRead()) {
        b.add(part);
      }
      final like = await offThread(pictureHash, b.takeBytes());
      return like == null ? n : _search('like:$like', 'Looking for pictures like it');
    }
    return _search(q, 'Searching for "$q"');
  }

  Future<int> _search(String q, String what) async {
    _busy(what);
    // Just started: a moment until the archives can be reached.
    var last = const <TorrentFound>[];
    var r = (asked: 0, answered: 0, silent: const <String>[]);
    for (var i = 0; i < 3 && r.answered == 0 && !_enough.isCompleted; i++) {
      r = await TorrentFinder.instance.find(q, (all) => last = all);
      // Just connected, the archives are not known yet: asked again as soon
      // as somebody is heard, for a while.
      final until = DateTime.now().add(const Duration(seconds: 30));
      final rns = RnsService.instance;
      while (r.answered == 0 && !_enough.isCompleted && DateTime.now().isBefore(until)) {
        await Future.any<void>([
          rns.peerLearned.first.then((_) {}),
          rns.relayPeerFound.first.then((_) {}),
          _enough.future,
        ]).timeout(const Duration(seconds: 5), onTimeout: () {});
        r = await TorrentFinder.instance.find(q, (all) => last = all);
      }
    }
    for (final f in last) {
      _say(f.path.isEmpty
          ? '${_size(f.bytes).padLeft(9)}  ${f.name}/  (${f.files} files)\n             ${f.address}'
          : '${_size(f.size).padLeft(9)}  ${f.path}  in ${f.name}\n             ${f.address}');
    }
    if (last.isEmpty) {
      _say(r.answered == 0
          ? 'No archive answered.'
          : 'Nothing found. ${r.answered} of ${r.asked} archives answered.');
      return 1;
    }
    return 0;
  }

  Future<int> _files(TorrentWords w) async {
    await _find(w.x6, key: w.key);
    final at = await _place(w);
    final l = await _shelf.answerTo((q) => _shelf.browse(q, w.x6, at));
    final name = _shelf.nameOf(w.x6);
    _say('$name  (${w.x6}${at.isEmpty ? '' : '/$at'})');
    final key = _shelf.publicKeyOf(w.x6);
    if (key != null) _say(torrentAddressOf(key));
    for (final f in (l['folders'] as List? ?? const [])) {
      if (f is! Map) continue;
      _say('${_size(f['bytes'] ?? f['size']).padLeft(9)}  ${f['name']}/'
          '${f['files'] == null ? '' : '  (${f['files']} files)'}');
    }
    for (final f in (l['files'] as List? ?? const [])) {
      if (f is Map) _say('${_size(f['size']).padLeft(9)}  ${f['name']}');
    }
    return 0;
  }

  static String _size(Object? b) {
    final n = int.tryParse('$b') ?? 0;
    if (n < 1000) return '$n B';
    const u = ['kB', 'MB', 'GB', 'TB'];
    var v = n / 1000;
    var i = 0;
    while (v >= 1000 && i < u.length - 1) {
      v /= 1000;
      i++;
    }
    return '${v.toStringAsFixed(v < 10 ? 1 : 0)} ${u[i]}';
  }

  // ── Fetching ─────────────────────────────────────────────────────────────

  Future<int> _get(TorrentWords w) async {
    await _find(w.x6, key: w.key);
    final at = await _place(w);
    final d = TorrentDownloads.instance;
    // What was broken off here before goes on; what is whole stays.
    final n = await _shelf.answerTo((q) => _shelf.download(q, w.x6, at));
    final files = d.of(w.x6).toList();
    // Another torrent broken off here waits for its own command.
    for (final o in d.all.toList()) {
      if (!o.over && !files.contains(o)) d.pause(o.shaHex);
    }
    final all = files.fold(0, (n, f) => n + f.size);
    final here = (n['here'] as num?)?.toInt() ?? 0;
    _say('${_shelf.nameOf(w.x6)}: ${n['files'] == 0 ? 'all here already' : '${n['files']} file${n['files'] == 1 ? '' : 's'}'}'
        '${here > 0 && n['files'] != 0 ? ', $here here already' : ''}');
    final told = <String>{};
    void look() {
      final have = files.fold(0, (n, f) => n + f.have);
      final speed = files.fold(0, (n, f) => n + f.speed);
      final open = {
        for (final f in files)
          for (final s in f.sources)
            if (s.connected) s.identity.hexHash: s.direct
      };
      final from = open.length;
      final direct = open.values.where((d) => d).length;
      for (final f in files) {
        if (f.state == TorrentState.done && told.add(f.shaHex)) _say(f.file);
      }
      final left = speed > 0 && from > 0 ? Duration(seconds: (all - have) ~/ speed) : null;
      _busy('${all == 0 ? 100 : have * 100 ~/ all}%  ${_size(have)} of ${_size(all)}'
          '${from == 0 ? '  finding sources' : '  ${_size(speed)}/s  from $from${direct == 0 ? '' : ' ($direct direct)'}'}'
          '${left == null ? '' : '  ${left.inHours > 0 ? '${left.inHours} h ' : ''}${left.inMinutes % 60} min ${left.inSeconds % 60} s left'}');
    }

    look();
    final sub = d.changes.listen((_) {
      look();
      if (files.every((f) => f.over)) _poke();
    });
    try {
      while (!_enough.isCompleted && !files.every((f) => f.over)) {
        await Future.any([_woken.future, _enough.future]);
      }
    } finally {
      await sub.cancel();
    }
    look();
    final bad = files.where((f) => f.state == TorrentState.failed).toList();
    for (final f in bad) {
      _say('${f.path}: ${f.error ?? 'failed'}');
    }
    final whole = files.every((f) => f.state == TorrentState.done);
    if (!whole && bad.isEmpty) {
      _say('Stopped. The same command goes on from here.');
      return 130;
    }
    if (bad.isNotEmpty) return 1;
    _sources(files);
    if (w.keep && !_enough.isCompleted) {
      _say('All here. Shared on until Ctrl+C.');
      await _enough.future;
    }
    return 0;
  }

  /// Who gave how much, and over which way.
  void _sources(List<TorrentDownload> files) {
    final by = <String, (int, int)>{};
    for (final f in files) {
      for (final s in f.sources) {
        if (s.bytes == 0) continue;
        final who = f.callOf[s.identity.hexHash] ??
            s.identity.hexHash.substring(0, 8);
        final (b, d) = by[who] ?? (0, 0);
        by[who] = (b + s.bytes, d + s.directBytes);
      }
    }
    for (final e in by.entries) {
      final (b, d) = e.value;
      _say('  from ${e.key}: ${_size(b)}, '
          '${d == 0 ? 'over a hub' : d == b ? 'directly' : '${_size(d)} of it directly'}');
    }
  }

  // ── Sharing ──────────────────────────────────────────────────────────────

  Future<int> _share(String folder) async {
    final at = Directory(folder).absolute.path.replaceAll(RegExp(r'/+$'), '');
    final name = at.split(Platform.pathSeparator).last;
    // The same folder again is the same torrent, looked at anew.
    var x6 = _shelf.sharedFrom(at);
    if (x6 == null) {
      final r = await _shelf.answerTo((q) => _shelf.create(q, name, at));
      x6 = '${r['id']}';
    } else {
      final id = x6;
      await _shelf.answerTo((q) => _shelf.add(q, id, at));
    }
    final id = x6;
    final done = Completer<void>();
    final sub = _shelf.jobChanges.where((j) => j.id == id).listen((j) {
      if (j.state == 'running') {
        _busy('Reading ${j.done} of ${j.files} files, ${_size(j.bytesDone)}');
      } else if (j.state != 'queued' && !done.isCompleted) {
        j.state == 'failed'
            ? done.completeError(StateError(j.error ?? 'the folder could not be read'))
            : done.complete();
      }
    });
    if (_shelf.jobOf(id) == null && !done.isCompleted) done.complete();
    try {
      await Future.any([done.future, _enough.future]);
    } finally {
      await sub.cancel();
    }
    _say('Sharing $name as $id');
    final key = _shelf.publicKeyOf(id);
    _say('Others get it with:');
    _say('  xprs get ${key == null ? id : torrentAddressOf(key)}');
    _say('or in the Torrents of XPRS. Ctrl+C ends it.');
    if (!_enough.isCompleted) await _enough.future;
    return 0;
  }
}
