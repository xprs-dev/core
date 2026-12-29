/*
 * XprsTerminal -- the SSH door as its owner sees it (app/docs/plan-ssh.md):
 * what the Bridges page shows and changes.
 *
 *   on a server    open to everybody: a callsign logs in with its nsec, and
 *                  anybody else is given a new identity
 *   on a phone or a desktop   off until switched on, and then for its owner
 *                  and the callsigns they list
 *
 * and the password the person sets in the app, for their own logins at
 * xprs.chat and the stations they allow ([login]).
 */
import 'dart:async';

import '../../../platform/key_value_store.dart';
import '../../../profile/device_identity.dart';
import '../../../profile/profile_service.dart';
import '../../../util/observable.dart';
import '../../log_service.dart';
import '../../wapps/text/text_wapp.dart';
import '../../people/xprs_new_identity.dart';
import '../../people/xprs_persons.dart';
import '../../preferences_service.dart';
import '../../terminal/station_text.dart';
import '../../terminal/terminal_door.dart';
import '../../terminal/terminal_doors_io.dart';
import '../../terminal/terminal_keys.dart';
import '../../terminal/xprs_login.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_archiver_access.dart';
import '../../xprs/xprs_primary.dart';
import '../../xprs/xprs_publisher.dart';
import '../../xprs/xprs_station_facts_io.dart';

class XprsTerminal {
  XprsTerminal({
    TerminalDoors? doors,
    this.keys,
    this.settings,
    this.person,
    this.device,
    this.admits,
    this.owners,
    this.newcomers,
    XprsLogin? login,
  }) : login = login ?? XprsLogin.instance,
       doors = doors ?? TerminalDoors.instance;

  static final XprsTerminal instance = XprsTerminal();

  /// A phone may not open ports under 1024, and a server usually has its own
  /// OpenSSH on 22: a router maps the public 22 here.
  static const int defaultSshPort = 2222;

  /// The server people log in at.
  static const String host = 'xprs.chat';

  final TerminalDoors doors;

  /// The password of the person, set here and used at other stations.
  final XprsLogin login;

  // The defaults are the running core; tests give their own.
  final TerminalKeys? keys;
  final KeyValueStore? settings;
  final String Function()? person;
  final String Function()? device;
  final bool Function(String call)? admits;
  final List<String> Function()? owners;
  final XprsNewIdentity? newcomers;

  /// Moves on every change a page shows.
  Observable<int> get revision => doors.revision;

  KeyValueStore? get _s => settings ?? PreferencesService.instanceSync?.store;

  bool get sshOn => _s?.getBool('door.ssh.on') ?? false;
  int get sshPort => _s?.getInt('door.ssh.port') ?? defaultSshPort;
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

  /// A server set up by its config is there for everybody ([configure]).
  bool _forAll = false;
  int _publicSsh = 0;

  /// May [call] use a terminal here: the owner of the device always, others
  /// by the owner list and the archive own rule.
  bool mayEnter(String call) {
    final c = TerminalKeys.norm(call);
    if (c.isEmpty) return false;
    if ((owners ?? DeviceIdentity.instance.localOwners)().contains(c)) {
      return true;
    }
    final list = allowed;
    if (list.isEmpty ? !_forAll : !list.contains(c)) return false;
    return (admits ?? XprsArchiverAccess.instance.admits)(c);
  }

  String deviceCall() => (device ?? () => XprsArchive.instance.archiverName)();

  /// Open or close the door to match the settings.
  Future<void> apply() async {
    XprsPublisher.withDecoration.add(login.again);
    await _dropLockedKey();
    await doors.apply(
      sshOn ? sshPort : 0,
      () => TerminalDoor(
        keys: keys,
        host: deviceCall,
        place: () => _forAll ? _publicHost() : deviceCall(),
        allow: mayEnter,
        findPassword: doors.findPassword,
        searching: doors.searching,
        command: (call) => sshCommand(call, _publicHost(),
            _publicSsh > 0 ? _publicSsh : doors.sshPort),
        // Asked at each login: the door opens from the saved settings before
        // the host has said what it runs.
        wapps: (who) => XprsTerminal.wapps(who),
        shelf: (call) => (owners ?? DeviceIdentity.instance.owners)()
                .contains(TerminalKeys.norm(call))
            ? XprsTerminal.shelf
            : null,
        // Where only some are let in, nobody new is.
        newcomers: () => _forAll && allowed.isEmpty
            ? newcomers ?? XprsNewIdentity.instance
            : null,
      ),
    );
  }

