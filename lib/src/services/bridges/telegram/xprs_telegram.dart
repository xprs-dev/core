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
 *  - hands every new message of a person or a bot, and of the groups the
 *    person chose (Bridges, or opening one in Chat), to the receive door as
 *    a message from that chat (`TG<id>`, `TG<id>G`, `TG<id>H`,
 *    telegram_ids.dart), unsigned, on bearer `telegram`, so Chat shows it
 *    like any other conversation. Broadcast channels are left out; a group
 *    nobody chose stays out of Chat, and one switched off is dropped from it
 *    (Chat asks `hal_xprs_station`, answered by [station]);
 *  - brings a conversation's recent messages when Chat opens it (the history
 *    cue, [history]), marked as history so nothing rings;
 *  - names the topic of each message in a group split into topics, and
 *    keeps a reply in its topic;
 *  - carries what the person writes to such an address to Telegram instead
 *    of the air ([send]); nothing addressed to Telegram is
 *    ever aired ([XprsPublisher] drops it);
 *  - names each chat as Telegram does, with its picture, for Chat and the people
 *    finder ([XprsProfiles.local], [find]).
 *
 * Told, not asked: Telegram pushes updates over the open connection, and a
 * page redraws on [revision].
 *
 * Off the isolate that draws, and the device first (2026-12-20): the client
 * runs on the `tg-link` worker (telegram_link.dart) and this class only
 * ever awaits it in the background. Opening a conversation hands Chat what
 * the archive keeps at once, with no account, no network and no wait; only
 * then is Telegram asked for what is newer, when it is switched on and
 * connected. Switched off ([enabled]), nothing talks to Telegram and the
 * session stays for when it is switched on again.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:reticulum/reticulum.dart' show MediaArchive, MediaRef;

import '../../../platform/core_host.dart';
import '../../../platform/fs.dart';
import '../../../platform/off_thread.dart';
import '../../../platform/os.dart' as platform;
import '../../../profile/profile_service.dart';
import '../../../profile/storage_paths.dart';
import '../../../storage/store_db.dart';
import '../../../util/observable.dart';
import '../../log_service.dart';
import '../../media/media_fetch.dart';
import '../../media/media_ref_index.dart';
import '../../mesh/mesh_courier.dart';
import '../../receive/core_state.dart';
import '../../reticulum/rns_service.dart';
import '../../receive/packet_gateway.dart';
import '../../receive/wapp_delivery.dart';
import '../../linkcards/xprs_card_line.dart';
import '../../xprs/xprs_gateway_dedup.dart';
import '../../people/xprs_people.dart';
import '../../xprs/xprs_carried.dart';
import '../../xprs/xprs_command_courier.dart';
import '../../xprs/xprs_group_act.dart' show xprsGroupName;
import '../../xprs/xprs_groups.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_publisher.dart';
import '../../xprs/xprs_file_lift.dart';
import '../../xprs/xprs_files.dart';
import '../../xprs/xprs_id.dart';
import '../../xprs/xprs_lxmf_bridge.dart';
import '../../xprs/xprs_monitor.dart';
import '../../xprs/xprs_outbox.dart';
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_profiles.dart';
import '../../xprs/xprs_self.dart';
import '../../xprs/xprs_send.dart';
import '../../xprs/xprs_vocab.dart' show xprsNowTs;
import '../xprs_account.dart';
import '../xprs_router.dart';
import 'telegram_archive.dart';
import 'telegram_ids.dart';
import 'telegram_link.dart';
import 'telegram_topic_icon.dart';
import 'telegram_worker.dart';

/// Where a login or the account stands, as a page shows it.
/// `offline`: logged in, but Telegram cannot be reached (no network, or it
/// refused); the device's conversations still open, and it connects again
/// when an internet uplink comes up or a Telegram room is opened.
enum TelegramStatus { off, connecting, qr, code, password, online, offline, error }

class XprsTelegram extends XprsAccount {
  XprsTelegram();
  static final XprsTelegram instance = XprsTelegram();

  /// XPRS's Telegram API id and hash (my.telegram.org). They name the
  /// application to Telegram, not anybody's account, and are in every build
  /// (the Android releases are rebuilt from source by F-Droid, so they are in
  /// the source); a build may still name another with --dart-define.
  static const int _apiId =
      int.fromEnvironment('TG_API_ID', defaultValue: 35256564);
  static const String _apiHash = String.fromEnvironment('TG_API_HASH',
      defaultValue: 'f332a81a87e735bce277ba09fbaceb48');

  /// Where `telegram.zx` lives; the default is the active profile's folder.
  String? Function()? pathOf;

  /// Makes the link to Telegram: its client runs on the `tg-link` worker
  /// (telegram_worker_io.dart); a test hands a fake.
  Future<TelegramLink?> Function() newLink =
      () => spawnTelegramLink(_appInfo());

  static AppInfo _appInfo() => AppInfo(
      apiId: _apiId,
      apiHash: _apiHash,
      deviceModel: 'XPRS',
      systemVersion: platform.isAndroid
          ? 'Android'
          : platform.isWindows
              ? 'Windows'
              : platform.isMacOS
                  ? 'macOS'
                  : 'Linux',
      appVersion: '1');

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

  /// The link to Telegram while one is up (logging in or logged in), and
  /// whether it holds the account ([_online] got past its start).
  TelegramLink? _link;
  bool _linked = false;
  int? _selfId;

  /// The account this device is logged in to is [id] (null: none). What it
  /// writes anywhere is the person's own words, whoever carries them here
  /// ([WappDelivery.ownForeign]).
  void _self(int? id) {
    final was = _selfId;
    if (was == id) return;
    if (was != null) WappDelivery.ownForeign.remove('TG$was');
    _selfId = id;
    if (id != null) WappDelivery.ownForeign.add('TG$id');
  }

  /// Bumped by every stop: a connection still on its way when the bridge
  /// was stopped (switched off, the profile changed) gives up.
  int _gen = 0;
  StreamSubscription<Object>? _linkSub;
  Timer? _qrAgain;
  int _qrShown = 0;
  bool _started = false;

  /// Every peer the account knows, kept with the session and loaded from it
  /// off the isolate that draws, so names, rooms and the archive's
  /// conversations are here before (and without) any connection.
  final Map<String, TgPeer> _peers = {};
  Future<void>? _cacheLoading;
  bool _cacheLoaded = false;

  /// Conversations opened while Telegram was not connected: asked for what
  /// is newer once it is.
  final Set<String> _wantedOffline = {};

  /// Figures for the `perf: telegram` line, since it was last read.
  int _perfEvents = 0, _perfReplayed = 0, _perfOpens = 0, _perfOpenMaxUs = 0;

  /// Every chat this account can write to, by XPRS address.
  final Map<String, TgPeer> _byCall = {};

  /// §5 identifiers of messages carried each way, with the Telegram message
  /// they are, so a reply on one side is a reply on the other. Bounded.
  final Map<String, (String, int, int?)> _tgOf = {};
  final Map<String, String> _idOf = {};

  /// What we just sent, so Telegram's copy of it is not shown twice.
  final List<(String, String, int)> _echo = [];

  /// The groups whose messages come to Chat, by peer key (`c<id>`,
  /// `ch<id>`): the person chooses them. Persons and bots always come.
  final Set<String> _shown = {};
  bool _shownLoaded = false;

  /// When each chat's history was last fetched (ms), so reopening a room
  /// does not fetch it again at once.
  final Map<String, int> _historyAt = {};

  /// Topic titles of the groups split into topics, by peer key.
  final Map<String, Map<int, String>> _topics = {};

  /// Topics told to the gateway of the X5 that states their group, by
  /// address, with when. Telegram lists a group's topics to a person's
  /// account and never to a bot, so the gateway hears of the topics it was
  /// not there to see from us ([_offerTopics]).
  final Map<String, int> _offered = {};

  /// Per group, how Telegram draws each topic: `<colour>,<custom emoji id>`
  /// (0 for none), as `cmd:ztopic` says it in `zicon:`.
  final Map<String, Map<int, String>> _topicIcons = {};
  static String _kIconSaid(String call) => 'iconsaid.$call';
  StreamSubscription<String>? _groupSub;
  int _perfOffered = 0;

  /// A topic offered is offered again after a day if it still has no folder.
  static const int offerAgainMs = 24 * 60 * 60 * 1000;

  /// Commands per pass: the courier holds 16, and a bot answers a stranger
  /// about 30 times an hour. The next pass comes with the folders' news.
  static const int offerBatch = 8;

  /// Messages fetched when a conversation is opened.
  static const int historyLimit = 50;

  /// Not fetched again for the same chat within this.
  static const Duration historyAgain = Duration(minutes: 5);

  static const String _kSession = 'session';
  static const String _kPeers = 'peers';
  static const String _kEnabled = 'enabled';
  static const String _kListsAt = 'lists.at';
  static String _kTopics(String key) => 'topics.$key';
  static const String _kShown = 'shown';
  static String _kSent(String chat, int msg) => 'sent.$chat/$msg';
  static String _kPhoto(int id) => 'photo.$id';
  static String _kEmoji(int id) => 'emoji.$id';
  static const _kArchiveKey = 'archive.key';
  static const _kAutoFiles = 'files.auto';
  static String _tgFileId(TgFile f) => '${f.kind}.${f.id}';

  /// The longest file fetched by itself with its message, unless the person
  /// chose another limit ([autoFileBytes]). A longer one is named in the
  /// words with its size.
  static const fileCap = 20 * 1024 * 1024;

  /// The longest file kept by itself with its message (Bridges > Telegram).
  int get autoFileBytes => int.tryParse(_get(_kAutoFiles) ?? '') ?? fileCap;
  set autoFileBytes(int v) {
    _put(_kAutoFiles, '$v');
    _bump();
  }

  /// Everything this bridge brought in: the conversations and their files,
  /// in one zx file, a private collection (telegram_archive_io.dart).
  TelegramArchive? _archive;
  Future<TelegramArchive?>? _archiveOpening;
  bool _archiveTried = false; // the opening finished, opened or not

  /// The archive's place: `telegram/Telegram.zx` beside this store. Not in
  /// `collections/`: the shelf owns that folder and removes any archive it
  /// did not make (a collection interrupted while copying).
  String? _archivePath() {
    final p = _dbPath;
    if (p == null) return null;
    final slash = p.lastIndexOf('/');
    return '${slash < 0 ? '.' : p.substring(0, slash)}/telegram/Telegram.zx';
  }

  /// Opens the archive once (made on first use, with a key of its own,
  /// kept in this store) and lets the screens read files from it.
  Future<TelegramArchive?> _openArchive() => _archiveOpening ??= () async {
        try {
          return await _openArchiveNow();
        } finally {
          _archiveTried = true;
        }
      }();

