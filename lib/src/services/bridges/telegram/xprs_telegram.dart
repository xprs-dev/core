/*
 * XprsTelegram — the person's own Telegram account on this device
 * (app/docs/plan-telegram.md, step 1).
 *
 * Core, plain Dart. The app's Bridges page and any host without a screen use
 * the same [state] and [act]. What it does:
 *  - logs in (a QR code scanned in the Telegram app, or phone, code and the
 *    two-step password) and keeps the session in `telegram.zx` in the
 *    profile's folder, encrypted with the profile when the profile is. The
 *    session never leaves this device and nothing here exports it;
 *  - hands every new message of a person, a bot or a group the account is in
 *    to the receive door as a message from that chat (`TG<id>`, `TG<id>G`,
 *    `TG<id>H`, telegram_ids.dart), unsigned, on bearer `telegram`, so Chat
 *    shows it like any other conversation. Broadcast channels are left out;
 *  - carries what the person writes to such an address to Telegram instead
 *    of the air ([XprsSend.foreignSend]); nothing addressed to Telegram is
 *    ever aired ([XprsPublisher] drops it);
 *  - names each chat `TG:<name>` with its picture, for Chat and the people
 *    finder ([XprsProfiles.local], [XprsNames.foreign]).
 *
 * Told, not asked: Telegram pushes updates over the open connection
 * (TgAccount), and a page redraws on [revision].
 */

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:reticulum/reticulum.dart' show MediaRef;

import '../../../platform/core_host.dart';
import '../../../platform/fs.dart';
import '../../../platform/off_thread.dart';
import '../../../platform/os.dart' as platform;
import '../../../profile/profile_service.dart';
import '../../../profile/storage_paths.dart';
import '../../../storage/store_db.dart';
import '../../../util/observable.dart';
import '../../log_service.dart';
import '../../receive/packet_gateway.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_id.dart';
import '../../xprs/xprs_lxmf_bridge.dart';
import '../../xprs/xprs_names.dart';
import '../../xprs/xprs_outbox.dart';
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_profiles.dart';
import '../../xprs/xprs_self.dart';
import '../../xprs/xprs_send.dart';
import 'telegram_connect.dart';
import 'telegram_ids.dart';

/// Where a login or the account stands, as a page shows it.
enum TelegramStatus { off, connecting, qr, code, password, online, error }

class XprsTelegram {
  XprsTelegram();
  static final XprsTelegram instance = XprsTelegram();

  /// The application's Telegram API id and hash (my.telegram.org), given at
  /// build time; a person may enter their own on the Bridges page instead.
  static const int _builtId = int.fromEnvironment('TG_API_ID');
  static const String _builtHash = String.fromEnvironment('TG_API_HASH');

  /// Where `telegram.zx` lives; the default is the active profile's folder.
  String? Function()? pathOf;

  /// The socket; the default is TCP where there are sockets.
  Connector? connector = telegramConnector();

  /// Bumped on every change a page shows.
  final Observable<int> revision = Observable<int>(0);

  TelegramStatus status = TelegramStatus.off;
  String? error;
  String? qrUrl;
  DateTime? qrExpires;
  String? passwordHint;
  String? codeVia;

  /// Messages carried each way since start, and sends that failed.
  int delivered = 0, sent = 0, sendFailed = 0;

  ZxSqlDb? _db;
  String? _dbPath;
  String? _failedPath;
  TgClient? _c;
  TgAccount? _acct;
  NeedCode? _codeStep;
  Timer? _qrAgain, _saveSoon;
  int _qrShown = 0;
  bool _started = false;
  StreamSubscription<Object>? _loginUpd;
  StreamSubscription<TgMessage>? _msgSub;

  /// Every chat this account can write to, by XPRS address.
  final Map<String, TgPeer> _byCall = {};

  /// §5 identifiers of messages carried each way, with the Telegram message
  /// they are, so a reply on one side is a reply on the other. Bounded.
  final Map<String, (String, int)> _tgOf = {};
  final Map<String, String> _idOf = {};

