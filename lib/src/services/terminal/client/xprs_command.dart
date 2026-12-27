/*
 * The `xprs` command, the part that touches nothing: what was typed
 * (`xprs x1watt@xprs.chat`), what it means, and the list of stations whose
 * key the person accepted before (app/docs/plan-ssh.md, F). The keyboard,
 * the screen and the socket are in xprs_command_io.dart.
 */

/// Where the command goes and as whom.
class XprsTarget {
  /// The meeting point when no station is named.
  static const String defaultHost = 'xprs.chat';
  static const int defaultPort = 22;

  /// What a station takes for somebody without a callsign yet.
  static const String newcomer = 'new';

  /// The callsign to log in as; empty: none was given.
  final String user;
  final String host;
  final int port;

  /// True when no station was named and [defaultHost] stands in.
  final bool hostDefaulted;

  const XprsTarget(this.user, this.host, this.port,
      {this.hostDefaulted = false});

  /// The name sent to the station.
  String get login => user.isEmpty ? newcomer : user;

  /// As a person reads it: `X1WATT@xprs.chat`, the port when it is not 22.
  String get label =>
      '${user.isEmpty ? '' : '$user@'}$host${port == defaultPort ? '' : ':$port'}';

  /// The key of this station in the list of known ones.
  String get stationKey => '${host.toLowerCase()}:$port';

  /// `x1watt@xprs.chat`, `x1watt` (at the meeting point), `xprs.chat` (no
  /// callsign: a newcomer), `x1watt@host:2222`, `[::1]:2222`. Null: not a
  /// target. A word without `@` is a station when it has a dot or a colon
  /// or is `localhost`; otherwise it is a callsign.
  static XprsTarget? parse(String word, {int? port}) {
    final w = word.trim();
    if (w.isEmpty || w.startsWith('-') || w.contains(RegExp(r'\s'))) {
      return null;
    }
    var user = '';
    var rest = w;
    final at = w.lastIndexOf('@');
    if (at >= 0) {
      user = w.substring(0, at);
      rest = w.substring(at + 1);
      if (user.isEmpty || rest.isEmpty) return null;
    } else if (!_looksLikeHost(w)) {
      user = w;
      rest = '';
    }
    if (user.isNotEmpty && !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(user)) {
      return null;
    }
    var host = rest;
    var p = port;
    if (host.startsWith('[')) {
      final end = host.indexOf(']');
      if (end < 0) return null;
      final tail = host.substring(end + 1);
      if (tail.isNotEmpty) {
        if (!tail.startsWith(':')) return null;
        p ??= int.tryParse(tail.substring(1));
        if (p == null) return null;
      }
      host = host.substring(1, end);
    } else if (':'.allMatches(host).length == 1) {
      final i = host.indexOf(':');
      final n = int.tryParse(host.substring(i + 1));
      if (n == null) return null;
      p ??= n;
      host = host.substring(0, i);
    }
    final defaulted = host.isEmpty;
    if (defaulted) host = defaultHost;
    p ??= defaultPort;
    if (p < 1 || p > 65535) return null;
    if (!RegExp(r'^[A-Za-z0-9._:%-]{1,253}$').hasMatch(host)) return null;
    return XprsTarget(_callsignCase(user), host, p, hostDefaulted: defaulted);
  }

  static bool _looksLikeHost(String w) =>
      w.contains('.') ||
      w.contains(':') ||
      w.startsWith('[') ||
      w.toLowerCase() == 'localhost';

  /// A callsign is written in capitals; any other name is left as typed.
  static String _callsignCase(String user) =>
      RegExp(r'^[xX][0-9][A-Za-z0-9]{2,}$').hasMatch(user)
          ? user.toUpperCase()
          : user;
}

/// What the words after `xprs` ask for.
class XprsCommandLine {
  final XprsTarget? target;
  final bool help;
  final bool showVersion;