  Future<TelegramArchive?> _openArchiveNow() async {
        if (!_ensure()) return null;
        final path = _archivePath();
        if (path == null) return null;
        var key = _get(_kArchiveKey);
        if (key == null || key.isEmpty) {
          key = TelegramArchive.newKey();
          if (key.isEmpty) return null;
          _put(_kArchiveKey, key);
        }
        try {
          final a = await TelegramArchive.open(path,
              secret: storeSecretFor(path), signKey: key);
          _archive = a;
          MediaArchive.holders.add(a);
          XprsFileServer.instance.addMessageResolver(_fileOfMessage);
          return a;
        } catch (e) {
          LogService.instance.add('Telegram: the archive would not open: $e');
          return null;
        }
      }

  Future<void> _closeArchive() async {
    final a = _archive;
    _archive = null;
    _archiveOpening = null;
    _archiveTried = false;
    if (a == null) return;
    MediaArchive.holders.remove(a);
    XprsFileServer.instance.removeMessageResolver(_fileOfMessage);
    try {
      await a.close();
    } catch (_) {}
  }

  /// Files being fetched, one after another (a history of fifty messages
  /// with pictures is fifty fetches, not fifty at once).
  Future<void> _fileQueue = Future<void>.value();

  /// Files that could not be fetched, with when: their message goes without
  /// until [fileAgain] has passed, then the next time it is met (a
  /// conversation opened, a history fetched) tries again. A failure was
  /// for the life of the process, and the message said with "[photo]"
  /// stayed so.
  final Map<String, int> _fileFailed = {};
  static const Duration fileAgain = Duration(minutes: 10);

  bool _failedLately(String tg) {
    final at = _fileFailed[tg];
    if (at == null) return false;
    if (DateTime.now().millisecondsSinceEpoch - at < fileAgain.inMilliseconds) {
      return true;
    }
    _fileFailed.remove(tg);
    return false;
  }
  static String _kTopicIcon(int color, String letter) =>
      'topicicon.$color.$letter';

  void _bump() => revision.value++;

  /// A chat's name as Telegram shows it. The network is said beside it
  /// (Chat's tag), not in it. The account itself is named by its own name,
  /// not "Saved Messages": the same name is its author name in every group
  /// a gateway carries its words from.
  static String _nameOf(TgPeer p) =>
      p.isSelf && p.title.trim().isEmpty ? 'Saved Messages' : p.title;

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

  /// The XPRS callsign proven to be behind the Telegram account [tgCall]
  /// (XPRS.md 6.3.3). A statement alone moves nobody's conversation.
  static String? Function(String tgCall) statedCallOf = _statedCall;

  static String? _statedCall(String tgCall) => WappDelivery.personOf(tgCall);

  /// Does a member of the group [x5] state the account [tgCall]? The group
  /// answers for its members (10.4), so for its bot no other proof is needed; a
  /// stranger who states it hides nothing.
  static bool _botOfGroup(String tgCall, String x5) {
    final people = XprsPeople.instance;
    return people.holders(XprsIdType.telegram, tgCall, min: XprsIdEvidence.signed, people: true).any((h) {
      final c = people.valuesOf(h, XprsIdType.callsign).firstOrNull ?? '';
      return c.isNotEmpty &&
          XprsGroups.instance.rosterOf(x5, haveKey: XprsGroups.instance.keyResolver?.call(x5) != null).verified &&
          WappDelivery.groupAuthorMayPost(x5, c);
    });
  }

  // ── life ───────────────────────────────────────────────────────────────

  /// Start with the host: wire the hooks, hand Chat what the device keeps,
  /// and reconnect a saved account when Telegram is switched on.
  /// Idempotent.
  void start() {
    if (_started) return;
    _started = true;
    XprsRouter.instance.joinAccount(this);
    // The account this device is logged in to is the person's: stated
    // under their key (XPRS.md 6.3.3), so others fold it into them.
    XprsPublisher.ownIdentities[XprsIdType.telegram] = () {
      final id = _selfId;
      return status == TelegramStatus.online && id != null ? ['TG$id'] : null;
    };
    CoreHost.perfSources['tgArchive'] = TelegramArchive.drainCost;
    CoreHost.perfSources['telegram'] = _perfLine;
    ProfileService.instance.activeProfileNotifier.addListener(_onSwitch);
    // A group's record moved (it became known, a folder was listed): the
    // topics of the Telegram group it states may want their folders.
    _groupSub ??= XprsGroups.instance.changes.listen(_onGroupChange);
    unawaited(_resume());
  }

  Map<String, int> _perfLine() {
    final m = <String, int>{
      'events': _perfEvents,
      'replayed': _perfReplayed,
      'opens': _perfOpens,
      'openMaxMs': _perfOpenMaxUs ~/ 1000,
      'linked': _linked ? 1 : 0,
      'topicsOffered': _perfOffered,
    };
    _perfEvents = _perfReplayed = _perfOpens = _perfOpenMaxUs = _perfOffered = 0;
    return m;
  }

  void _onSwitch() {
    unawaited(_stop());
    // The archive is the previous profile's: closed, the next one opened.
    unawaited(_closeArchive());
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
    _failedPath = null;
    _shown.clear();
    _shownLoaded = false;
    _historyAt.clear();
    _topics.clear();
    _offered.clear();
    _topicIcons.clear();
    _peers.clear();
    _self(null);
    _cacheLoading = null;
    _cacheLoaded = false;
    _wantedOffline.clear();
    unawaited(_resume());
  }

  /// Whether Telegram is switched on (Bridges > Telegram). Off, nothing
  /// talks to Telegram; the session is kept, and the conversations the
  /// device holds still open.
  bool get enabled => _get(_kEnabled) != '0';

  /// Switch Telegram on or off without logging out.
  Future<String?> setEnabled(bool on) async {
    if (on == enabled) return null;
    _put(_kEnabled, on ? null : '0');
    LogService.instance.add('Telegram: switched ${on ? 'on' : 'off'}');
    if (on) {
      error = null;
      await _resume();
    } else {
      await _stop();
    }
    _bump();
    return null;
  }

  /// What the device keeps, read once per profile and off the isolate that
  /// draws: the peers saved with the session (names, which chats are
  /// groups or topics), each chat's picture, the topics of each group.
  Future<void> _loadCache() => _cacheLoading ??= () async {
        final sw = Stopwatch()..start();
        var peers = _get(_kPeers);
        final session = _get(_kSession);
        if (peers == null && session != null && session.contains('"peers"')) {
          // Kept inside the session before the peers had a key of their own.
          final split = await offThread(_splitSession, session,
              debugLabel: 'telegram-session');
          _put(_kSession, split.$1);
          _put(_kPeers, peers = split.$2);
        }
        if (peers != null && peers.isNotEmpty) {
          final list = await offThread(_decodePeers, peers,
              debugLabel: 'telegram-peers');
          for (final p in list) {
            _peers[p.key] = p;
            // Who we are before Telegram says so: offline, the name shown.
            if (p.isSelf) _self(_selfId ?? p.id);
          }
        }
        _loadTopics();
        _learn();
        _loadPictures();
        _cacheLoaded = true;
        LogService.instance.add('Telegram: ${_peers.length} chats from the '
            'device in ${sw.elapsedMilliseconds} ms');
      }();

  static (String, String) _splitSession(String session) {
    final m = (jsonDecode(session) as Map).cast<String, Object?>();
    final peers = m.remove('peers');
    return (jsonEncode(m), jsonEncode(peers ?? const []));
  }

  static List<TgPeer> _decodePeers(String json) => [
        for (final m in jsonDecode(json) as List) TgPeer.fromJson(m as Map),
      ];

  /// The topics of every group split into them, as kept: one query.
  void _loadTopics() {
    if (!_ensure()) return;
    for (final r in _db!.select(
        'SELECT k, v FROM kv WHERE k LIKE ? LIMIT 20000', ['topics.%'])) {
      final key = '${r['k']}'.substring('topics.'.length);
      try {
        final m = (jsonDecode('${r['v']}') as Map)
            .map((k, v) => MapEntry(int.parse('$k'), '$v'));
        _topics[key] = m;
        _nameTopics(key, m);
      } catch (_) {}
    }
  }

  /// Each chat's picture, as kept: one query (bounded: an account's chats
  /// number in the hundreds, a very busy one a few thousand), nothing
  /// fetched.
  void _loadPictures() {
    if (!_ensure() || _byCall.isEmpty) return;
    final byPhoto = <String, String>{};
    for (final r in _db!.select(
        'SELECT k, v FROM kv WHERE k LIKE ? LIMIT 20000', ['photo.%'])) {
      byPhoto['${r['k']}'.substring('photo.'.length)] = '${r['v']}';
    }
    final pics = <String, MediaRef>{};
    for (final e in _byCall.entries) {
      final id = e.value.photoId;
      final token = id == null ? null : byPhoto['$id'];
      final ref = token == null ? null : MediaRef.parse(token);
      if (ref != null) pics[e.key] = ref;
    }
    if (pics.isNotEmpty) XprsProfiles.instance.localPictures(pics);
  }

  /// At start, a profile switch, or switched on: the device's conversations
  /// first, then the saved account, connected on the worker in the
  /// background (returns once the device's part is done).
  Future<void> _resume() async {
    await _loadCache();
    unawaited(_openArchive());
    final saved = _get(_kSession);
    if (saved == null || !enabled) return;
    // Not awaited: nobody waits for Telegram, a switch or a start included.
    unawaited(_online(saved).catchError((Object e) {
      _unreachable(e);
    }));
  }

  void _fail(String why) {
    error = why;
    status = TelegramStatus.error;
    LogService.instance.add('Telegram: $why');
    _bump();
  }

  /// Telegram could not be reached with a saved session: not logged out and
  /// nothing the person must do. Says so, logs the cause, and connects again
  /// when the network says it may work now (an uplink came up) or somebody
  /// wants it (a Telegram room opened): never on a clock (performance.md 8.31).
  void _unreachable(Object e) {
    LogService.instance.add('Telegram: not reachable: $e');
    status = TelegramStatus.offline;
    error = null;
    _bump();
    _upSub ??= reachable().listen((_) => _tryAgain());
  }

  /// Connects again if still offline, switched on and logged in.
  void _tryAgain() {
    final saved = _get(_kSession);
    if (status != TelegramStatus.offline || saved == null || !enabled) return;
    unawaited(_online(saved).catchError((Object e) => _unreachable(e)));
  }

