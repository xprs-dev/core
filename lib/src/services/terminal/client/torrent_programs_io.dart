/*
 * What only the program at the terminal can do for its person: show a file with
 * another program of this computer, and have the torrents start with it. The
 * keeper cannot: it has no screen, and belongs to no session.
 */
import 'dart:async';
import 'dart:io';

/// A program that shows a file, or plays a film.
class TorrentPrograms {
  TorrentPrograms({Map<String, String>? environment, String? system})
      : _env = environment ?? Platform.environment,
        _system = system ?? Platform.operatingSystem;

  final Map<String, String> _env;
  final String _system;

  bool get _termux => (_env['PREFIX'] ?? '').contains('com.termux');
  bool get _screen =>
      _termux || _system == 'macos' ||
      (_env['DISPLAY'] ?? '').isNotEmpty || (_env['WAYLAND_DISPLAY'] ?? '').isNotEmpty;

  /// Players that take an address and have a window of their own.
  static const Map<String, List<String>> players = {
    'mpv': ['--force-window=immediate'], 'vlc': [], 'celluloid': [], 'totem': [],
    'smplayer': [], 'ffplay': ['-loglevel', 'quiet'],
  };

  /// These start something instead of showing it, and a torrent is of others.
  static const Set<String> starts = {
    'desktop', 'sh', 'run', 'appimage', 'jar', 'exe', 'com', 'bat', 'cmd', 'msi', 'command', 'app',
  };

  bool _has(String program) => (_env['PATH'] ?? '')
      .split(':')
      .any((d) => d.isNotEmpty && FileSystemEntity.isFileSync('$d/$program'));

  /// What shows [what], a path or an address; [type] when it is to be played.
  /// Or why nothing does.
  ({List<String> command, String why}) choose(String what, {String type = ''}) {
    ({List<String> command, String why}) no(String why) => (command: const [], why: why);
    if (!_screen) return no('There is no screen here to show it on');
    if (type.isEmpty && starts.contains(what.split('.').last.toLowerCase())) {
      return no('This kind of file starts a program, so it is not opened from here');
    }
    ({List<String> command, String why}) yes(List<String> c) => (command: [...c, what], why: '');
    if (_termux) {
      return yes(['termux-open', if (type.isNotEmpty) ...['--content-type', type]]);
    }
    if (_system == 'macos') return yes(['open']);
    if (type.isNotEmpty) {
      for (final p in players.entries) {
        if (_has(p.key)) return yes([p.key, ...p.value]);
      }
    }
    return _has('xdg-open') ? yes(['xdg-open']) : no('No program that shows it was found');
  }

  /// Its own session, and nothing of it on this terminal: it goes on when the
  /// command that opened it is over.
  static const String _apart = 'trap "" HUP INT QUIT; exec </dev/null >/dev/null 2>&1; '
      'command -v setsid >/dev/null && exec setsid "\$@"; exec "\$@"';

  /// Shows it. '' when a program has it, else why not.
  Future<String> show(String what, {String type = ''}) async {
    final c = choose(what, type: type);
    if (c.why.isNotEmpty) return c.why;
    try {
      final p = await Process.start('sh', ['-c', _apart, 'sh', ...c.command], environment: _env);
      // One that cannot says so at once; one that can stays, or hands it on.
      final code = await p.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => 0);
      return code == 0 ? '' : '${c.command.first} could not show it';
    } on ProcessException catch (e) {
      return e.message;
    }
  }
}

/// The torrents of this person, started with the computer: a service of their
/// own (systemd), or a script of Termux:Boot. It starts the keeper, which ends
/// by itself when there is nothing for it to do.
class TorrentStart {
  TorrentStart(this.home, this.program,
      {Map<String, String>? environment,
      Future<ProcessResult> Function(String program, List<String> args)? run})
      : _env = environment ?? Platform.environment,
        _run = run ?? Process.run;

  /// The folder of the keeper, and what starts this program.
  final String home;
  final List<String> program;
  final Map<String, String> _env;
  final Future<ProcessResult> Function(String program, List<String> args) _run;

  static const String unit = 'xprs-torrents.service';

