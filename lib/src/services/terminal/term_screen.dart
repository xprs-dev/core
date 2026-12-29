/*
 * TermScreen -- what a terminal shows, for a screen that draws it itself: the
 * text screen of a wapp played on a station (station_text_client.dart), drawn
 * by the app in a fixed-width font.
 *
 * Pure: text in through [write], rows of characters with their colours out.
 * It knows what the shell of a station writes (TermShell, TermLine, WappText)
 * and no more: letters, CR, LF, backspace, tab, the cursor moved by rows and
 * columns, a line or the rest of the screen cleared, a new page, and colours
 * (bold, dim, the 16 and the 256). Every character takes one column, as the
 * plain ASCII the wapps draw with does.
 */

/// A run of characters in one style.
class TermRun {
  const TermRun(this.text, this.fg, this.bg, this.bold, this.dim);
  final String text;

  /// One of the 256 colours, or -1 for the colour of the screen.
  final int fg, bg;
  final bool bold, dim;
}

class TermScreen {
  TermScreen({this.cols = 80, this.rows = 24, this.keep = 800});

  int cols, rows;

  /// Rows kept above the screen, to scroll back to.
  final int keep;

  final List<List<int>> _chars = [[]];
  final List<List<int>> _styles = [[]];
  int _cy = 0, _cx = 0, _top = 0;
  bool _wrap = false;
  int _style = 0;
  String _esc = '';

  /// Moves with everything written.
  int revision = 0;

  int get length => _chars.length;
  int get cursorRow => _cy;
  int get cursorCol => _cx;

  static const int _bold = 1 << 18, _dim = 1 << 19, _inverse = 1 << 20;
  static int _fgOf(int s) => (s & 0x1ff) - 1;
  static int _bgOf(int s) => ((s >> 9) & 0x1ff) - 1;

  void resize(int c, int r) {
    cols = c < 1 ? 1 : c;
    rows = r < 1 ? 1 : r;
    if (_cx >= cols) _cx = cols - 1;
    revision++;
  }

  void clear() {
    _chars
      ..clear()
      ..add([]);
    _styles
      ..clear()
      ..add([]);
    _cy = _cx = _top = 0;
    _wrap = false;
    _style = 0;
    _esc = '';
    revision++;
  }

  /// The first row of the page the cursor is addressed in.
  int get _page {
    final last = _chars.length - rows;
    return _top > last ? _top : (last < 0 ? 0 : last);
  }

  void _need(int row) {
    while (_chars.length <= row) {
      _chars.add([]);
      _styles.add([]);
    }
    final over = _chars.length - (keep + rows);
    if (over > 0) {
      _chars.removeRange(0, over);
      _styles.removeRange(0, over);
      _cy -= over;
      _top = _top - over < 0 ? 0 : _top - over;
      if (_cy < 0) _cy = 0;
    }
  }

  void _put(int r) {
    if (_wrap) {
      _wrap = false;
      _cx = 0;
      _cy++;
    }
    _need(_cy);
    final c = _chars[_cy], s = _styles[_cy];
    while (c.length < _cx) {
      c.add(0x20);
      s.add(0);
    }
    if (_cx < c.length) {
      c[_cx] = r;
      s[_cx] = _style;
    } else {
      c.add(r);
      s.add(_style);
    }
    if (_cx + 1 >= cols) {
      _wrap = true;
    } else {
      _cx++;
    }
  }

  void write(String text) {
    for (final r in text.runes) {
      if (_esc.isNotEmpty) {
        _inEscape(r);
        continue;
      }
      switch (r) {
        case 0x1b:
          _esc = '\x1b';
        case 0x0d:
          _cx = 0;
          _wrap = false;
        case 0x0a:
          _wrap = false;
          _cy++;
          _need(_cy);
        case 0x08:
          _wrap = false;
          if (_cx > 0) _cx--;
        case 0x09:
          final to = (_cx ~/ 8 + 1) * 8;
          _cx = to >= cols ? cols - 1 : to;
        default:
          if (r >= 0x20 && r != 0x7f) _put(r);
      }
    }
    revision++;
  }

  void _inEscape(int r) {
    final ch = String.fromCharCode(r);
    if (_esc == '\x1b') {
      if (ch == '[' || ch == ']') {
        _esc += ch;
      } else {
        _esc = ''; // a two-byte sequence: nothing of it is shown
      }
      return;
    }
    if (_esc.startsWith('\x1b]')) {
      // A title or the like: to its end (BEL, or ESC \).
      if (r == 0x07 || (ch == '\\' && _esc.endsWith('\x1b'))) {
        _esc = '';
      } else if (_esc.length < 256) {
        _esc += ch;
      } else {
        _esc = '';
      }
      return;
    }
    if (r >= 0x40 && r <= 0x7e) {
      final params = _esc.substring(2);
      _esc = '';
      _csi(ch, params);
    } else if (_esc.length < 64) {
      _esc += ch;
    } else {
      _esc = '';
    }
  }

