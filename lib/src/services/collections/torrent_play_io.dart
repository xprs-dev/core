/*
 * A file played while it is still being downloaded.
 *
 * A player wants an address it can read from anywhere in the file, and does
 * not know that some of it is not here yet. It gets one on this device
 * (127.0.0.1, a port of its own, a secret in the path, so no other program
 * or page can guess it) and is answered with what is here; where a piece is
 * missing the answer waits, and the download goes on from there
 * ([TorrentPlay.wanted]).
 *
 * Reading, waiting and sending are in the isolate `torrent-play`
 * (performance.md 8.58); it hears of each piece that is written. It is
 * started by the first file and ends [idle] after the last word of a player.
 */
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:zx/zx.dart' show ZxRangeReader;

/// What is played as what. A type a player does not know is not offered.
const Map<String, String> playTypes = {
  'mp4': 'video/mp4', 'm4v': 'video/mp4', 'mov': 'video/quicktime', //
  'mkv': 'video/x-matroska', 'webm': 'video/webm', 'avi': 'video/x-msvideo',
  'ogv': 'video/ogg', 'ts': 'video/mp2t', '3gp': 'video/3gpp',
  'mpg': 'video/mpeg', 'mpeg': 'video/mpeg',
  'mp3': 'audio/mpeg', 'm4a': 'audio/mp4', 'aac': 'audio/aac', //
  'ogg': 'audio/ogg', 'oga': 'audio/ogg', 'opus': 'audio/ogg',
  'flac': 'audio/flac', 'wav': 'audio/wav',
};

String playTypeOf(String name) =>
    playTypes[name.split('.').last.toLowerCase()] ?? '';

/// A file as the player's door knows it.
class PlayFile {
  const PlayFile({
    required this.sha,
    required this.name,
    required this.file,
    required this.size,
    required this.pieceSize,
    required this.pieces,
  });

  /// Hash, file name, where it lies when it is whole (`<file>.part` before).
  final String sha, name, file;
  final int size, pieceSize;

  /// What is here; null: all of it.
  final Set<int>? pieces;
}

class TorrentPlay {
  TorrentPlay._();
  static final TorrentPlay instance = TorrentPlay._();
  static TorrentPlay debugFresh() => TorrentPlay._();

  /// Before `<archive>|<entry>`: a file inside a ZX archive.
  static const String inZx = 'zx|';

  static Duration idle = const Duration(minutes: 10);

  /// A player waits for this byte of a file.
  void Function(String sha, int fromByte)? wanted;

  Future<_Door?>? _starting;
  _Door? _door;
  final Set<String> _playing = {};

  /// Whether a player was given this file: pieces are told only then.
  bool plays(String sha) => _playing.contains(sha);

  /// Makes ready for [sha]: from now on [plays] it. False when there is no
  /// door to be had.
  Future<bool> open(String sha) async {
    if (await (_starting ??= _start()) == null) return false;
    _playing.add(sha);
    return true;
  }

  /// The address of [f], for a player on this device; after [open].
  Uri? urlOf(PlayFile f) {
    final d = _door;
    if (d == null) return null;
    d.to.send(['file', f.sha, f.name, f.file, f.size, f.pieceSize, f.pieces?.toList()]);
    return Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: d.port,
        pathSegments: [d.secret, f.sha, f.name]);
  }

  /// Piece [i] of [sha] is written.
  void piece(String sha, int i) => _door?.to.send(['piece', sha, i]);

  /// A file without pieces is here up to [bytes].
  void upTo(String sha, int bytes) => _door?.to.send(['upTo', sha, bytes]);
  void whole(String sha) => _door?.to.send(['whole', sha]);

  /// It is not coming: who waits is let go.
  void gone(String sha) {
    if (_playing.remove(sha)) _door?.to.send(['gone', sha]);
  }

  void stop() => _door?.to.send(['stop']);

  Future<_Door?> _start() async {
    final port = ReceivePort();
    final up = Completer<_Door?>();
    port.listen((m) {
      if (m is List && m[0] == 'up') {
        up.complete(_door = _Door(m[1] as SendPort, m[2] as int, m[3] as String));
      } else if (m is List && m[0] == 'want') {
        wanted?.call(m[1] as String, m[2] as int);
      } else if (m == null) {
        port.close();
        _door = null;
        _starting = null;
        _playing.clear();
        if (!up.isCompleted) up.complete(null);
      }
    });
    await Isolate.spawn(_serve, (port.sendPort, idle),
        debugName: 'torrent-play', onExit: port.sendPort);
    return up.future;
  }
}

class _Door {
  _Door(this.to, this.port, this.secret);
  final SendPort to;
  final int port;
  final String secret;
}

// ── The isolate ────────────────────────────────────────────────────────────

class _Playing {
  _Playing(this.name, this.file, this.size, this.pieceSize, this.pieces);
  final String name, file;
  final int size, pieceSize;
  Set<int>? pieces; // null: whole
  int prefix = 0;
  bool gone = false;
  Completer<void> _more = Completer<void>();

  void changed() {
    final c = _more;
    _more = Completer<void>();
    c.complete();
  }

  Future<void> get more => _more.future;

  /// How far it goes on without a gap from [at].
  int upTo(int at) {
    final p = pieces;
    if (p == null) return size;
    if (at < prefix) return prefix;
    var i = at ~/ pieceSize;
    while (p.contains(i)) {
      i++;
    }
    return max(at, min(size, i * pieceSize));
  }
}

