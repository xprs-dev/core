/*
 * XprsTerminal -- the terminal doors as their owner and their users see them
 * (app/docs/plan-ssh.md): what the Bridges page shows and changes, and both
 * ends of enrolment.
 *
 *   the owner   SSH and Telnet on or off, their ports, who may log in
 *   the person  terminal access to this device or to another archive: their
 *               key sealed under a password here ([TerminalKeys.sealWithPassword]) and
 *               handed over a visit, the encrypted Reticulum link on which
 *               the archive proved its callsign and the person theirs
 *   the archive [serve]: takes it, over such a link only
 *
 * Neither the password nor the opened key ever leaves the device that made them.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../../platform/key_value_store.dart';
import '../../../profile/device_identity.dart';
import '../../../profile/profile_service.dart';
import '../../../util/observable.dart';
import '../../preferences_service.dart';
import '../../station/station_api.dart';
import '../../station/station_visits.dart';
import '../../terminal/terminal_door.dart';
import '../../terminal/terminal_doors_io.dart';
import '../../terminal/terminal_keys.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_archiver_access.dart';
import '../../xprs/xprs_station_facts_io.dart';

class XprsTerminal {
  XprsTerminal({
    TerminalDoors? doors,
    this.settings,
    this.person,
    this.device,
    this.visit,
    this.admits,
    this.owners,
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

  /// May [call] use a terminal here: the owner of the device always, others
  /// by the owner list (empty: everybody) and the archive own rule.
  bool mayEnter(String call) {
    final c = TerminalKeys.norm(call);
    if (c.isEmpty) return false;
    if (_owners().contains(c)) return true;
    final list = allowed;
    if (list.isNotEmpty && !list.contains(c)) return false;
    return (admits ?? XprsArchiverAccess.instance.admits)(c);
  }

  String deviceCall() => (device ?? () => XprsArchive.instance.archiverName)();

  /// Open or close the doors to match the settings.
  Future<void> apply() => doors.apply(
        (ssh: sshOn ? sshPort : 0, telnet: telnetOn ? telnetPort : 0),
        () => TerminalDoor(keys: doors.keys, host: deviceCall, allow: mayEnter),
      );

  int _publicSsh = 0;

  /// What the config of a server says, in place of the switches; 0 closes.
  /// [publicSsh] is the port people use from outside when the router maps
  /// another one here (22 to 2222); 0: the same.
  Future<void> configure(
      {required int ssh, required int telnet, int publicSsh = 0}) {
    _publicSsh = publicSsh;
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

  Map<String, dynamic> _mineAll() {
    try {
      return (jsonDecode(_s?.getString('door.mine') ?? '{}') as Map)
          .cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  void _note(String call, String archive, Map<String, dynamic>? row) {
    final all = _mineAll();
    final mine = ((all[call] as Map?) ?? const {}).cast<String, dynamic>();
    final next = {...mine}..remove(archive);
    if (row != null) next[archive] = row;
    all[call] = next;
    _s?.setString('door.mine', jsonEncode(all));
  }

  Map<String, dynamic> state() {
    final p = _person();
    final mine = p == null
        ? const <String, dynamic>{}
        : ((_mineAll()[p.call] as Map?) ?? const {}).cast<String, dynamic>();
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
      'access': [
        for (final e in mine.entries)
          if (e.value is Map) {'archive': e.key, ...(e.value as Map)}
      ],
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
      case 'terminal.enrol':
        return _enrol(
            '${b['archive'] ?? ''}',
            '${b['password'] ?? ''}',
            [
              for (final l in '${b['ssh_keys'] ?? ''}'.split('\n'))
                if (l.trim().isNotEmpty) l.trim()
            ],
            b['telnet'] == true);
      case 'terminal.forget':
        return _tell('${b['archive'] ?? ''}', 'forget');
      case 'terminal.lift':
        return _tell('${b['archive'] ?? ''}', 'lift');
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
    return name == 'ssh'
        ? (doors.sshError.isEmpty ? null : doors.sshError)
        : (doors.telnetError.isEmpty ? null : doors.telnetError);
  }

  bool _here(String archive) => archive.isEmpty || archive == deviceCall();

  Future<String?> _enrol(
      String to, String password, List<String> sshKeys, bool telnet) async {
    final p = _person();
    if (p == null) return 'the profile is locked or has no key';
    if (!TerminalKeys.passwordShaped(password)) {
      return 'the password is ${TerminalKeys.passwordMin} to '
          '${TerminalKeys.passwordMax} plain letters, digits and symbols';
    }
    final archive = TerminalKeys.norm(to);
    final sealed = await _seal(p.nsec, password);
    final fault = TerminalKeys.faultOf(sealed, sshKeys);
    if (fault != null) return fault;
    final row = <String, dynamic>{
      'ts': DateTime.now().millisecondsSinceEpoch,
      'telnet': telnet,
      'keys': sshKeys.length,
    };
    if (_here(archive)) {
      await doors.ready();
      if (!doors.keys
          .enrol(p.call, p.npub, sealed, sshKeys: sshKeys, telnet: telnet)) {
        return 'could not be saved';
      }
      _note(p.call, deviceCall(), row);
    } else {
      final (why, r) = await _ask(archive, {
        'action': 'enrol',
        'sealed': sealed,
        'ssh_keys': sshKeys,
        'telnet': telnet,
      });
      if (why != null) return why;
      _note(p.call, archive, {
        ...row,
        'ssh_port': r!['ssh'],
        'telnet_port': r['telnet'],
        'fingerprint': r['fingerprint'],
        'host': r['host'],
      });
    }
    revision.value++;
    return null;
  }

  Future<String?> _tell(String to, String action) async {
    final p = _person();
    if (p == null) return 'the profile is locked or has no key';
    final archive = TerminalKeys.norm(to);
    if (_here(archive)) {
      await doors.ready();
      action == 'forget' ? doors.keys.forget(p.call) : doors.keys.lift(p.call);
    } else {
      final (why, _) = await _ask(archive, {'action': action});
      if (why != null) return why;
    }
    if (action == 'forget') {
      _note(p.call, archive.isEmpty ? deviceCall() : archive, null);
    }
    revision.value++;
    return null;
  }

  /// Ask [archive], proven and by our proven key. A link kept from before may
  /// have died with a restart at the far end: no answer on the first one is
  /// tried again on a fresh one (every act here may be repeated).
  Future<(String?, Map<String, dynamic>?)> _ask(
      String archive, Map<String, dynamic> body) async {
    var why = '';
    for (var i = 0; i < 2; i++) {
      final v = await (visit ?? StationVisits.instance.to)(archive);
      if (v == null) return ('$archive could not be reached', null);
      final session = await v.session();
      if (session == null) {
        why = '$archive did not accept your identity';
        continue;
      }
      final r = await v.call(
          'POST',
          apiPath,
          const {},
          Uint8List.fromList(
              utf8.encode(jsonEncode({...body, 'session': session}))));
      if (r == null) {
        why = '$archive did not answer';
        continue;
      }
      if (r.status == 404) {
        return ('$archive does not offer terminal access', null);
      }
      if (!r.ok) return ('$archive: ${r.json['error'] ?? r.status}', null);
      return (null, r.json);
    }
    return (why, null);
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
    if (action != 'enrol' && action != 'forget' && action != 'lift') {
      return no(400, 'action: enrol, forget or lift');
    }
    if (action == 'enrol' && !sshOn && !telnetOn) {
      return no(404, 'no terminal access here');
    }
    await doors.ready();
    if (action == 'enrol') {
      if (!mayEnter(c)) return no(403, 'not allowed by the owner');
      final fault = TerminalKeys.faultOf(body['sealed'], body['ssh_keys']);
      if (fault != null) return no(400, fault);
      final key = keyOf(c);
      if (key == null) return no(409, 'identity unknown');
      final done = doors.keys.enrol(c, NostrCrypto.encodeNpub(HEX.encode(key)),
          (body['sealed'] as Map).cast<String, dynamic>(),
          sshKeys: (body['ssh_keys'] as List).cast<String>(),
          telnet: body['telnet'] == true);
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
