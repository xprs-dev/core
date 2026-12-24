/*
 * Telegram chats as XPRS addresses (XPRS.md 3.2, a node of another network):
 *
 *   a person (or a bot)        TG<user id>      TG512345678
 *   a basic group              TG<chat id>G     TG4512345678G
 *   a supergroup or channel    TG<channel id>H  TG1234567890H
 *   a topic of such a group    TG<channel id>H<topic id>  TG1234567890H57
 *
 * A topic is a folder of its group (XPRS.md 10.2's shape): its own
 * conversation, named "Group › Topic", whose address starts with the
 * group's. The General topic is the group itself.
 *
 * Nobody's licence: TG is Guatemala's prefix, but an issued callsign ends in
 * letters after its numeral, and these are all digits (at least five) with
 * at most one closing letter. No key derives them and nobody signs as them.
 */

/// Telegram's own id of message [id] in the group at [groupCall] (`TG<n>G`,
/// `TG<n>H`), as a gateway writes it in `zmid:` (XPRS.md 9.11.5): the
/// chat's number and the message's, `6022650135-41`. Every copy of one
/// Telegram message names it the same way, whoever carried it.
String telegramMessageId(String groupCall, int id) {
  final n = _tgDigits.firstMatch(groupCall)?.group(1) ?? '';
  return '$n-$id';
}

/// The XPRS address of a Telegram peer key (`u<id>`, `c<id>`, `ch<id>`);
/// with [topic] (not the General one, 1), that topic of the group.
String? telegramCallOf(String peerKey, {int? topic}) {
  if (peerKey.startsWith('ch')) {
    final t = topic == null || topic == 1 ? '' : '$topic';
    return 'TG${peerKey.substring(2)}H$t';
  }
  if (peerKey.startsWith('c')) return 'TG${peerKey.substring(1)}G';
  if (peerKey.startsWith('u')) return 'TG${peerKey.substring(1)}';
  return null;
}

final RegExp _call = RegExp(r'^TG([0-9]{5,12})(G|H([0-9]{1,9})?)?$');

/// The Telegram peer key an XPRS address names, or null when it names none.
String? telegramPeerOf(String call) {
  final m = _call.firstMatch(call.trim().toUpperCase());
  if (m == null) return null;
  final kind = m.group(2) ?? '';
  if (kind == 'G') return 'c${m.group(1)}';
  if (kind.startsWith('H')) return 'ch${m.group(1)}';
  return 'u${m.group(1)}';
}

/// The topic an XPRS address names inside its group, or null for a whole
/// chat (and for the General topic, which is the group itself).
int? telegramTopicOf(String call) {
  final m = _call.firstMatch(call.trim().toUpperCase());
  final t = m?.group(3);
  return t == null ? null : int.tryParse(t);
}

/// The group a topic's address is a folder of; null for any other address.
String? telegramGroupOf(String call) {
  final c = call.trim().toUpperCase();
  final m = _call.firstMatch(c);
  if (m == null || m.group(3) == null) return null;
  return 'TG${m.group(1)}H';
}

final RegExp _tgDigits = RegExp(r'^TG([0-9]+)');
