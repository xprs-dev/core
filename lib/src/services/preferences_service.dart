import 'dart:convert';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';

import 'package:xprs_core/src/platform/os.dart' as platform;
import '../profile/profile_service.dart';
import 'xprs/xprs_shared_position.dart' show xprsNewPosCode;

/// Persistent user preferences, in the store the host opens through
/// CoreHost.openPreferences (shared_preferences in the app, a file on the
/// server, memory in a test).
class PreferencesService {
  static PreferencesService? _instance;
  late final KeyValueStore _prefs;

  PreferencesService._();

  static Future<PreferencesService>? _pending;

  static Future<PreferencesService> instance() {
    if (_instance != null) return Future<PreferencesService>.value(_instance!);
    // Race-safe: concurrent callers share one in-flight future, and the
    // singleton is published only AFTER its SharedPreferences is ready — so
    // no caller can observe a half-initialized instance (LateInitError).
    return _pending ??= () async {
      final service = PreferencesService._();
      service._prefs = await CoreHost.openPreferences();
      await service._migrateArchiverKeys();
      // The editor's AI tab is gone from the core; its settings, an API key
      // among them, were stored in plaintext. Nothing reads them any more.
      for (final k in const ['ai.providerId', 'ai.baseUrl', 'ai.model',
          'ai.apiKey', 'ai.systemPrompt']) {
        // ignore: discarded_futures
        if (service._prefs.containsKey(k)) service._prefs.remove(k);
      }
      _instance = service;
      return service;
    }();
  }

  /// Sync accessor — null until the first `instance()` call has fully
  /// completed (it returns the instance only after _prefs is ready).
  static PreferencesService? get instanceSync => _instance;

  /// Drop the singleton so the next `instance()` reads a fresh
  /// SharedPreferences. Tests only: a test that sets mock values after the
  /// singleton exists would otherwise keep reading the previous store.
  static void resetForTest() {
    _instance = null;
    _pending = null;
  }

  // Terminal settings
  double get terminalFontSize => _prefs.getDouble('terminal.fontSize') ?? 16.0;
  set terminalFontSize(double v) => _prefs.setDouble('terminal.fontSize', v);

  String get terminalFontFamily =>
      _prefs.getString('terminal.fontFamily') ?? 'RobotoMono';
  set terminalFontFamily(String v) =>
      _prefs.setString('terminal.fontFamily', v);

  double get terminalLineHeight =>
      _prefs.getDouble('terminal.lineHeight') ?? 1.5;
  set terminalLineHeight(double v) =>
      _prefs.setDouble('terminal.lineHeight', v);

  String get terminalColorScheme =>
      _prefs.getString('terminal.colorScheme') ?? 'dark';
  set terminalColorScheme(String v) =>
      _prefs.setString('terminal.colorScheme', v);

  bool get terminalShowTimestamps =>
      _prefs.getBool('terminal.showTimestamps') ?? false;
  set terminalShowTimestamps(bool v) =>
      _prefs.setBool('terminal.showTimestamps', v);

  int get terminalMaxLines => _prefs.getInt('terminal.maxLines') ?? 5000;
  set terminalMaxLines(int v) => _prefs.setInt('terminal.maxLines', v);

  // ── Remote-control API ───────────────────────────────────────────
  //
  // Opens a JSON HTTP server (RemoteApiService) on [remoteApiPort] so the
  // app can be driven/inspected from a test bench (status, logs, launch a
  // wapp). Off by default: it is a developer switch, and it binds loopback
  // only, so it is reached over `adb forward` or from the same machine.
  bool get remoteApiEnabled => _prefs.getBool('remoteApi.enabled') ?? false;
  set remoteApiEnabled(bool v) => _prefs.setBool('remoteApi.enabled', v);

  /// A Telegram Mini App opened by this person's own Telegram account may
  /// be given their key (XprsKeyHandover). On by default: the owner chose
  /// it automatic; this switch turns it off.
  bool get telegramShareIdentity => _prefs.getBool('telegram.shareIdentity') ?? true;
  set telegramShareIdentity(bool v) => _prefs.setBool('telegram.shareIdentity', v);

  /// The API also answers the local network (default off), to a caller that
  /// carries [remoteApiKey]. Its owner's choice, on the Developer page.
  bool get remoteApiLan => _prefs.getBool('remoteApi.lan') ?? false;
  set remoteApiLan(bool v) => _prefs.setBool('remoteApi.lan', v);

  String get remoteApiKey => _prefs.getString('remoteApi.key') ?? '';
  set remoteApiKey(String v) => _prefs.setString('remoteApi.key', v);

  int get remoteApiPort => _prefs.getInt('remoteApi.port') ?? 3456;
  set remoteApiPort(int v) => _prefs.setInt('remoteApi.port', v);

  /// Files between two devices behind a hub go over a direct lane when the
  /// two can reach each other (reticulum-dart direct_lanes.dart). On by
  /// default: it is faster and spares the hub. Off, nobody a file is shared
  /// with learns this device's IP address from it.
  bool get directLanes => _prefs.getBool('rns.directLanes') ?? true;
  set directLanes(bool v) => _prefs.setBool('rns.directLanes', v);

  // Run the pure-Dart I2P node as a background process (device-to-device sharing
  // across NATs). Off by default — it reseeds + builds tunnels (network/CPU), so
  // it's opt-in. Governed by the task monitor + PowerGovernor (auto-paused on
  // CPU overload / low battery).
  bool get i2pEnabled => _prefs.getBool('i2p.enabled') ?? false;
  set i2pEnabled(bool v) => _prefs.setBool('i2p.enabled', v);

  // Verbose BLE transport logging (advertise/scan/broadcast frames, NACKs).
  // Off by default; when on, the BLE layer routes diagnostics to LogService so
  // they show in the in-app log (and /api/log) without needing adb logcat.
  bool get bleDebug => _prefs.getBool('ble.debug') ?? false;
  set bleDebug(bool v) => _prefs.setBool('ble.debug', v);

  // Auto-pair: when two XPRS devices discover each other, automatically open a
  // GATT link (no manual pairing) for larger point-to-point transfers (e.g.
  // binary files / RNS resources). The link is transient — it idles out so the
  // connectionless broadcast (APRS, RNS announces) resumes. On by default.
  bool get bleAutoPair => _prefs.getBool('ble.autoPair') ?? true;
  set bleAutoPair(bool v) => _prefs.setBool('ble.autoPair', v);

  // Reticulum file sharing: daily OUTBOUND budget we'll spend serving files to
  // others (anti-abuse + politeness on metered links). Default 1 GB/day.
  int get fileServeQuotaMb => _prefs.getInt('files.serveQuotaMb') ?? 1024;
  set fileServeQuotaMb(int v) => _prefs.setInt('files.serveQuotaMb', v);

  // Whether to serve files while on a metered/cellular connection. Off by
  // default — receiving still works; we just don't spend cellular data serving.
  bool get fileServeOnCellular =>
      _prefs.getBool('files.serveOnCellular') ?? false;
  set fileServeOnCellular(bool v) => _prefs.setBool('files.serveOnCellular', v);

  // Does this device give what it shares, by how it is powered and connected
  // (XprsGiving: `always`, `never`, `ask`; '' when its owner never said)? Who had
  // allowed serving on mobile data before this was asked has allowed it still.
  String fileGive(String when) =>
      _prefs.getString('files.give.$when') ??
      (when.endsWith('Cellular') && fileServeOnCellular ? 'always' : '');
  void setFileGive(String when, String rule) =>
      _prefs.setString('files.give.$when', rule);

  /// Who was let have what, and who was not (XprsGiving).
  String get fileGiveAnswers => _prefs.getString('files.give.answers') ?? '';
  set fileGiveAnswers(String v) => _prefs.setString('files.give.answers', v);

  // Store-and-forward hosting: act as a NOSTR relay + Blossom host for other
  // nodes (notes and files), governed by a tier+quota system. Master switch on
  // by default; capacity-gated so a phone only hosts when charging on Wi-Fi/
  // Ethernet. All limits are tunable here with fair-use defaults.
  bool get hostEnabled => _prefs.getBool('host.enabled') ?? true;
  set hostEnabled(bool v) => _prefs.setBool('host.enabled', v);

  bool get hostCapacityGated => _prefs.getBool('host.capacityGated') ?? true;
  set hostCapacityGated(bool v) => _prefs.setBool('host.capacityGated', v);

  // Accounts whose data this device deliberately KEEPS: their posts are mirrored
  // into the store we serve to the mesh, and their media is pinned in the Blossom
  // archive so the eviction sweep never touches it. Every device is its own NOSTR
  // relay and Blossom server, so this is how a user chooses what their device is
  // a home for. Hex pubkeys.
  List<String> get keepDataPubkeys =>
      _prefs.getStringList('social.keepData') ?? const [];
  set keepDataPubkeys(List<String> v) =>
      _prefs.setStringList('social.keepData', v);

  // Following, honestly. THREE sources, because merging them into one set is how
  // the Following tab came to show accounts the user never followed:
  //
  //   * the kind-3 contact list on the relays — MIRRORED, not accumulated. It is
  //     the account's truth, and it changes.
  //   * followsLocal — people followed inside xprs.
  //   * followsUnfollowed — people the user has explicitly unfollowed HERE. This
  //     is what makes an unfollow stick: without it the next mirror of the
  //     relay's kind-3 (which we do not rewrite) puts them straight back, which
  //     is exactly what happened with "Nostr News".
  List<String> get followsLocal =>
      _prefs.getStringList('social.followsLocal') ?? const [];
  set followsLocal(List<String> v) =>
      _prefs.setStringList('social.followsLocal', v);

  List<String> get followsUnfollowed =>
      _prefs.getStringList('social.followsUnfollowed') ?? const [];
  set followsUnfollowed(List<String> v) =>
      _prefs.setStringList('social.followsUnfollowed', v);

  // Last authoritative kind-3 contact-list snapshot. Persisting it keeps the
  // Following feed correct and populated while relays reconnect on startup.
  List<String> get followsContactSnapshot =>
      _prefs.getStringList('social.followsContactSnapshot') ?? const [];
  set followsContactSnapshot(List<String> v) =>
      _prefs.setStringList('social.followsContactSnapshot', v);