  /// The text screens of those wapps for visitors who are on a device of
  /// their own (`POST /api/text`): the same people the door lets in.
  late final StationText text = StationText(
      wapps: (who) => XprsTerminal.wapps(who),
      allow: mayEnter,
      host: deviceCall,
      keyOf: (c) => XprsArchive.instance.keyResolver?.call(c));

  /// The wapps this host runs as text; set by a host that has an engine for
  /// them (the server).
  static List<TextWappOffer> Function(XprsPerson who) wapps = _none;
  static List<TextWappOffer> _none(XprsPerson _) => const [];

  /// Loads and unloads them, for the owners of the station.
  static TextWappShelf? shelf;

  /// Set by a host that knows its public name; hub1 has one for people.
  String publicName = '';
  String _publicHost() => xprsIsPrimary(deviceCall())
      ? host
      : publicName.isNotEmpty
          ? publicName
          : '<this server>';

  /// What a person types on their computer.
  static String sshCommand(String call, String host, int port) =>
      'ssh ${port == 22 ? '' : '-p $port '}${call.toLowerCase()}@$host';

  /// What the config of a server says, in place of the switch; 0 closes.
  /// [publicSsh] is the port people use from outside when the router maps
  /// another one here (22 to 2222); 0: the same.
  Future<void> configure({required int ssh, int publicSsh = 0}) {
    _publicSsh = publicSsh;
    _forAll = true;
    _s?.setBool('door.ssh.on', ssh > 0);
    if (ssh > 0) _s?.setInt('door.ssh.port', ssh);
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

  Map<String, dynamic> state() => {
        'device': deviceCall(),
        'callsign': (person ??
            () => TerminalKeys.norm(
                ProfileService.instance.activeProfile?.wireCallsign ?? ''))(),
        'host': host,
        'ssh': {
          'on': sshOn,
          'port': sshPort,
          'open': doors.sshPort,
          'error': doors.sshError,
          'fingerprint': doors.sshFingerprint,
        },
        'allow': allowed,
      };

  /// One act of the page. Null when done, else why.
  Future<String?> act(Map<String, dynamic> b) async {
    switch (b['action']) {
      case 'terminal.ssh':
        if (b.containsKey('port')) {
          // Under 1024 a phone may not listen at all, a desktop only as root.
          final p = int.tryParse('${b['port']}'.trim()) ?? 0;
          if (p < 1024 || p > 65535) return 'a port from 1024 to 65535';
          _s?.setInt('door.ssh.port', p);
        }
        if (b.containsKey('on')) _s?.setBool('door.ssh.on', b['on'] == true);
        await apply();
        return doors.sshError.isEmpty ? null : doors.sshError;
      case 'terminal.allow':
        final l = callsigns('${b['callsigns'] ?? ''}');
        if (l == null) return 'not a callsign';
        _s?.setString('door.allow', l.join(','));
        revision.value++;
        return null;
      // The answers of these three are words of [XprsLogin], not sentences.
      case 'terminal.password':
        return login.set('${b['password'] ?? ''}');
      case 'terminal.password.stations':
        return login.allow((b['stations'] as List).cast<String>());
      case 'terminal.password.remove':
        return login.remove();
    }
    return 'unknown act';
  }

  /// The locked copy of the person's own key, from the two days there was one
  /// (TerminalDoors), and the settings that went with it.
  Future<void> _dropLockedKey() async {
    if (settings != null) return;
    for (final k in ['door.mine', 'door.telnet.on', 'door.telnet.port']) {
      if (_s?.containsKey(k) ?? false) await _s?.remove(k);
    }
    try {
      final st = ProfileService.instance.activeProfileStorage();
      if (st != null && await st.exists('terminal/access.json')) {
        await st.delete('terminal/access.json');
      }
    } catch (e) {
      LogService.instance.add('terminal: $e');
    }
  }
}
