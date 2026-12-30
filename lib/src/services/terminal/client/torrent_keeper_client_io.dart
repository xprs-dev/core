/*
 * The other end of the keeper (torrent_keeper_io.dart): a command that was
 * typed. It finds the keeper of this person or starts it, hands it the words
 * and shows what it says. Where no keeper can be started (a disk without
 * sockets, a path too long for one) the command is a station of its own for as
 * long as it runs, as all of them were before.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../util/this_program_io.dart';
import '../../../util/typed_path.dart';
import '../../log_service.dart';
import 'torrent_keeper_io.dart';
import 'torrent_programs_io.dart';
import 'torrent_station_io.dart';
import 'torrent_talk.dart';
import 'xprs_command.dart';
import 'xprs_self_update_io.dart' show XprsUpdate;
import 'xprs_torrents_io.dart';

class XprsTorrentCommand {
  XprsTorrentCommand(this.home,
      {this.version = '',
      String name = 'xprs',
      List<String>? program,
      IOSink? out,
      IOSink? err,
      Stream<List<int>>? input,
      this.verbose = false})
      : _program = program ?? ThisProgram.now.command,
        _in = input ?? stdin,
        _screen = TerminalTorrentScreen(out ?? stdout, err ?? stderr, name);

  final String home, version;

  /// What was typed to get here: `xprs`, or `xprs-server`.
  String get _name => _screen.name;

  /// What starts this program again.
  final List<String> _program;
  final Stream<List<int>> _in;
  final TerminalTorrentScreen _screen;
  final bool verbose;

  /// The address of a socket is a short one, in every system.
  bool get _mayKeep =>
      !Platform.isWindows && utf8.encode(XprsTorrentKeeper.socketOf(home)).length < 100;

  /// `get`, `find`, `files`, `share`, as [args]; [w] is what they mean.
  Future<int> run(List<String> args, TorrentWords w) => _with((k) async {
        if (w.verb == 'get' && w.folder.isEmpty && !await _hasFolder(k)) return 130;
        return k.ask({
          'do': 'words',
          'args': args,
          'cwd': Directory.current.path,
          'home': Platform.environment['HOME'] ?? '/',
          if (verbose) 'log': true,
        });
      }, () async => _alone(w));

  /// Tells the folder of the torrents, or makes it [to].
  Future<int> folder(String to) => _with((k) async {
        final now = await k.of({'do': 'folder'});
        final was = '${now['folder'] ?? ''}';
        if (to.isEmpty) {
          _screen.say(was.isEmpty
              ? 'No folder was chosen yet. Suggested: ${now['suggested']}'
              : 'Torrents are kept in $was');
          return 0;
        }
        return _choose(k, _full(to));
      }, () async {
        _screen.err('$_name: no background program can be started here$_why.');
        return 1;
      });

  /// The Torrents wapp in this terminal, or one [line] of it. [keys]: is given
  /// where what is typed goes; [resized]: the terminal has another size. [back]:
  /// it was opened from somewhere, `cd ..` out of it goes back there, and 0 says
  /// that they did.
  Future<int> shell(
          {String line = '',
          bool back = false,
          required void Function(void Function(List<int> bytes)? to) keys,
          Stream<Object?>? resized}) =>
      _with((k) async {
        final o = _screen._out;
        final term = o is Stdout && o.hasTerminal ? o : null;
        final sizes = resized?.listen((_) {
          if (term != null) k.send({'size': [term.terminalColumns, term.terminalLines]});
        });
        keys((b) => k.send({'key': base64Encode(b)}));
        try {
          _screen.clear();
          return await k.ask({
            'do': 'shell',
            'cwd': Directory.current.path,
            'home': Platform.environment['HOME'] ?? '/',
            'cols': term?.terminalColumns ?? 80,
            'rows': term?.terminalLines ?? 24,
            'color': term != null,
            if (line.isNotEmpty) 'line': line,
            if (back) 'back': true,
          });
        } finally {
          keys(null);
          await sizes?.cancel();
        }
      }, () async {
        _screen.err('$_name: no background program can be started here$_why.');
        return 1;
      }, signals: false);

  /// Started with the computer: told ([on] null), or changed.
  Future<int> start(bool? on) async {
    final s = TorrentStart(home, _program);
    _screen.say(on == null ? s.now : await s.set(on));
    return 0;
  }

  /// Ends the keeper; what it was doing goes on with the next command.
  Future<int> stop() async {
    final k = await _dial();
    if (k == null) {
      _screen.say('Nothing was on its way or shared.');
      return 0;
    }
    try {
      return await k.ask({'do': 'stop'}, within: const Duration(seconds: 20));
    } on TimeoutException {
      final id = await _pid();
      if (id != null) Process.killPid(id, ProcessSignal.sigkill);
      _screen.say('Stopped: it did not answer.');
      return 0;
    } finally {
      await k.close();
    }
  }

  String _full(String typed) => typedPath(typed,
      home: Platform.environment['HOME'] ?? '/', cwd: Directory.current.path);

  // ── The folder, asked once ───────────────────────────────────────────────

  Future<bool> _hasFolder(_Keeper k) async {
    final now = await k.of({'do': 'folder'});
    if ('${now['folder'] ?? ''}'.isNotEmpty) return true;
    final suggested = '${now['suggested']}';
    if (!_typed) {
      _screen.say('Torrents are kept in $suggested. '
          'Another place: $_name torrents folder DIR');
      return await _choose(k, suggested) == 0;
    }
    _screen.say('Where should torrents be kept?');
    final a = await _line('Folder [$suggested]: ');
    if (a == null) return false;
    return await _choose(k, a.trim().isEmpty ? suggested : _full(a)) == 0;
  }

  Future<int> _choose(_Keeper k, String to) async {
    final r = await k.of({'do': 'folder', 'to': to});
    if (r['exit'] != 0) return 1;
    if (r['move'] == null) {
      _screen.say('Torrents are kept in $to');
      return 0;
    }
    final n = r['move'], from = r['from'];
    final what = '$n file${n == 1 ? '' : 's'} (${keeperSize(r['bytes'])})';
    // Nothing to read an answer from: nothing is moved.
    final a = await _line('Move $what from $from there? (yes/no) ');
    if (a == null) {
      _screen.say('');
      if (_typed) return 130;
    }
    if (a == null || !const ['yes', 'y'].contains(a.trim().toLowerCase())) {
      _screen.say('Torrents are kept in $to. What is in $from stays there');
      return 0;
    }
    final code = await k.ask({'do': 'folder', 'to': to, 'move': true});
    if (code == 0) _screen.say('Torrents are kept in $to');
    return code;
  }

  /// Is somebody at a keyboard? /dev/null calls itself a terminal too, and has
  /// no echo to tell of.
  bool get _typed {
    if (!identical(_in, stdin)) return true;
    try {
      stdin.echoMode;
      return stdin.hasTerminal;
    } on StdinException {
      return false;
    }
  }

  late final StreamIterator<String> _lines = StreamIterator(
      _in.transform(utf8.decoder).transform(const LineSplitter()));

  /// What is typed after [question]; null: the input ended.
  Future<String?> _line(String question) async {
    _screen.ask(question);
    return await _lines.moveNext() ? _lines.current : null;
  }

  // ── The program with the window ──────────────────────────────────────────

  /// Joins the keeper for the program with the window: what it says goes to
  /// [said], from the first word on. [start]: one is started when none runs.
  /// Null: there is none.
  Future<({void Function(Map<String, Object?> m) send, Future<void> gone})?> window(
      void Function(Map<String, Object?> m) said, {bool start = false}) async {
    if (!_mayKeep) return null;
    var may = start;
    for (var i = 0; i < 3; i++) {
      var k = await _dial() ?? (may ? await _start() : null);
      if (k == null) return null;
      may = true; // one ran: an older one that leaves is replaced
      k = await _agrees(k);
      if (k == null) continue;
      k.hears = said;
      if ((await k.of({'do': 'window'}))['window'] != true) {
        await k.close();
        return null;
      }
      return (send: k.send, gone: k.gone);
    }
    return null;
  }

  // ── The keeper, found or started ─────────────────────────────────────────

  Future<int> _with(Future<int> Function(_Keeper) go, Future<int> Function() alone,
      {bool signals = true}) async {
    _Keeper? k;
    if (_mayKeep) {
      if (signals || _screen._tty) _screen.busy('Connecting');
      for (var i = 0; k == null && i < 3; i++) {
        k = await _dial() ?? await _start();
        if (k == null) break;
        k = await _agrees(k);
      }
    }
    if (k == null) return alone();
    final keeper = k;
    var asked = 0;
    final ctrlC = !signals ? null : ProcessSignal.sigint.watch().listen((_) {
      // Once: what was asked for ends. Again: only this terminal leaves.
      if (++asked == 1 && keeper.busy) {
        keeper.send({'do': 'enough'});
      } else {
        unawaited(keeper.close());
      }
    });
    try {
      return await go(keeper);
    } finally {
      _screen.clear();
      await ctrlC?.cancel();
      await keeper.close();
    }
  }

  Future<_Keeper?> _dial() async {
    try {
      final s = await Socket.connect(
          InternetAddress(XprsTorrentKeeper.socketOf(home), type: InternetAddressType.unix), 0,
          timeout: const Duration(seconds: 5));
      return _Keeper(s, _screen);
    } on SocketException {
      return null;
    }
  }

  /// [k] when it is one to talk to; null when it left for a newer version.
  Future<_Keeper?> _agrees(_Keeper k) async {
    final Map<String, Object?> r;
    try {
      r = await k.hello(version);
    } on TimeoutException {
      await k.close();
      throw StateError('the background program does not answer. '
          '$_name torrents stop ends it');
    }
    if (r.isEmpty) return null; // it was just ending
    final his = '${r['version'] ?? ''}';
    final older = version.isNotEmpty && his.isNotEmpty && XprsUpdate.newer(version, his);
    if (r['hello'] == kKeeperTalk && !(older && r['others'] == 0)) return k;
    if (!older && r['hello'] != kKeeperTalk) {
      await k.close();
      throw StateError('a newer version of this program has your torrents. '
          'Use that one, or end it with its torrents stop');
    }
    k.send({'do': 'leave'});
    await k.gone;
    return null;
  }

  /// A session of its own by hand: in Termux a detached start ends in a crash of
  /// the Dart runtime (2026-12-29, 3.14.5).
  static const String _apart = 'trap "" HUP INT QUIT; '
      'command -v setsid >/dev/null && exec setsid "\$@"; exec "\$@"';

  /// What is in the way of a keeper, as the end of a sentence.
  String _why = '';

  Future<_Keeper?> _start() async {
    final Process p;
    try {
      await Directory(home).create(recursive: true);
      final what = [..._program, 'torrents', '--keeper'];
      p = Platform.isAndroid
          ? await Process.start('sh', ['-c', _apart, 'sh', ...what], workingDirectory: home)
          : await Process.start(what.first, what.sublist(1),
              workingDirectory: home, mode: ProcessStartMode.detachedWithStdio);
      unawaited(p.stderr.drain<void>());
    } on ProcessException catch (e) {
      _why = ': ${e.message}';
      return null;
    } on FileSystemException catch (e) {
      _why = ': ${e.osError?.message ?? e.message}';
      return null;
    }
    // It says one line and nothing after it.
    final word = await p.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((l) => l == 'ready' || l == 'taken' || l.startsWith('no '), orElse: () => '')
        .timeout(const Duration(seconds: 30), onTimeout: () => '');
    if (word.startsWith('no ')) _why = ': ${word.substring(3)}';
    if (word.isEmpty || word.startsWith('no ')) return null;
    // Somebody else was faster by a moment: its socket is about to be there.
    return await _dial() ?? (word == 'taken' ? await _dialSoon() : null);
  }

  /// The keeper as soon as its socket appears, for a while.
  Future<_Keeper?> _dialSoon() async {
    final came = Completer<void>();
    final sub = Directory(home).watch(events: FileSystemEvent.create).listen((e) {
      if (e.path.endsWith('keeper.sock') && !came.isCompleted) came.complete();
    });
    try {
      final now = await _dial();
      if (now != null) return now;
      await came.future.timeout(const Duration(seconds: 10), onTimeout: () {});
      return await _dial();
    } finally {
      await sub.cancel();
    }
  }

  Future<int?> _pid() async {
    try {
      final t = await File(XprsTorrentKeeper.lockOf(home)).readAsString();
      return int.tryParse(t.split(' ').first);
    } on FileSystemException {
      return null;
    }
  }

  // ── Without one ──────────────────────────────────────────────────────────

  Future<int> _alone(TorrentWords w) async {
    final station = XprsTorrentStation(home);
    final now = TorrentRun();
    final ctrlC = ProcessSignal.sigint.watch().listen((_) => now.enough());
    if (verbose) LogService.instance.onLine = _screen.err;
    try {
      await station.open();
      if (station.chosen.isEmpty) await station.choose(station.folder);
      return await XprsTorrents(station, _screen, now).run(w);
    } finally {
      _screen.clear();
      LogService.instance.onLine = null;
      await ctrlC.cancel();
      await station.close();
    }
  }
}

/// One line to the keeper.
class _Keeper {
  _Keeper(this._s, this._screen) {
    _s.done.catchError((_) {});
    keeperLines(_s).listen(_said, onError: (Object _) {}, onDone: () {
      if (!_gone.isCompleted) _gone.complete();
      final h = _hello;
      if (h != null && !h.isCompleted) h.complete(const {});
      final a = _answer;
      if (a != null && !a.isCompleted) a.complete({'exit': null});
    }, cancelOnError: false);
  }

  final Socket _s;
  final TerminalTorrentScreen _screen;
  final Completer<void> _gone = Completer<void>();
  Completer<Map<String, Object?>>? _hello, _answer;
  Map<String, Object?> _got = {};

  Future<void> get gone => _gone.future;
  bool get busy => _answer != null && !_answer!.isCompleted;

  void send(Map<String, Object?> m) {
    try {
      _s.write(keeperSays(m));
    } catch (_) {/* its end is on the way */}
  }

  Future<Map<String, Object?>> hello(String version) {
    final c = _hello = Completer<Map<String, Object?>>();
    send({'hello': kKeeperTalk, 'version': version});
    return c.future.timeout(const Duration(seconds: 30));
  }

  /// Asks, shows what comes, and answers everything said besides, with the
  /// `exit` of it.
  Future<Map<String, Object?>> of(Map<String, Object?> m, {Duration? within}) {
    _got = {};
    final c = _answer = Completer<Map<String, Object?>>();
    send(m);
    return within == null ? c.future : c.future.timeout(within);
  }

  /// The exit code of what is asked.
  Future<int> ask(Map<String, Object?> m, {Duration? within}) async {
    final code = (await of(m, within: within))['exit'];
    if (code is int) return code;
    if (m['do'] == 'stop') return 0;
    if (_closed) return 130; // Ctrl+C twice
    _screen.err('${_screen.name}: the background program has ended.');
    return 1;
  }

  /// The program with the window hears everything itself, once it is let in.
  void Function(Map<String, Object?> m)? hears;
  bool _joined = false;

  void _said(Map<String, Object?> m) {
    if (_joined) return hears!(m);
    if (m['window'] == true) {
      _joined = true;
      return _answer!.complete(m);
    }
    if (m['hello'] != null) {
      final h = _hello;
      if (h != null && !h.isCompleted) h.complete(m);
      return;
    }
    if (m['out'] case final String t) return _screen.raw(t);
    if (m['say'] case final String t) return _screen.say(t);
    if (m['busy'] case final String t) return _screen.busy(t);
    if (m['err'] case final String t) return _screen.fault(t);
    if (m case {'show': final String what, 'n': final int n}) return unawaited(_show(what, '${m['type'] ?? ''}', n));
    if (m['log'] case final String t) return _screen.err(t);
    _got.addAll(m);
    if (!m.containsKey('exit')) return;
    final a = _answer;
    if (a != null && !a.isCompleted) a.complete(_got);
  }

  Future<void> _show(String what, String type, int n) async {
    final why = await TorrentPrograms().show(what, type: type);
    send({'shown': n, if (why.isNotEmpty) 'why': why});
  }

  bool _closed = false;
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _s.flush();
      await _s.close();
    } catch (_) {/* gone */}
    _s.destroy();
  }
}