  /// What we just sent, so Telegram's copy of it is not shown twice.
  final List<(String, String, int)> _echo = [];

  static const String _kSession = 'session';
  static const String _kApi = 'api';
  static String _kPhoto(int id) => 'photo.$id';

  void _bump() => revision.value++;

  // ── storage ────────────────────────────────────────────────────────────

  String? _defaultPath() {
    if (ProfileService.instance.activeProfile == null) return null;
    try {
      return activeProfileRoot().getAbsolutePath('telegram.zx');
    } catch (_) {
      return null;
    }
  }

  bool _ensure() {
    final path = (pathOf ?? _defaultPath).call();
    // The store is the one of the profile (or folder) in use now.
    if (_db != null && path == _dbPath) return true;
    if (_db != null) {
      try {
        _db!.dispose();
      } catch (_) {}
      _db = null;
    }
    if (path == null || path.isEmpty || path == _failedPath) return false;
    try {
      final slash = path.lastIndexOf('/');
      if (slash > 0) {
        final dir = fs.directory(path.substring(0, slash));
        if (!dir.existsSync()) dir.createSync(recursive: true);
      }
      final db = openStoreDb(path);
      db.execute('CREATE TABLE IF NOT EXISTS kv ('
          'k TEXT PRIMARY KEY, v TEXT NOT NULL)');
      _db = db;
      _dbPath = path;
      return true;
    } catch (_) {
      _failedPath = path;
      return false;
    }
  }

  String? _get(String k) {
    if (!_ensure()) return null;
    final r = _db!.select('SELECT v FROM kv WHERE k = ? LIMIT 1', [k]);
    return r.isEmpty ? null : r.first['v'].toString();
  }

  void _put(String k, String? v) {
    if (!_ensure()) return;
    if (v == null) {
      _db!.execute('DELETE FROM kv WHERE k = ?', [k]);
    } else {
      _db!.execute('INSERT OR REPLACE INTO kv(k, v) VALUES(?, ?)', [k, v]);
    }
  }

  ({int id, String hash})? get _api {
    final own = _get(_kApi);
    if (own != null) {
      try {
        final m = jsonDecode(own) as Map;
        return (id: m['id'] as int, hash: m['hash'] as String);
      } catch (_) {}
    }
    if (_builtId == 0 || _builtHash.isEmpty) return null;
    return (id: _builtId, hash: _builtHash);
  }

  // ── life ───────────────────────────────────────────────────────────────

  /// Start with the host: wire the hooks and reconnect a saved account.
  /// Idempotent.
  void start() {
    if (_started) return;
    _started = true;
    XprsSend.foreignSend['telegram'] = _send;
    XprsNames.foreign['telegram'] = _find;
    ProfileService.instance.activeProfileNotifier.addListener(_onSwitch);
    unawaited(_resume());
  }

  void _onSwitch() {
    unawaited(_stop());
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
    _failedPath = null;
    unawaited(_resume());
  }

  Future<void> _resume() async {
    final saved = _get(_kSession);
    if (saved == null) return;
    try {
      await _online(jsonDecode(saved) as Map<String, Object?>);
    } catch (e) {
      _fail('could not reconnect: $e');
    }
  }

  TgClient? _newClient({int homeDc = 2}) {
    final api = _api;
    final conn = connector;
    if (api == null) {
      _fail('no Telegram API id on this build: enter one');
      return null;
    }
    if (conn == null) {
      _fail('Telegram needs a network socket, which this platform lacks');
      return null;
    }
    return TgClient(
        AppInfo(
            apiId: api.id,
            apiHash: api.hash,
            deviceModel: 'XPRS',
            systemVersion: platform.isAndroid
                ? 'Android'
                : platform.isWindows
                    ? 'Windows'
                    : platform.isMacOS
                        ? 'macOS'
                        : 'Linux',
            appVersion: '1'),
        conn,
        dcs: productionDcs,
        homeDc: homeDc);
  }