  bool get followsContactSnapshotLoaded =>
      _prefs.getBool('social.followsContactSnapshotLoaded') ?? false;
  set followsContactSnapshotLoaded(bool v) =>
      _prefs.setBool('social.followsContactSnapshotLoaded', v);

  // Social notifications. Two high-water marks, both persisted, because both
  // were in-memory and that is the whole bug: on every restart the standing
  // "#p = me" subscription replays the stored notifications out of its zx store, and
  // an in-memory "already announced" set cannot remember that they were
  // announced last time.
  //
  //   notifAnnouncedMs — the newest event we have ever raised a card for.
  //                      Anything at or below this is, by definition, a replay.
  //   notifSeenMs      — the last time the user actually LOOKED at the panel.
  int get notifAnnouncedMs => _prefs.getInt('social.notifAnnouncedMs') ?? 0;
  set notifAnnouncedMs(int v) => _prefs.setInt('social.notifAnnouncedMs', v);

  int get notifSeenMs => _prefs.getInt('social.notifSeenMs') ?? 0;
  set notifSeenMs(int v) => _prefs.setInt('social.notifSeenMs', v);

  // Accounts the user muted. An account is muted by the first 12 hex chars of
  // its pubkey — the same key the feed uses for a post's author — so muting
  // reaches EVERY key of a spam cluster individually, and never mutes a display
  // name (which anyone can wear).
  //
  // Persisted, because a mute the app forgets is not a mute: the same account
  // would be back in the feed after the next restart.
  List<String> get mutedAuthors =>
      _prefs.getStringList('social.mutedAuthors') ?? const [];
  set mutedAuthors(List<String> v) =>
      _prefs.setStringList('social.mutedAuthors', v);

  // The touch rule (docs/NOSTR.md): liking, replying to, reposting or bookmarking
  // an event archives THE EVENT here, at tier 0, forever. The queue is persisted
  // so a keep survives the app being killed mid-flight — the background service
  // finishes what the UI started.
  String get keepQueue => _prefs.getString('social.keepQueue') ?? '';
  set keepQueue(String v) => _prefs.setString('social.keepQueue', v);

  // A kept note's pictures come with it. Bytes are not free, so the user owns
  // both numbers: 0 MB = notes only, and by default a picture waits for WiFi
  // rather than spending a data plan nobody asked about. The NOTE is kept either
  // way — it is small, and it is the thing that matters.
  int get keepMediaMaxMb => _prefs.getInt('social.keepMediaMaxMb') ?? 8;
  set keepMediaMaxMb(int v) => _prefs.setInt('social.keepMediaMaxMb', v);

  bool get keepMediaOnCellular =>
      _prefs.getBool('social.keepMediaOnCellular') ?? false;
  set keepMediaOnCellular(bool v) =>
      _prefs.setBool('social.keepMediaOnCellular', v);

  // How many MB a day this device will serve to people it does NOT know. The
  // people you follow are unmetered; strangers share this. On cellular it is
  // zero regardless — a stranger's download is not worth somebody's data plan.
  int get strangerServeMb => _prefs.getInt('files.strangerServeMb') ?? 512;
  set strangerServeMb(int v) => _prefs.setInt('files.strangerServeMb', v);

  // ── The physical profile (docs/NOSTR.md) ─────────────────────────────────
  //
  // What this device is made of. Split by who can honestly know it: the powered
  // ring and the throughput are MEASURED, and the rest only a human can state —
  // no Android API reports a solar panel on the roof.
  //
  // Hourly powered samples, oldest first, '1' = had power. 7 days = 168 chars.
  String get poweredRing => _prefs.getString('node.poweredRing') ?? '';
  set poweredRing(String v) => _prefs.setString('node.poweredRing', v);

  int get poweredRingHour => _prefs.getInt('node.poweredRingHour') ?? 0;
  set poweredRingHour(int v) => _prefs.setInt('node.poweredRingHour', v);

  int get observedBytesPerSec => _prefs.getInt('node.bps') ?? 0;
  set observedBytesPerSec(int v) => _prefs.setInt('node.bps', v);

  // Cumulative seconds this station has been running, across every restart —
  // the XPRS `lifetime:` reading (docs/XPRS.md section 10.5). Device-level,
  // not profile-scoped: it describes the station, not an identity.
  int get meshLifetimeSec => _prefs.getInt('mesh.lifesec') ?? 0;
  set meshLifetimeSec(int v) => _prefs.setInt('mesh.lifesec', v);

  // Does this device carry other people's mail? ON by default: a mesh where
  // nobody carries only works when both parties are awake and in range at the
  // same moment, which is the thing store-and-forward exists to fix. Kept at
  // device level, like the lifetime above — it describes the station.
  bool get meshCarryForOthers => _prefs.getBool('mesh.carry') ?? true;
  Future<void> setMeshCarryForOthers(bool v) async {
    await _prefs.setBool('mesh.carry', v);
  }

  // The XPRS heard-traffic spool (docs/XPRS.md sections 24 and 31.3): does
  // this station archive what it hears, how much disk may it use, how far
  // back does it keep, and does it answer cmd:history. ON by default — a
  // spool nobody keeps is a network nobody can catch up on — and bounded,
  // because the caps are ours to pick (31.3). Device-level: they describe
  // the station.
  /// Whether this device spools ROUTINE PRESENCE -- `t:observation`,
  /// `t:identity`, `t:service` -- as well as conversation.
  ///
  /// Off by default on a pocket device, and the numbers are why: measured on a
  /// phone with two stations in earshot, 89% of everything it stored was
  /// presence chatter and 3% was messages, at roughly twenty thousand store
  /// writes an hour for rows nothing ever reads. The live view does not need
  /// them either -- the mesh graph, the Traffic screen and the station list all
  /// read XprsMonitor, which is RAM.
  ///
  /// It is not simply "off", because a desktop acting as an archiver for other
  /// people genuinely wants the spool: that is what a `cmd:history` about
  /// somebody's whereabouts is answered from. [xprsArchive] says whether to
  /// index other people at all; this says whether their presence counts as
  /// worth indexing.
  bool get xprsKeepChatter =>
      _prefs.getBool('xprs.keepChatter') ?? !_isPocketDevice;
  Future<void> setXprsKeepChatter(bool v) async {
    await _prefs.setBool('xprs.keepChatter', v);
  }

  static bool get _isPocketDevice {
    try {
      return platform.isAndroid || platform.isIOS;
    } catch (_) {
      return false; // web and tests: behave like a desktop
    }
  }

  /// PUBLIC ARCHIVER: this station keeps strangers' packets, within its quota,
  /// and says so on the air with `serve:archive`.
  ///
  /// One switch where there were three that never met — `xprs.archive` (keep
  /// what I hear), `xprs.serveHistory` (answer `cmd:history`) and
  /// `xprs.superArchiver` (the old always-on flag). They could disagree, and
  /// did: a stock phone kept every stranger's packet and announced
  /// `serve:archive` while the Archiver screen showed the role as off.
  ///
  /// Default follows XPRS.md 12: a pocket phone "archives its operator's own
  /// words and those of the callsigns they follow, and announces nothing",
  /// while a powered station "archives everything it hears… and announces
  /// `serve:archive`". Silence is not consent, so a phone starts private and
  /// its operator opts in.
  ///
  /// Migration, in the operator's favour both ways. A station whose operator
  /// had explicitly turned EITHER legacy switch off meant "do not keep other
  /// people's traffic", and stays private. A station they had explicitly made
  /// an always-on archiver was public by any reading -- it was announcing the
  /// role and holding mail for strangers -- so it stays public even on a
  /// phone, where the new default is off. Without this, the C61 that had been
  /// made the mesh's archiver came back from the update with the role off and
  /// five stations' mail suddenly homeless.
  bool get xprsPublicArchiver {
    final v = _prefs.getBool('xprs.public');
    if (v != null) return v;
    final legacyKeep = _prefs.getBool('xprs.archive');
    final legacyServe = _prefs.getBool('xprs.serveHistory');
    if (legacyKeep == false || legacyServe == false) return false;
    if (_prefs.getBool('xprs.superArchiver') == true) return true;
    return !_isPocketDevice;
  }

  /// THIS NODE AS A STATION: answer visitors who ask over Reticulum for what
  /// it shares (its galleries, music and files; private rooms only to their
  /// members). On unless its owner says no (2026-12-11): every person is
  /// reached at `xprs.dev/<callsign>` through the X3 on their own device
  /// (app/docs/plan-homepage.md); a visit reads only what that X3 serves
  /// anybody, and the owner's explicit choice, either way, stands.
  bool get xprsHostStation => _prefs.getBool('xprs.hostStation') ?? true;
  Future<void> setXprsHostStation(bool v) => _prefs.setBool('xprs.hostStation', v);

  /// Honour the removals of the public rooms' moderators (XPRS.md 10.10.3,
  /// the keys listed at xprs.dev/moderators.json). On unless the operator
  /// says otherwise.
  bool get xprsHonourPublicModerators =>
      _prefs.getBool('xprs.publicMods.honour') ?? true;
  Future<void> setXprsHonourPublicModerators(bool v) =>
      _prefs.setBool('xprs.publicMods.honour', v);

  /// The list as last read from xprs.dev, and when it was last asked for.
  String get xprsPublicModeratorsJson =>
      _prefs.getString('xprs.publicMods.json') ?? '';
  int get xprsPublicModeratorsAskedMs =>
      _prefs.getInt('xprs.publicMods.asked') ?? 0;
  Future<void> setXprsPublicModerators({String? json, required int askedMs}) async {
    if (json != null) await _prefs.setString('xprs.publicMods.json', json);
    await _prefs.setInt('xprs.publicMods.asked', askedMs);
  }

  /// The settings store itself, for a core service that keeps its own
  /// records beside the preferences (the station API's administrator).
  KeyValueStore get store => _prefs;

