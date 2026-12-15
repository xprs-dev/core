/*
 * Telegram's big packets opened on a worker of their own (`tg-crypto`).
 *
 * A file comes from Telegram in 512 KiB parts, each one AES-IGE decrypted
 * and SHA-256 checked before it is anything; on a phone that is a quarter
 * second per part, and the session ran it on the isolate that draws
 * (measured on TANK2: "main isolate held 254ms by _onPacket"). The session
 * hands parts from MtSession.offThreadFrom up to MtSession.openOffThread;
 * this is that hook, on the core's one long-lived worker shape
 * (StoreWorker, performance.md 8.1), counted in `perf: tgCrypto`. Where no
 * worker runs (the web) the session opens them itself.
 */
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart' show MtSession;

import '../../../platform/core_host.dart';
import '../../../storage/store_worker.dart';

class _Opener implements StoreWorkerTarget {
  @override
  Object? handle(String op, Object? arg) {
    final a = arg as List<Object?>;
    final sw = Stopwatch()..start();
    final plain = MtSession.openBody(a[0] as Uint8List, a[1] as Uint8List,
        a[2] as Uint8List, a[3] as Uint8List, a[4] as Uint8List);
    return [plain ?? false, sw.elapsedMicroseconds];
  }

  @override
  void close() {}
}

StoreWorkerTarget? _makeOpener(String path, String? secret) => _Opener();

class TelegramOpenWorker {
  static Future<StoreWorker?>? _starting;
  static int _opened = 0, _bytes = 0, _workerUs = 0;

  /// Big packets of every Telegram session go to the worker from now on.
  static void install() {
    CoreHost.perfSources['tgCrypto'] = () {
      final m = {'parts': _opened, 'bytes': _bytes, 'workerMs': _workerUs ~/ 1000};
      _opened = _bytes = _workerUs = 0;
      return m;
    };
    MtSession.openOffThread = (cipher, key, iv, checkKey, msgKey) async {
      var w = await (_starting ??=
          startStoreWorker('', null, _makeOpener, name: 'tg-crypto'));
      if (w == null || !w.alive) {
        // Gone (or none here): started again next time, opened here now.
        _starting = null;
        throw StateError('no tg-crypto worker');
      }
      final r = await w.call('open', [cipher, key, iv, checkKey, msgKey]);
      if (r is! List) {
        _starting = null;
        throw StateError('the tg-crypto worker stopped');
      }
      _opened++;
      _bytes += cipher.length;
      _workerUs += r[1] as int;
      final plain = r[0];
      return plain is Uint8List ? plain : null;
    };
  }
}