  void _fail(String why) {
    error = why;
    status = TelegramStatus.error;
    LogService.instance.add('Telegram: $why');
    _bump();
  }

  Future<void> _stop() async {
    _qrAgain?.cancel();
    _qrAgain = null;
    await _loginUpd?.cancel();
    _loginUpd = null;
    await _msgSub?.cancel();
    _msgSub = null;
    final a = _acct, c = _c;
    _acct = null;
    _c = null;
    _codeStep = null;
    try {
      if (a != null) {
        await a.close();
      } else {
        await c?.close();
      }
    } catch (_) {}
    if (_byCall.isNotEmpty) {
      _byCall.clear();
      XprsProfiles.instance.dropLocal((c) => telegramPeerOf(c) != null);
    }
    status = TelegramStatus.off;
    _bump();
  }

  // ── logging in ─────────────────────────────────────────────────────────

  /// Begin a login: [phone] empty for a QR code, else the code is sent.
  Future<String?> beginLogin({String phone = ''}) async {
    await _stop();
    error = null;
    _qrShown = 0;
    final c = _newClient();
    if (c == null) return error;
    _c = c;
    status = TelegramStatus.connecting;
    _bump();
    try {
      if (phone.trim().isEmpty) {
        _loginUpd = c.updates.listen((u) {
          if (isLoginTokenUpdate(u)) {
            unawaited(_qrStep());
          }
        });
        await _qrStep();
      } else {
        _codeStep = await TgAuth(c).sendCode(phone);
        codeVia = _codeStep!.via;
        status = TelegramStatus.code;
        _bump();
      }
      return null;
    } catch (e) {
      _fail('$e');
      return error;
    }
  }

  /// Ask for the QR token again: a fresh one, or the login it completed.
  Future<void> _qrStep() async {
    final c = _c;
    if (c == null || _acct != null) return;
    try {
      await _after(await TgAuth(c).qrLogin());
    } catch (e) {
      _fail('$e');
    }
  }

  Future<String?> enterCode(String code) async {
    final c = _c, step = _codeStep;
    if (c == null || step == null) return 'no login in progress';
    try {
      await _after(await TgAuth(c).signIn(step, code));
      return null;
    } catch (e) {
      error = '$e';
      _bump();
      return error;
    }
  }

  Future<String?> enterPassword(String password) async {
    final c = _c;
    if (c == null) return 'no login in progress';
    try {
      await _after(await TgAuth(c).checkPassword(password,
          offThread: (work) => offThread((_) => work(), 0)));
      return null;
    } catch (e) {
      error = '$e';
      _bump();
      return error;
    }
  }

  Future<void> _after(LoginStep step) async {
    switch (step) {
      case NeedQrScan(:final expires):
        // Nobody scanned six codes in a row (about three minutes): stop
        // asking Telegram for more until the person asks again.
        if (++_qrShown > 6) {
          await _stop();
          _fail('the QR code was not scanned in time; try again');
          return;
        }
        qrUrl = step.url;
        qrExpires = expires;
        status = TelegramStatus.qr;
        // A token lives about half a minute: a fresh one when it ends, only
        // while the code is on show (a one-shot, re-armed by the next one).
        _qrAgain?.cancel();
        final left = expires.difference(DateTime.now());
        _qrAgain = Timer(
            left.isNegative ? const Duration(seconds: 1) : left, _qrStep);
      case NeedPassword(:final hint):
        passwordHint = hint;
        status = TelegramStatus.password;
      case NeedSignUp():
        _fail('this phone number has no Telegram account');
        return;
      case NeedCode():
        status = TelegramStatus.code;
      case LoggedIn():
        _qrAgain?.cancel();
        await _loginUpd?.cancel();
        _loginUpd = null;
        qrUrl = null;
        final c = _c!;
        _c = null;
        await _online(null, client: c);
        return;
    }
    _bump();
  }

