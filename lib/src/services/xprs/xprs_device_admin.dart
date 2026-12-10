/// A phone, a desktop or a Linux server as a station its owners administer
/// (`docs/XPRS.md` 11.9), the station side an ESP32 has had in its firmware.
///
/// The device's `X3` answered who owns it and obeyed nobody. Now an owner's
/// signed `cmd:set` is acted on, so a phone left at home as a station is run
/// from its owner's own phone, in the room or across the internet:
///
/// - `owner:` names who else may administer it. The profiles on the device
///   are its owners whatever a command says (whoever holds the machine holds
///   it, 11.9 on a cable); the callsigns added on the wire fill what is left
///   of the four.
/// - `serve:` is the archiver's switch: `archive` in the list lets other
///   people choose it for backups, its absence (or `none`) stops that.
/// - `room:` (13.0.2) closes the archiver to newcomers (`no`) or hands the
///   decision back to the station's own ceiling (`yes`).
/// - The check-in point's keys (11.9.1, `tag:` `file:` `m:` `title:`
///   `until:`) set what [XprsCheckinPoint] gives and announces.
/// - `use:` and `first:` say who may use the station. This kind of station
///   bridges nobody's packets onto a radio, so what they govern is its
///   archiver (XprsArchiverAccess): `use:listed` closes it to all but the
///   owners and the callsigns in `first:`, `use:all` opens it again; `owners`
///   and `none` close it with nobody listed. The people its owner put out
///   are never on the wire.
///
/// The gate is 11.4 and 11.9, in the firmware's order: never carried
/// (`via:`), the signature verified, an unowned station claimed only on a
/// local bearer, then the replay rule. Past the gate the lane does not
/// matter: an owner's command that arrived over Reticulum is as good as one
/// from the same room, which is what makes remote administration work.
///
/// Pure apart from persistence, which is injected; signing and airing the
/// result are the caller's.
library;

import '../../profile/device_identity.dart';
import 'xprs_archiver_access.dart';
import 'xprs_checkin_point.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_station_policy.dart';
import 'xprs_vocab.dart';

class XprsDeviceAdmin {
  XprsDeviceAdmin._();
  static final XprsDeviceAdmin instance = XprsDeviceAdmin._();

  /// Persistence, set at start: read once, written on every change.
  Map<String, dynamic>? Function() load = () => null;
  void Function(Map<String, dynamic>) save = (_) {};

  /// The archiver's switch, read and written through the core's preferences.
  String? Function()? serveClaim;

  /// Was [call] heard in the room a moment ago (XprsMonitor.heardLocally)?
  /// Wired by the station's boot; null (a test) is "no".
  bool Function(String call)? nearby;
  void Function(bool public)? setPublicArchiver;

  /// 13.0.2: whether the archiver takes new people now (its owner's switch
  /// AND its own ceiling), and the owner's switch.
  bool Function()? roomOpen;
  void Function(bool open)? setRoom;

  /// Who may use the archiver (`use:`, `first:`); null (a test) leaves both
  /// at what they were: `use:all`, nobody first.
  XprsArchiverAccess? access;

  /// Told when the check-in point changed what it announces (11.9.1), so it
  /// is announced at once rather than at the next renewal.
  void Function()? onCheckinChanged;

  /// Told when the owners changed (the device's own record of it is redone).
  void Function()? onOwnersChanged;

  /// Told once for each callsign a command ADDED: the station then says who
  /// owns it to that person (its signed `s:policy`), which is how their own
  /// phone learns it has a station to look after without ever standing
  /// next to it (`XprsOwnedStations` believes only the station's own word).
  void Function(String call)? onOwnerAdded;

  String? _ts;
  bool _loaded = false;

  int accepted = 0, refused = 0, asked = 0;

  void _ensure() {
    if (_loaded) return;
    _loaded = true;
    final j = load();
    if (j == null) return;
    _ts = j['ts'] as String?;
    DeviceIdentity.instance.addedOwners = [
      for (final c in (j['owners'] as List? ?? const []))
        c.toString().trim().toUpperCase()
    ];
  }

