/*
 * TelnetConnection -- one Telnet client, server side (RFC 854, 1073), only
 * what a terminal needs (app/docs/plan-ssh.md, D3): the server echoes, no
 * go-ahead, and the client says its window size.
 *
 * Pure: bytes come in through [feed], go out through [send]. Nothing here is
 * encrypted, and nothing here logs anybody in: TerminalDoor does.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../terminal/door_connection.dart';

class TelnetConnection implements DoorConnection, TextSession {
  static const int iac = 255, dont = 254, doo = 253, wont = 252, will = 251;
  static const int sb = 250, ayt = 246, se = 240;
  static const int optEcho = 1, optSga = 3, optNaws = 31;

  /// A subnegotiation longer than this is dropped.
  static const int maxSub = 64;

  final void Function(Uint8List bytes) send;
  final void Function() hangUp;

  /// The door takes the session from here (it asks for the login).
  final void Function(TelnetConnection c) session;

  TelnetConnection(
      {required this.send, required this.hangUp, required this.session});

  final StreamController<Uint8List> _input = StreamController(sync: true);
  final StreamController<void> _resized = StreamController.broadcast();
  bool _closed = false;
  int _state = 0; // 0 text, 1 after IAC, 2 after a verb, 3 in SB, 4 IAC in SB
  int _verb = 0;
  final List<int> _sub = [];

  int _cols = 80, _rows = 24;
  @override
  int get cols => _cols;
  int get rows => _rows;

  @override
  bool loggedIn = false;

  @override
  int lastTypedMs = DateTime.now().millisecondsSinceEpoch;

  @override
  Stream<Uint8List> get input => _input.stream;
  @override
  Stream<void> get resized => _resized.stream;

  @override
  void start() {
    send(Uint8List.fromList([
      iac, will, optEcho, //
      iac, will, optSga,
      iac, doo, optSga,
      iac, doo, optNaws,
    ]));
    session(this);
  }

  @override
  void feed(Uint8List bytes) {
    if (_closed) return;
    final text = BytesBuilder(copy: false);
    for (final b in bytes) {
      switch (_state) {
        case 0:
          if (b == iac) {
            _state = 1;
          } else {
            text.addByte(b);
          }
        case 1:
          _state = 0;
          if (b == iac) {
            text.addByte(b); // a doubled IAC is the byte itself
          } else if (b >= will && b <= dont) {
            _verb = b;
            _state = 2;
          } else if (b == sb) {
            _sub.clear();
            _state = 3;
          } else if (b == ayt) {
            writeText('\r\n[yes]\r\n');
          }
        case 2:
          _state = 0;
          _option(_verb, b);
        case 3:
          if (b == iac) {
            _state = 4;
          } else if (_sub.length < maxSub) {
            _sub.add(b);
          }
        case 4:
          if (b == iac) {
            if (_sub.length < maxSub) _sub.add(b);
            _state = 3;
          } else {
            _state = 0;
            if (b == se) _subDone();
          }
      }
    }
    if (text.isNotEmpty && !_input.isClosed) {
      lastTypedMs = DateTime.now().millisecondsSinceEpoch;
      _input.add(text.takeBytes());
    }
  }

  /// Only what we did not offer ourselves is answered, with a refusal: an
  /// answer to an answer would never end (RFC 854).
  void _option(int verb, int opt) {
    if (verb == doo && opt != optEcho && opt != optSga) {
      send(Uint8List.fromList([iac, wont, opt]));
    } else if (verb == will && opt != optSga && opt != optNaws) {
      send(Uint8List.fromList([iac, dont, opt]));
    }
  }

  void _subDone() {
    if (_sub.length < 5 || _sub[0] != optNaws) return;
    final c = (_sub[1] << 8) | _sub[2], r = (_sub[3] << 8) | _sub[4];
    if (c > 0) _cols = c;
    if (r > 0) _rows = r;
    if (!_resized.isClosed) _resized.add(null);
  }

  @override
  void writeText(String s) {
    // UTF-8 never holds a 255, so nothing needs doubling.
    if (!_closed) send(Uint8List.fromList(utf8.encode(s)));
  }

  @override
  void sendAway(String why) {
    writeText('\r\n$why\r\n');
    lost();
  }

  @override
  void close([int exitStatus = 0]) => lost();

  @override
  void lost() {
    if (_closed) return;
    _closed = true;
    _input.close();
    _resized.close();
    hangUp();
  }
}
