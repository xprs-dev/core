// The person's key, handed to a Telegram Mini App the person's own Telegram
// account opened (docs/reusable.md, "Telegram Mini Apps").
//
// A Mini App (the station page inside Telegram, hub1.xprs.dev/map/) starts
// with a key of its own. To sign as the person it asks their phone, which is
// the only place their key is. The ask is a direct message to the person
// carrying one file, `<ref>.xkey`:
//
//   {"v":1,"e":"<64 hex: a throwaway x-only public key>",
//    "x":"<base64url: XPRS.md 6.2 seal from that key to the person, of
//          {"tg":"<Telegram.WebApp.initData>"}>"}
//
// The phone opens it, checks Telegram's signature on the launch as a third
// party would (telegramInitDataSigned: Ed25519 with Telegram's published
// key, the bot's public id only, no token), that the Telegram account is the
// person's own (the one this device states as theirs, XPRS.md 6.3.3), that
// the launch is minutes old and was never answered before. Then it answers
// with a direct message to the Mini App's callsign whose `x:` is the
// person's key (its nsec text) sealed to the THROWAWAY key, `r:` naming the ask. An
// archiver keeps a copy nobody opens: the Mini App drops the throwaway key
// once it has the person's.
//
// Automatic, by the owner's choice: the proof is Telegram's word that the
// person's own account opened our Mini App. A phone that is not there does
// not answer, and the Mini App keeps its own key.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show XprsCrypto, MediaRef;

import '../bridges/telegram/telegram_mini_app.dart';
import '../../profile/profile_service.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

class XprsKeyHandover {
  XprsKeyHandover._();
  static final XprsKeyHandover instance = XprsKeyHandover._();

  /// The extension of an ask's file.
  static const String ext = 'xkey';

  /// The bots whose Mini Apps may ask: their public ids (the number before
  /// the colon of a token, not the token). Karma, @XPRSkarmabot.
  static const Set<int> bots = {9299246817};

  /// The largest ask taken: Telegram's launch data is about 600 bytes.
  static const int maxBytes = 4096;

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

  /// The bytes of a file by its reference, fetched if needed; null when they
  /// do not come.
  Future<Uint8List?> Function(MediaRef ref) bytesOf = (_) async => null;

  /// Airs a signed wire and leaves it with an archiver at once.
  Future<void> Function(String wire) send = (_) async {};

  /// Tells the person their key was given (or refused).
  void Function(String text) tell = (_) {};

  /// For tests.
  DateTime Function() now = DateTime.now;
  String telegramKeyHex = telegramThirdPartyKeyHex;

  // ── state ─────────────────────────────────────────────────────────────

  final Set<String> _answered = {};
  final Set<String> _ownAnswers = {};
  final List<int> _recentMs = [];
  int asked = 0, given = 0, refused = 0;

  /// Is [p] an ask (or our own answer coming back)? Then it is this
  /// service's and nobody else's: the chat never shows it. [from] is the
  /// bare callsign that wrote it.
  bool takes(XprsPacket p, String from) {
    final self = ownCall().split('-').first.toUpperCase();
    if (from.toUpperCase() == self) return _ownAnswers.contains(xprsIdentifier(p));
    final f = (p['file'] ?? '').trim();
    final ref = MediaRef.parse(f.startsWith('file:') ? f : 'file:$f');
    if (ref == null || ref.ext.toLowerCase() != ext) return false;
    unawaited(_answer(p, from, ref));
    return true;
  }

  Future<void> _answer(XprsPacket p, String from, MediaRef ref) async {
    asked++;
    final id = xprsIdentifier(p);
    if (!enabled() || _answered.contains(id)) return;
    final t = now().millisecondsSinceEpoch;
    _recentMs.removeWhere((ms) => t - ms > 3600 * 1000);
    if (_recentMs.length >= perHour) return;
    _recentMs.add(t);
    _remember(_answered, id);
    final why = await answerFor(p, from, ref);
    if (why == null) {
      given++;
    } else {
      refused++;
    }
  }

  /// Checks the ask and answers it. Null when the key was given, else why
  /// not (for the log and the tests).
  Future<String?> answerFor(XprsPacket p, String from, MediaRef ref) async {
    final d = ownScalar();
    final mine = ownTelegram();
    if (d == null) return 'no key here';
    if (mine == null) return 'no Telegram account stated';
    final size = int.tryParse(p['size'] ?? '');
    if (size != null && size > maxBytes) return 'too big';
    final bytes = await bytesOf(ref);
    if (bytes == null || bytes.length > maxBytes) return 'file did not come';
    Map<String, Object?> ask;
    try {
      ask = (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
    } catch (_) {
      return 'not an ask';
    }
    final eHex = '${ask['e'] ?? ''}';
    final x = '${ask['x'] ?? ''}';
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(eHex) || x.isEmpty) return 'not an ask';
    final e = _hex(eHex);
    Uint8List? opened;
    try {
      opened = XprsCrypto.decryptFrom(d, e, base64Url.decode(base64Url.normalize(x)));
    } catch (_) {
      opened = null;
    }
    if (opened == null) return 'not sealed to us';
    String tg;
    try {
      tg = '${(jsonDecode(utf8.decode(opened)) as Map)['tg'] ?? ''}';
    } catch (_) {
      return 'not an ask';
    }
    TelegramInitData? launch;
    for (final bot in bots) {
      launch = await telegramInitDataSigned(tg, bot, now: now(), publicKeyHex: telegramKeyHex);
      if (launch != null) break;
    }
    if (launch == null) return 'not signed by Telegram for our bot, or too old';
    if (launch.tgCallsign?.toUpperCase() != mine.toUpperCase()) {
      tell('A Telegram account that is not yours asked for your XPRS key. It was not given.');
      return 'another Telegram account';
    }
    final once = launch.fields['signature'] ?? '';
    if (_answered.contains('tg:$once')) return 'launch already answered';
    _remember(_answered, 'tg:$once');
    final nsec = ownNsec() ?? '';
    if (!nsec.startsWith('nsec1')) return 'no key here';
    final sealed = XprsCrypto.encryptFor(d, e, Uint8List.fromList(utf8.encode(nsec)));
    if (sealed == null) return 'could not seal';
    final self = ownCall();
    final head = XprsPacket.of({
      't': 'message',
      'f': self,
      'd': from,
      'ts': xprsNowTs(now().millisecondsSinceEpoch),
      'r': xprsIdentifier(p),
      'x': base64Url.encode(sealed).replaceAll('=', ''),
    });
    final signed = xprsSign(head, d);
    _remember(_ownAnswers, xprsIdentifier(signed));
    await send(signed.encode());
    tell('Your XPRS identity is now also in Telegram (the map you opened there).');
    return null;
  }

  /// Forgets what was answered (tests).
  void reset() {
    _answered.clear();
    _ownAnswers.clear();
    _recentMs.clear();
  }

  static void _remember(Set<String> s, String v) {
    s.add(v);
    if (s.length > 512) s.remove(s.first);
  }

  static Uint8List _hex(String h) =>
      Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
}
