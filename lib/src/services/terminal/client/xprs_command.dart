/*
 * The `xprs` command, the part that touches nothing: what was typed
 * (`xprs x1watt@xprs.chat`), what it means, and the list of stations whose
 * key the person accepted before (app/docs/plan-ssh.md, F). The keyboard,
 * the screen and the socket are in xprs_command_io.dart.
 */
import '../../collections/collection_ref.dart';
import 'dart:convert';

/// How the terminal gets to the station.
enum XprsWay { reticulum, ssh }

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

  /// True when the port was typed.
  final bool portNamed;

  const XprsTarget(this.user, this.host, this.port,
      {this.hostDefaulted = false, this.portNamed = false});

  static final RegExp _station = RegExp(r'^[xX]3[A-Za-z0-9]{4}$');

  /// The station named by its callsign (`X3ABCD`), which Reticulum finds
  /// wherever it is; empty when an address was given.
  String get station => _station.hasMatch(host) ? host.toUpperCase() : '';

  /// The ways to try, in turn: Reticulum first to the meeting point, SSH
  /// first to an address, and for either the other one when it does not
  /// answer. A callsign is no address, and a port typed is a port.
  List<XprsWay> get ways => station.isNotEmpty
      ? const [XprsWay.reticulum]
      : portNamed
          ? const [XprsWay.ssh]
          : hostDefaulted
              ? const [XprsWay.reticulum, XprsWay.ssh]
              : const [XprsWay.ssh, XprsWay.reticulum];

  /// Where Reticulum is entered: the station itself, or for a callsign the
  /// meeting point. A machine of one's own may have no certificate.
  Uri get hub {
    if (station.isNotEmpty) return Uri.parse('wss://$defaultHost/rns');
    final near = host == 'localhost' || host.startsWith('127.') || host == '::1';
    return Uri(
        scheme: near ? 'ws' : 'wss',
        host: host,
        port: portNamed ? port : null,
        path: '/rns');
  }

  /// The name sent to the station.
  String get login => user.isEmpty ? newcomer : user;

  /// As a person reads it: `X1WATT@xprs.chat`, the port when it is not 22.
  String get label =>
      '${user.isEmpty ? '' : '$user@'}$host${port == defaultPort ? '' : ':$port'}';

  /// The key of this station in the list of known ones.
  String get stationKey => '${host.toLowerCase()}:$port';

  /// `x1watt@xprs.chat`, `x1watt` (at the meeting point), `xprs.chat` (no
  /// callsign: a newcomer), `x1watt@host:2222`, `[::1]:2222`,
  /// `x1watt@x3abcd`. Null: not a target. A word without `@` is a station
  /// when it has a dot or a colon, is `localhost` or the callsign of a
  /// station; otherwise it is the callsign of a person.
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
    final named = p != null;
    p ??= defaultPort;
    if (p < 1 || p > 65535) return null;
    if (!RegExp(r'^[A-Za-z0-9._:%-]{1,253}$').hasMatch(host)) return null;
    return XprsTarget(_callsignCase(user), host, p,
        hostDefaulted: defaulted, portNamed: named);
  }

  static bool _looksLikeHost(String w) =>
      w.contains('.') ||
      w.contains(':') ||
      w.startsWith('[') ||
      _station.hasMatch(w) ||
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

  /// Fetch a newer version of this program now.
  final bool update;

  /// Whether it updates itself from now on; null: not asked.
  final bool? autoUpdate;

  /// The one way asked for; null: [XprsTarget.ways].
  final XprsWay? only;

  /// Torrents: files over Reticulum, no station to log in to.
  final TorrentWords? torrent;

  /// The program that keeps them on this computer (torrent_keeper_io.dart):
  /// `shell` the Torrents wapp in this terminal, `stop`, `start` with the
  /// computer ([line] `on`, `off` or ''), or `keeper` and `module`, to be it and
  /// the process its wapp runs in.
  final String keeper;

  /// What is asked of the wapp, for one command of it; '': its terminal.
  final String line;

  /// Not understood: said to the person with the usage.
  final String error;
  const XprsCommandLine(
      {this.target,
      this.only,
      this.help = false,
      this.showVersion = false,
      this.update = false,
      this.autoUpdate,
      this.torrent,
      this.keeper = '',
      this.line = '',
      this.error = ''});

  static const String usage = '''
Usage: xprs [CALLSIGN][@STATION] [-p PORT]
       xprs get TORRENT [PATH] [--to FOLDER] [--keep]
       xprs find WORDS

  xprs x1watt                 your account at xprs.chat
  xprs x1watt@xprs.chat       the same, the station named
  xprs x1watt@x3abcd          a station by its callsign, wherever it is
  xprs xprs.chat              the identity of this computer, or a new one
  xprs x1watt@example.org -p 2222

Without a station it goes over Reticulum to xprs.chat, and over SSH when that
does not answer. To an address it goes over SSH first.

Torrents, by the address the app copies: X6 and 58 more characters. Its first
four (X6ABCD) are read too, but somebody else can have the same four:
  xprs find field day         torrents and files called like that
  xprs find photo.jpg         who shares that file, and pictures like it
  xprs files X6ABCD           what is in it
  xprs get X6ABCD             all of it, into the folder of your torrents
  xprs get X6ABCD Films       one folder of it, or one file
  xprs get X6ABCD --to DIR    somewhere else
  xprs get X6ABCD --keep      and go on sharing it until Ctrl+C
  xprs share FOLDER           share a folder of this computer until Ctrl+C
  xprs torrents               all your torrents: list, find, get, play, keep,
                              share, people. help shows the commands
  xprs torrents pause 2       one of those commands, for a script
  xprs torrents folder DIR    keep your torrents there
  xprs torrents stop          end what goes on in the background
  xprs torrents start on      start it with this computer; start off ends that
  Close the terminal and downloads go on in the background. Ctrl+C stops one;
  the same command goes on where it was.

Options:
  --rns        only over Reticulum
  --ssh        only over SSH
  -p PORT      the port of the station (22)
  -h, --help   this text
  --version    the version of this program
  --update     get the newest version now (in Termux)
  --auto-update on|off
               in Termux a new version is fetched by itself, once a day at
               most, and installed when you leave a session

The identity the XPRS program keeps on this computer logs in without a
password, after a yes the first time at each station. Without one, type the
password you set or your private key (nsec).

Inside a session, Enter then ~. closes a connection that hangs.
''';

  static XprsCommandLine _keeper(List<String> args) => switch (args) {
        ['--keeper'] => const XprsCommandLine(keeper: 'keeper'),
        ['--module'] => const XprsCommandLine(keeper: 'module'),
        ['stop'] => const XprsCommandLine(keeper: 'stop'),
        ['start'] => const XprsCommandLine(keeper: 'start'),
        ['start', final w && ('on' || 'off')] => XprsCommandLine(keeper: 'start', line: w),
        ['start', ...] => const XprsCommandLine(error: 'start takes on or off.'),
        // The words again as they were typed, for the shell to take apart.
        _ => XprsCommandLine(keeper: 'shell', line: [
            for (final a in args) _quoted.hasMatch(a) ? "'${a.replaceAll("'", "'\\''")}'" : a
          ].join(' ')),
      };
  static final RegExp _quoted = RegExp(r"""[\s'"\\*?\[\]]|^$""");

  static XprsCommandLine parse(List<String> args) {
    if (args.isNotEmpty && args.first == 'torrents') return _keeper(args.sublist(1));
    if (args.length > 1 && TorrentWords.verbs.contains(args.first)) {
      final t = TorrentWords.parse(args);
      return t.error.isEmpty
          ? XprsCommandLine(torrent: t)
          : XprsCommandLine(error: t.error);
    }
    String? word;
    int? port;
    XprsWay? only;
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (a == '-h' || a == '--help') return const XprsCommandLine(help: true);
      if (a == '--version') return const XprsCommandLine(showVersion: true);
      if (a == '--update') return const XprsCommandLine(update: true);
      if (a == '--auto-update') {
        final v = i + 1 < args.length ? args[i + 1] : '';
        if (v != 'on' && v != 'off') {
          return const XprsCommandLine(error: '--auto-update takes on or off.');
        }
        return XprsCommandLine(autoUpdate: v == 'on');
      }
      if (a == '--rns' || a == '--ssh') {
        final way = a == '--rns' ? XprsWay.reticulum : XprsWay.ssh;
        if (only != null && only != way) {
          return const XprsCommandLine(error: 'Either --rns or --ssh.');
        }
        only = way;
        continue;
      }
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
    if (only == XprsWay.ssh && t.station.isNotEmpty) {
      return XprsCommandLine(
          error: '${t.station} is a callsign: only Reticulum finds it.');
    }
    return XprsCommandLine(target: t, only: only);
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

/// `get`, `files`, `share` and `find`, understood.
class TorrentWords {
  const TorrentWords(this.verb,
      {this.x6 = '',
      this.key = '',
      this.names = const [],
      this.version = '',
      this.path = '',
      this.folder = '',
      this.keep = false,
      this.error = ''});

  static const Set<String> verbs = {'get', 'files', 'share', 'find'};
  final String verb;

  /// The torrent, and the place in it a reference gave (`@X6ABCD/FILMS`).
  final String x6;

  /// Its whole key (hex), when the address names it.
  final String key;
  final List<String> names;

  /// One version of a file, by the start of its hash.
  final String version;

  /// A path as it is written in the torrent; for `find` the words.
  final String path;

  /// Where files go (`get`), or what is shared.
  final String folder;
  final bool keep;
  final String error;

  static TorrentWords parse(List<String> args) {
    final verb = args.first;
    final words = <String>[];
    var folder = '';
    var keep = false;
    for (var i = 1; i < args.length; i++) {
      final a = args[i];
      if (a == '--keep' && verb == 'get') {
        keep = true;
      } else if ((a == '--to' || a == '-o') && verb == 'get') {
        if (i + 1 >= args.length) {
          return TorrentWords(verb, error: '--to requires a folder.');
        }
        folder = args[++i];
      } else if (a.startsWith('-')) {
        return TorrentWords(verb, error: 'Unknown option for $verb: $a');
      } else {
        words.add(a);
      }
    }
    if (verb == 'find') {
      final q = words.join(' ').trim();
      return q.length < 2
          ? TorrentWords(verb, error: 'find requires search terms.')
          : TorrentWords(verb, path: q);
    }
    if (verb == 'share') {
      return words.length == 1
          ? TorrentWords(verb, folder: words.single, keep: true)
          : TorrentWords(verb, error: 'share requires one folder.');
    }
    if (words.isEmpty || words.length > 2) {
      return TorrentWords(verb, error: '$verb requires a torrent and accepts an optional path.');
    }
    // The address as the app copies it (X6 and the whole key, then a place in
    // it); the short name is read too.
    final said = words.first.trim();
    final m = parseTorrentRef(said) ??
        parseTorrentRef(
            '@${said.replaceFirst(RegExp(r'^(xprs://|@)', caseSensitive: false), '').toUpperCase()}');
    if (m == null) {
      return TorrentWords(verb,
          error: 'Not a torrent: ${words.first}. A torrent address begins with X6.');
    }
    return TorrentWords(verb,
        x6: m.x6,
        key: m.key,
        version: m.version,
        names: m.names,
        path: words.length > 1
            ? words[1].replaceAll(RegExp(r'^/+|/+$'), '')
            : '',
        folder: folder,
        keep: keep);
  }
}

/// The stations whose key the person accepted, one line each:
/// `host:port SHA256:fingerprint`, then the callsigns the person agreed to
/// log in as there with the identity of this computer. Pure: the file is the
/// caller's.
class KnownStations {
  final Map<String, String> _byStation = {};
  final Map<String, Set<String>> _logins = {};

  KnownStations([String text = '']) {
    for (final line in text.split('\n')) {
      final l = line.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      final words = l.split(RegExp(r'\s+'));
      if (words.length < 2) continue;
      _byStation[words[0]] = words[1];
      if (words.length > 2) {
        _logins[words[0]] = {for (final w in words.skip(2)) w.toUpperCase()};
      }
    }
  }

  /// `known` (the same key as before), `changed`, or `unknown`.
  String verdict(String stationKey, String fingerprint) {
    final had = _byStation[stationKey];
    if (had == null) return 'unknown';
    return had == fingerprint ? 'known' : 'changed';
  }

  String? fingerprintOf(String stationKey) => _byStation[stationKey];

  /// A station with another key is another station: what was agreed for the
  /// old one does not pass to it.
  void accept(String stationKey, String fingerprint) {
    if (_byStation[stationKey] != fingerprint) _logins.remove(stationKey);
    _byStation[stationKey] = fingerprint;
  }

  /// Did the person agree to log in as [callsign] at this station with the
  /// identity of this computer?
  bool mayLogin(String stationKey, String callsign) =>
      _logins[stationKey]?.contains(callsign.toUpperCase()) ?? false;

  void allowLogin(String stationKey, String callsign) {
    if (!_byStation.containsKey(stationKey)) return;
    _logins.putIfAbsent(stationKey, () => {}).add(callsign.toUpperCase());
  }

  String get text => [
        for (final e in _byStation.entries)
          '${[e.key, e.value, ...?_logins[e.key]].join(' ')}\n'
      ].join();
}

/// One identity of the desktop program on this computer.
class LocalIdentity {
  /// Its profile, which names its files.
  final String id;

  /// The callsign its key derives.
  final String callsign;

  /// Every name it may be asked for by, upper case.
  final Set<String> names;

  /// Its private key when the list of profiles holds it; empty: it is in
  /// the key file of the profile ([LocalIdentities.keyFile]).
  final String nsec;
  const LocalIdentity(this.id, this.callsign, this.names, this.nsec);
}

/// The identities the desktop program keeps on this computer, read from its
/// `profiles.json`. Pure: the files are the caller's.
class LocalIdentities {
  final List<LocalIdentity> all;
  final String active;
  const LocalIdentities(this.all, this.active);
  static const LocalIdentities none = LocalIdentities([], '');

  /// The file of the list, and of the key of profile [id], in the data
  /// folder of the desktop program.
  static const String listFile = 'profiles.json';
  static String keyFile(String id) => 'keycache-$id.json';

  static LocalIdentities parse(String profilesJson) {
    try {
      final j = jsonDecode(profilesJson);
      if (j is! Map) return none;
      final all = <LocalIdentity>[];
      for (final p in (j['profiles'] as List?) ?? const []) {
        if (p is! Map) continue;
        final id = p['id'], call = p['callsign'];
        if (id is! String || call is! String || id.isEmpty) continue;
        // The id names a file: nothing that could leave the folder.
        if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) continue;
        final names = <String>{id.toUpperCase(), call.toUpperCase()};
        void add(Object? n) {
          if (n is String && n.trim().isNotEmpty) {
            names.add(n.trim().toUpperCase());
          }
        }

        add(p['licenceCallsign']);
        ((p['licenceCallsigns'] as List?) ?? const []).forEach(add);
        final nsec = p['nsec'];
        all.add(LocalIdentity(id, call.toUpperCase(), names,
            nsec is String && isKey(nsec) ? nsec.trim() : ''));
      }
      final active = j['active'];
      return LocalIdentities(all, active is String ? active : '');
    } catch (_) {
      return none;
    }
  }

  /// The identity for a login as [user]; with no name, the one in use in
  /// the desktop program. Null: this computer has none for it.
  LocalIdentity? choose(String user) {
    final u = user.trim().toUpperCase();
    for (final p in all) {
      if (u.isEmpty ? p.id == active : p.names.contains(u)) return p;
    }
    return u.isEmpty && all.length == 1 ? all.first : null;
  }

  /// The private key in the text of a key file; empty: none.
  static String keyOf(String keyFileText) {
    try {
      final j = jsonDecode(keyFileText);
      final n = j is Map ? j['nsec'] : null;
      return n is String && isKey(n) ? n.trim() : '';
    } catch (_) {
      return '';
    }
  }

  static bool isKey(String s) =>
      RegExp(r'^nsec1[a-z0-9]{20,}$').hasMatch(s.trim());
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
