// The person's key, handed to a Telegram Mini App the person's own Telegram
// account opened (docs/reusable.md, "Telegram Mini Apps").
//
// A Mini App (the station page inside Telegram, hub1.xprs.dev/map/) starts
// with a key of its own. To sign as the person it asks their phone, which is
// the only place their key is. The ask is a message to the person, said in
// parts (XPRS.md 6.6) and signed once (9.1.1):
//
//   t:message f:<mini app> d:<person> ts:… idtype:telegram m:<sealed text>
//
// `idtype:telegram` (6.3.3's word) says what it carries. Its words are one
// 6.2 seal, from the Mini App's key to the person, of Telegram.WebApp.initData
// without its `hash`, cut into short words so the parts can split it; the
// phone drops the spaces. (Each part sealed on its own would carry a third of
// it: a part's room goes to its IV, padding and signature.)
//
// The phone checks Telegram's signature on the launch as a third party would
// (telegramInitDataSigned: Ed25519 with Telegram's published key and the
// bot's public id, no token), that the Telegram account is the one this
// person states as theirs, that the launch is minutes old and was never
// answered before. Then it answers with an ordinary sealed private message
// to the Mini App: the person's nsec, or one line saying why not. Either way
// it says so in its log, and the chat shows neither.
//
// Automatic, by the owner's choice: the proof is Telegram's word that the
// person's own account opened our Mini App. A phone that is not there does
// not answer, and the Mini App keeps its own key.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;

import '../../profile/profile_service.dart';
import '../bridges/telegram/telegram_mini_app.dart';
import '../log_service.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

class XprsKeyHandover {
  XprsKeyHandover._();
  static final XprsKeyHandover instance = XprsKeyHandover._();

  /// The bots whose Mini Apps may ask: their public ids (the number before
  /// the colon of a token, not the token). Karma, @XPRSkarmabot.
  static const Set<int> bots = {9299246817};

  /// Asks answered or refused at most this often an hour, whoever sends them.
  static const int perHour = 12;

  // ── what the host tells it ────────────────────────────────────────────

  /// The owner's switch (on by default).
  bool Function() enabled = () => true;

  /// The Telegram account this person states as theirs, `TG<id>`, or null.
  String? Function() ownTelegram = () => null;

  /// The person's callsign on the wire, and their key.
  String Function() ownCall = () => '';
  BigInt? Function() ownScalar = xprsProfileScalar;
  String? Function() ownNsec = () => ProfileService.instance.activeProfile?.nsec;

  /// Airs a signed wire and leaves it with an archiver at once.
  Future<void> Function(String wire) send = (_) async {};

  /// Tells the person their key was given (or refused).
  void Function(String text) tell = (_) {};

  /// For tests.
  DateTime Function() now = DateTime.now;
  String telegramKeyHex = telegramThirdPartyKeyHex;

  // ── state ─────────────────────────────────────────────────────────────

  final Set<String> _answered = {};
  final List<int> _recentMs = [];
  int asked = 0, given = 0, refused = 0;

  /// Is [p] an ask? Then it is this service's and nobody else's: the chat
  /// never shows it. [from] is the bare callsign that wrote it, [body] its
  /// words (the parts joined), [sealed] whether the message itself was sealed
  /// (an ask is not: its words are), [senderNpub] the writer's key.
  bool takes(XprsPacket p, String from,
      {required String body, required bool sealed, required String senderNpub}) {
    if (!isAsk(p)) return false;
    unawaited(_answer(p, from, body, sealed, senderNpub));
    return true;
  }

  /// A message carrying a Telegram launch: the core's, never a chat's.
  static bool isAsk(XprsPacket p) =>
      p.type == 'message' && (p['idtype'] ?? '').toLowerCase() == 'telegram';

