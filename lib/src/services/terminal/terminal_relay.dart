/*
 * A terminal session carried by another station (app/docs/plan-ssh.md, E).
 *
 * A person logs in where it is handy (`ssh x1anna@xprs.chat`); their locked
 * key is with the archives they named. The station they reached ([TerminalRelay])
 * finds which of those archives has it, passes the password on, and then
 * carries text both ways. The session runs on the archive ([TerminalFar]):
 * the key is opened there, guesses are counted there, and the station in the
 * middle never holds the key, locked or open.
 *
 * Who may be handed a password: only a station holding a [TerminalGrant],
 * the person's signature naming it. What a mailbox declaration lists is not
 * enough, because it also lists volunteers the app picked by itself.
 *
 * All of it is `POST /api/terminal` (spec/API-HTTP.md) over an encrypted
 * Reticulum link on which both stations proved their callsigns.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:reticulum/reticulum.dart';

import 'door_connection.dart';
import 'terminal_door.dart';
import 'terminal_keys.dart';

/// "I log in through this archive": signed by the person, kept by the archive
/// and noted at the server people log in to, and checked by a station before
/// it hands over a password.
class TerminalGrant {
  static String _hash(String call, String archive, int ts) => sha256
      .convert(utf8.encode('xprs-terminal-grant-v1\n$call\n$archive\n$ts'))
      .toString();

  static Map<String, dynamic> make(
          String call, String npub, String nsec, String archive, int ts) =>
      {
        'npub': npub,
        'ts': ts,
        'sig': NostrCrypto.schnorrSign(
            _hash(call, archive, ts), NostrCrypto.decodeNsec(nsec)),
      };

  /// When [grant] was given, or null when it is not [call]'s word for
  /// [archive]. The key is the one [call] is derived from; for a callsign an
  /// authority issued, which derives from nothing, the one [keyHexOf] knows.
  static int? check(Object? grant, String call, String archive,
      {String? Function(String call)? keyHexOf}) {
    try {
      final g = grant as Map;
      final ts = g['ts'] as int;
      final hex = NostrCrypto.decodeNpub(g['npub'] as String);
      final derived = call.length >= 4 &&
          NostrCrypto.deriveCallsign(hex, length: call.length - 2) ==
              call.substring(2);
      if (!derived && keyHexOf?.call(call) != hex) return null;
      return NostrCrypto.schnorrVerify(
              _hash(call, archive, ts), g['sig'] as String, hex)
          ? ts
          : null;
    } catch (_) {
      return null;
    }
  }
}

/// One question to a station; null when it did not answer.
typedef TerminalAsk = Future<(int, Map<String, dynamic>)?> Function(
    String station, Map<String, dynamic> body);

/// The station a person reached.
class TerminalRelay {
  TerminalRelay(
      {required this.ask,
      required this.archivesOf,
      required this.noted,
      this.keyHexOf});

  final TerminalAsk ask;

  /// The note [call] left here: archive -> grant (TerminalKeys.elsewhere).
  final Map<String, dynamic> Function(String call) noted;

  /// The archives [call] said it leans on, without this station; asked when
  /// they left no note.
  final List<String> Function(String call) archivesOf;
  final String? Function(String call)? keyHexOf;

  static const int mostAsked = 4;

  /// Logins being worked on at once; past it a try is refused like a wrong
  /// one, so nobody makes this station call its way through the network.
  static const int mostAtOnce = 16;
  int _busy = 0;

  /// The archive that holds the terminal access of [call]: of those showing
  /// its grant, the one given last. Null when there is none.
  Future<String?> locate(String call) async {
    final here = _newest(call, noted(call));
    if (here != null) return here;
    final list = archivesOf(call).take(mostAsked).toList();
    final got = await Future.wait([
      for (final a in list)
        ask(a, {'action': 'has', 'callsign': call})
            .then((r) => r?.$1 != 200
                ? const <String, dynamic>{}
                : <String, dynamic>{
                    if (r!.$2['at'] case final Map m) ...m.cast<String, dynamic>(),
                    if (r.$2['grant'] != null) a: r.$2['grant'],
                  })
            .onError((_, __) => const {}),
    ]);
    // Whoever told it, a grant is the word of the person for that archive.
    String? best;
    var at = -1;
    for (final m in got) {
      final a = _newest(call, m);
      final ts = a == null ? null : _ts(call, a, m[a]);
      if (ts != null && ts > at) {
        at = ts;
        best = a;
      }
    }
    return best;
  }

  int? _ts(String call, String archive, Object? grant) =>
      TerminalGrant.check(grant, call, archive, keyHexOf: keyHexOf);

  String? _newest(String call, Map<String, dynamic> grants) {
    String? best;
    var at = -1;
    for (final e in grants.entries.take(mostAsked)) {
      final ts = _ts(call, e.key, e.value);
      if (ts != null && ts > at) {
        at = ts;
        best = e.key;
      }
    }
    return best;
  }

  Future<(TerminalUnlockResult, TerminalCarried?)> login(
      String call, String password) async {
    const no = TerminalUnlockResult(TerminalUnlock.wrong);
    if (!TerminalKeys.passwordShaped(password) || _busy >= mostAtOnce) {
      return (no, null);
    }
    _busy++;
    try {
      return await _login(call, password);
    } finally {
      _busy--;
    }
  }

  Future<(TerminalUnlockResult, TerminalCarried?)> _login(
      String call, String password) async {
    const no = TerminalUnlockResult(TerminalUnlock.wrong);
    final to = await locate(call);
    if (to == null) return (no, null);
    final r = await ask(
        to, {'action': 'login', 'callsign': call, 'password': password});
    if (r == null) return (no, null);
    final id = r.$2['id'];
    if (r.$1 == 200 && id is String) {
      return (
        const TerminalUnlockResult(TerminalUnlock.opened),
        TerminalCarried._((b) => ask(to, {...b, 'id': id}))
      );
    }
    final wait = r.$2['wait_ms'];
    return (
      wait is int
          ? TerminalUnlockResult(
              TerminalUnlock.wait, Duration(milliseconds: wait))
          : no,
      null
    );
  }
}

/// One session on its way through: text from the person to the archive and
/// back, each side counted in bytes so a call made twice adds nothing.
class TerminalCarried {
  TerminalCarried._(this._ask);
  final Future<(int, Map<String, dynamic>)?> Function(Map<String, dynamic> b)
      _ask;

  bool _over = false, _typing = false;
  int _typed = 0, _shown = 0;
  final List<int> _waiting = [];
  TextSession? _s;

  /// A call that may be made again: once more when no answer came.
  Future<Map<String, dynamic>?> _twice(Map<String, dynamic> b) async {
    for (var i = 0; i < 2 && !_over; i++) {
      final r = await _ask(b);
      if (r != null) return r.$1 == 200 ? r.$2 : null;
    }
    return null;
  }

  Future<void> run(TextSession s, {String? command}) async {
    if (_s != null) {
      s.writeText('One terminal for each login.\r\n');
      return s.close(1);
    }
    _s = s;
    s.input.listen((d) {
      _waiting.addAll(d);
      unawaited(_type());
    }, onDone: () {
      // `ssh host ls` closes its input at once and waits for the answer; in a
      // shell the end of input is the person leaving.
      if (command != null || _over) return;
      end();
      s.close();
    });
    s.resized.listen((_) => unawaited(_twice(
        {'action': 'type', 'at': _typed, 'data': '', 'cols': s.cols})));
    final r = await _twice(
        {'action': 'shell', 'cols': s.cols, if (command != null) 'command': command});
    if (r == null) return _lost();
    final text = _Utf8Pieces();
    // Each call waits at the archive until there is something to show.
    while (!_over) {
      final r = await _twice({'action': 'read', 'at': _shown});
      if (_over) return;
      if (r == null) return _lost();
      final data = base64Decode('${r['data'] ?? ''}');
      if (r['at'] != _shown) return _lost();
      _shown += data.length;
      if (data.isNotEmpty) s.writeText(text.add(data));
      if (r['ended'] == true) {
        _over = true;
        s.close(r['status'] is int ? r['status'] as int : 0);
      }
    }
  }

  Future<void> _type() async {
    if (_typing) return;
    _typing = true;
    while (_waiting.isNotEmpty && !_over) {
      final n = min(_waiting.length, TerminalFar.mostTyped);
      final r = await _twice({
        'action': 'type',
        'at': _typed,
        'data': base64Encode(_waiting.sublist(0, n)),
      });
      if (r == null) {
        _lost();
        break;
      }
      _typed += n;
      _waiting.removeRange(0, n);
    }
    _typing = false;
  }

  void _lost() {
    if (_over) return;
    _over = true;
    _s?.writeText('\r\nThe connection to your archive was lost.\r\n');
    _s?.close(1);
    unawaited(_ask({'action': 'end'}));
  }

  /// The person left: the archive closes the key at once.
  void end() {
    if (_over) return;
    _over = true;
    unawaited(_ask({'action': 'end'}));
  }
}

/// Text cut anywhere, a letter of several bytes included.
class _Utf8Pieces {
  final List<String> _out = [];
  late final ByteConversionSink _in = const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(_Collect(_out));
  String add(List<int> b) {
    _in.add(b);
    final s = _out.join();
    _out.clear();
    return s;
  }
}

class _Collect implements Sink<String> {
  _Collect(this.out);
  final List<String> out;
  @override
  void add(String s) => out.add(s);
  @override
  void close() {}
}

/// The archive end: the sessions other stations carry to it.
class TerminalFar {
  TerminalFar(this.door);
  final TerminalDoor Function() door;

  static const int most = 64, mostPerPerson = 4;
  static const int mostTyped = 4096, mostShown = 16384, mostHeld = 1 << 20;

  /// How long a `read` waits for something to show, under what a link waits
  /// for an answer (25 s); and when a session nobody asks after is over.
  static const Duration hold = Duration(seconds: 15);
  static const Duration forgotten = Duration(seconds: 60);

  static const Set<String> actions = {
    'has', 'login', 'shell', 'type', 'read', 'end' //
  };

  /// The acts of a session already open: many a minute, one per key typed.
  static const Set<String> ofSession = {'type', 'read'};

  final Map<String, _FarSession> _open = {};
  int get length => _open.length;

  static (int, Map<String, dynamic>) _no(int s, String why,
          [Map<String, dynamic> more = const {}]) =>
      (s, {'ok': false, 'error': why, ...more});

  /// [asker] is the station that carries it, proven on its link.
  Future<(int, Map<String, dynamic>)> serve(
      String asker, Map<String, dynamic> b) async {
    final action = b['action'];
    if (action == 'has' || action == 'login') {
      final call = TerminalKeys.norm('${b['callsign'] ?? ''}');
      final d = door();
      if (action == 'has') {
        final g = d.allowed(call) ? d.keys.entry(call)?.grant : null;
        final at = d.allow(call) ? d.keys.elsewhere(call) : const {};
        return g == null && at.isEmpty
            ? _no(404, 'not here')
            : (
                200,
                {
                  'ok': true,
                  if (g != null) 'grant': g,
                  if (at.isNotEmpty) 'at': at,
                }
              );
      }
      final on = _open.values.where((s) => !s.over).toList();
      if (on.length >= most ||
          on.where((s) => s.user == call).length >= mostPerPerson) {
        return _no(429, 'too many sessions');
      }
      final r = await d.tryPassword(call, '${b['password'] ?? ''}', 'ssh');
      if (!r.ok) {
        return _no(403, 'wrong', {
          if (r.outcome == TerminalUnlock.wait) 'wait_ms': r.wait.inMilliseconds
        });
      }
      final id = base64Url
          .encode([for (var i = 0; i < 18; i++) _rng.nextInt(256)]);
      _open[id] = _FarSession(asker, call,
          closeKey: () => d.keys.close(call), gone: () => _open.remove(id))
        ..touch();
      return (200, {'ok': true, 'id': id});
    }
    final s = _open['${b['id'] ?? ''}'];
    // Somebody else's session is as unknown as one that never was.
    if (s == null || s.asker != asker) return _no(404, 'no such session');
    s.touch();
    switch (action) {
      case 'shell':
        final cols = b['cols'];
        if (cols is int) s.cols = cols.clamp(20, 1000);
        if (!s.started) {
          s.started = true;
          final c = b['command'];
          door().carried(s, s.user, command: c is String ? c : null);
        }
        return (200, {'ok': true});
      case 'type':
        final Uint8List data;
        try {
          data = base64Decode('${b['data'] ?? ''}');
        } catch (_) {
          return _no(400, 'malformed');
        }
        final at = b['at'];
        if (at is! int || at > s.typed || data.length > mostTyped) {
          return _no(400, 'malformed');
        }
        final cols = b['cols'];
        if (cols is int) s.resize(cols.clamp(20, 1000));
        s.type(data, at);
        return (200, {'ok': true});
      case 'read':
        final at = b['at'];
        if (at is! int) return _no(400, 'malformed');
        return s.read(at);
      case 'end':
        s.end();
        return (200, {'ok': true});
    }
    return _no(400, 'malformed');
  }

  static final Random _rng = Random.secure();

  void close() {
    for (final s in _open.values.toList()) {
      s.end();
    }
  }
}

class _FarSession implements TextSession {
  _FarSession(this.asker, this.user,
      {required this.closeKey, required this.gone});
  final String asker, user;
  final void Function() closeKey, gone;
  final StreamController<Uint8List> _input = StreamController(sync: true);
  final StreamController<void> _resized = StreamController.broadcast();

  bool started = false, _closed = false, _over = false;
  bool get over => _closed;
  int typed = 0;
  int _status = 0;

  /// What was shown and not yet acknowledged; [_from] is the place of its
  /// first byte in all that was shown.
  final List<int> _held = [];
  int _from = 0;
  Completer<void>? _news;
  Timer? _deadline;

  @override
  int cols = 80;
  @override
  Stream<Uint8List> get input => _input.stream;
  @override
  Stream<void> get resized => _resized.stream;

  void touch() {
    _deadline?.cancel();
    if (!_over) _deadline = Timer(TerminalFar.forgotten, end);
  }

  void resize(int c) {
    if (c == cols) return;
    cols = c;
    _resized.add(null);
  }

  void type(Uint8List data, int at) {
    final known = typed - at;
    if (_closed || data.length <= known) return;
    typed = at + data.length;
    _input.add(Uint8List.sublistView(data, known));
  }

  @override
  void writeText(String s) {
    if (_closed) return;
    _held.addAll(utf8.encode(s));
    if (_held.length > TerminalFar.mostHeld) return end();
    _tell();
  }

  void _tell() {
    final n = _news;
    _news = null;
    n?.complete();
  }

  Future<(int, Map<String, dynamic>)> read(int at) async {
    if (at < _from || at > _from + _held.length) {
      return TerminalFar._no(400, 'malformed');
    }
    _held.removeRange(0, at - _from);
    _from = at;
    if (_held.isEmpty && !_closed) {
      await (_news ??= Completer<void>())
          .future
          .timeout(TerminalFar.hold, onTimeout: () {});
      touch();
    }
    // Another read may have moved on while this one waited.
    if (at != _from) return TerminalFar._no(409, 'read elsewhere');
    final n = min(_held.length, TerminalFar.mostShown);
    final ended = _closed && n == _held.length;
    final r = {
      'ok': true,
      'at': _from,
      'data': base64Encode(_held.sublist(0, n)),
      if (ended) 'ended': true,
      if (ended) 'status': _status,
    };
    return (200, r);
  }

  /// The shell is done: the key closes now, what it said last is still read.
  @override
  void close([int exitStatus = 0]) {
    if (_closed) return;
    _closed = true;
    _status = exitStatus;
    closeKey();
    unawaited(_input.close());
    _tell();
  }

  void end() {
    if (_over) return;
    _over = true;
    _deadline?.cancel();
    gone();
    close(1);
  }
}