  // ── the account ────────────────────────────────────────────────────────

  Future<void> _online(Map<String, Object?>? saved, {TgClient? client}) async {
    final c = client ?? _newClient(homeDc: (saved?['dc'] as int?) ?? 2);
    if (c == null) return;
    status = TelegramStatus.connecting;
    _bump();
    final a = TgAccount(c, state: saved);
    _acct = a;
    a.onStateChanged = _saveLater;
    _msgSub = a.messages.listen(_onMessage);
    try {
      await a.start();
    } on RpcError catch (e) {
      if (e.message == 'AUTH_KEY_UNREGISTERED' ||
          e.message == 'SESSION_REVOKED' ||
          e.message == 'USER_DEACTIVATED') {
        // Logged out from another device: the session is gone.
        _put(_kSession, null);
        await _stop();
        _fail('logged out of Telegram (${e.message})');
        return;
      }
      rethrow;
    }
    status = TelegramStatus.online;
    error = null;
    _saveNow();
    _bump();
    final first = saved == null;
    try {
      await a.contacts();
      final dialogs = await a.dialogs(limit: 100);
      _learn();
      if (first) {
        // A new link: the latest word of the most recent conversations, so
        // they are on the rail at once rather than at their next message.
        var n = 0;
        for (final (p, last) in dialogs) {
          if (last == null || !_carried(p)) continue;
          _onMessage(last);
          if (++n >= 30) break;
        }
      }
    } catch (e) {
      LogService.instance.add('Telegram: lists failed: $e');
    }
    unawaited(_fetchPhotos());
  }

  /// Persons, bots and groups; a broadcast channel is somebody's news feed.
  static bool _carried(TgPeer p) => p.kind == PeerKind.user || p.isGroup;

  void _saveLater() {
    _saveSoon ??= Timer(const Duration(seconds: 2), _saveNow);
  }

  void _saveNow() {
    _saveSoon?.cancel();
    _saveSoon = null;
    final a = _acct;
    if (a == null) return;
    try {
      _put(_kSession, jsonEncode(a.state));
    } catch (e) {
      LogService.instance.add('Telegram: could not keep the session: $e');
    }
  }

  /// Every chat by address, named for Chat and the finder.
  void _learn() {
    final a = _acct;
    if (a == null) return;
    final names = <String, String>{};
    for (final p in a.peers.all) {
      if (!_carried(p)) continue;
      final call = telegramCallOf(p.key);
      if (call == null) continue;
      _byCall[call] = p;
      names[call] = p.isSelf ? 'TG:Saved Messages' : 'TG:${p.title}';
    }
    XprsProfiles.instance.localNames(names);
    _bump();
  }

  /// Pictures, one at a time, each fetched once per picture and kept in the
  /// media store.
  Future<void> _fetchPhotos() async {
    final archive = CoreHost.mediaArchive();
    if (archive == null) return;
    final pics = <String, MediaRef>{};
    for (final e in _byCall.entries.toList()) {
      final a = _acct;
      if (a == null) return;
      final id = e.value.photoId;
      if (id == null) continue;
      var token = _get(_kPhoto(id));
      if (token == null) {
        try {
          final bytes = await a.photo(e.value.key);
          if (bytes == null || bytes.isEmpty) continue;
          token = archive.putBytes(Uint8List.fromList(bytes), 'jpg',
              name: 'telegram-${e.key}.jpg');
          _put(_kPhoto(id), token);
        } catch (err) {
          LogService.instance.add('Telegram: picture of ${e.key} failed: $err');
          continue;
        }
      }
      final ref = MediaRef.parse(token);
      if (ref != null) pics[e.key] = ref;
      if (pics.length % 20 == 0) XprsProfiles.instance.localPictures(pics);
    }
    XprsProfiles.instance.localPictures(pics);
  }

  // ── messages in ────────────────────────────────────────────────────────

