/*
 * Telegram chats as XPRS addresses (XPRS.md 3.2, a node of another network):
 *
 *   a person (or a bot)        TG<user id>      TG512345678
 *   a basic group              TG<chat id>G     TG4512345678G
 *   a supergroup or channel    TG<channel id>H  TG1234567890H
 *
 * Nobody's licence: TG is Guatemala's prefix, but an issued callsign ends in
 * letters after its numeral, and these are all digits (at least five) with
 * at most one closing letter. No key derives them and nobody signs as them.
 */

/// The XPRS address of a Telegram peer key (`u<id>`, `c<id>`, `ch<id>`).
String? telegramCallOf(String peerKey) {
  if (peerKey.startsWith('ch')) return 'TG${peerKey.substring(2)}H';
  if (peerKey.startsWith('c')) return 'TG${peerKey.substring(1)}G';
  if (peerKey.startsWith('u')) return 'TG${peerKey.substring(1)}';
  return null;
}

final RegExp _call = RegExp(r'^TG([0-9]{5,12})([GH]?)$');

/// The Telegram peer key an XPRS address names, or null when it names none.
String? telegramPeerOf(String call) {
  final m = _call.firstMatch(call.trim().toUpperCase());
  if (m == null) return null;
  return switch (m.group(2)) {
    'G' => 'c${m.group(1)}',
    'H' => 'ch${m.group(1)}',
    _ => 'u${m.group(1)}',
  };
}