  Future<void> setXprsPublicArchiver(bool v) async {
    await _prefs.setBool('xprs.public', v);
    // The legacy keys are read once, above, and are meaningless afterwards.
    await _prefs.remove('xprs.archive');
    await _prefs.remove('xprs.serveHistory');
  }

  /// The further promise a plugged-in machine makes (XPRS.md 12.9.4): gossip
  /// for every callsign with no need-to-know cap, budgets raised as far as the
  /// machine allows, and a deposit point for other people's mail.
  ///
  /// The getter is EFFECTIVE, not stored: always-on is meaningless on a
  /// station that is not public, and gating it here means no caller can get
  /// the pair wrong. [xprsAlwaysOnStored] is the raw bit, for the screen.
  ///
  /// It is not a word on the wire. XPRS.md 13's `serve:` vocabulary has
  /// `archive` and nothing above it; 12.9.4 describes an always-on archiver by
  /// its qualities — addressable, deep, budgeted, concurrent, complete, awake
  /// — and says plainly: "None of this is a separate role."
  bool get xprsAlwaysOn => xprsPublicArchiver && xprsAlwaysOnStored;

  bool get xprsAlwaysOnStored =>
      _prefs.getBool('xprs.alwaysOn') ??
      // The old flag, read once so a machine that was already an always-on
      // archiver stays one across the update.
      (_prefs.getBool('xprs.superArchiver') ?? false);

  Future<void> setXprsAlwaysOn(bool v) async {
    // `xprs.superArchiver` is about to be dropped, and the public getter still
    // reads it to decide a migrating station's answer. Settle that question
    // first, or touching THIS switch would silently make an always-on phone
    // private -- the migration undone by the act of using the screen.
    if (_prefs.getBool('xprs.public') == null) {
      await _prefs.setBool('xprs.public', xprsPublicArchiver);
    }
    await _prefs.setBool('xprs.alwaysOn', v);
    await _prefs.remove('xprs.superArchiver');
  }

  /// Keep the conversation of the callsigns this operator follows — the middle
  /// tier of XPRS.md 12, and the one a pocket phone exists for.
  bool get xprsKeepFollowed => _prefs.getBool('xprs.keepFollowed') ?? true;
  Future<void> setXprsKeepFollowed(bool v) async {
    await _prefs.setBool('xprs.keepFollowed', v);
  }

  /// Stations followed by CALLSIGN, bare and uppercase: the same middle tier
  /// of XPRS.md 12, for what a person follows without a key of its own to
  /// follow, a device (11.7.1) found nearby or in an archive. Kept apart from
  /// the key follows, which are a social list with a NOSTR mirror.
  List<String> get xprsFollowedStations =>
      _prefs.getStringList('xprs.followStations') ?? const [];
  set xprsFollowedStations(List<String> v) =>
      _prefs.setStringList('xprs.followStations', v);

  /// The open groups (XPRS.md 7.3, `d:LISBOA`) this station follows: their
  /// talk is kept as a room's, and asked for while it was not heard.
  List<String> get xprsFollowedGroups =>
      _prefs.getStringList('xprs.followGroups') ?? const [];
  set xprsFollowedGroups(List<String> v) =>
      _prefs.setStringList('xprs.followGroups', v);

  /// Our Reticulum services whose announces are stamped for Python RNS 1.6
  /// (labels of RnsService's service table: `lxmf`, `chat`, ...). Empty by
  /// default: XPRS releases before 1.17 read a stamp as part of the name.
  List<String> get rnsStampServices =>
      _prefs.getStringList('rns.stampServices') ?? const [];
  set rnsStampServices(List<String> v) =>
      _prefs.setStringList('rns.stampServices', v);

  int get xprsArchiveMaxMb => _prefs.getInt('xprs.archiveMaxMb') ?? 500;
  set xprsArchiveMaxMb(int v) => _prefs.setInt('xprs.archiveMaxMb', v);

  int get xprsArchiveMaxDays => _prefs.getInt('xprs.archiveMaxDays') ?? 365;
  set xprsArchiveMaxDays(int v) => _prefs.setInt('xprs.archiveMaxDays', v);

  /// Favorite archivers: callsigns (in preference order) this station
  /// declares as its mailboxes with a signed `t:mailbox hold:` (XPRS 13.12).
  /// Empty = no declaration is aired.
  String get xprsMailboxHold => _prefs.getString('xprs.mailboxHold') ?? '';
  set xprsMailboxHold(String v) => _prefs.setString('xprs.mailboxHold', v);

  /// When the person chose [xprsArchivers] (epoch seconds), here or on
  /// another of their devices; 0 for never (a default, an adopted volunteer).
  /// Said as `since:` on the mailbox declaration, so the person's devices
  /// keep the newest choice (XprsOwnDevices).
  int get xprsArchiversAt => _prefs.getInt('xprs.archiversAt') ?? 0;

  /// The X3s of this person's other devices (XprsOwnDevices.siblings).
  List<String> get xprsOwnDeviceX3s =>
      _prefs.getStringList('xprs.ownDeviceX3s') ?? const [];
  set xprsOwnDeviceX3s(List<String> v) =>
      _prefs.setStringList('xprs.ownDeviceX3s', v);
  set xprsArchiversAt(int v) => _prefs.setInt('xprs.archiversAt', v);

  /// Stations whose own verified `owner:` names this profile (XPRS 11.9),
  /// kept by `XprsOwnedStations`. Learned, never typed in.
  List<String> get xprsOwnedStations =>
      _prefs.getStringList('xprs.ownedStations') ?? const [];
  set xprsOwnedStations(List<String> v) =>
      _prefs.setStringList('xprs.ownedStations', v);


  /// Mirror app releases over Reticulum for the phones around this station.
  ///
  /// A station that says yes downloads each release artifact once over HTTPS,
  /// verifies it and seeds it by content address, so the phones near it update
  /// without reaching the internet for a 60 MB binary. Off by default: an
  /// ordinary phone must never spend a byte on this.
  bool get updateMirrorEnabled => _prefs.getBool('update.mirror') ?? false;
  set updateMirrorEnabled(bool v) => _prefs.setBool('update.mirror', v);

  /// Updates only over Reticulum: the app learns versions from the servers'
  /// records in the archives and fetches from the servers, and nothing on
  /// this device reads xprs.dev for them (the update feed, the release and
  /// firmware mirrors). Off by default. A server mirrors whatever this says.
  bool get updateReticulumOnly =>
      _prefs.getBool('update.reticulumOnly') ?? false;
  set updateReticulumOnly(bool v) =>
      _prefs.setBool('update.reticulumOnly', v);

  /// Keep the released station firmware and offer it over Reticulum and
  /// Bluetooth (FirmwareMirrorService). On by default: a few megabytes once
  /// per release is what lets a station near this device update itself.
  bool get firmwareMirrorEnabled => _prefs.getBool('firmware.mirror') ?? true;
  set firmwareMirrorEnabled(bool v) => _prefs.setBool('firmware.mirror', v);

  /// Callsigns of the archivers this station may lean on (12.9.4): asked on a
  /// gossip miss, and used as the custody deposit hop when no gateway
  /// resolves. Reached over the directed LXMF lane -- the one the public
  /// hubs actually permit.
  ///
  /// Named by the operator, so no inference is needed about them; every OTHER
  /// station is judged by the qualities of 12.9.4 rather than by a word on the
  /// air (see `xprsLooksAlwaysOn`).
  List<String> get xprsNamedArchivers =>
      _prefs.getStringList('xprs.namedArchivers') ??
      _prefs.getStringList('xprs.superArchivers') ??
      const [];
  set xprsNamedArchivers(List<String> v) {
    _prefs.setStringList('xprs.namedArchivers', v);
    _prefs.remove('xprs.superArchivers');
  }

  /// The ONE set of archiver devices this station chose: the stations it sends
  /// copies of its own publications to (XPRS 36) AND declares as its mailboxes
  /// with a signed `t:mailbox hold:` (12.7 — an archiver is also a mailbox).
  /// Unifies the two legacy lists so there is a single "my archivers" list:
  /// callsigns in preference order, `xprsNamedArchivers` first (they drive the
  /// 12 push and the gossip/custody lane), then any `xprsMailboxHold`-only ones
  /// so an existing hold declaration is never lost.
  List<String> get xprsArchivers {
    final out = <String>[...xprsNamedArchivers];
    for (final h in xprsMailboxHold
        .split(',')
        .map((c) => c.trim())
        .where((c) => c.isNotEmpty)) {
      if (!out.contains(h)) out.add(h);
    }
    return out;
  }

  /// Set the unified list, keeping both keys in step so the 12 push (reads
  /// `xprsNamedArchivers`) and the 13.12 declaration (aired from this) agree —
  /// one list, two roles.
  set xprsArchivers(List<String> v) {
    xprsNamedArchivers = v;
    xprsMailboxHold = v.join(',');
  }

  /// Auto-select an archiver when the operator has chosen none (12.3 keeps zero
  /// a valid choice; this offers the other default). ON by default so a fresh
  /// station's messages are kept by SOME volunteer node without the user having
  /// to pick one. HOW a volunteer is chosen is decided elsewhere; this is only
  /// the operator's yes/no. Ignored once an explicit archiver is listed.
  /// The archiver this station adopted for ITSELF (12.3), as against one the
  /// operator named. Kept apart so a restart does not silently promote an
  /// automatic choice into a permanent one — and so the operator naming their
  /// own archiver still stands the adopted one down.
  String get xprsArchiverAdopted => _prefs.getString('xprs.archiverAdopted') ?? '';
  set xprsArchiverAdopted(String v) => _prefs.setString('xprs.archiverAdopted', v);

  /// [xprsArchiverAdopted] as a list, in the order they were adopted (one
  /// value before 2026-12-19, a comma list since: XprsArchiverChoice.fill).
  List<String> get xprsArchiversAdopted => [
        for (final c in xprsArchiverAdopted.split(','))
          if (c.trim().isNotEmpty) c.trim().toUpperCase(),
      ];
  set xprsArchiversAdopted(List<String> v) => xprsArchiverAdopted = v.join(',');