/// A terminal, or a file that takes what would be on one.
class TerminalTorrentScreen implements TorrentScreen {
  TerminalTorrentScreen(this._out, this._err, [this.name = 'xprs']);
  final IOSink _out, _err;
  final String name;

  /// What the keeper says went wrong. It does not know who asks.
  void fault(String text) => err(text.replaceFirst(RegExp('^xprs: '), '$name: '));

  /// Whoever read it is gone (`| head`): nothing more to say, and what was asked
  /// for goes on in the keeper, as with a terminal that was closed.
  void _put(IOSink to, String text) {
    try {
      to.write(text);
    } on FileSystemException {
      exit(141);
    }
  }

  bool get _tty => identical(_out, stdout) && stdout.hasTerminal;
  bool _shown = false;
  int _saidMs = 0;

  @override
  void busy(String text) {
    if (_tty) {
      final w = stdout.terminalColumns - 1;
      _put(_out, '\r\x1b[K${text.length > w ? text.substring(0, w) : text}');
      _shown = true;
      return;
    }
    // Into a file: now and then a line of it.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _saidMs < 10000) return;
    _saidMs = now;
    _put(_out, '$text\n');
  }

  /// Exactly as it is: the terminal at the other end draws. A file or a script
  /// gets lines as every other program writes them: the address in a variable
  /// had a return at its end, and was none (2026-12-30).
  void raw(String text) => _put(_out, _tty ? text : text.replaceAll('\r', ''));

  void clear() {
    if (_shown) _put(_out, '\r\x1b[K');
    _shown = false;
  }

  @override
  void say(String text) {
    clear();
    _put(_out, '$text\n');
  }

  void ask(String question) {
    clear();
    _put(_out, question);
  }

  @override
  void err(String text) {
    clear();
    _put(_err, '$text\n');
  }
}
