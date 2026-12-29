/*
 * A file being downloaded, on disk: `<file>.part` at its full size, each
 * verified piece written at its place, and `<file>.part.have`, four bytes for
 * every piece written, appended (never rewritten: a terabyte has a million
 * pieces). A worker isolate of its own checks and writes them, so neither
 * the hashing nor the disk is felt on the screen (performance.md 8.1).
 */
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show pieceCountFor;

import '../folders/folder_event.dart' show pieceSizeForFile;
import 'torrent_lists_io.dart';

class TorrentPart {
  TorrentPart._(this.path, this._iso, this._to, this._from);

  final String path;
  final Isolate _iso;
  final SendPort _to;
  final ReceivePort _from;
  final Map<int, Completer<bool>> _waiting = {};
  int _n = 0;
  bool _closed = false;

  static String haveOf(String part) => '$part.have';

  /// The pieces already in [part], as the last run left them.
  static Future<Set<int>> have(String part, int size) async {
    final f = File(haveOf(part));
    final p = File(part);
    if (!await p.exists() || await p.length() != size || !await f.exists()) {
      return {};
    }
    // Four bytes a piece, one entry each (a few more after a power cut).
    final pieces = pieceCountFor(size, pieceSizeForFile(size));
    final b = ByteData.sublistView(
        await TorrentLists.read(f.path, pieces * 8 + 64));
    return {
      for (var o = 0; o + 4 <= b.lengthInBytes; o += 4) b.getUint32(o)
    };
  }

  /// Opens [part] for a file of [size] bytes; made (sparse) when it is not
  /// there or not of that size.
  static Future<TorrentPart> open(
      String part, int size, int pieceSize, Uint8List hashes) async {
    await File(part).parent.create(recursive: true);
    final f = File(part);
    if (!await f.exists() || await f.length() != size) {
      final r = await f.open(mode: FileMode.write);
      await r.truncate(size);
      await r.close();
      final h = File(haveOf(part));
      if (await h.exists()) await h.delete();
    }
    final from = ReceivePort();
    final ready = Completer<SendPort>();
    late final TorrentPart me;
    from.listen((m) {
      if (m is SendPort) {
        ready.complete(m);
      } else if (m is List) {
        final c = me._waiting.remove(m[0]);
        if (m[2] == null) {
          c?.complete(m[1] as bool);
        } else {
          c?.completeError(FileSystemException('${m[2]}', part,
              m[3] == null ? null : OSError('${m[2]}', m[3] as int)));
        }
      } else if (m == null) {
        // The worker is gone: whoever waits is told.
        for (final c in me._waiting.values) {
          c.completeError(StateError('the writer stopped'));
        }
        me._waiting.clear();
        from.close();
      }
    });
    final iso = await Isolate.spawn(
        _work, [from.sendPort, part, pieceSize, hashes],
        debugName: 'torrent-part', onExit: from.sendPort);
    me = TorrentPart._(part, iso, await ready.future, from);
    return me;
  }

  /// Checks the bytes of piece [i] and writes them: false when they are not
  /// that piece. Throws when the disk refuses them.
  Future<bool> put(int i, Uint8List bytes) {
    if (_closed) return Future.value(false);
    final id = ++_n;
    final c = _waiting[id] = Completer<bool>();
    _to.send([id, i, TransferableTypedData.fromList([bytes])]);
    return c.future;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    // What is being written is finished first.
    await Future.wait([
      for (final c in _waiting.values.toList())
        c.future.then((_) {}, onError: (_) {})
    ]);
    _to.send(null);
  }

  void kill() {
    _iso.kill(priority: Isolate.immediate);
    _from.close();
  }

  static void _work(List a) {
    final out = a[0] as SendPort;
    final part = File(a[1] as String).openSync(mode: FileMode.append);
    final have =
        File(haveOf(a[1] as String)).openSync(mode: FileMode.append);
    final pieceSize = a[2] as int;
    final hashes = a[3] as Uint8List;
    final inbox = ReceivePort();
    out.send(inbox.sendPort);
    inbox.listen((m) {
      if (m == null) {
        part.closeSync();
        have.closeSync();
        inbox.close();
        return;
      }
      final id = (m as List)[0] as int, i = m[1] as int;
      final bytes = (m[2] as TransferableTypedData).materialize().asUint8List();
      try {
        final h = crypto.sha256.convert(bytes).bytes;
        for (var k = 0; k < 32; k++) {
          if (h[k] != hashes[i * 32 + k]) {
            out.send([id, false, null, null]);
            return;
          }
        }
        part
          ..setPositionSync(i * pieceSize)
          ..writeFromSync(bytes);
        have.writeFromSync(
            (ByteData(4)..setUint32(0, i)).buffer.asUint8List());
        out.send([id, true, null, null]);
      } on FileSystemException catch (e) {
        // With its number: a full disk is told as one.
        out.send([id, false, e.osError?.message ?? e.message, e.osError?.errorCode]);
      } catch (e) {
        out.send([id, false, '$e', null]);
      }
    });
  }

  /// In a worker: which pieces of [a].part are what [a].hashes says, their
  /// `.have` written anew. For a file whose whole hash is wrong although
  /// every piece was taken: a power cut between the two writes.
  static Future<int> recheck(
      ({String part, int pieceSize, Uint8List hashes}) a) async {
    final f = File(a.part).openSync();
    final good = BytesBuilder();
    final count = a.hashes.length ~/ 32;
    var n = 0;
    try {
      for (var i = 0; i < count; i++) {
        f.setPositionSync(i * a.pieceSize);
        final h = crypto.sha256.convert(f.readSync(a.pieceSize)).bytes;
        var same = true;
        for (var k = 0; k < 32 && same; k++) {
          same = h[k] == a.hashes[i * 32 + k];
        }
        if (!same) continue;
        n++;
        good.add((ByteData(4)..setUint32(0, i)).buffer.asUint8List());
      }
    } finally {
      f.closeSync();
    }
    File(haveOf(a.part)).writeAsBytesSync(good.takeBytes());
    return n;
  }
}
