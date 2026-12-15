// A restarted ESP32 on a cable: its banner comes in the first second, its
// console task only at the end of the boot (an ESP32-C3 archiver with a full
// index: 143 s). Nothing may be written in between: the boot's splash steps
// read the console and throw the bytes away, and the end of a line that
// survives reaches the console as single keys, W among them, which wipes the
// station's archive.
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/flash/serial/serial_port.dart';
import 'package:xprs_core/src/services/flash/station_console.dart';

/// A board that prints its banner on the first read and the end of its boot
/// after [bootReads] reads (never when null). Its console answers `cfg get`
/// once the boot has ended; [early] counts the bytes written before that.
class BootingBoard extends SerialPort {
  BootingBoard({this.bootReads, this.banner = true});
  final int? bootReads;
  final bool banner;
  final _rx = <int>[];
  int _reads = 0;
  int early = 0;
  String _line = '';
  bool get _up => !banner || (bootReads != null && _reads > bootReads!);

  void _say(String s) => _rx.addAll(utf8.encode(s));

  @override
  Future<void> open(int baud) async {}
  @override
  Future<Uint8List> read(int max, int timeoutMs) async {
    _reads++;
    if (banner && _reads == 1) _say('I (412) xprs: esp32c3-mini XPRS station X3SQS6 — headless\n');
    if (banner && _reads == 2) _say('I (900) xprsidx: loading 13 segments\n');
    if (banner && bootReads != null && _reads == bootReads! + 1) {
      _say('I (143000) xprs: heap after boot: internal 21484 (largest 9000, min 1484)\n');
    }
    await Future<void>.delayed(Duration.zero);
    final n = _rx.length < max ? _rx.length : max;
    final out = Uint8List.fromList(_rx.sublist(0, n));
    _rx.removeRange(0, n);
    return out;
  }

  @override
  Future<void> write(Uint8List data) async {
    if (!_up) {
      early += data.length;
      return;
    }
    for (final c in latin1.decode(data).split('')) {
      if (c == '\n') {
        final l = _line;
        _line = '';
        if (l.startsWith('cfg get ')) {
          final k = l.substring(8).trim();
          _say(k == 'own1' ? 'own1=npub1${'q' * 58}\n' : k == 'name' ? 'name=bench-c3\n' : '$k=\n');
        }
      } else {
        _line += c;
      }
    }
  }

  @override
  Future<void> setDtr(bool on) async {}
  @override
  Future<void> setRts(bool on) async {}
  @override
  Future<void> setBaud(int baud) async {}
  @override
  Future<void> flushInput() async {}
  @override
  Future<void> close() async {}
  @override
  bool get isOpen => true;
}

Future<void> _now(int ms) async {}

void main() {
  test('a slow boot is waited out, and nothing is written before it ends', () async {
    final board = BootingBoard(bootReads: 400);
    final notes = <String>[];
    final st = await readStationOverConsole(board,
        sleep: _now, answerMs: 200, bootWaitMs: 2000, startMaxMs: 20000, note: notes.add);
    expect(board.early, 0);
    expect(st.answered, isTrue);
    expect(st.station, 'X3SQS6');
    expect(st.name, 'bench-c3');
    expect(notes, isNotEmpty);
  });

  test('a boot that does not end in time gets nothing written', () async {
    final board = BootingBoard();
    final st = await readStationOverConsole(board,
        sleep: _now, answerMs: 50, bootWaitMs: 500, startMaxMs: 300);
    expect(board.early, 0);
    expect(st.answered, isFalse);
    expect(st.station, 'X3SQS6');
  });

  test('settings are not written into a board that is still starting', () async {
    final board = BootingBoard();
    final r = await setUpOverConsole(board, const ConsoleSetup({'nick': 'bench-c3'}),
        sleep: _now, answerMs: 50, bootWaitMs: 500, startMaxMs: 300);
    expect(board.early, 0);
    expect(r.ok, isFalse);
  });

  test('a board that was running already is asked at once', () async {
    final board = BootingBoard(banner: false);
    final st = await readStationOverConsole(board, sleep: _now, answerMs: 200, bootWaitMs: 100);
    expect(st.answered, isTrue);
    expect(st.name, 'bench-c3');
  });
}