  void _onMessage(TgMessage m) {
    final a = _acct;
    if (a == null) return;
    final chat = a.peers[m.chat];
    if (chat == null || !_carried(chat)) return;
    final call = telegramCallOf(m.chat);
    if (call == null) return;
    final mine = XprsSelf.instance.forPeer(call);
    final self = mine.isNotEmpty ? mine : XprsArchive.instance.selfCallsign;
    if (self.isEmpty) return;
    _byCall[call] ??= chat;
    if (m.out) {
      final now = DateTime.now().millisecondsSinceEpoch;
      _echo.removeWhere((e) => now - e.$3 > 120000);
      final i = _echo.indexWhere((e) => e.$1 == m.chat && e.$2 == m.text);
      if (i >= 0) {
        _echo.removeAt(i);
        return;
      }
    }
    final r = m.replyTo == null ? null : _idOf['${m.chat}/${m.replyTo}'];
    final p = packetFor(m, chat,
        author: a.peers[m.from],
        self: self,
        via: XprsArchive.instance.archiverName,
        replyId: r);
    if (p == null) return;
    _remember(xprsIdentifier(p), m.chat, m.id);
    delivered++;
    PacketGateway.instance.receiveInternet(
        call, Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'telegram');
  }

  /// A Telegram message as the packet the receive door takes: from the
  /// chat's address to [self], unsigned, `zmid:` the message's own name
  /// there, `via:` the station that translated it (XPRS.md 9.11.5). In a
  /// group the author's name leads the words; what the person wrote from
  /// another Telegram app is marked as theirs. Null for nothing to show.
  static XprsPacket? packetFor(TgMessage m, TgPeer chat,
      {TgPeer? author,
      required String self,
      String via = '',
      String? replyId}) {
    final call = telegramCallOf(m.chat);
    if (call == null || self.isEmpty) return null;
    final media = switch (m.media) {
      'photo' => '[photo]',
      'document' => '[file]',
      null => '',
      _ => '[attachment]',
    };
    var text = [m.text, media].where((s) => s.isNotEmpty).join(' ');
    if (text.isEmpty) return null;
    if (m.out && !chat.isSelf) {
      text = 'You: $text';
    } else if (chat.kind != PeerKind.user) {
      text = '${author?.title ?? 'Someone'}: $text';
    }
    return _packet({
      't': 'message',
      'f': call,
      'd': self,
      'ts': _ts(m.date),
      'r': replyId,
      'zmid': 'tg${m.chat}.${m.id}',
      'm': XprsLxmfBridge.wordsOf(text),
      'via': via,
    });
  }

  void _remember(String id, String chat, int msg) {
    _tgOf[id] = (chat, msg);
    _idOf['$chat/$msg'] = id;
    while (_tgOf.length > 4000) {
      final k = _tgOf.keys.first;
      final v = _tgOf.remove(k)!;
      _idOf.remove('${v.$1}/${v.$2}');
    }
  }

  static XprsPacket? _packet(Map<String, String?> json) {
    try {
      return XprsPacket.of(json);
    } on ArgumentError {
      return null;
    }
  }

  static String _ts(DateTime d) {
    final n = d.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${two(n.month)}-${two(n.day)}_'
        '${two(n.hour)}:${two(n.minute)}:${two(n.second)}';
  }

  // ── messages out ───────────────────────────────────────────────────────

  /// [XprsSend]'s hook: words to a Telegram address, which have the §5
  /// identifier [id]. False when they cannot go (not linked, unknown chat).
  bool _send(String to, String text, String replyTo, String id) {
    final a = _acct;
    final key = telegramPeerOf(to);
    if (a == null || key == null || text.isEmpty) return false;
    if (a.peers[key] == null) return false;
    final reply = _tgOf[replyTo];
    _echo.add((key, XprsLxmfBridge.textOf(text), DateTime.now().millisecondsSinceEpoch));
    unawaited(() async {
      try {
        final msg = await a.send(key, XprsLxmfBridge.textOf(text),
            replyTo: reply != null && reply.$1 == key ? reply.$2 : null);
        if (msg != null) _remember(id, key, msg);
        // Telegram has it: the tick (delivered to the account's servers).
        XprsOutbox.instance.noteReceipt(id, state: 'ack', peer: to);
        sent++;
      } catch (e) {
        sendFailed++;
        LogService.instance.add('Telegram: send to $to failed: $e');
      }
      _bump();
    }());
    return true;
  }

