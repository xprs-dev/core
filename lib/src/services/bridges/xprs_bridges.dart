/*
 * XprsBridges — who this device is on each network XPRS bridges to, and the
 * profile it shows there (app/docs/plan-bridges.md).
 *
 * Core, plain Dart: the app's Bridges pages and the server's admin API both
 * read [state] and call the same acts, so there is one implementation.
 *
 * What it keeps, in `bridges.zx` in the profile's own folder on this device
 * (encrypted with the profile when the profile is):
 *  - the Meshtastic and MeshCore identities this device made (or the person
 *    brought into it), private keys included. They never leave: [state]
 *    carries the public halves only, and nothing here exports a private key;
 *  - the name the person chose for each network, when they chose one.
 *
 * The person's OTHER nodes on a network (a radio they run, a second Sideband)
 * are the profile's own stated identities (XPRS.md 6.3.3), kept on the
 * profile; saving the profile states them, as the profile editor always did.
 *
 * Told, not asked: a screen redraws on [revision], bumped when an identity
 * is made or changed, a name is set, or the profile changes.
 */

import 'dart:async';
import 'dart:convert';

import '../../platform/fs.dart';
import '../../profile/device_identity.dart';
import '../../profile/iwi_profile.dart';
import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../../storage/store_db.dart';
import '../../util/observable.dart';
import '../people/xprs_people.dart' show XprsIdType;
import '../reticulum/rns_service.dart';
import 'bridge_identities.dart';
import 'email/xprs_email_bridge.dart';
import 'terminal/xprs_terminal.dart';
import 'telegram/xprs_telegram.dart';
import 'xprs_network_nodes.dart';
import 'xprs_router.dart';

/// What the profile in use says, as far as bridges care.
typedef BridgeProfile = ({
  String nick,
  String callsign,
  List<StatedIdentities> identities,
});

/// This install on LXMF, as Reticulum has it: its address, its identity,
/// when it last announced, and the name that announce carries.
typedef BridgeLxmf = ({
  String? address,
  String? identity,
  int lastAnnounceMs,
  String? announceName,
});

