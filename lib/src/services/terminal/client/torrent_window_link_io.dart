/*
 * The program with the window joins the keeper of the `xprs` command, so that
 * both show one list (collections/torrent_twin_io.dart). It joins the one that
 * runs, starts one when the command has torrents, and joins any that is started
 * later: its socket appears in a folder that is watched. Without one the window
 * is as it was.
 */
import 'dart:async';
import 'dart:io';

import '../../collections/torrent_twin_io.dart';
import '../../log_service.dart';
import 'torrent_keeper_client_io.dart';
import 'torrent_keeper_io.dart';

class TorrentWindowLink {
  /// [home]: the folder of the command; [program]: what starts it (empty: it did
  /// not come with this one).
  TorrentWindowLink(this.home, {this.version = '', this.program = const [], TorrentTwin? twin})
      : _twin = twin ?? TorrentTwin.instance;

  final String home, version;
  final List<String> program;
  final TorrentTwin _twin;

  RandomAccessFile? _lock;
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _again;
  bool _closed = false;

  /// Before the torrents of this program are read; it does not wait for the
  /// answer, the downloads do ([TorrentTwin.expect]).
  void start() {
    _twin
      ..window = true
      ..attach()
      ..expect();
    unawaited(_start().catchError((Object e) {
      LogService.instance.add('torrents: not joined with the xprs command: $e');
    }).whenComplete(_twin.settle));
  }

  Future<void> _start() async {
    await Directory(home).create(recursive: true);
    if (!Platform.isWindows) await Process.run('chmod', ['700', home]);
    final lock = await File(XprsTorrentKeeper.windowOf(home)).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } on FileSystemException {
      await lock.close();
      return; // another window has it
    }
    _lock = lock;
    _watch = Directory(home).watch(events: FileSystemEvent.create).listen((e) {
      if (e.path == XprsTorrentKeeper.socketOf(home)) unawaited(_join());
    });
    if (await _join()) return;
    // None runs, so nothing of it is on its way: the downloads need not wait.
    _twin.settle();
    if (program.isNotEmpty && await XprsTorrentKeeper.hadIn(home) > 0) await _join(start: true);
  }

  Future<bool>? _joining;
  Future<bool> _join({bool start = false, int tries = 5}) =>
      _joining ??= _joinNow(start, tries).whenComplete(() => _joining = null);

  Future<bool> _joinNow(bool start, int tries) async {
    if (_closed || _twin.linked) return true;
    final early = <Map<String, Object?>>[];
    try {
      final k = await XprsTorrentCommand(home,
              version: version, program: program.isEmpty ? null : program)
          .window((m) => _twin.linked ? _twin.said(m) : early.add(m), start: start);
      if (k == null) {
        // Its socket is there a moment before it answers.
        if (!start && tries > 0 && !_closed && await _socketThere()) {
          _again?.cancel();
          _again = Timer(const Duration(seconds: 1), () => unawaited(_join(tries: tries - 1)));
        }
        return false;
      }
      _twin.link(k.send);
      early.forEach(_twin.said);
      LogService.instance.add('torrents: joined with the xprs command');
      unawaited(k.gone.then((_) {
        LogService.instance.add('torrents: the xprs command has ended');
        _twin.gone();
      }));
      return true;
    } catch (e) {
      LogService.instance.add('torrents: not joined with the xprs command: $e');
      return false;
    }
  }

  Future<bool> _socketThere() async =>
      await FileSystemEntity.type(XprsTorrentKeeper.socketOf(home)) != FileSystemEntityType.notFound;

  Future<void> close() async {
    _closed = true;
    _again?.cancel();
    await _watch?.cancel();
    await _lock?.close();
  }
}