  /// When Telegram may be reachable again. Tests replace it.
  Stream<void> Function() reachable = () => RnsService.instance.uplinkUps;
  StreamSubscription<void>? _upSub;

  /// A new link, listened to. Null (and the reason said) when there is none.
  Future<TelegramLink?> _newLink() async {
    final l = await newLink();
    if (l == null) {
      _fail('Telegram needs a network socket, which this platform lacks');
      return null;
    }
    _link = l;
    _linkSub = l.events.listen((e) => _onLinkEvent(l, e));
    return l;
  }

  void _onLinkEvent(TelegramLink l, Object e) {
    if (!identical(_link, l)) return;
    _perfEvents++;
    switch (e) {
      case TgLinkMessage(:final m):
        _onMessage(m);
      case TgLinkPeers(:final peers):
        for (final j in peers) {
          final p = TgPeer.fromJson(j);
          _peers[p.key] = p;
          if (p.isSelf) _self(_selfId ?? p.id);
        }
        _learn();
      case TgLinkState(:final session, :final peers, :final selfId):
        _put(_kSession, session);
        if (peers != null) _put(_kPeers, peers);
        if (selfId != null) _self(selfId);
      case TgLinkLoginToken():
        unawaited(_qrStep());
      case TgLinkGone(:final why):
        _link = null;
        _linked = false;
        unawaited(_linkSub?.cancel());
        _linkSub = null;
        if (_get(_kSession) != null && enabled) {
          _unreachable('the Telegram worker $why');
        } else {
          _fail('the Telegram worker $why');
        }
    }
  }

  Future<void> _stop() async {
    _gen++;
    _qrAgain?.cancel();
    _qrAgain = null;
    unawaited(_upSub?.cancel());
    _upSub = null;
    final l = _link;
    _link = null;
    _linked = false;
    await _linkSub?.cancel();
    _linkSub = null;
    try {
      await l?.close();
    } catch (_) {}
    status = TelegramStatus.off;
    _bump();
  }

  // ── logging in ─────────────────────────────────────────────────────────

