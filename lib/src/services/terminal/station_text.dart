/*
 * StationText -- the text screen of one wapp of this station, for a visitor
 * who is on a device of their own: the Games of a phone are played here, on
 * the same story, the same board and the same character as over SSH.
 *
 * It is the terminal without a socket. A visitor of the station API (a
 * session proven with their key, over the Reticulum link or over HTTPS)
 * calls `POST /api/text`: what they typed goes into a shell that stands in
 * the folder of that one wapp, and what the shell wrote comes back. The
 * shell, the wapp and its words are the ones of the SSH door, unchanged
 * (TermShell, XprsHome with `only`, WappText).
 *
 * Somebody with a screen of pictures and buttons asks with `scenes: true`: a
 * wapp that draws pages for one (WappText) has its newest page in the answer,
 * as `scene`, and what a tap says is typed like anything else.
 *
 * Their key is not here: nothing is said or signed as them. What the wapp
 * keeps for them is opened with the lock their device makes from the key
 * (person_kv_lock.dart), so it is the same character whichever way they come.
 *
 * Nothing runs on a clock: a call waits for the shell to write, with a
 * deadline; a session nobody calls for [idle] is closed by a timer each call
 * pushes back.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';

import '../people/xprs_persons.dart';
import '../wapps/text/text_wapp.dart';
import 'door_connection.dart';
import 'term_shell.dart';
import 'terminal_keys.dart';
import 'terminal_stats.dart';
import 'xprs_home.dart';

class StationText {
  StationText({
    required this.wapps,
    required this.allow,
    required this.host,
    required this.keyOf,
  });

  /// The wapps this station runs as text, for one person.
  final List<TextWappOffer> Function(XprsPerson who) wapps;

  /// The owner's say: may this callsign use the terminal here?
  final bool Function(String call) allow;

  /// The name of this station in the prompt.
  final String Function() host;

  /// The public key (x-only, 32 bytes) this station knows [call] by.
  final Uint8List? Function(String call) keyOf;

  /// Sessions at once, over all visitors; the oldest goes for a new one.
  static const int most = 100;

  /// A session nobody called for this long is closed.
  static Duration idle = const Duration(minutes: 3);

  /// The longest a call is held for the shell to write.
  static const Duration longest = Duration(seconds: 15);

  /// After something typed: how long the first words may take before the
  /// call answers without them, and how long the shell must be quiet for an
  /// answer to be whole.
  static Duration first = const Duration(milliseconds: 1500);
  static Duration settle = const Duration(milliseconds: 60);
  static const Duration _wholeBy = Duration(seconds: 2);

  /// What waits unread for one visitor, at most; the oldest is dropped.
  static const int mostWaiting = 256 * 1024;

  final Map<String, _Text> _open = {};
  int _next = 0;

  int get sessions => _open.length;

  /// One call of [call], who proved their key to the station API.
  /// `{wapp, id?, lock?, cols?, rows?, scenes?, in?, wait?}` answered with the
  /// status and `{ok, id, out, ended, scene?}`.
  Future<(int, Map<String, dynamic>)> ask(String call, Map<String, dynamic> q) async {
    final who = TerminalKeys.norm(call);
    final wapp = '${q['wapp'] ?? ''}'.trim().toLowerCase();
    if (who.isEmpty || !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(wapp)) {
      return (400, _no('which wapp?'));
    }
    if (!allow(who)) return (403, _no('the terminal of this station is not open to you'));
    int n(String k, int or) => q[k] is num ? (q[k] as num).toInt() : or;
    final cols = n('cols', 80).clamp(20, 250), rows = n('rows', 24).clamp(5, 120);
    final id = '${q['id'] ?? ''}';
    var s = _open[id];
    if (s != null && (s.who != who || s.wapp != wapp)) s = null;
    // A tap was for a page that is gone with its session: not for the new one.
    final late = s == null && id.isNotEmpty && q['scenes'] == true;
    if (s == null) {
      final made = await _start(who, wapp, '${q['lock'] ?? ''}', cols, rows, q['scenes'] == true);
      if (made == null) return (404, _no('this station does not run $wapp as text'));
      s = made;
    } else if (s.cols != cols || s.rows != rows) {
      s.cols = cols;
      s.rows = rows;
      s._resized.add(null);
    }
    s.touch(this);
    final typed = '${q['in'] ?? ''}';
    if (typed.isNotEmpty && !late && !s.ended) {
      // Whoever was waiting for news answers now: on a link that takes one
      // call at a time, the keys must not wait behind it.
      s.wake();
      final had = s.scenes;
      s._input.add(Uint8List.fromList(utf8.encode(typed.length > 4096 ? typed.substring(0, 4096) : typed)));
      if (s._drawn && typed.endsWith('\r')) {
        // The page is the answer, not the line that is written back first.
        final by = DateTime.now().add(first);
        for (var left = first; s.scenes == had && !s.ended && left > Duration.zero; left = by.difference(DateTime.now())) {
          await s.news().timeout(left, onTimeout: () {});
        }
      } else {
        await _whole(s, first);
      }
    } else {
      final wait = Duration(milliseconds: n('wait', 0).clamp(0, longest.inMilliseconds));
      await _whole(s, wait);
    }
    final out = s.take();
    final ended = s.ended;
    if (ended) _drop(s);
    final posts = s.takePosts();
    final scene = s.takeScene();
    return (200, {
      'ok': true,
      'id': s.id,
      'out': out,
      'ended': ended,
      'scene': ?scene,
      if (posts.isNotEmpty) 'post': posts,
    });
  }

  static Map<String, dynamic> _no(String why) => {'ok': false, 'error': why};

  /// Waits for the shell to write (at most [forFirst]), then for it to be
  /// quiet: an answer holds a whole screen, not its first line.
  Future<void> _whole(_Text s, Duration forFirst) async {
    if (s.waiting == 0 && s._scene == null && !s.ended && forFirst > Duration.zero) {
      await s.news().timeout(forFirst, onTimeout: () {});
    }
    final by = DateTime.now().add(_wholeBy);
    while (!s.ended && s.waiting > 0 && DateTime.now().isBefore(by)) {
      final had = s.written;
      await s.news().timeout(settle, onTimeout: () {});
      if (s.written == had) break;
    }
  }

  Future<_Text?> _start(
      String who, String wapp, String lock, int cols, int rows, bool scenes) async {
    final pub = keyOf(who);
    if (pub == null) return null;
    Uint8List? kvLock;
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(lock)) {
      kvLock = Uint8List.fromList(HEX.decode(lock));
    }
    final me = XprsPerson.visitor(who, HEX.encode(pub), kvLock: kvLock);
    if (!wapps(me).any((o) => o.name == wapp)) return null;
    // One screen of a wapp for each person: a second device takes it over.
    for (final old in _open.values.where((o) => o.who == who && o.wapp == wapp).toList()) {
      old.close();
      _drop(old);
    }
    while (_open.length >= most) {
      final oldest = _open.values.first;
      oldest.close();
      _drop(oldest);
    }
    final s = _Text('${++_next}-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
        who, wapp, cols, rows);
    me.onDevicePost = s.say;
    final home = XprsHome(me, wapps, only: wapp);
    final visit = TerminalStats.instance.enter(who);
    s.onClose = () {
      visit.end();
      home.close();
    };
    final sh = home.sh = TermShell(
      user: who,
      host: host(),
      tree: home,
      out: s.writeText,
      exit: s.close,
      entered: home.entered,
    )
      ..width = cols
      ..height = rows
      ..color = true
      ..scene = scenes ? s.show : null;
    s._resized.stream.listen((_) => sh
      ..width = s.cols
      ..height = s.rows);
    s._input.stream.listen(sh.line.feed);
    sh.line.pressed = visit.touch;
    _open[s.id] = s;
    try {
      await sh.go([wapp]);
    } catch (e) {
      sh.say('error: $e\n');
    }
    if (!s.ended) sh.line.start();
    return s;
  }

  void _drop(_Text s) {
    s._idle?.cancel();
    _open.remove(s.id);
  }

  /// Everybody out: the station stops.
  void closeAll() {
    for (final s in _open.values.toList()) {
      s.close();
      _drop(s);
    }
  }
}

/// One visitor's screen: a terminal whose bytes are carried by their calls.
class _Text implements TextSession {
  _Text(this.id, this.who, this.wapp, this.cols, this.rows);

  final String id, who, wapp;
  @override
  int cols, rows;
  @override
  String get term => 'xterm-256color';

  final StreamController<Uint8List> _input = StreamController(sync: true);
  final StreamController<void> _resized = StreamController.broadcast();
  @override
  Stream<Uint8List> get input => _input.stream;
  @override
  Stream<void> get resized => _resized.stream;

  final StringBuffer _out = StringBuffer();
  int written = 0;
  bool ended = false;
  void Function()? onClose;
  Completer<void>? _news;
  Timer? _idle;

  int get waiting => _out.length;

  /// Completes at the next thing written, or when the session ends.
  Future<void> news() => (_news ??= Completer<void>()).future;

  void wake() {
    final n = _news;
    _news = null;
    if (n != null && !n.isCompleted) n.complete();
  }

  /// What the wapp asked to say as this person: their device says it (the
  /// key is there), with the next answer. A few at most wait.
  final List<Map<String, dynamic>> _posts = [];
  void say(Map<String, dynamic> post) {
    if (_posts.length < 8) _posts.add(post);
    wake();
  }

  List<Map<String, dynamic>> takePosts() {
    final p = List.of(_posts);
    _posts.clear();
    return p;
  }

  /// The newest page of the wapp: one that was not fetched is out of date.
  Map<String, dynamic>? _scene;
  int scenes = 0;
  bool get _drawn => scenes > 0;
  void show(Map<String, dynamic> scene) {
    _scene = scene;
    scenes++;
    wake();
  }

  Map<String, dynamic>? takeScene() {
    final v = _scene;
    _scene = null;
    return v;
  }

  String take() {
    final t = _out.toString();
    _out.clear();
    return t;
  }

  void touch(StationText owner) {
    _idle?.cancel();
    _idle = Timer(StationText.idle, () {
      close();
      owner._drop(this);
    });
  }

  @override
  void writeText(String s) {
    if (ended || s.isEmpty) return;
    _out.write(s);
    written += s.length;
    if (_out.length > StationText.mostWaiting) {
      final t = _out.toString();
      _out
        ..clear()
        ..write(t.substring(t.length - StationText.mostWaiting ~/ 2));
    }
    wake();
  }

  @override
  void close([int exitStatus = 0]) {
    if (ended) return;
    ended = true;
    _idle?.cancel();
    onClose?.call();
    unawaited(_input.close());
    unawaited(_resized.close());
    wake();
  }
}
