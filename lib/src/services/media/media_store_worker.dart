/*
 * The media store's own thread.
 *
 * Storing a file hashes every byte twice, compresses and encrypts its pieces
 * and commits; on the isolate that draws, that is a frozen screen for as long
 * as it takes (and a sweep that read every piece of the store stopped a phone
 * for good, performance.md 8.49). Each media store gets one worker
 * (store_worker.dart) on the same file; reticulum-dart's MediaArchive hands
 * it the work through `MediaArchive.offThread` (putBytesAsync, putHostedAsync,
 * getAsync, beginHostedAsync) and says "the file is here" on the asking
 * isolate when the answer is back. Started at the first such call; where no
 * worker can run (the web) the calls do the work inline.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart' as reticulum;
import 'package:reticulum/reticulum.dart' show HostedWriter, MediaArchive;

import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';

class MediaStoreWorker {
  MediaStoreWorker._();

  static final Map<String, Future<StoreWorker?>> _workers = {};

  /// Points every media store at its worker. Once, where the stores' opener
  /// is set (ProfileService.load).
  static void install() {
    MediaArchive.offThread = _run;
  }

  /// For tests: back to doing the work where it is asked.
  static void uninstall() {
    MediaArchive.offThread = null;
    for (final w in _workers.values) {
      unawaited(w.then((x) => x?.close()));
    }
    _workers.clear();
  }

  /// Whether the store at [dbPath] has a worker up (it has been asked for
  /// something). For tests and the status page.
  static Future<bool> upFor(String dbPath) async =>
      (await _workers[dbPath])?.alive ?? false;

  static Future<Object?> _run(MediaArchive a, String op, Object? arg) async {
    final path = a.dbPath;
    if (op == 'close') {
      final w = _workers.remove(path);
      if (w != null) unawaited(w.then((x) => x?.close()));
      return null;
    }
    final starting = _workers[path] ??= _start(path);
    final w = await starting;
    if (w == null || !w.alive) {
      // Not started, or died: the work is done where it was asked, and the
      // next call tries a new worker.
      if (identical(_workers[path], starting)) _workers.remove(path);
      return MediaArchive.notRun;
    }
    final got = await w.call(op, arg);
    // An answer comes wrapped, so a null result is told from a dead worker.
    return got is List && got.length == 1 ? got[0] : MediaArchive.notRun;
  }

  static Future<StoreWorker?> _start(String path) {
    String? secret;
    try {
      secret = storeSecretFor(path);
    } catch (_) {
      return Future.value(null); // a locked profile: nothing to open
    }
    return startStoreWorker(path, secret, _open, name: 'media-store');
  }

  static StoreWorkerTarget? _open(String path, String? secret) {
    try {
      // This isolate has no keyring: the one store it opens gets the secret
      // it was started with. It never compacts; the asking side does.
      reticulum.dbOpener =
          (p, {bool durable = false, bool autoCompact = true}) =>
              openStoreDbWithSecret(p, secret,
                  durable: durable, autoCompact: false);
      final slash = path.lastIndexOf('/');
      final a = MediaArchive.forDirectory(slash < 0 ? '.' : path.substring(0, slash));
      if (a.dbPath != path) return null;
      // A store that cannot open is no worker.
      return a.opens ? _Target(a) : null;
    } catch (_) {
      return null;
    }
  }
}

class _Target implements StoreWorkerTarget {
  _Target(this.a);
  final MediaArchive a;
  final Map<int, HostedWriter> uploads = {};

  @override
  Object? handle(String op, Object? arg) =>
      [MediaArchive.workerHandle(a, uploads, op, arg)];

  @override
  void close() {
    for (final w in uploads.values) {
      w.abort();
    }
    uploads.clear();
    a.close();
  }
}
