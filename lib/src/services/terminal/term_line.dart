/*
 * TermLine -- the line editor of the XPRS terminal (app/docs/plan-ssh.md,
 * D4): what a person types becomes lines, as in a Linux shell.
 *
 * Arrows move and walk the history, Tab completes, Ctrl-A / Ctrl-E go to
 * the start and the end, Ctrl-U and Ctrl-K cut, Ctrl-W drops a word,
 * Ctrl-C drops the line, Ctrl-L clears the screen, Ctrl-D on an empty line
 * ends the session. Bytes in, ANSI text out: pure, so SSH and Telnet share
 * it and tests drive it without a terminal.
 */
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

/// What Tab offers: the word under the cursor starts at [start], and these
/// are the ways it may end. A candidate ending in `/` is a folder.
class TermCompletion {
  final int start;
  final List<String> options;

  /// What stands beside an option when they are listed (who said it, and
  /// what), one line each; empty: the options alone, in columns.
  final Map<String, String> labels;
  const TermCompletion(this.start, this.options, {this.labels = const {}});
}

class TermLine {
  /// Text to the terminal.
  final void Function(String text) write;

  /// A whole line was entered. The editor shows no prompt until the future
  /// completes.
  final Future<void> Function(String line) onLine;

  /// Ctrl-D on an empty line.
  final void Function() onEnd;

  /// Ctrl-C, where there is nothing to go back to; null: it drops the line.
  final void Function()? onGiveUp;

  /// The options for Tab, given the line and the cursor.
  final Future<TermCompletion?> Function(String line, int cursor)? complete;

  /// The prompt, asked each time it is drawn (it names the folder).
  final String Function() prompt;

  /// Columns, for laying out completions.
  int Function() width;

  static const int historyMax = 500;

  TermLine({
    required this.write,
    required this.onLine,
    required this.onEnd,
    required this.prompt,
    this.onGiveUp,
    this.complete,
    int Function()? width,
  }) : width = width ?? (() => 80);

  final List<String> history = [];
  List<int> _line = []; // runes
  int _cur = 0;
  int _hist = 0; // == history.length when on the line being typed
  List<int> _typed = [];
  bool _busy = false;
  bool _lastTab = false;
  final BytesBuilder _pending = BytesBuilder(copy: false);
  List<int> _esc = [];
  bool _afterCr = false;
  bool _hidden = false;

  String get line => String.fromCharCodes(_line);

  /// Draw the prompt; call once the session is ready.
  void start() => _draw();

  /// Keys typed while a command runs, taken up after it (as a shell does).
  final Queue<int> _ahead = Queue();
  static const int aheadMax = 128 * 1024;
  Completer<String>? _ask;
  String _askLabel = '';
  bool _stopped = false;

  /// Ask for a secret (a password) from inside a command: [label] is the prompt,
  /// what is typed is not shown and not kept in the history. Empty when the
  /// person gave up (Ctrl-C).
  Future<String> askSecret(String label) {
    final c = _ask = Completer<String>();
    _askLabel = label;
    _hidden = true;
    _busy = false;
    _draw();
    scheduleMicrotask(_catchUp);
    return c.future;
  }

  /// The keys that answer by themselves ([askKey]); null: a line is typed.
  String? _keys;
  int _keysFrom = 0;

  /// Milliseconds after the question in which a key is not taken: the second
  /// tap of a double tap would answer a question nobody has read.
  static const int keyRestMs = 200;
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// Ask for one key of [keys] from inside a command, taken without Enter:
  /// [label] is the prompt. Letters in any case. Null when the person leaves:
  /// 0 or q (unless they are in [keys]), Ctrl-C or Ctrl-D. Other keys do
  /// nothing, and neither do those typed before the question was there.
  Future<String?> askKey(String label, String keys) async {
    _gaveUp = false;
    _line = [];
    _cur = 0;
    _ahead.clear();
    final c = _ask = Completer<String>();
    _askLabel = label;
    _keys = keys;
    _keysFrom = nowMs() + keyRestMs;
    _busy = false;
    _draw();
    final a = await c.future;
    return _gaveUp ? null : a;
  }

  Completer<void>? _resting;

  /// Wait [d] inside a command, or until any key is pressed. The key only ends
  /// the wait: it is not typed anywhere.
  Future<void> rest(Duration d) async {
    if (_stopped || d <= Duration.zero) return;
    final c = _resting = Completer<void>();
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    await c.future;
    t.cancel();
    _resting = null;
  }

