// A Telegram Mini App of the person's own Telegram account is given their
// key; anything else is refused, with a reason sealed back. Telegram's
// signing key is played by a key made here (telegramKeyHex), so the launches
// are signed exactly as Telegram signs them for a third party, and nobody's
// real launch is in the tree.
import 'dart:convert';

import 'package:cryptography/cryptography.dart' as c;
import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_mini_app.dart';
import 'package:xprs_core/src/services/xprs/xprs_key_handover.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_parts.dart';

const _bot = 9299246817;
final _now = DateTime.utc(2026, 12, 16, 20, 0);
final _person = BigInt.parse('1f3a5c7e9b2d4f6a8c0e1b3d5f7a9c2e4b6d8f0a1c3e5b7d9f2a4c6e8b0d1f3a', radix: 16);
final _guest = BigInt.parse('2b4d6f8a0c1e3b5d7f9a2c4e6b8d0f1a3c5e7b9d2f4a6c8e0b1d3f5a7c9e2b4d', radix: 16);

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
final _guestNpub = NostrCrypto.encodeNpub(_hex(XprsCrypto.publicKeyXOnly(_guest)));

Future<void> main() async {
  final telegram = await c.Ed25519().newKeyPairFromSeed(List.filled(32, 7));
  final telegramPub = _hex((await telegram.extractPublicKey()).bytes);

  /// A launch as Telegram signs it for [bot], by account [id], at [at],
  /// without `hash` (the page leaves it out).
  Future<String> launch({int bot = _bot, int id = 42, DateTime? at}) async {
    final fields = {
      'auth_date': '${(at ?? _now).millisecondsSinceEpoch ~/ 1000}',
      'chat_instance': '-123',
      'chat_type': 'sender',
      'user': jsonEncode({'id': id, 'first_name': 'Ana Maria', 'photo_url': 'https://t.me/i/x.svg'}),
    };
    final keys = fields.keys.toList()..sort();
    final check = '$bot:WebAppData\n${keys.map((k) => '$k=${fields[k]}').join('\n')}';
    final sig = await c.Ed25519().sign(utf8.encode(check), keyPair: telegram);
    return Uri(queryParameters: {
      ...fields,
      'signature': base64Url.encode(sig.bytes).replaceAll('=', ''),
    }).query;
  }

  final ask = XprsPacket.parse('t:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 idtype:telegram m:x')!;

  late List<String> sent;
  late List<String> told;
  XprsKeyHandover h({String? tg = 'TG42'}) {
    sent = [];
    told = [];
    return XprsKeyHandover.instance
      ..reset()
      ..enabled = (() => true)
      ..ownCall = (() => 'X1TEST')
      ..ownScalar = (() => _person)
      ..ownNsec = (() => 'nsec1testkeytext')
      ..ownTelegram = (() => tg)
      ..send = ((w) async => sent.add(w))
      ..tell = told.add
      ..now = (() => _now.add(const Duration(minutes: 1)))
      ..telegramKeyHex = telegramPub;
  }

  /// The words of a sealed answer, as the Mini App opens them.
  String opened(String wire) {
    final p = XprsPacket.parse(wire)!;
    expect(p['f'], 'X1TEST');
    expect(p['d'], 'X1GUEST');
    expect(p['r'], hasLength(6));
    expect(wire.length, lessThanOrEqualTo(250), reason: 'one packet');
    return utf8.decode(XprsCrypto.decryptFrom(_guest, XprsCrypto.publicKeyXOnly(_person),
        base64Url.decode(base64Url.normalize(p['x']!)))!);
  }

  /// The ask's words for [launch]: one seal from the Mini App to the person.
  String words(String launch) => base64Url
      .encode(XprsCrypto.encryptFor(_guest, XprsCrypto.publicKeyXOnly(_person), utf8.encode(launch))!)
      .replaceAll('=', '');

  Future<(String?, String?)> answer(XprsKeyHandover k, String launch, {bool sealed = false}) =>
      k.answerFor(ask, 'X1GUEST', body: words(launch), sealed: sealed, senderNpub: _guestNpub);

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

  test('sent as the page sends it: one seal, split into parts, joined by the core, gives the key back', () async {
    // The page seals the launch once to the person with its own key, cuts
    // the sealed text into 20-character words and says it in parts (6.6),
    // idtype on every part's head, the signature on the last.
    final data = await launch();
    final person = XprsCrypto.publicKeyXOnly(_person);
    final sealed = base64Url.encode(XprsCrypto.encryptFor(_guest, person, utf8.encode(data))!).replaceAll('=', '');
    final words = [for (var i = 0; i < sealed.length; i += 20) sealed.substring(i, (i + 20).clamp(0, sealed.length))];
    final pieces = <String>[];
    for (var i = 0; i < words.length; i += 6) {
      pieces.add(words.sublist(i, (i + 6).clamp(0, words.length)).join(' '));
    }
    final table = XprsPartTable();
    XprsReassembled? whole;
    for (var i = 0; i < pieces.length; i++) {
      final part = XprsPacket.of({
        't': 'message',
        'f': 'X1GUEST',
        'd': 'X1TEST',
        'ts': '2026-12-16_20:00:00',
        'idtype': 'telegram',
        'n': '${i + 1}/${pieces.length}',
        'm': pieces[i],
      });
      expect(part.encode().length, lessThanOrEqualTo(250));
      whole = table.offer(part, clear: pieces[i], now: _now) ?? whole;
    }
    expect(whole, isNotNull);
    expect(XprsKeyHandover.isAsk(whole!.packet), isTrue);
    final k = h();
    final (why, reply) = await k.answerFor(whole.packet, 'X1GUEST',
        body: whole.text, sealed: false, senderNpub: _guestNpub);
    expect(why, isNull);
    expect(opened(reply!), 'nsec1testkeytext');
    expect(told.single, contains('Telegram'));
  });

  test('refused with a reason the Mini App can show: another account, an old launch, a replay, no statement', () async {
    var (why, reply) = await answer(h(), await launch(id: 43));
    expect(why, 'another Telegram account');
    expect(opened(reply!), contains('Not the Telegram account'));
    expect(told.single, contains('not yours'));

    (why, reply) = await answer(h(), await launch(bot: 111));
    expect(why, startsWith('not signed'));
    expect(opened(reply!), contains('Open again'));

    (why, reply) = await answer(h(), await launch(at: _now.subtract(const Duration(hours: 1))));
    expect(why, startsWith('not signed'));

    final k = h();
    final once = await launch(at: _now.add(const Duration(seconds: 5)));
    expect((await answer(k, once)).$1, isNull);
    (why, reply) = await answer(k, once);
    expect(why, 'launch already answered');
    expect(opened(reply!), isNot(contains('nsec')));

    (why, reply) = await answer(h(tg: null), await launch());
    expect(why, 'no Telegram account stated');
    expect(opened(reply!), contains('states no Telegram'));

    final off = h()..enabled = (() => false);
    (why, reply) = await answer(off, await launch());
    expect(why, 'turned off on this phone');
    expect(opened(reply!), contains('off on your phone'));

    (why, reply) = await h().answerFor(ask, 'X1GUEST',
        body: await launch(), sealed: false, senderNpub: _guestNpub);
    expect(why, 'not the form of an ask');
    expect(reply, isNull, reason: 'a launch in the clear is never answered');
  });

  test('only a message naming idtype:telegram is an ask', () {
    expect(XprsKeyHandover.isAsk(XprsPacket.parse('t:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 m:hi')!),
        isFalse);
    expect(
        XprsKeyHandover.isAsk(XprsPacket.parse(
            't:message f:X1GUEST d:X1TEST ts:2026-12-16_20:00:00 file:${'B' * 43}.jpg')!),
        isFalse);
    expect(XprsKeyHandover.isAsk(ask), isTrue);
  });
}