  String get _me => _env['HOME'] ?? '/';
  bool get _termux => (_env['PREFIX'] ?? '').contains('com.termux');
  File get _unit {
    final x = _env['XDG_CONFIG_HOME'] ?? '';
    return File('${x.isEmpty ? '$_me/.config' : x}/systemd/user/$unit');
  }

  File get _script => File('$_me/.termux/boot/xprs-torrents');

  /// Said that this account may run without a login, by us: taken back with it.
  File get _lingers => File('$home/lingers');

  bool get isOn => (_termux ? _script : _unit).existsSync();

  static String _q(String s) => '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('%', '%%').replaceAll(r'$', r'$$')}"';
  static String _sh(String s) => "'${s.replaceAll("'", r"'\''")}'";

  String get unitText => '''
# Written by "torrents start on" of XPRS, removed by "torrents start off".
[Unit]
Description=The torrents of XPRS
After=network-online.target

[Service]
WorkingDirectory=${home.replaceAll('%', '%%')}
ExecStart=${[...program, 'torrents', '--keeper'].map(_q).join(' ')}
Restart=on-failure
RestartSec=30
# 3: another one has the torrents already.
RestartPreventExitStatus=3
SuccessExitStatus=3

[Install]
WantedBy=default.target
''';

  String get scriptText => '#!/data/data/com.termux/files/usr/bin/sh\n'
      '# Written by "torrents start on" of XPRS, removed by "torrents start off".\n'
      'termux-wake-lock\n'
      'cd ${_sh(home)} && exec ${[...program, 'torrents', '--keeper'].map(_sh).join(' ')} >/dev/null 2>&1\n';

  Future<bool> _ok(String p, List<String> args) async {
    try {
      return (await _run(p, args)).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  /// What to say of it now.
  String get now => isOn
      ? 'Torrents start with this computer. ${_termux ? 'This needs the app Termux:Boot. ' : ''}torrents start off ends that.'
      : 'Torrents do not start with this computer. torrents start on changes that.';

  /// Switches it, and says what that means here.
  Future<String> set(bool on) async {
    if (_termux) {
      if (on) {
        await _script.parent.create(recursive: true);
        await _script.writeAsString(scriptText);
        await _run('chmod', ['700', _script.path]);
        return 'Torrents start with this phone from now on. This needs the app Termux:Boot, opened once.';
      }
      if (_script.existsSync()) await _script.delete();
      return 'Torrents do not start with this phone any more.';
    }
    if (!await _ok('systemctl', ['--user', 'show-environment'])) {
      throw StateError('this computer does not start programs with systemd for ${_env['USER'] ?? 'you'}. '
          'To start it another way, this is the command:\n'
          '${[...program, 'torrents', '--keeper'].map((a) => RegExp(r'^[\w./-]+$').hasMatch(a) ? a : _sh(a)).join(' ')}\n');
    }
    if (!on) {
      if (_unit.existsSync()) {
        // Only the start: what is running now is ended with `stop`.
        await _ok('systemctl', ['--user', 'disable', unit]);
        await _unit.delete();
        await _ok('systemctl', ['--user', 'daemon-reload']);
      }
      if (_lingers.existsSync()) {
        await _ok('loginctl', ['disable-linger']);
        await _lingers.delete();
      }
      return 'Torrents do not start with this computer any more.';
    }
    await Directory(home).create(recursive: true);
    await _unit.parent.create(recursive: true);
    await _unit.writeAsString(unitText);
    if (!await _ok('systemctl', ['--user', 'daemon-reload']) ||
        !await _ok('systemctl', ['--user', 'enable', unit])) {
      throw StateError('systemd did not take ${_unit.path}');
    }
    // Before anybody logs in: a server is started and left alone.
    final user = _env['USER'] ?? '';
    final had = await _lingersNow(user);
    if (!had && await _ok('loginctl', ['enable-linger'])) await _lingers.writeAsString('');
    return had || await _lingersNow(user)
        ? 'Torrents start with this computer from now on.'
        : 'Torrents start when you log in. To have them start with the computer, '
            'an administrator types: loginctl enable-linger $user';
  }

  Future<bool> _lingersNow(String user) async {
    try {
      final r = await _run('loginctl', ['show-user', if (user.isNotEmpty) user, '--property=Linger']);
      return '${r.stdout}'.contains('Linger=yes');
    } on ProcessException {
      return false;
    }
  }
}
