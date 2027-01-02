/*
 * mesh_service — the BLE street-mesh node (docs/mesh.md, milestone M1).
 *
 * Owns the mesh control plane: builds and airs this node's route beacon on
 * the shared BLE5 extended-advert bus (subtype 0x4D) and ingests neighbors'
 * beacons into the distance-vector table. M1 scope: see the street — no data
 * plane yet (custody transfer/SCF land in M2, politeness/scoring in M3).
 *
 * Beacon cadence: a fixed base interval, plus one early "triggered update"
 * (debounced) when the table reports a topology change, so 2-hop routes
 * converge in seconds instead of a full beacon period. Scan-only devices
 * (no extended advertising, e.g. C61) run everything except the transmit —
 * they are leaves: they see the street but the street can't route via them.
 */
import '../bridges/email/xprs_email_bridge.dart';
import '../people/xprs_person_copies.dart';
import '../xprs/xprs_lxmf_bridge.dart';
import '../xprs/xprs_presence.dart' show XprsKind, xprsIsEmailDest, xprsOnlyForWhoAsks, xprsKindOf;
import '../../profile/iwi_profile.dart';
import '../../profile/device_identity.dart';
import '../xprs/xprs_checkin_point.dart';
import '../xprs/xprs_device_admin.dart';
import '../xprs/xprs_station_api.dart';
import '../xprs/xprs_station_facts.dart';
import '../xprs/xprs_owned_stations.dart';
import 'package:xprs_core/src/util/compat.dart' show setEquals;
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';


import 'package:reticulum/reticulum.dart';
import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../log_service.dart';
import '../perf_laps.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import '../power_state.dart';
import '../preferences_service.dart';
import '../xprs/xprs_airtime.dart';
import '../xprs/xprs_archive.dart';
import '../events/wapp_event_broker.dart';
import '../xprs/xprs_attachment_copy.dart';
import '../xprs/xprs_archiver_access.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_group_index.dart';
import '../xprs/xprs_group_read.dart';
import '../xprs/xprs_groups.dart';
import '../xprs/xprs_group_ops.dart';
import '../xprs/xprs_self.dart';
import '../xprs/xprs_catchup.dart';
import '../people/xprs_people.dart';
import '../xprs/xprs_line.dart';
import '../xprs/xprs_tcp.dart';
import '../xprs/xprs_bots.dart';
import '../xprs/xprs_command_courier.dart';
import '../xprs/xprs_files.dart';
import '../xprs/xprs_file_acl.dart';
import '../xprs/xprs_file_lift.dart';
import '../xprs/xprs_send.dart';
import '../xprs/xprs_inline_file.dart';
import '../xprs/xprs_inline_sender.dart';
import '../media/media_fetch.dart';
import '../media/media_preview.dart';
import '../media/media_ref_index.dart';
import '../bridges/xprs_bridges.dart';
import '../bridges/xprs_network_xprs.dart';
import '../bridges/xprs_router.dart';
import '../radio/radio_service.dart';
import '../reticulum/rns_service.dart';
import '../social/archiver_service.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_directory.dart';
import '../xprs/xprs_gossip.dart';
import '../xprs/xprs_observation.dart';
import '../xprs/xprs_shared_position.dart';
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_passphrases.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_canonical.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_hosting.dart';
import '../xprs/xprs_triplicate.dart';
import '../xprs/xprs_triplicate_io.dart';
import '../xprs/xprs_primary.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_archiver_push.dart';
import '../xprs/xprs_file_index.dart';
import '../xprs/xprs_holder_index.dart';
import '../xprs/xprs_hub_ask.dart';
import '../xprs/xprs_open_group_mods.dart';
import '../xprs/xprs_public_moderators.dart';
import '../xprs/xprs_public_moderators_sync.dart';
import '../xprs/xprs_station_policy.dart';
import '../xprs/xprs_archiver_choice.dart';
import '../xprs/xprs_copy_ledger.dart';
import '../bridges/email/xprs_email_sender.dart';
import '../xprs/xprs_mailbox.dart';
import '../xprs/xprs_key_handover.dart';
import '../notifications/notification.dart';
import '../xprs/xprs_own_devices.dart';
import '../xprs/xprs_outbox.dart';
import '../receive/wapp_delivery.dart';
import '../xprs/xprs_body.dart' show XprsSealRefusal;
import '../xprs/xprs_key_wait.dart';
import '../xprs/xprs_receipt.dart';
import '../xprs/xprs_bridge.dart';
import '../xprs/xprs_digipeat.dart';
import '../xprs/xprs_group_mirror.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_forwarder.dart';
import 'mesh_transfer_scheduler.dart';
import '../xprs/xprs_lan.dart';
import '../xprs/xprs_group_act.dart';
import '../xprs/xprs_group_deposit.dart';
import '../xprs/xprs_monitor.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_qos.dart';
import '../xprs/xprs_conditions.dart';
import '../xprs/xprs_archivers_known.dart';
import '../files/capacity_governor.dart';
import '../xprs/xprs_sig.dart';
import '../../platform/off_thread.dart';
import '../receive/core_state.dart';
import '../receive/packet_gateway.dart';
import '../xprs/xprs_vocab.dart';
import 'mesh_beacon.dart';
import 'mesh_courier.dart';
import 'mesh_custody.dart';
import 'mesh_frame.dart';
import 'mesh_bulk_spool.dart';
import 'mesh_store.dart';
import 'mesh_table.dart';
import '../../platform/fs.dart';
import 'package:xprs_core/src/platform/os.dart' as platform;

class MeshService {
  /// The public rooms, read ahead at the start: packets wait for it.
  Future<void> _roomsRead = Future.value();

  /// What the programs on this device ask for when they start is in memory
  /// ([_roomsRead]), or it is not coming: five seconds after the first who
  /// waits nobody waits any more, on a device where the mesh does not start.
  Future<void> get readAhead {
    if (!_readAhead.isCompleted) {
      _readAheadEnd ??= Timer(const Duration(seconds: 5), _readAheadDone);
    }
    return _readAhead.future;
  }

  final Completer<void> _readAhead = Completer();
  Timer? _readAheadEnd;
  void _readAheadDone() {
    _readAheadEnd?.cancel();
    if (!_readAhead.isCompleted) _readAhead.complete();
  }

  /// The roster-change listener that tends the groups' reading keys.
  StreamSubscription<String>? _groupReadSub;
  StreamSubscription<void>? _publicModsSub;
  StreamSubscription<String>? _publicModsToldSub;
  StreamSubscription<void>? _publicModsListSub;
  StreamSubscription<String>? _openModsSub;
  MeshService._();
  static final MeshService instance = MeshService._();

  /// The content-addressed store every file lane ends in, once the mesh is
  /// up (null before). Hosts hand it to whatever serves files by reference.
  MediaArchive? get media => _media;
  MediaArchive? _media;

  // Politeness (docs/mesh.md §7): the beacon interval adapts to channel
  // load — quiet streets get chatty beacons, saturated streets get
  // presence-only whispers. _beaconInterval is the quiet-street floor.
  static const Duration _beaconInterval = Duration(seconds: 30);
  static const Duration _beaconTtl = Duration(seconds: 70);
  static const Duration _triggerDebounce = Duration(seconds: 4);

  final DateTime _startedAt = DateTime.now();

  // `lifetime:` (docs/XPRS.md section 10.5): cumulative service seconds saved
  // by every PREVIOUS run; the current figure is this plus the uptime. Loaded
  // once (a re-entrant start() must not fold the running uptime back into the
  // base, or the total double-counts), saved from the sweep timer.
  int _lifeBaseSec = -1;

  MeshTable? _table;
  bool _canAdvertise = false;

  /// Whether this node may transmit, not merely scan. Readable so a restart
  /// (a callsign change, XPRS.md 6.4.1) can keep the state it already had:
  /// [start] only ever RAISES it, so re-passing the current value is a no-op.
  bool get canAdvertise => _canAdvertise;
  bool _running = false;
  Timer? _beaconTimer;
  Timer? _lanBeaconTimer;
  Timer? _sweepTimer;
  Timer? _triggerTimer;
  // Power is read in ONE place, PowerState. This service kept its own
  // battery_plus subscription that disagreed with it on "connected, not
  // charging", and refreshed the percentage only on a charge-state event, so
  // a phone unplugged at 90% stayed "90%" until it was plugged in again and
  // dialBudgetLow() never fired.
  bool get _powered => PowerState.instance.isPowered;
  int get _batteryPct => PowerState.instance.batteryLevel;
  int _beaconsHeard = 0;

  // Channel-load meter: BLE5 frames heard in a sliding minute (fed by
  // BleService for every inbound frame, any subtype). Drives politeness.
  final List<DateTime> _heardStamps = [];

  /// Called by the transport for every inbound BLE5 frame.
  void noteChannelActivity() {
    final now = DateTime.now();
    _heardStamps.add(now);
    if (_heardStamps.length > 600) _heardStamps.removeRange(0, 100);
  }

