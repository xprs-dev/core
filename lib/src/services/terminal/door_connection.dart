/*
 * What a terminal door hands around: one client connection (SSH)
 * as the listener sees it, and one text session as the shell sees it.
 */
import 'dart:async';
import 'dart:typed_data';

/// One client connection, without its socket: bytes in through [feed].
abstract interface class DoorConnection {
  void start();
  void feed(Uint8List bytes);

  /// The client went away, or is sent away.
  void lost();

  /// Close it, saying why first.
  void sendAway(String why);

  /// When the person last typed or asked for something (ms since epoch);
  /// what a client sends by itself to keep a line open does not count.
  int get lastTypedMs;

  /// The person proved who they are; until then a deadline runs.
  bool get loggedIn;
}

/// One terminal, whatever carried it.
abstract interface class TextSession {
  /// The kind of terminal on the other end (`xterm`); empty: a program.
  String get term;
  int get cols;
  int get rows;
  Stream<Uint8List> get input;
  Stream<void> get resized;
  void writeText(String s);
  void close([int exitStatus = 0]);
}