  void _csi(String what, String params) {
    if (params.startsWith('?')) return; // modes of a real terminal
    final p = [for (final x in params.split(';')) int.tryParse(x) ?? 0];
    final n = p.isEmpty || p[0] == 0 ? 1 : p[0];
    _wrap = false;
    switch (what) {
      case 'A':
        _cy = _cy - n < 0 ? 0 : _cy - n;
      case 'B':
        _cy += n;
        _need(_cy);
      case 'C':
        _cx = _cx + n >= cols ? cols - 1 : _cx + n;
      case 'D':
        _cx = _cx - n < 0 ? 0 : _cx - n;
      case 'G':
        _cx = (n - 1).clamp(0, cols - 1);
      case 'H' || 'f':
        final col = p.length > 1 && p[1] > 0 ? p[1] : 1;
        _cy = _page + n - 1;
        _cx = (col - 1).clamp(0, cols - 1);
        _need(_cy);
      case 'J':
        final how = p.isEmpty ? 0 : p[0];
        if (how == 2 || how == 3) {
          // A new page below everything written so far, which stays to
          // scroll back to.
          while (_chars.length > 1 && _chars.last.isEmpty) {
            _chars.removeLast();
            _styles.removeLast();
          }
          _top = _chars.length;
          _cy = _top;
          _cx = 0;
          _need(_cy);
        } else if (how == 0) {
          _need(_cy);
          _cut(_cy, _cx);
          if (_chars.length > _cy + 1) {
            _chars.removeRange(_cy + 1, _chars.length);
            _styles.removeRange(_cy + 1, _styles.length);
          }
        }
      case 'K':
        final how = p.isEmpty ? 0 : p[0];
        _need(_cy);
        if (how == 0) {
          _cut(_cy, _cx);
        } else if (how == 2) {
          _cut(_cy, 0);
        } else {
          final c = _chars[_cy], s = _styles[_cy];
          for (var i = 0; i <= _cx && i < c.length; i++) {
            c[i] = 0x20;
            s[i] = 0;
          }
        }
      case 'm':
        _sgr(params.isEmpty ? const [0] : p);
    }
  }

  void _cut(int row, int from) {
    final c = _chars[row];
    if (from < c.length) {
      c.removeRange(from, c.length);
      _styles[row].removeRange(from, _styles[row].length);
    }
  }

  void _sgr(List<int> p) {
    for (var i = 0; i < p.length; i++) {
      final v = p[i];
      if (v == 0) {
        _style = 0;
      } else if (v == 1) {
        _style |= _bold;
      } else if (v == 2) {
        _style |= _dim;
      } else if (v == 7) {
        _style |= _inverse;
      } else if (v == 22) {
        _style &= ~(_bold | _dim);
      } else if (v == 27) {
        _style &= ~_inverse;
      } else if (v >= 30 && v <= 37) {
        _style = (_style & ~0x1ff) | (v - 30 + 1);
      } else if (v >= 90 && v <= 97) {
        _style = (_style & ~0x1ff) | (v - 90 + 8 + 1);
      } else if (v == 39) {
        _style &= ~0x1ff;
      } else if (v >= 40 && v <= 47) {
        _style = (_style & ~(0x1ff << 9)) | ((v - 40 + 1) << 9);
      } else if (v >= 100 && v <= 107) {
        _style = (_style & ~(0x1ff << 9)) | ((v - 100 + 8 + 1) << 9);
      } else if (v == 49) {
        _style &= ~(0x1ff << 9);
      } else if ((v == 38 || v == 48) && i + 2 < p.length && p[i + 1] == 5) {
        final c = p[i + 2].clamp(0, 255) + 1;
        _style = v == 38
            ? (_style & ~0x1ff) | c
            : (_style & ~(0x1ff << 9)) | (c << 9);
        i += 2;
      } else if ((v == 38 || v == 48) && i + 4 < p.length && p[i + 1] == 2) {
        i += 4; // a colour by its parts: not one of the 256, left as it is
      }
    }
  }

  /// Row [row] as it reads, with nothing after its last character.
  String textOf(int row) =>
      row < 0 || row >= _chars.length ? '' : String.fromCharCodes(_chars[row]);

  /// Everything, a line for each row: what a test, or a copy, reads.
  String get text => [for (var i = 0; i < _chars.length; i++) textOf(i)].join('\n');

  /// Row [row] in runs of one style each.
  List<TermRun> runsOf(int row) {
    if (row < 0 || row >= _chars.length) return const [];
    final c = _chars[row], s = _styles[row];
    final out = <TermRun>[];
    var from = 0;
    for (var i = 1; i <= c.length; i++) {
      if (i < c.length && s[i] == s[from]) continue;
      if (i > from) {
        final st = s[from];
        final inv = st & _inverse != 0;
        out.add(TermRun(String.fromCharCodes(c, from, i), inv ? _bgOf(st) : _fgOf(st),
            inv ? (_fgOf(st) < 0 ? 7 : _fgOf(st)) : _bgOf(st), st & _bold != 0, st & _dim != 0));
      }
      from = i;
    }
    return out;
  }

  /// One of the 256 colours of a terminal as 0xRRGGBB.
  static int rgbOf(int index) {
    const base = [
      0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5, //
      0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xffffff,
    ];
    final i = index.clamp(0, 255);
    if (i < 16) return base[i];
    if (i >= 232) {
      final v = 8 + (i - 232) * 10;
      return (v << 16) | (v << 8) | v;
    }
    final n = i - 16;
    int part(int x) => x == 0 ? 0 : 55 + x * 40;
    return (part(n ~/ 36) << 16) | (part((n ~/ 6) % 6) << 8) | part(n % 6);
  }
}