  /// Frames/second heard over the last minute.
  double channelLoad() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 60));
    _heardStamps.removeWhere((t) => t.isBefore(cutoff));
    return _heardStamps.length / 60.0;
  }

  /// Politeness tier: 0 quiet, 1 busy, 2 saturated (docs/mesh.md §7).
  /// Powered nodes back off LAST (they are the useful chatter).
  int politenessTier() {
    final load = channelLoad();
    final saturated = _powered ? 5.0 : 3.0;
    final busy = _powered ? 2.0 : 1.0;
    if (load >= saturated) return 2;
    if (load >= busy) return 1;
    return 0;
  }

  /// Effective beacon interval for the current tier.
  ///
  /// An empty room (no XPRS radio heard for five minutes, PowerState.alone)
  /// is beaconed every three minutes, docs/mesh.md 7's "stable/idle" band:
  /// the beacon is what lets a newcomer find us, and a newcomer looks for a
  /// while. The first frame heard brings the 30 s cadence back.
  Duration beaconIntervalNow() => switch (politenessTier()) {
        2 => const Duration(minutes: 5),
        1 => const Duration(seconds: 90),
        _ => PowerState.instance.alone.value
            ? const Duration(minutes: 3)
            : _beaconInterval,
      };

  /// Battery dial policy: on low battery (and not charging) the node stops
  /// PULLING work for others; its own outbound mail still moves.
  bool dialBudgetLow() => !_powered && _batteryPct < 20;

  bool get isRunning => _running;

  /// Bump-on-change revision so UI layers can cheaply poll for updates.
  int revision = 0;

  /// Set by BleService: a beacon sighting reports that this peer is NEARBY.
  ///
  /// It does NOT report where to dial it, and the claim that it did — "a GATT
  /// connect needs only the address" — was wrong. The address a beacon carries
  /// is the extended advertising set's MAC, and that set is deliberately
  /// non-connectable (`Ble5.kt`), so a connect to it ends in
  /// `GATT_CONNECTION_TIMEOUT(147)` thirty seconds later. Only the peer's own
  /// connectable presence advert or a completed MSP HELLO gives a dialable
  /// address; see `BleService._verifiedAddr` and
  /// `MeshCustodyDelegate.undialableReason`.
  void Function(String callsign, String addr)? onPeerSighting;

  /// The live table (null before start). M2 custody reads routes/neighbors.
  MeshTable? get table => _table;

  /// Our mesh identity ('' before the profile loads).
  ///
  /// The name we AIR: an operator's licensed callsign when they have one, else
  /// the one their key derives (XPRS.md 6.4.1). One name on the air.
  String get tableCallsign => _table?.selfCallsign ?? '';

  /// True when [p] verifies under the key this station holds for its
  /// author. Our own packets are ours: a station never hears its own
  /// identity, and it signed them a moment ago.
  /// [_signedByItsAuthor]'s curve, on the crypto worker: null when there is
  /// nothing to work out here (our own, a moderator's act, a key not held,
  /// a verdict already known).
  Future<void>? _warmAuthorSig(XprsPacket p) {
    final from = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    if (from.isEmpty || p.type == 'moderate') return null;
    final key = XprsArchive.instance.keyResolver?.call(from);
    if (key == null || xprsVerdictKnown(p, key)) return null;
    return xprsWarmVerdict(p, key);
  }

  bool _signedByItsAuthor(XprsPacket p) {
    final from = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    if (from.isEmpty) return false;
    if (from == NostrCrypto.bareCallsign(tableCallsign).toUpperCase() ||
        _aliases.contains(from)) {
      return p.has('sig');
    }
    // A removal in the public rooms is its moderator's by the listed key,
    // whatever this station knows of the callsign it wears (10.10.3).
    if (p.type == 'moderate' && XprsPublicModerators.shaped(p)) {
      return XprsPublicModerators.instance.removed
          .contains((p['r'] ?? '').trim().toLowerCase());
    }
    return xprsVerify(p, XprsArchive.instance.keyResolver?.call(from)) ==
        XprsSigState.verified;
  }

  /// The other archivers this station can address over the internet, the
  /// ones its operator named first, then the ones that look always on
  /// (12.9.4), then every other station announcing the archive role there.
  /// Read when a packet is handed on, a few times a minute at most.
  List<String> _archiverPeers() {
    final named = <String>[
      for (final c
          in PreferencesService.instanceSync?.xprsNamedArchivers ?? const <String>[])
        NostrCrypto.bareCallsign(c).toUpperCase(),
    ];
    final deep = <String>[], rest = <String>[];
    for (final c in [
      ...RnsService.instance.announcedCallsigns(prefix: 'X3'),
    ]) {
      final base = NostrCrypto.bareCallsign(c).toUpperCase();
      if (base.isEmpty || named.contains(base)) continue;
      if (DeviceIdentity.instance.isDevice(base)) continue;
      // A station announced on Reticulum under an X3 name and not
      // yet heard saying what it serves is still asked for the rooms by the
      // catch-up; it is handed to as well, after the ones known better.
      final st = XprsMonitor.instance.stations[base];
      if (st == null) {
        rest.add(base);
        continue;
      }
      final always = xprsLooksAlwaysOn(
          callsign: base,
          services: st.services,
          bearer: st.bearer,
          count: st.count ?? 0,
          uptimeSeconds: xprsUptimeSeconds(st.uptime),
          named: const {});
      if (always) {
        deep.add(base);
      } else if (st.services.contains('archive')) {
        rest.insert(0, base);
      } else {
        rest.add(base);
      }
    }
    return {...named, ...deep, ...rest}.toList();
  }

  /// Names we no longer air but still answer to, bare and uppercase.
  ///
  /// Exactly one today: the callsign this profile's key derives, kept once the
  /// operator sets a licensed one, so a peer holding the old binding can still
  /// reach them. Empty for every profile without a licence, which means this
  /// changes nothing at all until one is set.
  Set<String> get tableAliases => _aliases;

  /// Every name this station answers to besides the one on the air [cs]: the
  /// derived X1 once a licence is active (peers that met this operator hold a
  /// binding for it, and 1:1s already under way are addressed to it), and
  /// every other issued callsign the operator holds -- one per jurisdiction,
  /// any of which a conversation may be using (XprsSelf).
  static Set<String> _aliasesFor(IwiProfile? profile, String cs) {
    if (profile == null) return const {};
    final onAir = NostrCrypto.bareCallsign(cs).toUpperCase();
    final out = <String>{};
    for (final c in profile.allCallsigns) {
      final b = NostrCrypto.bareCallsign(c).toUpperCase();
      if (b.isNotEmpty && b != onAir) out.add(b);
    }
    // The device's X3 is this station too: what is addressed to it lands here.
    final dev = DeviceIdentity.instance.callsign;
    if (dev.isNotEmpty && dev != onAir) out.add(dev);
    return out.isEmpty ? const {} : out;
  }

  Map<String, dynamic>? _deviceAdminJson;
  Map<String, dynamic>? _checkinJson;

  /// The station's check-in point on the air (11.9.1): its standing
  /// announcement, signed as the device, renewed on the minute pass while
  /// it is open ([XprsCheckinPoint.due]) and at once when its owners change
  /// it. A point that closed airs one that ends in a minute, so its pin
  /// leaves other people's maps.
  void _announceCheckinPoint() {
    final dev = DeviceIdentity.instance;
    final key = dev.scalar;
    final point = XprsCheckinPoint.instance;
    final at = XprsSharedPosition.instance.current();
    if (!dev.ready || key == null || at == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final s = point.settings;
    final wire = xprsCheckinPointWire(dev.callsign, s,
        nowTs: xprsNowTs(now),
        untilTs: xprsNowTs(
            now + (s.open ? kXprsCheckinPointForS : 60) * 1000),
        pos: xprsPosStrip(at.pos));
    final p = wire == null ? null : XprsPacket.parse(wire);
    if (p == null) return;
    point.announcedAt = now ~/ 1000;
    unawaited(XprsPublisher.instance
        .publishWire(xprsSign(p, key).encode(), verbatim: true)
        .catchError((_) => <String, String>{}));
  }

  /// How this station is doing, for its owner (XprsDeviceAdmin.status): the
  /// figures its public announcements would carry, said to the owner whether
  /// or not it announces anything.
  Map<String, String?> _deviceStatus() {
    final upSec = DateTime.now().difference(_startedAt).inSeconds;
    final media = _media;
    final archive = XprsArchive.instance;
    return {
      'uptime': xprsFmtDuration(upSec),
      if (_lifeBaseSec >= 0)
        'lifetime': xprsFmtDuration(_lifeBaseSec + upSec),
      'peers': '${XprsMonitor.instance.directlyHeard().length}',
      if (archive.ready) 'count': '${archive.dataCount}',
      if (archive.ready && media != null)
        'size': xprsStepBytes(_freeOffered(media)),
      'mail': '${_archiverFields().mail}',
    };
  }

  /// A policy command one of this device's own profiles gave its own
  /// station (the Devices wapp, on the device it is administering): decided
  /// by the same rules as one off the air, and the signed result handed to
  /// the wapps the way a heard one is.
  bool _commandToOwnDevice(XprsPacket cmd) {
    final dev = DeviceIdentity.instance;
    final key = dev.scalar;
    final api = XprsStationApi.handles(cmd);
    if (key == null ||
        !dev.isDevice(cmd['d'] ?? '') ||
        !(api || XprsDeviceAdmin.handles(cmd))) {
      return false;
    }
    final from = NostrCrypto.bareCallsign(cmd['f'] ?? '').trim().toUpperCase();
    if (!dev.localOwners().contains(from)) return false;
    if (api) {
      unawaited(XprsStationApi.instance
          .onCommand(cmd, verified: true, bearer: 'lan')
          .then((wires) {
        for (final w in wires) {
          final parsed = XprsPacket.parse(w);
          if (parsed == null) continue;
          WappDelivery.instance.deliverPacket(xprsSign(parsed, key),
              bearer: 'lan', forUs: true);
        }
      }));
      return true;
    }
    final wire = XprsDeviceAdmin.instance
        .onCommand(cmd, verified: true, bearer: 'lan');
    final parsed = wire == null ? null : XprsPacket.parse(wire);
    if (parsed == null) return false;
    final signed = xprsSign(parsed, key);
    scheduleMicrotask(() => WappDelivery.instance
        .deliverPacket(signed, bearer: 'lan', forUs: true));
    return true;
  }

  /// The profile owns its own device: a local fact, so it is written down
  /// rather than learned from a packet (XprsOwnedStations).
  void _noteDeviceOwned() {
    final dev = DeviceIdentity.instance;
    final owners = dev.owners();
    if (!dev.ready || owners.isEmpty) return;
    XprsOwnedStations.instance.learn(dev.callsign, owners.join(','), owners.first);
  }

  /// Is the device a second name beside the person's (a phone, a desktop),
  /// rather than the profile itself (a headless X3 station)?
  bool get _deviceIsSeparate {
    final dev = DeviceIdentity.instance;
    return dev.ready &&
        dev.callsign != NostrCrypto.bareCallsign(tableCallsign).toUpperCase();
  }
  Set<String> _aliases = const {};
  int _bleBeaconTurn = 0;

  /// Start the mesh node. Idempotent; safe to call again when the profile
  /// (callsign) changes — the table is rebuilt for the new identity.
  Timer? _startRetry;
  bool _wishAdvertise = false;

  Future<void> start({required bool canAdvertise}) async {
    final profile = ProfileService.instance.activeProfile;
    final cs = (profile?.wireCallsign ?? '').trim();
    if (cs.isEmpty) {
      // BLE can come up before the profile finishes loading on slow devices —
      // a silent no-op here would leave the mesh dead for the whole session.
      //
      // Keep the BEST wish while waiting, not the latest argument. On a fresh
      // device this is called from the permissions intro before any profile
      // exists, and the radio may learn it can transmit only later (the BLE5
      // probe answers once Bluetooth is on). A timer that captured its own
      // argument, or the callsign listener passing `canAdvertise` back as it
      // stood, started the node as a scan-only leaf on a phone able to beacon.
      if (canAdvertise) _wishAdvertise = true;
      _startRetry ??= Timer(const Duration(seconds: 10), () {
        _startRetry = null;
        // ignore: discarded_futures
        start(canAdvertise: _wishAdvertise);
      });
      return;
    }
    // Consumed here, once: the wish exists only for the wait above, so a later
    // refusal by the controller (setCanAdvertise(false)) is never overridden.
    if (_wishAdvertise) {
      canAdvertise = true;
      _wishAdvertise = false;
    }
    // The device's own X3, owned by the people on it (DeviceIdentity). Made
    // once per install; a station's packets about itself are signed with it.
    await DeviceIdentity.instance.ensure();
    _noteDeviceOwned();
    if (_running && _table?.selfCallsign == cs) {
      // Same name on the air, but the set of names may have changed: a
      // callsign added for another jurisdiction without switching to it must
      // still be answered to at once.
      final aliases = _aliasesFor(profile, cs);
      if (!setEquals(aliases, _aliases)) {
        _aliases = aliases;
        XprsArchive.instance.selfAlsoKnownAs = _aliases;
      }
      // Only ever RAISE this on a repeat start: a later caller that knows less
      // (the BLE5 probe had not answered when it ran) must not mute a node that
      // is already transmitting.
      if (canAdvertise && !_canAdvertise) setCanAdvertise(true);
      return;
    }
    _table = MeshTable(cs);
    // The derived callsign becomes an ALIAS the moment a licensed one starts
    // going out: every peer that has met this operator holds a binding for it,
    // and a 1:1 already on its way is addressed to it. Empty when there is no
    // licence, so this is inert for everyone else.
    _aliases = _aliasesFor(profile, cs);
    // The Reticulum receive lane tests "addressed to us" against
    // XprsArchive.selfCallsign (xprs_ingest.dart reticulum()). Set it HERE, the
    // instant the callsign is known — NOT only in the prefs/try block below.
    // Otherwise a 1:1 arriving over Reticulum during init (or when prefs is
    // null, or if MeshStore.init throws before the cascade) sees an empty self,
    // is misrouted as a third-party carry, and is refused with
    // "rns refused (no declaration)". The cascade below re-sets the same value.
    XprsArchive.instance
      ..selfCallsign = cs
      ..selfAlsoKnownAs = _aliases;
    _canAdvertise = canAdvertise;
    _running = true;

    // The custody store lives beside the other cross-wapp state
    // (…/data/mesh.zx) and re-opens when the profile changes.
    final prefs = PreferencesService.instanceSync;
    // The owner's standing answer on carrying for other people (default yes).
    if (prefs != null) {
      MeshStore.instance.carryForOthers = prefs.meshCarryForOthers;
    }
    if (prefs != null && _lifeBaseSec < 0) _lifeBaseSec = prefs.meshLifetimeSec;
    if (prefs != null) {
      final startWatch = Stopwatch()..start();
      // The stores are opened one a turn; what arrives meanwhile waits at the
      // door until everything that receives it is in place.
      PacketGateway.hold();
      Future<void> stage(String what) async {
        // Said when a stage is slow: this whole block runs on the UI isolate
        // before the app can answer a touch (performance.md section 2).
        if (startWatch.elapsedMilliseconds >= 150) {
          LogService.instance.add(
              'perf: mesh start $what ${startWatch.elapsedMilliseconds}ms');
        }
        await Future<void>.delayed(Duration.zero);
        startWatch.reset();
      }
      try {
        MeshStore.instance
            .init(wappsDataStorage(prefs).getAbsolutePath('mesh.zx'));
        await stage('custody store');
        // The heard-traffic spool (docs/XPRS.md sections 24 and 31.3) lives
        // beside the custody store and re-opens with it on profile change.
        // Its key resolver is wired by RnsService, which owns the keys.
        XprsArchive.instance
          ..selfCallsign = cs
          ..selfAlsoKnownAs = _aliases
          ..maxBytes = prefs.xprsArchiveMaxMb * 1024 * 1024
          ..maxAgeDays = prefs.xprsArchiveMaxDays
          // The spool is the only thing that checks a signature, and it does it
          // off the receive path where that work belongs. The air view badges a
          // station from ITS verdict rather than repeating the curve work on
          // the isolate that draws.
          ..onVerdict = XprsMonitor.instance.recordVerdict
          // Written on its own thread: the write, its signature checks and
          // its pruning never run on the isolate that draws (performance.md
          // 8.28).
          ..offThreadWrites = true
          ..init(wappsDataStorage(prefs)
              .getAbsolutePath('xprs_archive.zx'));
        await stage('archive open');
        // The public rooms, read on the archive's thread while the rest opens:
        // the first message handed to a chat makes it ask for all three.
        _roomsRead = Future.wait([
          for (final room in const ['local', 'regional', 'global'])
            XprsArchive.instance.warmNewest(const ['message'], room: room, limit: 200),
          // The newest statuses: whose answers are for this person is learned
          // from them at the start.
          XprsArchive.instance.warmNewest(const ['status'], limit: 60),
          // And who named this archive: every packet off the internet asks.
          XprsArchive.instance.warmCoHeld(),
          // And whether hub1 is there: every directory heard asks.
          _warmAnnounced(xprsPrimaryCallsign),
        ]);
        await xprsPrimeProfilePub();
        // A key binding lives in memory and a `t:identity` is re-announced only
        // every thirty minutes (18.1), so a restart used to leave this station
        // unable to seal a private message (9.2) or check a signature for up to
        // half an hour -- while the archive it just opened already held the
        // announcements that say so. Replay them; they are signed, so the
        // binding is re-derived rather than trusted, and no airtime is spent.
        // Closed groups keep their OWN durable store -- the group's key and its
        // t:moderate acts -- so a roster is rebuilt from the group's record and
        // not scavenged from the general archive (which never kept a cellular
        // member's key binding, so a mere restart lost the membership). Open it
        // FIRST, then replay each group from it; the keyResolver falls back to
        // this store, so the acts verify even before any announce (26.4).
        // Profile-scoped and encrypted for the reason 26.6 gives: a leaked
        // group key is permanent and cannot be rotated (the callsign derives
        // from it).
        XprsGroupKeys.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('xprs_groups.zx'));
        await stage('group store');
        // The passphrases a reader has used to open redacted text (9.2.1), so a
        // tap can try them before prompting. Same profile-encrypted store.
        XprsPassphrases.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('xprs_passphrases.zx'));
        // The groups index this station counts as an archiver (12.9.7): per
        // public group, the weeks of posts, posters and joins it filed.
        XprsGroupIndex.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('xprs_group_index.zx'));
        XprsArchive.instance
          ..onFiled = ((p, id, sig) {
            XprsGroupIndex.instance.offer(p, id, sig);
            // An archiver newly known: what waits on one is told.
            xprsNoteFiledService(p);
          })
          ..onFiledDone = XprsGroupIndex.instance.commit;
        // perf: groups -- what the index counted and what the ranking read,
        // since the last line (performance.md 8.5).
        var last = (0, 0, 0, 0, 0);
        CoreHost.perfSources['groups'] = () {
          final i = XprsGroupIndex.instance, r = XprsGroupRanking.instance;
          final now = (i.counted, i.replays, i.refusedAhead, r.fetched, r.failed);
          final d = {
            'counted': now.$1 - last.$1,
            'replays': now.$2 - last.$2,
            'ahead': now.$3 - last.$3,
            'fetched': now.$4 - last.$4,
            'failed': now.$5 - last.$5,
          };
          last = now;
          return d;
        };
        // A closed group's reading keys (xprs_group_read): what keeps its words
        // private without handing out its authority. Same profile store kind.
        XprsGroupRead.instance
          ..init(wappsDataStorage(prefs).getAbsolutePath('xprs_group_read.zx'))
          ..self = (() => XprsArchive.instance.selfCallsign)
          ..adminScalar = xprsProfileScalar
          ..adminNpub = (() {
            final pub = xprsProfilePubXonly();
            return pub == null ? null : NostrCrypto.encodeNpub(HEX.encode(pub));
          })
          ..keyOf = ((c) => RnsService.instance.pubkeyForCallsign(c))
          ..air = ((w) async {
            await XprsPublisher.instance.publishWire(w, verbatim: true);
          })
          ..onKey = ((g) => XprsKeyWait.instance.keyLearned(g));
        _groupReadSub?.cancel();
        _groupReadSub = XprsGroups.instance.changes.listen((_) {
          XprsGroupRead.instance.poke();
          // A post that waited for a group's record: it goes now, or, from
          // somebody the record does not list, is handed back (10.3).
          XprsKeyWait.instance.groupsChanged();
        });
        XprsGroupRead.instance.poke();
        // A group founded here names the person's chosen archivers as its
        // witnesses (XPRS.md 10.1, 10.6.1); never this device itself, which
        // would then vouch for its own acts.
        XprsGroupOps.chosenArchivers = () => [
              for (final c in PreferencesService.instanceSync?.xprsArchivers ??
                  const <String>[])
                if (c.trim().isNotEmpty &&
                    !XprsSelf.instance.isMine(c) &&
                    !DeviceIdentity.instance.isDevice(c))
                  c.trim().toUpperCase()
            ];
        // Who may fetch the BYTES behind a shared file: the audience of the
        // message that carried it (§11.2). The hash is public; this gates the
        // bytes. Same profile-encrypted store.
        XprsFileAcl.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('xprs_file_acl.zx'));
        // What the conversation said about each shared file (size, name,
        // which original a preview stands for), by hash. Same store.
        MediaRefIndex.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('media_refs.zx'));
        // What we sent and what became of it (13.7). Persisted, because the
        // whole point of an archiver in the middle is that a receipt arrives
        // after the sender has been away — and a sender with no row for it
        // cannot tell a delivered message from an unanswered one, so it
        // deposits another copy and keeps its ladder running.
        XprsOutbox.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('xprs_outbox.zx'));
        await stage('outbox restore');
        // Direct messages waiting for their recipient's key (6.2, 6.4: sealed
        // by default). Same profile-encrypted store: these are words. The
        // wait looks for the key on the station itself (q:identity) and on
        // the chosen archivers (12.12.1), and seals and sends on arrival.
        XprsKeyWait.instance
          ..keyFor = ((c) => RnsService.instance.pubkeyForCallsign(c))
          ..ask = ((c) {
            unawaited(XprsPublisher.instance.askIdentity(c));
            XprsFetch.instance.requestKey(c, reason: 'message waiting');
          })
          ..seal = ((dest, text, replyTo, tag) {
            final r = XprsSend.instance
                .message(dest, text, private: true, replyTo: replyTo, tag: tag);
            // A post to a PUBLIC group leaves in the clear once the group has
            // said it is public (10.7.1): that is its form, not a downgrade.
            final group = dest.trim().toUpperCase().startsWith('X5');
            if (group && r.refusal == XprsSealRefusal.notMember) {
              return XprsKeyWait.notMember;
            }
            return r.form == 'x' || (group && r.form == 'm') ? r.id : '';
          })
          ..report = ((held, peer, state, {String newId = ''}) =>
              WappDelivery.instance.deliverStatus(
                  id: held, peer: peer, state: state, newId: newId))
          ..init(wappsDataStorage(prefs)
              .getAbsolutePath('xprs_key_wait.zx'));
        // A group act whose signer we hold no key for is parked, not lost; ask
        // that station for its binding now rather than at its next periodic
        // announcement (18.1). That is the invitee's acceptance (26.3.1)
        // reaching an admin who had never heard the invitee's `t:identity`.
        XprsGroups.instance.onUnknownSigner =
            (c) => unawaited(XprsPublisher.instance.askIdentity(c));
        // The same for anything signed TO us that a wapp is handed: a
        // command from a station we have not heard announce yet.
        WappDelivery.onUnknownSigner =
            (c) => unawaited(XprsPublisher.instance.askIdentity(c));
        // The replays (identity key bindings, closed-group acts) check a
        // signature per item. Inline they froze the app for several seconds at
        // every launch, so they run in slices that hand the isolate back to the
        // event loop between items. See [_restoreFromDisk].
        unawaited(_restoreFromDisk());
        // The admission snapshot the receive funnel reads (12's three tiers).
        XprsIngest.reloadPolicy();
        // The device as a station its owners administer (11.9): who they
        // added, and the last policy command accepted, outlive a restart.
        XprsDeviceAdmin.instance
          ..load = (() => _deviceAdminJson)
          ..save = ((j) {
            _deviceAdminJson = j;
            unawaited(xprsRootStorage()
                .writeJson('station/admin.json', j)
                .catchError((_) {}));
          })
          ..serveClaim = _serveClaim
          ..nearby = ((c) => XprsMonitor.instance.heardLocally(c))
          ..setPublicArchiver = ((on) => unawaited(prefs.setXprsPublicArchiver(on)))
          ..status = _deviceStatus
          ..roomOpen = _hasRoom
          ..setRoom = ((open) => prefs.xprsRoom = open)
          ..access = XprsArchiverAccess.instance
          ..onCheckinChanged = _announceCheckinPoint
          ..onOwnersChanged = _noteDeviceOwned
          ..onOwnerAdded = XprsHistoryServer.instance.tellOwner;
        // The owner's station API (docs/station-api.md): what the machine
        // says of itself. A server adds what only it knows (its ports, its
        // public name, a restart) through the same hooks.
        XprsStationApi.instance
          ..addresses ??= xprsNetAddressItems
          ..volumes ??= (() => xprsVolumeItems(
              platform.isAndroid ? 'phone' : 'data',
              xprsRootStorage().basePath))
          ..shares = XprsArchive.instance.shares
          ..limitBytes = (() => XprsArchive.instance.maxBytes)
          ..filesBytes = (() =>
              (PreferencesService.instanceSync?.archiveQuotaGb ?? 0) * (1 << 30))
          ..setLimit = ((mb) {
            final prefs = PreferencesService.instanceSync;
            if (prefs == null) return;
            prefs.xprsArchiveMaxMb = mb;
            applyArchiveLimits();
          })
          ..clearOthers = (() async {
            await XprsArchive.instance.clearStrangers();
          });
        XprsCheckinPoint.instance
          ..load = (() => _checkinJson)
          ..save = ((j) {
            _checkinJson = j;
            unawaited(xprsRootStorage()
                .writeJson('station/checkin.json', j)
                .catchError((_) {}));
          });
        unawaited(xprsRootStorage().readJson('station/checkin.json').then((j) {
          _checkinJson = j;
          XprsCheckinPoint.instance.reload();
        }).catchError((_) {}));
        unawaited(xprsRootStorage().readJson('station/admin.json').then((j) {
          _deviceAdminJson = j;
          XprsDeviceAdmin.instance.restore();
          _noteDeviceOwned();
        }).catchError((_) {}));
        XprsHistoryServer.instance
          ..serveClaim = _serveClaim
          ..install();
        XprsCommandCourier.instance.toSelf = _commandToOwnDevice;
        // The bots this profile runs (XPRS.md 3.3): their keys, what they
        // say and what is addressed to them.
        XprsBots.instance
          ..air = ((w) async {
            await XprsPublisher.instance.publishWire(w);
          })
          ..airAsIs = ((w) async {
            await XprsPublisher.instance.publishWire(w, verbatim: true);
          })
          ..bind = ((c, k) => XprsIngest.onIdentity?.call(c, k))
          ..lx = (() => ourLxmfDest?.call())
          ..holds = (() => [
                for (final c in XprsCatchup.instance.mailboxHoldCsv().split(','))
                  if (c.trim().isNotEmpty) c.trim(),
              ])
          ..askKey =
              ((c) => unawaited(XprsPublisher.instance.askIdentity(c)))
          ..handTo = XprsPublisher.instance.handTo
          ..receiptHolders = ((source, bot) =>
              XprsMailbox.instance.receiptFanout(source, selfBase: bot));
        XprsMailbox.instance.alsoOurs = XprsBots.instance.runs;
        // The radios on USB (XPRS.md 11.7.1): each an X4 this machine speaks
        // for, and a gateway for what is said on its frequency.
        final router = XprsRouter.instance
          ..join(XprsAsNetwork())
          ..joinAccount(XprsLxmfBridge.instance)
          ..sayInRoom = XprsBots.instance.answer;
        XprsBots.instance.onCarried = (p, bot) => router.overheard(p, gateway: bot);
        XprsBridges.instance.joinRouter((w) => unawaited(XprsPublisher.instance.publishWire(w)));
        XprsSend.onBroadcast = (p) => router.overheard(p, own: true);
        RadioService.instance
          ..air = ((w) async {
            await XprsPublisher.instance.publishWire(w);
          })
          ..pass = ((w) async {
            await XprsPublisher.instance
                .publishWire(w, verbatim: true, onlyBearers: const {'lan', 'ble5'});
          })
          ..bind = ((c, k) => XprsIngest.onIdentity?.call(c, k));
        unawaited(RadioService.instance.start().catchError((Object e) {
          LogService.instance.add('radio: not started: $e');
        }));
        unawaited(XprsBots.instance
            .ensure(reload: true)
            .then((_) => XprsBots.instance.announceAll())
            .catchError((_) {}));
        await stage('services');
        XprsGossip.instance
            .init(wappsDataStorage(prefs).getAbsolutePath('xprs_gossip.zx'));
        await stage('gossip');
        // Who each key is and how its holder is reached (XprsPeople): inside
        // the profile, encrypted with it, since it holds people's addresses.
        // In memory when the profile is still locked.
        await XprsPeople.instance
            .initLater(wappsDataStorage(prefs).getAbsolutePath('people.zx'));
        await stage('people');
        if (prefs.xprsAlwaysOn) {
          // 12.9.4: the table stops being pocket-sized.
          XprsGossip.instance.maxBytes = 256 * 1024 * 1024;
        }
        // 12.8.1: deliver the moment the recipient is heard. The funnel
        // reports every direct hearing; this receiver throttles per
        // callsign, checks for held mail, and fires the right lane --
        // the session scheduler for BLE peers, a verbatim re-air for
        // bearers with no session (LAN, rns).
        XprsIngest.onDirectHeard = _onDirectHeard;
        XprsMonitor.instance.onBack = MeshStore.instance.releaseAfresh;
        // Mail for a third party off the rns lane: park it exactly as the
        // radio lanes do (custody, 12.7), then let 12.8.1 move it toward
        // the recipient's declared mailbox or freshest gossip gateway.
        XprsIngest.onCarry = (wire, target) {
          MeshCustodyDelegate.onAirFrame(
              Uint8List.fromList(utf8.encode(wire)),
              outbound: false);
          unawaited(XprsForwarder.instance.maybeForward(target, wire,
              selfBase: NostrCrypto.bareCallsign(tableCallsign)));
          // 12.8.3 step 1 on a served visitor's behalf: a browser on this
          // station's page has no archiver of its own, so the station it
          // stands next to leaves the copy with ITS archivers, verbatim,
          // after the same window its own mail gets.
          final author = XprsPacket.parse(wire)?['f'] ?? '';
          if (author.isNotEmpty &&
              XprsArchive.instance.servesVisitor(author)) {
            XprsMailbox.instance.armDeposit(wire, onBehalf: true);
          }
          // 13.0.2: the recipient is on a socket right now — deliver, do
          // not wait for the minute sweep.
          if (XprsLinePeers.instance.isConnected(target)) {
            unawaited(XprsMailbox.instance.sweepHeld());
          }
        };
        // Two handlers want t:result: the history poller and the file fetch.
        // Chained rather than replaced — the hook is a single slot, and a
        // second assignment would silently unhook the first.
        // A verified receipt ends custody — here and on every other holder
        // that hears it (§13.7.1, §12.8.1). Before this nothing composed or
        // consumed one, so a parked row had no terminal state and the store
        // grew to its quota: measured at 1739 parked, 0 purged, 0 delivered.
        XprsIngest.onReceipt = (p) {
          final r = XprsReceipt.release(p, selfCallsign: tableCallsign);
          if (r == null) return; // unverifiable changes nothing (13.7.1)
          final id = r.id;
          final n = MeshStore.instance.purgeAm(id);
          if (n > 0) {
            XprsReceiptCounters.released += n;
            MeshCustodyCounters.purged += n;
            LogService.instance.add(
                'Mesh: receipt from ${p['f']} released $n held copy of $id');
          }
          // Remember it even when we held nothing: a copy that reaches us
          // AFTER the receipt must not be parked all over again.
          MeshStore.instance.recordReceivedAm(id);
          XprsEmailSender.instance.confirm(id, p['f'] ?? '');
          // Overheard, a receipt for somebody else says nothing about us.
          if (XprsSelf.instance.isMine(p['d'] ?? '')) {
            XprsHubAsk.instance.confirmed(p['f'] ?? '');
          }

          // AND TELL WHOEVER SENT IT. Releasing custody is only half of what
          // a receipt is for: the other half is the sender learning that the
          // message arrived, and being able to stop retrying it. Until now a
          // verified receipt purged a store row and stopped, so the tick a
          // person sees was asserted by the wapp rather than reported by the
          // core (docs/message-receive.md section 10).
          XprsOutbox.instance.noteReceipt(id,
              state: r.state, peer: (p['f'] ?? '').trim().toUpperCase());
        };
        // A reachability test answers on the lane it arrived on (§12.0: the
        // packet that just came over it is the freshest evidence of a working
        // path back). The funnel composes and signs; airing is the publisher's.
        // The bridge shares the digipeater's §13 decision and its one way onto
        // a bearer, so a relayed packet is decided and aired in one place
        // whichever of the two carried it.
        XprsBridge.instance.relayable = _relayable;
        XprsBridge.instance.air = airOnLane;
        // Asked for every packet heard on the LAN, so the answer is kept
        // half a minute: the monitor builds a map of everything it knows of
        // a station to give it (performance.md 8: count per packet).
        final hearsMemo = <String, (int, bool)>{};
        XprsBridge.instance.hearsOn = (call, lane) {
          final now = DateTime.now().millisecondsSinceEpoch;
          final key = '$call|$lane';
          final had = hearsMemo[key];
          if (had != null && now - had.$1 < 30000) return had.$2;
          final st = XprsMonitor.instance.stationJson(call);
          final last = st != null && st['lastDirectMs'] is int
              ? st['lastDirectMs'] as int
              : 0;
          final on = st != null && st['bearers'] is List
              ? st['bearers'] as List
              : const [];
          final yes = on.contains(lane) && now - last < 10 * 60 * 1000;
          if (hearsMemo.length >= 256) hearsMemo.remove(hearsMemo.keys.first);
          hearsMemo[key] = (now, yes);
          return yes;
        };
        // Heard on a lane at all, through relays too, in the last ten
        // minutes: a station behind a Bluetooth-only board is on Bluetooth.
        XprsBridge.instance.reachesOn = (call, lane) {
          final now = DateTime.now().millisecondsSinceEpoch;
          final key = 'r|$call|$lane';
          final had = hearsMemo[key];
          if (had != null && now - had.$1 < 30000) return had.$2;
          final st = XprsMonitor.instance.stationJson(call);
          final on = st != null && st['bearers'] is List
              ? st['bearers'] as List
              : const [];
          final last = st != null && st['lastMs'] is int
              ? st['lastMs'] as int
              : 0;
          final yes = on.contains(lane) && now - last < 10 * 60 * 1000;
          if (hearsMemo.length >= 256) hearsMemo.remove(hearsMemo.keys.first);
          hearsMemo[key] = (now, yes);
          return yes;
        };
        XprsIngest.onAnswerPing = (wire, bearer) {
          unawaited(XprsPublisher.instance
              .publishWire(wire, verbatim: true, prefer: bearer));
        };
        XprsIngest.onResult = (p) {
          XprsCatchup.instance.onResult(p);
          XprsFileFetch.instance.onResult(p);
          XprsCommandCourier.instance.onResult(p);
          XprsMailbox.instance.noteResult(p);
          XprsFetch.instance.onResult(p);
          // A group's standing ask to its witness. StationHost.run chains
          // it too, but this assignment replaced that hook whenever the mesh
          // started second (the desktop), and the mirror never heard an
          // answer: the same group was asked again every minute and the
          // others never. An answer it already settled is ignored.
          XprsGroupMirror.instance.onResult(p);
        };
        // A station's archived conversation, fetched on demand (12.6): the
        // rows it brings are counted at the door and kept because they were
        // asked for; the poller and the fetch wait for each other's asks.
        // So are a mirrored group's (the station host may have wired its
        // part first: set whole here, never dropped by the order).
        XprsIngest.askedFor = (p) =>
            XprsFetch.instance.askedFor(p) ||
            XprsGroupMirror.instance.askedFor(p);
        // So does a group's standing ask to its witness, made as the person.
        XprsCatchup.instance.externalBusy = () =>
            XprsFetch.instance.askOut || XprsGroupMirror.instance.askOut;
        XprsGroupMirror.instance.peerBusy =
            (peer) => XprsCatchup.instance.busyWith(peer);
        // A history page is counted at the receive door, every packet of it
        // whoever wrote it and whether or not this station keeps it: the
        // cursor of a 206 continuation is the oldest packet received
        // (XPRS.md 11.2.1).
        XprsIngest.onHeardAny = (p) {
          XprsCatchup.instance.noteHeard(p);
          XprsFetch.instance.noteHeard(p);
          XprsRouter.instance.overheard(p);
        };
        // A message addressed to us, heard on ANY bearer, goes to the courier
        // for verification, unsealing and delivery to the inbox. Before this
        // the only route ran through the BLE 0x41 custody tap, so anything a
        // station replayed on 0x58 — which is every history replay — was
        // archived and never seen again.
        // A wapp's packets are checked on the crypto worker before they are
        // handed on, not on this isolate (performance.md 8.34).
        WappDelivery.verifyOffThread = true;
        // And each wapp takes an event in a turn of its own.
        WappEventBroker.ownTurns = true;
        XprsIngest.onDeliver = (p, bearer) {
          // Said to this station and meant for whom it spoke for: the router's.
          if (XprsRouter.instance.isAnswer(p)) return;
          // This IS the funnel's delivery hook (XprsIngest.onDeliver): the
          // packet has already come through the door to get here.
          // arch-ignore: one-receive-door this is the funnel's own delivery hook
          MeshCourier.instance.deliverXprs(MeshFrame.fromXprs(p), via: bearer);
        };
        // The person's key for a Telegram Mini App their own Telegram
        // account opened (XprsKeyHandover): what it needs from this host.
        XprsKeyHandover.instance
          ..enabled = (() => PreferencesService.instanceSync?.telegramShareIdentity ?? true)
          ..ownCall = (() => ProfileService.instance.activeProfile?.wireCallsign ?? '')
          ..ownTelegram = () {
            final live = XprsPublisher.ownIdentities[XprsIdType.telegram]?.call();
            if (live != null && live.isNotEmpty) return live.first;
            final me = ProfileService.instance.activeProfile?.npub;
            if (me == null) return null;
            final stated = XprsPeople.instance
                .valuesOf(me, XprsIdType.telegram, min: XprsIdEvidence.signed);
            return stated.isEmpty ? null : stated.first;
          }
          ..send = (wire) async {
            await XprsPublisher.instance.publishWire(wire, verbatim: true);
            await XprsMailbox.instance.depositIfUnanswered(wire);
          }
          ..tell = (text) {
            CoreHost.notify(XprsNotification(
                level: NotificationLevel.info,
                title: 'XPRS identity',
                body: text,
                source: 'core:identity',
                tag: 'key-handover'));
          };
        // A message opened while no wapp was subscribed reached nobody, and
        // the plaintext of a sealed 1:1 is kept nowhere: the courier holds it
        // and offers it again the moment a door opens.
        MeshCourier.instance.listenForDoors();
        XprsIngest.onKeyLearned = (c) {
          MeshCourier.instance.keyLearned(c);
          XprsArchiverPush.instance.keyLearned(c);
          XprsHosting.instance.keyLearned(c);
        };
        // Poll every station in reach once a minute, off the native heartbeat
        // so it survives a pocket (docs/performance.md section 8.2).
        // E-mail is asked for, of the gateway of the person's address.
        XprsCatchup.instance.emailBox = () {
          final e = XprsEmailBridge.instance;
          return e.mayReceive && e.gateway.isNotEmpty && e.address.isNotEmpty
              ? (gateway: e.gateway, address: e.address)
              : null;
        };
        XprsCatchup.instance.start(cs);
        await stage('handlers');
        final mediaArchive = MediaArchive.forDirectory(
            wappsDataStorage(prefs).getAbsolutePath(''));
        _media = mediaArchive;
        // The one entry point for getting a file's bytes: it checks the
        // archive first, picks the lane by size and reachability, reports
        // progress. Every lane ends in this archive, so onPut is where "the
        // file is here now" is said once — to whoever asked (MediaFetch) and,
        // through the core.media topic, to the wapps.
        mediaArchive.onPut = (sha, size, ext) {
          MediaFetch.instance.notePut(sha, size, ext);
          // 12.9.2: an always-on archiver says which files it holds.
          XprsFileIndex.instance.landed(sha, size, ext);
        };
        XprsFileIndex.instance
          // A closed archiver (XprsArchiverAccess) keeps its circle's words
          // to itself: nothing is handed to other archivers.
          ..enabled = (() =>
              (PreferencesService.instanceSync?.xprsAlwaysOn ?? false) &&
              !XprsArchiverAccess.instance.closed)
          // Which files this archiver holds is the archive's word: said as
          // the device's X3, the name a holder is asked by (cmd:file d:X3).
          ..self = (() => XprsArchive.instance.archiverName)
          ..publish = ((c) => unawaited(XprsPublisher.instance.publishWire(c)))
          ..keep = ((sha, holder) =>
              mediaArchive.addSource(sha, 'callsign', holder))
          ..prune = ((n) => mediaArchive.pruneSources('callsign', n))
          ..holdersOf =
              ((sha) => xprsKnownHolders(mediaArchive, sha, max: XprsFileIndex.maxHolders))
          ..verified = _signedByItsAuthor
          ..warm = _warmAuthorSig;
        // Every lane says when its bytes move, so a progress bar redraws on
        // arrival instead of polling (MediaFetch.noteBytes coalesces).
        XprsInlineAsm.instance.onBytes = MediaFetch.instance.noteBytes;
        MeshBulkSpool.instance.onInboundBytes = MediaFetch.instance.noteBytes;
        RnsService.instance.onFileFetchProgress =
            (hash) => MediaFetch.instance.noteBytes(
                base64Url.encode(hash).replaceAll('=', ''));
        MediaFetch.instance
          ..archive = (() => mediaArchive)
          ..selfCallsign = (() => tableCallsign)
          // Asked who holds a file nobody is known to hold (12.9.2): the
          // ones this device chose, then those it knows by announcement.
          ..archivers = (() {
            final chosen = PreferencesService.instanceSync?.xprsArchivers ?? const <String>[];
            List<String> of(Iterable<String> known) =>
                xprsMapSources(chosen: chosen, known: known.toList())
                  ..removeWhere(DeviceIdentity.instance.isDevice);
            // No more are asked than that; the list of all is not read for it.
            final mine = of(const []);
            return mine.length >= MediaFetch.askArchivers
                ? mine
                : of([for (final k in xprsKnownArchivers()) k.callsign]);
          })
          // A public file is asked of its sender's declared archivers before
          // the sender (archiver.md, "Attachments of public messages").
          ..archiversOf = ((call) => xprsArchiversByLink([
                for (final c in XprsArchive.instance.holdersFor(call))
                  if (!DeviceIdentity.instance.isDevice(c)) c,
              ]))
          ..ownArchivers = (() => xprsArchiversByLink([
                for (final c in PreferencesService.instanceSync?.xprsArchivers ??
                    const <String>[])
                  if (!DeviceIdentity.instance.isDevice(c)) c,
              ]));
        // What the wire says about a shared file (§7.7.1): the size a receiver
        // decides with, and the name, read from the store at send time.
        XprsFileLift.meta = (sha) {
          final m = mediaArchive.getMeta(sha);
          return m == null ? null : (size: m.size, name: m.name);
        };
        // A picture too big for the packet lane travels as its preview; the
        // original is named by the companion description (§7.7.1).
        MediaPreviews.instance.archive = (() => mediaArchive);
        // A bubble drawing a preview is told when its original is named.
        MediaRefIndex.instance.onOriginal = MediaFetch.instance.noteDescribed;
        // Pictures (6.3.2): ours goes on the air when the profile changes,
        // theirs are fetched through MediaFetch, so it starts once the
        // archive both of those use is in place.
        XprsProfiles.instance.start();
        XprsFileLift.preview = (sha) {
          final p = MediaPreviews.instance.previewOf(sha);
          return p == null ? null : '$p.jpg';
        };
        // A file this station just shared: what happens to the BYTES.
        //
        // Small enough for the packet lane and addressed to one station: send
        // it now, so it arrives with the words even across a public hub, which
        // is the one lane that crosses one (§7.7.6). Larger: offer it on the
        // bulk lane only where a link actually exists — a photo pushed at a
        // peer reachable only over BLE jams a channel everyone shares — and
        // let the recipient ask when it wants it. Either way advertise the
        // hash, so any holder can serve it later (§12.9.2).
        // The bytes behind our own publications' files go to the archivers
        // the publication goes to (12.9.2, XprsPublisher._placeFile), over the
        // Reticulum file deposit; the archiver advertises itself as a holder.
        // Bounded: a file larger than this is left for holders to be asked
        // for, rather than read whole into memory and pushed unasked.
        XprsPublisher.instance.depositFileTo = (archiver, fileValue) async {
          final ref = MediaRef.parse('file:$fileValue');
          if (ref == null) return false;
          final meta = mediaArchive.getMeta(ref.sha256);
          if (meta == null || meta.size > XprsPublisher.archiverFileMax) return false;
          final bytes = mediaArchive.get(ref.sha256);
          if (bytes == null) return false;
          return RnsService.instance
              .depositFileToCallsign(bytes, ref.ext, archiver);
        };
        // `ph:` on a file's description: the piece list this station cut
        // for it (none for a file of one piece).
        XprsSend.pieceListRef = (fileRef) async {
          final sha = xprsFileSha(fileRef);
          return sha == null
              ? null
              : RnsService.instance.pieceListRefFor(sha);
        };
        XprsSend.onFileShared = (fileValue, dest, {original}) {
          final ref = MediaRef.parse('file:$fileValue');
          if (ref == null) return;
          final meta = mediaArchive.getMeta(ref.sha256);
          final sha = xprsFileSha(fileValue);
          if (sha != null) {
            unawaited(RnsService.instance.dhtPublish(_hexBytes(sha)));
          }
          // The ORIGINAL behind a preview is what a tap asks for, and it is
          // never the hash that went out with the words. Advertised here or
          // the far station asks a network that never heard of the file.
          final origSha =
              original == null ? null : xprsFileSha(original);
          if (origSha != null) {
            unawaited(RnsService.instance.dhtPublish(_hexBytes(origSha)));
          }
          if (dest.isEmpty || meta == null) return; // a broadcast: members pull
          // An open group is public as well: its file went once to one of
          // our archivers (XprsPublisher._placeFile) and readers pull it
          // from there. Pushing it to every member and archiver too sent a
          // 32 KB picture as 353 packets to each (archiver.md, one upload).
          if (xprsIsOpenGroupName(dest)) return;
          final self = tableCallsign.trim().toUpperCase();
          if (self.isEmpty) return;
          if (meta.size <= kInlineMaxBytes) {
            final bytes = mediaArchive.get(ref.sha256);
            if (bytes != null) {
              XprsInlineSender.instance
                  .send(bytes, from: self, to: dest, ext: ref.ext);
            }
            return;
          }
          final lanes = XprsPublisher.instance.reachableLanes(dest);
          final linked = lanes.contains('ble5') || XprsLan.instance.peerCount > 0;
          if (linked && MeshBulkSpool.instance.ready) {
            MeshBulkSpool.instance.enqueueFromArchive(ref.token, dest, self);
          }
        };
        await stage('media');
        MeshBulkSpool.instance.init(
            wappsDataStorage(prefs).getAbsolutePath('mesh/bulk'), mediaArchive);
        MeshBulkSpool.instance.sweep();
        await stage('spool');
        // Any archiver serves the chat media it holds on `cmd:file`, blossom
        // style (§12.9.2). The lookup is a MediaArchive metadata read by
        // digest — no blob load, so it is UI-isolate-safe (docs/architecture.md
        // §2); the bytes go out on the bulk lane. Update-mirror artifacts keep
        // their own resolver (the chain consults both).
        XprsFileServer.instance.addResolver((shaHex) {
          final meta = mediaArchive.getMeta(shaHex);
          if (meta == null) return null;
          return XprsHeldFile(
            archiveToken: 'file:${meta.sha256}.${meta.ext}',
            shaHex: shaHex,
            size: meta.size,
            name: meta.name ?? meta.sha256,
            ext: meta.ext,
          );
        });
        // The bytes are gated by the file's audience (§11.2): a public file to
        // anyone, a private one only to a caller whose signature verifies as a
        // member/participant. An unbound hash is public.
        XprsFileServer.instance.authorize =
            (sha, requester, {required bool sigVerified}) {
          if (XprsFileAcl.instance.isOpen(sha)) return true;
          if (!sigVerified) return false; // a private file needs a proven caller
          return XprsFileAcl.instance.authorized(sha, requester);
        };
        // The seeder index (§12.9.2): a `q:have` MISS names who else holds the
        // bytes, from the MediaArchive `sources` table (callsign holders we
        // learned from gossip or a re-seed). A large archiver bridges this to
        // the provider-record/DHT lookup (Phase E) so a hash resolves network-
        // wide; a leaf answers with what its own store knows.
        XprsFileServer.instance
          ..holderIndex = ((shaHex) => {
                // The archiver's index first (12.9.2: who holds it, from
                // their own records and the collections they announced),
                // then what this store learned from answers.
                for (final h in XprsHolderIndex.instance?.holdersOfAny(shaHex) ??
                    const <XprsHolding>[])
                  h.holder,
                ...xprsKnownHolders(mediaArchive, shaHex),
              }.take(XprsHolderIndex.maxHoldersAnswered).toList())
          ..holderSize = ((shaHex) => XprsHolderIndex.instance?.sizeOf(shaHex))
          // Nobody known to hold it: the archivers that hand records here,
          // newest first, then the ones a fetch here would ask.
          ..otherArchivers = (() => [
                ...XprsArchiverPush.instance.handers.reversed,
                ...?MediaFetch.instance.archivers?.call(),
              ]);
        // A station that answered `202` holds the file: remembered as a
        // source, or the index above has nothing to say.
        XprsFileFetch.instance.onHolder = (shaHex, holder) =>
            mediaArchive.addSource(shaHex, 'callsign', holder.toUpperCase());
        XprsFileFetch.instance.holderNamed = (holder, namedBy) =>
            XprsFetch.instance.requestKeys(holder,
                reason: 'holder of a wanted file', first: [namedBy]);
        // One of a person's archivers copies the attachment of their public
        // message from the person's other archivers, the person's own device
        // last (archiver.md, "Attachments of public messages"), as far as
        // this archiver's own policy allows.
        XprsAttachmentCopy.instance
          ..self = (() => XprsArchive.instance.archiverName)
          ..archiversOf = ((call) => XprsArchive.instance.holdersFor(call))
          ..metered = xprsArchiverMetered
          ..holds = ((shaHex) => mediaArchive.has(shaHex))
          ..mayKeep = ((size) {
            final rns = RnsService.instance;
            if (!rns.hostingActive) return false;
            final cap = rns.onMeteredNetwork
                ? XprsAttachmentCopy.meteredMax
                : XprsAttachmentCopy.unmeteredMax;
            if (size > cap) return false;
            return mediaArchive.hostedStats().totalBytes + size <=
                rns.hostQuota().ceilingBytes;
          })
          ..fetch = ((holders, shaHex, ext, {lastResort = const []}) async {
            final me = XprsArchive.instance.archiverName;
            final first = holders.isNotEmpty
                ? holders.first
                : (lastResort.isNotEmpty ? lastResort.first : '');
            if (me.isEmpty || first.isEmpty) return false;
            final f = XprsFileFetch.instance.fetch(
              archiver: first,
              shaHex: shaHex,
              selfCallsign: me,
              ext: ext,
              lastResort: holders.isEmpty ? const <String>[] : lastResort,
              acceptWithin: const Duration(minutes: 3),
            );
            for (final h in holders.skip(1)) {
              unawaited(XprsFileFetch.instance.fetch(
                  archiver: h, shaHex: shaHex, selfCallsign: me, ext: ext));
            }
            return await f != null || mediaArchive.has(shaHex);
          });
        // `cmd:put` deposits are gated by the operator's archiver policy
        // (§34.3): off until a quota is set, then a direct-link neighbour or a
        // followed author gets in, under the quota ceiling. The bytes land on
        // the bulk lane; this only authorises.
        XprsFileServer.instance.admit = (from, bytes, via) => admitToArchive(
              policy: ArchiverService.instance.policy,
              tier: Tier.stranger,
              bytes: bytes,
              usedBytes: mediaArchive.hostedStats().totalBytes,
              via: via,
            );
        // §12.11: a full store refuses a deposit out loud with m:try naming a
        // peer that may have room — the other archivers this operator chose.
        // A small binary that arrived chunked across t:file packets (§7.7.6,
        // the lane a text-only transport leaves) is stored in the media archive
        // once whole and verified, so it renders like any other file: token.
        XprsInlineAsm.instance.onFile = (ref, bytes) {
          final ext = MediaRef.parse(ref)?.ext ?? 'bin';
          mediaArchive.putBytes(bytes, ext);
          LogService.instance
              .add('XPRS: inline file $ref stored (${bytes.length} B)');
        };
        // The sending half of the same lane. What this station sends it also
        // keeps (it self-hosts what it authored), bound to the pair so a
        // re-ask is served to the recipient and nobody else; and a re-ask is
        // answered from those bytes.
        XprsInlineSender.instance.store = (bytes, ext, to) {
          final token = mediaArchive.putBytes(bytes, ext);
          final sha = xprsFileSha(
              token.startsWith('file:') ? token.substring(5) : token);
          final self = tableCallsign.trim().toUpperCase();
          if (sha != null && self.isNotEmpty) {
            XprsFileAcl.instance.bind(sha,
                scope: XprsFileScope.pair, members: [self, to.toUpperCase()]);
          }
          return token;
        };
        XprsFileServer.instance.bytesOf = (shaHex) => mediaArchive.get(shaHex);
        // A transfer that went quiet before it was whole: say what we hold
        // (section 8.1's map) in a signed cmd:file, on the one send path, and
        // the sender re-sends the rest. On Android the foreground timer sleeps
        // with the app, so the native tick runs the same sweep.
        XprsInlineAsm.instance.onStalled = (from, ref, have) {
          final self = tableCallsign.trim().toUpperCase();
          if (self.isEmpty || from.isEmpty) return;
          final wire = XprsPacket.of({
            't': 'command', 'f': self, 'd': from, 'ts': xprsNowTs(),
            'cmd': 'file', 'file': ref, 'have': have,
          }).encode();
          LogService.instance
              .add('XPRS: inline $ref from $from stalled — asking for the rest');
          unawaited(XprsPublisher.instance.publishWire(wire));
        };
        CoreHost.keepAlive.addTickListener(
            () => XprsInlineAsm.instance.sweepStalled(DateTime.now()));
        // Where this station says it is: every ten minutes (a fix is asked
        // for only when the app is on screen; the place kept from the last
        // fix is said without one), when the app comes to the foreground,
        // and now, so a restart goes on saying where the station last was.
        // It used to ride on the LAN beacon alone, which a phone on mobile
        // data never sends.
        CoreHost.keepAlive.addTickListener(
            () => unawaited(XprsSharedPosition.instance.refreshIfDue()));
        PowerState.instance.addForegroundListener(
            () => unawaited(XprsSharedPosition.instance.refresh()));
        unawaited(XprsSharedPosition.instance.refresh());
        // What we adopted last time we ran. Restored BEFORE the first
        // reconsider, or that reconsider reads our own adoption as the
        // operator's choice and stands itself down.
        _adoptedArchivers = prefs.xprsArchiversAdopted;
        XprsArchiverChoice.instance.importSeen(prefs.xprsArchiverSeen);
        XprsArchiverChoice.instance.importVisits(prefs.xprsArchiverVisits);
        StationVisits.instance.onVisited = _archiveVisited;
        startTriplicate();
        // ── The archiver in the middle (12.7, 12.8.1) ────────────────────
        //
        // Three joins, and the message that started this was lost because none
        // of them existed: a copy left with an always-on station so it
        // outlives the sender, that station's duty to deliver it when it can
        // reach the recipient, and the receipt that tells it to stop. The
        // logic is in XprsMailbox (core, testable against a virtual air); what
        // belongs here is only the wiring to this device's lanes and stores.
        XprsGroupDeposit.instance
          ..store = PreferencesService.instanceSync?.store
          ..archivers =
              (() => PreferencesService.instanceSync?.xprsArchivers ?? const [])
          ..spares = _groupSpareArchivers
          ..canName = ((c) =>
              XprsPublisher.instance.canHandTo(c) ||
              RnsService.instance.lxmfDestForCallsign(c).isNotEmpty)
          ..groups = (() => XprsGroups.instance.known.toList())
          // Once per start, a group this person administers whose record
          // does not yet say where its admin is now: handed over again at
          // once, not in a week (10.3, a request to join must find the
          // admin).
          ..stale = ((g) {
            if (!XprsGroups.instance.administers(g)) return false;
            final lx = (XprsGroupAct.ownLx?.call() ?? '').toLowerCase();
            if (lx.length != 32) return false;
            return !XprsArchive.instance
                .query(types: const ['identity'], only: g, limit: 4)
                .any((r) => XprsPacket.parse('${r['wire']}')?['lx'] == lx);
          })
          ..vouches = ((g) {
            if (XprsGroups.instance.administers(g)) return true;
            final me = NostrCrypto.bareCallsign(tableCallsign).toUpperCase();
            // The roster is a replay of every act with its signature
            // checked: 330 ms a group on the C61 after start (the stall
            // watch, 2026-11-23), for groups this station could never
            // moderate. Only when some act even names it as a moderator.
            final named = XprsGroupKeys.instance
                .actsFor(g)
                .any((w) => w.contains('role:mod') && w.contains(me));
            return named &&
                XprsGroups.instance.rosterOf(g).roles[me] == XprsRole.mod;
          })
          ..record = ((g) {
            // The acts from the roster's own durable record (10.4): the
            // archive is a spool and may have let them go. The identities
            // from the archive, and for a group this person administers,
            // one signed afresh with their own key when none says where the
            // admin is now.
            final seen = <String>{};
            final out = <String>[];
            void add(Object? w) {
              if (w is String && w.isNotEmpty && seen.add(w)) out.add(w);
            }

            final ids = XprsArchive.instance
                .query(types: const ['identity'], only: g, limit: 4)
                .reversed
                .toList();
            for (final r in ids) {
              add(r['wire']);
            }
            // Signed afresh, too, when none on record says where its admin
            // is now (`lx:`, XprsGroupAct.ownLx): an identity from before
            // that, or from this device's previous address. It goes to the
            // archive here as well, so the record this station keeps is the
            // one it hands over.
            final lx = (XprsGroupAct.ownLx?.call() ?? '').toLowerCase();
            final current = lx.length != 32 ||
                ids.any((r) => XprsPacket.parse('${r['wire']}')?['lx'] == lx);
            if ((ids.isEmpty || !current) &&
                XprsGroups.instance.administers(g)) {
              final scalar = xprsProfileScalar();
              final pub = xprsProfilePubXonly();
              if (scalar != null && pub != null) {
                for (final fresh in XprsGroupAct.identities(
                    group: g,
                    npub: NostrCrypto.encodeNpub(HEX.encode(pub)),
                    scalar: scalar,
                    nick: XprsGroups.instance.nickOf(g),
                    hold: XprsGroups.instance.holdOf(g))) {
                  XprsGroups.instance.offerIdentity(fresh);
                  add(fresh.encode());
                  XprsArchive.instance.admit(fresh, bearer: 'local', own: true);
                }
              }
            }
            final acts = XprsGroupKeys.instance.actsFor(g);
            for (final w in acts.length > 96
                ? acts.sublist(acts.length - 96)
                : acts) {
              add(w);
            }
            for (final r in XprsArchive.instance
                .query(types: const ['moderate'], only: g, limit: 64)
                .reversed) {
              add(r['wire']);
            }
            return out;
          })
          ..send = ((call, wire) async {
            // Spaced, so a record is not one burst.
            await Future<void>.delayed(const Duration(milliseconds: 200));
            // The lanes with a route now first (a socket, the station
            // lane): LXMF alone named no server or board known only by its
            // station destination, and the record stayed here.
            if (await XprsPublisher.instance
                .handTo(call, wire)
                .catchError((_) => false)) {
              return true;
            }
            // Else left with the LXMF router, not awaited: it may wait for
            // a delivery proof for minutes, and the sweep waited with it
            // (C61 to X3N5K5, 2026-12-14).
            final hex = RnsService.instance.lxmfDestForCallsign(call);
            if (hex.isEmpty) return false;
            unawaited(RnsService.instance
                .wappSendTo('xprs', hex, Uint8List.fromList(utf8.encode(wire)))
                .catchError((_) => false));
            return true;
          });
        XprsMailbox.instance
          ..selfCallsign = (() => NostrCrypto.bareCallsign(tableCallsign))
          ..archivers =
              (() => PreferencesService.instanceSync?.xprsArchivers ?? const [])
          ..declared = (() => XprsCatchup.instance
              .mailboxHoldCsv()
              .split(',')
              .where((c) => c.isNotEmpty)
              .toList())
          ..since = xprsMailboxSince
          ;
        _wireOwnDevices();
        XprsMailbox.instance
          ..outboxState = ((id) => XprsOutbox.instance.stateOf(id))
          ..onDeposited = ((id, a) => XprsOutbox.instance
              .noteKept(id, a, XprsOutbox.keptHanded))
          // An e-mail address is kept by its gateway (XPRS.md 9.11.5): mail
          // to it is left there, as with any person's archive.
          ..holdersOf = ((call) => xprsIsEmailDest(call)
              ? [
                  if (XprsEmailBridge.instance.gateway.isNotEmpty)
                    XprsEmailBridge.instance.gateway
                ]
              : XprsArchive.instance.holdersFor(call))
          ..canHand = XprsPublisher.instance.canHandTo
          // A person who keeps their words only with the archivers they
          // chose leaves no spare copy with whoever is in reach.
          ..nearbyArchivers = _spareArchivers
          ..onlyChosen = (() =>
              PreferencesService.instanceSync?.xprsOnlyChosenArchivers ?? false)
          // Mobile data: copies of a message already delivered wait for a
          // link that is not metered (the device's own X3 holds it).
          ..metered = (() =>
              CapacityGovernor.instance.netKind.value == NetKind.cellular);
        // Off mobile data: what waited for it goes now. Once per process.
        if (!_unmeteredHooked) {
          _unmeteredHooked = true;
          CapacityGovernor.instance.netKind.addListener(() {
            if (CapacityGovernor.instance.netKind.value != NetKind.cellular) {
              unawaited(XprsMailbox.instance.flushWaiting());
              unawaited(XprsPersonCopies.instance.flush());
            }
          });
        }
        MeshStore.instance.mayMule = _mayMule;
        MeshStore.instance.handedTo = XprsCopyLedger.instance.has;
        XprsMailbox.instance
          // REACHABLE MEANS THIS station, not "some station".
          //
          // The first version read "a Reticulum path, OR any LAN peer at all",
          // which makes every callsign in the world reachable the moment one
          // neighbour is on the wire — and the bench duly re-aired mail to a
          // callsign that does not exist, once a minute, for ever. A LAN peer
          // counts only when the peer IS the recipient.
          //
          // And NOT a visitor known only through the web page: a browser is
          // delivered to through the page (WebChatApi reads its mail from
          // the archive) and hears no LAN datagram, so a held copy re-aired
          // for it is airtime spent on nobody. `radioOnly` leaves those out.
          ..reachable = ((call) =>
              XprsLinePeers.instance.isConnected(call) ||
              XprsLineLane.instance.connectedTo(call) ||
              RnsService.instance.reachableByCallsign(call) ||
              XprsMonitor.instance.heardDirectly(call,
                  within: const Duration(minutes: 10), radioOnly: true))
          ..here = ((call) =>
              XprsLinePeers.instance.isConnected(call) ||
              XprsLineLane.instance.connectedTo(call) ||
              XprsMonitor.instance.heardDirectly(call,
                  within: const Duration(minutes: 10), radioOnly: true))
          ..mine = XprsSelf.instance.isMine
          // A served visitor's deposit is cancelled by a receipt this
          // station HEARD for it, since the packet is in no outbox here.
          ..receiptSeen = ((id) => MeshStore.instance.wasReceived(id))
          // Only for whom the mail could leave now. A station that keeps
          // mail for hundreds of strangers asked the store for each one's
          // rows every minute, to find that nearly none of them is in
          // reach: a query per stranger on the one isolate, and a frame of
          // two seconds on the same second of every minute (measured on
          // the C61, 2026-11-23). The reachability test is a few map
          // lookups; the rows are read for those who pass it. An older ask
          // from an unreachable station is superseded when it is in reach
          // or when the store's own sweep ages it out.
          ..held = (() => [
                for (final target in MeshStore.instance.heldTargets())
                  if (XprsMailbox.instance.reachable?.call(target) ?? false)
                  for (final row in MeshStore.instance.releasableFor(target,
                      selfCallsign: NostrCrypto.bareCallsign(tableCallsign),
                      alsoSelf: _aliases))
                    if (utf8
                        .decode(row.wire, allowMalformed: true)
                        .startsWith('t:'))
                      HeldMail(
                          key: row.key,
                          target: target,
                          wire: utf8.decode(row.wire, allowMalformed: true)),
              ])
          ..noteAttempt = ((key) => MeshStore.instance.noteReleased(key))
          // Dropped for good: purged, and remembered like a receipt so a
          // copy another holder hands back is not parked all over again
          // (measured: a result bouncing between three archivers was
          // re-aired every 20 s after this holder had already let it go).
          ..drop = _dropHeld
          ..publish = ((wire) async {
            await XprsPublisher.instance.publishWire(wire, slot: 'mailbox');
          })
          // One directed lane, chosen by the core: Reticulum where the
          // station has a letterbox (which every always-on archiver does),
          // and the ordinary fan-out otherwise. The wire crosses UNCHANGED —
          // a deposit is not a relay and spends none of 13.1's hops.
          ..sendTo = ((call, wire) async {
            // A station on an open text socket (13.0.2) gets it there: the
            // one lane that is private, immediate and costs no airtime.
            // Somebody else's mail leaves marked as relayed, on every lane.
            wire = XprsPublisher.instance.relayedBy(wire);
            if (XprsLinePeers.instance.sendTo(call, wire) ||
                XprsLineLane.instance.sendTo(call, wire)) {
              return true;
            }
            final hex = RnsService.instance.lxmfDestForCallsign(call);
            if (hex.isNotEmpty &&
                await RnsService.instance.wappSendTo(
                    'xprs', hex, Uint8List.fromList(utf8.encode(wire)),
                    // Without it the same words went out again below, twice.
                    proofWithin: const Duration(seconds: 3))) {
              return true;
            }
            // A server or a board is often known only on the station lane
            // (no LXMF address under its callsign): one packet, to it.
            if (hex.isEmpty &&
                RnsService.instance.isWappStation(call) &&
                await RnsService.instance.wireToStation(
                    call, Uint8List.fromList(utf8.encode(wire)))) {
              return true;
            }
            // The directed lane failing is ordinary — a letterbox we know of
            // is not a link we have right now — and it must not end the
            // attempt: measured on the bench, the deposit reported failure
            // while the ordinary fan-out delivered the same wire to the same
            // archiver a second later. So fall through rather than give up.
            final r = await XprsPublisher.instance
                .publishWire(wire, verbatim: true, slot: 'deposit:$call');
            return r.values.any((v) => v == 'sent');
          });
        // 12.8.1, the report that arrives AFTER the mail did: a station we
        // hold mail for is reported heard somewhere new, so the forwarder
        // runs again and that reporter gets its copy. Our own hearing is not
        // a report -- release-on-hearing above delivers it ourselves.
        XprsForwarder.instance.heldFor =
            (call) => MeshStore.instance.heldWiresFor(call);
        // What this station holds is served over Reticulum's file lane too,
        // on every host: the app set it in its own autostart and the server
        // never did, so the server answered every fetch of its directory (and
        // groups index) "provider does not have the file". Kept if the host
        // already chose a source.
        RnsService.instance.fileServeSource ??= MediaFileSource(mediaArchive);
        _wireDirectory(mediaArchive);
        XprsLineLane.instance.onClientUp = (c) => unawaited(_onLineUp(c));
        RnsService.instance.onUplinkUp = () {
          XprsLineLane.instance.nudge();
          // A chosen archiver reached over the internet may be back.
          unawaited(XprsMailbox.instance.flushWaiting());
          unawaited(XprsPersonCopies.instance.flush());
        };
        // 12.9.8: an always-on public archiver hands what it takes
        // first-hand to the other archivers it knows.
        XprsArchiverPush.instance
          // A closed archiver (XprsArchiverAccess) keeps its circle's words
          // to itself: nothing is handed to other archivers.
          ..enabled = (() =>
              (PreferencesService.instanceSync?.xprsAlwaysOn ?? false) &&
              !XprsArchiverAccess.instance.closed)
          ..self = (() => NostrCrypto.bareCallsign(tableCallsign))
          ..peers = _archiverPeers
          ..verified = _signedByItsAuthor
          ..sendTo = XprsPublisher.instance.handTo
          ..reachable = XprsPublisher.instance.canHandTo
          ..sendHeld = XprsPublisher.instance.handToOrHold
          ..keyUnknown =
              ((c) => XprsArchive.instance.keyResolver?.call(c) == null)
          ..askKey = ((c, hander) => XprsFetch.instance.requestKey(c,
              reason: 'a record handed on',
              first: [if (hander.isNotEmpty) hander]))
          // What waited for a key is taken by the others that needed it
          // verified: who holds which file, and the mailbox declaration.
          ..again = ((p, bearer) {
            if (p.type == 'file') XprsFileIndex.instance.offer(p);
            if (p.type == 'mailbox') XprsArchive.instance.recordMailboxDecl(p);
          });
        // The public rooms' moderators (10.10.3): the list kept, then the
        // published one, asked for when an uplink says the site is reachable.
        unawaited(xprsSyncPublicModerators());
        // And when a public room asks who may remove there while no list is
        // held (the ask at start may have found no network).
        XprsPublicModerators.instance.onWanted =
            () => unawaited(xprsSyncPublicModerators());
        _publicModsSub?.cancel();
        _publicModsSub = RnsService.instance.uplinkUps
            .listen((_) => unawaited(xprsSyncPublicModerators()));
        // A wapp showing those rooms is told, and reads the verdict again.
        // 10.10.4: an open group's moderators. The published keys, or the
        // key bound to the act's callsign; the record kept by the archive;
        // and a removal in force deletes the message (idempotent: the
        // archive remembers what it removed).
        XprsOpenGroupMods.instance
          ..signedByListed = XprsPublicModerators.instance.signedByListed
          ..signedByAuthor = _signedByItsAuthor
          ..stored = ((g) => [
                for (final r in XprsArchive.instance
                    .query(to: [g], types: const ['moderate'], limit: 512))
                  '${r['wire'] ?? ''}',
              ]);
        _openModsSub?.cancel();
        _openModsSub = XprsOpenGroupMods.instance.changes.listen((g) {
          for (final id in XprsOpenGroupMods.instance.rosterOf(g).removed) {
            XprsArchive.instance.purgeModerated(g, id);
          }
          CoreState.instance.changed(CoreState.moderation);
        });
        _publicModsToldSub?.cancel();
        _publicModsListSub?.cancel();
        _publicModsToldSub = XprsPublicModerators.instance.removals.listen(
            (_) => CoreState.instance.changed(CoreState.moderation));
        _publicModsListSub = XprsPublicModerators.instance.listChanges.listen(
            (_) => CoreState.instance.changed(CoreState.moderation));
        XprsGossip.instance.onSighting = (call, gateway) {
          final me = NostrCrypto.bareCallsign(tableCallsign);
          if (me.isEmpty || gateway == me) return;
          unawaited(XprsForwarder.instance.retry(call, selfBase: me));
        };
        XprsFileServer.instance.depositAlternates = () => [
              for (final c
                  in PreferencesService.instanceSync?.xprsNamedArchivers ??
                      const <String>[])
                if (c.trim().toUpperCase() != cs.toUpperCase()) c.trim()
            ];
        // The internet middle for a `cmd:file` fetch (§11.2.2): when the
        // archiver is reachable off-radio, race a Reticulum/DHT/swarm fetch
        // against the bulk lane. fetchContentAddressed archives and re-seeds
        // what it gets, so we become a provider too. Writes are async — no
        // blocking I/O on the UI isolate (docs/architecture.md §2).
        XprsFileFetch.instance.internetFetch =
            (shaHex, ext, archiver, destDir) async {
          final size = XprsFileFetch.instance.exactSizeOf(shaHex);
          // A big file the caller wants on disk (an app update, a firmware
          // image) never comes through memory: by pieces, straight into the
          // destination, resumable (performance.md 8.9).
          if (destDir != null && size > kInternetToDiskBytes) {
            try {
              await fs.directory(destDir).create(recursive: true);
              final path = '$destDir$pathSeparator$shaHex'
                  '${ext.isNotEmpty ? '.$ext' : ''}';
              final ok = await RnsService.instance.fetchContentAddressedToFile(
                  _hexBytes(shaHex), path,
                  size: size, fromCallsign: archiver);
              return ok ? path : null;
            } catch (_) {
              return null;
            }
          }
          final bytes = await RnsService.instance.fetchContentAddressed(
              _hexBytes(shaHex),
              ext: ext,
              fromCallsign: archiver,
              // Pieces from several holders need the exact length; it was
              // never passed, so every fetch here was whole-file from one.
              size: size);
          if (bytes == null || bytes.isEmpty) return null;
          if (destDir != null) {
            try {
              await fs.directory(destDir).create(recursive: true);
              final path = '$destDir$pathSeparator$shaHex'
                  '${ext.isNotEmpty ? '.$ext' : ''}';
              await fs.file(path).writeAsBytes(bytes);
              return path;
            } catch (_) {
              return null;
            }
          }
          // No destination named: it is archived and re-seeded already, so the
          // token is the "path" the waiter completes on (chat reads the blob).
          return 'file:${MediaRef.hexToB64u(shaHex)}.$ext';
        };
        // The XPRS bracket around the bulk lane (section 25.2.2): the closing
        // `code:200` is aired from the sender's FILE_OK, and a requester's
        // wait ends when the bytes land and verify on this side.
        MeshBulkSpool.instance.onOriginHandedOver =
            XprsFileServer.instance.noteHandedOver;
        MeshBulkSpool.instance.onInboundComplete =
            XprsFileFetch.instance.noteInboundComplete;
        MeshBulkSpool.instance.inboundClaim =
            XprsFileFetch.instance.claimInbound;
        MeshBulkSpool.instance.selfCallsign = () => tableCallsign;
      } catch (e) {
        LogService.instance.add('Mesh: store init failed: $e');
      }
    }

    CoreHost.radio.onFrame(Ble5Subtype.mesh, _onFrame);
    CoreHost.radio.onFrame(Ble5Subtype.xprs, _onXprsFrame);
    // What to do with a packet once the funnel has seen it -- repeating and
    // beacon reading -- for every bearer, not just this radio.
    PacketGateway.onXprsPacket = _onXprsHeard;
    // A signed packet heard again (another relay's copy) skips the funnel
    // but still reaches the repeater: it is what cancels ours (13.2.1).
    PacketGateway.onRepeat = (p, bearer, wire) {
      final from = (p['f'] ?? '').trim().toUpperCase();
      final t = _table;
      if (t == null || from.isEmpty || from == t.selfCallsign.toUpperCase()) {
        return;
      }
      digipeater.heard(p, wire, bearer);
    };
    // What is too old or too much in the custody store goes once everything is
    // up: nothing at the start needs it gone.
    unawaited(_roomsRead
        .whenComplete(_readAheadDone)
        .then((_) => PacketGateway.release())
        .then((_) => MeshStore.instance.sweepSliced())
        .catchError((_) {}));
    // Leaves listen too: extended SCANNING is a separate controller capability
    // from extended advertising, so a phone that can't beacon (e.g. C61) may
    // still hear the street. Idempotent; harmless where unsupported.
    // Bounded: these calls hop to the native BLE worker thread, and an await
    // that never returns leaves the mesh unstarted, silent, and with no log
    // line to say so. Timing out here still leaves the node running — the scan
    // is re-armed by the service watchdog anyway.
    try {
      await CoreHost.radio
          .startScan()
          .timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}

    // The LAN bearer (docs/lan.md): UDP 4242, broadcast, and the only bearer a
    // desktop has. Deliberately NOT gated on `canAdvertise`, which is a
    // statement about the BLE radio — a machine that cannot beacon over
    // Bluetooth is on the wire like everything else in the building.
    unawaited(XprsLan.instance.start(selfCallsign: cs));
    _lanBeaconTimer?.cancel();
    // 300 s, matching the dongle's LAN cadence, first after 20 s — long enough
    // for an interface to have an address worth broadcasting from.
    _lanBeaconTimer = Timer(const Duration(seconds: 20), () {
      _sendXprsLanBeacon();
      _lanBeaconTimer =
          Timer.periodic(const Duration(seconds: 300), (_) => _sendXprsLanBeacon());
    });

    _beaconTimer?.cancel();
    // Adaptive cadence: a fixed 10 s tick decides whether the politeness
    // interval has elapsed (the interval itself moves with channel load).
    var lastBeacon = DateTime.fromMillisecondsSinceEpoch(0);
    _beaconTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (DateTime.now().difference(lastBeacon) >= beaconIntervalNow()) {
        lastBeacon = DateTime.now();
        _sendBeacon();
      }
    });
    _sweepTimer?.cancel();
    var sweepTick = 0;
    _sweepTimer = Timer.periodic(const Duration(minutes: 1), (_) async {
      // Each step in a turn of its own (performance.md 8.61): together they
      // held the thread that draws for 134 ms. What a step costs is said when
      // it is felt (it runs up to its first await before returning).
      final mine = _sweepTimer;
      final sw = Stopwatch()..start();
      // False when the mesh was stopped or started again meanwhile.
      Future<bool> next(String what) async {
        final ms = sw.elapsedMilliseconds;
        if (ms >= 80) LogService.instance.add('perf: mesh sweep $what took ${ms}ms');
        await Future<void>.delayed(Duration.zero);
        sw.reset();
        return identical(mine, _sweepTimer) && _table != null;
      }

      if (_table?.sweep() ?? false) revision++;
      if (!await next('table')) return;
      if (XprsCheckinPoint.instance
          .due(DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
        _announceCheckinPoint();
      }
      if (++sweepTick % 10 == 0) {
        await MeshStore.instance.sweepSliced(); // TTL + quota
        if (!await next('store')) return;
        MeshBulkSpool.instance.sweep();
      }
      // Once an hour, look whether the week is up for the callsign leases.
      if (sweepTick % 60 == 1) {
        _leasesWeekly();
        if (!await next('leases')) return;
      }
      // Deliver what we hold to recipients we can reach NOW (12.8.1). The
      // release-on-hearing trigger covers the station that speaks to us, which
      // is the right rule on a radio; an always-on archiver mostly never hears
      // its recipients speak, it simply gains a path to them, and without this
      // minute it would hold their mail for ever while they sat online.
      if (!await next('spool')) return;
      unawaited(XprsMailbox.instance.sweepHeld());
      if (!await next('held')) return;
      // 12.8.1: mail that found no lane toward its holder is tried again.
      unawaited(XprsForwarder.instance
          .retryPending(selfBase: NostrCrypto.bareCallsign(tableCallsign)));
      // A group's record to this station's archivers (10.9.2): one group
      // and one archiver a minute at most, each pair once a week.
      unawaited(XprsGroupDeposit.instance.tick());
      if (!await next('groupDeposit')) return;
      // A public archiver's directory (12.9): recomposed every ten minutes
      // (the announcer's own gate), announced only when it changed.
      unawaited(XprsDirectoryAnnouncer.instance.tick());
      if (!await next('directory')) return;
      // Who we hear, repeated to our archivers on its period (12.1).
      _reportHeard();
      if (!await next('reportHeard')) return;
      // Who we lean on, reconsidered every minute (12.3). Cheap — a scan of a
      // station table that is bounded at a few hundred entries — and the first
      // minutes are exactly when it matters: a phone that has just met the
      // network should not spend five of them with nowhere to leave its mail.
      _reconsiderArchiver();
      if (!await next('archiver')) return;
      unawaited(XprsCanonical.instance.reconsider());
      if (!await next('canonical')) return;
      triplicateSweep();
      if (!await next('triplicate')) return;
      _learnArchives();
      if (!await next('learnArchives')) return;
      if (PowerState.instance.worksForOthers) XprsHosting.instance.sweep();
      _dialArchivers();
      if (!await next('dial')) return;
      // lifetime: accumulate service time every 15 min (section 10.5). A kill
      // loses at most that tail, same trade the dongle makes with its NVS.
      if (sweepTick % 15 == 0 && _lifeBaseSec >= 0) {
        PreferencesService.instanceSync?.meshLifetimeSec =
            _lifeBaseSec + DateTime.now().difference(_startedAt).inSeconds;
      }
    });

    try {
      await _sendBeacon().timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    LogService.instance.add(
        'Mesh: started as $cs (${_canAdvertise ? "relay-capable" : "scan-only leaf"})');
  }

  /// Key bindings and group rosters come back from disk after a restart.
  ///
  /// A `t:identity` is re-announced only every thirty minutes (18.1), so a
  /// station that restarts has no key for anybody until then, though it
  /// already STORED the packets that say so: replay them, they are signed, so
  /// the binding is re-derived rather than trusted and no airtime is spent.
  /// Closed groups keep their OWN durable store (the group's key and its
  /// `t:moderate` acts), so a roster is rebuilt from the group's record and
  /// not scavenged from the general archive (26.4): each group is replayed
  /// from it, then whatever the archive still holds from before that store
  /// existed (offer() writes each verified one through, so it seeds itself).
  ///
  /// Each item is a signature check, so this runs in slices: a key learned late
  /// releases the acts parked on it ([XprsGroups.keyLearned]), the same path a
  /// live announcement takes.
  Future<void> _restoreFromDisk() async {
    try {
      await XprsArchive.instance.warmCoHeld();
      // Read before anybody needs them, on the archive's own thread: who the
      // archives are, and what the wapps follow.
      if (XprsArchive.instance.readsOffThread) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final l = await xprsKnownArchiversLater(nowMs: now);
        if (_known.isEmpty && l.isNotEmpty) {
          _knownMs = now;
          _knownNews = xprsArchiverNews.value;
          _known = {for (final k in l) k.callsign: k};
        }
        for (final k in XprsIngest.policy.followedKinds) {
          await XprsArchive.instance.warmNewest([k], limit: 200);
        }
      }
      await XprsIngest.rebindFromArchiveSliced();
      var n = 0;
      for (final g in XprsGroupKeys.instance.followedGroups()) {
        XprsGroups.instance
            .witnessedFromStore(g, XprsGroupKeys.instance.witnessedFor(g));
        n += await XprsGroups.instance
            .hydrateSliced(XprsGroupKeys.instance.actsFor(g));
      }
      n += await XprsGroups.instance.hydrateSliced((await XprsArchive.instance
              .queryLater(types: const ['moderate'], limit: 512))
          .map((r) => r['wire'])
          .whereType<String>()
          .toList()
          .reversed
          .toList());
      if (n > 0) LogService.instance.add('XPRS: replayed $n group act(s)');
    } catch (e) {
      LogService.instance.add('XPRS: could not replay stored groups: $e');
    }
    // The groups index starts from what the archive already holds (12.9.7),
    // once, after the rosters it judges posts against are back.
    try {
      await XprsGroupIndex.instance.backfill(
          ({int? untilMs}) => XprsArchive.instance.query(
              types: const ['message', 'moderate'],
              sinceMs: DateTime.now()
                  .subtract(const Duration(days: 28))
                  .millisecondsSinceEpoch,
              untilMs: untilMs,
              limit: 100));
    } catch (e) {
      LogService.instance.add('XPRS: groups index backfill failed: $e');
    }
    // The key bindings are back: what waited for one we now hold goes, and
    // the rest are looked for again.
    XprsKeyWait.instance.resume();
  }

  /// An XPRS frame on subtype `0x58` — a discovery beacon, or carried mail.
  ///
  /// Only the beacon is handled here. Mail addressed to us is already picked up
  /// by [MeshCustodyDelegate.onAirFrame] on the transport's inbound path, which
  /// is where custody decisions belong.
  void _onXprsFrame(Ble5Frame f) {
    // The radio's whole job: hand the bytes over with a label. Parsing,
    // the funnel and everything after it are the gateway's.
    PacketGateway.instance.receive(f.data,
        bearer: 'ble', lane: RxLane.advert, peer: f.addr, rssi: f.rssi);
  }

  /// What this station does with an XPRS packet once the funnel has seen it:
  /// repeat it (§13.1) and read it as a beacon. Registered on
  /// [PacketGateway.onXprsPacket] so it runs for a packet heard on ANY
  /// bearer, not only the one radio that used to call it directly.
  void _onXprsHeard(
      XprsPacket p, String bearer, String peer, int rssi, String wire) {
    final t = _table;
    if (t == null) return;
    final from = (p['f'] ?? '').trim().toUpperCase();
    if (from.isEmpty || from == t.selfCallsign.toUpperCase()) return;

    // 13.1: "repeats a packet on the medium it heard it". BLE is the one
    // bearer where not doing so leaves stations unreachable outright — two
    // phones out of range of each other have no other path — so unlike the
    // wired bearers this is on by default. Every hearing goes in, duplicates
    // included, because 13.2.1's cancel is driven by hearing the packet
    // again while our own copy waits.
    // Two different jobs, and the bearer is what separates them: repeat it on
    // the medium it came from (§13.1), and carry it to the media it has not
    // been on. Until `heard` took a bearer, only a degenerate version of the
    // first was possible.
    final sw = Stopwatch()..start();
    digipeater.heard(p, wire, bearer);
    final repeated = sw.elapsedMilliseconds;
    XprsBridge.instance.heard(p, wire, bearer);
    if (sw.elapsedMilliseconds >= 80) {
      LogService.instance.add('perf: after t:${p.type} $bearer: '
          'repeat=${repeated}ms bridge=${sw.elapsedMilliseconds - repeated}ms');
    }

    // The rest of this is beacon handling, and only a beacon is a beacon.
    if (p.type != 'observation') return;
    _xprsBeaconsHeard++;
    // `lx:` says where to write to this station (section 10.6). Hearing it is
    // not the same as being able to address it: that needs a Reticulum path,
    // which carries the peer's key and comes from an announce. So when we hold
    // no path, ask for one — ONCE, through the transport's per-destination
    // backoff, which turns this into a single question rather than a storm. The
    // peer answers with its announce and the next message goes direct instead of
    // being parked for store-and-carry.
    // The beacon states BOTH who is speaking and where to write to them, so it
    // is the one place that pairing is free and authoritative. Pass the callsign
    // along with the address: without it the host knows an LXMF destination it
    // cannot name, and every UI built on the directory falls back to showing
    // raw hex where a callsign belongs.
    //
    // Read on EVERY beacon, before the BLE-only part below: where to write to
    // a station is not a fact about one radio. An ESP32 station is heard on
    // the LAN or ESP-NOW as often as on BLE, and its `lx:` (its xprs/wapp
    // destination) is the only way a phone learns it: the public hubs pass
    // almost none of a station's announces (firmware xprs_bearer_rns).
    final lx = p['lx'];
    if (lx != null && lx.length == 32) {
      onPeerAddress?.call(lx, from);
      // And, signed, as the address the station is at now (RnsService).
      XprsIngest.onSignedLx?.call(p);
    }
    // A reading without `link:` is unanswerable and discarded (section 10.6.1);
    // one about another bearer is not evidence about this radio.
    if (!xprsReadingIsScoped(p) || p['link'] != 'ble') return;

    final peers = xprsPeers(p);
    final heard = (p['hears'] ?? '')
        .split(',')
        .where((c) => c.isNotEmpty)
        .toList();
    // Once a minute per station, or when what it says changed. A board
    // beacons and its neighbours digipeat it, so this used to be two lines a
    // second from one station: a quarter of the 200-line log, which pushed
    // out everything else (measured on a C61 beside two ESP32 stations).
    final summary = '${heard.length}/${peers ?? heard.length}';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final last = _beaconLog[from];
    if (last == null || last.$2 != summary || nowMs - last.$1 >= 60000) {
      _beaconLog[from] = (nowMs, summary);
      if (_beaconLog.length > 256) _beaconLog.remove(_beaconLog.keys.first);
      LogService.instance.add(
          'Mesh: XPRS beacon from $from ($rssi dBm) — '
          '${heard.length} of ${peers ?? heard.length} peers listed');
    }
    // The sender is by definition directly heard, so this is a sighting like
    // any other: it registers the address for dialling -- unless the packet
    // carries `via:`, in which case the address we heard it from is the
    // RELAYER's and the author may be nowhere near. Filing it under the
    // author's callsign is how the C61 spent a session believing X1VCVM lived
    // at X1WATT's address ("dropped the bad dial address" is the HELLO
    // correcting it, one dial too late).
    if ((p['via'] ?? '').trim().isEmpty) onPeerSighting?.call(from, peer);

  }

  /// A neighbour published its LXMF delivery address in a beacon and we hold no
  /// path to it. The owner turns this into a (throttled) path request, and
  /// records [callsign] as the name for [destHex].
  void Function(String destHex, String callsign)? onPeerAddress;

  /// This station's own LXMF delivery destination, for the beacon's `lx:`.
  /// Supplied by the owner — the mesh does not reach into Reticulum itself
  /// (docs/architecture.md: the transports own their own layer).
  String? Function()? ourLxmfDest;

  int _xprsBeaconsHeard = 0;

  /// When each station's beacon was last logged, and what it said then.
  final Map<String, (int, String)> _beaconLog = {};

  /// XPRS discovery beacons heard from other stations.
  int get xprsBeaconsHeard => _xprsBeaconsHeard;

  void _onFrame(Ble5Frame f) {
    final t = _table;
    if (t == null) return;
    final b = MeshBeacon.decode(f.data);
    if (b == null) return;
    _beaconsHeard++;
    final isNew = !t.neighbors.containsKey(b.callsign);
    final changed = t.ingest(b, rssi: f.rssi);
    // Only when the table actually moved. A beacon that says nothing new is
    // the common case -- they repeat on a cadence -- and republishing on every
    // one would be the 2-second poll it replaces, with extra steps.
    if (changed || isNew) CoreState.instance.changed(CoreState.meshTopology);
    if (isNew && t.neighbors.containsKey(b.callsign)) {
      LogService.instance.add(
          'Mesh: heard ${b.callsign} (${b.deviceClass.label}, ${f.rssi} dBm, reaches ${b.dv.length})');
    }
    if (f.addr.isNotEmpty) onPeerSighting?.call(b.callsign, f.addr);
    // M2: the beacon's have-bloom says what its owner already received —
    // purge any mail we're carrying FOR that owner that it claims to have.
    if (b.have.isNotEmpty) {
      final purged = MeshStore.instance.applyPeerBloom(b.callsign, b.have);
      if (purged > 0) {
        LogService.instance
            .add('Mesh: ${b.callsign} have-bloom purged $purged parked msg(s)');
      }
    }
    revision++;
    if (changed && _canAdvertise) {
      // Triggered update: topology changed — beacon early (debounced) so the
      // street converges fast, without letting a beacon storm feed itself.
      _triggerTimer ??= Timer(_triggerDebounce, () {
        _triggerTimer = null;
        _sendBeacon();
      });
    }
  }

  /// Is [callsign] a station we can hand a 1:1 to over the radio in the room,
  /// instead of sending it out to the internet?
  ///
  /// Asked of the TRANSPORT, not of `MeshTable`: the table is fed only by the
  /// 0x4D mesh beacon and this node does not air one (see [_sendBeacon]), so
  /// `neighbors` is empty between two phones and every answer taken from it is
  /// "no". The transport answers from the peer's own MSP HELLO caps plus its
  /// dial freshness — see `MeshCustodyDelegate.pointToPointOk`.
  ///
  /// The same predicate decides whether the message is COUPLED to the radio at
  /// all (`RnsService.sendLxmf` arms the courier) and whether its broadcast is
  /// then suppressed. One condition, so the two cannot disagree and strand a
  /// message that was armed but never handed over.
  bool isDirectNeighbour(String callsign) {
    if (callsign.isEmpty) return false;
    final ask = MeshSessionManager.instance.hooks.canTakeCustody;
    if (ask == null) return false;
    return ask(callsign.toUpperCase());
  }

  /// The wire to re-air for a held packet, with this station added to `via:`,
  /// or null when section 13 says it may not travel further.
  ///
  /// Section 12.8.1 is explicit that a custody hand-off is a relay in every
  /// respect that matters: "the author's packet travels byte for byte with the
  /// author's signature, `via:` gains the holder's callsign, the section 13.1
  /// budget and the section 13.2 loop check apply". The release used to re-air
  /// verbatim, which meant a receiver could not tell a relayed copy from a
  /// direct one -- the exact ambiguity that broke path evidence in
  /// `private-messages.md` section 6 -- and a re-heard copy parked all over
  /// again because nothing in it said we had already carried it.
  ///
  /// `xprsMayRelay` and `xprsWouldLoop` have existed, tested, with zero callers
  /// since they were written. These are the callers.
  /// 13.2.1's queue for the BLE radio. Wired to the same `_relayable` the
  /// 12.8.1 release uses, so the hop budget and the loop check are decided in
  /// one place whether a packet is being carried or merely repeated.
  late final XprsDigipeater digipeater = XprsDigipeater(
    relayable: _relayable,
    enabled: _mayRepeatOn,
    air: airOnLane,
  );

  /// Whether §13.1's repeat is allowed on [lane] right now.
  ///
  /// Per medium, because the media are not alike: Bluetooth is the one bearer
  /// where refusing to repeat leaves two phones in a room unable to reach each
  /// other at all, while a LAN repeat is cheap and a LoRa one is duty-cycled.
  /// The operator's switch and the publisher's bearer state both land here.
  bool _mayRepeatOn(String lane) {
    switch (lane) {
      case 'ble':
      case 'ble5':
        return digipeatBle && XprsPublisher.instance.isBearerEnabled('ble5');
      case 'lan':
        return digipeatLan && XprsPublisher.instance.isBearerEnabled('lan');
      default:
        // Reticulum is not a medium we repeat onto (§13.11.3), and no phone
        // has a LoRa radio. An unknown lane is not repeated rather than
        // guessed at.
        return false;
    }
  }

  /// THE ONE PLACE A RELAYED OR BRIDGED WIRE REACHES A BEARER.
  ///
  /// Both the digipeat and the bridge come through here, so airtime, the
  /// operator's switches and the bearer's own refusal are decided once. It
  /// used to reach into `XprsPublisher.bearers`, match `b.name != 'ble5'` and
  /// call `send` itself — which is how the repeat became BLE-only.
  Future<bool> airOnLane(String wire, String lane,
      {String slot = 'digi'}) async {
    final want = lane == 'ble' ? 'ble5' : lane;
    for (final b in XprsPublisher.instance.bearers) {
      if (b.name != want) continue;
      if (!XprsPublisher.instance.isBearerEnabled(b.name)) return false;
      if (!await b.active) return false;
      // spec QoS.md, once, for every wire that leaves by this door: what the
      // lane admits (scope, repeats, and on a metered lane what somebody
      // waits for) and what its budget allows. Shed is not an error: the
      // gate counts it, by class and reason, in the digipeater's report.
      final gate = XprsQos.of(b.name);
      final p = gate == null ? null : XprsPacket.parse(wire);
      XprsQosDecision? q;
      if (gate != null && p != null) {
        final from = (p['f'] ?? '').trim().toUpperCase();
        final own = from.isNotEmpty &&
            (from == tableCallsign.toUpperCase() ||
                from == DeviceIdentity.instance.callsign.toUpperCase());
        final c = XprsQos.contextFor(own ? null : want, own: own);
        q = gate.admit(p, c);
        if (!q.admitted) return false;
        final why = gate.mayAir(q.cls, own ? '' : from, wire.length, c.nowMs);
        if (why != XprsQosShed.none) {
          gate.countShed(q.cls, why);
          return false;
        }
      }
      final ok = await b.send(wire, part: 1, slot: slot) == XprsSendResult.sent;
      if (ok && gate != null && p != null && q != null) {
        gate.aired(p, q.cls, wire.length, DateTime.now().millisecondsSinceEpoch);
      }
      // §31.1: "a beacon is not free", and neither is a repeat. Airtime is
      // charged in _fanOut, which this path deliberately does not use — so a
      // digipeat and a bridge were spending the shared budget without ever
      // appearing in it. Charged here, once, for every wire that leaves by
      // this door.
      if (ok) XprsAirtime.instance.charge([b.name]);
      return ok;
    }
    return false;
  }

  /// The operator's switches. On by default: a phone already listens on both
  /// Bluetooth and the LAN to know who is around, so the packet is in memory
  /// either way and only the airing costs anything.
  bool digipeatBle = true;
  bool digipeatLan = true;

  String? _relayable(String wire) {
    final p = XprsPacket.parse(wire);
    if (p == null) return null;
    final self = NostrCrypto.bareCallsign(tableCallsign).toUpperCase();
    if (self.isEmpty) return null;
    // 11.4: an expired command is refused where it lands; it goes nowhere.
    if (xprsCommandExpired(p)) return null;
    // An author is not one of its own relays.
    //
    // 13 defines `via:` as "the list of callsigns that RELAYED the packet",
    // and a station does not relay what it wrote. Without this the 12.8.1
    // release put us in the `via:` of our own mail, which is wrong three
    // ways: it spends one of the three hops 13.1 allows before the packet has
    // been relayed at all; it makes 13.2's loop check refuse our own retry;
    // and — the one that cost a night on the bench — it makes an ORIGIN copy
    // read as relayed, so every digipeater in earshot treats the author
    // repeating itself as somebody else having carried it and cancels its own
    // queued repeat under 13.2.1. That is exactly the rule a second hop
    // depends on.
    //
    // Unchanged, NOT refused: this routine is also how the 12.8.1 release airs
    // held mail, and some of that mail is our own. Refusing it would mean our
    // own outbound never left custody. An author re-sending its own packet
    // airs it exactly as written.
    if ((p['f'] ?? '').trim().toUpperCase() == self) return p.encode();
    // Nor does the addressee relay what reached it (2026-11-27). Mail that
    // has arrived is at the end of its road; repeating it spent the room's
    // advert window on a message nobody else could use, measured on the
    // bench as the recipient re-airing a delivered 1:1 twice in a minute.
    final to = NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase();
    if (to.isNotEmpty && to == self) return null;
    // 13.2.2: when the sender named the relays, only a named one repeats it.
    //
    // On a bearer where every station hears every other, 13.2.1 leaves exactly
    // one relay standing and which one is a matter of whose random wait was
    // shortest — which is why a second hop could never be arranged before this.
    // A station not named stays quiet; the list being spent means nobody
    // relays, which is the terminal state and not an error.
    if (xprsRelay(p).isNotEmpty && !xprsRelayNextIs(p, self)) return null;
    if (xprsWouldLoop(p, self)) return null; // 13.2: it came through us already
    // Under our station's name as much as under the person's: this machine
    // translated it (9.11.5) and passed it on itself.
    if (DeviceIdentity.instance.ready &&
        xprsWouldLoop(p, DeviceIdentity.instance.callsign)) {
      return null;
    }
    if (!xprsMayRelay(p)) return null; // 13.1: the type's budget is spent
    final out = xprsAppendVia(p, self);
    // Neither the identifier nor the signature changes -- both are computed
    // with `via:` removed (sections 5 and 9.1) -- but the packet does get
    // longer, and one that no longer fits stays put.
    return out.fits ? out.encode() : null;
  }

  MeshDeviceClass _deviceClass() {
    if (platform.isAndroid || platform.isIOS) return MeshDeviceClass.phone;
    return MeshDeviceClass.computer;
  }

  /// Stop (or resume) claiming we can advertise. Called when the controller
  /// refuses our advertising set: a node that cannot transmit is a scan-only
  /// leaf, and saying otherwise is how a mute device reported itself healthy.
  void setCanAdvertise(bool can) {
    if (_canAdvertise == can) return;
    _canAdvertise = can;
    LogService.instance.add(
        'Mesh: now ${can ? "relay-capable" : "scan-only (radio refuses to advertise)"}');
  }

  /// Beacons the radio refused to air. The only beacon is the XPRS one, so
  /// this is [xprsBeaconsFailed]; `beaconsSent` counts those that went out.
  int get beaconsFailed => _xprsBeaconsFailed;

  /// Say we are here. ONE beacon goes out, and it is the XPRS one.
  ///
  /// The binary mesh beacon used to be aired alongside it, carrying a
  /// distance-vector digest and a have-bloom. It is gone from the air for two
  /// reasons.
  ///
  /// The radio is the first. It is not full duplex — one antenna, time-shared —
  /// so every millisecond spent advertising is a millisecond deaf, and a device
  /// that advertises continuously misses roughly half of what is said to it.
  /// The transmit window is now a few seconds a minute (Ble5.kt), and two
  /// beacons competing for that window halve the chance either is heard.
  ///
  /// The second is that an advert is the wrong carrier for that content anyway:
  /// the DV digest and the bloom are exchanged IN FULL over an MSP session,
  /// acknowledged, whenever two stations have something to move. A beacon's job
  /// is to say "I am here, this is my callsign, this is what I am holding" —
  /// enough for a peer to decide to open a link. That is exactly what the XPRS
  /// beacon says (docs/XPRS.md section 10.6).
  Future<void> _sendBeacon() async {
    await _sendXprsBeacon();
  }

  /// The discovery beacon, as XPRS (docs/XPRS.md section 10.6).
  ///
  /// ```
  /// t:observation f:X1A67X link:ble peers:12 hears:X1RD89,X32DVA,CT1ABC-9
  /// ```
  ///
  /// This is the half of discovery that is readable: who I am and who I can
  /// reach. It rides its own subtype (`0x58`, ASCII 'X') so nothing has to sniff
  /// a frame to know what it is, and so the chat wapp and the ESP32 — which
  /// speak neither — ignore it instead of trying to parse it.
  ///
  /// The binary beacon above keeps the DV digest and the have-bloom, and that is
  /// not a retreat: those two exist *because* they are compressed. A DV entry is
  /// 4 bytes here and about 10 characters as text, and the bloom is a flat 128
  /// bytes, so at this controller's ceiling text fits either the routing table
  /// or the bloom and never both.
  /// Put this station's beacon on the air now, on every lane it beacons on.
  /// For the moment the radio underneath came back: the rotation's frames
  /// were rebuilt from what was registered, but the beacon is re-registered
  /// only every 30 s, and a neighbour that lost us should hear us first.
  void reannounce() {
    unawaited(_sendXprsBeacon());
  }

  Future<void> _sendXprsBeacon() async {
    final t = _table;
    if (t == null || !_canAdvertise) return;
    final self = t.selfCallsign.trim();
    if (self.isEmpty) return;

    var envelope = XprsPacket.of(
        {'t': 'observation', 'f': self, 'link': 'ble', 'peers': '0', 'hears': 'x'});

    // `mail:` is how this station says it is holding messages for other people
    // (section 10.6.5), and it is why carried mail no longer needs a broadcast
    // of its own: a neighbour that can reach a recipient opens a session, and
    // everybody else spends nothing. Omitted at zero — a field that is almost
    // always 0 is not worth transmitting.
    // Its steps, said when a beacon held the isolate 100 ms or more: the
    // stall watch named this timer at up to 384 ms (performance.md 8.44).
    final laps = PerfLaps('Mesh/beacon');
    final held = MeshStore.instance.ready ? MeshStore.instance.pendingCount() : 0;
    laps.lap('pendingCount');
    if (held > 0) envelope = envelope.with_('mail', '$held');

    // `lx:` — WHERE TO WRITE TO US: this station's LXMF delivery destination.
    //
    // Knowing a callsign is on the air is not enough to address it. That needs a
    // Reticulum path, which is learned from an ANNOUNCE, and announces were
    // losing the advert channel to traffic: measured between two phones with no
    // internet, one heard its neighbour's beacon every few seconds and its
    // announce once in five minutes, so `/api/rns/route` for that peer stayed
    // null and every message fell back to store-and-carry.
    //
    // The beacon already says who is here; this says where to write. A hearer
    // that holds no path asks for one (a single throttled path request), and the
    // peer answers with the announce that carries its key. 36 bytes on a
    // 76-byte beacon, well inside the 250-byte packet (XPRS.md section 4).
    final lx = ourLxmfDest?.call();
    if (lx != null && lx.length == 32) envelope = envelope.with_('lx', lx);

    // `uptime:`/`lifetime:` — this station's stability account (section 10.5),
    // for whoever is choosing a relay or a mailbox. Added BEFORE the
    // neighbour fit below so their bytes count against the advert budget.
    final upSec = DateTime.now().difference(_startedAt).inSeconds;
    envelope = envelope.with_('uptime', xprsFmtDuration(upSec));
    if (_lifeBaseSec >= 0) {
      envelope =
          envelope.with_('lifetime', xprsFmtDuration(_lifeBaseSec + upSec));
    }

    // `serve:` (section 13): what this station offers. `archive` only when
    // the operator made it a public archiver — silence is not consent (12) and
    // a private phone announces nothing — and `files` only when it actually
    // hosts any. The claim is "ask me", never a depth (30.3). Before the
    // neighbour fit, so its bytes count against the advert budget.
    // On a phone or a desktop the archiver is the device's X3, so the claim
    // rides its observation (every fourth airing below), not the person's.
    laps.lap('lx');
    final claim = _deviceIsSeparate ? null : _serveClaim();
    laps.lap('serveClaim');
    if (claim != null) {
      envelope = envelope.with_('serve', claim);
    }

    // Most relevant first, and this station's idea of relevant (section
    // 10.6.3): a powered, stationary relay outranks a passing phone that
    // happens to be loud right now, then how reliably we hear it, then signal.
    // WHO WE ACTUALLY HEAR, from the monitor — the same source the LAN beacon
    // uses, and for the same reason.
    //
    // This read `MeshTable.neighbors`, which is filled only by the 0x4D mesh
    // beacon that `_sendBeacon` deliberately does not air (two beacons halve
    // the chance either is heard in a five-second-a-minute window). The table
    // is therefore permanently empty, so **this station has never told anyone
    // who it hears** — `hears:` was absent from every BLE beacon it ever sent,
    // and `peers:` read 0 while the monitor knew otherwise.
    //
    // What that cost is the whole point of the field. §12.9.4's gossip resolves
    // "who can reach X" from other stations' `hears:` claims, and §12.8.1's
    // forwarder hands mail to whoever claims X. With no claim ever made, a
    // BLE-only station could not learn that this station reaches the LAN, so
    // mail for a LAN-only peer had nowhere to go but a lottery: hope the
    // carrier happened to overhear the one advert. Measured on the bench —
    // TANK2 had heard zero beacons naming X16JK8 and its gossip named only
    // itself as the gateway.
    final fresh = XprsMonitor.instance.directlyHeard();
    laps.lap('directlyHeard');

    // SIGNED, like the LAN beacon and for the same reason: an unsigned beacon
    // is a callsign anybody can write.
    //
    // This one was not, and `hears:` is what that cost. §12.9.4's gossip
    // refuses an unsigned claim outright (`refusedUnsigned`), so even once the
    // list was populated it fed nothing — a BLE-only station would hear this
    // beacon, drop the claim, and still not know who reaches the LAN. Both
    // halves are needed: something true to say, and a signature that lets the
    // hearer act on it.
    //
    // Room is reserved before the fit, exactly as the LAN builder does: ` sig:`
    // plus 60 base85 characters is 65 bytes, and a `hears:` list sized against
    // the full advert would push the signed packet over the ceiling.
    var d = xprsProfileScalar();
    final budget = CoreHost.radio.maxPayload - (d != null ? 65 : 0);

    // `peers:` is the true total even when `hears:` is cut to fit. Without it a
    // short list cannot be told from a small mesh (section 10.6.4).
    final fit = xprsNeighbourFit(fresh, envelope, budget);
    var p = envelope.with_('peers', '${fit.peers}');
    p = fit.hears.isEmpty
        ? p.without(const {'hears'})
        : p.with_('hears', fit.hears.join(','));
    laps.lap('neighbourFit');

    // Every fourth airing is the device's own X3 observation instead of the
    // person's: the advert window is the scarcest thing a phone has, so the
    // two take turns rather than halving each other (one frame, 'xprs').
    if (_deviceIsSeparate && (++_bleBeaconTurn % 4) == 0) {
      final dp = _deviceObservation(
          'ble', fresh, CoreHost.radio.maxPayload - 65, sign: false);
      if (dp != null) {
        p = dp;
        d = DeviceIdentity.instance.scalar;
      }
      laps.lap('deviceObservation');
    }
    laps.done();
    if (d != null) p = await xprsSignAway(p, d);

    // No `busy:` or `txtime:` yet. Section 10.6 defines both over the last hour
    // and this node measures neither — `channelLoad` is a short sliding window
    // of adverts per second, which is a different quantity. Publishing it under
    // those names would be a wrong number rather than a missing one.
    try {
      final bytes = Uint8List.fromList(utf8.encode(p.encode()));
      // `aired` now means the bytes REACHED THE CONTROLLER, not that the bus
      // accepted them into its frame map. Those were the same value until the
      // bench measured 2002 beacons "sent" here against zero on the air in an
      // independent 185s capture — every number below was counting
      // registrations. See Ble5.advertiseFrame.
      final aired = await CoreHost.radio
          .advertiseFrame('xprs', Ble5Subtype.xprs, bytes, ttl: _beaconTtl);
      // §31.1: "a beacon is not free". This path goes straight to the advert
      // bus rather than through the publisher, so it charges the shared budget
      // here — otherwise the one packet a station sends most often would be the
      // one packet the budget never sees. Charged only on a real airing: a
      // ledger that bills for transmissions that did not happen throttles the
      // station for nothing.
      if (aired) XprsAirtime.instance.charge(const ['ble5']);
      // Ours, so it goes in our own log either way (section 12.5) — the
      // bearer says whether a radio actually took it.
      XprsIngest.own(p.encode(), bearer: aired ? 'ble' : 'none');
      if (aired) {
        _xprsBeaconsSent++;
      } else {
        _xprsBeaconsFailed++;
        if (_xprsBeaconsFailed == 1 || _xprsBeaconsFailed % 10 == 0) {
          LogService.instance.add(
              'Mesh: radio refused the XPRS beacon (${bytes.length}B, cap '
              '${CoreHost.radio.maxPayload}B, $_xprsBeaconsFailed so far)');
        }
      }
    } catch (e) {
      LogService.instance.add('Mesh: XPRS beacon tx failed: $e');
    }
  }

  /// The same discovery beacon, on the wire in the building (`docs/lan.md`).
  ///
  /// ```
  /// t:observation f:X1A67X link:lan peers:3 hears:X3WWAJ,X1BOA3 sig:<60 characters>
  /// ```
  ///
  /// Separate from the Bluetooth one rather than a parameter on it, because
  /// almost everything about it differs: `link:` names a different bearer, and
  /// section 10.6.1 is explicit that a reading about one radio is not evidence
  /// about another; the neighbours are the ones heard on the wire, not the mesh
  /// table (which a desktop has nothing in); and the byte budget is the format's
  /// own 250 rather than whatever the BLE controller will carry.
  ///
  /// **Signed**, which the Bluetooth beacon is not: signing is the default
  /// (section 9.1) and only the advert ceiling argues against it. Here there is
  /// room, and an unsigned beacon is a callsign anybody can write — an archiver
  /// deciding whether to spend airtime on us has nothing else to go on.
  /// Fire-and-forget wrapper: airing now awaits the bearer, and neither the
  /// timer nor the startup path has anything to do with the answer.
  void _sendXprsLanBeacon() => unawaited(_airLanBeacon());

  /// Ask the stations in local reach who they are, now, rather than waiting
  /// for their next beacon or their controller's next airing (XPRS.md 29.1).
  /// Where to ask is the core's decision: today the local network, by a
  /// sweep of every host on it (XprsLan.sweep). The answers are ordinary
  /// packets and arrive through the one receive door. False when nothing was
  /// asked: no LAN, no callsign yet, or a sweep within the last half minute.
  bool discoverNearby() => XprsLan.instance.sweep();

  Future<void> _airLanBeacon() async {
    if (!XprsLan.instance.up) return;
    final self = (_table?.selfCallsign ?? '').trim();
    if (self.isEmpty) return;
    await XprsSharedPosition.instance.refreshIfDue();

    // The one composer (xprs_observation.dart): the same packet the deposit
    // to our archivers carries, built against the format's own 250 here.
    final wire = (await xprsComposeAway(() => [
          _observation(self, 'lan', XprsMonitor.instance.directlyHeard(),
                  XprsPacket.maxBytes)
              ?.encode()
        ]))
        .firstOrNull;
    if (wire == null) return;

    // Through the one lane door, so the beacon is charged and gated exactly
    // like a repeat or a bridge. Deliberately ONE lane and not the fan-out:
    // this packet claims `link:lan`, which is a statement about the LAN and
    // would be a lie on any other bearer.
    final aired = await airOnLane(wire, 'lan', slot: 'beacon');
    XprsIngest.own(wire, bearer: aired ? 'lan' : 'none');
    if (aired) {
      _xprsLanBeaconsSent++;
    } else {
      _xprsLanBeaconsFailed++;
    }
    // The device speaks for itself beside the person: the LAN has room for
    // both, so its observation goes every time.
    final dp = (await xprsComposeAway(() => [
          _deviceObservation('lan', XprsMonitor.instance.directlyHeard(),
                  XprsPacket.maxBytes)
              ?.encode()
        ]))
        .firstOrNull;
    if (dp != null) {
      final ok = await airOnLane(dp, 'lan', slot: 'beacon:device');
      XprsIngest.own(dp, bearer: ok ? 'lan' : 'none');
    }
  }

  /// This station's observation about one radio: who it hears there, plus
  /// the fields every beacon of ours carries (`mail:`, `lx:`, uptime,
  /// `serve:`), signed. Shared by the LAN beacon and the archiver deposit.
  XprsPacket? _observation(
      String self, String link, List<String> heard, int budget,
      {bool stamped = false, bool sign = true}) {
    final upSec = DateTime.now().difference(_startedAt).inSeconds;
    final at = XprsSharedPosition.instance.current();
    // The archiver's fields -- `serve:`, `dial:`, `room:` and the `mail:` it
    // holds for others -- belong to the device's X3 when there is one
    // ([_deviceObservation]); the person's beacon keeps them only on a
    // station whose profile IS the device.
    final arch = _deviceIsSeparate ? null : _archiverFields();
    return xprsComposeObservation(
      self: self,
      link: link,
      heard: heard,
      budget: budget,
      mail: arch?.mail ?? 0,
      lx: ourLxmfDest?.call(),
      uptimeS: upSec,
      lifetimeS: _lifeBaseSec >= 0 ? _lifeBaseSec + upSec : null,
      // What machine this is belongs to the device: on its X3's observation
      // when there is one, else here (the profile IS the device).
      machine: _deviceIsSeparate ? null : _ownMachine(),
      serve: arch?.serve,
      dial: arch?.dial,
      room: arch?.room,
      conditions: _deviceIsSeparate ? const [] : _conditions(),
      bw: _deviceIsSeparate ? null : _bw(),
      // The place is the device's (it is where the station stands), so it
      // goes on the device's own observation when there is one.
      pos: _deviceIsSeparate ? null : at?.pos,
      accM: _deviceIsSeparate ? null : at?.acc,
      xr: _deviceIsSeparate ? null : at?.xr,
      signingKey: sign ? xprsProfileScalar() : null,
      ts: stamped ? xprsNowTs() : null,
    );
  }

  /// The device's X3 observation about one radio: who it hears, what it
  /// serves, where it stands, how long it has run. Signed with the device
  /// key. The X3 is the archiver, so it carries the archiver's fields
  /// (`serve:`, `dial:`, `room:`, `mail:`) and the `lx:` that reaches it --
  /// the install's one LXMF address, shared with the person. Null when the
  /// device is the profile itself.
  XprsPacket? _deviceObservation(String link, List<String> heard, int budget,
      {bool stamped = false, bool sign = true}) {
    if (!_deviceIsSeparate) return null;
    final dev = DeviceIdentity.instance;
    final upSec = DateTime.now().difference(_startedAt).inSeconds;
    final at = XprsSharedPosition.instance.current();
    final arch = _archiverFields();
    return xprsComposeObservation(
      self: dev.callsign,
      link: link,
      heard: heard.where((c) => !dev.isDevice(c)).toList(),
      budget: budget,
      mail: arch.mail,
      lx: ourLxmfDest?.call(),
      uptimeS: upSec,
      lifetimeS: _lifeBaseSec >= 0 ? _lifeBaseSec + upSec : null,
      machine: _ownMachine(),
      serve: arch.serve,
      dial: arch.dial,
      room: arch.room,
      conditions: _conditions(),
      bw: _bw(),
      pos: at?.pos,
      accM: at?.acc,
      xr: at?.xr,
      signingKey: sign ? dev.scalar : null,
      ts: stamped ? xprsNowTs() : null,
    );
  }

  /// What machine this device is (15.5 `kind:`), for its own observation.
  String _ownMachine() => xprsOwnMachine(
      os: platform.platformName(), edition: CoreHost.edition);

  /// What keeps this device going (13.0.4): stated in Settings > Hardware,
  /// defaulted where not. It belongs to the device, so it rides the device's
  /// X3 observation when there is one, like `pos:`.
  List<MapEntry<String, String>> _conditions() {
    final p = PreferencesService.instanceSync;
    return xprsConditions(
      platform: platform.platformName(),
      seenUplink: xprsSeenUplink(CapacityGovernor.instance.lastNet.name),
      source: p?.nodeSource,
      backup: p?.nodeBackup,
      uplink: p?.nodeUplinkWord,
      planFor: p?.nodePlanFor,
    );
  }

  /// `bw:` (13.0.5): the internet speed this device last measured, stepped;
  /// null until something was measured.
  String? _bw() {
    return xprsStepRate(
        PreferencesService.instanceSync?.observedBytesPerSec ?? 0);
  }

  /// What this archiver still takes for others (13.0.5 `size:`): room left
  /// under the spool's cap plus room left under the file store's quota.
  int _freeOffered(MediaArchive media) {
    final spool = XprsArchive.instance.maxBytes - XprsArchive.instance.dataBytes;
    final gb = PreferencesService.instanceSync?.archiveQuotaGb ?? 0;
    final files =
        gb <= 0 ? 0 : gb * (1 << 30) - media.hostedStats().totalBytes;
    return (spool > 0 ? spool : 0) + (files > 0 ? files : 0);
  }

  /// `serve:` (section 13): what this station offers. `archive` only when
  /// the operator made it a public archiver -- silence is not consent (12)
  /// -- and `files` only when it hosts any.
  String? _serveClaim() {
    final prefs = PreferencesService.instanceSync;
    return xprsServeClaim(
      public: prefs?.xprsPublicArchiver ?? false,
      spoolReady: XprsArchive.instance.ready,
      files: (prefs?.archiveQuotaGb ?? 0) > 0,
    );
  }

  /// The archiver's own fields, one place for both observations: what it
  /// serves, where it answers a connection and whether it has room
  /// (13.0.2, 12.9.5), and how much it holds for others (`mail:`).
  ({String? serve, String? dial, String? room, int mail}) _archiverFields() {
    final prefs = PreferencesService.instanceSync;
    final public = prefs?.xprsPublicArchiver ?? false;
    return (
      serve: _serveClaim(),
      dial: public && (prefs?.xprsDial ?? '').isNotEmpty ? prefs!.xprsDial : null,
      room: public && !_hasRoom() ? 'no' : null,
      mail: MeshStore.instance.ready ? MeshStore.instance.pendingCount() : 0,
    );
  }

  /// 13.0.2: does this archiver take new stations? The operator's word
  /// first, then the load: declarations naming us plus the visitors served
  /// through the page (12.9.5, XprsArchive.caredFor) against the ceiling.
  /// The one answer behind `room:` on the observation and the directory
  /// announcement, and behind the offer a visitor gets on `/api/session`.
  bool _hasRoom() {
    final prefs = PreferencesService.instanceSync;
    // An archiver closed to all but its members (XprsArchiverAccess) takes
    // no new stations: its members name it, nobody picks it on their own.
    if (XprsArchiverAccess.instance.closed) return false;
    return (prefs?.xprsRoom ?? true) &&
        XprsArchive.instance.caredFor() < (prefs?.xprsRoomStations ?? 500);
  }

  // ── A visitor on the web page (WebChatApi, 12.7 / 12.8.3) ────────────────

  /// A visitor proved their key on this station's page (`/api/session`):
  /// heard on `lan` through the API, with no packet. In the monitor, so
  /// `hears:` names them and a holder of their mail learns where they are;
  /// in gossip, as radio truth only when [local] (12.9.4: a browser across
  /// the internet is a live sighting, not a visit); and the served record is
  /// touched. Then the release-on-hearing path runs its REPORT half only --
  /// a browser hears no re-air.
  void visitorHeard(String call, {required bool local}) {
    final c = NostrCrypto.bareCallsign(call).trim().toUpperCase();
    final self = NostrCrypto.bareCallsign(tableCallsign).trim().toUpperCase();
    if (c.isEmpty || self.isEmpty || c == self) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    XprsMonitor.instance.noteVisitor(c, nowMs: now, local: local);
    // Only a browser on this station's own network is at its LAN; one from
    // across the internet (a Reticulum link included) is not.
    final bearer = local ? 'lan' : 'internet';
    XprsGossip.instance
        .noteDirect(c, self, bearer: bearer, nowMs: now, shortRange: local);
    XprsArchive.instance.touchServed(c, nowMs: now);
    _onDirectHeard(c, bearer, viaApi: true);
  }

  /// Offer this station as [call]'s mailbox (12.7): its callsign when it is
  /// a public archiver with room (13.0.2), recording the visitor as served
  /// (XprsArchive.noteServed) so their mail is shelved protected, counted in
  /// `room:` and routed here by 12.8.1 until they declare otherwise. Null
  /// when this station is not one, or is full -- a visitor already served
  /// keeps their place (`room:` governs who may arrive, 13.0.2).
  String? offerMailbox(String call) {
    final public = PreferencesService.instanceSync?.xprsPublicArchiver ?? false;
    final self = NostrCrypto.bareCallsign(tableCallsign).trim().toUpperCase();
    final c = NostrCrypto.bareCallsign(call).trim().toUpperCase();
    if (!public || !XprsArchive.instance.ready) return null;
    if (self.isEmpty || c.isEmpty || c == self) return null;
    final a = XprsArchive.instance;
    final access = XprsArchiverAccess.instance;
    // Not let in by the owner: no offer. A member always has a place.
    if (!access.admits(c)) return null;
    if (!a.servesVisitor(c) && !access.isMember(c) && !_hasRoom()) return null;
    a.noteServed(c);
    // The visitor's page signs `hold:` with these names: this archiver's, which
    // on a phone or a desktop is the device's X3, and two more it knows
    // (12.8.3: three for everybody). Of 42 people whose declaration n5 had,
    // 32 named one archive (2026-12-28): the page offered itself alone.
    return threeArchives().join(',');
  }

  /// This archive and two others for somebody who chose none: the ones it leans
  /// on itself, those that answered a visit first.
  List<String> threeArchives() {
    final me = NostrCrypto.bareCallsign(XprsArchive.instance.archiverName).toUpperCase();
    final now = DateTime.now().millisecondsSinceEpoch;
    final choice = XprsArchiverChoice.instance;
    final others = <String>{
      for (final c in PreferencesService.instanceSync?.xprsArchivers ?? const <String>[])
        NostrCrypto.bareCallsign(c).trim().toUpperCase(),
      ..._spareArchivers(),
    }.where((c) => c.startsWith('X3') && c != me && choice.reachOf(c, now) >= 0).toList();
    final sure = [for (final c in others) if (choice.reachOf(c, now) > 0) c];
    return [me, ...{...sure, ...others}.take(XprsArchiverChoice.kAutoTarget - 1)];
  }

  /// How many packets this station holds for [call] and would hand over
  /// (9.12.3): the custody rows waiting, which is what the sweep and the
  /// page deliver. The archive's rows are the record, not the count: a row
  /// stays filed after the page delivered it and the receipt released it.
  int mailFor(String call) => MeshStore.instance.ready
      ? MeshStore.instance.heldWiresFor(call, max: 1000).length
      : 0;

  int _indexAtMs = 0;
  String? _indexRef, _indexSha;

  /// This archiver's groups index (12.9.7): recomposed at most every thirty
  /// minutes, held in the file store like the directory, its `file:` value
  /// named on the directory. Null while there is nothing to list.
  String? _groupIndexRef(MediaArchive mediaArchive) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_indexRef != null && now - _indexAtMs < 30 * 60 * 1000) {
      return _indexRef;
    }
    _indexAtMs = now;
    XprsGroupIndex.instance.touch(); // rosters move without a post
    final cur = XprsGroupIndex.instance.current();
    if (cur == null) return _indexRef = null;
    if (cur.sha == _indexSha) return _indexRef;
    final bytes = Uint8List.fromList(utf8.encode(cur.text));
    final token = mediaArchive.putBytes(bytes, XprsGroupIndexFile.ext,
        name: 'groups');
    XprsFileServer.instance.hold(XprsHeldFile(
      archiveToken: token,
      shaHex: cur.sha,
      size: bytes.length,
      name: 'groups.${XprsGroupIndexFile.ext}',
      ext: XprsGroupIndexFile.ext,
    ));
    final previous = _indexSha;
    if (previous != null) XprsFileServer.instance.drop(previous);
    _indexSha = cur.sha;
    // Our own counts are part of what we rank.
    final groups = XprsGroupIndexFile.parse(cur.text);
    if (groups != null) {
      XprsGroupRanking.instance.put(
          NostrCrypto.bareCallsign(tableCallsign), cur.sha, groups);
    }
    final b64 = MediaRef.hexToB64u(cur.sha);
    return _indexRef = b64 == null ? null : '$b64.${XprsGroupIndexFile.ext}';
  }

  /// A listing (a directory, a groups index) fetched from [archiver] by its
  /// digest over the cheap lane, bounded to [maxBytes] and streamed in.
  Future<String?> _fetchListing(String archiver, String sha, String ext,
      int maxBytes, MediaArchive archive) async {
    // What hub1 said is signed and named by its hash, so whoever read it can
    // give it (6.4.2). While hub1 is silent the others are asked first.
    final ours = xprsIsPrimary(archiver);
    if (ours && !XprsCanonical.instance.primaryHeard) {
      final t = await _listingFromOthers(sha, ext, maxBytes, archive);
      if (t != null) return t;
    }
    final t = await _fetchListingOf(archiver, sha, ext, maxBytes, archive);
    if (t != null || !ours) return t;
    return _listingFromOthers(sha, ext, maxBytes, archive);
  }

  /// The listing [sha] from another archive than the one that made it: the
  /// ones hub1 named, then the ones this station leans on, then those it knows.
  Future<String?> _listingFromOthers(
      String sha, String ext, int maxBytes, MediaArchive archive) async {
    final b64 = MediaRef.hexToB64u(sha);
    if (b64 == null) return null;
    final me = NostrCrypto.bareCallsign(tableCallsign).toUpperCase();
    final from = <String>{
      ...XprsCanonical.instance.chain(),
      ...?PreferencesService.instanceSync?.xprsArchivers,
      ..._spareArchivers(),
    }.map((c) => NostrCrypto.bareCallsign(c).trim().toUpperCase()).where((c) =>
        c.isNotEmpty && c != me && !xprsIsPrimary(c) && !DeviceIdentity.instance.isDevice(c));
    for (final a in from.toSet().take(6)) {
      try {
        final v = await StationVisits.instance.to(a);
        if (v == null) continue;
        final b = BytesBuilder(copy: false);
        final st = await v.fileParts('$b64.$ext', (part, offset, size) async {
          if (size > maxBytes || offset != b.length || b.length + part.length > maxBytes) {
            throw const FormatException('not this listing');
          }
          b.add(part);
        });
        if (st != 200 || b.isEmpty) continue;
        final bytes = b.takeBytes();
        final text = utf8.decode(bytes, allowMalformed: true);
        if (await offThread(XprsDirectory.shaOf, text) != sha) continue;
        // Kept and offered, as the one read from hub1 itself is.
        await archive.putBytesAsync(bytes, ext, name: 'directory of $xprsPrimaryCallsign');
        LogService.instance.add('XPRS: the listing of $xprsPrimaryCallsign taken from $a (6.4.2)');
        return text;
      } catch (_) {
        // the next one
      }
    }
    return null;
  }

  Future<String?> _fetchListingOf(String archiver, String sha, String ext,
      int maxBytes, MediaArchive archive) async {
    final self = NostrCrypto.bareCallsign(tableCallsign);
    if (self.isEmpty) return null;
    final path = await XprsFileFetch.instance.fetch(
        archiver: archiver,
        shaHex: sha,
        selfCallsign: self,
        ext: ext,
        timeout: const Duration(minutes: 10));
    if (path == null) return null;
    // Over the internet the bytes land in the media archive and the "path"
    // is their `file:` token (internetFetch); only the bulk lane writes a
    // file. Reading the token as a path failed every time, silently, so a
    // listing fetched over the internet was never read.
    if (path.startsWith('file:')) {
      final size = archive.sizeOf(path);
      if (size == null || size > maxBytes) return null;
      final bytes = archive.get(path);
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    }
    try {
      final f = fs.file(path);
      if (await f.length() > maxBytes) return null;
      final chunks = BytesBuilder(copy: false);
      await for (final c in f.openRead()) {
        chunks.add(c);
        if (chunks.length > maxBytes) return null;
      }
      return utf8.decode(chunks.takeBytes(), allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// How often the callsign leases take the last time the archive heard
  /// each callsign (XPRS.md 6.4.2): the year needs nothing finer.
  static const Duration leasesEvery = Duration(days: 7);

  /// The weekly pass: every lease moves to the newest time this archive
  /// heard its callsign. Asked once an hour by the minute sweep; works once
  /// a week, from a mark kept in people.zx so a restart does not repeat it.
  void _leasesWeekly() {
    final people = XprsPeople.instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - people.markOf('last-heard') < leasesEvery.inMilliseconds) return;
    if (!XprsArchive.instance.ready) return;
    people.setMark('last-heard', now);
    var moved = 0;
    people.batch(() => moved =
        people.heardAt(XprsArchive.instance.lastHeardByCallsign(nowMs: now)));
    LogService.instance.add(
        'People: last heard taken from the archive for $moved callsign(s) (6.4.2)');
  }

  /// The directory this public archiver publishes and the ones it reads
  /// (12.9), wired to this device's file store, lanes and preferences.
  void _wireDirectory(MediaArchive mediaArchive) {
    XprsDirectoryAnnouncer.instance
      // Who holds each callsign, as this station heard it (6.4.2).
      // Who holds each callsign, as this station heard it (6.4.2): a keys
      // file of its own, named on the directory.
      ..keysRef = (() => _keysFileRef(mediaArchive))
      ..isPublic =
          (() => PreferencesService.instanceSync?.xprsPublicArchiver ?? false)
      ..entries = (() => XprsArchive.instance.directoryEntries())
      ..count = (() => XprsArchive.instance.countOf())
      // The directory is the archiver's, so it is announced as the device's
      // X3 and signed with its key where the install has one.
      ..selfCallsign = (() => _deviceIsSeparate
          ? DeviceIdentity.instance.callsign
          : NostrCrypto.bareCallsign(tableCallsign))
      ..signingKey = (() => _deviceIsSeparate
          ? DeviceIdentity.instance.scalar
          : xprsProfileScalar())
      ..serve = (() =>
          xprsServeClaim(
              public: true,
              spoolReady: XprsArchive.instance.ready,
              files:
                  (PreferencesService.instanceSync?.archiveQuotaGb ?? 0) > 0) ??
          'archive')
      ..dial = (() {
        final d = PreferencesService.instanceSync?.xprsDial ?? '';
        return d.isEmpty ? null : d;
      })
      ..room = (() => _hasRoom() ? null : 'no')
      // 13.0.5: the room still offered to others, messages and files.
      ..size = (() => xprsStepBytes(_freeOffered(mediaArchive)))
      ..place = (() {
        final at = XprsSharedPosition.instance.current();
        if (at == null) return null;
        final pos = xprsPosStrip(at.pos);
        return pos.contains(',') ? (pos: pos, acc: at.acc) : null;
      })
      ..conditions = _conditions
      // The groups index (12.9.7), recomposed at most every thirty minutes
      // and named on a line of the directory.
      ..indexRef = (() => _groupIndexRef(mediaArchive))
      ..store = ((bytes, sha, previous) {
        // Into the one content store every file lane ends in, offered by
        // its digest like any held file; the previous listing is no longer
        // offered (its bytes age out under the store's own eviction).
        final token = mediaArchive.putBytes(bytes, XprsDirectory.ext,
            name: 'directory');
        XprsFileServer.instance.hold(XprsHeldFile(
          archiveToken: token,
          shaHex: sha,
          size: bytes.length,
          name: 'directory.${XprsDirectory.ext}',
          ext: XprsDirectory.ext,
        ));
        if (previous != null) XprsFileServer.instance.drop(previous);
      })
      ..air = ((wire) async {
        await XprsPublisher.instance
            .publishWire(wire, verbatim: true, slot: 'service');
      })
      ..deposit = ((wire) =>
          XprsPublisher.instance.depositArchivers([wire], what: 'service'));
    XprsGroupRanking.instance
      ..onNoted = XprsGroupIndex.instance.noteSource
      ..self = NostrCrypto.bareCallsign(tableCallsign)
      // What this station filed itself counts too (12.9.7: the station that
      // reads is one more archiver of what it heard).
      ..own = XprsGroupIndex.instance.stats
      ..named = _readFrom
      ..fetchText = ((archiver, sha) => _fetchListing(archiver, sha,
          XprsGroupIndexFile.ext, XprsGroupIndexFile.maxBytes, mediaArchive));
    // What the archivers named before this start: read again when a screen
    // asks, from the bytes already held, without waiting for a directory.
    for (final src in XprsGroupIndex.instance.sources()) {
      XprsGroupRanking.instance.noteIndex(src.archiver, src.sha);
    }
    XprsDirectoryConsumer.instance
      // What an archiver heard of who holds an issued callsign (6.4.2).
      ..onHolders = ((archiver, held, primary) {
        XprsPeople.instance.batch(() {
          for (final h in held) {
            if (primary) {
              XprsPeople.instance.witnessPrimary(h.call, h.npub,
                  sinceMs: h.sinceMs, lastMs: h.lastMs);
            } else {
              XprsPeople.instance.witness(archiver, h.call, h.npub,
                  sinceMs: h.sinceMs, lastMs: h.lastMs);
            }
          }
        });
      })
      ..onIndex = XprsGroupRanking.instance.noteIndex
      ..named = _readFrom
      ..fetchText = ((archiver, sha) => _fetchListing(archiver, sha,
          XprsDirectory.ext, XprsDirectory.maxBytes, mediaArchive))
      ..fetchKeys = ((archiver, sha) => _fetchListing(archiver, sha,
          XprsDirectory.keysExt, XprsDirectory.keysMaxBytes, mediaArchive))
      // A keys file is a download of every holder an archive heard: on
      // mobile data it waits for Wi-Fi (the lookups a person waits on go
      // out regardless, through XprsFetch.requestKey).
      ..mayFetchKeys = ((archiver, primary) =>
          !RnsService.instance.onMeteredNetwork);
    // This archive is hub1: it goes by what it heard (6.4.2).
    XprsPeople.instance
      ..selfIsPrimary = xprsIsPrimary(XprsArchive.instance.archiverName)
      ..standIn = (() => XprsCanonical.instance.standIn)
      ..deputies = (() => XprsArchive.instance.holdersFor(xprsPrimaryCallsign).toSet());
    _wireHosting(mediaArchive);
    XprsCanonical.instance
      ..self = (() => XprsArchive.instance.archiverName)
      ..announcedMs = _announcedMs
      ..knowing = (() => _announced[xprsPrimaryCallsign]?.opened == XprsArchive.instance.opened
          ? null
          : _warmAnnounced(xprsPrimaryCallsign))
      ..holdersOf = ((c) => XprsArchive.instance.holdersFor(c))
      ..firstHeardMs = ((c) => XprsPeople.instance.primarySinceMs(c))
      ..askAnnounced = _askAnnounced
      ..handBack = _handBack
      ..askNamed = ((c, first) => XprsFetch.instance
          .requestMailbox(c, reason: 'who stands in for it', first: first));
  }

  /// Following is hosting (12.9.2): this device tells the archives of whom it
  /// follows that it has them too, and, where it is an archive, notes who else
  /// has the people it answers for.
  void _wireHosting(MediaArchive mediaArchive) {
    final prefs = PreferencesService.instanceSync;
    final archive = XprsArchive.instance;
    final h = XprsHosting.instance
      ..followed = (() =>
          [...archive.followed, ...archive.followedStations, ...archive.followedGroups])
      ..setPrivates(prefs?.xprsPrivateFollows ?? const [])
      ..savePrivate = ((l) => PreferencesService.instanceSync?.xprsPrivateFollows = l.toList()..sort())
      ..gives = (() =>
          (PreferencesService.instanceSync?.xprsHosting ?? true) &&
          !RnsService.instance.onMeteredNetwork)
      ..archivesOf = ((c) => [
            for (final a in archive.holdersFor(c))
              if (!DeviceIdentity.instance.isDevice(a)) a
          ])
      ..askArchives = ((c) => unawaited(XprsFetch.instance.requestMailbox(c,
          reason: 'followed here', first: XprsCanonical.instance.archives)))
      ..lastHeard = ((c) {
        final r = archive.query(from: c, limit: 1);
        return r.isEmpty ? null : ((r.first['ts'] as num?)?.toInt() ?? 0) * 1000;
      })
      ..file = ((bytes, sha) {
        final b = Uint8List.fromList(bytes);
        final token = mediaArchive.putBytes(b, XprsDirectory.ext, name: 'hosted');
        XprsFileServer.instance.hold(XprsHeldFile(
          archiveToken: token,
          shaHex: sha,
          size: b.length,
          name: 'hosted.${XprsDirectory.ext}',
          ext: XprsDirectory.ext,
        ));
        final b64 = MediaRef.hexToB64u(sha);
        return b64 == null ? null : '$b64.${XprsDirectory.ext}';
      })
      ..isArchive = (() => PreferencesService.instanceSync?.xprsPublicArchiver ?? false)
      ..tell = ((a, calls) async =>
          (await askAsArchive(a, '/api/xprs/hosts', body: {'calls': calls}))?['ok'] == true)
      ..sign = ((fields) {
        final key = _deviceIsSeparate ? DeviceIdentity.instance.scalar : xprsProfileScalar();
        final me = _deviceIsSeparate
            ? DeviceIdentity.instance.callsign
            : NostrCrypto.bareCallsign(tableCallsign);
        if (key == null || me.isEmpty) return null;
        final p = xprsSign(
            XprsPacket.of({'t': 'service', 'f': me, ...fields, 'ts': xprsNowTs()}), key);
        return p.fits ? p.encode() : null;
      })
      ..leave = ((a, w) async {
        final k = XprsPublisher.instance.deviceIdentityWire();
        if (k != null) await XprsPublisher.instance.handTo(a, k);
        return XprsPublisher.instance.handTo(a, w);
      })
      ..answersFor = ((c) => archive.ready && archive.namesUs(c))
      ..fetch = ((host, sha) => _fetchListingOf(
          host, sha, XprsDirectory.ext, XprsDirectory.maxBytes, mediaArchive))
      ..verified = ((p) {
        final who = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
        final k = archive.keyResolver?.call(who);
        if (k != null) return xprsVerify(p, k) == XprsSigState.verified;
        // Its key goes with what it says and may be a moment behind.
        XprsFetch.instance.requestKey(who, reason: 'it says what it hosts');
        return null;
      })
      ..save = ((l) => PreferencesService.instanceSync?.xprsHosts = l);
    if (h.hostsOf('').isEmpty) h.import(prefs?.xprsHosts ?? '');
    archive.onDeclared = h.declared;
  }

  /// What this station recorded while it stood in for hub1, handed to it: the
  /// key of everybody who said one since [sinceMs], and where each keeps their
  /// things. As they were signed, so hub1 judges them itself (6.4.2).
  Future<void> _handBack(int sinceMs) async {
    final archive = XprsArchive.instance;
    final to = xprsPrimaryCallsign;
    var until = DateTime.now().millisecondsSinceEpoch + 600000;
    // What was signed the day before may have been left here only then.
    final from = sinceMs - 86400000;
    final done = <String>{};
    var n = 0;
    while (n < 5000) {
      final rows = archive.query(
          types: const ['identity'], to: const [''], sinceMs: from, untilMs: until, limit: 100);
      var oldest = until;
      for (final r in rows) {
        final at = ((r['ts'] as num?)?.toInt() ?? 0) * 1000;
        if (at < oldest) oldest = at;
        final w = '${r['wire'] ?? ''}';
        final p = XprsPacket.parse(w);
        if (p == null || !p.has('k') || !p.has('sig') || !done.add(xprsIdentifier(p))) continue;
        // Paced: hub1 has just come up, and others talk to it as well.
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (await XprsPublisher.instance.handTo(to, w)) n++;
        final d = archive.declarationOf(NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase());
        if (d != null) await XprsPublisher.instance.handTo(to, d);
      }
      if (rows.length < 100 || oldest >= until) break;
      until = oldest;
    }
    if (done.isNotEmpty) {
      LogService.instance.add('canonical: $n of ${done.length} key(s) recorded meanwhile '
          'handed to $to (6.4.2)');
    }
  }

  /// When the newest `t:service` held of [call] was made; of hub1 only one
  /// its own key signed.
  /// Asked for each copy handed to an archive and each directory heard, so it
  /// is kept: read once before the first packet is let in ([_warmAnnounced]),
  /// and again on the archive's reading thread a minute later or when an
  /// archive announced itself. The answer before goes on meanwhile.
  final Map<String, ({int? ms, int news, int opened, int atMs})> _announced = {};
  final Map<String, Future<void>> _announcedAsked = {};

  int? _announcedMs(String call) {
    final a = XprsArchive.instance;
    final k = _announced[call];
    if (k != null && k.opened == a.opened) {
      if (k.news == xprsArchiverNews.value &&
          (DateTime.now().millisecondsSinceEpoch - k.atMs).abs() < 60000) {
        return k.ms;
      }
      if (a.readsOffThread) {
        unawaited(_warmAnnounced(call).catchError((_) {}));
        return k.ms;
      }
    }
    return _keepAnnounced(call,
        a.query(from: call, types: const ['service'], limit: 1));
  }

  /// [_announcedMs] read on the other threads; who asks while it is being read
  /// waits for the same answer.
  Future<void> _warmAnnounced(String call) => _announcedAsked[call] ??=
      _readAnnounced(call).whenComplete(() {
        _announcedAsked.remove(call);
      });

  Future<void> _readAnnounced(String call) async {
    final a = XprsArchive.instance;
    if (!a.ready || !a.readsOffThread) return;
    final opened = a.opened, news = xprsArchiverNews.value;
    final rows = await a.queryLater(
        from: call, types: const ['service'], limit: 1);
    final p = rows.isEmpty ? null : XprsPacket.parse('${rows.first['wire'] ?? ''}');
    if (p != null && xprsIsPrimary(call)) {
      await xprsWarmVerdict(p, xprsPrimaryPub());
    }
    if (opened == a.opened) _keepAnnounced(call, rows, news: news);
  }

  int? _keepAnnounced(String call, List<Map<String, dynamic>> rows, {int? news}) {
    if (_announced.length >= 64) _announced.clear();
    final p = rows.isEmpty ? null : XprsPacket.parse('${rows.first['wire'] ?? ''}');
    final ms = p == null ? null : _serviceAt(call, p);
    _announced[call] = (
      ms: ms,
      news: news ?? xprsArchiverNews.value,
      opened: XprsArchive.instance.opened,
      atMs: DateTime.now().millisecondsSinceEpoch
    );
    return ms;
  }

  static int? _serviceAt(String call, XprsPacket p) {
    if (p.type != 'service' ||
        NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase() != call.toUpperCase()) {
      return null;
    }
    if (xprsIsPrimary(call) &&
        xprsVerifyUnder(p, xprsPrimaryPub()) != XprsSigState.verified) {
      return null;
    }
    return xprsParseTs(p['ts']);
  }

  /// The newest announcement of [call] at [archive], asked over a direct
  /// link: when it was made, 0 when that archive holds none, null when it was
  /// not reached. A newer one than ours is taken in, so whoever asks this
  /// station next hears of it.
  Future<int?> _askAnnounced(String archive, String call) async {
    final v = await StationVisits.instance.to(archive);
    final r = await v?.call('GET', '/api/xprs/history',
        {'call': call, 'kind': 'service', 'limit': '1'});
    if (r == null || !r.ok) return null;
    var newest = 0;
    for (final row in (r.json['rows'] as List? ?? const [])) {
      final p = row is Map ? XprsPacket.parse('${row['wire'] ?? ''}') : null;
      final at = p == null ? null : _serviceAt(call, p);
      if (at == null || at <= newest) continue;
      newest = at;
      if (at > (_announcedMs(call) ?? 0)) {
        XprsArchive.instance.admit(p!, bearer: 'internet', tier: Tier.stranger);
        XprsDirectoryConsumer.instance.offer(p);
      }
    }
    return newest;
  }

  String? _keysRef, _keysSha;
  int _keysAtMs = 0;

  /// This archive's keys file (6.4.2, 12.9): who holds each callsign as this
  /// station heard it. Recomposed at most every thirty minutes, held in the
  /// file store like the directory and the groups index, its `file:` value
  /// named on the directory. Null while it holds no lease.
  String? _keysFileRef(MediaArchive mediaArchive) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_keysRef != null && now - _keysAtMs < 30 * 60 * 1000) return _keysRef;
    _keysAtMs = now;
    final leases = XprsPeople.instance.ownLeases();
    if (leases.isEmpty) return _keysRef = null;
    final text = XprsDirectory.composeKeys([
      for (final l in leases)
        XprsHolderLine(l.callsign, l.holder, l.sinceMs, l.lastMs),
    ]);
    final sha = XprsDirectory.shaOf(text);
    if (sha == _keysSha) return _keysRef;
    final bytes = Uint8List.fromList(utf8.encode(text));
    final token = mediaArchive.putBytes(bytes, XprsDirectory.keysExt,
        name: 'keys');
    XprsFileServer.instance.hold(XprsHeldFile(
      archiveToken: token,
      shaHex: sha,
      size: bytes.length,
      name: 'keys.${XprsDirectory.keysExt}',
      ext: XprsDirectory.keysExt,
    ));
    final previous = _keysSha;
    if (previous != null) XprsFileServer.instance.drop(previous);
    _keysSha = sha;
    keysFileBytes = bytes.length;
    return _keysRef = XprsDirectory.keysRefOf(sha);
  }

  /// The size of the keys file last published, for the archive status.
  int keysFileBytes = 0;
  String? get keysFileSha => _keysSha;

  /// The archivers whose directory and groups index this station reads: the
  /// ones it leans on and the ones it asked (XprsCatchup). An answer it asked
  /// for is one it reads. Only the adopted one was read, so since
  /// 1.13.0-beta.4 the other archivers' answers arrived and were ignored, and
  /// a fresh station's groups ranking stayed empty with X3PTZM's in hand.
  static List<String> _readFrom() => [
        // hub1, the primary directory (6.4.2), whoever else is named.
        ...XprsCanonical.instance.archives,
        ...?PreferencesService.instanceSync?.xprsArchivers,
        ...XprsCatchup.instance.directoryAsked,
      ];

  // ── Who we hear, told to our archivers (12.1) ─────────────────────────────
  //
  // The radio beacons say it to whoever is in earshot. This is the copy that
  // TRAVELS: an addressed deposit per chosen archiver, over Reticulum, so a
  // holder of a neighbour's mail anywhere on the internet learns that the
  // neighbour is at our ear and hands the mail to us (12.8.1). The firmware
  // station has done this since its archiver work; a phone as the gateway
  // did not, and a BLE-only station beside one was unreachable from the
  // internet unless the phone happened to share a LAN with the archiver.
  final XprsHearsReporter _hearsReporter = XprsHearsReporter();

  /// Reports sent, for /api/status.
  int hearsReports = 0;

  void _reportHeard() {
    final self = (_table?.selfCallsign ?? '').trim();
    if (self.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final heard = XprsMonitor.instance.directlyHeard(nowMs: now);
    final why = _hearsReporter.due(heard, now);
    if (why == null) {
      _depositConditions(self, now);
      return;
    }
    if ((PreferencesService.instanceSync?.xprsArchivers ?? const []).isEmpty) {
      return; // nobody to tell; the radio beacons still say it
    }
    _hearsReporter.noteReported(heard, now);
    // One claim per radio (15.6.1): `link:` names the radio the hearing is
    // about, and a station heard on both is in both.
    // Composed here with room kept for the signature, SIGNED on a worker:
    // four Schnorr signatures in pure Dart were a quarter of a second of
    // the main isolate every minute (the stall watch on the C61,
    // 2026-11-23: reportHeard=256ms). performance.md 8.1: one heavy call
    // inside a tick goes off the thread.
    final toSign = <List<String>>[];
    for (final link in const ['ble', 'lan']) {
      final onLink = XprsMonitor.instance.directlyHeardOn(link, nowMs: now);
      if (onLink.isEmpty) continue;
      final key = xprsProfileScalar();
      final p = _observation(self, link, onLink, XprsPacket.maxBytes - 65,
          stamped: true, sign: false);
      if (p != null && key != null) toSign.add([p.encode(), key.toString()]);
      final dk = _deviceIsSeparate ? DeviceIdentity.instance.scalar : null;
      final dp = _deviceObservation(link, onLink, XprsPacket.maxBytes - 65,
          stamped: true, sign: false);
      if (dp != null && dk != null) toSign.add([dp.encode(), dk.toString()]);
    }
    if (toSign.isEmpty) {
      _depositConditions(self, now);
      return;
    }
    // The device's observation carries what keeps it going (13.0.4): this
    // report says it, so the hourly one below waits its hour again.
    _conditionsSent = _conditionsWords();
    _conditionsSentMs = now;
    unawaited(offThread(_signWires, toSign, debugLabel: 'sign-observations')
        .then((wires) => _depositHeard(wires, why, heard.length, now))
        .catchError((Object e) {
      LogService.instance.add('XPRS: could not sign the hears report: $e');
    }));
  }

  /// What keeps this device going, as last left with the archivers, and when.
  String _conditionsSent = '';
  int _conditionsSentMs = 0;
  bool _conditionsSigning = false;

  String _conditionsWords() =>
      [for (final e in _conditions()) '${e.key}:${e.value}'].join(' ');

  /// The device's own observation, with what keeps it going (13.0.4), left
  /// with its archivers every hour and within a minute of a change (a phone
  /// walking off its Wi-Fi onto a capped plan), whether or not it hears
  /// anybody. It used to leave only inside the hears report, which a device
  /// with no radio neighbour never sends: a server, a desktop, a phone alone
  /// in a room. Their archivers then held no `uplink:` or `plan:` for them,
  /// and every choice that ranks by those (an archiver, a holder of a
  /// torrent) found everyone equal (bench 2026-12-09). `link:lan peers:0`,
  /// as 13.0.4's own example of a phone says it.
  void _depositConditions(String self, int now) {
    final words = _conditionsWords();
    if (words == _conditionsSent && now - _conditionsSentMs < 3600000) return;
    if ((PreferencesService.instanceSync?.xprsArchivers ?? const []).isEmpty) {
      return;
    }
    final dk = _deviceIsSeparate ? DeviceIdentity.instance.scalar : null;
    final key = dk ?? (_deviceIsSeparate ? null : xprsProfileScalar());
    final p = _deviceIsSeparate
        ? _deviceObservation('lan', const [], XprsPacket.maxBytes - 65,
            stamped: true, sign: false)
        : _observation(self, 'lan', const [], XprsPacket.maxBytes - 65,
            stamped: true, sign: false);
    if (p == null || key == null) return;
    if (_conditionsSigning) return;
    _conditionsSigning = true;
    final changed = words != _conditionsSent;
    unawaited(offThread(_signWires, [
      [p.encode(), key.toString()]
    ], debugLabel: 'sign-observations')
        .then((wires) {
      // Said only once a copy left: just after a start no archiver's
      // destination is known yet, and a deposit dropped there waited the
      // whole hour (bench 2026-12-09). Until then, the next minute's tick
      // tries again.
      final n = XprsPublisher.instance.depositArchivers(wires, what: 'observation');
      if (n == 0) return;
      _conditionsSent = words;
      _conditionsSentMs = now;
      LogService.instance.add('XPRS: told the archivers what keeps this '
          'device going (${changed ? 'changed' : 'hourly'}: $words) — 13.0.4');
    }).catchError((Object e) {
      LogService.instance.add('XPRS: could not sign the observation: $e');
    }).whenComplete(() => _conditionsSigning = false));
  }

  void _depositHeard(List<String> wires, String why, int heardN, int now) {
    if (wires.isEmpty) return;
    // The key goes first, every half hour (29.1's cadence): to an archiver
    // that cannot verify our signature the claim feeds nothing (12.9.4).
    XprsPublisher.instance.depositIdentityDue(nowMs: now);
    XprsPublisher.instance.depositArchivers(wires, what: 'observation');
    hearsReports++;
    LogService.instance.add('XPRS: told the archivers who we hear ($why, '
        '$heardN station(s), ${wires.length} radio(s)) — 12.1');
  }

  /// On a worker: each `[wire, scalar]` signed, in order.
  static List<String> _signWires(List<List<String>> jobs) => [
        for (final j in jobs)
          if (XprsPacket.parse(j[0]) case final p?)
            xprsSign(p, BigInt.parse(j[1])).encode(),
      ];

  int _xprsLanBeaconsSent = 0;
  int _xprsLanBeaconsFailed = 0;

  /// XPRS beacons put on the LAN, and the ones the socket would not take.
  int get xprsLanBeaconsSent => _xprsLanBeaconsSent;
  int get xprsLanBeaconsFailed => _xprsLanBeaconsFailed;

  int _xprsBeaconsSent = 0;
  int _xprsBeaconsFailed = 0;

  /// XPRS discovery beacons the radio accepted.
  int get xprsBeaconsSent => _xprsBeaconsSent;

  /// XPRS beacons the radio refused — aired nowhere.
  int get xprsBeaconsFailed => _xprsBeaconsFailed;

  /// Devices snapshot as `people`-widget sections (consumed verbatim by the
  /// Bluetooth wapp via ui.people.set, same pattern as hal_rns_nodes → graph).
  String peopleSectionsJson() {
    final t = _table;
    final now = DateTime.now();
    if (t == null) {
      return jsonEncode([
        {
          'title': 'Nearby',
          'items': [],
        }
      ]);
    }
    String ago(DateTime d) {
      final s = now.difference(d).inSeconds;
      if (s < 60) return '${s}s';
      if (s < 3600) return '${s ~/ 60}m';
      return '${s ~/ 3600}h';
    }

    final ns = t.neighbors.values.toList()
      ..sort((a, b) => b.lastHeard.compareTo(a.lastHeard));
    final neighborItems = [
      for (final n in ns)
        {
          // ASCII only: multibyte glyphs get mangled on the wapp round-trip.
          'id': n.callsign,
          'title': n.callsign,
          'subtitle':
              '${n.deviceClass.label} - ${n.bidirectional ? "link 2-way" : "link one-way"}'
              ' - ${n.lastRssi} dBm - heard ${ago(n.lastHeard)} ago'
              ' - contact ${(n.contactRatio * 100).round()}%',
          'tags': [
            'seen ${ago(n.lastHeard)} ago',
            n.deviceClass.label,
            if (n.cond.powered) 'powered',
            'up ${MeshConditions.uptimeLabels[n.cond.uptimeBucket]}',
            '1 hop',
            'reaches ${n.digest.length}',
          ],
          'buttons': [
            {'icon': 'mail', 'action': 'message', 'tip': 'Send message'}
          ],
        }
    ];

    final rs = t.routes.values.toList()..sort((a, b) => a.cost.compareTo(b.cost));
    final routeItems = [
      for (final r in rs)
        if (!t.neighbors.values.any((n) => meshHashHex(n.hash) == r.destHashHex))
          {
            'id': t.names[r.destHashHex] ?? r.destHashHex,
            'title': t.names[r.destHashHex] ?? '#${r.destHashHex}',
            'subtitle': 'via ${r.viaCallsign} - ${r.cost} hops',
            'tags': [
              'seen ${ago(r.updated)} ago',
              '${r.cost} hops',
              'via ${r.viaCallsign}'
            ],
            // Envelope only when the destination's callsign is known (a bare
            // routing hash can't address a conversation).
            if (t.names.containsKey(r.destHashHex))
              'buttons': [
                {'icon': 'mail', 'action': 'message', 'tip': 'Send message'}
              ],
          }
    ];

    // The people widget appends its own per-section counts to the tab titles.
    return jsonEncode([
      {'title': 'Nearby', 'items': neighborItems},
      {'title': 'Multi-hop', 'items': routeItems},
    ]);
  }

  /// Node status for the wapp header/log.
  String statusJson() {
    final t = _table;
    return jsonEncode({
      'running': _running,
      'callsign': t?.selfCallsign ?? '',
      // What the catch-up poller last did. A sweep that asks nobody logs
      // nothing, so without this a stalled poller and a quiet one are the same
      // from outside -- which is exactly the confusion this cost once.
      'catchup': XprsCatchup.instance.statusJson(),
      // The other side of the same exchange: what this station answered to
      // everybody else's catch-up, split by kind of answer.
      'history': XprsHistoryServer.instance.statusJson(),
      'advertising': _canAdvertise,
      'class': _deviceClass().label,
      'powered': _powered,
      'uptime': DateTime.now().difference(_startedAt).inSeconds,
      'neighbors': t?.neighbors.length ?? 0,
      'routes': t?.routes.length ?? 0,
      'beaconsSent': _xprsBeaconsSent, // the only beacon is the XPRS one
      'beaconsHeard': _beaconsHeard,
      'xprsBeaconsSent': _xprsBeaconsSent,
      'xprsBeaconsHeard': _xprsBeaconsHeard,
      'xprsBeaconsFailed': _xprsBeaconsFailed,
      'channelLoad': double.parse(channelLoad().toStringAsFixed(2)),
      'politeness': ['quiet', 'busy', 'saturated'][politenessTier()],
      'beaconIntervalS': beaconIntervalNow().inSeconds,
      'battery': _batteryPct,
      'revision': revision,
      // Custody counters: relaying asserted as a number, not grepped out of a
      // rolling log that holds twenty minutes on a busy device.
      ...MeshCustodyCounters.toJson(),
      // The archiver in the middle: who we lean on, and whether the three
      // joins are actually happening. A message that quietly went nowhere is
      // the whole subject, so it has to be a number and not a log line.
      'archiver': PreferencesService.instanceSync?.xprsArchivers ?? const [],
      'archiverAdopted': _adoptedArchivers.join(','),
      'archiverChoice': {
        'adopted': XprsArchiverChoice.instance.adopted,
        'dropped': XprsArchiverChoice.instance.dropped,
        'replaced': XprsArchiverChoice.instance.replaced,
        'kept': XprsArchiverChoice.instance.kept,
        'target': XprsArchiverChoice.kAutoTarget,
      },
      // Who is volunteering, as this station heard it. Empty here with a
      // volunteer on the air means the claim never reached the station table,
      // which is a different fault from "nobody offered".
      'archiverOffers': [
        for (final st in XprsMonitor.instance.stations.values)
          if (st.services.contains('archive'))
            '${st.callsign}/${st.bearer}/${(DateTime.now().millisecondsSinceEpoch - st.lastMs) ~/ 1000}s'
      ],
      'heldFor': MeshStore.instance.heldSeen(max: 8),
      'mailbox': XprsMailboxCounters.json,
    });
  }

  /// The archivers this station adopted for itself, in the order adopted, so
  /// they can be told apart from the ones the operator named (12.3: an
  /// explicit choice is never second-guessed) and stand down when the
  /// operator names enough of their own.
  List<String> _adoptedArchivers = const [];

  /// The flush on leaving mobile data is hooked once per process.
  bool _unmeteredHooked = false;

  /// Who this station leans on, reconsidered from what it has heard.
  ///
  /// The preference for this has existed since the archiver work started and
  /// nothing ever chose: a fresh phone had an empty list, so its mail was
  /// deposited nowhere and a message written while the recipient slept died
  /// with the sender's next screen lock. Now a station that named none adopts
  /// the one volunteer it can hear — which, on a network with a single
  /// always-on node, is that node, without anybody configuring anything.
  /// The line lane (XPRS.md 13.0.2): dial the archivers this station chose
  /// that said where they answer, at most two sockets. What an archiver
  /// announced is remembered in the preferences, because the station table
  /// is in memory and a pocket device hears the announcement only while it
  /// is attached to a transport.
  ///
  /// Public as [redialArchivers] so a settings change takes effect now rather
  /// than on the next minute tick.
  void redialArchivers() => _dialArchivers();

  void _dialArchivers() {
    final prefs = PreferencesService.instanceSync;
    if (prefs == null || platform.isWeb) return;
    final heard = prefs.xprsArchiverDialsHeard;
    for (final st in XprsMonitor.instance.stations.values) {
      final d = st.dial;
      if (d == null) continue;
      final c = NostrCrypto.bareCallsign(st.callsign);
      if (heard[c] != d) prefs.rememberArchiverDial(c, d);
    }
    // Heard, overlaid by what the person typed: a hand-set dial wins.
    final dials = prefs.xprsArchiverDials;
    final self = NostrCrypto.bareCallsign(tableCallsign);
    final want = <String, XprsDial>{};
    for (final a in prefs.xprsArchivers) {
      final c = a.trim().toUpperCase();
      if (c == self) continue;
      final d = XprsDial.parse(dials[c]);
      if (d == null) continue;
      want[c] = d;
      if (want.length >= 2) break;
    }
    unawaited(XprsLineLane.instance.wantAll(want));
  }

  /// A socket to an archiver came up: ask how much mail it holds for us
  /// (9.12.3, the cheapest ask) and let the catch-up run its ladder.
  ///
  /// Step by step, with a turn of the event loop between: the signatures, the
  /// catch-up and everything that waited for a lane in one go held the thread
  /// that draws for 108 ms at each connection (stall gate, 2026-12-29).
  Future<void> _onLineUp(XprsLineClient c) async {
    final self = NostrCrypto.bareCallsign(tableCallsign);
    if (self.isEmpty) return;
    Future<void> turn() => Future<void>.delayed(Duration.zero);
    // The key first, then the declaration, then the ask. The archiver puts
    // a station on its socket only once a signed line verifies against a
    // key it holds (XprsTcp), and a phone that met it only through this
    // socket had given it none: without these two lines it answered q:mail
    // and delivered nothing, ever (docs/performance.md 8.23).
    final pub = XprsPublisher.instance;
    (await xprsComposeAway(() => [pub.ownIdentityWire()])).forEach(c.send);
    // The device too: what is asked of its X3 comes down this socket.
    final dev = DeviceIdentity.instance;
    final own = dev.ready && !dev.isDevice(self) && dev.scalar != null;
    if (own) {
      (await xprsComposeAway(() => [pub.deviceIdentityWire()])).forEach(c.send);
    }
    await turn();
    final hold = XprsCatchup.instance.mailboxHoldCsv();
    (await xprsComposeAway(() => pub.mailboxWires(hold))).forEach(c.send);
    await turn();
    var ask = XprsPacket.of({
      't': 'request', 'f': self, 'd': c.callsign, 'ts': xprsNowTs(), 'q': 'mail', 'only': self,
    });
    final d = xprsProfileScalar();
    if (d != null) ask = await xprsSignAway(ask, d);
    c.send(ask.encode());
    if (own) {
      final x = await xprsSignAway(
          XprsPacket.of({
            't': 'request', 'f': dev.callsign, 'd': c.callsign, 'ts': xprsNowTs(), 'q': 'mail', 'only': dev.callsign,
          }),
          dev.scalar!);
      c.send(x.encode());
    }
    unawaited(XprsCatchup.instance.tick(self));
    await turn();
    // What was composed with nowhere to put it goes now.
    pub.flushDeferredDeposits();
    await turn();
    unawaited(XprsMailbox.instance.flushWaiting());
    await turn();
    unawaited(XprsPersonCopies.instance.flush());
  }

  /// The cache of archivers' announcements (13.0.5), by callsign, re-read
  /// every ten minutes rather than on every minute's reconsideration.
  Map<String, XprsKnownArchiver> _known = const {};
  int _knownMs = 0;
  int _knownNews = -1;

  Map<String, XprsKnownArchiver> _knownArchivers(int now) {
    // Read again when an archiver became known (xprsArchiverNews): a fresh
    // device learns what keeps each archive going in its first minutes, and
    // its first picks must see it.
    final news = xprsArchiverNews.value;
    if (news != _knownNews) {
      _knownNews = news;
      _knownMs = 0;
    }
    if (now - _knownMs >= 10 * 60000) {
      // With a list in hand the new one is read on the archive's thread and
      // taken when it is there; the first is needed now.
      if (_known.isNotEmpty && XprsArchive.instance.writesOffThread) {
        if (!_knownReading) {
          _knownMs = now;
          _knownReading = true;
          unawaited(xprsKnownArchiversLater(nowMs: now).then((l) {
            if (l.isNotEmpty) _known = {for (final k in l) k.callsign: k};
          }).whenComplete(() => _knownReading = false));
        }
      } else {
        _knownMs = now;
        _known = {for (final k in xprsKnownArchivers(nowMs: now)) k.callsign: k};
      }
    }
    return _known;
  }

  bool _knownReading = false;

  /// Every archiver heard, as offers carrying what the cache of
  /// announcements knows of each (13.0.5): heard on a bearer, or announced
  /// on Reticulum by a station that has claimed serve:archive itself
  /// (xprsArchiversHeard). A desktop with no radio hears no serve:archive at
  /// all, and a relay announcement alone once had a fresh station lean on a
  /// gone archiver for hours.
  ///
  /// Also the archivers known only from their announcements (13.0.5) that
  /// this station can address now: an internet-only phone hears few in
  /// earshot, and the choice of three places needs more than one to choose
  /// from (2026-12-19). Each offer carries what ranks it besides the
  /// conditions: `bw:`, the Reticulum hops to it and how far away it says
  /// it is from where this station last was.
  List<ArchiverOffer> _archiverOffers(int now) {
    final known = _knownArchivers(now);
    final here = _ownPlace(now);
    final rns = RnsService.instance;
    ArchiverOffer offer(String call, int lastMs, String bearer, int uptimeS) {
      final c = NostrCrypto.bareCallsign(call).trim().toUpperCase();
      final k = known[c];
      final hops = (rns.announcedVia(c)?['hops'] as int?) ?? 0;
      return ArchiverOffer(
        callsign: c,
        lastHeardMs: lastMs,
        bearer: bearer,
        uptimeS: uptimeS,
        room: k?.room ?? true,
        rank: k?.rank ?? 0,
        bwBytesPerS: k?.bwBytesPerS ?? 0,
        hops: hops,
        metres: k?.metresFrom(here),
        seenSlots: XprsArchiverChoice.instance.seenSlots(c, now),
        reach: XprsArchiverChoice.instance.reachOf(c, now),
        looksAlwaysOn: xprsLooksAlwaysOn(
          callsign: c,
          services: const ['archive'],
          bearer: bearer == 'lan' ? 'lan' : 'rns',
          count: k?.count ?? 0,
          uptimeSeconds: uptimeS,
          named: const {},
        ),
      );
    }

    final out = [
      for (final h in xprsArchiversHeard())
        offer(h.callsign, h.lastMs, h.bearer, h.uptimeS),
    ];
    final heard = {for (final o in out) o.callsign};
    for (final k in known.values) {
      final c = k.callsign.trim().toUpperCase();
      if (k.stale || heard.contains(c)) continue;
      if (!XprsPublisher.instance.canHandTo(c) &&
          rns.lxmfDestForCallsign(c).isEmpty &&
          !rns.isWappStation(c)) {
        continue;
      }
      out.add(offer(c, k.announcedMs, 'rns', xprsUptimeSeconds(k.uptime)));
    }
    return out;
  }

  /// Where this station last was, for the distance to an archiver: the
  /// kept fix while it is under a week old, else the place its owner typed.
  ({double lat, double lon})? _ownPlace(int now) {
    final pos = XprsSharedPosition.instance;
    final fix = pos.loadFix();
    if (fix.latLon.isNotEmpty &&
        now - fix.ms <= XprsSharedPosition.lastFixMaxAge.inMilliseconds) {
      final p = xprsParseLatLon(fix.latLon);
      if (p != null) return p;
    }
    final typed = pos.fixed();
    return typed.isEmpty ? null : xprsParseLatLon(typed);
  }

  /// May our own mail [key] go to [peer], a station met over Bluetooth that
  /// is not its recipient? Bluetooth is how people in a street carry each
  /// other's messages, so every station met gets a copy; it is also the one
  /// bearer everybody there shares, so a copy goes once per station, within
  /// an hourly share, never to a station that has it on the LAN already, and
  /// only for what is worth carrying: no live negotiation, no command that
  /// acts on a station, nothing `scope:local` (XprsMailbox.worthKeeping).
  bool _mayMule(String key, Uint8List wire, String peer) {
    final ledger = XprsCopyLedger.instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (ledger.has(key, peer) || !ledger.bluetoothRoom(peer, now)) {
      return false;
    }
    final st = XprsMonitor.instance.stations[peer.toUpperCase()];
    final onLan = XprsLinePeers.instance.isConnected(peer) ||
        XprsLineLane.instance.connectedTo(peer) ||
        (st != null && st.bearer == 'lan' && now - st.lastMs <= 600000);
    // What a row is was judged once, when it was stored (MeshStore `live`,
    // XprsMailbox.worthCarrying): this ran for every row of every batch, a
    // packet parsed each time, 250 to 700 ms a batch on a carrier of 700
    // rows (performance.md 8.37). Only the lookups are left.
    return !onLan;
  }

  /// Archivers in reach past the room, best first: where XprsMailbox leaves
  /// its one extra copy. Radio-only ones are left to the Bluetooth hand-over,
  /// which reaches every station met (MeshStore.pendingFor).
  List<String> _nearbyArchivers() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return [
      for (final o in XprsArchiverChoice.ranked(_archiverOffers(now),
          selfBase: NostrCrypto.bareCallsign(tableCallsign), nowMs: now))
        if (!o.offGrid) o.callsign.trim().toUpperCase(),
    ];
  }

  /// Where one spare copy may go: [_nearbyArchivers], unless the person
  /// keeps their words only with the archivers they chose, who then leaves
  /// no spare copy with whoever is in reach. A letter's (XprsMailbox) and a
  /// group record's (XprsGroupDeposit) spare alike.
  List<String> _spareArchivers() =>
      (PreferencesService.instanceSync?.xprsOnlyChosenArchivers ?? false)
          ? const <String>[]
          : _nearbyArchivers();

  /// A group record's spare: an archiver in reach first, then the ones the
  /// announcements name (13.0.5), best kept first. A phone hears few
  /// archivers in reach (the C61 heard only a Bluetooth board), and a
  /// group nobody on the internet holds cannot be found by a request from
  /// elsewhere (10.3, 12.9). [XprsGroupDeposit.canName] skips the ones this
  /// station cannot address.
  List<String> _groupSpareArchivers() {
    final near = _spareArchivers();
    if (PreferencesService.instanceSync?.xprsOnlyChosenArchivers ?? false) {
      return near;
    }
    final known = _knownArchivers(DateTime.now().millisecondsSinceEpoch)
        .values
        .where((k) =>
            !k.stale &&
            k.room &&
            !DeviceIdentity.instance.isDevice(k.callsign))
        .toList()
      ..sort((a, b) => b.rank.compareTo(a.rank));
    return [...near, for (final k in known) k.callsign.trim().toUpperCase()];
  }

  void _reconsiderArchiver() {
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return;
    final self = NostrCrypto.bareCallsign(tableCallsign);
    final now = DateTime.now().millisecondsSinceEpoch;
    final offers = _archiverOffers(now);
    // How reliably each one is there, measured here: saved when a slot of
    // the week is newly marked, at most once per archive per six hours.
    if (XprsArchiverChoice.instance.noteHeard(offers, now)) {
      prefs.xprsArchiverSeen = XprsArchiverChoice.instance.exportSeen();
    }
    // What the operator configured, minus whatever WE adopted — an adopted
    // archiver is written to the same list so every reader (the deposit,
    // the mailbox declaration, the gossip ask) sees one list.
    final adoptedNow = _adoptedArchivers;
    final configured = [
      for (final c in prefs.xprsArchivers)
        if (!adoptedNow.contains(c.trim().toUpperCase())) c,
    ];
    final before = prefs.xprsArchivers;
    final reach = _noteArchiverReach(
        prefs, [...configured, ...adoptedNow], offers, now);
    final dev = DeviceIdentity.instance;
    XprsArchiverChoice.instance.reconsider(
      offers: offers,
      selfBase: self,
      autoEnabled: prefs.xprsArchiverAuto,
      configured: configured,
      adoptedNow: adoptedNow,
      lastReachMs: reach,
      adoptedAtMs: prefs.xprsArchiverAdoptedAtMs,
      // This device's own X3 keeps everything already: it is the archive
      // the list is in addition to.
      exclude: {if (dev.ready) dev.callsign},
      unansweredSinceMs: XprsArchiverChoice.instance.unansweredSinceMs,
      nowMs: now,
      adopt: (calls) {
        final gone = adoptedNow.where((c) => !calls.contains(c)).toList();
        final added = calls.where((c) => !adoptedNow.contains(c)).toList();
        _adoptedArchivers = List.unmodifiable(calls);
        // Persisted, or a restart turns an ADOPTED archiver into what looks
        // like the operator's own choice: it would then never be
        // reconsidered, and a volunteer that went away for good would be
        // leaned on for ever.
        prefs.xprsArchiversAdopted = calls;
        final was = prefs.xprsArchiverAdoptedAtMs;
        prefs.xprsArchiverAdoptedAtMs = {
          for (final c in calls) c: was[c] ?? now,
        };
        final list = [...configured];
        for (final c in calls) {
          if (!list.contains(c)) list.add(c);
        }
        prefs.xprsArchivers = list;
        LogService.instance.add('Archiver: '
            '${added.isEmpty ? "" : "adopted ${added.join(",")} "}'
            '${gone.isEmpty ? "" : "stood down ${gone.join(",")} "}'
            '(${list.length} chosen, ${XprsArchiverChoice.kAutoTarget} '
            'wanted besides this device, 12.3)');
      },
    );
    archiversSet(before, prefs.xprsArchivers);
    _measureArchive(offers, self, now);
  }

  bool _measuring = false;

  /// One visit a minute at most, to an archive this station might lean on or
  /// does: whether it answers decides more than what it says of itself. On
  /// mobile data or a low battery nothing is measured.
  void _measureArchive(List<ArchiverOffer> offers, String self, int now) {
    final prefs = PreferencesService.instanceSync;
    if (_measuring || prefs == null || !prefs.xprsArchiverAuto) return;
    // On battery only while there is nobody to leave mail with.
    if (!PowerState.instance.worksForOthers && prefs.xprsArchivers.isNotEmpty) return;
    if (RnsService.instance.onMeteredNetwork || !RnsService.instance.isUp) return;
    final dev = DeviceIdentity.instance;
    final next = XprsArchiverChoice.instance.toMeasure(offers,
        selfBase: self, nowMs: now, exclude: {if (dev.ready) dev.callsign});
    if (next == null) return;
    _measuring = true;
    unawaited(StationVisits.instance
        .to(next)
        .then((v) {
          // Not known where it is: that is no answer either, or it would be
          // tried first again every minute.
          if (v == null && StationVisits.instance.faultOf(next) == 'unknown') {
            _archiveVisited(next, false);
          }
        })
        .catchError((_) {})
        .whenComplete(() => _measuring = false));
  }

  final Map<String, int> _learnedAt = {};
  int _learnNextMs = 0;
  bool _learning = false;

  /// Asked of one archive this often, and one every so many minutes: often while
  /// few are known, so a device that just started finds them all from the first
  /// one it reaches.
  static const Duration _learnEvery = Duration(minutes: 30);

  /// Who the other archives are, from the ones already known (12.9, 13.0.5):
  /// each gives the cards of all it knows. An archive used to be asked about
  /// itself alone, so two archives with no friend in common never met.
  void _learnArchives() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_learning || now < _learnNextMs || !XprsArchive.instance.ready) return;
    if (RnsService.instance.onMeteredNetwork || !RnsService.instance.isUp) return;
    final me = NostrCrypto.bareCallsign(tableCallsign).toUpperCase();
    final known = _knownArchivers(now).keys.toList();
    // The map of all archives is for whoever serves others; a phone on battery
    // needs the three it uses.
    if (!PowerState.instance.worksForOthers && known.length >= 3) {
      _learnNextMs = now + 10 * 60000;
      return;
    }
    final from = <String>{
      ...XprsCanonical.instance.archives,
      ...?PreferencesService.instanceSync?.xprsArchivers,
      ...known,
    }.map((c) => NostrCrypto.bareCallsign(c).trim().toUpperCase()).where((c) =>
        c.isNotEmpty && c != me && !DeviceIdentity.instance.isDevice(c) &&
        XprsArchiverChoice.instance.reachOf(c, now) >= 0 &&
        now - (_learnedAt[c] ?? 0) >= _learnEvery.inMilliseconds).toList();
    if (from.isEmpty) return;
    final a = from.first;
    _learning = true;
    _learnedAt[a] = now;
    _learnNextMs = now + (known.length < 6 ? 1 : 10) * 60000;
    unawaited(_cardsFrom(a).catchError((_) {}).whenComplete(() => _learning = false));
  }

  Future<void> _cardsFrom(String a) async {
    final v = await StationVisits.instance.to(a);
    final r = await v?.call('GET', '/api/xprs/archives');
    if (r == null || !r.ok || r.json['wires'] is! List) return;
    final news = await takeCards(a, r.json['wires'] as List);
    if (news > 0) {
      LogService.instance.add('XPRS: $news announcement(s) of other archives from $a (13.0.5)');
    }
  }

  /// Cards of other archives that [from] gave ([wires]): what is new of them is
  /// received like any packet from the internet. How many announcements those
  /// were. In slices: three hundred cards parsed, looked up and received in one
  /// go held the drawing thread of a phone for 167 ms (stall gate, 2026-12-29).
  static Future<int> takeCards(String from, List wires, {int sliceMs = 8}) async {
    final slice = Stopwatch()..start();
    Future<void> turn() async {
      if (slice.elapsedMilliseconds < sliceMs) return;
      await Future<void>.delayed(Duration.zero);
      slice.reset();
    }

    final keys = <XprsPacket>[], rest = <XprsPacket>[];
    for (final w in wires.take(300)) {
      final p = w is String ? XprsPacket.parse(w) : null;
      if (p != null && xprsKindOf(p['f'] ?? '') == XprsKind.station) {
        if (p.type == 'identity') keys.add(p);
        if (p.type == 'service' || p.type == 'observation') rest.add(p);
      }
      await turn();
    }
    final archive = XprsArchive.instance;
    var news = 0;
    // Keys first: what the others of the same station say is checked with it.
    for (final p in [...keys, ...rest]) {
      final id = xprsIdentifier(p);
      if (archive.wireById(id) == null && archive.pendingWire(id) == null) {
        if (p.type == 'service') news++;
        PacketGateway.instance.receiveInternet(
            from, Uint8List.fromList(utf8.encode(xprsAppendVia(p, from).encode())));
      }
      await turn();
    }
    return news;
  }

  void _archiveVisited(String call, bool answered) {
    XprsArchiverChoice.instance
        .noteVisit(call, answered, DateTime.now().millisecondsSinceEpoch);
    PreferencesService.instanceSync?.xprsArchiverVisits =
        XprsArchiverChoice.instance.exportVisits();
    if (answered) XprsTriplicate.instance?.reached(call);
  }

  /// When each archiver of the list was last reachable, kept across
  /// restarts (XprsArchiverChoice.kReplaceAfter). Reachable: heard fresh as
  /// an offer, or a directed lane to it now. Written at most once an hour
  /// per archiver, and when one joins or leaves the list.
  Map<String, int> _noteArchiverReach(PreferencesService prefs,
      List<String> list, List<ArchiverOffer> offers, int now) {
    final was = prefs.xprsArchiverReachMs;
    final out = <String, int>{};
    var changed = false;
    for (final raw in list) {
      final c = raw.trim().toUpperCase();
      if (c.isEmpty || out.containsKey(c)) continue;
      final heard = offers.any((o) =>
          o.callsign.trim().toUpperCase() == c &&
          now - o.lastHeardMs < XprsArchiverChoice.kFreshFor.inMilliseconds);
      final prev = was[c];
      if (heard || XprsPublisher.instance.canHandTo(c)) {
        if (prev == null ||
            now - prev > const Duration(hours: 1).inMilliseconds) {
          out[c] = now;
          changed = true;
        } else {
          out[c] = prev;
        }
      } else {
        // First seen in the list: its week starts now.
        out[c] = prev ?? now;
        if (prev == null) changed = true;
      }
    }
    if (changed || out.length != was.length) prefs.xprsArchiverReachMs = out;
    return out;
  }

  /// The person's other devices (XprsOwnDevices): their words kept here,
  /// their archiver list taken. Wired once; every hook reads current state.
  void _wireOwnDevices() {
    String? keyNpub;
    Uint8List? key;
    XprsOwnDevices.instance
      ..checkAway = xprsWarmVerdict
      ..log = LogService.instance.add
      ..loadSiblings =
          (() => PreferencesService.instanceSync?.xprsOwnDeviceX3s ?? const [])
      ..saveSiblings = ((v) => PreferencesService.instanceSync?.xprsOwnDeviceX3s = v)
      ..held = ((id) => XprsArchive.instance.wireById(id) != null)
      ..heldAway = XprsArchive.instance.holdsLater
      ..ownKey = () {
        final npub = ProfileService.instance.activeProfile?.npub ?? '';
        if (npub != keyNpub) {
          keyNpub = npub;
          try {
            key = npub.isEmpty
                ? null
                : Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(npub)));
          } catch (_) {
            key = null;
          }
        }
        return key;
      }
      ..deviceX3 = () {
        final dev = DeviceIdentity.instance;
        return dev.ready && !dev.isDevice(tableCallsign) ? dev.callsign : '';
      }
      ..keep = ((p, bearer) =>
          XprsArchive.instance.admit(p, bearer: bearer, own: true))
      ..letter = MeshCourier.instance.deliverOwnLetter
      ..list = (() => PreferencesService.instanceSync?.xprsArchivers ?? const [])
      ..chosenAt = (() => PreferencesService.instanceSync?.xprsArchiversAt ?? 0)
      ..setList = (before, after, at) {
        final prefs = PreferencesService.instanceSync;
        if (prefs == null) return;
        prefs.xprsArchivers = after;
        LogService.instance.add('XPRS: archivers from another of my devices: '
            '${after.join(",")}${at == null ? " (merged)" : ""}');
        archiversSet(before, after, chosenAt: at);
      }
      ..declare = (() => unawaited(XprsMailbox.instance.declare()))
      ..answer = ((p, bearer) => XprsIngest.onCommand?.call(p,
          selfBase: NostrCrypto.bareCallsign(tableCallsign), bearer: bearer));
  }

  /// The archivers this device leans on went from [before] to [after]: by
  /// its own choice (above) or by its owner's (Settings, the API). Says
  /// where its mail should be left, and has everything it holds said again
  /// to the archivers it now leans on, which never heard it (12.9.2: the
  /// archivers index the holders). Nothing when the list did not change.
  ///
  /// [chosenAt] (epoch seconds) when the person chose the list, here or on
  /// another of their devices: said as `since:` so their devices keep the
  /// newest choice (XprsOwnDevices). An adopted volunteer is nobody's choice.
  void archiversSet(List<String> before, List<String> after, {int? chosenAt}) {
    final prefs = PreferencesService.instanceSync;
    if (chosenAt != null && prefs != null) prefs.xprsArchiversAt = chosenAt;
    if (after.join(',') == before.join(',') || after.isEmpty) return;
    // Say where our mail should be left, but only when the answer changed:
    // a declaration is how the far side knows where to send its receipt
    // (13.12), and repeating an unchanged one is airtime for nothing.
    unawaited(XprsMailbox.instance.declare());
    _archiversChanged.add(after);
  }

  final StreamController<List<String>> _archiversChanged =
      StreamController<List<String>>.broadcast();

  /// The archivers this station leans on changed (one was adopted, or the
  /// operator named others): the new list.
  Stream<List<String>> get archiversChanged => _archiversChanged.stream;

  /// `uptime:` as seconds. The wire writes a quantity with its unit (4.5):
  /// `9day`, `36hour`, `900s`. Unknown or absent reads as zero, which only
  /// costs a station its place in a tie-break.
  /// Re-read the archive's limits and the admission policy after the operator
  /// changes them, so a switch takes effect now rather than at the next boot.
  void applyArchiveLimits() {
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return;
    XprsArchive.instance
      ..maxBytes = prefs.xprsArchiveMaxMb * 1024 * 1024
      ..maxAgeDays = prefs.xprsArchiveMaxDays;
    XprsIngest.reloadPolicy();
    // The budget an always-on archiver runs its gossip table at (12.9.4:
    // "budgets raised as far as the machine allows"). Set at start too;
    // re-read here so becoming one does not need a restart.
    XprsGossip.instance.maxBytes =
        prefs.xprsAlwaysOn ? 256 * 1024 * 1024 : XprsGossip.defaultMaxBytes;
  }

  /// 12.8.1's release-on-hearing, throttled: one attempt per callsign per
  /// half minute however chatty their beacons.
  final Map<String, int> _releaseTriedMs = {};

  void _onDirectHeard(String callsign, String bearer, {bool viaApi = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _releaseTriedMs[callsign] ?? 0;
    if (now - last < 30000) return;
    // Arm the throttle BEFORE the store probe, not only on a hit: this sits
    // on the funnel, every beacon lands here, and pendingFor is a zx
    // query on the main isolate. Armed only on a hit, the empty case — which
    // is nearly every packet on a busy bench — paid that query per beacon,
    // forever (docs/performance.md 4.2: a cheap call in a hot loop IS the
    // drain).
    _releaseTriedMs[callsign] = now;
    if (_releaseTriedMs.length > 256) {
      _releaseTriedMs.remove(_releaseTriedMs.keys.first);
    }
    // A station the last report did not name has just appeared at our ear:
    // that is the event a holder of its mail is waiting for, so the report
    // goes now rather than on the minute. One set lookup on the hot path;
    // the reporter's own gap keeps a crowd arriving one by one to a report a
    // minute.
    if (!_hearsReporter.reported.contains(callsign.split('-').first)) {
      _reportHeard();
    }
    // Heard through the web page: the report above is the whole of what the
    // hearing owes. A browser reads its mail from the archive through the
    // page (WebChatApi.archivePublicRows) and hears no LAN datagram, so a
    // re-air here would spend the LAN on a copy nobody receives.
    if (viaApi) return;
    final pending = MeshStore.instance.releasableFor(callsign,
        selfCallsign: tableCallsign, alsoSelf: _aliases);
    if (pending.isEmpty) return;
    LogService.instance.add(
        'Mesh: $callsign heard on $bearer with ${pending.length} to release '
        '(12.8.1)');
    if (bearer == 'ble') {
      // The session lane: clear the backoff and decide now. When that lane has
      // the peer in hand -- a dial just went out, or a session with it is up
      // -- the held mail crosses over the link and the air is left alone.
      if (MeshTransferScheduler.instance.pokeFor(callsign)) return;
      // Otherwise the radio is spoken for (a session with somebody else, a
      // dial in flight, a backoff), and the peer is beaconing at us RIGHT NOW
      // -- so this is when an advert has the best chance of being heard. Fall
      // through and re-air, paced by the store's release backoff (0, 30, 120,
      // 600 s) so a peer that beacons every thirty seconds does not draw the
      // same frame every thirty seconds. Bench 2026-09-04: a 1:1 whose single
      // advert was lost sat in the store for 86 s while the scheduler was
      // busy with a hub, and the target beaconed at us twice in that time.
      LogService.instance.add(
          'Mesh: session lane busy — re-airing for $callsign instead');
    }
    // Re-air the held wires, paced, under the publisher's budgets. The
    // receipt (13.7) is what marks them done -- an aired copy is an attempt,
    // not a delivery.
    unawaited(() async {
      for (final m in pending) {
        // The stored wire is bytes; the publisher speaks text wires. A held
        // frame that is not UTF-8 XPRS (a binary custody blob) stays on the
        // session lane and is skipped here.
        final wire = utf8.decode(m.wire, allowMalformed: true);
        if (!wire.startsWith('t:')) continue;
        // Only mail is released, which is the third place this same rule
        // belongs and the last one to get it. Custody ACCEPTANCE has said it
        // since it was written — "an observation, a status or a poll is aired,
        // not couriered" — and delivery got it when machine packets were
        // arriving as somebody's chat messages. Releasing had no test at all,
        // because until now only a t:message could ever be parked.
        //
        // It becomes load-bearing the moment anything else can be: a directed
        // packet handed to the session lane is parked in this same store, and
        // without this it would be re-aired here as a broadcast, minutes late,
        // which is precisely the airtime the session lane exists to save.
        // A no-op today, by construction, and the guard that keeps it one.
        // Mail, by shape rather than by the one type chat uses (12.7). A
        // `t:file` describing a picture, the `t:command` asking for its bytes
        // and the `t:receipt` that ends somebody's retry ladder are all lost
        // in exactly the same way as a `t:message` when the holder refuses to
        // hand them over.
        final held = XprsPacket.parse(wire);
        if (held == null || !xprsIsMail(held)) continue;
        // A receipt older than three days is not worth the air any more.
        if (XprsMailbox.staleReceipt(held)) {
          _dropHeld(m.key);
          XprsMailboxCounters.receiptsExpired++;
          continue;
        }
        // Parked by a version that pushed e-mail: its reader asks for it.
        if (xprsOnlyForWhoAsks(held)) {
          _dropHeld(m.key);
          continue;
        }
        final out = _relayable(wire);
        if (out == null) continue;
        // Attempt recorded BEFORE the air, so a throw or a refused bearer
        // still backs the row off rather than re-airing it every 30 s.
        MeshStore.instance.noteReleased(m.key);
        await XprsPublisher.instance.publishWire(out,
            verbatim: true, slot: 'release:${m.key}', prefer: bearer);
        // An ask or its answer is handed over once (12.8.2), here as in the
        // mailbox sweep: measured, one held ask re-aired 15 times in a second
        // as its target's beacons kept arriving.
        if (XprsMailbox.handOverOnce(held)) _dropHeld(m.key);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      }
    }());
  }

  /// A held packet let go for good: purged, and remembered like a receipt
  /// so a copy another holder hands back is not parked all over again
  /// (measured: a result bouncing between three archivers was re-aired every
  /// 20 s after this holder had already let it go).
  static void _dropHeld(String key) {
    MeshStore.instance.purgeAm(key);
    MeshStore.instance.recordReceivedAm(key);
  }

  // ── facade for the wapp layer ─────────────────────────────────────────────
  // lib/wapp must not reach into the mesh internals (docs/architecture.md §1):
  // that is how store-and-forward ended up inside a wapp. Everything the wapp
  // layer legitimately needs goes through these three, and the guard
  // (no-transport-in-wapp-layer) keeps it that way.

  /// Parked-mail counts, live transfers and quotas — what the mesh status HAL
  /// endpoint reports.
  Map<String, dynamic> storeStatus() {
    final c = MeshStore.instance.countsSeen();
    return {
      'inTransit': c.inTransit,
      'archived': c.archived,
      'bytes': c.bytes,
      'receivedAms': c.receivedAms,
      'quotaBytes': MeshStore.instance.quotaBytes,
      'spoolPending': MeshBulkSpool.instance.pendingCount(),
      'spoolQuotaBytes': MeshBulkSpool.instance.quotaBytes,
      // Whether this device carries other people's mail (see setQuotaPref's
      // 'scfEnabled'). 1 by default.
      'enabled': MeshStore.instance.carryForOthers ? 1 : 0,
      // The limits on other people's mail (MeshStore.perSenderMax and the two
      // hourly ones) and what each turned away.
      'perSenderMax': MeshStore.instance.perSenderMax,
      'perSenderPerHour': MeshStore.instance.perSenderPerHour,
      'othersPerHour': MeshStore.instance.othersPerHour,
      'refusedSenderHeld': MeshStore.instance.refusedSenderHeld,
      'refusedSenderRate': MeshStore.instance.refusedSenderRate,
      'refusedOthersRate': MeshStore.instance.refusedOthersRate,
    };
  }

  /// What this device is holding for other people, newest first.
  List<Map<String, dynamic>> held({int limit = 200}) =>
      MeshStore.instance.heldJson(
          limit: limit, selfCallsign: tableCallsign, alsoSelf: _aliases);

  /// What ANOTHER station is carrying, as plain rows; null when it could not
  /// be reached (or does not serve listings).
  ///
  /// Browsing a neighbour's custody store means dialling it and running an MSP
  /// session — a transport act, and therefore this layer's job rather than the
  /// caller's. The rows come back as data, so a screen can render them without
  /// naming a session type: `{am, target, urg, len, ageS}`, the same shape the
  /// wapp-facing broker uses (mesh_carry_broker.dart).
  Future<List<Map<String, dynamic>>?> carriedBy(String callsign) async {
    final entries = await MeshSessionManager.instance.browseCarried(callsign);
    if (entries == null) return null;
    return [
      for (final e in entries)
        {
          'am': e.am,
          'target': e.target,
          'urg': e.urg,
          'len': e.len,
          'ageS': e.ageS,
        },
    ];
  }

  /// Take custody of [ids] from [callsign] — they transfer over the session
  /// and land in our own store. True when the request went out on a live one.
  Future<bool> takeCustody(String callsign, List<String> ids) =>
      MeshSessionManager.instance.pullCarried(callsign, ids);

  /// Bulk-lane transfers in flight.
  List<Map<String, dynamic>> transfers() =>
      MeshBulkSpool.instance.transfersJson();

  /// How much disk this device offers: `msgQuotaMb` for other people's mail,
  /// `bulkQuotaMb` for the file lane. Returns false on an unknown key.
  bool setQuotaPref(String key, int mb) {
    if (mb < 0) return false;
    switch (key) {
      case 'msgQuotaMb':
        MeshStore.instance.quotaBytes = mb * 1024 * 1024;
      case 'bulkQuotaMb':
        MeshBulkSpool.instance.quotaBytes = mb * 1024 * 1024;
      case 'scfEnabled':
        // Not a quota — a yes/no — but it rides the same one-int channel, so
        // the wapp needs no second HAL to ask for it. 0 = carry nothing for
        // anyone else; anything else = carry (the default).
        MeshStore.instance.carryForOthers = mb != 0;
        unawaited(PreferencesService.instanceSync
            ?.setMeshCarryForOthers(mb != 0) ?? Future<void>.value());
      default:
        return false;
    }
    return true;
  }

  /// A wapp echoed an outgoing 1:1 bubble. The core decides what that means for
  /// delivery (today: queue any attachment it references on the bulk lane).
}

/// 64 hex chars → 32 bytes, for the content-addressed fetch APIs.
Uint8List _hexBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Above this, a file fetched over the internet lane into a folder is
/// written there piece by piece and never held in memory (an app update is
/// about 60 MB; a chat picture or a firmware image stays below).
const int kInternetToDiskBytes = 8 << 20;
