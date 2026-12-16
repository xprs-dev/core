// Telegram Mini Apps: the server half every XPRS Mini App shares
// (docs/reusable.md, "Telegram Mini Apps"). The browser half is the portal's
// page/xprs_tg.js.
//
// A Mini App is a web page Telegram opens for a bot. What Telegram tells the
// page about the person (Telegram.WebApp.initData) is a query string signed
// with the bot's token; the page hands it to the station, which believes it
// only after this check (core.telegram.org/bots/webapps, "Validating data
// received via the Mini App"):
//
//   data_check_string = every field but hash, "key=value", sorted by key,
//                       joined by "\n" (values as decoded)
//   secret_key        = HMAC-SHA256(key: "WebAppData", message: bot token)
//   hash              = hex(HMAC-SHA256(key: secret_key, message: data_check_string))
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as c;

/// Launch data Telegram signed: its fields as decoded, and the person.
class TelegramInitData {
  TelegramInitData(this.fields);

  final Map<String, String> fields;

  /// When Telegram signed it.
  DateTime? get authDate {
    final s = int.tryParse(fields['auth_date'] ?? '');
    return s == null ? null : DateTime.fromMillisecondsSinceEpoch(s * 1000, isUtc: true);
  }

  /// The person who opened the app (Telegram's WebAppUser), if it says.
  Map<String, Object?>? get user {
    final u = fields['user'];
    if (u == null) return null;
    try {
      final v = jsonDecode(u);
      return v is Map<String, Object?> ? v : null;
    } catch (_) {
      return null;
    }
  }

  /// The person's Telegram user id, as XPRS names them: `TG<id>`.
  String? get tgCallsign {
    final id = user?['id'];
    return id is int ? 'TG$id' : null;
  }

  /// What the link that opened the app asked for (`startapp=`).
  String get startParam => fields['start_param'] ?? '';
}

/// [initData] checked against [botToken]: the fields when Telegram signed
/// them for this bot and no longer ago than [maxAge], else null.
TelegramInitData? telegramInitDataCheck(
  String initData,
  String botToken, {
  Duration maxAge = const Duration(days: 1),
  DateTime? now,
}) {
  if (initData.isEmpty || botToken.isEmpty) return null;
  final Map<String, String> fields;
  try {
    fields = Uri.splitQueryString(initData);
  } catch (_) {
    return null;
  }
  final hash = fields['hash'];
  if (hash == null || hash.length != 64) return null;
  final keys = fields.keys.where((k) => k != 'hash').toList()..sort();
  final check = keys.map((k) => '$k=${fields[k]}').join('\n');
  final secret = Hmac(sha256, utf8.encode('WebAppData')).convert(utf8.encode(botToken));
  final want = Hmac(sha256, secret.bytes).convert(utf8.encode(check)).toString();
  // Compared in full whatever differs first.
  var diff = 0;
  final got = hash.toLowerCase();
  for (var i = 0; i < 64; i++) {
    diff |= want.codeUnitAt(i) ^ got.codeUnitAt(i);
  }
  if (diff != 0) return null;
  final data = TelegramInitData(Map.unmodifiable(
      {for (final k in keys) k: fields[k]!}));
  final at = data.authDate;
  if (at == null) return null;
  final t = (now ?? DateTime.now()).toUtc();
  if (t.difference(at) > maxAge || at.difference(t) > const Duration(minutes: 5)) {
    return null;
  }
  return data;
}

/// Telegram's key for launch data checked by a third party
/// (core.telegram.org/bots/webapps, "Validating data for Third-Party Use").
const String telegramThirdPartyKeyHex =
    'e7bf03a2fa4602af4580703d88dda5bb59f32ed8b02a56c187fe7d34caed242d';

/// [initData] checked as a third party, without the bot's token: Telegram
/// signs every launch with Ed25519 over
///
/// `"<botId>:WebAppData\n"` followed by every field but hash and
/// signature, `key=value`, sorted by key, joined by `"\n"`,
///
/// and puts the signature (base64url) in `signature`. Anybody who knows the
/// bot's public id can check it with Telegram's key ([publicKeyHex]). The
/// fields when Telegram signed them for [botId] at most [maxAge] ago, else
/// null. The person's own phone checks a Mini App this way before it gives
/// it anything (XprsKeyHandover).
Future<TelegramInitData?> telegramInitDataSigned(
  String initData,
  int botId, {
  Duration maxAge = const Duration(minutes: 10),
  DateTime? now,
  String publicKeyHex = telegramThirdPartyKeyHex,
}) async {
  if (initData.isEmpty) return null;
  final Map<String, String> fields;
  try {
    fields = Uri.splitQueryString(initData);
  } catch (_) {
    return null;
  }
  final sig = fields['signature'];
  if (sig == null || sig.isEmpty) return null;
  final keys = fields.keys.where((k) => k != 'hash' && k != 'signature').toList()..sort();
  final check = '$botId:WebAppData\n${keys.map((k) => '$k=${fields[k]}').join('\n')}';
  final Uint8List sigBytes;
  final Uint8List pub;
  try {
    sigBytes = base64Url.decode(base64Url.normalize(sig));
    pub = Uint8List.fromList([
      for (var i = 0; i < publicKeyHex.length; i += 2)
        int.parse(publicKeyHex.substring(i, i + 2), radix: 16)
    ]);
  } catch (_) {
    return null;
  }
  if (sigBytes.length != 64 || pub.length != 32) return null;
  final ok = await c.Ed25519().verify(utf8.encode(check),
      signature: c.Signature(sigBytes,
          publicKey: c.SimplePublicKey(pub, type: c.KeyPairType.ed25519)));
  if (!ok) return null;
  final data = TelegramInitData(Map.unmodifiable({for (final k in keys) k: fields[k]!}));
  final at = data.authDate;
  if (at == null) return null;
  final t = (now ?? DateTime.now()).toUtc();
  if (t.difference(at) > maxAge || at.difference(t) > const Duration(minutes: 5)) {
    return null;
  }
  return data;
}