  /// Begin a login: [phone] empty for a QR code, else the code is sent.
  Future<String?> beginLogin({String phone = ''}) async {
    await _stop();
    _put(_kEnabled, null); // logging in is switching it on
    error = null;
    _qrShown = 0;
    status = TelegramStatus.connecting;
    _bump();
    final l = await _newLink();
    if (l == null) return error;
    try {
      await l.connect();
      if (phone.trim().isEmpty) {
        await _qrStep();
      } else {
        codeVia = await l.sendCode(phone);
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
    final l = _link;
    if (l == null || _linked) return;
    try {
      await _after(await l.qrLogin());
    } catch (e) {
      _fail('$e');
    }
  }

  Future<String?> enterCode(String code) async {
    final l = _link;
    if (l == null || status != TelegramStatus.code) {
      return 'no login in progress';
    }
    try {
      await _after(await l.signIn(code));
      return null;
    } catch (e) {
      error = '$e';
      _bump();
      return error;
    }
  }

  Future<String?> enterPassword(String password) async {
    final l = _link;
    if (l == null) return 'no login in progress';
    try {
      await _after(await l.checkPassword(password));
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
        qrUrl = null;
        await _online(null);
        return;
    }
    _bump();
  }

  // ── the account ────────────────────────────────────────────────────────

  /// Telegram's errors that mean the session is gone (logged out elsewhere).
  static const _sessionGone = {
    'AUTH_KEY_UNREGISTERED',
    'SESSION_REVOKED',
    'USER_DEACTIVATED',
  };

  /// The account on line: [saved] the session kept (null right after a
  /// login, on the link that logged in). Everything here waits on the
  /// worker; nothing Chat shows waits on this.
  Future<void> _online(String? saved) async {
    var l = _link;
    if (saved != null) {
      await _stop();
      final gen = _gen;
      status = TelegramStatus.connecting;
      _bump();
      l = await _newLink();
      if (l == null) return;
      if (gen != _gen) {
        // Stopped meanwhile: this link is nobody's.
        if (identical(_link, l)) await _stop();
        await l.close();
        return;
      }
      final dc = int.tryParse(
              RegExp(r'"dc":(\d+)').firstMatch(saved)?.group(1) ?? '') ??
          2;
      await l.connect(session: saved, peers: _get(_kPeers), homeDc: dc);
    }
    if (l == null || !identical(_link, l)) return;
    _loadShown();
    l.setShown(_shown);
    try {
      _self(await l.start());
    } on TelegramLinkError catch (e) {
      if (e.rpc && _sessionGone.contains(e.message)) {
        _put(_kSession, null);
        _put(_kPeers, null);
        _self(null);
        await _stop();
        _fail('logged out of Telegram (${e.message})');
        return;
      }
      rethrow;
    }
    if (!identical(_link, l)) return;
    _linked = true;
    status = TelegramStatus.online;
    error = null;
    unawaited(_upSub?.cancel());
    _upSub = null;
    _bump();
    unawaited(XprsPublisher.instance.publishIdentities());
    // Conversations opened before Telegram answered: what is newer now.
    final wanted = _wantedOffline.toList();
    _wantedOffline.clear();
    for (final asked in wanted) {
      final slash = asked.indexOf('/');
      final key = slash < 0 ? asked : asked.substring(0, slash);
      final topic = slash < 0 ? null : int.tryParse(asked.substring(slash + 1));
      await _fetchHistory(l, key, topic: topic);
      if (!identical(_link, l)) return;
    }
    // The lists (contacts, recent chats, pictures, topics) once a day, not
    // at every start: the account's updates teach new chats meanwhile.
    final listsAt = int.tryParse(_get(_kListsAt) ?? '') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (saved != null && now - listsAt < const Duration(days: 1).inMilliseconds) {
      return;
    }
    final first = saved == null;
    try {
      await l.contacts();
      final dialogs = await l.dialogs(limit: 100);
      if (!identical(_link, l)) return;
      _put(_kListsAt, '$now');
      if (first) {
        // A new link: the latest word of the most recent conversations with
        // people, so they are on the rail at once rather than at their next
        // message. Groups come only when the person chooses them.
        var n = 0;
        for (final (p, last) in dialogs) {
          if (last == null || p.kind != PeerKind.user) continue;
          // Said earlier: filed at its own time, no ring, not unread.
          _onMessage(last, history: true);
          // Kept, as a sent one is: the history fetched after a restart
          // would draw it again with its reply, under another identifier.
          final id = _idOf['${last.chat}/${last.id}'];
          if (id != null) _put(_kSent(last.chat, last.id), id);
          if (++n >= 30) break;
          await Future<void>.delayed(Duration.zero); // one per turn, as history
          if (!identical(_link, l)) return;
        }
      }
    } catch (e) {
      LogService.instance.add('Telegram: lists failed: $e');
    }
    unawaited(_fetchPhotos(l));
    // The folders of each group shown in Chat, named and pictured.
    for (final p in _peers.values.toList()) {
      if (!identical(_link, l)) return;
      if (p.isForum && (_delivers(p.key) || _bridged(p.key) != null)) {
        await _topicsOf(p.key, refresh: true);
      }
    }
  }

  /// Persons, bots and groups; a broadcast channel is somebody's news feed.
  static bool _carried(TgPeer p) => p.kind == PeerKind.user || p.isGroup;

  void _loadShown() {
    if (_shownLoaded) return;
    final v = _get(_kShown);
    _shownLoaded = _db != null;
    _shown.clear();
    if (v == null) return;
    try {
      _shown.addAll((jsonDecode(v) as List).map((e) => '$e'));
    } catch (_) {}
  }

  /// Whether this chat's messages come to Chat: a person or a bot always, a
  /// group when the person chose it.
  bool _delivers(String key) {
    if (key.startsWith('u')) return true;
    _loadShown();
    return _shown.contains(key);
  }

  /// Show the group [call] in Chat, or take it out. Taking it out drops its
  /// room there too: Chat is told the names changed and asks again.
  String? setShown(String call, bool on) {
    final key = telegramPeerOf(call);
    if (key == null || key.startsWith('u')) return 'not a Telegram group';
    _loadShown();
    final changed = on ? _shown.add(key) : _shown.remove(key);
    if (!changed) return null;
    _put(_kShown, jsonEncode(_shown.toList()..sort()));
    _link?.setShown(_shown);
    CoreState.instance.changed(CoreState.names);
    _bump();
    // Shown now: its recent messages, so the room is there at once. Chat
    // dropped the room when it was switched off, so what was handed over
    // before is handed over again (the same packets, the same identifiers).
    if (on) {
      _historyAt.removeWhere((k, _) => k == key || k.startsWith('$key/'));
      _idOf.removeWhere((k, _) => k.startsWith('$key/'));
      _wantHistory(call.trim().toUpperCase());
    }
    return null;
  }

  @override
  String get network => 'telegram';

  @override
  String? folderOf(String call) => telegramGroupOf(call);

  @override
  bool? history(String call) => _wantHistory(call);

  @override
  bool? react(String to, String parent, bool undo) => _react(to, parent, undo);

  @override
  bool send(XprsPacket p, String id, {required String text, String replyTo = ''}) =>
      p.type == 'message' && _send(p['d'] ?? '', text, replyTo, id);

  @override
  Map<String, dynamic>? station(String call, Map<String, dynamic>? Function() heard) =>
      stationOf(call);

  /// [XprsMonitor] asks: what this account knows of [call], and whether
  /// its messages come here at all.
  Map<String, dynamic>? stationOf(String call) {
    final key = telegramPeerOf(call);
    if (key == null) return null;
    final p = _byCall[call];
    // Not known yet whether a group was chosen (no store open): say
    // nothing, so nobody drops a room on a guess.
    if (!key.startsWith('u')) {
      _loadShown();
      if (!_shownLoaded) return null;
    }
    // A group split into topics: its folders, each its own conversation
    // (the General topic is the group itself), so a page can list them
    // before any of them has spoken here.
    final topics = telegramTopicOf(call) == null ? _topics[key] : null;
    return {
      'call': call,
      'kind': 'foreign:telegram',
      if (p != null) 'name': _nameOf(p),
      'carried': _delivers(key),
      // A person or a bot whose account an XPRS callsign states (6.3.3):
      // their chat here is that callsign's one conversation.
      if (key.startsWith('u')) 'person': ?statedCallOf(call),
      if (topics != null && topics.isNotEmpty)
        'folders': [
          for (final e in topics.entries)
            if (e.key != 1)
              {'call': telegramCallOf(key, topic: e.key), 'name': e.value},
        ],
    };
  }

  /// Chat opened [call]. Synchronous and cache-only:
  /// what the archive keeps goes to Chat at once, with no account and no
  /// network; Telegram is asked for what is newer afterwards, only when it
  /// is switched on and connected. Opening a group is choosing it.
  bool _wantHistory(String call) {
    final key = telegramPeerOf(call);
    if (key == null) return false;
    if (!_cacheLoaded) {
      // The device's chats are still being read (the first second after a
      // start): this conversation as soon as they are.
      unawaited(_loadCache().then((_) => _wantHistory(call)));
      return true;
    }
    final p = _peers[key];
    if (p == null || !_carried(p)) return false;
    if (!_delivers(key)) {
      setShown(call, true); // hands it over, below, through this same hook
      return true;
    }
    // A topic's folder: that topic's own words, which the group's latest
    // may not reach; the group itself is its General topic (1).
    final topic = p.isForum ? (telegramTopicOf(call) ?? 1) : null;
    final opened = Stopwatch()..start();
    _perfOpens++;
    unawaited(_openArchive().then((a) async {
      // Closed meanwhile (stopped, another profile): nothing to hand over.
      if (a == null || !identical(_archive, a)) return;
      await _sayAgain(p, topic, opened);
      if (identical(_archive, a)) await _fetchNewer(key, topic);
    }));
    return true;
  }

  static String _asked(String key, int? topic) =>
      topic == null ? key : '$key/$topic';

  /// The conversation as the archive keeps it, once per run (Chat keeps
  /// one row per identifier, so a copy it holds costs a lookup): each
  /// message's packet as it was said, so it carries the same identifier.
  Future<void> _sayAgain(TgPeer p, int? topic, Stopwatch opened) async {
    final archive = _archive;
    final call = telegramCallOf(p.key, topic: p.isForum ? topic : null);
    if (archive == null || call == null) return;
    final rows = [
      for (final r
          in (await archive.saidOf(p.key, topic, max: historyLimit)).reversed)
        if (!_idOf.containsKey('${p.key}/${r.$1}')) r
    ];
    var n = 0;
    for (final (msg, wire, out) in rows) {
      final pk = XprsPacket.parse(wire);
      if (pk == null) continue;
      final id = xprsIdentifier(pk);
      _remember(id, p.key, msg, topic);
      WappDelivery.instance.asHistory(id);
      if (out || p.isSelf) WappDelivery.instance.asOwn(id);
      PacketGateway.instance.receiveInternet(
          call, Uint8List.fromList(utf8.encode(wire)),
          bearer: 'telegram');
      if (n++ == 0) _noteOpen(opened);
      _perfReplayed++;
      // One message per turn (performance.md 8.42).
      await Future<void>.delayed(Duration.zero);
    }
    if (n == 0) _noteOpen(opened);
    if (n > 0) {
      LogService.instance.add('Telegram: $n messages of $call from the archive');
    }
  }

  void _noteOpen(Stopwatch opened) {
    final us = opened.elapsedMicroseconds;
    if (us > _perfOpenMaxUs) _perfOpenMaxUs = us;
  }

  /// Telegram's newer messages of a conversation just opened: only when it
  /// is switched on and connected, at most once per [historyAgain]; opened
  /// while not connected, asked for when it is.
  Future<void> _fetchNewer(String key, int? topic) async {
    if (!enabled) return;
    final l = _link;
    final asked = _asked(key, topic);
    if (l == null || !_linked) {
      _wantedOffline.add(asked);
      _tryAgain(); // somebody wants Telegram now: one more go if offline
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_historyAt[asked] ?? 0) < historyAgain.inMilliseconds) return;
    _historyAt[asked] = now;
    await _fetchHistory(l, key, topic: topic);
  }

  Future<void> _fetchHistory(TelegramLink l, String key, {int? topic}) async {
    final asked = _asked(key, topic);
    _historyAt[asked] = DateTime.now().millisecondsSinceEpoch;
    try {
      final msgs = await l.history(key, limit: historyLimit, topic: topic);
      if (!identical(_link, l)) return;
      final p = _peers[key];
      // Names of the topics come when they come: no message waits for them.
      if (p != null && p.isForum) unawaited(_topicsOf(key));
      // What the archive said of them, in one read rather than one per
      // message on the isolate that draws.
      final saidNow = {
        for (final (id, wire, _)
            in await _archive?.saidOf(key, topic, max: historyLimit * 2) ??
                const <(int, String, bool)>[])
          id: wire
      };
      var n = 0;
      // Where they went, for the one line below: a history that "reached
      // Chat" and showed nothing is otherwise unexplainable.
      final dup0 = PacketGateway.translatedTwice;
      final got0 = MeshCourier.instance.deliveredCount;
      final calls = <String, int>{};
      for (final m in msgs) {
        // Ours from here already, under the identifier Chat drew it with.
        // Not by `out`: Saved Messages does not mark our own as outgoing.
        if (_get(_kSent(key, m.id)) != null) continue;
        // Delivered already, maybe before the message it answers was known
        // (a new link's latest word): again would be a second identifier.
        // Unless what was said stood in for a file or media known better
        // now: then the better copy replaces it.
        if (_idOf.containsKey('$key/${m.id}') && !_mayImprove(m, saidNow[m.id])) {
          continue;
        }
        if (_onMessage(m, history: true, saidWire: saidNow[m.id])) {
          n++;
          final c = telegramCallOf(m.chat,
                  topic: (p?.isForum ?? false) ? m.topic : null) ??
              '';
          calls[c] = (calls[c] ?? 0) + 1;
        }
        // One message per turn: each goes through the courier and Chat's
        // engine on the isolate that draws, and fifty in one turn froze a
        // phone for seconds (TANK2, 2026-12-15; performance.md 8.42).
        await Future<void>.delayed(Duration.zero);
        if (!identical(_link, l)) return;
      }
      LogService.instance.add('Telegram: history of $asked, $n messages '
          '(${MeshCourier.instance.deliveredCount - got0} reached the wapps, '
          '${PacketGateway.translatedTwice - dup0} dropped as translated '
          'twice; ${calls.length} conversations: '
          '${calls.entries.take(6).map((e) => '${e.key}=${e.value}').join(' ')})');
    } catch (e) {
      _historyAt.remove(asked);
      LogService.instance.add('Telegram: history of $key failed: $e');
    }
  }

  /// The topic titles of a group split into topics: as kept, else (or with
  /// [refresh]) asked of Telegram when connected, and kept.
  Future<Map<int, String>> _topicsOf(String key, {bool refresh = false}) async {
    final had = _topics[key];
    if (had != null && !refresh) return had;
    final l = _link;
    if (l == null || !_linked) return had ?? const {};
    var t = <int, String>{};
    var full = const <TgTopic>[];
    try {
      full = await l.forumTopics(key);
      t = {for (final x in full) x.id: x.title};
    } catch (e) {
      LogService.instance.add('Telegram: topics of $key failed: $e');
      return had ?? const {};
    }
    if (!identical(_link, l)) return had ?? t;
    _put(_kTopics(key), jsonEncode({for (final e in t.entries) '${e.key}': e.value}));
    _nameTopics(key, t);
    unawaited(_topicPictures(l, key, full));
    _topics[key] = t;
    _topicIcons[key] = {
      for (final x in full) x.id: '${x.color},${x.emojiId ?? 0}',
    };
    _offerTopics(key);
    return t;
  }

  void _onGroupChange(String group) {
    for (final key in _topics.keys.toList()) {
      final call = telegramCallOf(key);
      if (call != null &&
          XprsGroups.instance.statingGroup(XprsIdType.telegram, call) == group) {
        _offerTopics(key);
      }
    }
    // A group of this account that has just been bridged, and whose topics
    // were never read because nobody chose it for Chat: read now, once, so
    // its folders come with nobody doing anything (2026-12-23).
    for (final p in _peers.values.toList()) {
      if (p.isForum && !_topics.containsKey(p.key) && _bridged(p.key) == group) {
        unawaited(_topicsOf(p.key, refresh: true));
      }
    }
  }

  /// The X5 that states Telegram group [key] as its own, or null.
  String? _bridged(String key) {
    final call = telegramCallOf(key);
    return call == null
        ? null
        : XprsGroups.instance.statingGroup(XprsIdType.telegram, call);
  }

  /// The topics of group [key] that have no folder yet, or whose folder is
  /// named otherwise than the topic or lacks its icon, said to the bot
  /// that is the gateway of the X5 stating the group (its admin, an X2):
  /// `cmd:ztopic arg:<topic address> zicon:<colour>,<emoji> m:<title>`, one
  /// each, through the
  /// command courier. The gateway checks with Telegram that our linked
  /// account is in the group and makes the folder (10.2); the folder's
  /// news comes back as [XprsGroups.changes]. An X5 whose admin is a
  /// person is left alone: its admin lists folders on their own device.
  void _offerTopics(String key) {
    final topics = _topics[key];
    final group = telegramCallOf(key);
    if (topics == null || topics.isEmpty || group == null) return;
    final groups = XprsGroups.instance;
    final x5 = groups.statingGroup(XprsIdType.telegram, group);
    if (x5 == null) return;
    final gateway = groups.rosterOf(x5).admin;
    if (!gateway.startsWith('X2')) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var sent = 0;
    for (final e in topics.entries) {
      if (sent >= offerBatch) break;
      if (e.key == 1) continue; // General is the group itself
      final call = telegramCallOf(key, topic: e.key);
      if (call == null) continue;
      final title = e.value.replaceAll(RegExp(r'\s+'), ' ').trim();
      final icon = _topicIcons[key]?[e.key];
      // A folder already there is offered again only when its name is not
      // the topic's: the gateway renames it (a folder made before its title
      // was known is called "Topic <n>").
      final folder = groups.statingGroup(XprsIdType.telegram, call);
      if (folder != null) {
        final nick = groups.nickOf(folder);
        final named =
            nick.isEmpty || title.isEmpty || nick == xprsGroupName(title);
        // Its icon was said, or somebody else in the group said it before
        // this app ever did.
        var iconed = icon == null || _get(_kIconSaid(call)) == icon;
        if (!iconed &&
            _get(_kIconSaid(call)) == null &&
            XprsProfiles.instance.pictureFor(folder) != null) {
          _put(_kIconSaid(call), icon);
          iconed = true;
        }
        if (named && iconed) continue;
      }
      final at = _offered[call];
      if (at != null && now - at < offerAgainMs) continue;
      final p = XprsPacket.of({
        't': 'command',
        'f': _selfFor(group),
        'd': gateway,
        'ts': xprsNowTs(now),
        'cmd': 'ztopic',
        'arg': call,
        'zicon': icon,
        'm': title,
      });
      if (!p.fits || !XprsCommandCourier.instance.send(p.encode())) continue;
      _offered[call] = now;
      if (icon != null) _put(_kIconSaid(call), icon);
      sent++;
      _perfOffered++;
    }
    if (sent > 0) {
      LogService.instance.add('Telegram: $sent topics of $group offered to $gateway for folders');
    }
  }

  /// Each topic's own icon, as Telegram draws it: the custom emoji it wears
  /// (a still picture of it), or a disc in its colour with its first letter.
  /// Each picture fetched or drawn once and kept in the media store.
  Future<void> _topicPictures(
      TelegramLink l, String key, List<TgTopic> topics) async {
    final archive = CoreHost.mediaArchive();
    if (archive == null || topics.isEmpty) return;
    final pics = <String, MediaRef>{};
    for (final x in topics) {
      final call = telegramCallOf(key, topic: x.id);
      if (call == null || x.id == 1) continue;
      String? token;
      final emoji = x.emojiId;
      if (emoji != null && emoji != 0) {
        token = _get(_kEmoji(emoji));
        if (token == null) {
          try {
            final got = await l.emojiPicture(emoji);
            if (got != null) {
              token = await archive.putBytesAsync(got.$1, got.$2,
                  name: 'telegram-topic-$emoji.${got.$2}');
              _put(_kEmoji(emoji), token);
            }
          } catch (e) {
            LogService.instance.add('Telegram: icon of a topic failed: $e');
          }
        }
      }
      if (token == null) {
        final first = x.title.trim().isEmpty
            ? ''
            : String.fromCharCode(x.title.trim().runes.first).toUpperCase();
        final k = _kTopicIcon(x.color, first);
        token = _get(k);
        if (token == null) {
          final png = await offThread(telegramTopicIcon, (x.color, first),
              debugLabel: 'telegram-topic-icon');
          token = await archive.putBytesAsync(png, 'png', name: 'telegram-topic.png');
          _put(k, token);
        }
      }
      if (!identical(_link, l)) return;
      final ref = MediaRef.parse(token);
      if (ref != null) pics[call] = ref;
    }
    XprsProfiles.instance.localPictures(pics);
  }

  /// Each topic of a group is a folder in Chat: named "Group › Topic" (its
  /// picture is its own icon, [_topicPictures]).
  void _nameTopics(String key, Map<int, String> titles) {
    final p = _peers[key];
    if (p == null || titles.isEmpty) return;
    final group = _nameOf(p);
    final names = <String, String>{};
    for (final e in titles.entries) {
      final call = telegramCallOf(key, topic: e.key);
      if (call == null || e.key == 1) continue;
      names[call] = '$group › ${e.value}';
    }
    XprsProfiles.instance.localNames(names);
  }

  /// Every chat by address, named for Chat and the finder.
  void _learn() {
    final names = <String, String>{};
    for (final p in _peers.values) {
      if (!_carried(p)) continue;
      final call = telegramCallOf(p.key);
      if (call == null) continue;
      _byCall[call] = p;
      names[call] = _nameOf(p);
    }
    if (names.isNotEmpty) XprsProfiles.instance.localNames(names);
    _bump();
  }

  /// Pictures not kept yet, one at a time, each fetched once per picture
  /// and kept in the media store.
  Future<void> _fetchPhotos(TelegramLink l) async {
    final archive = CoreHost.mediaArchive();
    if (archive == null || !_ensure()) return;
    final kept = {
      for (final r in _db!.select('SELECT k FROM kv WHERE k LIKE ? LIMIT 20000', ['photo.%']))
        '${r['k']}'
    };
    final pics = <String, MediaRef>{};
    for (final e in _byCall.entries.toList()) {
      if (!identical(_link, l)) return;
      final id = e.value.photoId;
      if (id == null || kept.contains(_kPhoto(id))) continue;
      try {
        final bytes = await l.photo(e.value.key);
        if (bytes == null || bytes.isEmpty) continue;
        final token = await archive.putBytesAsync(Uint8List.fromList(bytes), 'jpg',
            name: 'telegram-${e.key}.jpg');
        _put(_kPhoto(id), token);
        final ref = MediaRef.parse(token);
        if (ref != null) pics[e.key] = ref;
      } catch (err) {
        LogService.instance.add('Telegram: picture of ${e.key} failed: $err');
        continue;
      }
      if (pics.length % 20 == 0) XprsProfiles.instance.localPictures(pics);
    }
    if (pics.isNotEmpty) XprsProfiles.instance.localPictures(pics);
  }

  // ── messages in ────────────────────────────────────────────────────────

  /// One Telegram message to the receive door; [history]: fetched because
  /// the conversation was opened, so nothing rings. True when handed over.
  ///
  /// [saidWire]: the packet the archive keeps for it, read by the caller
  /// with its neighbours ('' for none); null to read it here.
  bool _onMessage(TgMessage m, {bool history = false, String? saidWire}) {
    final chat = _peers[m.chat];
    if (chat == null || !_carried(chat)) return false;
    if (!history && !_delivers(chat.key)) return false;
    final group = telegramCallOf(m.chat);
    if (group == null) return false;
    final self = _selfFor(group);
    if (self.isEmpty) return false;
    _byCall[group] ??= chat;
    // A topic's address needs no title: the message goes to its folder now,
    // and the folder is named when Telegram has said the titles.
    if (chat.isForum && _topics[chat.key] == null) {
      unawaited(_topicsOf(chat.key));
    }
    final f = m.file;
    final archive = _archive;
    if (archive == null && _archiveOpening != null && !_archiveTried) {
      // The archive is still opening (a local file, the first moments after
      // a start): this message once it is open, so it is kept and the room
      // opens with it later with no network (the catch-up after connecting
      // can come before the archive is open). In order: each waits on the
      // same opening.
      unawaited(_archiveOpening!.then((_) => _onMessage(m, history: history)));
      return true;
    }
    // A photo or a file: never waited for. The message goes now with words
    // standing for it ("[photo]"); once the file is kept, the copy that
    // carries it takes that one's place (asReplacing, below).
    String? fileToken;
    if (f != null && archive != null) {
      fileToken = archive.tokenOfTelegram(_tgFileId(f));
      final l = _link;
      if (fileToken == null &&
          l != null &&
          _linked &&
          f.size <= autoFileBytes &&
          !_failedLately(_tgFileId(f))) {
        _fileQueue = _fileQueue
            .then((_) => _keepFile(l, archive, f, m, chat))
            .then((kept) {
          if (kept && identical(_link, l)) _onMessage(m, history: true);
        }).catchError((Object e) {
          // One message failing never stops the ones queued after it.
          LogService.instance.add('Telegram: a message with a file failed: $e');
        });
      }
    }
    // In a group split into topics, the topic's own conversation (the
    // General one is the group itself).
    final tgCall =
        telegramCallOf(m.chat, topic: chat.isForum ? m.topic : null) ?? group;
    // A person whose account an XPRS callsign states is that callsign's
    // conversation, here as on XPRS.
    final call = chat.kind == PeerKind.user ? statedCallOf(tgCall) ?? tgCall : tgCall;
    // A group an XPRS group states as its own (6.3.3) is that group's
    // conversation, here as on XPRS: its words go in exactly as its gateway
    // carries them (9.11.5), so the two copies are one packet, one message.
    // A topic is the folder that states it (10.2); until there is one, it
    // stays a Telegram room of its own. The General topic is the group.
    final x5 = chat.kind == PeerKind.user
        ? null
        : tgCall != group
            ? XprsGroups.instance.statingGroup(XprsIdType.telegram, tgCall)
            : XprsGroups.instance.statingGroup(XprsIdType.telegram, group);
    String? authorCall;
    if (x5 != null) {
      final author = m.out
          ? (_selfId == null ? null : _peers['u$_selfId'])
          : _peers[m.from];
      authorCall = author == null ? null : telegramCallOf(author.key);
      if (authorCall == null) return false;
      // A bot that is on XPRS too (its account stated by a callsign): what it
      // says there came from XPRS, and is there already.
      if (author!.isBot && (statedCallOf(authorCall) != null || _botOfGroup(authorCall, x5))) {
        // Which XPRS message it was, for a reply to it here: the gateway
        // wrote it as "<callsign>: <words>".
        final id = _gatewayOriginal(x5, m.text, m.date.millisecondsSinceEpoch);
        if (id != null) _gatewayIds['${m.chat}/${m.id}'] = id;
        return true;
      }
    }
    if (m.out && !history) {
      final now = DateTime.now().millisecondsSinceEpoch;
      _echo.removeWhere((e) => now - e.$3 > 120000);
      final i = _echo.indexWhere((e) => e.$1 == m.chat && e.$2 == m.text);
      if (i >= 0) {
        _echo.removeAt(i);
        return false;
      }
    }
    // Said before: said again as it was, the same packet and identifier.
    // Built afresh it could differ (its file fetched since, the station's
    // name known now) and stand beside the first in Chat as another message.
    final said = saidWire != null
        ? (saidWire.isEmpty ? null : saidWire)
        : archive?.wireOf(m.chat, m.id);
    String? stale; // the identifier of a copy said before that this one replaces
    if (said != null) {
      final q = XprsPacket.parse(said);
      if (q != null &&
          (saidStale(q, m, fileToken) || (x5 != null) != (q['d'] == x5))) {
        // Media known better now, or said before as the other conversation
        // (the group mapped or no longer mapped since).
        stale = xprsIdentifier(q);
      } else if (q != null) {
        final id = xprsIdentifier(q);
        _remember(id, m.chat, m.id, m.topic);
        if (history) WappDelivery.instance.asHistory(id);
        if (m.out || chat.isSelf) WappDelivery.instance.asOwn(id);
        PacketGateway.instance.receiveInternet(
            call, Uint8List.fromList(utf8.encode(said)),
            bearer: 'telegram');
        return true;
      }
    }
    // A reply in a group an X5 states names what it answers as every
    // carrier of it does: the copy held of a message from Telegram, or the
    // XPRS message the gateway put there.
    final r = m.replyTo == null
        ? null
        : x5 != null
            ? xprsCarriedIdOf(
                    x5, telegramMessageId(telegramCallOf(m.chat) ?? '', m.replyTo!)) ??
                _gatewayIds['${m.chat}/${m.replyTo}']
            : _idOf['${m.chat}/${m.replyTo}'];
    final p = packetFor(m, chat,
        author: _peers[m.from],
        self: self,
        via: XprsArchive.instance.archiverName,
        replyId: r,
        file: fileToken,
        cap: autoFileBytes,
        as: call,
        x5: x5,
        authorCall: authorCall);
    if (p == null) return false;
    final id = xprsIdentifier(p);
    _remember(id, m.chat, m.id, m.topic);
    if (stale != null) {
      // Said before with words standing for its file or media: this copy
      // takes that one's place in the conversation.
      WappDelivery.instance.asReplacing(id, stale);
    } else if (fileToken == null && f != null && f.size > autoFileBytes) {
      // Over the limit: once said with its name and size in words, now with
      // them as fields (`size:`, `name:`) and the file asked for by this
      // message. The new copy takes the old one's place.
      final before = packetFor(m, chat,
          author: _peers[m.from],
          self: self,
          via: XprsArchive.instance.archiverName,
          replyId: r,
          x5: x5,
          authorCall: authorCall,
          cap: autoFileBytes,
          fileInWords: true);
      if (before != null) {
        WappDelivery.instance.asReplacing(id, xprsIdentifier(before));
      }
    } else if (fileToken != null) {
      // Before files were kept, this message was handed over with words
      // standing for its file ("[photo]"): the copy that now carries it
      // takes that one's place in the conversation, not a place beside it.
      final before = packetFor(m, chat,
          author: _peers[m.from],
          self: self,
          via: XprsArchive.instance.archiverName,
          replyId: r,
          x5: x5,
          authorCall: authorCall,
          cap: 1 << 62,
          fileInWords: true);
      if (before != null) {
        WappDelivery.instance.asReplacing(id, xprsIdentifier(before));
      }
    }
    final wire = p.encode();
    _archiveMessage(m, chat, fileToken, wire, id);
    if (history) WappDelivery.instance.asHistory(id);
    // What the person wrote from another Telegram app: their own words, on
    // their side of the conversation, never unread. Saved Messages is all
    // theirs, though Telegram does not mark it outgoing.
    if (m.out || chat.isSelf) WappDelivery.instance.asOwn(id);
    delivered++;
    PacketGateway.instance.receiveInternet(
        call, Uint8List.fromList(utf8.encode(wire)),
        bearer: 'telegram');
    return true;
  }

  /// A Telegram message as the packet the receive door takes: from the
  /// chat's address to [self] (in a group split into topics, the topic's
  /// own address), unsigned, `zmid:` the message's own name there, `via:`
  /// the station that translated it (XPRS.md 9.11.5). In a group the
  /// author's name leads the words; what the person wrote themselves goes
  /// unprefixed, marked as theirs at the door (WappDelivery.asOwn). Null for
  /// nothing to show.
  ///
  /// [file]: the media store's token (`file:<sha>.<ext>`) of the photo or
  /// file the message carries, when it was fetched; it travels as `file:`,
  /// `size:` and `name:` (XPRS.md 7.7). A file over [cap] not fetched yet
  /// travels as `size:` and `name:` alone: the message carries it and does
  /// not name it, and it is asked for by the message (`t:file r:` describes
  /// it once fetched, 7.7.7). [fileInWords]: the form said before either,
  /// the words standing for the file, for the identifier it had.
  static XprsPacket? packetFor(TgMessage m, TgPeer chat,
      {TgPeer? author,
      required String self,
      String via = '',
      String? replyId,
      String? file,
      int cap = fileCap,
      bool fileInWords = false,
      String? as,
      String? x5,
      String? authorCall}) {
    // [x5]: the group an XPRS group states, so the message goes in as its
    // gateway carries it (9.11.5): from its author [authorCall], to the
    // X5, Telegram's own id of it in zmid:, the reply link as every carrier
    // names it ([replyId]).
    final folded = x5 != null && authorCall != null;
    final call = folded
        ? authorCall
        : as ?? telegramCallOf(m.chat, topic: chat.isForum ? m.topic : null);
    if (call == null || self.isEmpty) return null;
    final ref = file == null ? null : MediaRef.parse(file);
    final f = m.file;
    final undescribed =
        !fileInWords && ref == null && f != null && f.size > cap;
    final media = ref != null || undescribed
        ? ''
        : f != null && f.size > cap
            ? '[${f.name.isNotEmpty ? f.name : 'file'}, ${_mb(f.size)}]'
            : mediaWords(m);
    var text = [m.text, media].where((s) => s.isNotEmpty).join(' ');
    if (text.isEmpty && ref == null && !undescribed) return null;
    if (!m.out && chat.kind != PeerKind.user && !folded) {
      final who = author?.title ?? 'Someone';
      text = text.isEmpty ? '$who:' : '$who: $text';
    }
    return _packet({
      't': 'message',
      'f': call,
      'd': folded ? x5 : self,
      'ts': _ts(m.date),
      'r': replyId,
      'zmid': folded
          ? telegramMessageId(telegramCallOf(m.chat) ?? '', m.id)
          : 'tg${m.chat}.${m.id}',
      if (ref != null) 'file': '${ref.sha256}.${ref.ext}',
      if ((ref != null || undescribed) && f != null && f.size > 0)
        'size': '${f.size}',
      if ((ref != null || undescribed) && f != null)
        'name': xprsFileName(f.name),
      'm': text.isEmpty ? null : withPage(XprsLxmfBridge.wordsOf(text), m),
      'via': via,
    });
  }

  /// [words] with the preview Telegram made for the link in [m] after them,
  /// as the one card line every link card is (`xprsCardLine`); [words]
  /// alone when there is no preview or no room for it. The preview's
  /// picture does not travel.
  static String withPage(String words, TgMessage m) =>
      m.pageTitle.isEmpty && m.pageSummary.isEmpty
          ? words
          : xprsWithCard(words, xprsCardLine(m.pageTitle, m.pageSummary));

  /// The words standing for a message's media when no file travels with
  /// it: a photo or a file not fetched, a place, a contact, a poll or a die
  /// said as Telegram gives it, nothing for a link's preview (the link is
  /// in the words already).
  static String mediaWords(TgMessage m) => switch (m.media) {
        null || 'webpage' => '',
        'photo' => '[photo]',
        'document' => '[file]',
        _ when m.mediaText.isNotEmpty => m.mediaText,
        _ => '[attachment]',
      };

  /// Whether the copy of [m] said before ([wire]) may be said better now:
  /// its file not carried and worth trying, or its media in words now.
  bool _mayImprove(TgMessage m, String? wire) {
    final q = wire == null ? null : XprsPacket.parse(wire);
    if (q == null) return false;
    final f = m.file;
    if (f != null &&
        !q.has('file') &&
        f.size <= autoFileBytes &&
        !_failedLately(_tgFileId(f))) {
      return true;
    }
    return saidStale(q, m, null);
  }

  /// Whether [said], a packet this bridge said for [m] before, stood in
  /// for something that is known better now: a file fetched since
  /// ([fileToken]), or media that was "[attachment]" and has words (a
  /// link's preview has none, a place has its coordinates).
  static bool saidStale(XprsPacket said, TgMessage m, String? fileToken) {
    if (fileToken != null && !said.has('file')) return true;
    final words = said['m'] ?? '';
    return m.media != null &&
        m.media != 'photo' &&
        m.media != 'document' &&
        words.endsWith('[attachment]') &&
        mediaWords(m) != '[attachment]';
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(bytes < 10 << 20 ? 1 : 0)} MB';

  /// The extension a file is kept under: its name's, else its type's.
  static String fileExt(TgFile f) {
    if (f.kind == 'photo') return 'jpg';
    final dot = f.name.lastIndexOf('.');
    if (dot > 0) {
      final e = f.name.substring(dot + 1).toLowerCase();
      if (RegExp(r'^[a-z0-9]{1,18}$').hasMatch(e)) return e;
    }
    const byType = {
      'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp',
      'image/gif': 'gif', 'video/mp4': 'mp4', 'video/quicktime': 'mov',
      'video/webm': 'webm', 'audio/ogg': 'ogg', 'audio/mpeg': 'mp3',
      'audio/mp4': 'm4a', 'application/pdf': 'pdf',
      'application/zip': 'zip', 'text/plain': 'txt',
      'application/x-tgsticker': 'tgs',
    };
    return byType[f.mime] ?? 'bin';
  }

  /// One file fetched from Telegram straight into the archive, a piece at
  /// a time: kept once by its hash, listed in the collection under its chat
  /// and topic, described with its caption and who sent it.
  Future<bool> _keepFile(TelegramLink l, TelegramArchive archive, TgFile f,
      TgMessage m, TgPeer chat,
      {void Function(int received, int total)? onBytes}) async {
    final ext = fileExt(f);
    final day = m.date.toUtc().toIso8601String().substring(0, 10);
    final group = _safePart(_nameOf(chat));
    final topic = chat.isForum && m.topic != null && m.topic != 1
        ? _safePart(_topics[chat.key]?[m.topic] ?? '${m.topic}')
        : '';
    final file = _safePart(f.name.isNotEmpty ? f.name : '${f.kind}-${f.id}.$ext');
    final author = _peers[m.from];
    final t = await archive.keep(
        tg: _tgFileId(f),
        ext: ext,
        name: f.name,
        mime: f.mime,
        path: [group, if (topic.isNotEmpty) topic, '$day-$file'].join('/'),
        caption: m.text,
        tags: [
          _nameOf(chat),
          if (topic.isNotEmpty) topic,
          if (author != null) _nameOf(author),
          'telegram:${m.chat}/${m.id}',
        ],
        source: (onPart) {
          var got = 0;
          return l.downloadTo(f, (b) {
            got += b.length;
            onBytes?.call(got, f.size);
            return onPart(b);
          });
        });
    if (t == null) {
      _fileFailed[_tgFileId(f)] = DateTime.now().millisecondsSinceEpoch;
      while (_fileFailed.length > 512) {
        _fileFailed.remove(_fileFailed.keys.first);
      }
    } else {
      _bump(); // what the archive holds changed (Bridges > Telegram > Storage)
    }
    return t != null;
  }

  /// [XprsFileServer]'s connector for this bridge: the file of message
  /// [msgId] (section 5), when it is one this bridge brought and its file was
  /// not fetched with it (over the automatic limit).
  XprsMessageFile? _fileOfMessage(String msgId) {
    final l = _link, archive = _archive;
    if (l == null || !_linked || archive == null) return null;
    final at = _tgOf[msgId];
    final where = at != null ? (at.$1, at.$2) : archive.messageOf(msgId);
    if (where == null) return null;
    return (onBytes) =>
        _fetchFileOf(l, archive, where.$1, where.$2, msgId, onBytes);
  }

  /// Fetches the file of Telegram message [id] of [chat] into the archive,
  /// in the same queue as the automatic ones, and describes it as the file
  /// of [msgId] (a `t:file r:`, 7.7.7). Its token, or null.
  Future<String?> _fetchFileOf(TelegramLink l, TelegramArchive archive,
      String chat, int id, String msgId,
      void Function(int received, int total) onBytes) async {
    final m = await l.message(chat, id);
    final f = m?.file, c = _peers[chat];
    if (m == null || f == null || c == null) return null;
    final done = Completer<bool>();
    _fileQueue = _fileQueue
        .then((_) => _keepFile(l, archive, f, m, c, onBytes: onBytes))
        .then(done.complete, onError: (Object e) {
      LogService.instance.add('Telegram: a file asked for failed: $e');
      done.complete(false);
    });
    if (!await done.future || !identical(_link, l)) return null;
    final token = archive.tokenOfTelegram(_tgFileId(f));
    // Described once: a message that named its file (or one described
    // before, fetched again after the cache was cleared) needs no t:file.
    final sha = token == null ? null : MediaRef.parse(token)?.sha256;
    if (token != null &&
        sha != null &&
        MediaRefIndex.instance.describe(sha)?.msg != msgId) {
      _describe(m, c, f, msgId, token);
    }
    return token;
  }

  /// Says what the file of message [msgId] is, now that it is here: the
  /// companion `t:file r:` of XPRS.md 7.7.7, from the chat to us, through
  /// the receive door like the message itself.
  void _describe(
      TgMessage m, TgPeer chat, TgFile f, String msgId, String token) {
    final ref = MediaRef.parse(token);
    final group = telegramCallOf(m.chat);
    final call = telegramCallOf(m.chat, topic: chat.isForum ? m.topic : null);
    if (ref == null || group == null || call == null) return;
    final self = _selfFor(group);
    if (self.isEmpty) return;
    final p = _packet({
      't': 'file',
      'f': call,
      'd': self,
      'ts': _ts(m.date),
      'r': msgId,
      'file': '${ref.sha256}.${ref.ext}',
      if (f.size > 0) 'size': '${f.size}',
      'name': xprsFileName(f.name),
      'via': XprsArchive.instance.archiverName,
    });
    if (p == null) return;
    WappDelivery.instance.asHistory(xprsIdentifier(p));
    PacketGateway.instance.receiveInternet(
        call, Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'telegram');
  }

  /// The callsign a chat of [group] is addressed to here.
  static String _selfFor(String group) {
    final mine = XprsSelf.instance.forPeer(group);
    return mine.isNotEmpty ? mine : XprsArchive.instance.selfCallsign;
  }

  /// A name fit for one part of a path in the collection.
  static String _safePart(String s) {
    final t = s.replaceAll(RegExp(r'[/\\\x00-\x1f]'), ' ').trim();
    return t.isEmpty ? '_' : (t.length > 80 ? t.substring(0, 80) : t);
  }

  /// The message as a row of the archive, naming its file by hash.
  void _archiveMessage(TgMessage m, TgPeer chat, String? fileToken,
      [String wire = '', String mid = '']) {
    final archive = _archive;
    if (archive == null) return;
    final ref = fileToken == null ? null : MediaRef.parse(fileToken);
    final author = _peers[m.from];
    archive.noteChat(chat.key, chat.isGroup ? 'group' : chat.kind.name, _nameOf(chat));
    if (author != null) archive.notePerson(author.key, _nameOf(author));
    archive.noteMessage(TelegramArchivedMessage(
        chat: m.chat,
        id: m.id,
        date: m.date,
        topic: m.topic,
        author: m.from,
        authorName: author == null ? '' : _nameOf(author),
        text: m.text,
        replyTo: m.replyTo,
        out: m.out,
        fileSha: ref?.sha256 ?? '',
        wire: wire,
        mid: mid));
  }


  void _remember(String id, String chat, int msg, [int? topic]) {
    _tgOf[id] = (chat, msg, topic);
    _idOf['$chat/$msg'] = id;
    // Ours, for the day a gateway's copy of the same message arrives.
    XprsGatewayDedup.instance
        .noteLocal(telegramMessageId(telegramCallOf(chat) ?? '', msg), id);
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

  /// Words to a Telegram address, which have the §5
  /// identifier [id]. False when they cannot go (not linked, unknown chat).
  bool _send(String to, String text, String replyTo, String id) {
    final l = _link;
    final key = telegramPeerOf(to);
    if (key == null || text.isEmpty) return false;
    if (l == null || !_linked) {
      LogService.instance.add(enabled
          ? 'Telegram: not connected, nothing sent to $to'
          : 'Telegram is off, nothing sent to $to');
      return false;
    }
    if (_peers[key] == null) return false;
    final reply = _tgOf[replyTo];
    final inChat = reply != null && reply.$1 == key;
    // Written in a topic's folder: into that topic.
    final topic = inChat ? reply.$3 : telegramTopicOf(to);
    // Writing to a group is choosing it.
    if (!key.startsWith('u')) setShown(to, true);
    _echo.add((key, XprsLxmfBridge.textOf(text), DateTime.now().millisecondsSinceEpoch));
    unawaited(() async {
      try {
        final msg = await l.send(key, XprsLxmfBridge.textOf(text),
            replyTo: inChat ? reply.$2 : null,
            topic: topic);
        if (msg != null) {
          _remember(id, key, msg, topic);
          // Kept, so the history fetched later does not show it twice.
          _put(_kSent(key, msg), id);
        }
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

  /// This person liked (or took back: [undo]) message
  /// [parent] of [to], a chat of theirs here or the XPRS group of one. The
  /// account reacts to the same message on Telegram, so the like there is
  /// theirs and not a gateway's. False when it cannot.
  bool _react(String to, String parent, bool undo) {
    final l = _link;
    if (l == null || !_linked) return false;
    final at = _onTelegram(to, parent);
    if (at == null || _peers[at.$1] == null) return false;
    unawaited(l.react(at.$1, at.$2, undo ? '' : likeEmoji).catchError((Object e) {
      LogService.instance.add('Telegram: a like in $to was not taken: $e');
    }));
    return true;
  }

  /// Tests: [_react], as [XprsSend] calls it.
  bool debugReact(String to, String parent, bool undo) =>
      _react(to, parent, undo);

  /// What a like is on Telegram.
  static const String likeEmoji = '\u2764';

  /// The Telegram chat and message that message [id] of [to] is.
  (String, int)? _onTelegram(String to, String id) {
    final sent = _tgOf[id];
    if (sent != null) return (sent.$1, sent.$2);
    // Written there by the gateway, from XPRS.
    for (final e in _gatewayIds.entries) {
      if (e.value != id) continue;
      final cut = e.key.indexOf('/');
      final n = int.tryParse(e.key.substring(cut + 1));
      return n == null ? null : (e.key.substring(0, cut), n);
    }
    if (telegramPeerOf(to) != null) return _archive?.messageOf(id);
    // Carried from there into a group that states its Telegram one.
    final stated = XprsPeople.instance
        .valuesOf(to, XprsIdType.telegram)
        .map(telegramPeerOf)
        .nonNulls
        .firstOrNull;
    if (stated == null) return null;
    final row = XprsArchive.instance.query(id: id, limit: 1).firstOrNull;
    final mid = XprsPacket.parse('${row?['wire'] ?? ''}')?['zmid'] ?? '';
    final n = int.tryParse(mid.substring(mid.indexOf('-') + 1));
    return n == null || !stated.endsWith(mid.split('-').first)
        ? null
        : (stated, n);
  }

  /// Telegram messages a gateway bot wrote from XPRS (`chat/message`) to the
  /// XPRS message each one was, for replies to them. Bounded.
  final Map<String, String> _gatewayIds = {};

  /// The XPRS message of group [x5] that a gateway wrote on Telegram as
  /// [text] (`<callsign>: <words>`) at [date] (ms): the author's messages
  /// to the group around then, one indexed range.
  String? _gatewayOriginal(String x5, String text, int date) {
    final c = text.indexOf(': ');
    if (c < 3) return null;
    final from = text.substring(0, c).trim().toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{3,12}$').hasMatch(from)) return null;
    final words = XprsLxmfBridge.wordsOf(text.substring(c + 2));
    if (_gatewayIds.length > 2000) _gatewayIds.remove(_gatewayIds.keys.first);
    bool same(XprsPacket q) =>
        (q['f'] ?? '').toUpperCase() == from &&
        (q['d'] ?? '').toUpperCase() == x5 &&
        XprsLxmfBridge.wordsOf(q['m'] ?? '') == words;
    for (final q in XprsArchive.instance.unwritten) {
      if (q.type == 'message' && same(q)) return xprsIdentifier(q);
    }
    for (final r in XprsArchive.instance.query(
        from: from,
        to: [x5],
        types: const ['message'],
        sinceMs: date - 600000,
        untilMs: date + 60000,
        limit: 50)) {
      final q = XprsPacket.parse('${r['wire']}');
      if (q != null && same(q)) {
        return r['id'] as String?;
      }
    }
    return null;
  }

  /// Tests: a saved session, as a login leaves it.
  void debugSession(String session, {String? peers}) {
    _put(_kSession, session);
    if (peers != null) _put(_kPeers, peers);
  }

  /// Tests: what [start] does past wiring the global hooks.
  Future<void> debugResume() => _resume();

  /// Tests: the topics of group [key] as Telegram listed them.
  void debugTopics(String key, Map<int, String> topics) {
    _topics[key] = topics;
    _offerTopics(key);
  }

  /// Tests: hear group changes as [start] does; the returned call stops it.
  void Function() debugListenGroups() {
    final sub = XprsGroups.instance.changes.listen(_onGroupChange);
    return () => unawaited(sub.cancel());
  }

  /// Tests: Chat opened [call] ([history]).
  bool debugOpen(String call) => _wantHistory(call);

  /// Tests: everything closed, the archive's rows written, as at exit.
  Future<void> debugClose() async {
    await _stop();
    await _closeArchive();
  }

  /// Tests: chats as if the account had listed them, by peer key (`u<id>`,
  /// `c<id>`, `ch<id>`).
  void debugChats(List<({String key, String title, bool forum})> chats) {
    for (final c in chats) {
      final kind = c.key.startsWith('ch')
          ? PeerKind.channel
          : c.key.startsWith('c')
              ? PeerKind.chat
              : PeerKind.user;
      final id = int.parse(c.key.replaceFirst(RegExp('^[a-z]+'), ''));
      final p = TgPeer(kind, id, 1, c.title,
          isGroup: kind != PeerKind.user, isForum: c.forum);
      final call = telegramCallOf(p.key);
      if (call != null) _byCall[call] = p;
      _peers[p.key] = p;
    }
    _cacheLoaded = true;
    _bump();
  }

  // ── the finder ─────────────────────────────────────────────────────────

  /// Chats whose name (also written `TG:<name>`) or address holds [query].
  @override
  List<Map<String, Object>> find(String query, int limit) {
    var q = query.trim().toLowerCase();
    if (q.isEmpty || _byCall.isEmpty) return const [];
    // `TG:` alone lists every chat; `TG:mart` is any part of a name.
    final tagged = q.startsWith('tg:');
    if (tagged) q = q.substring(3).trim();
    final out = <Map<String, Object>>[];
    for (final e in _byCall.entries) {
      final p = e.value;
      final name = _nameOf(p);
      if (q.isNotEmpty &&
          !name.toLowerCase().contains(q) &&
          !e.key.toLowerCase().contains(q)) {
        continue;
      }
      // A group an XPRS group states is found as that group (9.11.5).
      final x5 = p.kind == PeerKind.user
          ? null
          : XprsGroups.instance.statingGroup(
              XprsIdType.telegram, telegramGroupOf(e.key) ?? e.key);
      if (x5 != null && out.any((r) => r['call'] == x5)) continue;
      out.add({
        'call': x5 ?? e.key,
        'nick': name,
        'kind': p.kind == PeerKind.user ? 'user' : 'group',
        'ts': 0,
      });
      if (out.length >= limit) break;
    }
    return out;
  }

  // ── what a page reads and does ─────────────────────────────────────────

  /// A chat's latest words, to look at before choosing to show it in Chat:
  /// read from Telegram for the page that asked, oldest first, delivered
  /// nowhere and kept nowhere; when Telegram is off or not connected, what
  /// this device keeps of it. Empty when there is no such chat. Each row:
  /// `from` (the author as Telegram names them), `text`, `ts` (ms), `out`
  /// (written by the person), `topic` in a group split into topics.
  Future<List<Map<String, Object>>> peek(String call, {int limit = 30}) async {
    final l = _link, p = _byCall[telegramGroupOf(call) ?? call];
    if (p == null) return const [];
    final topic = p.isForum ? telegramTopicOf(call) : null;
    if (l == null || !_linked || !enabled) return _keptPeek(p, topic, limit);
    final msgs = await l.history(p.key, limit: limit, topic: topic);
    final titles = p.isForum ? await _topicsOf(p.key) : const <int, String>{};
    final rows = <Map<String, Object>>[];
    for (final m in msgs) {
      final media = mediaWords(m);
      final text = [m.text, media].where((s) => s.isNotEmpty).join(' ');
      if (text.isEmpty) continue;
      // The topic said only when the page shows the whole group.
      final named = p.isForum && topic == null ? titles[m.topic ?? 1] : null;
      rows.add({
        'from': _peers[m.from]?.title ?? '',
        'text': text,
        'ts': m.date.millisecondsSinceEpoch,
        'out': m.out,
        if (named != null && named.isNotEmpty) 'topic': named,
      });
    }
    rows.sort((x, y) => (x['ts'] as int).compareTo(y['ts'] as int));
    return rows;
  }

  /// [peek] from the archive: no network, topic titles as kept.
  Future<List<Map<String, Object>>> _keptPeek(
      TgPeer p, int? topic, int limit) async {
    final titles = p.isForum ? (_topics[p.key] ?? const {}) : const {};
    final kept = await _archive?.keptOf(p.key, topic, max: limit) ??
        const <(String, String, int, bool, int?)>[];
    return [
      for (final (from, text, ts, out, t) in kept.reversed)
        if (text.isNotEmpty)
          {
            'from': from,
            'text': text,
            'ts': ts,
            'out': out,
            if ((p.isForum && topic == null ? titles[t ?? 1] : null)
                case final String n when n.isNotEmpty)
              'topic': n,
          },
    ];
  }

  /// The topics of a group split into them, as Telegram lists them: each
  /// one's address (the General one is the group's own) and title. Empty
  /// for any other chat. For a page; nothing is delivered.
  Future<List<Map<String, String>>> topicsOf(String call) async {
    final p = _byCall[call];
    if (p == null || !p.isForum) return const [];
    final titles = await _topicsOf(p.key);
    return [
      for (final e in titles.entries)
        if (telegramCallOf(p.key, topic: e.key) case final c?)
          {'call': c, 'title': e.value},
    ];
  }


  Map<String, dynamic> state() {
    final me = _selfId == null ? null : _peers['u$_selfId'];
    var people = 0, groups = 0;
    final chats = <Map<String, Object>>[];
    for (final e in _byCall.entries) {
      final p = e.value;
      if (p.kind == PeerKind.user) {
        if (p.isContact) people++;
      } else {
        groups++;
        chats.add({
          'call': e.key,
          'name': p.title,
          'shown': _delivers(p.key),
          if (p.isForum) 'topics': true,
        });
      }
    }
    chats.sort((x, y) => '${x['name']}'
        .toLowerCase()
        .compareTo('${y['name']}'.toLowerCase()));
    return {
      'status': status.name,
      'enabled': enabled,
      'linked': _get(_kSession) != null,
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
      'chats': chats,
      'delivered': delivered,
      'sent': sent,
      'failed': sendFailed,
      'files_auto': autoFileBytes,
      if (_archive != null) ...() {
        final (n, bytes) = _archive!.fileCount();
        return {'archive_files': n, 'archive_bytes': bytes};
      }(),
    };
  }

  /// A file this long or longer is "large" on the storage page.
  static const largeFile = 20 * 1024 * 1024;

  /// What this bridge keeps on the device (Bridges > Telegram > Storage):
  /// the archive's figures ([TelegramArchive.storage]) and the files its
  /// messages carry that are not here yet (`missing`, `missing_bytes`).
  Future<Map<String, int>> storage() async {
    final a = _archive;
    final kept = a == null
        ? const <String, int>{}
        : await a.storage(bigBytes: largeFile);
    var missing = 0, missingBytes = 0;
    for (final m in _notHere()) {
      missing++;
      missingBytes += m.size ?? 0;
    }
    return {...kept, 'missing': missing, 'missing_bytes': missingBytes};
  }

  /// The files Telegram messages carry that are not on this device: never
  /// fetched (over the automatic limit), or deleted from the archive since.
  List<MediaAttachment> _notHere() => [
        for (final m in MediaRefIndex.instance.undescribed(fromPrefix: 'TG'))
          if (m.file == null || _archive?.sizeOf(m.file!.sha256) == null) m
      ];

  /// Fetches every file in [_notHere], each through the one door
  /// ([MediaFetch.wantOfMessage]) and one after the other (the connector's
  /// queue). Answers how many were asked for.
  int fetchAll() {
    final all = _notHere();
    for (final m in all) {
      unawaited(MediaFetch.instance.wantOfMessage(m.msg, userTapped: true));
    }
    LogService.instance.add('Telegram: ${all.length} files asked for');
    return all.length;
  }

  /// Deletes from the archive what was asked (TelegramArchive.clear). The
  /// messages handed to Chat stay there; a file deleted is fetched from
  /// Telegram again when it is next wanted.
  Future<String?> clearStorage(
      {int? filesOver,
      bool files = false,
      bool messages = false,
      bool everything = false}) async {
    final a = _archive;
    if (a == null) return 'the Telegram archive is not open';
    final r = await a.clear(
        filesOver: filesOver,
        files: files,
        messages: messages,
        everything: everything);
    if (messages || everything) _forgetSaid(r.talk);
    LogService.instance.add('Telegram: storage cleared, ${r.files} files, '
        '${r.freed} bytes freed');
    _bump();
    return null;
  }

  /// Takes every group out of Chat and deletes what this device keeps of
  /// them: their messages in the archive and in the spool. Chat drops the
  /// rooms of groups no longer shown (it is told the names changed). A group
  /// switched on again comes back from Telegram.
  Future<String?> forgetGroups() async {
    _loadShown();
    final keys = {..._shown};
    final a = _archive;
    final r = a == null ? null : await a.clear(groups: true);
    final calls = <String>{};
    for (final k in keys) {
      final c = telegramCallOf(k);
      if (c != null) calls.add(c);
      for (final t in (_topics[k] ?? const <int, String>{}).keys) {
        final tc = telegramCallOf(k, topic: t);
        if (tc != null) calls.add(tc);
      }
    }
    for (final (chat, topic) in r?.talk ?? const <(String, int?)>[]) {
      final c = telegramCallOf(chat, topic: topic);
      if (c != null) calls.add(c);
    }
    _shown.clear();
    _put(_kShown, jsonEncode(<String>[]));
    _link?.setShown(_shown);
    _forgetSaid([for (final c in calls) (telegramPeerOf(c) ?? '', null)]);
    var gone = 0;
    for (final c in calls) {
      gone += XprsArchive.instance.forgetGroup(c);
    }
    LogService.instance.add('Telegram: ${keys.length} groups taken out of '
        'Chat, ${calls.length} conversations forgotten ($gone kept packets)');
    CoreState.instance.changed(CoreState.names);
    _bump();
    return null;
  }

  /// Forgets what was handed over for these chats, so what comes next is
  /// said afresh (history fetched again, identifiers not taken as known).
  void _forgetSaid(List<(String, int?)> talk) {
    for (final (chat, _) in talk) {
      if (chat.isEmpty) continue;
      _historyAt.removeWhere((k, _) => k == chat || k.startsWith('$chat/'));
      _idOf.removeWhere((k, _) => k.startsWith('$chat/'));
      _tgOf.removeWhere((_, v) => v.$1 == chat);
    }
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
      case 'telegram.show':
        return setShown('${b['call'] ?? ''}', b['on'] == true);
      case 'telegram.files':
        final n = int.tryParse('${b['bytes'] ?? ''}');
        if (n == null || n < 0) return 'a size in bytes is needed';
        autoFileBytes = n;
        return null;
      case 'telegram.clear':
        final over = int.tryParse('${b['files_over'] ?? ''}');
        return clearStorage(
            filesOver: over,
            files: b['files'] == true,
            messages: b['messages'] == true,
            everything: b['everything'] == true);
      case 'telegram.groups.clear':
        return forgetGroups();
      case 'telegram.fetch_all':
        fetchAll();
        return null;
      case 'telegram.cancel':
        await _stop();
        await _resume();
        return null;
      case 'telegram.enable':
        return setEnabled(b['on'] == true);
      case 'telegram.logout':
        final l = _link;
        try {
          if (l != null && _linked) await l.logOut();
        } catch (_) {}
        _put(_kSession, null);
        _put(_kPeers, null);
        _self(null);
        await _stop();
        return null;
    }
    return 'unknown act';
  }
}
