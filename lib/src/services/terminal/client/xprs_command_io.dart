/*
 * The `xprs` command, the part with a keyboard and a screen: it connects to
 * a station's terminal door, asks what the connection needs to know (is
 * this the station, the password), and then is the terminal: every key
 * goes to the station, everything it writes goes to the screen
 * (app/docs/plan-ssh.md, F).
 *
 * dart:io only, no library of the operating system. The keyboard is read in
 * one place for the whole run: a question and the session take the keys in
 * turn, so nothing typed is lost between them.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../log_service.dart';
import '../../station/ssh/ssh_client.dart';
import '../../station/ssh/ssh_client_io.dart';
import 'xprs_command.dart';
import 'xprs_rns_line_io.dart';
import 'xprs_self_update_io.dart';
import 'torrent_keeper_client_io.dart';
import 'torrent_keeper_io.dart';

class XprsCommand {
  final String programVersion;

  /// What was typed to get here. `xprs-server` has the torrents of whoever types
  /// it, beside its service (app/docs/plan-torrents-terminal.md 3).
  final String name;

  /// Where the list of known stations is kept and the identities of the
  /// desktop program are read; null: the folder of that program's own data.
  final String? dataDir;
  final Stdin _in;
  final IOSink _out;
  final IOSink _err;

  /// How long the station may be silent after a login was sent. It says
  /// something within this also when it has to look for the password first.
  final Duration answerWithin;

  /// Keeps this program up to date where nothing else does; null elsewhere.
  final XprsSelfUpdate? updates;

  /// Starts the Torrents wapp in the background program, and is the process its
  /// module runs in: the program's, the core runs no WebAssembly.
  final TorrentWappMaker? torrentsWapp;
  final Future<void> Function()? module;

  XprsCommand({this.programVersion = '', this.name = 'xprs', this.dataDir,
      this.answerWithin = const Duration(seconds: 60), this.updates,
      this.torrentsWapp, this.module,
      Stdin? input,
      IOSink? output, IOSink? errors})
      : _in = input ?? stdin,
        _out = output ?? stdout,
        _err = errors ?? stderr;

  /// The folder the desktop program keeps its data in: the same on every
  /// system (profile/storage_paths.dart).
  static String defaultDataDir() {
    final e = Platform.environment;
    final sep = Platform.pathSeparator;
    return [e['HOME'] ?? e['USERPROFILE'] ?? '.', '.local', 'share', 'xprs']
        .join(sep);
  }

  File _file(String name) =>
      File('${dataDir ?? defaultDataDir()}${Platform.pathSeparator}$name');

  File get _knownFile => _file('known_stations');

  /// The identity of this computer for a login as [user], with its key;
  /// null: none, or its key is locked.
  Future<LocalIdentity?> _localIdentity(String user) async {
    try {
      final list = _file(LocalIdentities.listFile);
      if (!await list.exists()) return null;
      final id = LocalIdentities.parse(await list.readAsString()).choose(user);
      if (id == null || id.nsec.isNotEmpty) return id;
      final keys = _file(LocalIdentities.keyFile(id.id));
      if (!await keys.exists()) return null;
      final nsec = LocalIdentities.keyOf(await keys.readAsString());
      return nsec.isEmpty
          ? null
          : LocalIdentity(id.id, id.callsign, id.names, nsec);
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _keepKnown(KnownStations known) async {
    try {
      await _knownFile.parent.create(recursive: true);
      final part = File('${_knownFile.path}.new');
      await part.writeAsString(known.text, flush: true);
      await part.rename(_knownFile.path);
    } on FileSystemException catch (e) {
      _err.writeln('xprs: the answer could not be kept (${e.message}); '
          'it is asked again next time.');
    }
  }

  // ---- the keyboard ----

  StreamSubscription<List<int>>? _keys;
  bool _raw = false;
  void Function(List<int> bytes)? _toSession;
  TypedLine? _line;
  Completer<String?>? _answer;
  bool _echo = false;
  final List<StreamSubscription<ProcessSignal>> _signals = [];

  void _keyboardOn() {
    if (_in.hasTerminal) {
      try {
        _in.echoMode = false;
        _in.lineMode = false;
        _raw = true;
      } on StdinException {
        // Not a terminal after all: lines arrive whole.
      }
    }
    _keys = _in.listen(_onKeys, onDone: _onKeysDone, onError: (Object _) {
      _onKeysDone();
    });
    // The terminal turns these keys into signals before we read them; they
    // belong to the session like every other key.
    void pass(ProcessSignal s, int key) {
      try {
        _signals.add(s.watch().listen((_) => _onKeys([key])));
      } on Object {
        // This system has no such signal.
      }
    }

    pass(ProcessSignal.sigint, 3);
    if (!Platform.isWindows) {
      pass(ProcessSignal.sigquit, 28);
      pass(ProcessSignal.sigtstp, 26);
    }
    // Told to end (the terminal window closed, a kill): leave in order, so
    // the terminal gets its own way of reading keys back.
    void end(ProcessSignal s) {
      try {
        _signals.add(s.watch().listen((_) => _onKeysDone()));
      } on Object {
        // This system has no such signal.
      }
    }

    end(ProcessSignal.sigterm);
    if (!Platform.isWindows) end(ProcessSignal.sighup);
  }

  Future<void> _keyboardOff() async {
    for (final s in _signals) {
      await s.cancel();
    }
    _signals.clear();
    if (_raw) {
      try {
        _in.lineMode = true;
        _in.echoMode = true;
      } on StdinException {
        // The terminal is gone; nothing to give back.
      }
      _raw = false;
    }
    // Not awaited: a cancel of stdin completes only with the next key.
    unawaited(_keys?.cancel());
    _keys = null;
  }

  bool _ending = false;

  void _onKeysDone() {
    _ending = true;
    final a = _answer;
    if (a != null && !a.isCompleted) a.complete(null);
    _closed?.call();
  }

  void Function()? _closed;

  /// Ctrl-C while nothing was asked and no session is open.
  final Completer<void> _gaveUp = Completer();

  // ---- while the station works ----

  String _waitingFor = '';
  void Function()? _tooLong;
  final Stopwatch _since = Stopwatch(), _silent = Stopwatch();
  Timer? _tick;

  /// Shows [what] with the seconds counting until [_waited]; [tooLong] is
  /// called once when nothing was heard for [answerWithin].
  void _wait(String what, {void Function()? tooLong}) {
    _waited();
    _waitingFor = what;
    _tooLong = tooLong;
    _since
      ..reset()
      ..start();
    _silent
      ..reset()
      ..start();
    _showWaiting();
  }

  bool get _onScreen {
    final o = _out;
    return o is Stdout && o.hasTerminal;
  }

  /// One second at a time, and only while somebody waits.
  void _showWaiting() {
    final late = _tooLong;
    if (late != null && _silent.elapsed >= answerWithin) {
      _waited();
      late();
      return;
    }
    if (_onScreen) {
      final s = _since.elapsed.inSeconds;
      _out.write('\r\x1b[K$_waitingFor...${s > 0 ? ' $s s' : ''}');
    }
    _tick = Timer(const Duration(seconds: 1), _showWaiting);
  }

  /// The wait is over: its line goes.
  void _waited() {
    if (_tick == null) return;
    _tick?.cancel();
    _tick = null;
    _tooLong = null;
    if (_onScreen) _out.write('\r\x1b[K');
  }

  /// A line of the station while somebody waits: above the count, which goes
  /// on.
  void _say(String text) {
    final waits = _tick != null;
    if (waits && _onScreen) _out.write('\r\x1b[K');
    _out.write(text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'));
    if (waits) {
      _tick?.cancel();
      _silent.reset();
      _showWaiting();
    }
  }

  int _tilde = 1; // 1: at the start of a line, 2: after ~ there

  void _onKeys(List<int> bytes) {
    final line = _line;
    if (line != null) {
      for (final b in bytes) {
        if (b == 3 || b == 4) {
          line.clear();
          _line = null;
          _out.write('\r\n');
          _answer?.complete(null);
          return;
        }
        final before = line.bytes.length;
        if (line.key(b)) {
          final text = utf8.decode(line.bytes, allowMalformed: true);
          line.clear();
          _line = null;
          _out.write('\r\n');
          _answer?.complete(text);
          return;
        }
        if (_echo && _raw) {
          if (line.bytes.length > before) {
            _out.add([b]);
          } else if (line.bytes.length < before) {
            _out.write('\b \b');
          }
        }
      }
      return;
    }
    final to = _toSession;
    if (to == null) {
      // Nothing asked, no session: only leaving means something.
      if (bytes.contains(3) || bytes.contains(4)) {
        if (!_gaveUp.isCompleted) _gaveUp.complete();
        _closed?.call();
      }
      return;
    }
    // Enter, then ~. closes a connection that no longer answers.
    for (final b in bytes) {
      if (_tilde == 2 && b == 0x2e) {
        _closed?.call();
        return;
      }
      _tilde = (_tilde == 1 && b == 0x7e) ? 2 : ((b == 13 || b == 10) ? 1 : 0);
    }
    to(bytes);
  }

  /// A question, answered with a line. [secret]: nothing typed is shown.
  /// Null: the person gave up (Ctrl-C), or there is no keyboard.
  Future<String?> _ask(String question, {bool secret = false}) {
    _waited();
    _out.write(question);
    _echo = !secret;
    _line = TypedLine();
    final c = _answer = Completer<String?>();
    return c.future;
  }

  // ---- the run ----

  /// Runs the command; the result is the exit code of the program. What it
  /// said is written out by then, so the caller may end at once.
  Future<int> run(List<String> args) async {
    try {
      return await _run(args);
    } finally {
      await _out.flush();
      await _err.flush();
    }
  }

  Future<int> _run(List<String> args) async {
    final cl = XprsCommandLine.parse(args);
    if (cl.showVersion) {
      _out.writeln('xprs $programVersion'.trim());
      return 0;
    }
    if (cl.help) {
      _out.write(XprsCommandLine.usage);
      return 0;
    }
    if (cl.keeper == 'keeper') return _keep(_home);
    if (cl.keeper == 'module') {
      await module?.call();
      return 1;
    }
    final torrent = cl.torrent;
    if (torrent != null || cl.keeper.isNotEmpty) {
      // Who only uses these gets a newer version of the program too.
      final late = Timer(const Duration(seconds: 5), _lookForUpdate);
      try {
        final c = _torrentCommand();
        final code = torrent != null
            ? await c.run(args, torrent)
            : cl.keeper == 'stop'
                ? await c.stop()
                : cl.keeper == 'start'
                    ? await c.start(cl.line.isEmpty ? null : cl.line == 'on')
                    : await _torrents(c, cl.line);
        if (!_ending) await _finishUpdate();
        return code;
      } on StateError catch (e) {
        // One that ends with a line of its own (a command) gets no full stop.
        final own = e.message.endsWith('\n');
        _err.writeln('$name: ${e.message}${own ? '' : '.'}');
        return 1;
      } finally {
        late.cancel();
      }
    }
    final auto = cl.autoUpdate;
    if (cl.update || auto != null) return _updateAsked(auto);
    final target = cl.target;
    if (target == null) {
      _err.writeln(cl.error);
      _err.write(XprsCommandLine.usage);
      return 2;
    }
    _keyboardOn();
    // Beside the login, never before it; and also when the login fails, or a
    // version that cannot log in would never be replaced.
    final late = Timer(const Duration(seconds: 5), _lookForUpdate);
    try {
      final code =
          await _session(target, cl.only == null ? target.ways : [cl.only!]);
      _waited();
      // Told to end from outside: no time for this now, it waits.
      if (!_ending) await _finishUpdate();
      return code;
    } finally {
      late.cancel();
      _waited();
      await _keyboardOff();
    }
  }

  /// The folder of the torrents of this command: beside the one of the desktop
  /// program, never in it.
  String get _home => '${dataDir ?? defaultDataDir()}-command';

  XprsTorrentCommand _torrentCommand() => XprsTorrentCommand(_home,
      name: name,
      version: programVersion,
      out: _out,
      err: _err,
      verbose: Platform.environment['XPRS_LOG'] == '1');

  /// Ends when they are back from [_ownTorrents].
  Completer<void>? _away;

  /// The torrents of this computer, opened from a station: what it writes
  /// ([shown]) and what is typed for it wait until they are back. It learns
  /// that they are, and nothing of what they did.
  Future<bool> _ownTorrents(StreamSubscription<Object?> shown, String host) async {
    final toStation = _toSession;
    final away = _away = Completer<void>();
    shown.pause();
    try {
      _out.write('Torrents on this computer. cd .. takes you back to $host.\r\n');
      return await _torrentCommand().shell(
              back: true,
              keys: (to) => _toSession = to,
              resized: Platform.isWindows ? null : ProcessSignal.sigwinch.watch()) ==
          0;
    } on StateError catch (e) {
      _err.write('xprs: ${e.message}.\r\n');
      return false;
    } finally {
      _toSession = toStation;
      _away = null;
      shown.resume();
      away.complete();
    }
  }

  /// The Torrents wapp in this terminal: every key goes there.
  Future<int> _torrents(XprsTorrentCommand c, String line) async {
    // A line for a script, with nobody at the keyboard: nothing is read that a
    // command after it may want.
    final typed = _in.hasTerminal || line.isEmpty;
    if (typed) _keyboardOn();
    try {
      return await c.shell(
          line: line,
          keys: (to) => _toSession = to,
          resized: Platform.isWindows ? null : ProcessSignal.sigwinch.watch());
    } finally {
      if (typed) await _keyboardOff();
    }
  }

  /// Is the program that has the torrents, until nothing is left to do. Whoever
  /// started it reads one line of it and may be gone after that, so nothing
  /// more is written there, and a fault nobody caught goes to its log.
  Future<int> _keep(String home) {
    final done = Completer<int>();
    runZonedGuarded(() async {
      try {
        done.complete(await XprsTorrentKeeper(home, version: programVersion, wapp: torrentsWapp)
            .run(_out.writeln));
      } on FileSystemException catch (e) {
        _out.writeln('no ${e.osError?.message ?? e.message}');
        done.complete(1);
      }
    }, (e, s) {
      LogService.instance.add('keeper: $e\n$s');
    }, zoneSpecification: ZoneSpecification(print: (_, _, _, line) => LogService.instance.add(line)));
    return done.future.then((code) => exit(code));
  }

  // ---- a newer version of this program ----

  bool _looked = false;
  void _lookForUpdate() {
    if (_looked) return;
    _looked = true;
    unawaited(updates?.inBackground());
  }

  /// Installs what was fetched; false when that failed.
  Future<bool> _finishUpdate() async {
    final r = await updates?.finish();
    if (r != null) (r.ok ? _out : _err).write('xprs: ${r.say}\r\n');
    return r?.ok ?? true;
  }

  /// `--update`, or `--auto-update` [auto].
  Future<int> _updateAsked(bool? auto) async {
    final u = updates;
    if (u == null) {
      _err.writeln('xprs: this program does not update itself. It comes with '
          'the XPRS program and is updated with it.');
      return 1;
    }
    if (auto != null) {
      await u.setAuto(auto);
      _out.writeln(auto
          ? 'New versions are installed by themselves.'
          : 'New versions are not installed by themselves. '
              'xprs --update gets the newest.');
      return 0;
    }
    _wait('Looking for a new version');
    try {
      final got = await u.now(doing: (what) => _waitingFor = what);
      _waited();
      if (got == null) {
        _out.writeln('XPRS ${u.version} is the newest version.');
        return 0;
      }
      return await _finishUpdate() ? 0 : 255;
    } on XprsRnsFault catch (e) {
      _waited();
      _err.writeln('xprs: ${e.why}.');
      return 255;
    } on FileSystemException catch (e) {
      _waited();
      _err.writeln('xprs: the new version could not be kept (${e.message}).');
      return 255;
    }
  }

  /// Where a callsign is looked for: the meeting point, or the hub in the
  /// environment (`XPRS_HUB=wss://example.org/rns`), for a network of one's
  /// own.
  static Uri _hub(XprsTarget t) {
    if (t.station.isEmpty) return t.hub;
    final own = Uri.tryParse(Platform.environment['XPRS_HUB'] ?? '');
    return own != null && own.scheme.startsWith('ws') ? own : t.hub;
  }

  /// The first of [ways] that answers, or null after saying why none did.
  /// The person is told when it is not the one they expect.
  Future<SshLine?> _reach(XprsTarget target, List<XprsWay> ways) async {
    for (final way in ways) {
      final String why;
      _wait('Connecting to ${target.host}');
      try {
        return way == XprsWay.ssh
            ? await SshClientIo.dial(target.host, target.port)
            : await XprsRnsLine.open(_hub(target), call: target.station);
      } on SocketException catch (e) {
        why = '${target.host} does not answer on port ${target.port} '
            '(${e.osError?.message ?? e.message})';
      } on XprsRnsFault catch (e) {
        why = e.why;
      }
      _waited();
      if (_gaveUp.isCompleted) return null;
      // Said also when the input ended meanwhile (a script, `</dev/null`):
      // the one who started it still wants to know why it failed.
      final last = _ending || way == ways.last;
      _err.write('xprs: $why.'
          '${last ? '' : ' Trying ${way == XprsWay.ssh ? 'Reticulum' : 'SSH'}.'}\r\n');
      if (last) return null;
    }
    return null;
  }

  Future<int> _session(XprsTarget target, List<XprsWay> ways) async {
    final known = KnownStations(
        await _knownFile.exists() ? await _knownFile.readAsString() : '');
    final out = _out;
    final term = out is Stdout && out.hasTerminal ? out : null;
    // The key of the identity of this computer, from the yes to its use
    // until it was sent; never shown, never written.
    String? localKey;
    var localTried = false;
    final line = await Future.any(
        [_reach(target, ways), _gaveUp.future.then((_) => null)]);
    _waited();
    if (line == null) return 255;
    late final SshClient client;
    late final StreamSubscription<Object?> shown;
    // The station has the word: say so until it answers, and not for ever.
    void busy(String what) => _wait(what,
        tooLong: () => client.leave(
            '${target.host} did not answer for ${answerWithin.inSeconds} '
            'seconds${line is XprsRnsLine && target.station.isEmpty ? '. '
                'With xprs --ssh ${target.label} you go the other way' : ''}'));

    client = SshClientIo.start(
        line,
        user: target.login,
        term: Platform.environment['TERM'] ?? 'xterm',
        cols: term?.terminalColumns ?? 80,
        rows: term?.terminalLines ?? 24,
        ask: SshClientAsk(
          hostKey: (pub, fp) async {
            _waited();
            final yes = await _hostKey(target, known, fp);
            if (yes) busy('Connecting to ${target.host}');
            return yes;
          },
          login: () async {
            final id = await _localIdentity(target.user);
            if (id == null) return null;
            if (!known.mayLogin(target.stationKey, id.callsign)) {
              final a = await _ask(
                  'Log in as ${id.callsign} with the identity kept on this '
                  'computer?\r\nIts private key is sent to ${target.host}, '
                  'which holds it in memory while you are connected. '
                  '(yes/no) ');
              if (a == null) {
                _closed?.call();
                return null;
              }
              if (!const ['yes', 'y'].contains(a.trim().toLowerCase())) {
                return null;
              }
              known.allowLogin(target.stationKey, id.callsign);
              await _keepKnown(known);
              busy('Logging in');
            }
            localKey = id.nsec;
            return target.user.isEmpty ? id.callsign : null;
          },
          password: (user, again) {
            final k = localKey;
            if (k != null) {
              localKey = null;
              localTried = true;
              busy('Logging in');
              return Future.value(k);
            }
            final was = localTried;
            localTried = false;
            return _ask(
                was
                    ? '${target.host} did not accept the identity of this '
                        'computer.\r\nPassword or private key (nsec) of '
                        '$user: '
                    : again
                        ? 'Not accepted. Password or private key (nsec) of '
                            '$user: '
                        : 'Password or private key (nsec) of $user: ',
                    secret: true)
                .then((a) {
              if (a != null) busy('Checking your password');
              return a;
            });
          },
          say: _say,
          // The Torrents of this computer, wherever they are logged in.
          own: {
            if (torrentsWapp != null && term != null && !Platform.isWindows)
              'torrents': () => _ownTorrents(shown, target.host),
          },
        ),
      );
    busy('Connecting to ${target.host}');
    _closed = client.leave;
    if (_ending) client.leave();
    shown = client.output.listen((b) {
      _waited();
      _out.add(b);
    });
    StreamSubscription<ProcessSignal>? resized;
    try {
      await client.shellOpen;
      _waited();
      _lookForUpdate();
      _toSession = client.write;
      if (term != null && !Platform.isWindows) {
        resized = ProcessSignal.sigwinch.watch().listen(
            (_) => client.resize(term.terminalColumns, term.terminalLines));
      }
    } on StateError {
      // Never opened: [done] says why.
    }
    final end = await client.done;
    // Gone while they were in their own torrents: told when they are back.
    await _away?.future;
    _waited();
    _toSession = null;
    await resized?.cancel();
    await shown.cancel();
    if (end.why.isNotEmpty) {
      final why = end.why;
      _err.writeln('\r\nxprs: $why${why.endsWith('.') ? '' : '.'}');
      return 255;
    }
    return end.exitStatus ?? (_gaveUp.isCompleted ? 255 : 0);
  }

  Future<bool> _hostKey(
      XprsTarget target, KnownStations known, String fp) async {
    switch (known.verdict(target.stationKey, fp)) {
      case 'known':
        return true;
      case 'changed':
        _err.writeln('xprs: the key of ${target.host} is not the one '
            'accepted before.\r\n'
            '  before: ${known.fingerprintOf(target.stationKey)}\r\n'
            '  now:    $fp\r\n'
            'Somebody may be between you and the station, or it was set up '
            'again.\r\nNothing was sent. To accept the new key, remove the '
            'line of ${target.stationKey} from\r\n  ${_knownFile.path}');
        return false;
    }
    final a = await _ask('First connection to ${target.host}.\r\n'
        'Its key: $fp\r\n'
        'Is this the station you meant? (yes/no) ');
    if (a == null || !const ['yes', 'y'].contains(a.trim().toLowerCase())) {
      return false;
    }
    known.accept(target.stationKey, fp);
    await _keepKnown(known);
    return true;
  }
}
