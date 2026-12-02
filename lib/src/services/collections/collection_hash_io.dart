/*
 * The hashes of the files a collection lists by reference (plan-collections
 * §2c), worked out on a worker isolate: every file is read once, a MiB at a
 * time, never whole in memory (performance.md §8.9), and never on the UI
 * isolate (§8.1). One worker per job, for the whole list, so a folder of
 * thousands of files is not thousands of isolate spawns.
 */
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' show Digest, sha256;

/// What the worker says: [bytes] read since the last word, then each file
/// done ([index] into the list, its [shaHex] and [size]) or failed ([error]).
typedef CollectionHashEvent = ({int bytes, int? index, String? shaHex, int? size, String? error});

/// Hashes [paths] in order on a worker isolate. The stream ends when the
/// last file is done; cancelling the subscription stops the worker at once.
Stream<CollectionHashEvent> collectionHashFiles(List<String> paths) {
  late final StreamController<CollectionHashEvent> out;
  Isolate? iso;
  final port = ReceivePort();
  out = StreamController<CollectionHashEvent>(
    onListen: () async {
      port.listen((m) {
        if (m == null) {
          port.close();
          out.close();
          return;
        }
        final l = m as List;
        out.add((
          bytes: l[0] as int,
          index: l[1] as int?,
          shaHex: l[2] as String?,
          size: l[3] as int?,
          error: l[4] as String?,
        ));
      });
      iso = await Isolate.spawn(_hashAll, (port.sendPort, paths),
          debugName: 'collection-hash', onExit: port.sendPort);
    },
    onCancel: () {
      iso?.kill(priority: Isolate.immediate);
      port.close();
    },
  );
  return out.stream;
}

/// The worker: each file a MiB at a time; the bytes read are told about
/// every 8 MiB, so a progress bar moves within a large file too.
Future<void> _hashAll((SendPort, List<String>) job) async {
  final (to, paths) = job;
  for (var i = 0; i < paths.length; i++) {
    try {
      final raf = await File(paths[i]).open();
      final sink = _Sink();
      final h = sha256.startChunkedConversion(sink);
      var size = 0, told = 0;
      try {
        while (true) {
          final b = await raf.read(1 << 20);
          if (b.isEmpty) break;
          h.add(b);
          size += b.length;
          if (size - told >= 8 << 20) {
            to.send([size - told, null, null, null, null]);
            told = size;
          }
        }
      } finally {
        await raf.close();
      }
      h.close();
      to.send([size - told, i, sink.value.toString(), size, null]);
    } catch (e) {
      to.send([0, i, null, null, '$e']);
    }
  }
  to.send(null);
}

class _Sink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
