/*
 * What carries an SshClient: a TCP connection to a station's terminal door,
 * or any other [SshLine], bytes handed both ways. Nothing else: the keyboard, the screen and
 * the questions are the program's (services/terminal/client/).
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'ssh_client.dart';

/// What carries the bytes of an [SshClient]: a socket, or a channel of a
/// Reticulum link (services/terminal/client/).
abstract interface class SshLine {
  void send(Uint8List bytes);

  /// Close it, once what was sent went out.
  void hangUp();

  /// Hand over what arrives, and say when the other end is gone.
  void listen(void Function(Uint8List bytes) onBytes, void Function() onGone);
}

class _SocketLine implements SshLine {
  _SocketLine(this._s);
  final Socket _s;

  @override
  void send(Uint8List bytes) {
    try {
      _s.add(bytes);
    } catch (_) {
      // Closed under us: [onGone] follows from the listener.
    }
  }

  @override
  void hangUp() {
    _s.flush().catchError((Object _) {}).whenComplete(_s.destroy);
  }

  @override
  void listen(void Function(Uint8List bytes) onBytes, void Function() onGone) {
    _s.listen(onBytes,
        onError: (Object _) => onGone(), onDone: onGone, cancelOnError: true);
  }
}

class SshClientIo {
  /// The TCP connection to [host]:[port], before any SSH. Throws a
  /// [SocketException] when nothing answers within [timeout].
  static Future<SshLine> dial(String host, int port,
      {Duration timeout = const Duration(seconds: 20)}) async {
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    return _SocketLine(socket);
  }

  /// Starts the exchange on [line].
  static SshClient start(
    SshLine line, {
    required String user,
    required SshClientAsk ask,
    String term = 'xterm',
    int cols = 80,
    int rows = 24,
    int rekeyBytes = 1 << 30,
  }) {
    final client = SshClient(
      user: user,
      ask: ask,
      term: term,
      cols: cols,
      rows: rows,
      rekeyBytes: rekeyBytes,
      send: line.send,
      hangUp: line.hangUp,
    );
    line.listen(client.feed, client.lost);
    client.start();
    return client;
  }

  /// Connects to [host]:[port] and starts the exchange. Throws a
  /// [SocketException] when nothing answers within [timeout].
  static Future<SshClient> connect(
    String host,
    int port, {
    required String user,
    required SshClientAsk ask,
    String term = 'xterm',
    int cols = 80,
    int rows = 24,
    int rekeyBytes = 1 << 30,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final line = await dial(host, port, timeout: timeout);
    return start(line,
        user: user,
        ask: ask,
        term: term,
        cols: cols,
        rows: rows,
        rekeyBytes: rekeyBytes);
  }
}
