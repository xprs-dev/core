/*
 * TelegramLink — how the Telegram bridge talks to Telegram, and nothing more.
 *
 * The MTProto client (socket, AES-IGE, inflating and parsing every answer,
 * catching up on missed updates) is heavy and was on the isolate that draws:
 * a busy account held the phone's screen for minutes at a start (2026-12-20).
 * So XprsTelegram never holds a TgClient or a TgAccount. It holds a link:
 *
 *  - on a platform with isolates, the engine (telegram_engine.dart) runs on a
 *    worker of its own (`tg-link`, telegram_worker_io.dart) and only what the
 *    bridge asked for crosses: small decoded messages of the chats Chat
 *    shows, peer changes, the session to keep (at most every 30 s);
 *  - on the web there is no link: a browser has no raw sockets
 *    (telegram_worker_web.dart);
 *  - in tests, a fake that records every call and answers when told to.
 *
 * Every call is asynchronous and nothing here may be awaited before Chat has
 * what the device already keeps (XprsTelegram reads its archive first).
 */
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';

/// A new message pushed by Telegram, of a chat the bridge carries.
class TgLinkMessage {
  TgLinkMessage(this.m);
  final TgMessage m;
}

/// Peers learned or changed since the last such event, as
/// `TgPeer.toJson()` maps (PeerCache.loadJson takes them).
class TgLinkPeers {
  TgLinkPeers(this.peers);
  final List<Map<String, Object?>> peers;
}

/// The session to keep, JSON-encoded on the worker: [session] is
/// TgAccount.state without its peers (keys and the update position, small,
/// kept at most every 30 s); [peers] their list, only when one changed
/// since it was last handed over (large, kept rarely).
class TgLinkState {
  TgLinkState(this.session, {this.peers, this.selfId});
  final String session;
  final String? peers;
  final int? selfId;
}

/// Telegram said a QR login token was used or renewed.
class TgLinkLoginToken {
  const TgLinkLoginToken();
}

/// The link ended by itself (its worker stopped): calls in flight failed.
class TgLinkGone {
  const TgLinkGone(this.why);
  final String why;
}

/// A failure from the other side of the link. [message] is Telegram's own
/// error name for an RPC error (`AUTH_KEY_UNREGISTERED`), else the text.
class TelegramLinkError implements Exception {
  TelegramLinkError(this.message, {this.rpc = false});
  final String message;
  final bool rpc;
  @override
  String toString() => message;
}

/// Everything the bridge asks of Telegram.
abstract class TelegramLink {
  /// [TgLinkMessage], [TgLinkPeers], [TgLinkState], [TgLinkLoginToken],
  /// [TgLinkGone].
  Stream<Object> get events;

  /// A client for [homeDc]; with [session] (TgAccount.state without its
  /// peers, JSON) and [peers] (their JSON list), the account it was, ready
  /// to [start]. Strings, not maps: a string crosses to a worker as one
  /// copy, a map is walked on the isolate that sends it. Nothing goes on the
  /// network yet.
  Future<void> connect({String? session, String? peers, int homeDc = 2});

  Future<LoginStep> qrLogin();
  Future<String> sendCode(String phone);
  Future<LoginStep> signIn(String code);
  Future<LoginStep> checkPassword(String password);

  /// Catch up from the saved position and listen. Our own user id.
  Future<int?> start();

  /// The chats whose messages cross ([TgLinkMessage]); persons and bots
  /// always do. Updates of any other chat stay on the other side.
  void setShown(Set<String> keys);

  Future<List<TgPeer>> contacts();
  Future<List<(TgPeer, TgMessage?)>> dialogs({int limit = 100});
  Future<List<TgMessage>> history(String chat, {int limit = 30, int? topic});
  Future<int?> send(String chat, String text, {int? replyTo, int? topic});
  /// This account's reaction on message [msg]: [emoji], or none when empty.
  Future<void> react(String chat, int msg, String emoji);
  Future<Uint8List?> photo(String key);
  Future<(Uint8List, String)?> emojiPicture(int emojiId);
  Future<List<TgTopic>> forumTopics(String chat);
  Future<TgMessage?> message(String chat, int msg);

  /// [f]'s bytes to [onPart] as they come; true when all were handed over.
  Future<bool> downloadTo(TgFile f, Future<bool> Function(Uint8List part) onPart);

  Future<void> logOut();

  /// Disconnects; the link is not used again.
  Future<void> close();
}