  Completer<void>? _holding;

  /// Wait inside a command for [over], or until the person gives up with Ctrl-C
  /// (false). Whatever else is typed meanwhile is taken up after the command.
  Future<bool> hold(Future<void> over) async {
    if (_stopped) return false;
    final c = _holding = Completer<void>();
    var came = false;
    unawaited(over.then((_) {
      came = true;
      if (!c.isCompleted) c.complete();
    }));
    await c.future;
    if (identical(_holding, c)) _holding = null;
    return came;
  }

  /// One command, run without a line being typed: a program was started with it.
  Future<void> once(Future<void> Function() command) async {
    _busy = true;
    await command();
  }

  void _oneKey(int r) {
    final k = String.fromCharCode(r).toLowerCase();
    final mine = r > 32 && _keys!.contains(k);
    if (!mine && r != 3 && r != 4 && k != '0' && k != 'q') return;
    if (r > 32 && nowMs() < _keysFrom) return;
    _gaveUp = !mine;
    if (r > 32) {
      _line = [r];
      _cur = 1;
      _draw();
    }
    _leave(r == 3 ? '^C' : '');
    _answer(mine ? k : '');
  }

  void _answer(String text) {
    final c = _ask;
    _ask = null;
    _keys = null;
    _hidden = false;
    _busy = true; // the command that asked goes on
    _line = [];
    _cur = 0;
    c?.complete(text);
  }

  /// This editor is done (a login that became a shell): it draws no more,
  /// and what was typed ahead of it is handed on.
  Uint8List stop() {
    _stopped = true;
    final rest = Uint8List.fromList(utf8.encode(String.fromCharCodes(_ahead)));
    _ahead.clear();
    return rest;
  }

  void _catchUp() {
    while (!_busy && !_stopped && _ahead.isNotEmpty) {
      _key(_ahead.removeFirst());
    }
  }

  /// Told at each key, whatever it does.
  void Function()? pressed;

  void feed(Uint8List bytes) {
    pressed?.call();
    _pending.add(bytes);
    var data = _pending.takeBytes();
    // Keep an incomplete UTF-8 sequence for the next chunk.
    var cut = data.length;
    for (var i = data.length - 1; i >= 0 && i >= data.length - 4; i--) {
      final b = data[i];
      if (b & 0xC0 == 0x80) continue;
      final need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1;
      if (data.length - i < need) cut = i;
      break;
    }
    if (cut < data.length) {
      _pending.add(data.sublist(cut));
      data = data.sublist(0, cut);
    }
    for (final r in utf8.decode(data, allowMalformed: true).runes) {
      _key(r);
    }
  }

  void _key(int r) {
    if (_busy) {
      if (_resting case final c?) {
        if (!c.isCompleted) c.complete();
        return;
      }
      if (r == 3) {
        if (_holding case final c?) {
          if (!c.isCompleted) c.complete();
          _ahead.clear();
          return write('^C\r\n');
        }
      }
      if (_ahead.length < aheadMax) _ahead.add(r);
      return;
    }
    if (_esc.isNotEmpty) return _escape(r);
    if (_keys != null) {
      if (r == 27) _esc = [27]; // an arrow is more than one byte
      return r == 27 ? null : _oneKey(r);
    }
    final tab = r == 9;
    if (!tab) _lastTab = false;
    switch (r) {
      case 27:
        _esc = [27];
      case 13:
        _afterCr = true;
        _enter();
      case 10:
        if (_afterCr) {
          _afterCr = false;
        } else {
          _enter();
        }
      case 0:
        break; // Telnet sends CR NUL
      case 9:
        _tab();
      case 127:
      case 8:
        if (_cur > 0) {
          _line.removeAt(--_cur);
          _draw();
        }
      case 1:
        _cur = 0;
        _draw();
      case 5:
        _cur = _line.length;
        _draw();
      case 2:
        _move(-1);
      case 6:
        _move(1);
      case 3:
        _leave('^C');
        _gaveUp = true;
        if (_ask != null) return _answer('');
        if (onGiveUp != null) return onGiveUp!();
        _line = [];
        _cur = 0;
        _hist = history.length;
        _draw();
      case 4:
        if (_line.isEmpty && _ask != null) {
          _gaveUp = true;
          write('\r\n');
          _answer('');
        } else if (_line.isEmpty) {
          write('\r\n');
          onEnd();
        } else if (_cur < _line.length) {
          _line.removeAt(_cur);
          _draw();
        }
      case 11:
        _line = _line.sublist(0, _cur);
        _draw();
      case 21:
        _line = _line.sublist(_cur);
        _cur = 0;
        _draw();
      case 23:
        var i = _cur;
        while (i > 0 && _line[i - 1] == 32) {
          i--;
        }
        while (i > 0 && _line[i - 1] != 32) {
          i--;
        }
        _line.removeRange(i, _cur);
        _cur = i;
        _draw();
      case 12:
        write('\x1b[H\x1b[2J');
        _row = _endRow = 0;
        _draw();
      default:
        if (r >= 32) {
          _line.insert(_cur++, r);
          _draw();
        }
    }
    if (r != 13) _afterCr = r == 13;
  }

