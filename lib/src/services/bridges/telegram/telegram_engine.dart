/*
 * TelegramEngine — the MTProto client and the account, and the only place
 * that makes them (arch guard `telegram-client-off-main`).
 *
 * It runs where its link puts it: on the `tg-link` worker isolate on every
 * platform with isolates (telegram_worker_io.dart), in place on the web.
 * What it hands back is small and decoded: the messages of chats the bridge
 * carries, peers that changed, the session to keep. Updates of chats nobody
 * shows are read and dropped here; they never reach the isolate that draws.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';

import 'telegram_link.dart';

class TelegramEngine {
  TelegramEngine(this.emit, {required this.appInfo, required this.connector});

  /// Where events go ([TgLinkMessage], [TgLinkPeers], [TgLinkState],
  /// [TgLinkLoginToken]).
  final void Function(Object event) emit;
  final AppInfo appInfo;
  final Connector? connector;

  TgClient? _c;
  TgAccount? _a;
  NeedCode? _code;
  StreamSubscription<Object>? _loginUpd;
  StreamSubscription<TgMessage>? _msgs;
  Set<String> _shown = {};
  Timer? _saveSoon;

  /// What each peer looked like when last sent, so only changes cross.
  final Map<String, String> _peerSent = {};
  int _peerRev = -1, _peersSavedRev = -1;

  // Counters for the bridge's `perf: telegram` line.
  int updatesIn = 0, updatesCrossed = 0;

  TgClient _client(int homeDc) {
    final conn = connector;
    if (conn == null) {
      throw TelegramLinkError('Telegram needs a network socket, which this platform lacks');
    }
    return TgClient(appInfo, conn, dcs: productionDcs, homeDc: homeDc);
  }

  Future<void> connect(String? session, String? peers, int homeDc) async {
    await close();
    final c = _client(homeDc);
    _c = c;
    if (session == null) return;
    final saved = (jsonDecode(session) as Map).cast<String, Object?>();
    if (peers != null) saved['peers'] = jsonDecode(peers);
    _account(c, saved);
  }

  void _account(TgClient c, Map<String, Object?>? saved) {
    final a = TgAccount(c, state: saved);
    _a = a;
    _peerSent.clear();
    a.onStateChanged = _saveLater;
    _msgs = a.messages.listen((m) {
      updatesIn++;
      _syncPeers();
      if (m.chat.startsWith('u') || _shown.contains(m.chat)) {
        updatesCrossed++;
        emit(TgLinkMessage(m));
      }
    });
    // The peers a saved session already knew: the bridge has them.
    for (final p in a.peers.all) {
      _peerSent[p.key] = jsonEncode(p.toJson());
    }
    _peerRev = a.peers.revision;
    _peersSavedRev = saved == null ? -1 : a.peers.revision;
  }

  TgClient get _cl => _c ?? (throw TelegramLinkError('not connected'));
  TgAccount get _acct => _a ?? (throw TelegramLinkError('not logged in'));

  Future<LoginStep> qrLogin() async {
    final c = _cl;
    _loginUpd ??= c.updates.listen((u) {
      if (isLoginTokenUpdate(u)) emit(const TgLinkLoginToken());
    });
    return _logged(await TgAuth(c).qrLogin());
  }

  Future<String> sendCode(String phone) async {
    final step = await TgAuth(_cl).sendCode(phone);
    _code = step;
    return step.via;
  }

  Future<LoginStep> signIn(String code) async {
    final step = _code ?? (throw TelegramLinkError('no login in progress'));
    return _logged(await TgAuth(_cl).signIn(step, code));
  }

  Future<LoginStep> checkPassword(String password) async =>
      _logged(await TgAuth(_cl).checkPassword(password));

  /// A finished login becomes the account.
  LoginStep _logged(LoginStep step) {
    if (step is LoggedIn) {
      unawaited(_loginUpd?.cancel());
      _loginUpd = null;
      _code = null;
      _account(_cl, null);
    }
    return step;
  }

  Future<int?> start() async {
    final a = _acct;
    await a.start();
    _syncPeers();
    _saveNow();
    return a.selfId;
  }

  void setShown(Set<String> keys) => _shown = keys;

  /// Peers changed since the last call cross as one event.
  void _syncPeers() {
    final a = _a;
    if (a == null || a.peers.revision == _peerRev) return;
    _peerRev = a.peers.revision;
    final changed = <Map<String, Object?>>[];
    for (final p in a.peers.all) {
      final j = p.toJson();
      final s = jsonEncode(j);
      if (_peerSent[p.key] == s) continue;
      _peerSent[p.key] = s;
      changed.add(j);
    }
    if (changed.isNotEmpty) emit(TgLinkPeers(changed));
  }

  /// The session is kept at most every 30 s: it holds every peer, and
  /// encoding it on each update was the cost of a busy account.
  void _saveLater() {
    _saveSoon ??= Timer(const Duration(seconds: 30), _saveNow);
  }

  void _saveNow() {
    _saveSoon?.cancel();
    _saveSoon = null;
    final a = _a;
    if (a == null) return;
    final state = a.state;
    final peers = state.remove('peers');
    final rev = a.peers.revision;
    emit(TgLinkState(jsonEncode(state),
        peers: rev == _peersSavedRev ? null : jsonEncode(peers),
        selfId: a.selfId));
    _peersSavedRev = rev;
  }

  Future<T> _peersAfter<T>(Future<T> f) async {
    final r = await f;
    _syncPeers();
    return r;
  }

  Future<List<TgPeer>> contacts() => _peersAfter(_acct.contacts());
  Future<List<(TgPeer, TgMessage?)>> dialogs(int limit) =>
      _peersAfter(_acct.dialogs(limit: limit));
  Future<List<TgMessage>> history(String chat, int limit, int? topic) =>
      _peersAfter(_acct.history(chat, limit: limit, topic: topic));
  Future<int?> send(String chat, String text, int? replyTo, int? topic) =>
      _acct.send(chat, text, replyTo: replyTo, topic: topic);
  Future<void> react(String chat, int msg, String emoji) =>
      _acct.react(chat, msg, emoji);
  Future<Uint8List?> photo(String key) => _acct.photo(key);
  Future<(Uint8List, String)?> emojiPicture(int id) => _acct.emojiPicture(id);
  Future<List<TgTopic>> forumTopics(String chat) => _acct.forumTopics(chat);
  Future<TgMessage?> message(String chat, int msg) => _acct.message(chat, msg);
  Future<bool> downloadTo(TgFile f, Future<bool> Function(Uint8List) onPart) =>
      _acct.downloadTo(f, onPart);

  Future<void> logOut() async {
    final c = _c;
    if (c != null) await TgAuth(c).logOut();
  }

  Future<void> close() async {
    _saveNow();
    await _loginUpd?.cancel();
    _loginUpd = null;
    await _msgs?.cancel();
    _msgs = null;
    final a = _a, c = _c;
    _a = null;
    _c = null;
    _code = null;
    try {
      if (a != null) {
        await a.close();
      } else {
        await c?.close();
      }
    } catch (_) {}
  }
}
