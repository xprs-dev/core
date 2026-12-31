/*
 * Torrents from a command line: `xprs files`, `xprs get`, `xprs share`.
 *
 * The same engine as the program with a window (collections/): a torrent is
 * asked for by its callsign, the archives say who has it, and the files come
 * over Reticulum from all of them, directly where there is a way. This is one
 * command, on the station of this process (torrent_station_io.dart); what it
 * says goes to whoever typed it ([TorrentScreen]), here or over a socket.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../../../platform/off_thread.dart';
import '../../collections/collection_ref.dart';
import '../../collections/collection_shelf_io.dart';
import '../../collections/torrent_desk_io.dart';
import '../../collections/torrent_downloads_io.dart';
import '../../collections/torrent_picture.dart';
import '../../collections/torrent_search_io.dart';
import '../../collections/torrent_twin_io.dart';
import '../../reticulum/rns_service.dart';
import 'torrent_station_io.dart';
import 'torrent_talk.dart';
import 'xprs_command.dart';

class XprsTorrents {
  XprsTorrents(this.station, this._to, this.now, {String? cwd, String? home})
      : desk = station.deskFor(
            cwd ?? Directory.current.path, home ?? Platform.environment['HOME'] ?? '/');

  final XprsTorrentStation station;
  final TorrentScreen _to;
  final TorrentRun now;

  /// The torrents as the person has them who typed this, where they are.
  final TorrentDesk desk;

  /// Runs the words; the exit code of the command.
  Future<int> run(TorrentWords w) async {
    final folder = w.folder.isEmpty ? '' : desk.pathOf(w.folder);
    if (w.verb == 'share' && !await Directory(folder).exists()) {
      _to.err('xprs: ${w.folder} is not a folder on this computer.');
      return 1;
    }
    try {
      _to.busy('Connecting');
      if (!await station.online()) {
        _to.err('xprs: no Reticulum hub answers. Is this computer online?');
        return 2;
      }
      return await switch (w.verb) {
        'share' => _share(folder),
        'files' => _files(w),
        'find' => _look(w.path),
        _ => _get(w, folder),
      };
    } on StateError catch (e) {
      _to.err('xprs: ${e.message}.');
      return 1;
    } on FileSystemException catch (e) {
      _to.err('xprs: ${e.path ?? folder}: ${torrentDiskFault(e)}.');
      return 1;
    }
  }

  // ── What is in it ────────────────────────────────────────────────────────

  final XprsCollectionShelf _shelf = XprsCollectionShelf.instance;

  /// [news]: how long the holders have to say what is new in one whose list is
  /// here already.
  Future<bool> _find(TorrentWords w, {Duration? news}) {
    _to.busy('Looking for ${w.x6}');
    return desk.look(w.x6, key: w.key, until: now.whenEnough, news: news);
  }

  /// The program with the window, which may have the torrent: then it is asked.
  final TorrentTwin _twin = TorrentTwin.instance;

  /// The place in a torrent of the window that was asked for.
  Future<String> _placeThere(TorrentWords w) async {
    if (w.path.isNotEmpty) return w.path;
    final r = await _twin.ask({
      'op': 'look',
      'ref': TorrentTwin.refOf(w.x6, key: w.key, names: w.names, version: w.version),
    }, desk: desk);
    return '${r['path'] ?? ''}';
  }

  void _notFresh() => _to.say('Nobody who has it answered just now, so this is '
      'what was known before.');

  Completer<void> _woken = Completer<void>();
  void _poke() {
    final c = _woken;
    _woken = Completer<void>();
    c.complete();
  }

  /// The path in the torrent that was asked for.
  Future<String> _place(TorrentWords w) async => w.path.isNotEmpty
      ? w.path
      : await desk.placeIn(w.x6, names: w.names, version: w.version);

  /// Torrents and files by words, at the archives; each line ends with the
  /// address `get` takes.
  Future<int> _look(String q) async {
    // A picture or a file of this computer: who has it, and what looks like it.
    final file = File(desk.pathOf(q));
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
    _to.busy(what);
    // Just started: a moment until the archives can be reached.
    var last = const <TorrentFound>[];
    var r = (asked: 0, answered: 0, silent: const <String>[]);
    for (var i = 0; i < 3 && r.answered == 0 && !now.isEnough; i++) {
      r = await TorrentFinder.instance.find(q, (all) => last = all);
      // Just connected, the archives are not known yet: asked again as soon
      // as somebody is heard, for a while.
      final until = DateTime.now().add(const Duration(seconds: 30));
      final rns = RnsService.instance;
      while (r.answered == 0 && !now.isEnough && DateTime.now().isBefore(until)) {
        await Future.any<void>([
          rns.peerLearned.first.then((_) {}),
          rns.relayPeerFound.first.then((_) {}),
          now.whenEnough,
        ]).timeout(const Duration(seconds: 5), onTimeout: () {});
        r = await TorrentFinder.instance.find(q, (all) => last = all);
      }
    }
    for (final f in last) {
      _to.say(f.path.isEmpty
          ? '${keeperSize(f.bytes).padLeft(9)}  ${f.name}/  (${f.files} files)\n             ${f.address}'
          : '${keeperSize(f.size).padLeft(9)}  ${f.path}  in ${f.name}\n             ${f.address}');
    }
    if (last.isEmpty) {
      _to.say(r.answered == 0
          ? 'No archive answered.'
          : 'Nothing found. ${r.answered} of ${r.asked} archives answered.');
      return 1;
    }
    return 0;
  }

  Future<int> _files(TorrentWords w) async {
    final there = _twin.theirs(w.x6);
    if (!there && !await _find(w)) _notFresh();
    final at = there ? await _placeThere(w) : await _place(w);
    final l = there
        ? await _twin.ask({'op': 'level', 'id': w.x6, 'path': at}, desk: desk)
        : await _shelf.answerTo((q) => _shelf.browse(q, w.x6, at));
    final name = there ? _twin.nameOf(w.x6) : _shelf.nameOf(w.x6);
    _to.say('$name  (${w.x6}${at.isEmpty ? '' : '/$at'})');
    final key = there ? null : _shelf.publicKeyOf(w.x6);
    if (key != null) _to.say(torrentAddressOf(key));
    if (there) {
      final r = await _twin.ask({'op': 'reference', 'id': w.x6, 'path': ''}, desk: desk);
      if (r['address'] case final a?) _to.say('$a');
    }
    for (final f in (l['folders'] as List? ?? const [])) {
      if (f is! Map) continue;
      _to.say('${keeperSize(f['bytes'] ?? f['size']).padLeft(9)}  ${f['name']}/'
          '${f['files'] == null ? '' : '  (${f['files']} files)'}');
    }
    for (final f in (l['files'] as List? ?? const [])) {
      if (f is Map) _to.say('${keeperSize(f['size']).padLeft(9)}  ${f['name']}');
    }
    return 0;
  }

  // ── Fetching ─────────────────────────────────────────────────────────────

  Future<int> _get(TorrentWords w, String folder) async {
    final there = _twin.theirs(w.x6);
    // Its files are asked for in a moment, and that wakes a phone asleep
    // (XprsKnock); waiting for the phone here first would be for nothing.
    final fresh = there || await _find(w, news: const Duration(seconds: 5));
    final at = there ? await _placeThere(w) : await _place(w);
    // Said to the archives with the first bytes that come.
    if (w.keep && !there) station.share(w.x6, true);
    final d = TorrentDownloads.instance;
    // What was broken off here before goes on; what is whole stays.
    final n = there
        ? await _twin.ask({'op': 'fetch', 'id': w.x6, 'path': at, 'to': folder}, desk: desk)
        : await desk.fetch(w.x6, at, to: folder);
    if (there) _to.say('The XPRS window has this torrent and loads it.');
    final files = there ? _twin.filesOf(w.x6, at) : desk.filesOf(w.x6, at);
    final all = files.fold(0, (n, f) => n + f.size);
    final here = (n['here'] as num?)?.toInt() ?? 0;
    final lies = {for (final f in files) f.under};
    _to.say('${there ? _twin.nameOf(w.x6) : _shelf.nameOf(w.x6)}: ${n['files'] == 0 ? 'all here already' : '${n['files']} file${n['files'] == 1 ? '' : 's'}'}'
        '${here > 0 && n['files'] != 0 ? ', $here here already' : ''}'
        '${lies.isEmpty ? '' : ', in ${lies.join(' and ')}'}');
    if (!fresh) _notFresh();
    for (final at in lies) {
      if (await Directory(at).exists()) continue;
      throw StateError('the folder $at is not there. Is its disk away? '
          'Nothing was put anywhere else');
    }
    final told = <String>{for (final f in files) if (f.over) f.shaHex};
    // One that the window has taken over meanwhile moves there.
    TorrentDownload moving(TorrentDownload f) => there || f.over ? f : _twin.load(f.shaHex) ?? f;
    bool rests(TorrentDownload f) => f.over || moving(f).state == TorrentState.paused;
    void look() {
      final have = files.fold(0, (n, f) => n + moving(f).have);
      final speed = files.fold(0, (n, f) => n + moving(f).speed);
      final open = {for (final f in files) ...moving(f).givers};
      final from = open.length;
      final direct = open.values.where((d) => d).length;
      for (final f in files) {
        if (f.state == TorrentState.done && told.add(f.shaHex)) _to.say(f.file);
      }
      // Nobody gives now: what the holders said, the best of it.
      final waits = [for (final f in files) if (!rests(f)) ?moving(f).waits]
        ..sort((a, b) => a.why.index - b.why.index);
      final looks = waits.isEmpty ? 'finding sources' : torrentWaitWords(waits.first.why, waits.first.who);
      final left = speed > 0 && from > 0 ? Duration(seconds: (all - have) ~/ speed) : null;
      _to.busy('${all == 0 ? 100 : have * 100 ~/ all}%  ${keeperSize(have)} of ${keeperSize(all)}'
          '${from == 0 || (speed == 0 && waits.isNotEmpty) ? (have >= all ? '' : '  $looks') : '  ${keeperSize(speed)}/s  from $from${direct == 0 ? '' : ' ($direct direct)'}'}'
          '${left == null ? '' : '  ${left.inHours > 0 ? '${left.inHours} h ' : ''}${left.inMinutes % 60} min ${left.inSeconds % 60} s left'}');
    }

    look();
    void moved(TorrentDownload _) {
      look();
      if (files.every(rests)) _poke();
    }

    final subs = [_twin.changes.listen(moved), if (!there) d.changes.listen(moved)];
    try {
      // Paused from somewhere else: this command waits for it no more.
      while (!now.isEnough && !now.isLeft &&
          !files.every(rests)) {
        await Future.any([_woken.future, now.whenEnough, now.whenLeft, if (there) _twin.whenGone]);
        if (there && !_twin.linked) {
          throw StateError('the XPRS window that loads this was closed. The same command '
              'loads it here');
        }
      }
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
    if (now.isLeft) return 0; // the downloads go on by themselves
    final gone = [
      for (final f in files)
        if ((there ? _twin.load(f.shaHex) : d.byHash(f.shaHex)) == null) f
    ];
    for (final f in gone) {
      _to.say('${f.path} is not in the torrent any more.');
      files.remove(f);
    }
    look();
    final bad = files.where((f) => f.state == TorrentState.failed).toList();
    for (final f in bad) {
      _to.say('${f.path}: ${f.error ?? 'failed'}');
    }
    if (bad.isEmpty && !files.every((f) => f.state == TorrentState.done)) {
      for (final f in files) {
        // In the window too, when it loads this one.
        if (_twin.route({'op': 'download_pause', 'sha': f.shaHex}, desk) == null) d.pause(f.shaHex);
      }
      if (w.keep && !there) station.share(w.x6, false);
      _to.say('Stopped. The same command goes on from here.');
      return 130;
    }
    if (bad.isNotEmpty) return 1;
    _sources(files);
    if (w.keep && !there && !now.isEnough) {
      _to.say('All here. Shared on until Ctrl+C, also when this terminal is closed.');
      await Future.any([now.whenEnough, now.whenLeft]);
      if (now.isEnough) station.share(w.x6, false);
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
      _to.say('  from ${e.key}: ${keeperSize(b)}, '
          '${d == 0 ? 'over a hub' : d == b ? 'directly' : '${keeperSize(d)} of it directly'}');
    }
  }

  // ── Sharing ──────────────────────────────────────────────────────────────

  Future<int> _share(String folder) async {
    final made = await desk.give(folder);
    final id = '${made['id']}', name = '${made['name']}';
    final done = Completer<void>();
    final sub = _shelf.jobChanges.where((j) => j.id == id).listen((j) {
      if (j.state == 'running') {
        _to.busy('Reading ${j.done} of ${j.files} files, ${keeperSize(j.bytesDone)}');
      } else if (j.state != 'queued' && !done.isCompleted) {
        j.state == 'failed'
            ? done.completeError(StateError(j.error ?? 'the folder could not be read'))
            : done.complete();
      }
    });
    if (_shelf.jobOf(id) == null && !done.isCompleted) done.complete();
    try {
      await Future.any([done.future, now.whenEnough]);
    } finally {
      await sub.cancel();
    }
    _to.say('Sharing $name as $id');
    final key = _shelf.publicKeyOf(id);
    _to.say('Others get it with:');
    _to.say('  xprs get ${key == null ? id : torrentAddressOf(key)}');
    _to.say('or in the Torrents of XPRS. Ctrl+C ends it; it goes on when only this');
    _to.say('terminal is closed.');
    if (!now.isEnough) await Future.any([now.whenEnough, now.whenLeft]);
    if (now.isEnough) station.share(id, false);
    return 0;
  }
}