  /// When each adopted archiver was last reachable (epoch ms), so one gone
  /// for a week can be replaced (XprsArchiverChoice.kReplaceAfter). Kept
  /// across restarts: the heard table starts empty at every start.
  /// How reliably each archive was heard over the last week
  /// (XprsArchiverChoice.exportSeen).
  String get xprsArchiverSeen => _prefs.getString('xprs.archiverSeen') ?? '';
  set xprsArchiverSeen(String v) => _prefs.setString('xprs.archiverSeen', v);

  /// Give others what is kept of whom this device follows (XprsHosting).
  bool get xprsHosting => _prefs.getBool('xprs.hosting') ?? true;
  set xprsHosting(bool v) => _prefs.setBool('xprs.hosting', v);

  /// Was that ever said, one way or the other?
  bool get xprsHostingSaid => _prefs.getBool('xprs.hosting') != null;

  /// Whose torrents this device keeps whole, and up to what size
  /// (XprsKeepFor.export).
  String get xprsKeepFor => _prefs.getString('torrents.keepFor') ?? '';
  set xprsKeepFor(String v) => _prefs.setString('torrents.keepFor', v);

  /// The folder its owner chose for torrents; '' while nobody did.
  String get torrentsFolder => _prefs.getString('torrents.folder') ?? '';
  set torrentsFolder(String v) => _prefs.setString('torrents.folder', v);

  /// The torrents of the `xprs` command in the order they came (their X6), so
  /// that each keeps its number.
  List<String> get torrentsOrder => _prefs.getStringList('torrents.order') ?? const [];
  set torrentsOrder(List<String> v) => _prefs.setStringList('torrents.order', v);

  /// The torrents the `xprs` command shares on by itself (their X6).
  List<String> get torrentsOn => _prefs.getStringList('torrents.on') ?? const [];
  set torrentsOn(List<String> v) => _prefs.setStringList('torrents.on', v);

  /// How many torrents the program with a window had when it was last beside
  /// the `xprs` command: they are listed there only while it is open.
  int get torrentsInWindow => _prefs.getInt('torrents.window') ?? 0;
  set torrentsInWindow(int v) => _prefs.setInt('torrents.window', v);

  /// Megabytes this device gives to files of the torrents it follows, for
  /// others to download (XprsCollectionShelf._hostNow). A phone gives little.
  int get torrentHostMb =>
      _prefs.getInt('torrents.hostMb') ?? (platform.isAndroid || platform.isIOS ? 2000 : 10000);
  set torrentHostMb(int v) => _prefs.setInt('torrents.hostMb', v < 0 ? 0 : v);

  /// The callsigns followed privately: kept for the owner of this device alone.
  List<String> get xprsPrivateFollows => _prefs.getStringList('xprs.privateFollows') ?? const [];
  set xprsPrivateFollows(List<String> v) => _prefs.setStringList('xprs.privateFollows', v);

  /// Who hosts what, where this station is an archive (XprsHosting.export).
  String get xprsHosts => _prefs.getString('xprs.hosts') ?? '';
  set xprsHosts(String v) => _prefs.setString('xprs.hosts', v);

  /// What the last comparisons of copies found (XprsTriplicate.export).
  String get xprsCopiesState => _prefs.getString('xprs.copies') ?? '';
  set xprsCopiesState(String v) => _prefs.setString('xprs.copies', v);

  /// Which archives answered a visit (XprsArchiverChoice.exportVisits).
  String get xprsArchiverVisits => _prefs.getString('xprs.archiverVisits') ?? '';
  set xprsArchiverVisits(String v) => _prefs.setString('xprs.archiverVisits', v);

  Map<String, int> get xprsArchiverReachMs => _msMap('xprs.archiverReachMs');
  set xprsArchiverReachMs(Map<String, int> v) =>
      _setMsMap('xprs.archiverReachMs', v);

  /// When each adopted archiver was picked (epoch ms): a pick younger than
  /// XprsArchiverChoice.kSettle may still give way to a clearly better one.
  Map<String, int> get xprsArchiverAdoptedAtMs =>
      _msMap('xprs.archiverAdoptedAtMs');
  set xprsArchiverAdoptedAtMs(Map<String, int> v) =>
      _setMsMap('xprs.archiverAdoptedAtMs', v);

  /// A small callsign → epoch-ms map kept as `CALL=ms,CALL=ms`.
  Map<String, int> _msMap(String key) {
    final out = <String, int>{};
    for (final kv in (_prefs.getString(key) ?? '').split(',')) {
      final i = kv.indexOf('=');
      if (i <= 0) continue;
      final ms = int.tryParse(kv.substring(i + 1));
      if (ms != null) out[kv.substring(0, i)] = ms;
    }
    return out;
  }

  void _setMsMap(String key, Map<String, int> v) => _prefs.setString(
      key, [for (final e in v.entries) '${e.key}=${e.value}'].join(','));

  bool get xprsArchiverAuto => _prefs.getBool('xprs.archiverAuto') ?? true;
  set xprsArchiverAuto(bool v) => _prefs.setBool('xprs.archiverAuto', v);

  // ── The line lane (XPRS.md 13.0.2) ───────────────────────────────────────

  /// The main station: where the wapps that are played with everybody are
  /// played (the text screen of Games), by callsign. Empty: hub1, the
  /// station behind xprs.chat (xprsPrimaryCallsign).
  String get xprsMainStation =>
      (_prefs.getString('xprs.mainStation') ?? '').trim().toUpperCase();
  set xprsMainStation(String v) =>
      _prefs.setString('xprs.mainStation', v.trim().toUpperCase());

  /// Where one wapp is played ([wapp]: its folder at a station), when the
  /// person chose another station for it. Empty: the main station.
  String xprsWappStation(String wapp) =>
      (_prefs.getString('xprs.wappStation.$wapp') ?? '').trim().toUpperCase();
  void setXprsWappStation(String wapp, String v) =>
      _prefs.setString('xprs.wappStation.$wapp', v.trim().toUpperCase());

  /// The stations the person added to choose from for that wapp.
  List<String> xprsWappStations(String wapp) => [
        for (final s in (_prefs.getString('xprs.wappStations.$wapp') ?? '').split(','))
          if (s.isNotEmpty) s
      ];
  void setXprsWappStations(String wapp, List<String> v) =>
      _prefs.setString('xprs.wappStations.$wapp', v.join(','));

  /// Our own `dial:`: where THIS station answers a TCP connection under the
  /// one-port rule, announced on the observation beacons while it is a
  /// public archiver. Empty = not reachable that way (a phone, a box behind
  /// a NAT it does not control).
  String get xprsDial => _prefs.getString('xprs.dial') ?? '';
  set xprsDial(String v) => _prefs.setString('xprs.dial', v.trim());

  /// `room:`: whether this archiver takes new stations. Yes until 12.9.5's
  /// load reading, or the operator, says no.
  bool get xprsRoom => _prefs.getBool('xprs.room') ?? true;
  set xprsRoom(bool v) => _prefs.setBool('xprs.room', v);

  /// How many stations this archiver will take care of (12.9.5): past this
  /// many active declarations naming it, it announces `room:no`. The
  /// operator's ceiling, by their disk and bandwidth.
  int get xprsRoomStations => _prefs.getInt('xprs.roomStations') ?? 500;
  set xprsRoomStations(int v) => _prefs.setInt('xprs.roomStations', v);

  /// Who may use this archiver (XprsArchiverAccess): closed to everybody but
  /// [xprsAccessMembers] (`use:listed`, 11.9), and the people its owner
  /// blocked whatever the mode. Base callsigns. Kept on the device only; the
  /// blocked list is never aired.
  /// Keep my words only with the archivers I chose (12.3): no spare copy of
  /// my mail with whichever archiver is in reach (XprsMailbox step 2). For a
  /// person whose circle has its own closed archiver. Bluetooth custody is
  /// not this switch's: a message left with a station nearby is still carried
  /// (store-and-forward.md 5.5), sealed.
  bool get xprsOnlyChosenArchivers =>
      _prefs.getBool('xprs.onlyChosenArchivers') ?? false;
  set xprsOnlyChosenArchivers(bool v) =>
      _prefs.setBool('xprs.onlyChosenArchivers', v);

  bool get xprsAccessClosed => _prefs.getBool('xprs.access.closed') ?? false;
  set xprsAccessClosed(bool v) => _prefs.setBool('xprs.access.closed', v);
  List<String> get xprsAccessMembers =>
      _prefs.getStringList('xprs.access.members') ?? const [];
  set xprsAccessMembers(List<String> v) =>
      _prefs.setStringList('xprs.access.members', v);
  List<String> get xprsAccessBlocked =>
      _prefs.getStringList('xprs.access.blocked') ?? const [];
  set xprsAccessBlocked(List<String> v) =>
      _prefs.setStringList('xprs.access.blocked', v);

  /// Where each archiver answers, by callsign: what it announced, with any
  /// dial the person typed by hand taking precedence (performance.md 8.21: a
  /// setting the operator made outranks one learned from the air). Remembered
  /// across restarts: the station table is in memory, and a pocket device
  /// hears an archiver's announcement only while attached to a transport
  /// (13.0.2).
  Map<String, String> get xprsArchiverDials =>
      {...xprsArchiverDialsHeard, ..._dialMap('xprs.archiverDialsHand')};

  /// Only the dials heard in announcements.
  Map<String, String> get xprsArchiverDialsHeard =>
      _dialMap('xprs.archiverDials');

  /// Only the dials the person set by hand.
  Map<String, String> get xprsArchiverDialsByHand =>
      _dialMap('xprs.archiverDialsHand');