class XprsBridges {
  XprsBridges({
    this.pathOf,
    this.profileOf,
    this.saveIdentities,
    this.lxmfOf,
    this.lxmfNameChanged,
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final XprsBridges instance = XprsBridges();

  /// Where this profile's `bridges.zx` lives; null while there is none. The
  /// default is the active profile's own folder, the same on every host.
  String? Function()? pathOf;

  /// The profile in use; the default reads [ProfileService].
  BridgeProfile? Function()? profileOf;

  /// Keep the profile's stated identities; the default updates the active
  /// profile through [ProfileService], which states them on the air.
  Future<void> Function(List<StatedIdentities>)? saveIdentities;

  /// This install on LXMF; the default reads [RnsService].
  BridgeLxmf Function()? lxmfOf;

  /// Say the LXMF name changed, so it is announced again; the default tells
  /// [RnsService], which paces it like any announce.
  void Function()? lxmfNameChanged;
  String? _lxmfToldName;

  final int Function() _nowMs;

  /// Bumped on every change a page shows.
  final Observable<int> revision = Observable<int>(0);

  /// The kinds of identity each network's "my other nodes" lists.
  static const Map<String, List<String>> otherKinds = {
    BridgeNetwork.meshtastic: [XprsIdType.meshtastic],
    BridgeNetwork.meshcore: [XprsIdType.meshcore],
    BridgeNetwork.lxmf: [XprsIdType.lxmf, XprsIdType.reticulum],
  };

  ZxSqlDb? _db;
  String? _failedPath;
  MeshtasticIdentity? _mt;
  MeshcoreIdentity? _mc;
  final Map<String, String> _names = {};
  Future<void>? _making;
  bool _started = false;

  static const String _kMt = 'id.meshtastic';
  static const String _kMc = 'id.meshcore';
  static String _kName(String network) => 'name.$network';
  static String _kCarry(String network) => 'carry.$network';

  /// The meshes that boards speak, whose owner decides whether this station
  /// carries words of others into them.
  static const List<String> meshes = [BridgeNetwork.meshtastic, BridgeNetwork.meshcore];
  final Set<String> _carry = {};

  /// Are words of other networks carried into [network] by this station?
  bool carries(String network) => _ensure() && _carry.contains(network);

  bool setCarries(String network, bool on) {
    if (!meshes.contains(network) || !_ensure()) return false;
    on ? _carry.add(network) : _carry.remove(network);
    _put(_kCarry(network), on ? '1' : null);
    _bump();
    return true;
  }

  /// The meshes take part in the router; [air] sends a wire of this station.
  void joinRouter(void Function(String wire) air) {
    for (final n in meshes) {
      XprsRouter.instance.join(XprsNodesNetwork(xprsNetworkRules(n),
          station: () => DeviceIdentity.instance.callsign, on: () => carries(n), air: air));
    }
  }

  void _bump() => revision.value++;

  /// Start with the host: make what this device lacks, and follow profile
  /// changes. Idempotent.
  void start() {
    if (_started) return;
    _started = true;
    // The LXMF announce carries the name this service gives (docs/lxmf.md).
    RnsService.instance.lxmfDisplayName = () => lxmfDisplayName() ?? '';
    _lxmfToldName = lxmfDisplayName();
    ProfileService.instance.activeProfileNotifier.addListener(_onSwitch);
    ProfileService.instance.revision.addListener(_onProfile);
    unawaited(ensureIdentities());
    XprsTelegram.instance.start();
    XprsEmailBridge.instance.start();
  }

  void _onSwitch() {
    reset();
    _lxmfMaybeChanged();
    unawaited(ensureIdentities());
  }

  void _onProfile() {
    _bump();
    _lxmfMaybeChanged();
  }

  /// The LXMF name is no longer what was last announced: announce it again.
  void _lxmfMaybeChanged() {
    final name = lxmfDisplayName();
    if (name == _lxmfToldName) return;
    _lxmfToldName = name;
    final f = lxmfNameChanged;
    if (f != null) {
      f();
    } else if (_started) {
      RnsService.instance.lxmfNameChanged();
    }
  }

  /// The profile changed: the next read opens that profile's store.
  void reset() {
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
    _failedPath = null;
    _mt = null;
    _mc = null;
    _names.clear();
    _carry.clear();
    _bump();
  }

  String? _defaultPath() {
    if (ProfileService.instance.activeProfile == null) return null;
    try {
      return activeProfileRoot().getAbsolutePath('bridges.zx');
    } catch (_) {
      return null;
    }
  }

  bool _ensure() {
    if (_db != null) return true;
    final path = (pathOf ?? _defaultPath).call();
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
      for (final r in db.select('SELECT k, v FROM kv LIMIT 64')) {
        final k = r['k'].toString();
        final v = r['v'].toString();
        if (k == _kMt) {
          _mt = MeshtasticIdentity.fromStored(_json(v));
        } else if (k == _kMc) {
          _mc = MeshcoreIdentity.fromStored(_json(v));
        } else if (k.startsWith('name.')) {
          _names[k.substring(5)] = v;
        } else if (k.startsWith('carry.')) {
          _carry.add(k.substring(6));
        }
      }
      _db = db;
      return true;
    } catch (_) {
      // A locked profile or an unreadable file: nothing for now, and not
      // retried on every read. A profile switch or an unlock resets it.
      _failedPath = path;
      return false;
    }
  }

  static Object? _json(String v) {
    try {
      return jsonDecode(v);
    } catch (_) {
      return null;
    }
  }

  void _put(String k, String? v) {
    if (v == null) {
      _db?.execute('DELETE FROM kv WHERE k = ?', [k]);
    } else {
      _db?.execute('INSERT OR REPLACE INTO kv(k, v) VALUES(?, ?)', [k, v]);
    }
  }

  /// Whether the profile's store can be read now (a profile is open and
  /// unlocked).
  bool get available => _ensure();

  /// Make the identities this device does not have yet, as an install of
  /// that network does on first start. Safe to call any time.
  Future<void> ensureIdentities() {
    return _making ??= () async {
      try {
        if (!_ensure()) return;
        var made = false;
        if (_mt == null) {
          _mt = await BridgeIdentities.newMeshtastic(nowMs: _nowMs());
          _put(_kMt, jsonEncode(_mt!.toStored()));
          made = true;
        }
        if (_mc == null) {
          _mc = await BridgeIdentities.newMeshcore(nowMs: _nowMs());
          _put(_kMc, jsonEncode(_mc!.toStored()));
          made = true;
        }
        if (made) _bump();
      } finally {
        _making = null;
      }
    }();
  }

  MeshtasticIdentity? get meshtastic => _ensure() ? _mt : null;
  MeshcoreIdentity? get meshcore => _ensure() ? _mc : null;

  /// A new identity on [network] in place of the one this device had. The
  /// people who knew the old one there will see a new contact.
  Future<String?> renew(String network) async {
    if (!_ensure()) return 'the profile is locked';
    switch (network) {
      case BridgeNetwork.meshtastic:
        _mt = await BridgeIdentities.newMeshtastic(nowMs: _nowMs());
        _put(_kMt, jsonEncode(_mt!.toStored()));
      case BridgeNetwork.meshcore:
        _mc = await BridgeIdentities.newMeshcore(nowMs: _nowMs());
        _put(_kMc, jsonEncode(_mc!.toStored()));
      default:
        return 'this network has no identity to renew here';
    }
    _bump();
    return null;
  }

  /// Bring a Meshtastic identity the person already uses into this device:
  /// its node number and private key. Returns why not, or null.
  Future<String?> importMeshtastic(String node, String privateKey) async {
    if (!_ensure()) return 'the profile is locked';
    final (id, why) = await BridgeIdentities.importMeshtastic(node, privateKey,
        nowMs: _nowMs());
    if (id == null) return why;
    _mt = id;
    _put(_kMt, jsonEncode(id.toStored()));
    _bump();
    return null;
  }

  BridgeProfile? _profile() {
    final f = profileOf;
    if (f != null) return f();
    final p = ProfileService.instance.activeProfile;
    if (p == null) return null;
    return (
      nick: p.nickname,
      callsign: p.wireCallsign,
      identities: p.identities,
    );
  }

  /// The name the person chose for [network], or null when it follows the
  /// XPRS profile.
  String? customName(String network) {
    if (!_ensure()) return null;
    final v = _names[network];
    return v == null || v.trim().isEmpty ? null : v;
  }

  /// Choose the name [network] shows; null or empty follows the profile.
  bool setCustomName(String network, String? name) {
    if (!BridgeNetwork.all.contains(network) || !_ensure()) return false;
    final v = (name ?? '').trim();
    if (v.isEmpty) {
      _names.remove(network);
      _put(_kName(network), null);
    } else {
      final cut = v.length > 64 ? v.substring(0, 64) : v;
      _names[network] = cut;
      _put(_kName(network), cut);
    }
    _bump();
    if (network == BridgeNetwork.lxmf) _lxmfMaybeChanged();
    return true;
  }

  /// The Meshtastic long name, short name, the MeshCore name and the LXMF
  /// display name, as each network will show them.
  ({String long, String short})? meshtasticNames() {
    final p = _profile();
    if (p == null) return null;
    return (
      long: BridgeNames.meshtasticLong(p.nick, p.callsign,
          custom: customName(BridgeNetwork.meshtastic)),
      short: BridgeNames.meshtasticShort(p.callsign),
    );
  }

  String? meshcoreName() {
    final p = _profile();
    return p == null
        ? null
        : BridgeNames.meshcore(p.nick, p.callsign,
            custom: customName(BridgeNetwork.meshcore));
  }

  /// The name this install shows on LXMF (Sideband, NomadNet): its
  /// `lxmf.delivery` announce carries it (RnsService.lxmfDisplayName).
  String? lxmfDisplayName() {
    final p = _profile();
    return p == null
        ? null
        : BridgeNames.lxmf(p.nick, p.callsign,
            custom: customName(BridgeNetwork.lxmf));
  }

  BridgeLxmf _lxmf() {
    final f = lxmfOf;
    if (f != null) return f();
    final r = RnsService.instance;
    return (
      address: r.lxmfDeliveryHex,
      identity: r.identityHex,
      lastAnnounceMs: r.lastAnnounceMs,
      announceName: r.isUp ? r.lxmfAnnounceName : null,
    );
  }

  /// The person's other nodes on [network]: their stated identities of that
  /// network's kinds.
  List<StatedIdentities> otherNodes(String network) {
    final kinds = otherKinds[network] ?? const [];
    final p = _profile();
    if (p == null) return const [];
    return [
      for (final s in p.identities)
        if (kinds.contains(s.type)) s,
    ];
  }

  /// Add [value] to the person's other nodes of [kind] (one of [network]'s
  /// kinds), stated with [scope]. Returns why not, or null.
  Future<String?> addOtherNode(String network, String kind, String value,
      {String? scope}) async {
    if (!(otherKinds[network] ?? const []).contains(kind)) {
      return 'not a kind of this network';
    }
    final v = XprsIdType.normalise(kind, value);
    if (v.isEmpty) return 'not a $kind identity';
    final mine = _ownIds();
    if (mine.contains(v.toUpperCase())) return 'that is this device itself';
    final p = _profile();
    if (p == null) return 'no profile';
    final list = List<StatedIdentities>.of(p.identities);
    final at = list.indexWhere((s) => s.type == kind);
    if (at < 0) {
      list.add(StatedIdentities(kind, [v],
          scope: scope ?? XprsIdType.defaultScope(kind)));
    } else {
      final was = list[at];
      if (was.values.any((x) => x.toUpperCase() == v.toUpperCase())) return null;
      list[at] = StatedIdentities(kind, [...was.values, v],
          scope: scope ?? was.scope);
    }
    await _saveIdentities(list);
    return null;
  }

  /// Take [value] off the person's other nodes of [kind].
  Future<void> removeOtherNode(String kind, String value) async {
    final p = _profile();
    if (p == null) return;
    final list = <StatedIdentities>[];
    for (final s in p.identities) {
      if (s.type != kind) {
        list.add(s);
        continue;
      }
      final left = [
        for (final x in s.values)
          if (x.toUpperCase() != value.trim().toUpperCase()) x,
      ];
      if (left.isNotEmpty) list.add(StatedIdentities(kind, left, scope: s.scope));
    }
    await _saveIdentities(list);
  }

  /// How far the statement of [kind] travels (`scope:`).
  Future<void> setScope(String kind, String scope) async {
    final p = _profile();
    if (p == null) return;
    await _saveIdentities([
      for (final s in p.identities)
        s.type == kind ? StatedIdentities(kind, s.values, scope: scope) : s,
    ]);
  }

  Future<void> _saveIdentities(List<StatedIdentities> list) async {
    final f = saveIdentities;
    if (f != null) {
      await f(list);
    } else {
      final ps = ProfileService.instance;
      final p = ps.activeProfile;
      if (p == null) return;
      await ps.update(p.copyWith(identities: list));
    }
    _bump();
  }

  /// This device's own identities, upper case, so it is never listed as one
  /// of its own "other" nodes.
  Set<String> _ownIds() => {
        if (meshtastic != null) meshtastic!.id,
        if (meshcore != null) meshcore!.id,
        if (_lxmf().address != null) _lxmf().address!.toUpperCase(),
      };

  /// Everything a page shows, public halves only: the same JSON for the
  /// app's pages and the admin API.
  Map<String, dynamic> state() {
    final open = _ensure();
    final p = _profile();
    final mt = open ? _mt : null;
    final mc = open ? _mc : null;
    final mtNames = meshtasticNames();
    final lx = _lxmf();
    List<Map<String, dynamic>> others(String n) =>
        [for (final s in otherNodes(n)) s.toJson()];
    return {
      'available': open,
      if (p != null) 'callsign': p.callsign,
      if (p != null) 'nick': p.nick,
      'meshtastic': {
        if (mt != null) ...{
          'id': mt.id,
          'node': mt.bang,
          'public_key': mt.publicKeyBase64,
          'made': mt.madeMs,
          'imported': mt.imported,
        },
        if (mtNames != null) 'long_name': mtNames.long,
        if (mtNames != null) 'short_name': mtNames.short,
        'custom_name': customName(BridgeNetwork.meshtastic),
        'carry': carries(BridgeNetwork.meshtastic),
        'others': others(BridgeNetwork.meshtastic),
      },
      'meshcore': {
        if (mc != null) ...{
          'id': mc.id,
          'public_key': mc.publicKeyHex,
          'made': mc.madeMs,
        },
        'name': meshcoreName(),
        'custom_name': customName(BridgeNetwork.meshcore),
        'carry': carries(BridgeNetwork.meshcore),
        'others': others(BridgeNetwork.meshcore),
      },
      'lxmf': {
        if (lx.address != null) 'address': lx.address,
        if (lx.identity != null) 'identity': lx.identity,
        if (lx.lastAnnounceMs > 0) 'announced': lx.lastAnnounceMs,
        'name': lxmfDisplayName(),
        // What the announce carries now; before Reticulum is up, the name it
        // will carry.
        'announced_name': lx.announceName ?? lxmfDisplayName(),
        'custom_name': customName(BridgeNetwork.lxmf),
        'others': others(BridgeNetwork.lxmf),
      },
      'telegram': XprsTelegram.instance.state(),
      'email': XprsEmailBridge.instance.state(),
      'terminal': XprsTerminal.instance.state(),
    };
  }

  /// One act, as the admin API (and any host with no screen) sends it:
  /// `{"action": "bridges.renew", "network": "meshtastic"}` and the like.
  /// Returns why it was refused, or null.
  Future<String?> act(Map<String, dynamic> b) async {
    final network = '${b['network'] ?? ''}';
    if ('${b['action']}'.startsWith('telegram.')) {
      return XprsTelegram.instance.act(b);
    }
    if ('${b['action']}'.startsWith('email.')) {
      return XprsEmailBridge.instance.act(b);
    }
    if ('${b['action']}'.startsWith('terminal.')) {
      return XprsTerminal.instance.act(b);
    }
    switch (b['action']) {
      case 'bridges.renew':
        return renew(network);
      case 'bridges.import':
        if (network != BridgeNetwork.meshtastic) {
          return 'import is for Meshtastic';
        }
        return importMeshtastic('${b['node'] ?? ''}', '${b['private_key'] ?? ''}');
      case 'bridges.name':
        return setCustomName(network, b['name']?.toString())
            ? null
            : 'not a network, or the profile is locked';
      case 'bridges.carry':
        return setCarries(network, b['on'] == true)
            ? null
            : 'not a network this station carries into, or the profile is locked';
      case 'bridges.add':
        return addOtherNode(network, '${b['kind'] ?? ''}', '${b['value'] ?? ''}',
            scope: b['scope']?.toString());
      case 'bridges.remove':
        await removeOtherNode('${b['kind'] ?? ''}', '${b['value'] ?? ''}');
        return null;
      case 'bridges.scope':
        await setScope('${b['kind'] ?? ''}', '${b['scope'] ?? ''}');
        return null;
    }
    return 'unknown act';
  }
}
