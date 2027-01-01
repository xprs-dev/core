/*
 * The keeper: the one program that has the torrents of this person on this
 * computer (app/docs/plan-torrents-terminal.md 5). Each command is a thin
 * terminal to it over a socket in their folder; before, each was a station of
 * its own, two of them wrote one store, and closing the terminal ended the
 * download.
 *
 * It is started by the first command that needs it, goes on after the terminal
 * is closed, and ends by itself when nothing is left to do: no command open,
 * nothing on its way, nothing shared on. One at a time: a lock on a file,
 * which the system takes back whatever happens to the process.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../collections/collection_shelf_io.dart';
import '../../collections/torrent_desk_io.dart';
import '../../collections/torrent_downloads_io.dart';
import '../../collections/torrent_twin_io.dart';
import '../../log_service.dart';
import '../../wapps/text/text_wapp.dart';
import '../wapp_shell.dart';
import 'torrent_station_io.dart';
import 'torrent_talk.dart';
import 'xprs_command.dart';
import 'xprs_torrents_io.dart';

/// The Torrents wapp, started for the person of [desk]; what it asks of
/// torrents is answered by the core (hal_collections_io.dart).
typedef TorrentWappMaker = Future<TextWapp> Function(TorrentDesk desk);

class XprsTorrentKeeper {
  XprsTorrentKeeper(this.home,
      {this.version = '', this.wapp, this.linger = const Duration(minutes: 2)});

  /// Starts the Torrents wapp for somebody at a terminal: the program's, which
  /// can run modules. Null: this one cannot.
  final TorrentWappMaker? wapp;

  /// The folder of the station and of the socket; only this person opens it.
  final String home;
  final String version;

  /// How long it stays when nothing is left to do: the next command answers
  /// at once then, where a start takes seconds.
  final Duration linger;

  static String socketOf(String home) => '$home/keeper.sock';
  static String lockOf(String home) => '$home/keeper.lock';
  static String logOf(String home) => '$home/keeper.log';

  /// Held by the program with the window while it is open.
  static String windowOf(String home) => '$home/window.lock';

  /// Is it open? It comes to every keeper that runs, so one waits for it.
  static Future<bool> windowOpen(String home) async {
    final f = File(windowOf(home));
    if (!await f.exists()) return false;
    final r = await f.open(mode: FileMode.append);
    try {
      await r.lock(FileLock.exclusive);
      return false;
    } on FileSystemException {
      return true;
    } finally {
      await r.close();
    }
  }

  /// How many torrents the keeper of [home] had when it ended, so whether there
  /// is anything to start one for; 1 for one that was killed.
  static Future<int> hadIn(String home) async {
    try {
      final says = (await File(lockOf(home)).readAsString()).trim().split(' ');
      return says.contains('ends') ? int.tryParse(says.last) ?? 0 : says.length > 1 ? 1 : 0;
    } on FileSystemException {
      return 0;
    }
  }

  final TorrentTwin _twin = TorrentTwin.instance;

  late final XprsTorrentStation station = XprsTorrentStation(home);
  late final Future<void> _opened;
  final Set<_Command> _commands = {};
  int _running = 0;
  Timer? _idle;
  final Completer<void> _over = Completer<void>();

  /// Until it is over. [tell] gets one line as soon as it is known: `ready`,
  /// `taken` when another one has the torrents, or `no` and what is in the way.
  Future<int> run(void Function(String word) tell) async {
    await Directory(home).create(recursive: true);
    if (!Platform.isWindows) await Process.run('chmod', ['700', home]);
    final lock = await File(lockOf(home)).open(mode: FileMode.append);
    if (!await _mine(lock)) {
      await lock.close();
      tell('taken');
      return 3;
    }
    Future<void> note(String what) async {
      await lock.truncate(0);
      await lock.setPosition(0);
      await lock.writeString('$pid $what\n');
      await lock.flush();
    }

    await note('up');
    final at = socketOf(home);
    if (await FileSystemEntity.type(at) != FileSystemEntityType.notFound) {
      await File(at).delete(); // of one that was killed
    }
    final ServerSocket door;
    try {
      door = await ServerSocket.bind(InternetAddress(at, type: InternetAddressType.unix), 0);
    } on SocketException catch (e) {
      // Not every folder may hold a socket (Android refuses it in some).
      await note('ends');
      await lock.close();
      tell('no ${e.osError?.message ?? e.message}');
      return 1;
    }
    final log = await _logTo(logOf(home));
    _twin.attach();
    if (await windowOpen(home)) _twin.expect();
    _opened = station.open();
    station.wanted = () => !_over.isCompleted && this.work.goesOn;
    door.listen(_came);
    final ends = [
      for (final s in [
        ProcessSignal.sigterm,
        // In Termux it may share the terminal, whose end is not its own.
        if (!Platform.isAndroid) ...[ProcessSignal.sigint, if (!Platform.isWindows) ProcessSignal.sighup],
      ])
        s.watch().listen((_) => _end('told to end'))
    ];
    final work = <StreamSubscription<Object?>>[];
    unawaited(_opened.then((_) {
      _twin
        ..deskFor = ((cwd, home, show) => station.deskFor(cwd, home, show: show))
        ..opened();
      work
        ..add(TorrentDownloads.instance.changes
            .where((d) => d.over || d.state == TorrentState.paused)
            .listen((_) => _look()))
        ..add(XprsCollectionShelf.instance.jobChanges.listen((_) => _look()));
      // What was on its way or shared goes on with no command asking.
      if (!this.work.none) unawaited(station.online());
      _look();
    }).catchError((Object e, StackTrace s) {
      LogService.instance.add('keeper: not started: $e\n$s');
      _broken = '$e';
      _end('not started');
    }));
    tell('ready');
    await _over.future;
    // From here a new one may be started: it waits until this one is gone.
    await note('ends ${{
      for (final r in XprsCollectionShelf.instance.list()) if (r.role != 'looked') r.id,
      for (final d in TorrentDownloads.instance.all) if (!d.hosted) d.x6,
    }.length}');
    await door.close();
    try {
      await File(at).delete();
    } on FileSystemException {
      // Closing took it.
    }
    for (final c in _commands.toList()) {
      await c.end();
    }
    for (final s in [...ends, ...work]) {
      await s.cancel();
    }
    _idle?.cancel();
    try {
      await _opened;
      await station.close();
    } catch (e) {
      LogService.instance.add('keeper: not closed: $e');
    }
    LogService.instance.onLine = null;
    await log?.close();
    await lock.close();
    return _broken == null ? 0 : 1;
  }

  String? _broken;

  /// The lock, now or when the one before is gone.
  static Future<bool> _mine(RandomAccessFile lock) async {
    try {
      await lock.lock(FileLock.exclusive);
      return true;
    } on FileSystemException {
      // Another one has it.
    }
    final says = await File(lock.path).readAsString();
    if (!says.contains('ends')) return false;
    try {
      await lock.lock(FileLock.blockingExclusive).timeout(const Duration(seconds: 25));
      return true;
    } on Object {
      return false;
    }
  }

  /// The log of the last run and this one, for a fault nobody saw.
  Future<IOSink?> _logTo(String path) async {
    try {
      final f = File(path);
      if (await f.exists() && await f.length() > 1 << 20) await f.rename('$path.old');
      final out = f.openWrite(mode: FileMode.append);
      unawaited(out.done.catchError((_) => null));
      var bytes = 0;
      LogService.instance.onLine = (l) {
        // A fault that repeats does not fill the disk.
        if ((bytes += l.length) < 4 << 20) {
          out.writeln('${DateTime.now().toIso8601String().substring(0, 19)} $l');
        }
        for (final c in _commands) {
          if (c.log) c.send({'log': l});
        }
      };
      return out;
    } on FileSystemException {
      return null;
    }
  }

  // ── When it ends ─────────────────────────────────────────────────────────

  KeeperWork get work => (
        commands: _commands.length + _running,
        loading: [
          for (final d in TorrentDownloads.instance.all)
            if (!d.hosted && !d.over && d.state != TorrentState.paused) d
        ].length,
        // What was offered to somebody is read from here when they take it.
        kept: station.on.length + XprsCollectionShelf.instance.sentWaiting,
        reading: XprsCollectionShelf.instance.jobs.length,
        gives: station.givesRoom,
      );

  void _look() {
    if (_over.isCompleted) return;
    if (!work.none) {
      _idle?.cancel();
      _idle = null;
      return;
    }
    _idle ??= Timer(linger, () {
      _idle = null;
      if (work.none) _end('nothing left to do');
    });
  }

  void _end(String why) {
    if (_over.isCompleted) return;
    LogService.instance.add('keeper: ends, $why');
    _over.complete();
  }

  // ── Commands ─────────────────────────────────────────────────────────────

  void _came(Socket s) {
    final c = _Command(s);
    _commands.add(c);
    _idle?.cancel();
    _idle = null;
    // A terminal that is gone is told by its end, not by a write.
    s.done.catchError((_) {});
    keeperLines(s).listen((m) => unawaited(_asked(c, m)),
        onError: (Object _) {}, onDone: () => _gone(c), cancelOnError: false);
  }

  void _gone(_Command c) {
    if (c.window) {
      station.inWindow = _twin.count;
      _twin.gone();
    }
    c.now?.left();
    if (!c._gone.isCompleted) c._gone.complete();
    if (!_commands.remove(c)) return;
    unawaited(c.end());
    unawaited(_opened.then((_) => _look(), onError: (_) {}));
  }

  Future<void> _asked(_Command c, Map<String, Object?> m) async {
    if (c.window) return _twin.said(m);
    if (m['hello'] != null) {
      return c.send({
        'hello': kKeeperTalk,
        'version': version,
        'others': _commands.length - 1 + _running,
      });
    }
    if (m['key'] case final String k) return c.shell?.feed(base64Decode(k));
    if (m['size'] case [final int cols, final int rows]) return c.shell?.resize(cols, rows);
    if (m['shown'] case final int n) return c.shown(n, '${m['why'] ?? ''}');
    switch (m['do']) {
      case 'shell':
        await _work(c, () => _shell(c, m));
      case 'enough':
        c.now?.enough();
      case 'window':
        if (_twin.linked) return c.send({'exit': 1});
        c.window = true;
        c.send({'window': true});
        _twin.link(c.send);
      case 'leave':
        _end('a newer version takes over');
      case 'stop':
        await _opened;
        final w = work;
        c
          ..say(!w.goesOn
              ? 'Nothing was on its way or shared.'
              : 'Stopped. ${[
                  if (w.loading > 0) '${w.loading} file${w.loading == 1 ? '' : 's'} still to load',
                  if (w.kept > 0) '${w.kept} torrent${w.kept == 1 ? '' : 's'} shared',
                  if (w.gives) 'room for the torrents of others',
                  'which goes on with the next torrents command.',
                ].join(', ')}')
          ..send({'exit': 0});
        _end('told to stop');
      case 'folder':
        await _work(c, () => _folder(c, m));
      case 'words':
        c.log = m['log'] == true;
        final w = TorrentWords.parse([for (final a in (m['args'] as List? ?? const [])) '$a']);
        await _work(c, () async {
          if (w.error.isNotEmpty) {
            c.err('xprs: ${w.error}');
            return 2;
          }
          return XprsTorrents(station, c, c.now = TorrentRun(),
              cwd: '${m['cwd'] ?? '/'}', home: '${m['home'] ?? '/'}').run(w);
        });
    }
  }

  /// One command at work: what goes wrong in it is told to whoever typed it.
  Future<void> _work(_Command c, Future<int> Function() what) async {
    _running++;
    var code = 1;
    try {
      await _opened;
      code = await what();
    } catch (e, s) {
      LogService.instance.add('keeper: $e\n$s');
      c.err('xprs: ${torrentDiskFault(e)}');
    } finally {
      _running--;
      c
        ..now = null
        ..send({'exit': code});
      _look();
    }
  }

  /// The wapp in the terminal of [c], until the person leaves; with a `line`
  /// that alone.
  Future<int> _shell(_Command c, Map<String, Object?> m) async {
    final make = wapp;
    if (make == null) throw StateError('this program cannot run wapps');
    final desk = station.deskFor('${m['cwd'] ?? '/'}', '${m['home'] ?? '/'}', show: c.show);
    final over = Completer<void>();
    void leave() {
      if (!over.isCompleted) over.complete();
    }

    final sh = c.shell = WappShell(() => make(desk),
        name: 'torrents',
        out: (t) => c.send({'out': t}),
        exit: leave,
        leave: m['back'] == true ? leave : null,
        cols: m['cols'] is int ? m['cols'] as int : 80,
        rows: m['rows'] is int ? m['rows'] as int : 24,
        color: m['color'] == true);
    // To the network while they look at what is here.
    unawaited(station.online());
    unawaited(c.gone.then((_) => leave()));
    try {
      final line = '${m['line'] ?? ''}'.trim();
      final more = !_twin.linked && station.inWindow > 0
          ? 'Torrents of the XPRS window (${station.inWindow}) are listed here while it is open.'
          : '';
      if (line.isNotEmpty) {
        await Future.any([sh.once(line), over.future]);
        if (more.isNotEmpty && const {'ls', 'list'}.contains(line)) c.err(more);
        return sh.failed ? 1 : 0;
      }
      if (more.isNotEmpty) c.say(more);
      await sh.start();
      await over.future;
      return 0;
    } finally {
      c.shell = null;
      sh.close();
    }
  }

  /// Where torrents are kept: told, chosen, or moved.
  Future<int> _folder(_Command c, Map<String, Object?> m) async {
    final r = await station.place(
        to: '${m['to'] ?? ''}',
        move: m['move'] as bool?,
        each: (n) => c.busy('Moving, $n left'));
    c.send(r);
    final left = r['left'] as List? ?? const [];
    for (final f in left) {
      c.err('Not moved: $f');
    }
    return left.isEmpty ? 0 : 1;
  }
}

/// A terminal at the other end of the socket.
class _Command implements TorrentScreen {
  _Command(this._s);
  final Socket _s;
  bool log = false;

  /// It is the program with the window, not a terminal.
  bool window = false;
  bool _ended = false;
  TorrentRun? now;
  WappShell? shell;
  final Completer<void> _gone = Completer<void>();
  Future<void> get gone => _gone.future;

  // ── Shown by a program at the terminal: this one has no screen ──
  final Map<int, Completer<String>> _shows = {};
  int _n = 0;
  Future<String> show(String what, {String type = ''}) {
    final n = ++_n;
    final c = _shows[n] = Completer<String>();
    send({'show': what, if (type.isNotEmpty) 'type': type, 'n': n});
    return Future.any([c.future, gone.then((_) => 'The terminal is gone')])
        .timeout(const Duration(seconds: 30), onTimeout: () => 'No program answered')
        .whenComplete(() => _shows.remove(n));
  }

  void shown(int n, String why) => _shows[n]?.complete(why);

  void send(Map<String, Object?> m) {
    if (_ended) return;
    try {
      _s.write(keeperSays(m));
    } catch (_) {
      _ended = true; // its end is on the way
    }
  }

  @override
  void say(String text) => send({'say': text});
  @override
  void busy(String text) => send({'busy': text});
  @override
  void err(String text) => send({'err': text});

  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    try {
      await _s.flush();
      await _s.close();
    } catch (_) {/* gone */}
    _s.destroy();
  }
}
