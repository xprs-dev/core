/*
 * The socket of an SshClient: one TCP connection to a station's terminal
 * door, bytes handed both ways. Nothing else: the keyboard, the screen and
 * the questions are the program's (services/terminal/client/).
 */
import 'dart:async';
import 'dart:io';

import 'ssh_client.dart';

class SshClientIo {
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
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    late final SshClient client;
    client = SshClient(
      user: user,
      ask: ask,
      term: term,
      cols: cols,
      rows: rows,
      rekeyBytes: rekeyBytes,
      send: (b) {
        try {
          socket.add(b);
        } catch (_) {
          // Closed under us: [lost] follows from the listener below.
        }
      },
      hangUp: () {
        socket.flush().catchError((Object _) {}).whenComplete(socket.destroy);
      },
    );
    socket.listen(
      client.feed,
      onError: (Object _) => client.lost(),
      onDone: client.lost,
      cancelOnError: true,
    );
    client.start();
    return client;
  }
}