  void _escape(int r) {
    _esc.add(r);
    if (_esc.length == 2) {
      if (r != 91 && r != 79) _esc = []; // ESC [ or ESC O, else drop
      return;
    }
    // Parameters until a final byte (0x40..0x7E).
    if (r < 0x40 || r > 0x7e) {
      if (_esc.length > 8) _esc = [];
      return;
    }
    final params = String.fromCharCodes(_esc.sublist(2, _esc.length - 1));
    _esc = [];
    if (_keys != null) return;
    switch (String.fromCharCode(r)) {
      case 'A':
        _walk(-1);
      case 'B':
        _walk(1);
      case 'C':
        _move(1);
      case 'D':
        _move(-1);
      case 'H':
        _cur = 0;
        _draw();
      case 'F':
        _cur = _line.length;
        _draw();
      case '~':
        if (params == '3' && _cur < _line.length) {
          _line.removeAt(_cur);
          _draw();
        } else if (params == '1' || params == '7') {
          _cur = 0;
          _draw();
        } else if (params == '4' || params == '8') {
          _cur = _line.length;
          _draw();
        }
    }
  }

  void _move(int d) {
    final n = _cur + d;
    if (n < 0 || n > _line.length) return;
    _cur = n;
    _draw();
  }

  void _walk(int d) {
    if (_hidden || history.isEmpty) return;
    if (_hist == history.length) _typed = List.of(_line);
    final n = _hist + d;
    if (n < 0 || n > history.length) return;
    _hist = n;
    _line = n == history.length ? List.of(_typed) : history[n].runes.toList();
    _cur = _line.length;
    _draw();
  }

  /// How far down the cursor and the end are from where the line begins: a
  /// line longer than the terminal is wide takes several rows (a phone has 40
  /// columns).
  int _row = 0, _endRow = 0;

  int get _cols => width() < 1 ? 100000 : width();

  /// How many columns [s] takes: colors take none.
  static int seen(String s) => s.replaceAll(RegExp(r'\x1b\[[0-9;]*m'), '').runes.length;

  /// The color of an option Tab lists; set by the shell.
  String Function(String option)? paint;