  /// Read what was kept, so [DeviceIdentity.owners] is whole from the start.
  /// Read again whatever was read before: the file arrives asynchronously,
  /// and a policy asked in the meantime (an announcement at start) had
  /// marked an empty read as done, so a claimed server came back from a
  /// restart owned by nobody.
  void restore() {
    _loaded = false;
    _ensure();
  }

  /// What the station's policy IS.
  XprsStationPolicy policy() {
    _ensure();
    final claim = serveClaim?.call();
    return XprsStationPolicy(
      owners: DeviceIdentity.instance.owners(),
      serve: claim == null
          ? const []
          : claim.split(',').map((w) => w.trim()).toList(),
      room: roomOpen == null ? null : (roomOpen!() ? 'yes' : 'no'),
      use: access?.closed == true ? 'listed' : 'all',
      first: access?.members ?? const [],
      ts: _ts,
    );
  }

  /// The check-in point's `tag:` for an `s:policy`, '' when none is open.
  Map<String, String?> pointKeys() {
    final s = XprsCheckinPoint.instance.settings;
    return {'tag': s.open ? s.tags : null};
  }

  /// How the station is doing, as wire keys every station already uses
  /// (15.5, 13.0): `uptime:`, `count:` records held, `size:` room left,
  /// `mail:` held for others. Answered to an owner's `cmd:zdiag`, the ask
  /// the firmware answers with its own diagnostics, so an owner reads a
  /// station that announces nothing publicly, from wherever they are.
  Map<String, String?> Function()? status;

  /// Is [cmd] the owner asking how the station is doing?
  static bool isStatusAsk(XprsPacket cmd) =>
      cmd.type == 'command' && cmd['cmd'] == 'zdiag';

  /// Is [cmd] one this class answers: a policy `cmd:set` (11.9), or the
  /// owner's status ask?
  static bool handles(XprsPacket cmd) =>
      xprsIsPolicyCommand(cmd) || isStatusAsk(cmd);

  /// Decide [cmd] and act on it. Returns the unsigned `t:result` to air, or
  /// null when the command is dropped without an answer (carried, forged or
  /// unverifiable: 11.4 answers none of those).
  ///
  /// [verified] is the caller's signature verdict; [bearer] is the lane the
  /// command arrived on.
  String? onCommand(XprsPacket cmd,
      {required bool verified, required String bearer, String? nowTs}) {
    _ensure();
    final dev = DeviceIdentity.instance;
    final from = (cmd['f'] ?? '').trim().toUpperCase();
    if (!dev.ready || from.isEmpty || !handles(cmd)) return null;
    // Relayed or not, alike (XPRS.md 11.4: relaying is not carrying): the
    // signature says who asked, and the answer retraces the road it came.
    final back = xprsVia(cmd).reversed.join(',');
    final before = policy();
    final id = xprsIdentifier(cmd);
    if (isStatusAsk(cmd)) {
      // Reading changes nothing, so there is no replay rule (an owner asks
      // as often as they look) and a refusal is said out loud even to a
      // signer we cannot check: an asker left waiting learns nothing.
      final ok = verified && before.isOwner(from);
      final said = ok ? (status?.call() ?? const <String, String?>{}) : const <String, String?>{};
      if (ok) {
        asked++;
      } else {
        refused++;
      }
      final head = <String, String?>{
        't': 'result',
        'f': dev.callsign,
        'd': from,
        'ts': nowTs ?? xprsNowTs(),
        'r': id,
        'code': ok ? '200' : '403',
        'relay': back,
        ...said,
      };
      // And what IS, to an owner: the policy, so the page that asked shows
      // what the station does for other people without a second ask. A
      // device administering itself has no other way to learn it (nothing
      // hears its own policy answer). Left out when it would not fit.
      return _firstFitting([
        if (ok) {...head, ...before.toKeys()},
        if (ok) {...head, ...before.toKeys(), 'first': null},
        head,
      ]);
    }
    if (!verified) return null;
    // An unowned station (a headless server nobody claimed) is taken by
    // somebody standing next to it, never from across the country. Said
    // out loud: a phone left on "Claiming..." with no answer could not
    // tell a refusal from a lost packet, and its person waited for nothing.
    // "Next to it" is the lane the claim came on, or the claimant heard
    // first-hand in the room a moment ago: a claim from a phone on this
    // server's WiFi travels as a Reticulum message, which does not say which
    // interface it came in on, and was refused as if from another town.
    final far = !before.owned &&
        xprsBearerReach(bearer) != XprsReach.local &&
        !(nearby?.call(from) ?? false);
    final code = far ? 403 : xprsPolicyCode(cmd, policy: before, verified: true);
    if (code == 200) {
      _apply(cmd, before);
      accepted++;
    } else {
      refused++;
    }
    final ts = nowTs ?? xprsNowTs();
    final head = <String, String?>{
      't': 'result',
      'f': dev.callsign,
      'd': from,
      'ts': ts,
      'r': id,
      'code': '$code',
      'relay': back,
    };
    final why = <String, String?>{
      'm': far ? 'claim it from its own network or over Bluetooth' : null,
    };
    // A result states what IS: the policy, and the check-in point when the
    // command was about it. The point goes first when it was, since that is
    // what its sender is waiting to read; the rest as far as it fits.
    final point = xprsIsCheckinSet(cmd)
        ? XprsCheckinPoint.instance.settings.toKeys(ts)
        : const <String, String?>{};
    return _firstFitting([
      if (point.isNotEmpty) {...head, ...point, ...policy().toKeys(), ...why},
      if (point.isNotEmpty) {...head, ...point, ...why},
      {...head, ...policy().toKeys(), ...why},
      {...head, ...policy().toKeys(), 'first': null, ...why},
      {...head, ...why},
    ]);
  }

