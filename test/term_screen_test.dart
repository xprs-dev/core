import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/term_screen.dart';

void main() {
  test('lines, carriage return and a wrap at the last column', () {
    final s = TermScreen(cols: 10, rows: 5)..write('hello\r\nworld');
    expect(s.text, 'hello\nworld');
    s.write('\rW');
    expect(s.textOf(1), 'World');
    // The eleventh character goes to the next row; the tenth alone does not
    // move the cursor there yet.
    final w = TermScreen(cols: 10, rows: 5)..write('0123456789');
    expect(w.length, 1);
    expect(w.cursorRow, 0);
    w.write('ab');
    expect(w.text, '0123456789\nab');
  });

  test('a line edited in place: left, clear to the end, backspace', () {
    final s = TermScreen(cols: 40, rows: 5)..write('x1abcd@x3n5k5:/games\$ plya');
    s.write('\x1b[2D\x1b[Kay');
    expect(s.textOf(0), 'x1abcd@x3n5k5:/games\$ play');
    s.write('\b\b\b\b\x1b[Klook');
    expect(s.textOf(0), 'x1abcd@x3n5k5:/games\$ look');
  });

  test('a picture that moves: up, back to the start, the rest cleared', () {
    final s = TermScreen(cols: 40, rows: 10)..write('before\r\n');
    s.write('frame 1 a\r\nframe 1 b\r\n');
    s.write('\x1b[2A\r\x1b[J');
    s.write('frame 2 a\r\nframe 2 b\r\n');
    expect(s.text, 'before\nframe 2 a\nframe 2 b\n');
  });

  test('a new page keeps what was written to scroll back to', () {
    final s = TermScreen(cols: 20, rows: 4)..write('one\r\ntwo\r\n');
    s.write('\x1b[H\x1b[2J');
    s.write('fresh');
    expect(s.text, 'one\ntwo\nfresh');
    // Home is the top of the new page, not of what was there before.
    s.write('\x1b[HF');
    expect(s.textOf(2), 'Fresh');
  });

  test('colours: the 16, the 256, bold, and back to plain', () {
    final s = TermScreen(cols: 40, rows: 4)
      ..write('a\x1b[1;32mb\x1b[0mc\x1b[38;5;208md\x1b[39me\x1b[2mf');
    final r = s.runsOf(0);
    expect(r.map((x) => x.text).join(), 'abcdef');
    expect([for (final x in r) x.fg], [-1, 2, -1, 208, -1, -1]);
    expect(r[1].bold, isTrue);
    expect(r[2].bold, isFalse);
    expect(r[5].dim, isTrue);
    expect(TermScreen.rgbOf(208), 0xff8700);
    expect(TermScreen.rgbOf(232), 0x080808);
    expect(TermScreen.rgbOf(2), 0x0dbc79);
  });

  test('what a real terminal is told and a screen ignores', () {
    final s = TermScreen(cols: 40, rows: 4)
      ..write('\x1b]0;a title\x07a\x1b[?25lb\x1b=c\x07');
    expect(s.text, 'abc');
    // A sequence cut in two calls.
    s.write('\x1b[3');
    s.write('1mred');
    expect(s.runsOf(0).last.fg, 1);
  });

  test('no more rows are kept than asked', () {
    final s = TermScreen(cols: 10, rows: 3, keep: 5);
    for (var i = 0; i < 40; i++) {
      s.write('row $i\r\n');
    }
    expect(s.length, lessThanOrEqualTo(8));
    expect(s.text.contains('row 39'), isTrue);
    expect(s.text.contains('row 3\n'), isFalse);
  });
}