  Future<void> _answer(XprsPacket p, String from, String body, bool sealed, String senderNpub) async {
    asked++;
    final id = xprsIdentifier(p);
    if (_answered.contains(id)) return;
    _remember(_answered, id);
    final t = now().millisecondsSinceEpoch;
    _recentMs.removeWhere((ms) => t - ms > 3600 * 1000);
    if (_recentMs.length >= perHour) {
      _log(from, 'not answered: more than $perHour asks this hour');
      return;
    }
    _recentMs.add(t);
    final (why, reply) = await answerFor(p, from,
        body: body, sealed: sealed, senderNpub: senderNpub);
    if (why == null) {
      given++;
      _log(from, 'key given');
    } else {
      refused++;
      _log(from, 'refused: $why');
    }
    if (reply != null) await send(reply);
  }

  void _log(String from, String what) =>
      LogService.instance.add('Identity: Telegram ask from $from, $what');

  /// Checks the ask. Returns why it was refused (null when the key is given)
  /// and the signed wire that answers it (null when nothing can be sealed
  /// back).
  Future<(String?, String?)> answerFor(XprsPacket p, String from,
      {required String body, required bool sealed, required String senderNpub}) async {
    final d = ownScalar();
    if (d == null) return ('no key on this device', null);
    if (sealed) return ('not the form of an ask', null);
    final guestHex = senderNpub.isEmpty ? '' : NostrCrypto.decodeNpub(senderNpub);
    if (guestHex.length != 64) return ('no key for $from', null);
    final guest = _hex(guestHex);
    String? say(String why) => _reply(d, guest, from, p, why);
    if (!enabled()) {
      return ('turned off on this phone', say('Sharing with Telegram is off on your phone.'));
    }
    final mine = ownTelegram();
    if (mine == null) {
      return ('no Telegram account stated', say('Your phone states no Telegram account.'));
    }
    String tg;
    try {
      final blob = base64Url.decode(base64Url.normalize(body.replaceAll(RegExp(r'\s'), '')));
      final opened = XprsCrypto.decryptFrom(d, guest, blob);
      if (opened == null) return ('not sealed to this key', null);
      tg = utf8.decode(opened);
    } catch (_) {
      return ('not the form of an ask', null);
    }
    TelegramInitData? launch;
    for (final bot in bots) {
      launch = await telegramInitDataSigned(tg, bot, now: now(), publicKeyHex: telegramKeyHex);
      if (launch != null) break;
    }
    if (launch == null) {
      return ('not signed by Telegram for our bot, or too old',
          say('Telegram did not confirm this. Open again.'));
    }
    if (launch.tgCallsign?.toUpperCase() != mine.toUpperCase()) {
      tell('A Telegram account that is not yours asked for your XPRS identity. It was not given.');
      return ('another Telegram account', say('Not the Telegram account you stated.'));
    }
    final once = 'tg:${launch.fields['signature'] ?? ''}';
    if (_answered.contains(once)) {
      return ('launch already answered', say('Already answered. Open the map again.'));
    }
    _remember(_answered, once);
    final nsec = ownNsec() ?? '';
    if (!nsec.startsWith('nsec1')) return ('no key on this device', null);
    final wire = _reply(d, guest, from, p, nsec);
    if (wire == null) return ('could not seal', null);
    tell('Your XPRS identity is now also in Telegram (the map you opened there).');
    return (null, wire);
  }

  /// A sealed private message to the Mini App naming the ask. Its words fit
  /// one packet: the nsec (63) or a reason of at most 47 bytes.
  String? _reply(BigInt d, Uint8List guest, String to, XprsPacket ask, String words) {
    final sealed = XprsCrypto.encryptFor(d, guest, Uint8List.fromList(utf8.encode(words)));
    if (sealed == null) return null;
    return xprsSign(
            XprsPacket.of({
              't': 'message',
              'f': ownCall(),
              'd': to,
              'ts': xprsNowTs(now().millisecondsSinceEpoch),
              'r': xprsIdentifier(ask),
              'x': base64Url.encode(sealed).replaceAll('=', ''),
            }),
            d)
        .encode();
  }

  /// Forgets what was answered (tests).
  void reset() {
    _answered.clear();
    _recentMs.clear();
  }

  static void _remember(Set<String> s, String v) {
    s.add(v);
    if (s.length > 512) s.remove(s.first);
  }

  static Uint8List _hex(String h) =>
      Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
}