  /// The first of [tries] that leaves room for a signature, as a wire.
  static String? _firstFitting(List<Map<String, String?>> tries) {
    for (final keys in tries) {
      final p = XprsPacket.of(keys);
      if (p.byteLength <= XprsPacket.maxBytes - 65) return p.encode();
    }
    return null;
  }

  void _apply(XprsPacket cmd, XprsStationPolicy before) {
    final dev = DeviceIdentity.instance;
    if (cmd.has('owner')) {
      final local = dev.localOwners();
      final named = XprsStationPolicy.fromPacket(cmd).owners;
      final room = kXprsOwnersMax - local.length;
      final added = <String>[];
      for (final c in named) {
        if (added.length >= room) break;
        if (c == dev.callsign || local.contains(c) || added.contains(c)) {
          continue;
        }
        added.add(c);
      }
      dev.addedOwners = added;
      onOwnersChanged?.call();
      for (final c in added) {
        if (!before.owners.contains(c)) onOwnerAdded?.call(c);
      }
    }
    if (cmd.has('room')) {
      final r = cmd['room'];
      if (r == 'yes' || r == 'no') setRoom?.call(r == 'yes');
    }
    final acc = access;
    if (acc != null && cmd.has('first')) {
      acc.setMembers(XprsStationPolicy.fromPacket(cmd).first);
    }
    if (acc != null && cmd.has('use')) {
      final u = cmd['use'];
      if (kXprsUseModes.contains(u)) {
        if (u != 'listed' && u != 'all') acc.setMembers(const []);
        acc.setClosed(u != 'all');
      }
    }
    if (xprsIsCheckinSet(cmd) && XprsCheckinPoint.instance.apply(cmd)) {
      onCheckinChanged?.call();
    }
    if (cmd.has('serve')) {
      final words = XprsStationPolicy.fromPacket(cmd).serve;
      final want = words.contains('archive');
      if (want != before.serve.contains('archive')) {
        setPublicArchiver?.call(want);
      }
    }
    _ts = cmd['ts'];
    save({'owners': dev.addedOwners, 'ts': _ts});
  }

  /// Tests: forget everything.
  void debugReset() {
    _ts = null;
    _loaded = false;
    accepted = 0;
    refused = 0;
    asked = 0;
    DeviceIdentity.instance.addedOwners = const [];
  }
}
