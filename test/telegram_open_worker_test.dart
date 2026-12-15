// Telegram's big packets are opened on the tg-crypto worker, and refused
// there when their msg_key does not check.
@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:mtproto/src/crypto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_open_worker.dart';

void main() {
  test('a part is opened on the worker, and counted', () async {
    TelegramOpenWorker.install();
    addTearDown(() => MtSession.openOffThread = null);
    final key = Uint8List.fromList(List.generate(32, (i) => i * 5));
    final iv = Uint8List.fromList(List.generate(32, (i) => 200 - i));
    final checkKey = Uint8List.fromList(List.generate(32, (i) => i + 9));
    final plain = Uint8List.fromList(List.generate(512 * 1024, (i) => i * 3));
    final cipher = aesIge(plain, key, iv, encrypt: true);
    final msgKey =
        Uint8List.fromList(sha256(concat([checkKey, plain])).sublist(8, 24));
    final open = MtSession.openOffThread!;
    expect(await open(cipher, key, iv, checkKey, msgKey), plain);
    final wrong = Uint8List.fromList(msgKey)..[3] ^= 1;
    expect(await open(cipher, key, iv, checkKey, wrong), isNull);
    final cost = CoreHost.perfSources['tgCrypto']!();
    expect(cost['parts'], 2);
    expect(cost['bytes'], cipher.length * 2);
  });
}
