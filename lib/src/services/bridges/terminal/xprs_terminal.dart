/*
 * XprsTerminal -- the terminal doors as their owner and their users see them
 * (app/docs/plan-ssh.md): what the Bridges page shows and changes, and both
 * ends of enrolment.
 *
 *   the owner   SSH and Telnet on this device on or off, their ports, who
 *               may log in
 *   the person  their own access: on with a password, or off. Their key,
 *               sealed under it here ([TerminalKeys.sealWithPassword]), goes to
 *               the archives they NAMED, never to a volunteer the app picked
 *               by itself; with none named that takes it, to the one behind
 *               xprs.chat. [sync] keeps that true when the list changes or an
 *               archive was away. It travels over a visit, the encrypted
 *               Reticulum link on which both ends proved their callsigns
 *   the archive [serve]: takes it, over such a link only, and carries the
 *               sessions of people who log in elsewhere (TerminalFar)
 *
 * Neither the password nor the opened key ever leaves the device that made
 * them, except that a password typed at a login is what that login is.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../../platform/key_value_store.dart';
import '../../../profile/device_identity.dart';
import '../../../profile/profile_service.dart';
import '../../log_service.dart';
import '../../mesh/mesh_service.dart';
import '../../reticulum/rns_service.dart';
import '../../../util/observable.dart';
import '../../preferences_service.dart';
import '../../station/station_api.dart';
import '../../station/station_visits.dart';
import '../../terminal/terminal_door.dart';
import '../../terminal/terminal_doors_io.dart';
import '../../terminal/terminal_keys.dart';
import '../../terminal/terminal_relay.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_archiver_access.dart';
import '../../xprs/xprs_presence.dart' show XprsKind, xprsKindOf;
import '../../xprs/xprs_primary.dart';
import '../../xprs/xprs_station_facts_io.dart';

/// Where a person's own access is kept: their profile storage, encrypted
/// with the profile. It holds their sealed key while an archive may still
/// need it.
class TerminalVault {
  const TerminalVault();
  static const String _file = 'terminal/access.json';

  Future<Map<String, dynamic>?> read(String call) async =>
      ProfileService.instance.activeProfileStorage()?.readJson(_file);

  Future<void> write(String call, Map<String, dynamic> m) async {
    final st = ProfileService.instance.activeProfileStorage();
    await st?.createDirectory('terminal');
    await st?.writeJson(_file, m);
  }
}

class XprsTerminal {
  XprsTerminal({
    TerminalDoors? doors,
    this.settings,
    this.person,
    this.device,
    this.visit,
    this.admits,
    this.owners,
    this.named,
    this.holders,
    this.vault = const TerminalVault(),
    Future<Map<String, dynamic>> Function(String nsec, String password)? seal,
  })  : doors = doors ?? TerminalDoors.instance,
        _seal = seal ?? TerminalKeys.sealWithPassword;

  static final XprsTerminal instance = XprsTerminal();

  /// Where `POST` enrols, on an archive.
  static const String apiPath = '/api/terminal';

  /// A phone may not open ports under 1024, and a server usually has its own
  /// OpenSSH on 22: a router maps the public 22 and 23 here.
  static const int defaultSshPort = 2222;
  static const int defaultTelnetPort = 2323;

  /// Where a person logs in: that server passes a login on to their archives.
  static const String host = 'xprs.chat';

  final TerminalDoors doors;
  final Future<Map<String, dynamic>> Function(String nsec, String password)
      _seal;

  // The defaults are the running core; tests give their own.
  final KeyValueStore? settings;
  final ({String call, String npub, String nsec})? Function()? person;
  final String Function()? device;
  final Future<StationVisit?> Function(String call)? visit;
  final bool Function(String call)? admits;
  final List<String> Function()? owners;

  /// The archives this person named, and the ones [call] said it leans on.
  final List<String> Function()? named;
  final List<String> Function(String call)? holders;
  final TerminalVault vault;

  /// Moves on every change a page shows.
  Observable<int> get revision => doors.revision;

  KeyValueStore? get _s => settings ?? PreferencesService.instanceSync?.store;

  // ---- the owner ----

  bool get sshOn => _s?.getBool('door.ssh.on') ?? false;
  bool get telnetOn => _s?.getBool('door.telnet.on') ?? false;
  int get sshPort => _s?.getInt('door.ssh.port') ?? defaultSshPort;
  int get telnetPort => _s?.getInt('door.telnet.port') ?? defaultTelnetPort;
  List<String> get allowed =>
      callsigns(_s?.getString('door.allow') ?? '') ?? const [];

  /// The callsigns in [text] (spaces, commas or lines between them), or null
  /// when one of them is no callsign.
  static List<String>? callsigns(String text) {
    final out = <String>[];
    for (final w in text.split(RegExp(r'[\s,;]+'))) {
      if (w.isEmpty) continue;
      final c = TerminalKeys.norm(w);
      if (!RegExp(r'^[A-Z0-9]{3,10}$').hasMatch(c)) return null;
      if (!out.contains(c)) out.add(c);
    }
    return out;
  }

  List<String> _owners() =>
      (owners ?? DeviceIdentity.instance.localOwners)();

  /// A server set up by its config is there for everybody ([configure]); a
  /// phone or a desktop only for its owner until they list others.
  bool _forAll = false;

  /// May [call] use a terminal here: the owner of the device always, others
  /// by the owner list and the archive own rule.
  bool mayEnter(String call) {
    final c = TerminalKeys.norm(call);
    if (c.isEmpty) return false;
    if (_owners().contains(c)) return true;
    final list = allowed;
    if (list.isEmpty ? !_forAll : !list.contains(c)) return false;
    return (admits ?? XprsArchiverAccess.instance.admits)(c);
  }

  String deviceCall() => (device ?? () => XprsArchive.instance.archiverName)();

  /// Open or close the doors to match the settings.
  Future<void> apply() => doors.apply(
        (ssh: sshOn ? sshPort : 0, telnet: telnetOn ? telnetPort : 0),
        _terminalDoor,
      );

  TerminalDoor _terminalDoor() => TerminalDoor(
      keys: doors.keys, host: deviceCall, allow: mayEnter,
      relay: () => _forAll ? _relay : null);

  /// Logins of people whose key is with another archive; a server only.
  late final TerminalRelay _relay = TerminalRelay(
    ask: _askRaw,
    archivesOf: (call) => _stations([
      ...(holders ?? XprsArchive.instance.holdersFor)(call),
      kXprsPrimaryCallsign,
    ]),
    noted: doors.keys.elsewhere,
    keyHexOf: (call) {
      final k = XprsArchive.instance.keyResolver?.call(call);
      return k == null ? null : HEX.encode(k);
    },
  );

  /// Sessions other stations carry here.
  late final TerminalFar _far = TerminalFar(_terminalDoor);

  /// Other stations only, each once.
  List<String> _stations(Iterable<String> l) => {
        for (final c in l.map(TerminalKeys.norm))
          if (c != deviceCall() && xprsKindOf(c) == XprsKind.station) c
      }.toList();

  int _publicSsh = 0;

  /// What the config of a server says, in place of the switches; 0 closes.
  /// [publicSsh] is the port people use from outside when the router maps
  /// another one here (22 to 2222); 0: the same.
  Future<void> configure(
      {required int ssh, required int telnet, int publicSsh = 0}) {
    _publicSsh = publicSsh;
    _forAll = true;
    _s?.setBool('door.ssh.on', ssh > 0);
    if (ssh > 0) _s?.setInt('door.ssh.port', ssh);
    _s?.setBool('door.telnet.on', telnet > 0);
    if (telnet > 0) _s?.setInt('door.telnet.port', telnet);
    return apply();
  }

  /// Where a terminal on the same network reaches this device.
  static Future<List<String>> localAddresses() async => [
        for (final i in await xprsNetAddressItems())
          if (RegExp(r'^ip=(?!cell)[^/]*/[^/]*/(\d+\.\d+\.\d+\.\d+)/')
                  .firstMatch(i)
              case final m?)
            m[1]!
      ];

  // ---- the person ----

  ({String call, String npub, String nsec})? _person() {
    if (person != null) return person!();
    final p = ProfileService.instance.activeProfile;
    if (p == null || p.nsec.isEmpty) return null;
    return (call: TerminalKeys.norm(p.wireCallsign), npub: p.npub, nsec: p.nsec);
  }

  /// The access of the person on this device as the vault holds it:
  /// `on`, `ts` (which password), `sealed`, and `at`, the archives that have
  /// it (and may still, until they confirmed it is gone) with their `ts`.
  Map<String, dynamic> _mine = const {};
  String _mineOf = '';

  Map<String, dynamic> _at(Map<String, dynamic> m) =>
      ((m['at'] as Map?) ?? const {}).cast<String, dynamic>();

  Future<Map<String, dynamic>> _load(String call) async {
    if (_mineOf == call) return _mine;
    final m = await vault.read(call) ?? _earlier(call);
    _mineOf = call;
    _mine = m;
    return m;
  }

  /// Until 2026-12-23 the settings listed the archives, with no sealed key.
  Map<String, dynamic> _earlier(String call) {
    try {
      final old = (jsonDecode(_s?.getString('door.mine') ?? '{}') as Map)[call];
      if (old is Map) {
        final at = <String, dynamic>{for (final k in old.keys) '$k': {'ts': 0}};
        // Only on this device: there is no key here to give an archive, so it
        // is off until a password is chosen.
        return {'on': at.keys.any((k) => k != deviceCall()), 'at': at};
      }
    } catch (_) {}
    return {'on': false, 'at': <String, dynamic>{}};
  }

  Future<void> _save(String call, Map<String, dynamic> m) async {
    await vault.write(call, m);
    _mineOf = call;
    _mine = m;
    revision.value++;
  }

  /// For tests: the rounds asked for are over.
  Future<void> get settled => _syncing;

  /// Why an archive has not taken it, for this run: `away` or `refused`.
  final Map<String, String> _why = {};

  List<String> _named() => _stations((named ?? _chosen)());

  /// The archives the person named themselves. A volunteer the app adopted is
  /// nobody's choice and never gets a key, locked or not.
  static List<String> _chosen() {
    final p = PreferencesService.instanceSync;
    if (p == null) return const [];
    final adopted = p.xprsArchiversAdopted.toSet();
    return [
      for (final c in p.xprsArchivers)
        if (!adopted.contains(c.trim().toUpperCase())) c,
    ];
  }

  Future<void> _syncing = Future.value();
  bool _syncAsked = false;

  /// Bring the archives in step with what the person chose: the ones they
  /// named have the locked key, any other gives it up. Told when a way out
  /// came up, the list of archives changed, or an archive was heard
  /// ([listen]); never on a clock.
  Future<void> sync() {
    if (_syncAsked) return _syncing; // one waiting is enough
    _syncAsked = true;
    return _syncing = _syncing.then((_) {
      _syncAsked = false;
      _working = true;
      return _sync();
    }).catchError((Object e) {
      LogService.instance.add('terminal: access not in step: $e');
    }).whenComplete(() {
      _working = false;
      _again();
      revision.value++;
    });
  }

  /// An archive that was heard but gave no link tells nobody when it could:
  /// it is tried again after [retryFirst], then after twice as long each
  /// time, up to [retryMost]. Only while one is waited for; nothing runs
  /// otherwise.
  Duration retryFirst = const Duration(minutes: 1);
  static const Duration retryMost = Duration(hours: 1);
  Timer? _retry;
  Duration? _pause;

  void _again() {
    _retry?.cancel();
    _retry = null;
    if (!_why.containsValue('away')) {
      _pause = null;
      return;
    }
    final p = _pause == null ? retryFirst : _pause! * 2;
    _pause = p > retryMost ? retryMost : p;
    _retry = Timer(_pause!, () => unawaited(sync()));
  }

  /// A round is going on; a page says so until it is over.
  bool _working = false;

  Future<void> _sync() async {
    final p = _person();
    if (p == null) return;
    var m = await _load(p.call);
    if (m['asked'] != true) m = await _findMine(p.call, m);
    final sealed = m['sealed'], ts = m['ts'];
    final on = m['on'] == true;
    // Set up before 2026-12-23, or never: nothing here to hand out.
    if (on && (sealed is! Map || ts is! int)) return;
    final want = <String>[];
    if (on) {
      Future<bool> give(String a) =>
          _give(p, a, (sealed as Map).cast<String, dynamic>(), ts as int);
      // This device first: it answers at once.
      final here = (sshOn || telnetOn) && await give(deviceCall());
      for (final a in _named()) {
        if (await give(a)) want.add(a);
      }
      // Nobody the person named offers terminals: the archive behind
      // [host] does. One that is only away is waited for.
      if (want.isEmpty) {
        final a = kXprsPrimaryCallsign;
        if (a != deviceCall() && await give(a)) want.add(a);
      }
      if (here) want.add(deviceCall());
    }
    await _tellHost(p);
    for (final a in _at(_mine).keys.toList()) {
      if (!want.contains(a)) await _take(p, a);
    }
  }

  /// A profile new on this device (restored, or on a second one) may have
  /// access set up from elsewhere: ask, so the switch never says off while an
  /// archive still has the key. Asked until every one of them answered.
  Future<Map<String, dynamic>> _findMine(
      String call, Map<String, dynamic> m) async {
    var asked = true;
    final at = {..._at(m)};
    for (final a in _stations([..._named(), kXprsPrimaryCallsign])) {
      if (at.containsKey(a)) continue;
      final r = await _askRaw(a, {'action': 'has', 'callsign': call});
      if (r?.$1 == 200) {
        at[a] = {'ts': 0};
      } else if (r?.$1 != 404) {
        asked = false;
      }
    }
    // The person switched it meanwhile: their word stands.
    final now = _mine;
    final next = {
      ...now,
      'on': now['on'] == true || (identical(now, m) && at.isNotEmpty),
      'at': {...at, ..._at(now)},
      if (asked) 'asked': true,
    };
    if (asked || at.length != _at(now).length) await _save(call, next);
    return next;
  }

  /// Hand the locked key to [archive] unless it has it. False when it does
  /// not take it; true also while it is only away.
  Future<bool> _give(
      ({String call, String npub, String nsec}) p,
      String archive,
      Map<String, dynamic> sealed,
      int ts) async {
    // Telnet on this device: its owner opened that door for themselves.
    final telnet = archive == deviceCall() ? telnetOn : null;
    final has = _at(_mine)[archive] as Map?;
    if (has?['ts'] == ts && (has?['telnet'] ?? telnet) == telnet) return true;
    final grant = TerminalGrant.make(p.call, p.npub, p.nsec, archive, ts);
    final row = <String, dynamic>{'ts': ts, if (telnet != null) 'telnet': telnet};
    if (archive == deviceCall()) {
      await doors.ready();
      if (!doors.keys
          .enrol(p.call, p.npub, sealed, telnet: telnet, grant: grant)) {
        return false;
      }
    } else {
      final (why, r) =
          await _ask(archive, {'action': 'enrol', 'sealed': sealed, 'grant': grant});
      if (r == null) {
        _why[archive] = why;
        revision.value++;
        return why == 'away';
      }
      row['fingerprint'] = '${r['fingerprint'] ?? ''}';
    }
    _why.remove(archive);
    // Beside what the person changed meanwhile; the next round sees to that.
    await _save(p.call, {
      ..._mine,
      'at': {..._at(_mine), archive: row}
    });
    return true;
  }

  /// The archives [host] should send logins of this person to: the ones that
  /// have the present password, without the one behind it and this device.
  Map<String, dynamic> _elsewhere() => {
        if (_mine['on'] == true && _mine['ts'] is int)
          for (final e in _at(_mine).entries)
            if (e.key != deviceCall() &&
                e.key != kXprsPrimaryCallsign &&
                (e.value as Map)['ts'] == _mine['ts'])
              e.key: e.value,
      };

  static String _saidOf(Map<String, dynamic> at, Object? ts) =>
      at.isEmpty ? '' : '$ts ${(at.keys.toList()..sort()).join(',')}';

  bool get _hostKnows =>
      '${_mine['told'] ?? ''}' == _saidOf(_elsewhere(), _mine['ts']);

  /// Tell the server behind [host] where that is: grants, no key.
  Future<void> _tellHost(
      ({String call, String npub, String nsec}) p) async {
    const to = kXprsPrimaryCallsign;
    if (_hostKnows || to == deviceCall()) return;
    final at = _elsewhere();
    final said = _saidOf(at, _mine['ts']);
    final (why, r) = await _ask(to, {
      'action': 'at',
      'at': {
        for (final a in at.keys)
          a: TerminalGrant.make(p.call, p.npub, p.nsec, a, _mine['ts'] as int),
      },
    });
    if (r == null) {
      _why[to] = why;
      return;
    }
    _why.remove(to);
    await _save(p.call, {..._mine, 'told': said});
  }

  /// Have [archive] delete it; it stays listed until it confirmed.
  Future<void> _take(
      ({String call, String npub, String nsec}) p, String archive) async {
    if (archive == deviceCall()) {
      await doors.ready();
      doors.keys.forget(p.call);
    } else {
      final (why, r) = await _ask(archive, {'action': 'forget'});
      if (r == null) {
        _why[archive] = why;
        revision.value++;
        return;
      }
    }
    _why.remove(archive);
    await _save(p.call, {..._mine, 'at': {..._at(_mine)}..remove(archive)});
  }

  /// An archive we wait for had no address the last time and has one now: a
  /// beacon or a path answer gives one too, and says no name with it.
  bool _addressCame() => _why.entries.any((e) =>
      e.value == 'away' &&
      StationVisits.instance.faultOf(e.key) == 'unknown' &&
      RnsService.instance.stationRequests(e.key) != null);

  bool _listening = false;

  /// Keep the archives in step from now on. The host calls it once.
  void listen() {
    if (_listening) return;
    _listening = true;
    RnsService.instance.uplinkUps.listen((_) => unawaited(sync()));
    MeshService.instance.archiversChanged.listen((_) => unawaited(sync()));
    RnsService.instance.peerLearned.listen((c) {
      if (_why[TerminalKeys.norm(c)] == 'away' || _addressCame()) {
        unawaited(sync());
      }
    });
    ProfileService.instance.activeProfileNotifier
        .addListener(() => unawaited(sync()));
    unawaited(sync());
  }

  Map<String, dynamic> state() {
    final p = _person();
    final m = p == null || p.call != _mineOf ? const <String, dynamic>{} : _mine;
    final at = _at(m);
    final far = [for (final a in at.keys) if (a != deviceCall()) a];
    return {
      'device': deviceCall(),
      'callsign': p?.call ?? '',
      'ssh': {
        'on': sshOn,
        'port': sshPort,
        'open': doors.sshPort,
        'error': doors.sshError,
        'fingerprint': doors.sshFingerprint,
      },
      'telnet': {
        'on': telnetOn,
        'port': telnetPort,
        'open': doors.telnetPort,
        'error': doors.telnetError,
      },
      'allow': allowed,
      'me': {
        'on': m['on'] == true,
        'host': host,
        'working': _working || _syncAsked,
        // Through [host], one archive with the present password is enough;
        // this device having it opens only its own door.
        'ready':
            far.any((a) => (at[a] as Map)['ts'] == (m['ts'] ?? 0)) && _hostKnows,
        'archives': far,
        'waiting': [
          for (final e in _why.entries)
            if (e.value == 'away') e.key
        ],
        'fingerprint':
            '${(at[kXprsPrimaryCallsign] as Map?)?['fingerprint'] ?? ''}',
      },
    };
  }

  // ---- acts ----

  /// One act of the page. Null when done, else why.
  Future<String?> act(Map<String, dynamic> b) async {
    switch (b['action']) {
      case 'terminal.ssh':
        return _door('ssh', b, sshPort, telnetOn ? telnetPort : 0);
      case 'terminal.telnet':
        return _door('telnet', b, telnetPort, sshOn ? sshPort : 0);
      case 'terminal.allow':
        final l = callsigns('${b['callsigns'] ?? ''}');
        if (l == null) return 'not a callsign';
        _s?.setString('door.allow', l.join(','));
        revision.value++;
        return null;
      case 'terminal.me':
        return _me(b['on'] == true, '${b['password'] ?? ''}');
      case 'terminal.lift':
        return _lift();
    }
    return 'unknown act';
  }

  Future<String?> _door(
      String name, Map<String, dynamic> b, int port, int other) async {
    var p = port;
    if (b.containsKey('port')) {
      p = int.tryParse('${b['port']}'.trim()) ?? 0;
      // Under 1024 a phone may not listen at all, and a desktop only as root.
      if (p < 1024 || p > 65535) return 'a port from 1024 to 65535';
    }
    if (p == other) return 'SSH and Telnet need different ports';
    if (b.containsKey('port')) _s?.setInt('door.$name.port', p);
    if (b.containsKey('on')) _s?.setBool('door.$name.on', b['on'] == true);
    await apply();
    // An open door here takes the password of its owner, a closed one forgets.
    unawaited(sync());
    return name == 'ssh'
        ? (doors.sshError.isEmpty ? null : doors.sshError)
        : (doors.telnetError.isEmpty ? null : doors.telnetError);
  }

  /// The person's own access, on with [password] or off.
  Future<String?> _me(bool on, String password) async {
    final p = _person();
    if (p == null) return 'the profile is locked or has no key';
    if (on && !TerminalKeys.passwordShaped(password)) {
      return 'the password is ${TerminalKeys.passwordMin} to '
          '${TerminalKeys.passwordMax} plain letters, digits and symbols';
    }
    final sealed = on ? await _seal(p.nsec, password) : null;
    final before = await _load(p.call);
    _why.clear();
    _pause = null;
    await _save(p.call, {
      'on': on,
      if (on) 'ts': DateTime.now().millisecondsSinceEpoch,
      if (on) 'sealed': sealed,
      if (before['asked'] == true) 'asked': true,
      if (before['told'] != null) 'told': before['told'],
      'at': _at(before),
    });
    // The archives take their time; [state] says how far it is.
    unawaited(sync());
    return null;
  }

  Future<String?> _lift() async {
    final p = _person();
    if (p == null) return 'the profile is locked or has no key';
    var why = 'away';
    for (final a in _at(await _load(p.call)).keys) {
      if (a == deviceCall()) {
        await doors.ready();
        doors.keys.lift(p.call);
        why = '';
      } else if ((await _ask(a, {'action': 'lift'})).$2 != null) {
        why = '';
      }
    }
    return why.isEmpty ? null : 'your archive could not be reached';
  }

  /// Ask [archive] something it answers with 200; else why not: `away`
  /// (ask again later) or `refused`.
  Future<(String, Map<String, dynamic>?)> _ask(
      String archive, Map<String, dynamic> body) async {
    final r = await _askRaw(archive, body);
    if (r == null) return ('away', null);
    if (r.$1 == 200) return ('', r.$2);
    LogService.instance.add(
        'terminal: $archive answers ${body['action']} with ${r.$1}: ${r.$2['error']}');
    // Too fast, or it does not know our key yet: both pass.
    return (r.$1 == 429 || r.$1 == 409 ? 'away' : 'refused', null);
  }

  /// Ask [archive], proven and by our proven key; null: no answer. A link
  /// kept from before may have died with a restart at the far end: no answer
  /// on the first one is tried again on a fresh one, except for a password,
  /// which is one guess and stays one.
  Future<(int, Map<String, dynamic>)?> _askRaw(
      String archive, Map<String, dynamic> body) async {
    for (var i = 0; i < 2; i++) {
      final v = await (visit ?? StationVisits.instance.to)(archive);
      if (v == null) return null;
      final session = await v.session();
      if (session == null) continue;
      final r = await v.call(
          'POST',
          apiPath,
          const {},
          Uint8List.fromList(
              utf8.encode(jsonEncode({...body, 'session': session}))));
      if (r != null) return (r.status, r.json);
      if (body['action'] == 'login') return null;
    }
    return null;
  }

  // ---- the archive ----

  /// `POST /api/terminal` (spec/API-HTTP.md) from [call], who proved their
  /// key ([keyOf] knows it) on the connection [peer]. A status and a body.
  Future<(int, Map<String, dynamic>)> serve(
    String call,
    Map<String, dynamic> body, {
    required String peer,
    required Uint8List? Function(String call) keyOf,
    String host = '',
  }) async {
    (int, Map<String, dynamic>) no(int status, String why) =>
        (status, {'ok': false, 'error': why});
    // A sealed key and the password box in it are worth guessing at: they cross
    // an encrypted link to a proven station, never plain HTTP.
    if (!peer.startsWith('rns:')) return no(403, 'only over Reticulum');
    final c = TerminalKeys.norm(call);
    final action = body['action'];
    final far = TerminalFar.actions.contains(action);
    if (!far && !const {'enrol', 'forget', 'lift', 'at'}.contains(action)) {
      return no(400, 'unknown action');
    }
    if ((far || action == 'enrol' || action == 'at') && !sshOn && !telnetOn) {
      return no(404, 'no terminal access here');
    }
    await doors.ready();
    if (action == 'has' && c == TerminalKeys.norm('${body['callsign']}')) {
      return doors.keys.enrolled(c) ? (200, {'ok': true}) : no(404, 'not here');
    }
    if (far) {
      // A session is carried by a station, not by a person's device.
      if (xprsKindOf(c) != XprsKind.station) return no(403, 'stations only');
      return _far.serve(c, body);
    }
    if (action == 'at') {
      if (!_forAll || !mayEnter(c)) return no(403, 'not allowed by the owner');
      final at = body['at'];
      if (at is! Map || at.length > TerminalRelay.mostAsked) {
        return no(400, 'malformed');
      }
      final key = keyOf(c);
      if (key == null) return no(409, 'identity unknown');
      for (final e in at.entries) {
        final a = '${e.key}';
        if (a != TerminalKeys.norm(a) ||
            xprsKindOf(a) != XprsKind.station ||
            TerminalGrant.check(e.value, c, a, keyHexOf: (_) => HEX.encode(key)) ==
                null) {
          return no(400, 'bad grant');
        }
      }
      return doors.keys.noteElsewhere(c, at.cast<String, dynamic>())
          ? (200, {'ok': true})
          : no(507, 'no room for more accounts');
    }
    if (action == 'enrol') {
      if (!mayEnter(c)) return no(403, 'not allowed by the owner');
      final fault = TerminalKeys.faultOf(body['sealed'], body['ssh_keys']);
      if (fault != null) return no(400, fault);
      final key = keyOf(c);
      if (key == null) return no(409, 'identity unknown');
      if (body['telnet'] is! bool?) return no(400, 'bad telnet');
      final given = body['grant'];
      final grant = TerminalGrant.check(given, c, deviceCall(),
                  keyHexOf: (_) => HEX.encode(key)) ==
              null
          ? null
          : (given as Map).cast<String, dynamic>();
      final done = doors.keys.enrol(c, NostrCrypto.encodeNpub(HEX.encode(key)),
          (body['sealed'] as Map).cast<String, dynamic>(),
          sshKeys: (body['ssh_keys'] as List?)?.cast<String>(),
          telnet: body['telnet'] as bool?,
          grant: grant);
      if (!done) return no(507, 'no room for more accounts');
    } else if (action == 'forget') {
      doors.keys.forget(c);
    } else {
      doors.keys.lift(c);
    }
    return (
      200,
      {
        'ok': true,
        'ssh': doors.sshPort > 0 && _publicSsh > 0 ? _publicSsh : doors.sshPort,
        'telnet': doors.telnetPort,
        'fingerprint': doors.sshFingerprint,
        if (host.isNotEmpty) 'host': host,
      }
    );
  }
}