  // ── the finder ─────────────────────────────────────────────────────────

  /// [XprsNames]'s hook: chats whose `TG:<name>` or address holds [query].
  List<Map<String, Object>> _find(String query, int limit) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty || _byCall.isEmpty) return const [];
    final out = <Map<String, Object>>[];
    for (final e in _byCall.entries) {
      final p = e.value;
      final name = p.isSelf ? 'TG:Saved Messages' : 'TG:${p.title}';
      if (!name.toLowerCase().contains(q) &&
          !e.key.toLowerCase().contains(q)) {
        continue;
      }
      out.add({
        'call': e.key,
        'nick': name,
        'kind': p.kind == PeerKind.user ? 'user' : 'group',
        'ts': 0,
      });
      if (out.length >= limit) break;
    }
    return out;
  }

  // ── what a page reads and does ─────────────────────────────────────────

  Map<String, dynamic> state() {
    final a = _acct;
    final me = a?.selfId == null ? null : a!.peers['u${a.selfId}'];
    var people = 0, groups = 0;
    for (final p in _byCall.values) {
      if (p.kind == PeerKind.user) {
        if (p.isContact) people++;
      } else {
        groups++;
      }
    }
    return {
      'status': status.name,
      'api': _api != null,
      'own_api': _get(_kApi) != null,
      if (error != null) 'error': error,
      if (status == TelegramStatus.qr && qrUrl != null) 'qr': qrUrl,
      if (status == TelegramStatus.qr && qrExpires != null)
        'qr_expires': qrExpires!.millisecondsSinceEpoch,
      if (status == TelegramStatus.code) 'code_via': codeVia,
      if (status == TelegramStatus.password) 'hint': passwordHint ?? '',
      if (me != null) ...{
        'name': me.title,
        if (me.username != null) 'username': me.username,
        'call': telegramCallOf(me.key),
      },
      'contacts': people,
      'groups': groups,
      'delivered': delivered,
      'sent': sent,
      'failed': sendFailed,
    };
  }

  /// One act, as the Bridges page or the admin API sends it. Returns why it
  /// was refused, or null.
  Future<String?> act(Map<String, dynamic> b) async {
    switch (b['action']) {
      case 'telegram.qr':
        return beginLogin();
      case 'telegram.phone':
        final phone = '${b['phone'] ?? ''}'.trim();
        if (phone.isEmpty) return 'a phone number is needed';
        return beginLogin(phone: phone);
      case 'telegram.code':
        return enterCode('${b['code'] ?? ''}');
      case 'telegram.password':
        return enterPassword('${b['password'] ?? ''}');
      case 'telegram.cancel':
        await _stop();
        await _resume();
        return null;
      case 'telegram.api':
        final id = int.tryParse('${b['id'] ?? ''}'.trim());
        final hash = '${b['hash'] ?? ''}'.trim();
        if (id == null && hash.isEmpty) {
          _put(_kApi, null);
        } else if (id == null || !RegExp(r'^[0-9a-f]{32}$').hasMatch(hash)) {
          return 'an API id is a number and its hash 32 hexadecimal characters';
        } else {
          _put(_kApi, jsonEncode({'id': id, 'hash': hash}));
        }
        if (status == TelegramStatus.error) {
          error = null;
          status = TelegramStatus.off;
        }
        _bump();
        return null;
      case 'telegram.logout':
        final a = _acct;
        try {
          if (a != null) await TgAuth(a.c).logOut();
        } catch (_) {}
        _put(_kSession, null);
        await _stop();
        return null;
    }
    return 'unknown act';
  }
}
