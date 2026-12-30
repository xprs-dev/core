/*
 * What the `xprs` command and the program that keeps the torrents of this
 * computer (torrent_keeper_io.dart) say to each other, over a socket that only
 * the person can open: one JSON object on a line.
 *
 *   command                          keeper
 *   {hello, version}              -> {hello, version, folder, others}
 *   {do: words, args, cwd, log}   -> {say} {busy} {err} ... {exit}
 *   {do: enough}                     Ctrl+C: what it asked for ends
 *   {do: folder, to?}             -> {folder} or {err}, then {exit}
 *   {do: shell, cwd, cols, rows, color, line?}
 *                                 -> {out} ... {exit}: the wapp of the torrents
 *                                    in a terminal, or one line of it
 *   {key}, {size}                    what is typed there (base64), and how
 *                                    large the terminal is now
 *   {shown, why?}                 <- {show, type?, n}: a file or an address on
 *                                    this computer, for a program of the person
 *                                    at the terminal; the answer to number n
 *   {do: stop}                    -> {say}, then the keeper ends
 *   {do: leave}                      ends for a newer version of itself
 *   {do: window}                  -> {window}, or {exit} when there is one: this
 *                                    is the program with the window; from here on
 *                                    both say what torrent_twin_io.dart lists
 *
 * A command that goes without {do: enough} is a terminal that was closed: what
 * it asked for goes on.
 *
 * Pure: the socket is the caller's.
 */
import 'dart:async';
import 'dart:convert';

/// The words above. A keeper of another number is replaced before anything is
/// asked of it.
const int kKeeperTalk = 1;

/// The longest line taken: a command line, or a list of files.
const int kKeeperLine = 1 << 20;

/// The lines of [bytes], each one JSON object; anything else is left out.
Stream<Map<String, Object?>> keeperLines(Stream<List<int>> bytes) => bytes
    .cast<List<int>>()
    .transform(const Utf8Decoder(allowMalformed: true))
    .transform(const LineSplitter())
    .map(keeperLine)
    .where((m) => m != null)
    .cast<Map<String, Object?>>();

Map<String, Object?>? keeperLine(String line) {
  if (line.isEmpty || line.length > kKeeperLine) return null;
  try {
    final j = jsonDecode(line);
    return j is Map<String, dynamic> ? j : null;
  } on FormatException {
    return null;
  }
}

String keeperSays(Map<String, Object?> m) => '${jsonEncode(m)}\n';

/// Where a command says what it does: a terminal, a file, a socket.
abstract interface class TorrentScreen {
  /// A line that stays.
  void say(String text);

  /// What is going on now: shown in place of the last one.
  void busy(String text);

  /// A line for the errors.
  void err(String text);
}

/// The run of one command.
class TorrentRun {
  final Completer<void> _enough = Completer<void>(), _left = Completer<void>();

  /// Ctrl+C: the person does not want it any more.
  void enough() {
    if (!_enough.isCompleted) _enough.complete();
  }

  /// The terminal is gone: nobody reads this, and it goes on.
  void left() {
    if (!_left.isCompleted) _left.complete();
  }

  bool get isEnough => _enough.isCompleted;
  bool get isLeft => _left.isCompleted;
  Future<void> get whenEnough => _enough.future;
  Future<void> get whenLeft => _left.future;
}

/// What a keeper has to do, so whether it may end.
typedef KeeperWork = ({int commands, int loading, int kept, int reading, bool gives});

extension KeeperWorkOver on KeeperWork {
  bool get none => commands == 0 && !goesOn;

  /// Something to do when nobody types.
  bool get goesOn => loading > 0 || kept > 0 || reading > 0 || gives;
}

/// Bytes as a person reads them.
String keeperSize(Object? bytes) {
  final n = int.tryParse('$bytes') ?? 0;
  if (n < 1000) return '$n B';
  const u = ['kB', 'MB', 'GB', 'TB'];
  var v = n / 1000;
  var i = 0;
  while (v >= 1000 && i < u.length - 1) {
    v /= 1000;
    i++;
  }
  return '${v.toStringAsFixed(v < 10 ? 1 : 0)} ${u[i]}';
}

/// The folder torrents are kept in when nobody says another one: where the
/// program with the window puts them, and in Termux the storage a person sees
/// in the phone, when Termux may use it ([shared]: `termux-setup-storage` made
/// the links there).
String keeperFolderFor(String home, {bool termux = false, bool shared = false}) =>
    termux && shared ? '$home/storage/shared/XPRS/Torrents' : '$home/XPRS/Torrents';