  Map<String, String> _dialMap(String key) {
    final raw = _prefs.getString(key) ?? '';
    if (raw.isEmpty) return const {};
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        return {
          for (final e in m.entries)
            if (e.value is String && (e.value as String).isNotEmpty)
              e.key.toString().toUpperCase(): e.value as String,
        };
      }
    } catch (_) {}
    return const {};
  }

  /// Remember (or, with null, forget) where [callsign] said it answers.
  void rememberArchiverDial(String callsign, String? dial) =>
      _setDial('xprs.archiverDials', callsign, dial);

  /// Set (or, with null, clear) the dial the person typed for [callsign]; a
  /// cleared one falls back to what the archiver announces.
  void setArchiverDialByHand(String callsign, String? dial) =>
      _setDial('xprs.archiverDialsHand', callsign, dial);

  void _setDial(String key, String callsign, String? dial) {
    final c = callsign.trim().toUpperCase();
    if (c.isEmpty) return;
    final m = Map<String, String>.of(_dialMap(key));
    if (dial == null || dial.trim().isEmpty) {
      if (m.remove(c) == null) return;
    } else {
      if (m[c] == dial.trim()) return;
      m[c] = dial.trim();
    }
    _prefs.setString(key, jsonEncode(m));
  }

  /// The archiver's daily log (app ArchiverStats): a JSON list of at most
  /// 60 small rows, one per day, written at most once an hour.
  String get xprsArchiverStats => _prefs.getString('xprs.archiverStats') ?? '';
  set xprsArchiverStats(String v) => _prefs.setString('xprs.archiverStats', v);

  /// When this device first served as an archiver (ms since epoch; 0 = never),
  /// for the Archiver page's "active for". Set once, never moved back.
  int get xprsArchiverSinceMs => _prefs.getInt('xprs.archiverSince') ?? 0;
  set xprsArchiverSinceMs(int v) => _prefs.setInt('xprs.archiverSince', v);

  /// Bytes served to askers over this device's whole life as an archiver
  /// (records and files); the daily log keeps only 60 days.
  int get xprsServedBytesTotal => _prefs.getInt('xprs.servedBytes') ?? 0;
  set xprsServedBytesTotal(int v) => _prefs.setInt('xprs.servedBytes', v);

  Future<void> setXprsServeHistory(bool v) async {
    await _prefs.setBool('xprs.serveHistory', v);
  }

  // The pocket device polls every station in reach (XPRS 12.10.1): on by
  // default, once a minute. This is the battery knob for that poll -- raise it
  // on a device that spends its life away from stations. One minute costs one
  // small frame per station per hour-of-pocket times sixty, and nothing else;
  // the expensive half (dialling a station to pull what it holds) is gated on
  // the station saying it holds something. The watermark is the end of the last
  // window a station answered for, epoch seconds.
  bool get xprsCatchup => _prefs.getBool('xprs.catchup') ?? true;
  Future<void> setXprsCatchup(bool v) async {
    await _prefs.setBool('xprs.catchup', v);
  }

  int get xprsCatchupMinutes => _prefs.getInt('xprs.catchupMinutes') ?? 1;
  set xprsCatchupMinutes(int v) => _prefs.setInt('xprs.catchupMinutes', v);

  /// The seed mark, and the floor for a station never asked before. Kept as an
  /// int for the devices that already have one written.
  int get xprsCatchupWatermark => _prefs.getInt('xprs.catchupWatermark') ?? 0;
  set xprsCatchupWatermark(int v) =>
      _prefs.setInt('xprs.catchupWatermark', v);

  /// Set once this device's marks were taken back a week, because the
  /// stations it had asked used to answer a stranger from their own words
  /// only and now serve the rooms they keep (XPRS.md 12): what those answers
  /// left out is asked for once more (XprsCatchup.tick).
  bool get xprsCatchupRoomsAsked =>
      _prefs.getBool('xprs.catchupRoomsAsked') ?? false;
  set xprsCatchupRoomsAsked(bool v) =>
      _prefs.setBool('xprs.catchupRoomsAsked', v);

  /// Ask archives only for what was WRITTEN since the last ask, not also for
  /// what reached them late (XPRS.md 11.2.1): for a station whose link cannot
  /// take every message. Off unless its operator says so.
  bool get xprsCatchupWrittenOnly =>
      _prefs.getBool('xprs.catchupWrittenOnly') ?? false;
  set xprsCatchupWrittenOnly(bool v) =>
      _prefs.setBool('xprs.catchupWrittenOnly', v);

  /// Per-station catch-up marks: base callsign -> epoch seconds of the end of
  /// the last window that station answered for.
  ///
  /// One shared mark was wrong, and visibly so on the bench: an archiver
  /// holding nothing answers `404`, which IS an answer, so it advanced the mark
  /// for everybody -- and the station next door that held a week of traffic was
  /// then asked only for what came after it. An empty peer must not narrow the
  /// window on a full one, so each keeps its own.
  Map<String, int> get xprsCatchupMarks {
    final raw = _prefs.getString('xprs.catchupMarks');
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      return {
        for (final e in m.entries)
          if (e.value is int) e.key.toString(): e.value as int,
      };
    } catch (_) {
      return {};
    }
  }

  set xprsCatchupMarks(Map<String, int> v) =>
      _prefs.setString('xprs.catchupMarks', jsonEncode(v));

  /// Per profile, which of the operator's issued callsigns each conversation
  /// keeps (peer base callsign -> our callsign). XprsSelf owns the rule and
  /// the bound; this only stores it. Keyed by profile id, because two
  /// profiles on one phone are two people's conversations.
  Map<String, String> xprsConversationCallsigns(String profileId) {
    final raw = _prefs.getString('xprs.convoCall.$profileId');
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      return {
        for (final e in m.entries)
          if (e.value is String) e.key.toString(): e.value as String,
      };
    } catch (_) {
      return {};
    }
  }

  void setXprsConversationCallsigns(String profileId, Map<String, String> m) =>
      _prefs.setString('xprs.convoCall.$profileId', jsonEncode(m));

  /// Per archiver, the poll interval it has earned (ms), and when it last had
  /// something new to give us.
  ///
  /// Persisted for the same reason the watermarks are: a cadence that lives
  /// only in memory resets to "ask everybody now" on every restart, so a
  /// crash-looping app walks straight through a station's hourly budget
  /// (section 31.2) with nothing local to stop it.
  Map<String, int> get xprsCatchupIntervals => _intMap('xprs.catchupIntervals');
  Map<String, int> get xprsCatchupNews => _intMap('xprs.catchupNews');

  void setXprsCatchupInterval(String archiver, int ms) =>
      _putCapped('xprs.catchupIntervals', archiver, ms);

  void setXprsCatchupNews(String archiver, int atMs) =>
      _putCapped('xprs.catchupNews', archiver, atMs);

  /// When each archive last answered an ask of ours at all, news or none
  /// (ms): who to ask first after a start.
  Map<String, int> get xprsArchiveAnswered =>
      _intMap('xprs.archiveAnswered');
  void setXprsArchiveAnswered(String archiver, int atMs) =>
      _putCapped('xprs.archiveAnswered', archiver, atMs);

  Map<String, int> _intMap(String key) {
    final raw = _prefs.getString(key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      return {
        for (final e in m.entries)
          if (e.value is int) e.key.toString(): e.value as int,
      };
    } catch (_) {
      return {};
    }
  }

  /// Same 32-entry cap as the watermarks, evicting the smallest value first:
  /// for an interval map that is the fastest-polled entry, which is the one we
  /// can most afford to forget (it goes back to the polite default), and for
  /// the news map it is the stalest.
  void _putCapped(String key, String archiver, int value) {
    final m = _intMap(key);
    m[archiver] = value;
    while (m.length > 32) {
      var lowestKey = m.keys.first;
      var lowest = m[lowestKey]!;
      for (final e in m.entries) {
        if (e.value < lowest) {
          lowest = e.value;
          lowestKey = e.key;
        }
      }
      m.remove(lowestKey);
    }
    _prefs.setString(key, jsonEncode(m));
  }

  // Stated by the user (-1 = not stated; we then use what we can see, and we
  // never guess "solar" for anybody).
  int get nodePower => _prefs.getInt('node.power') ?? -1;
  set nodePower(int v) => _prefs.setInt('node.power', v);

  int get nodeUplink => _prefs.getInt('node.uplink') ?? -1;
  set nodeUplink(int v) => _prefs.setInt('node.uplink', v);

  // What keeps this station going, as XPRS words (XPRS.md 13.0.4): read by
  // `xprsConditions` for every announcement. Null = never stated, so the
  // default applies (grid; a phone's battery; the uplink we can see, which
  // keeps following the network until the owner picks one).
  String? get nodeSource => _prefs.getString('node.source');
  set nodeSource(String? v) => _str('node.source', v);
  String? get nodeBackup => _prefs.getString('node.backup');
  set nodeBackup(String? v) => _str('node.backup', v);
  String? get nodeUplinkWord => _prefs.getString('node.uplinkWord');
  set nodeUplinkWord(String? v) => _str('node.uplinkWord', v);
  /// The plan stated for one kind of uplink, so a phone that moves between
  /// Wi-Fi and its mobile plan says the right one on each (null = the
  /// default for that kind).
  String? nodePlanFor(String uplink) => _prefs.getString('node.plan.$uplink');
  void setNodePlanFor(String uplink, String? v) => _str('node.plan.$uplink', v);
  void _str(String k, String? v) =>
      v == null ? _prefs.remove(k) : _prefs.setString(k, v);

  int get nodeAutonomyHours => _prefs.getInt('node.autonomyHours') ?? 0;
  set nodeAutonomyHours(int v) => _prefs.setInt('node.autonomyHours', v);

  // A COARSE geohash of the region this device serves. Empty by default and it
  // stays that way unless the owner opts in: a phone in a pocket has no business
  // advertising where it sleeps. This is for infrastructure that WANTS to be
  // found — the gateway on the hill, the box on the community centre roof.
  String get nodeGeohash => _prefs.getString('node.geohash') ?? '';
  set nodeGeohash(String v) => _prefs.setString('node.geohash', v);

  // Whether this station's position goes out with its beacon (XPRS.md 15.1,
  // 15.6), and how coarsely: the owner's
  // range in metres, 100 km unless they chose finer; the digits past it
  // travel hidden for whoever holds [positionCode] (xprs_shared_position.dart).
  // Off by default here; a phone turns it on once (the app's boot), a server
  // and a desktop stay off until their owner says. [positionFixed] is
  // "lat,lon" for a station with no GPS (a desktop, a server, the box on the
  // roof); a GPS fix, when there is one, wins.
  /// The packet types each wapp follows (`hal_xprs_follow_kind`), as
  /// `{"<wapp>":["event",...]}`. Per wapp, so one wapp stopping does not
  /// stop another's; the archive and the catch-up read the union.
  Map<String, List<String>> get xprsFollowedKindsByWapp {
    try {
      final m = jsonDecode(_prefs.getString('xprs.followedKinds') ?? '{}') as Map;
      return {
        for (final e in m.entries)
          e.key.toString(): [for (final k in (e.value as List)) k.toString()]
      };
    } catch (_) {
      return {};
    }
  }

  set xprsFollowedKindsByWapp(Map<String, List<String>> v) =>
      _prefs.setString('xprs.followedKinds', jsonEncode(v));

  Set<String> get xprsFollowedKinds =>
      {for (final l in xprsFollowedKindsByWapp.values) ...l};

  bool get positionShare => _prefs.getBool('position.share') ?? false;
  set positionShare(bool v) => _prefs.setBool('position.share', v);
  /// Whether the owner has ever chosen: a host that shares by default (a
  /// phone) turns sharing on once, and says so, only while this is false.
  bool get positionShareChosen => _prefs.containsKey('position.share');
  int get positionRadiusM => _prefs.getInt('position.radiusM') ?? 100000;
  set positionRadiusM(int v) => _prefs.setInt('position.radiusM', v);

  /// The code that opens the hidden digits of this station's position
  /// (XPRS.md 6.2.1), given by its owner to whom they like. Made on first
  /// use; the owner may write their own, and an empty one makes a new one.
  String get positionCode {
    final c = _prefs.getString('position.code') ?? '';
    if (c.isNotEmpty) return c;
    final made = xprsNewPosCode();
    _prefs.setString('position.code', made);
    return made;
  }

  set positionCode(String v) => _prefs.setString('position.code', v.trim());
  String get positionFixed => _prefs.getString('position.fixed') ?? '';
  set positionFixed(String v) => _prefs.setString('position.fixed', v);

  /// The last GPS fix, "lat,lon", and when it was taken (ms since epoch):
  /// kept so a restart (an update, a reboot, Android ending the process)
  /// still says where the station is before the next fix. On this device
  /// only; what is aired is the owner's range of it (xprs_shared_position).
  String get positionLastFix => _prefs.getString('position.lastFix') ?? '';
  int get positionLastFixMs => _prefs.getInt('position.lastFixMs') ?? 0;
  void setPositionLastFix(String latLon, int ms) {
    _prefs.setString('position.lastFix', latLon);
    _prefs.setInt('position.lastFixMs', ms);
  }

  // One entry per antenna: link, range in km, the frequency it LISTENS on, the
  // mode, and when (the schedule grammar). A machine with a LoRa hat and a VHF
  // rig has two very different footprints, and one number would lie about both.
  String get nodeRadios => _prefs.getString('node.radios') ?? '';
  set nodeRadios(String v) => _prefs.setString('node.radios', v);

  // The role used to be called "indexer" (renamed 2026-11-06: an archiver
  // indexes, but what it does for others is archive). Installs that chose a
  // value under the old keys keep it: copy once, then the old keys are gone.
  Future<void> _migrateArchiverKeys() async {
    const moves = {
      'indexer.volunteer': 'archiver.volunteer',
      'indexer.queryRing': 'archiver.queryRing',
      'indexer.topics': 'archiver.topics',
    };
    for (final e in moves.entries) {
      if (!_prefs.containsKey(e.key)) continue;
      if (!_prefs.containsKey(e.value)) {
        // The store is typed: a list (queryRing, topics) or a word.
        List<String>? list;
        String? word;
        try {
          list = _prefs.getStringList(e.key);
        } catch (_) {}
        if (list == null) {
          try {
            word = _prefs.getString(e.key);
          } catch (_) {}
        }
        if (list != null) await _prefs.setStringList(e.value, list);
        if (word != null) await _prefs.setString(e.value, word);
      }
      await _prefs.remove(e.key);
    }
  }

  // Does the owner volunteer this device as an Archiver? 'off' | 'auto' (serve
  // when plugged in — the inferred default) | 'always'. Revoking must be as easy
  // as granting, or it was never really granted.
  String get archiverVolunteer =>
      _prefs.getString('archiver.volunteer') ?? 'auto';
  set archiverVolunteer(String v) => _prefs.setString('archiver.volunteer', v);

  // ── The Archiver (docs/NOSTR.md) ─────────────────────────────────────────
  //
  // An explicit, quota-bound offer to hold OTHER people's data. 0 GB = this
  // device has not volunteered, and holds nothing for anybody: silence is not
  // consent. The direct-link switches are the interesting half — a peer that
  // reached us over the LAN, Bluetooth or LoRa has no route to anywhere else,
  // and its data dies if we refuse it.
  int get archiveQuotaGb => _prefs.getInt('archive.quotaGb') ?? 0;
  set archiveQuotaGb(int v) => _prefs.setInt('archive.quotaGb', v);

  bool get archiveFollowed => _prefs.getBool('archive.followed') ?? true;
  set archiveFollowed(bool v) => _prefs.setBool('archive.followed', v);

  List<String> get archiveTopics =>
      _prefs.getStringList('archive.topics') ?? const [];
  set archiveTopics(List<String> v) =>
      _prefs.setStringList('archive.topics', v);

  bool get archiveFromLan => _prefs.getBool('archive.fromLan') ?? true;
  set archiveFromLan(bool v) => _prefs.setBool('archive.fromLan', v);

  bool get archiveFromBluetooth =>
      _prefs.getBool('archive.fromBluetooth') ?? true;
  set archiveFromBluetooth(bool v) =>
      _prefs.setBool('archive.fromBluetooth', v);

  bool get archiveFromRadio => _prefs.getBool('archive.fromRadio') ?? true;
  set archiveFromRadio(bool v) => _prefs.setBool('archive.fromRadio', v);

  bool get archiveFromWifiDirect =>
      _prefs.getBool('archive.fromWifiDirect') ?? true;
  set archiveFromWifiDirect(bool v) =>
      _prefs.setBool('archive.fromWifiDirect', v);

  bool get archiveMirrorSmall => _prefs.getBool('archive.mirrorSmall') ?? true;
  set archiveMirrorSmall(bool v) => _prefs.setBool('archive.mirrorSmall', v);

  // The Archiver dashboard's requests-per-hour ring (RateRing.encode()). A
  // dashboard that resets to zero on every restart teaches the owner nothing.
  String get archiverQueryRing => _prefs.getString('archiver.queryRing') ?? '';
  set archiverQueryRing(String v) => _prefs.setString('archiver.queryRing', v);

  // The Archiver dashboard's 48-hour graphs: requests served and bytes served,
  // one bucket per hour (RateRing.encode()). Persisted, because a graph that
  // resets on every app start shows nothing worth looking at.
  String get archiveReqRing => _prefs.getString('archive.reqRing') ?? '';
  set archiveReqRing(String v) => _prefs.setString('archive.reqRing', v);

  String get archiveBwRing => _prefs.getString('archive.bwRing') ?? '';
  set archiveBwRing(String v) => _prefs.setString('archive.bwRing', v);

  // Topics this archiver volunteers for ("what I'm comfortable indexing").
  // Empty = wide when the hardware allows it: index everything heard.
  List<String> get archiverTopics =>
      _prefs.getStringList('archiver.topics') ?? const [];
  set archiverTopics(List<String> v) =>
      _prefs.setStringList('archiver.topics', v);

  // One cursor per archiver we sync pointers with: (epoch, seq). Eight bytes and
  // a name, persisted — because the whole reason the cursor is a POSITION and
  // not a time is that a node with no clock can still resume after a reboot.
  String get pointerCursors => _prefs.getString('dht.pointerCursors') ?? '';
  set pointerCursors(String v) => _prefs.setString('dht.pointerCursors', v);

  // Reticulum first, the internet second. A media fetch over HTTPS hands a
  // server your IP and exactly what you are reading; a mesh fetch hands it a
  // destination hash. The mesh is always tried first — this switch decides
  // whether we are allowed to fall back at all when the mesh does not have it.
  // A device that must never touch the internet turns it off.
  bool get internetMediaFallback =>
      _prefs.getBool('media.internetFallback') ?? true;
  set internetMediaFallback(bool v) =>
      _prefs.setBool('media.internetFallback', v);

  // When the user last looked at the social feed. Everything a followed account
  // posted after this is "new" on the launcher's status bar — the only honest
  // definition of new, and the reason the number goes down when you read it.
  int get socialLastSeenMs => _prefs.getInt('social.lastSeenMs') ?? 0;
  set socialLastSeenMs(int v) => _prefs.setInt('social.lastSeenMs', v);

  // Whole-node hosting ceiling (everything we store for others), in GB.
  // Bounds MEDIA in practice: the eviction planner is fed the hosted-blob
  // inventory, so text notes are never candidates. At the old 100 GB default it
  // never evicted anything and the quota was decorative.
  int get hostCeilingGb => _prefs.getInt('host.ceilingGb') ?? 10;
  set hostCeilingGb(int v) => _prefs.setInt('host.ceilingGb', v < 0 ? 0 : v);

  // Strangers' (non-followed) slice of the ceiling, in GB. Small on purpose:
  // the ceiling is mostly there to hold the media of people you follow.
  int get hostStrangerSliceGb => _prefs.getInt('host.strangerSliceGb') ?? 2;
  set hostStrangerSliceGb(int v) =>
      _prefs.setInt('host.strangerSliceGb', v < 0 ? 0 : v);

  // Strangers' text-note count cap per month.
  int get hostStrangerNotesPerMonth =>
      _prefs.getInt('host.strangerNotesPerMonth') ?? 1000;
  set hostStrangerNotesPerMonth(int v) =>
      _prefs.setInt('host.strangerNotesPerMonth', v < 0 ? 0 : v);

  // Strangers' content is deletable after this age, in days (default 5 years).
  int get hostStrangerRetentionDays =>
      _prefs.getInt('host.strangerRetentionDays') ?? 1825;
  set hostStrangerRetentionDays(int v) =>
      _prefs.setInt('host.strangerRetentionDays', v < 0 ? 0 : v);

  // Per-wapp autostart: when on, the wapp runs as a background service
  // (started at boot) and keeps its engine ticking even while its UI page is
  // closed — e.g. Chat staying connected to BLE/APRS-IS to receive messages.
  /// Wapps that run in the background unless the person turned them off:
  /// those whose `manifest.json` says `"background": true` (a messenger that
  /// must receive with its page closed, a seeder, Check-in counting the time
  /// near stations). The host fills it from the installed manifests
  /// (BackgroundWappManager.refreshDeclared); the core names no wapp
  /// (architecture.md: a wapp declares, the host never compares its name).
  /// Keyed by folder name, as `wapp.autostart.<folder>` is.
  final Set<String> declaredBackground = {};
  bool getWappAutostart(String wappId) =>
      _prefs.getBool('wapp.autostart.$wappId') ??
      declaredBackground.contains(wappId);
  Future<void> setWappAutostart(String wappId, bool v) =>
      _prefs.setBool('wapp.autostart.$wappId', v);

  /// Move a wapp's autostart preference from [oldId] to [newId] (used once when a
  /// wapp folder is renamed, e.g. aprs -> chat). No-op if nothing was stored.
  Future<void> migrateWappAutostart(String oldId, String newId) async {
    final oldKey = 'wapp.autostart.$oldId';
    if (!_prefs.containsKey(oldKey)) return;
    final v = _prefs.getBool(oldKey) ?? false;
    await _prefs.setBool('wapp.autostart.$newId', v);
    await _prefs.remove(oldKey);
  }

  /// Ids of all wapps that should autostart (explicitly enabled, plus the ones
  /// whose manifest declares `"background": true`, unless the user turned
  /// them off).
  List<String> autostartWappIds() {
    const prefix = 'wapp.autostart.';
    final ids = _prefs
        .getKeys()
        .where((k) => k.startsWith(prefix) && (_prefs.getBool(k) ?? false))
        .map((k) => k.substring(prefix.length))
        .toSet();
    for (final id in declaredBackground) {
      if (_prefs.getBool('$prefix$id') ?? true) {
        ids.add(id);
      } else {
        ids.remove(id); // the user turned it off explicitly
      }
    }
    return ids.toList();
  }

  String get _activeProfileId =>
      ProfileService.instance.activeProfile?.id ?? '_no_profile';

  String _launchCountKey(String wappId) =>
      'launch.count.$_activeProfileId.$wappId';
  String _launchLastKey(String wappId) =>
      'launch.last.$_activeProfileId.$wappId';

  int getWappLaunchCount(String wappId) =>
      _prefs.getInt(_launchCountKey(wappId)) ?? 0;

  int getWappLastLaunch(String wappId) =>
      _prefs.getInt(_launchLastKey(wappId)) ?? 0;

  Future<void> incrementWappLaunch(String wappId) async {
    final count = getWappLaunchCount(wappId) + 1;
    await _prefs.setInt(_launchCountKey(wappId), count);
    await _prefs.setInt(
      _launchLastKey(wappId),
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  List<String> topLaunchedWapps(int n) {
    final pid = _activeProfileId;
    final prefix = 'launch.count.$pid.';
    final rows = <({String id, int count, int last})>[];
    for (final key in _prefs.getKeys()) {
      if (!key.startsWith(prefix)) continue;
      final id = key.substring(prefix.length);
      final count = _prefs.getInt(key) ?? 0;
      if (id.isEmpty || count <= 0) continue;
      rows.add((id: id, count: count, last: getWappLastLaunch(id)));
    }
    rows.sort((a, b) {
      final byCount = b.count.compareTo(a.count);
      if (byCount != 0) return byCount;
      return b.last.compareTo(a.last);
    });
    return rows.take(n).map((r) => r.id).toList(growable: false);
  }

  // ── Home-screen pins ────────────────────────────────────────────────────
  //
  // Two user-curated wapp slots on the launcher: the rectangular "module" bars
  // in the middle of the home screen, and the icon "dock" row in the collapsed
  // all-apps peek. Empty list = fall back to the most-used ranking above, so a
  // user who never pins anything still gets a useful home screen.

  String _homeModulesKey() => 'home.modules.$_activeProfileId';
  String _homeDockKey() => 'home.dock.$_activeProfileId';

  List<String> get homeModules =>
      _prefs.getStringList(_homeModulesKey()) ?? const [];

  List<String> get homeDock => _prefs.getStringList(_homeDockKey()) ?? const [];

  bool isPinnedToModules(String wappId) => homeModules.contains(wappId);

  bool isPinnedToDock(String wappId) => homeDock.contains(wappId);

  Future<void> setPinnedToModules(String wappId, bool pinned) =>
      _togglePin(_homeModulesKey(), wappId, pinned);

  Future<void> setPinnedToDock(String wappId, bool pinned) =>
      _togglePin(_homeDockKey(), wappId, pinned);

  // ── Wapps the launcher has already shown ────────────────────────────────
  //
  // `known` is every wapp id this profile has seen on the grid; `fresh` is the
  // subset installed since the user last looked and not yet opened. A wapp that
  // ships in an update lands in `fresh`, which is what puts it on the home
  // screen instead of leaving it to be discovered by accident.

  String _knownWappsKey() => 'launcher.known.$_activeProfileId';
  String _freshWappsKey() => 'launcher.new.$_activeProfileId';

  /// Null (not empty) when this profile has never been reconciled — the
  /// difference between "no wapps yet" and "everything installed is new".
  List<String>? get knownWapps => _prefs.getStringList(_knownWappsKey());

  List<String> get freshWapps =>
      _prefs.getStringList(_freshWappsKey()) ?? const [];

  Future<void> setKnownWapps(List<String> ids) =>
      _prefs.setStringList(_knownWappsKey(), ids);

  Future<void> setFreshWapps(List<String> ids) =>
      _prefs.setStringList(_freshWappsKey(), ids);

  Future<void> _togglePin(String key, String wappId, bool pinned) async {
    final list = List<String>.of(_prefs.getStringList(key) ?? const []);
    if (pinned) {
      if (list.contains(wappId)) return;
      list.add(wappId);
    } else {
      if (!list.remove(wappId)) return;
    }
    await _prefs.setStringList(key, list);
  }

  // Whether the Android BootReceiver should auto-start the background service
  // after a reboot. Written here (via shared_preferences) so it lands in the
  // same FlutterSharedPreferences store the native receiver reads — kept in sync
  // with "is any wapp marked autostart". Stored on disk as
  // "flutter.autoStartOnBoot".
  bool get autoStartOnBoot => _prefs.getBool('autoStartOnBoot') ?? false;
  Future<void> setAutoStartOnBoot(bool v) =>
      _prefs.setBool('autoStartOnBoot', v);

  // Whether we've already shown the Android battery-optimization exemption
  // prompt (so we ask once rather than nagging every launch).
  bool get batteryExemptionAsked =>
      _prefs.getBool('battery.exemptionAsked') ?? false;
  Future<void> setBatteryExemptionAsked(bool v) =>
      _prefs.setBool('battery.exemptionAsked', v);

  // Last-known scalar field values (settings) for a wapp, as a JSON string, so
  // a background/headless engine can run with the user's configured settings
  // (callsign, server, radius, …) instead of bare defaults.
  String? getWappFields(String wappId) =>
      _prefs.getString('wapp.fields.$wappId');
  void setWappFields(String wappId, String json) =>
      _prefs.setString('wapp.fields.$wappId', json);

  // What the launcher listed at its last scan, per profile (JSON): drawn at
  // once on the next start while the scan runs again.
  String? launcherSnapshot(String profile) => _prefs.getString('launcher.snapshot.$profile');
  void setLauncherSnapshot(String profile, String json) =>
      _prefs.setString('launcher.snapshot.$profile', json);

  // Small per-wapp UI preferences (e.g. the Activity feed's All/Following/Saved
  // tab choice), keyed by wapp id so each wapp remembers its own.
  String? getWappUiPref(String wappId, String key) =>
      _prefs.getString('wapp.ui.$wappId.$key');
  void setWappUiPref(String wappId, String key, String value) =>
      _prefs.setString('wapp.ui.$wappId.$key', value);

  // First-run Android onboarding (permissions intro panel) shown + handled.
  bool get onboardingComplete => _prefs.getBool('onboarding.complete') ?? false;
  // Awaited so the flag is flushed before the app may be killed/restarted.
  Future<void> setOnboardingComplete(bool v) =>
      _prefs.setBool('onboarding.complete', v);

  // The set of refused permissions (sorted keys, comma-joined) whose home
  // banner the person dismissed; a different set shows it again.
  String get permissionsBannerDismissed =>
      _prefs.getString('permissions.banner.dismissed') ?? '';
  Future<void> setPermissionsBannerDismissed(String v) =>
      _prefs.setString('permissions.banner.dismissed', v);

  // The first-run tour of Status, Chat and Mesh (AppsIntroPage), shown once.
  bool get appsIntroSeen => _prefs.getBool('intro.apps.seen') ?? false;
  Future<void> setAppsIntroSeen(bool v) => _prefs.setBool('intro.apps.seen', v);

  /// Settings a deployment seeds into a wapp's own store (its KV) on first
  /// run: `wapp.kvDefaults` is JSON `{"<wapp>": {"<key>": "<value>"}}`, set in
  /// the shared preferences file. A key the wapp already has is left alone,
  /// so a person's own choice always wins. One way for every wapp (a store
  /// pointed at another catalog: `{"install": {"source": "<url>"}}`), instead
  /// of one preference per wapp and key (`wappStore.source` was the store's).
  Map<String, String> wappKvDefaults(String wapp) {
    final out = <String, String>{};
    try {
      final all = jsonDecode(_prefs.getString('wapp.kvDefaults') ?? '{}');
      final mine = all is Map ? all[wapp] : null;
      if (mine is Map) {
        for (final e in mine.entries) {
          final v = e.value?.toString() ?? '';
          if (v.isNotEmpty) out[e.key.toString()] = v;
        }
      }
    } catch (_) {}
    return out;
  }

  // Identity-backup passphrase. Empty (default) means the survives-uninstall
  // identity backup is written in plaintext; non-empty means it is AES-encrypted
  // with this passphrase. Stored app-private (wiped on uninstall) so auto-backup
  // can encrypt silently; the user must re-enter it to restore on a fresh install.
  String get identityBackupPassphrase =>
      _prefs.getString('identityBackup.passphrase') ?? '';
  set identityBackupPassphrase(String v) {
    if (v.isEmpty) {
      _prefs.remove('identityBackup.passphrase');
    } else {
      _prefs.setString('identityBackup.passphrase', v);
    }
  }

  // Wapp data directory — root folder for per-wapp user data
  String? get wappDataDir => _prefs.getString('wapp.dataDir');
  set wappDataDir(String? v) {
    if (v == null) {
      _prefs.remove('wapp.dataDir');
    } else {
      _prefs.setString('wapp.dataDir', v);
    }
  }

  // Widget provider preferences — when multiple wapps advertise the
  // same widgetId, this tells the [WidgetBroker] which provider to
  // prefer. Stored as one entry per widgetId keyed
  // `widget.provider.<widget-id>`. `null` means "no preference —
  // pick the first registered provider".
  String? getPreferredProvider(String widgetId) =>
      _prefs.getString('widget.provider.$widgetId');

  void setPreferredProvider(String widgetId, String? providerWappId) {
    final key = 'widget.provider.$widgetId';
    if (providerWappId == null || providerWappId.isEmpty) {
      _prefs.remove(key);
    } else {
      _prefs.setString(key, providerWappId);
    }
  }

  // ── Locale preference ────────────────────────────────────────────
  //
  // The active UI locale controls how wapps resolve their `@key`
  // translation sentinels. An empty / null value means "follow the
  // OS" — [activeLocale] returns [Platform.localeName] in that case
  // so callers don't have to special-case it.
  //
  // Stored as a short tag like `pt_PT`, `en_US`, `de_DE`, `pt`, `en`.
  // Resolving a wapp's language file tries the full tag, then the
  // language-only prefix, then `en`, then the literal source string.

  /// The raw preference value. Null means "auto" (follow the OS).
  String? get localePreference => _prefs.getString('locale');
  set localePreference(String? v) {
    if (v == null || v.isEmpty) {
      _prefs.remove('locale');
    } else {
      _prefs.setString('locale', v);
    }
  }

  /// The effective active locale. Returns the stored preference
  /// when set, otherwise the OS locale (via the platform abstraction),
  /// with a final fallback to `en` so the rest of the app never
  /// sees an empty string.
  String activeLocale() {
    final stored = localePreference;
    if (stored != null && stored.isNotEmpty) return stored;
    return platform.currentLocale();
  }

  /// Language-only portion of [activeLocale] — `pt_PT` → `pt`,
  /// `pt` → `pt`. Used by the fallback chain so a wapp that only
  /// ships `lang/pt.json` still matches `pt_BR` users.
  String activeLanguageCode() {
    final full = activeLocale();
    final sep = full.contains('_')
        ? full.indexOf('_')
        : full.contains('-')
        ? full.indexOf('-')
        : -1;
    return sep < 0 ? full.toLowerCase() : full.substring(0, sep).toLowerCase();
  }

  // ── Reticulum (RNS) auto-start ───────────────────────────────────
  //
  // The node is always-on by default: it auto-starts at boot and stays
  // running so folder sharing/discovery and file transfer work without a
  // manual step. The bootstrap is a public Reticulum testnet TCP hub the
  // device connects to as a client; override host/port to point at your own.
  bool get rnsAutoStart => _prefs.getBool('rns.autoStart') ?? true;
  set rnsAutoStart(bool v) => _prefs.setBool('rns.autoStart', v);

  // The power profile (PowerState.profile, docs/performance.md 8.20):
  //   auto     — a station while plugged in, a normal app on battery
  //   station  — always a station (the user's always-on machine, or a phone
  //              whose owner wants it so whatever the charger says)
  //   normal   — never a station, plugged in or not
  String get powerProfile => _prefs.getString('power.profile') ?? 'auto';
  set powerProfile(String v) => _prefs.setString('power.profile', v);

  String get rnsBootstrapHost =>
      _prefs.getString('rns.bootstrapHost') ?? 'rns.wisco.network';
  /// destHex|callsign pairs the core has heard announce. Persisted because the
  /// peer a carrier is FOR is the one that stopped announcing: resolving its
  /// name only from live traffic makes store-and-forward useless exactly when
  /// it is needed. See MeshCourier.
  List<String> get lxmfDirectory =>
      _prefs.getStringList('rns.lxmfDirectory') ?? const [];
  set lxmfDirectory(List<String> v) =>
      _prefs.setStringList('rns.lxmfDirectory', v);

  set rnsBootstrapHost(String v) => _prefs.setString('rns.bootstrapHost', v);

  int get rnsBootstrapPort => _prefs.getInt('rns.bootstrapPort') ?? 4242;
  set rnsBootstrapPort(int v) => _prefs.setInt('rns.bootstrapPort', v);

  /// Auto-download referenced media (images) up to this many MB; larger files
  /// show a size + "tap to download" instead. 0 = always require a tap.
  int get mediaAutoMaxMb => _prefs.getInt('media.autoMaxMb') ?? 10;
  set mediaAutoMaxMb(int v) => _prefs.setInt('media.autoMaxMb', v < 0 ? 0 : v);

  /// Editable, ordered list of Reticulum TCP bootstrap hubs ("host:port"). The
  /// node tries each in turn until one answers with real Reticulum traffic. The
  /// defaults are public testnet hubs; users can edit the list in Settings.
  // Community TCP hubs (TCPClientInterface, port 4242), ordered by measured
  // round-trip from a domestic line and re-checked 2026-08-17: each one below
  // answered and delivered real HDLC-framed Reticulum traffic, with announces
  // whose Ed25519 signatures verify.
  //
  // rns.beleth.net was FIRST in this list and does not answer at all — the
  // connection times out — so every node that took the default was dialling a
  // dead address before it ever reached a live one. The old
  // *.connect.reticulum.network testnet is decommissioned (NXDOMAIN) and
  // betweentheborders is a web server; both remain excluded.
  //
  // hub1.xprs.dev comes first (2026-12-08): XPRS's own hub (station X3N5K5,
  // CNAME to x3n5k5.xprs.dev), with more hubN in other regions to follow.
  // It holds uplinks to the community hubs below, so a node on it and one on
  // them (older versions start there) still reach each other one hop apart;
  // when it is down, nodes fall back to the community hubs. A hub's own
  // server sets `hubs:` in its config, or it would dial itself.
  static const List<String> _defaultRnsServers = [
    'hub1.xprs.dev:4242',
    'rns.wisco.network:4242',    // 113 ms
    'sydney.reticulum.au:4242',  // 287 ms
    // Re-checked 2026-10-15 with two fresh reference clients (Python RNS
    // 1.5.7 + LXMF) on each hub: on wisco and sydney each found the other in
    // about a minute (two hops) and raw packets and LXMF both arrived 3 of 3.
    // On the two below neither client ever got a path to the other, LXMF
    // included, so they stay only as last resorts.
    //
    // use.inertia.chat is also alpha software and unstable: measured on two
    // phones its uplink went silent and reconnected repeatedly, and LXMF
    // delivery through it kept dropping ("path ... dropped after failure:
    // lxmf delivery").
    'rns.birdsnet.com.br:4242',  // 225 ms, no paths between clients
    'use.inertia.chat:4242',     // 285 ms, unstable, no paths between clients
  ];

  /// Blossom servers (media over the internet: images in the feed come FROM
  /// these, anything shared goes TO them). Empty = the shipped defaults.
  List<String> get blossomServers =>
      _prefs.getStringList('nostr.blossomServers') ?? const [];

  set blossomServers(List<String> v) {
    // ignore: discarded_futures
    _prefs.setStringList('nostr.blossomServers', v);
  }

  /// NOSTR, as a whole: the relay engine on its own isolate, the inbound
  /// relay server, the one-shot relay fetches. RETIRED, 2026-08-30 -- the
  /// app no longer uses it, and it was the only thing on this device with
  /// standing connections to the public internet: five relays, cycled
  /// every 45 s of silence, all day. Off, nothing NOSTR opens a socket. The
  /// code stays; this is the one switch that brings it back.
  bool get nostrEnabled => _prefs.getBool('nostr.enabled') ?? false;
  set nostrEnabled(bool v) => _prefs.setBool('nostr.enabled', v);

  /// Serve the device's NOSTR relay over WebSocket (NostrWsServer). Binds
  /// 0.0.0.0, so a port-forwarded/public device becomes a public NOSTR relay
  /// (and answers mailto→npub conversion REQs). Default on; kind-4 DMs are
  /// never served over this socket.
  bool get nostrWsRelayEnabled => _prefs.getBool('nostr.wsRelay') ?? true;
  set nostrWsRelayEnabled(bool v) => _prefs.setBool('nostr.wsRelay', v);

  int get nostrWsRelayPort => _prefs.getInt('nostr.wsRelay.port') ?? 4848;
  set nostrWsRelayPort(int v) => _prefs.setInt('nostr.wsRelay.port', v);

  List<String> get rnsBootstrapServers {
    final v = _prefs.getStringList('rns.bootstrapServers');
    if (v == null || v.isEmpty) return List<String>.from(_defaultRnsServers);
    return v;
  }

  set rnsBootstrapServers(List<String> v) {
    final cleaned = [
      for (final s in v)
        if (s.trim().isNotEmpty) s.trim(),
    ];
    _prefs.setStringList('rns.bootstrapServers', cleaned);
  }
}
