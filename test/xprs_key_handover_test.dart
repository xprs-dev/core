// A Telegram Mini App of the person's own Telegram account is given their
// key; anything else is not. Telegram's signing key is played by a key made
// here (telegramKeyHex), so the launches are signed exactly as Telegram signs
// them for a third party, and nobody's real launch is in the tree.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as c;
import 'package:reticulum/reticulum.dart' show XprsCrypto, MediaRef;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_mini_app.dart';
import 'package:xprs_core/src/services/xprs/xprs_key_handover.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

const _bot = 9299246817;
final _now = DateTime.utc(2026, 12, 16, 20, 0);
final _person = BigInt.parse('1f3a5c7e9b2d4f6a8c0e1b3d5f7a9c2e4b6d8f0a1c3e5b7d9f2a4c6e8b0d1f3a', radix: 16);
final _throwaway = BigInt.parse('2b4d6f8a0c1e3b5d7f9a2c4e6b8d0f1a3c5e7b9d2f4a6c8e0b1d3f5a7c9e2b4d', radix: 16);

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Future<void> main() async {
  final telegram = await c.Ed25519().newKeyPairFromSeed(List.filled(32, 7));
  final telegramPub = _hex((await telegram.extractPublicKey()).bytes);

  /// A launch as Telegram signs it for [bot], by account [id], at [at].
  Future<String> launch({int bot = _bot, int id = 42, DateTime? at}) async {
    final fields = {
      'auth_date': '${(at ?? _now).millisecondsSinceEpoch ~/ 1000}',
      'chat_instance': '-123',
      'chat_type': 'sender',
      'user': jsonEncode({'id': id, 'first_name': 'Ana'}),
    };
    final keys = fields.keys.toList()..sort();
    final check = '$bot:WebAppData\n${keys.map((k) => '$k=${fields[k]}').join('\n')}';
    final sig = await c.Ed25519().sign(utf8.encode(check), keyPair: telegram);
    return Uri(queryParameters: {
      ...fields,
      'hash': 'ab' * 32,
      'signature': base64Url.encode(sig.bytes).replaceAll('=', ''),
    }).query;
  }

  /// The Mini App's ask: its file, sealed from the throwaway key to the person.
  Uint8List ask(String initData) {
    final personPub = XprsCrypto.publicKeyXOnly(_person);
    final x = XprsCrypto.encryptFor(_throwaway, personPub, utf8.encode(jsonEncode({'tg': initData})))!;
    return Uint8List.fromList(utf8.encode(jsonEncode({
      'v': 1,
      'e': _hex(XprsCrypto.publicKeyXOnly(_throwaway)),
      'x': base64Url.encode(x).replaceAll('=', ''),
    })));
  }

  final ref = MediaRef.parse('file:${'A' * 43}.xkey')!;
  final question = XprsPacket.parse(
      't:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 file:${'A' * 43}.xkey size:600')!;

  late List<String> sent;
  late List<String> told;
  XprsKeyHandover h(Uint8List file, {String? tg = 'TG42'}) {
    sent = [];
    told = [];
    return XprsKeyHandover.instance
      ..reset()
      ..enabled = (() => true)
      ..ownCall = (() => 'X1TEST')
      ..ownScalar = (() => _person)
      ..ownNsec = (() => 'nsec1testkeytext')
      ..ownTelegram = (() => tg)
      ..bytesOf = ((_) async => file)
      ..send = ((w) async => sent.add(w))
      ..tell = told.add
      ..now = (() => _now.add(const Duration(minutes: 1)))
      ..telegramKeyHex = telegramPub;
  }

  test('Telegram signs a launch for a third party: the bot id and Telegram key are enough', () async {
    final data = await launch();
    final ok = await telegramInitDataSigned(data, _bot, now: _now, publicKeyHex: telegramPub);
    expect(ok?.tgCallsign, 'TG42');
    expect(await telegramInitDataSigned(data, 111, now: _now, publicKeyHex: telegramPub), isNull,
        reason: 'another bot');
    expect(
        await telegramInitDataSigned(data.replaceFirst('Ana', 'Bob'), _bot,
            now: _now, publicKeyHex: telegramPub),
        isNull,
        reason: 'a field changed');
    expect(await telegramInitDataSigned(data, _bot, now: _now), isNull,
        reason: 'not signed by the real Telegram key');
  });

  test('the person\'s own Telegram account: the key goes back sealed to the throwaway key', () async {
    final why = await h(ask(await launch())).answerFor(question, 'X1GUEST', ref);
    expect(why, isNull);
    expect(sent, hasLength(1));
    final p = XprsPacket.parse(sent.single)!;
    expect(p['f'], 'X1TEST');
    expect(p['d'], 'X1GUEST');
    expect(p['r'], hasLength(6));
    expect(sent.single.length, lessThanOrEqualTo(250), reason: 'one packet');
    final opened = XprsCrypto.decryptFrom(_throwaway, XprsCrypto.publicKeyXOnly(_person),
        base64Url.decode(base64Url.normalize(p['x']!)))!;
    expect(utf8.decode(opened), 'nsec1testkeytext');
    expect(told.single, contains('Telegram'));
  });

  test('another account, another bot, an old launch or a replay: nothing is given', () async {
    expect(await h(ask(await launch(id: 43))).answerFor(question, 'X1GUEST', ref),
        'another Telegram account');
    expect(told.single, contains('not yours'));
    expect(await h(ask(await launch(bot: 111))).answerFor(question, 'X1GUEST', ref),
        startsWith('not signed'));
    expect(
        await h(ask(await launch(at: _now.subtract(const Duration(hours: 1)))))
            .answerFor(question, 'X1GUEST', ref),
        startsWith('not signed'));
    final once = ask(await launch(id: 42, at: _now.add(const Duration(seconds: 5))));
    final k = h(once);
    expect(await k.answerFor(question, 'X1GUEST', ref), isNull);
    expect(await k.answerFor(question, 'X1GUEST', ref), 'launch already answered');
    expect(sent, hasLength(1), reason: 'answered once');
    expect(await h(ask(await launch()), tg: null).answerFor(question, 'X1GUEST', ref),
        'no Telegram account stated');
  });

  test('only a message with an .xkey file is an ask; our own answer coming back is dropped', () async {
    final k = h(Uint8List(0));
    expect(k.takes(XprsPacket.parse('t:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 m:hi')!, 'X1GUEST'),
        isFalse);
    expect(
        k.takes(
            XprsPacket.parse('t:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 file:${'B' * 43}.jpg')!,
            'X1GUEST'),
        isFalse);
    expect(k.takes(question, 'X1GUEST'), isTrue);
  });
}