Future<void> _serve((SendPort, Duration) a) async {
  final (out, idle) = a;
  final files = <String, _Playing>{};
  final r = Random.secure();
  final secret = List.generate(
      24, (_) => 'abcdefghijkmnpqrstuvwxyz23456789'[r.nextInt(32)]).join();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final inbox = ReceivePort();
  var open = 0;
  Timer? end;
  void stop() {
    unawaited(server.close(force: true));
    for (final f in files.values) {
      f
        ..gone = true
        ..changed();
    }
    inbox.close();
    end?.cancel();
    for (final a in _archives.values) {
      unawaited(a.then((r) => r.close(), onError: (Object _) {}));
    }
    _archives.clear();
  }

  void rest() {
    end?.cancel();
    if (open == 0) end = Timer(idle, stop);
  }

  inbox.listen((m) {
    m as List;
    if (m[0] == 'stop') return stop();
    final sha = m[1] as String;
    final f = files[sha];
    switch (m[0]) {
      case 'file':
        // The same file again (played once more): who reads it now goes on.
        f?.gone = true;
        files[sha] = _Playing(m[2] as String, m[3] as String, m[4] as int,
            m[5] as int, (m[6] as List?)?.cast<int>().toSet());
        f?.changed();
        rest();
      case 'piece':
        f?.pieces?.add(m[2] as int);
        f?.changed();
      case 'upTo':
        f?.prefix = m[2] as int;
        f?.changed();
      case 'whole':
        f?.pieces = null;
        f?.changed();
      case 'gone':
        files.remove(sha);
        f?.gone = true;
        f?.changed();
    }
  });
  out.send(['up', inbox.sendPort, server.port, secret]);
  rest();
  await for (final q in server) {
    open++;
    end?.cancel();
    unawaited(_answer(q, files, secret, (sha, at) => out.send(['want', sha, at]))
        .catchError((Object _) async {
      // The player went away, or what it waits for is not coming: shorter
      // than announced, so it is closed and known to be cut.
      try {
        await q.response.close();
      } catch (_) {/* that is how it says so */}
    })
        .whenComplete(() {
      open--;
      rest();
    }));
  }
}

/// `bytes=a-b`, `a-`, `-n` of a file of [size]; null when it asks for
/// nothing there is.
({int from, int to})? playRange(String h, int size) {
  final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(h.trim());
  if (m == null || (m[1]!.isEmpty && m[2]!.isEmpty)) return null;
  if (m[1]!.isEmpty) {
    final n = int.parse(m[2]!);
    return n == 0 ? null : (from: max(0, size - n), to: size);
  }
  final from = int.parse(m[1]!);
  final to = m[2]!.isEmpty ? size : min(size, int.parse(m[2]!) + 1);
  return from >= size || to <= from ? null : (from: from, to: to);
}

Future<void> _answer(HttpRequest q, Map<String, _Playing> files, String secret,
    void Function(String sha, int at) want) async {
  final a = q.response;
  final at = q.uri.pathSegments;
  final sha = at.length >= 2 ? at[1] : '';
  final f = at.isNotEmpty && at[0] == secret ? files[sha] : null;
  if (f == null || (q.method != 'GET' && q.method != 'HEAD')) {
    a.statusCode = f == null ? HttpStatus.notFound : HttpStatus.methodNotAllowed;
    await a.close();
    return;
  }
  var from = 0, to = f.size;
  final range = q.headers.value(HttpHeaders.rangeHeader);
  a.headers
    ..set(HttpHeaders.acceptRangesHeader, 'bytes')
    ..set(HttpHeaders.cacheControlHeader, 'no-store')
    ..set('X-Content-Type-Options', 'nosniff')
    ..set(HttpHeaders.contentTypeHeader,
        playTypeOf(f.name).isEmpty ? 'application/octet-stream' : playTypeOf(f.name));
  if (range != null) {
    final r = playRange(range, f.size);
    if (r == null) {
      a
        ..statusCode = HttpStatus.requestedRangeNotSatisfiable
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */${f.size}');
      await a.close();
      return;
    }
    from = r.from;
    to = r.to;
    a
      ..statusCode = HttpStatus.partialContent
      ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${to - 1}/${f.size}');
  }
  a
    ..contentLength = to - from
    ..bufferOutput = false;
  if (q.method == 'HEAD') {
    await a.close();
    return;
  }
  var left = false;
  unawaited(a.done.then((_) => left = true, onError: (Object _) {
    left = true;
    f.changed(); // who waits below looks up and sees it
  }));
  var asked = -1;
  while (from < to && !left) {
    final here = min(to, f.upTo(from));
    if (here <= from) {
      if (f.gone) throw const HttpException('not coming');
      if (asked != from) want(sha, asked = from);
      await f.more;
      continue;
    }
    final b = await _read(f, from, min(here - from, 256 << 10));
    if (b.isEmpty) throw const HttpException('not there');
    a.add(b);
    await a.flush(); // as fast as the player takes it
    from += b.length;
  }
  await a.close();
}

/// The archives something is played out of, open until this isolate ends.
final Map<String, Future<ZxRangeReader>> _archives = {};

/// Opened for each read: the download renames the file when it is whole, and
/// one that is open cannot be renamed on Windows.
Future<Uint8List> _read(_Playing f, int at, int n) async {
  if (f.file.startsWith(TorrentPlay.inZx)) {
    final cut = f.file.lastIndexOf('|');
    final zx = f.file.substring(TorrentPlay.inZx.length, cut);
    final r = await (_archives[zx] ??= ZxRangeReader.open(zx));
    return await r.read(f.file.substring(cut + 1), at, n) ?? Uint8List(0);
  }
  for (final p in f.pieces == null
      ? [f.file, '${f.file}.part']
      : ['${f.file}.part', f.file]) {
    RandomAccessFile? r;
    try {
      r = await File(p).open();
      await r.setPosition(at);
      final b = await r.read(n);
      if (b.isNotEmpty) return b;
    } on FileSystemException {
      // the other name
    } finally {
      await r?.close();
    }
  }
  return Uint8List(0);
}