  /// Not understood: said to the person with the usage.
  final String error;
  const XprsCommandLine(
      {this.target, this.help = false, this.showVersion = false, this.error = ''});

  static const String usage = '''
Usage: xprs [CALLSIGN][@STATION] [-p PORT]

  xprs x1watt                 your account at xprs.chat
  xprs x1watt@xprs.chat       the same, the station named
  xprs xprs.chat              no callsign yet: a new identity
  xprs x1watt@example.org -p 2222

Options:
  -p PORT      the port of the station (22)
  -h, --help   this text
  --version    the version of this program

Inside a session, Enter then ~. closes a connection that hangs.
''';

  static XprsCommandLine parse(List<String> args) {
    String? word;
    int? port;
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (a == '-h' || a == '--help') return const XprsCommandLine(help: true);
      if (a == '--version') return const XprsCommandLine(showVersion: true);
      if (a == '-p' || a == '--port') {
        port = i + 1 < args.length ? int.tryParse(args[++i]) : null;
        if (port == null || port < 1 || port > 65535) {
          return const XprsCommandLine(error: 'The port is a number, 1 to 65535.');
        }
        continue;
      }
      if (a.startsWith('-')) {
        return XprsCommandLine(error: 'Unknown option: $a');
      }
      if (word != null) {
        return const XprsCommandLine(error: 'One station at a time.');
      }
      word = a;
    }
    if (word == null) return const XprsCommandLine(help: true);
    final t = XprsTarget.parse(word, port: port);
    if (t == null) {
      return XprsCommandLine(error: 'Not a callsign or a station: $word');
    }
    return XprsCommandLine(target: t);
  }

  /// Whether a launch of the desktop program with these words is for the
  /// terminal and not for the window: any word that is not a link.
  static bool wantsTerminal(List<String> args) => args.any((a) {
        final l = a.trim().toLowerCase();
        return l.isNotEmpty &&
            !l.startsWith('xprs://') &&
            !l.startsWith('https://xprs.dev/');
      });
}

/// The stations whose key the person accepted, one line each:
/// `host:port SHA256:fingerprint`. Pure: the file is the caller's.
class KnownStations {
  final Map<String, String> _byStation = {};

  KnownStations([String text = '']) {
    for (final line in text.split('\n')) {
      final l = line.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      final i = l.indexOf(' ');
      if (i <= 0) continue;
      _byStation[l.substring(0, i)] = l.substring(i + 1).trim();
    }
  }

  /// `known` (the same key as before), `changed`, or `unknown`.
  String verdict(String stationKey, String fingerprint) {
    final had = _byStation[stationKey];
    if (had == null) return 'unknown';
    return had == fingerprint ? 'known' : 'changed';
  }

  String? fingerprintOf(String stationKey) => _byStation[stationKey];

  void accept(String stationKey, String fingerprint) =>
      _byStation[stationKey] = fingerprint;

  String get text =>
      [for (final e in _byStation.entries) '${e.key} ${e.value}\n'].join();
}

/// A line being typed while the keyboard hands over single keys: what the
/// answer to a question is so far.
class TypedLine {
  final List<int> _bytes = [];

  /// Takes one key. True when the line is complete (Enter).
  bool key(int b) {
    if (b == 13 || b == 10) return true;
    if (b == 127 || b == 8) {
      // One whole character, not one byte of it.
      while (_bytes.isNotEmpty && (_bytes.last & 0xc0) == 0x80) {
        _bytes.removeLast();
      }
      if (_bytes.isNotEmpty) _bytes.removeLast();
      return false;
    }
    if (b == 21) {
      _bytes.clear(); // Ctrl-U
      return false;
    }
    if (b < 32) return false;
    if (_bytes.length < 4096) _bytes.add(b);
    return false;
  }

  List<int> get bytes => _bytes;
  void clear() => _bytes.fillRange(0, _bytes.length, 0);
}
