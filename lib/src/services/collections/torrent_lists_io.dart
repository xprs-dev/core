/*
 * The piece lists of large files (XPRS.md 7.7.2): the SHA-256 of each piece,
 * 32 bytes, one after another. Cut in the pass that hashes the file, kept
 * beside the torrents as a file named by the list's own hash, and served by
 * that hash like any file, so whoever downloads can check every piece on
 * its own, whoever sent it. The torrent's catalog names it, signed.
 *
 * A file under [from] has none: it is fetched whole and checked whole.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../folders/folder_event.dart' show pieceSizeForFile;

class TorrentLists {
  TorrentLists._();

  /// Files of this size and up have a piece list.
  static const int from = 4 << 20;

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  /// What a hasher answers for one file: its hash, and behind a bar its
  /// piece list. The Android one builds the same (FileHashBridge.kt).
  static String join(String shaHex, Uint8List? list) =>
      list == null ? shaHex : '$shaHex|${base64.encode(list)}';

  /// The parts of [join]: the file's hash and its piece list's, the list
  /// itself kept in [dir].
  static (String?, String?) take(String? said, String dir) {
    if (said == null) return (null, null);
    final bar = said.indexOf('|');
    if (bar < 0) return (said, null);
    return (
      said.substring(0, bar),
      keep(dir, base64.decode(said.substring(bar + 1)))
    );
  }

  /// Keeps [list] in [dir]; its hash (hex).
  static String keep(String dir, Uint8List list) {
    final ph = _hex(crypto.sha256.convert(list).bytes);
    final f = File(pathOf(dir, ph));
    if (!f.existsSync()) {
      f.parent.createSync(recursive: true);
      File('${f.path}.part')
        ..writeAsBytesSync(list)
        ..renameSync(f.path);
    }
    return ph;
  }

  static String pathOf(String dir, String ph) =>
      '$dir/${ph.substring(0, 2)}/$ph.xpl';

  /// The first [max] bytes of a list kept at [path] (32 bytes a piece: 32 KiB
  /// for a file of a gigabyte), read as they come from the disk.
  static Future<Uint8List> read(String path, int max) async {
    final b = BytesBuilder(copy: false);
    await for (final part in File(path).openRead(0, max)) {
      b.add(part);
    }
    return b.takeBytes();
  }

  /// Cuts a file of [size] bytes while it is read, or null when it needs no
  /// list.
  static PieceCutter? cutterFor(int size) =>
      size < from ? null : PieceCutter(pieceSizeForFile(size));
}

/// Hashes each piece of the bytes passed through it.
class PieceCutter {
  PieceCutter(this.pieceSize);
  final int pieceSize;
  final BytesBuilder _list = BytesBuilder(copy: false);
  _One? _sink;
  ByteConversionSink? _hash;
  int _in = 0;

  void add(Uint8List buf, int n) {
    var at = 0;
    while (at < n) {
      final h = _hash ??= crypto.sha256.startChunkedConversion(_sink = _One());
      final k = pieceSize - _in < n - at ? pieceSize - _in : n - at;
      h.add(Uint8List.sublistView(buf, at, at + k));
      at += k;
      _in += k;
      if (_in == pieceSize) _end();
    }
  }

  void _end() {
    _hash!.close();
    _list.add(_sink!.value!.bytes);
    _hash = null;
    _in = 0;
  }

  Uint8List close() {
    if (_in > 0) _end();
    return _list.takeBytes();
  }
}

class _One implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest d) => value = d;
  @override
  void close() {}
}