  /// To the first row of the line, with everything from there on cleared.
  String _home() => '${_row > 0 ? '\x1b[${_row}A' : ''}\r${_endRow > 0 ? '\x1b[J' : ''}';

  /// Past the last row, for what comes below the line.
  void _leave([String mark = '']) {
    final down = _endRow - _row;
    write('${down > 0 ? '\x1b[${down}B' : ''}$mark\r\n');
    _row = _endRow = 0;
  }

  void _draw() {
    if (_stopped) return;
    final shown = _hidden ? '' : line;
    final lead = _ask == null ? prompt() : _askLabel;
    final w = _cols;
    final total = seen(lead) + shown.runes.length;
    final at = seen(lead) + (_hidden ? 0 : _cur);
    final from = _home();
    _endRow = total ~/ w;
    _row = at ~/ w;
    final b = StringBuffer('$from$lead$shown\x1b[K');
    // A full row leaves the cursor beside it: one more character makes the
    // terminal begin the next.
    if (total > 0 && total % w == 0) b.write(' \x1b[D');
    if (at < total) {
      if (_endRow == 0) {
        b.write('\x1b[${total - at}D');
      } else {
        if (_endRow > _row) b.write('\x1b[${_endRow - _row}A');
        b.write('\r');
        if (at % w > 0) b.write('\x1b[${at % w}C');
      }
    }
    write('$b');
  }

  /// Take the line just entered off the screen: what was said is shown the way
  /// everybody sees it, not a second time as it was typed.
  void unwrite() {
    final rows = (seen(prompt()) + _entered.runes.length) ~/ _cols + 1;
    write('\x1b[${rows}A\r\x1b[J');
  }

  String _entered = '';

  /// Print [text] (whole lines) while somebody may be typing: above the
  /// line they are on, which is drawn again as it was.
  void interject(String text) {
    if (_stopped) return;
    final t = text.replaceAll('\n', '\r\n');
    if (_busy) return write(t);
    write('${_home()}\x1b[K$t');
    _row = _endRow = 0;
    _draw();
  }

  /// Ask for a line from inside a command, shown as it is typed and not kept
  /// in the history. Null when the person gave up (Ctrl-C).
  /// [initial] is on the line already, to be corrected or sent again.
  Future<String?> askLine(String label, {String initial = ''}) async {
    _gaveUp = false;
    _line = initial.runes.toList();
    _cur = _line.length;
    final c = _ask = Completer<String>();
    _askLabel = label;
    _busy = false;
    _draw();
    scheduleMicrotask(_catchUp);
    final a = await c.future;
    return _gaveUp ? null : a;
  }

  bool _gaveUp = false;

  Future<void> _enter() async {
    final text = line;
    _leave();
    if (_ask != null) return _answer(text);
    _entered = text;
    _line = [];
    _cur = 0;
    if (text.trim().isNotEmpty &&
        (history.isEmpty || history.last != text)) {
      history.add(text);
      if (history.length > historyMax) history.removeAt(0);
    }
    _hist = history.length;
    _busy = true;
    try {
      await onLine(text);
    } catch (e) {
      write('error: $e\r\n');
    } finally {
      _busy = false;
    }
    _draw();
    _catchUp();
  }

  Future<void> _tab() async {
    final c = complete;
    if (c == null || _hidden) return;
    final again = _lastTab;
    _lastTab = true;
    final text = line;
    // Offsets in the text count UTF-16 units, the cursor counts characters.
    final at = String.fromCharCodes(_line.sublist(0, _cur)).length;
    _busy = true;
    final TermCompletion? done;
    try {
      done = await c(text, at);
    } finally {
      _busy = false;
      scheduleMicrotask(_catchUp);
    }
    if (done == null || done.options.isEmpty) {
      write('\x07');
      return;
    }
    final word = text.substring(done.start, at);
    final from = text.substring(0, done.start).runes.length;
    final opts = done.options;
    if (opts.length == 1) {
      final o = opts.first;
      _replace(from, o.endsWith('/') ? o : '$o ');
      return;
    }
    final common = _commonPrefix(opts);
    if (common.length > word.length) {
      _replace(from, common);
      return;
    }
    if (!again) {
      write('\x07');
      return;
    }
    if (done.labels.isEmpty) {
      _leave();
      write(columns(opts, width(), paint: paint));
    } else {
      final w = opts.fold(0, (m, o) => o.runes.length > m ? o.runes.length : m);
      _leave();
      for (final o in opts) {
        write('${paint?.call(o) ?? o}${' ' * (w - o.runes.length)}  ${done.labels[o] ?? ''}\r\n');
      }
    }
    _draw();
  }

  void _replace(int start, String text) {
    final before = String.fromCharCodes(_line.sublist(0, start));
    final after = String.fromCharCodes(_line.sublist(_cur));
    _line = '$before$text$after'.runes.toList();
    _cur = (before + text).runes.length;
    _draw();
  }

  static String _commonPrefix(List<String> s) {
    var p = s.first;
    for (final x in s.skip(1)) {
      var i = 0;
      while (i < p.length && i < x.length && p[i] == x[i]) {
        i++;
      }
      p = p.substring(0, i);
    }
    return p;
  }

  /// [names] laid out in columns across [width], as `ls` does; [paint] gives
  /// each its color without changing its place.
  static String columns(List<String> names, int width,
      {String Function(String name)? paint}) {
    if (names.isEmpty) return '';
    final w = names.map((n) => n.runes.length).reduce((a, b) => a > b ? a : b) + 2;
    final per = (width ~/ w).clamp(1, names.length);
    final rows = (names.length + per - 1) ~/ per;
    final out = StringBuffer();
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < per; c++) {
        final i = c * rows + r;
        if (i >= names.length) continue;
        final n = names[i];
        final last = c == per - 1 || (c + 1) * rows + r >= names.length;
        out.write(paint?.call(n) ?? n);
        if (!last) out.write(' ' * (w - n.runes.length));
      }
      out.write('\r\n');
    }
    return out.toString();
  }
}
