/*
 * RnsService — app-facing facade that runs a Reticulum node on the main isolate
 * for device-to-device validation. It owns an identity + a SINGLE destination
 * "aurora.chat", a transport (acting as a transport node so a TCP-server host
 * relays between connected clients), and one or more interfaces (TCP client, TCP
 * server, or BLE broadcast).
 *
 * "Chat" here is deliberately simple and broadcast-friendly: a message is an
 * announce of our destination carrying the text as app_data. Announces are
 * inherently one-to-many, so a single transmission reaches every peer — the same
 * property over LAN (UDP/TCP) and BLE. Received announces from other identities
 * land in [inbox].
 *
 * Driven over the remote API (the /api/rns endpoints) so it can be validated
 * headlessly on
 * phones (adb) and on Linux, mirroring how the I2P node was tested.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io' hide File, Directory, FileSystemEntity, Link;
import 'package:file/file.dart';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'package:xprs_core/src/platform/ble_rns_radio.dart';
import '../files/capacity_governor.dart';
import '../files/giving.dart';
import 'package:hex/hex.dart';

import '../mesh/mesh_service.dart';
import '../mesh/mesh_courier.dart';
import '../xprs/xprs_key_wait.dart';
import '../xprs/xprs_lan.dart';
import '../people/xprs_people.dart';
import '../xprs/xprs_callsign.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_catchup.dart';
import '../xprs/xprs_archive_policy.dart';
import '../xprs/xprs_station_policy.dart';
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_groups.dart';
import '../xprs/xprs_self.dart';
import '../xprs/xprs_lxmf_bridge.dart';
import '../xprs/xprs_outbox.dart';
import '../xprs/xprs_sig.dart'
    show
        xprsAlternateKeys,
        xprsProfilePubXonly,
        xprsVerify,
        XprsSigState;
import '../receive/packet_gateway.dart';
import '../receive/core_state.dart';
import '../receive/wapp_delivery.dart';
import '../xprs/xprs_hosting.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_group_act.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_monitor.dart';
import '../xprs/xprs_activity.dart';
import '../bridges/xprs_networks.dart';
import '../xprs/xprs_qos.dart' show xprsTsEpoch;
import '../xprs/xprs_presence.dart';
import '../xprs/xprs_primary.dart' show kXprsPrimaryHost;
import '../xprs/xprs_tcp.dart';
import '../xprs/xprs_vocab.dart';
import 'package:reticulum/reticulum.dart';
import '../log_service.dart';
import '../power_state.dart';
import 'lxmf_away.dart';
import 'station_ways.dart';
import 'rns_iface_kind.dart';
import '../media_disk_cache.dart';
import '../../util/compat.dart' show kIsWeb;
import '../social/backfill_pace.dart';
import '../social/direct_follow_resolver.dart';
import '../social/keep_service.dart';
import '../social/archiver_service.dart';
import '../social/mirror_service.dart';
import '../social/node_profile_service.dart';
import '../social/pointer_sync_service.dart';
import '../folders/disk_folder_manager.dart';
import '../folders/folder_event.dart'
    show kKindFolderKeyset, kKindFolderOp, kFolderTag, FolderShareType, FileEntry, pieceSizeForFile;
import '../folders/folder_keystore.dart';
import '../folders/folder_relay.dart';
import '../folders/folder_service.dart';
import '../folders/folder_state.dart';
import '../folders/folder_export.dart';
import '../folders/folder_subscriptions.dart';
import '../folders/folder_meta.dart';
import '../folders/ntorrent.dart';
import '../folders/piece_hashes.dart';
import '../background_service.dart';
import '../flash/flash_catalog_io.dart' show flashSha256OfFile;
import '../xprs/xprs_files.dart' show XprsFileServer;
import '../mesh/mesh_store.dart';

import '../../storage/store_db.dart' show storeSecretFor;
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../../profile/secure_file.dart';
import '../preferences_service.dart';
import '../../util/nostr_imeta.dart';
import 'observed_store.dart';
import 'wapp_mailbox.dart';
import 'lxmf_prop_store.dart';
import '../../platform/fs.dart';
import 'package:xprs_core/src/platform/os.dart' as platform;
import 'package:meta/meta.dart';
import 'package:xprs_core/src/platform/off_thread.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/notifications/notification.dart';

// Our Reticulum destination namespace is "xprs" (the platform); XPRS is one
// branch of it. All overlay services share it: xprs/chat, xprs/files,
// xprs/dht, xprs/relay. (LXMF stays the standard lxmf/delivery for
// interop with Sideband/NomadNet.)
const String _app = 'xprs';
const List<String> _aspects = ['chat'];
// Dedicated destination for wapp-to-wapp datagrams (circles, etc.), kept off the
// chat/files/dht/relay destinations so its traffic demultiplexes cleanly.
const List<String> _aspectsWapp = ['wapp'];

class RnsService {
  RnsService._() {
    // The Firmwares wapp seals a station's WiFi password to the station's
    // key, and reads that key through hal_xprs_station: the same map again.
    XprsMonitor.instance.npubOf = (call) {
      final hex = pubkeyForCallsign(call);
      if (hex == null || hex.isEmpty) return null;
      try {
        return NostrCrypto.encodeNpub(hex);
      } catch (_) {
        return null;
      }
    };
    // The XPRS archive verifies signatures with whatever keys this node has
    // learned from beacons and announces. Wired here, in the one place that
    // owns the callsign→key map, so the archive itself needs no node.
    XprsArchive.instance.keyResolver = (base) {
      final hex = pubkeyForCallsign(base);
      if (hex == null || hex.isEmpty) return null;
      try {
        return Uint8List.fromList(HEX.decode(hex));
      } catch (_) {
        return null;
      }
    };
    // A callsign is held by lease (6.4.2, XprsPeople.claimCallsign): a
    // packet from it is good only under its holder's key. The resolver
    // above already answers with the holder; this catches an issued
    // callsign whose key a caller handed over from elsewhere.
    xprsAlternateKeys = (callsign) {
      // Called for every packet that did not verify. Nearly all of those
      // are from a callsign a key derives, which has no other key: two
      // character tests settle it before anything is looked up.
      if (XprsPeople.callType(callsign) != XprsIdType.licence) return const [];
      final hex = pubkeyForCallsign(callsign);
      if (hex == null) return const [];
      try {
        return [Uint8List.fromList(HEX.decode(hex))];
      } catch (_) {
        return const [];
      }
    };
    // Closed groups verify the same way and from the same map: section 26 is
    // built entirely on signatures, so an act nobody can check must not move a
    // roster. Same shape as the archive's resolver above, deliberately.
    XprsGroups.instance.keyResolver = (base) {
      var hex = pubkeyForCallsign(base);
      if ((hex == null || hex.isEmpty) && base.startsWith('X6')) {
        // A collection keeps its key in its own durable store (10.11). A
        // group has none (10.1): its acts are signed by people.
        final npub = XprsGroupKeys.instance.npubFor(base);
        if (npub != null && npub.isNotEmpty) {
          try {
            hex = NostrCrypto.decodeNpub(npub);
          } catch (_) {}
        }
      }
      if (hex == null || hex.isEmpty) {
        // Our own acceptance or leaving: this station never hears its own
        // packet, so its key is in the map only if something else put it
        // there. Without it a fresh device's own "accept" stays unverified
        // and the person is shown as invited after joining.
        return XprsSelf.instance.isMine(base) ? xprsProfilePubXonly() : null;
      }
      try {
        return Uint8List.fromList(HEX.decode(hex));
      } catch (_) {
        return null;
      }
    };
    // Every verified group act is written to the per-group store, together with
    // the group's key the moment we hold it -- so a restart rebuilds a full,
    // verified roster from the group's own record rather than scavenging the
    // general archive (which drops a member's key binding).
    XprsGroups.instance.onActVerified = (group, id, wire, ts) {
      final keys = XprsGroupKeys.instance;
      keys.putAct(group, id, wire, ts);
      if (group.startsWith('X6')) {
        final hex = pubkeyForCallsign(group);
        if (hex != null && hex.isNotEmpty) {
          try {
            keys.rememberGroupKey(group, NostrCrypto.encodeNpub(hex));
          } catch (_) {}
        }
      }
    };
    // A group's founding and its admins' identities are its record too
    // (XPRS.md 10.1), kept with its acts; and which of them its chosen
    // archivers recorded (10.6.1).
    XprsGroups.instance.onIdentityKept =
        (group, id, wire, ts) => XprsGroupKeys.instance.putAct(group, id, wire, ts);
    XprsGroups.instance.onWitnessed =
        (group, id) => XprsGroupKeys.instance.putWitnessed(group, id);
    XprsGroups.instance.isOurs = (c) =>
        XprsSelf.instance.isMine(c) ||
        DeviceIdentity.instance.isDevice(c) ||
        NostrCrypto.bareCallsign(c) ==
            NostrCrypto.bareCallsign(XprsArchive.instance.archiverName);
    XprsGroups.instance.isOurKey = (hex) {
      final mine = xprsProfilePubXonly();
      if (mine != null && HEX.encode(mine) == hex) return true;
      final dev = DeviceIdentity.instance.npub;
      if (dev.isEmpty) return false;
      try {
        return NostrCrypto.decodeNpub(dev) == hex;
      } catch (_) {
        return false;
      }
    };
    // A group act or identity that came over the internet names its carrier
    // by the sender's LXMF address: it came from one of the group's chosen
    // archivers when that is the archiver's address (XPRS.md 10.6.1).
    XprsGroups.instance.carrierIs = (carrier, call) {
      final c = carrier.trim().toLowerCase();
      if (c.length != 32) return false;
      return lxmfDestForCallsign(call).trim().toLowerCase() == c;
    };
    XprsGroups.instance.callForKey = (hex) {
      final mine = xprsProfilePubXonly();
      if (mine != null && HEX.encode(mine) == hex) {
        return XprsSelf.instance.active();
      }
      for (final e in _callPub.entries) {
        if (e.value == hex && !e.key.startsWith('X5')) return e.key;
      }
      return null;
    };
    // And the other direction: a `t:identity` heard on any bearer teaches this
    // map a key it would otherwise only learn from an announce or a wapp.
    // The kind-0 note is how NOSTR clients see this station's name and
    // picture; the profiles service decides when, this node how.
    XprsProfiles.instance.kind0Publisher = ({name, about, picture}) async {
      await publishMetadata(name: name, about: about, picture: picture);
    };
    XprsIngest.onIdentity = (callsign, hex) {
      recordCallsignPubkey(callsign, hex, onlyIfUnknown: true);
      // A group's name rides its identity (10.1): the screens that show the
      // group are told, or they keep the callsign until the roster moves.
      if (callsign.toUpperCase().startsWith('X5')) {
        CoreState.instance.changed(CoreState.groups);
      }
      LogService.instance.add('XPRS: $callsign signs with ${hex.substring(0, 8)}…');
    };
  }
  static final RnsService instance = RnsService._();

  RnsIdentity? _id;
  Uint8List? _destHash;
  RnsTransportClient? _transport;
  final List<RnsInterface> _ifaces = [];
  RnsTcpServerInterface? _server;

  /// The LAN hub a PROMOTED node accepts neighbours on, and the promotion
  /// flag — see [_applyHubRole].
  RnsTcpServerInterface? _lanHub;
  Future<void>? _lanHubBinding;
  bool _hubPromoted = false;
  static const int _lanHubPort = 4242;

  /// When this node last announced by request, so a burst can never trip a
  /// public hub's announce_rate_grace and earn an announce_rate_penalty (hours
  /// of being queued behind everyone else). The periodic re-announce is paced.
  int _lastRequestedAnnounceMs = 0;
  static const Duration _announceMinGap = Duration(seconds: 30);
  // Loopback "shared instance" so other XPRS apps (e.g. GNPA) route through
  // this node instead of each running their own Reticulum stack.
  RnsTcpServerInterface? _gateway;
  // Hub uplinks (tcpclient). We connect to ALL reachable bootstrap hubs at once
  // — a mesh, not first-wins — so two devices that each reach a different subset
  // still share at least one hub and can find each other (different community
  // hubs don't reliably bridge announces between themselves). _connectedHubs is
  // the set of "host:port" we currently hold an uplink to (top-up is idempotent).
  final List<RnsTcpInterface> _clients = [];
  final Set<String> _connectedHubs = {};

  /// Called when the hub uplink (tcpclient) drops — the socket errored/closed or
  /// went silent (e.g. the device's network changed). The owner (rns_autostart)
  /// wires this to kick an immediate reconnect across the bootstrap hub list.
  void Function()? onLinkDown;

  /// An internet uplink came up: the network is (back) here. The line lane
  /// uses it to stop waiting out a backoff (MeshService wires it).
  void Function()? onUplinkUp;

  /// Bytes (or a piece) of a content-addressed fetch landed for this sha256:
  /// [fileFetchProgress] moved. MeshService wires it to MediaFetch.
  void Function(Uint8List fileHash)? onFileFetchProgress;

  /// Every time an internet uplink comes up, for any number of listeners
  /// ([onUplinkUp] is the line lane's own slot).
  Stream<void> get uplinkUps => _uplinkUps.stream;

  /// A hub connection dropped by itself, `host:port` (see HubRedial).
  Stream<String> get uplinkDowns => _uplinkDowns.stream;
  final StreamController<String> _uplinkDowns =
      StreamController<String>.broadcast();
  final StreamController<void> _uplinkUps = StreamController<void>.broadcast();

  /// A callsign whose key this run heard for the first time: from now on
  /// there is a path to it. What was said to it while there was none (a
  /// holder's announcement to its archiver at start, before the hub had
  /// passed the archiver's announce) can be said again now.
  Stream<String> get peerLearned => _peerLearned.stream;
  final StreamController<String> _peerLearned =
      StreamController<String>.broadcast();

  /// A node's relay announce heard for the first time this run: one more
  /// peer a fetch can ask. Once per node ([_ObservedNode.relayHeard]).
  Stream<void> get relayPeerFound => _relayPeerFound.stream;
  final StreamController<void> _relayPeerFound =
      StreamController<void>.broadcast();

  /// A node heard: its first announce this run, its first after ten
  /// minutes of silence, or its first on another interface (a device that
  /// reconnected; a hub's replay of its old announce came first) — its
  /// identity hash. Whoever waits on a device that
  /// was out of reach listens: a keep whose holder was not reached asks
  /// again when the holder is back, not at its six-hourly cadence
  /// (XprsCollectionFollows).
  Stream<String> get nodeBack => _nodeBack.stream;

  /// Who does not answer over LXMF, by address (lxmf_away.dart). An address
  /// reached without the internet is not in it: one packet there costs little.
  final LxmfAway lxmfAway = LxmfAway();

  /// An LXMF address that had not answered, answered: its hex. What was kept
  /// for it goes now.
  Stream<String> get lxmfBack => _lxmfBack.stream;
  final StreamController<String> _lxmfBack = StreamController<String>.broadcast();

  /// Would a copy for [destHex] be sent now, or only wait there?
  bool lxmfAnswers(String destHex) {
    final d = destHex.trim().toLowerCase();
    return lxmfAway.mayTry(d) || _isBeside(_bytesFromHex(d));
  }

  /// In reach of our own radio or on our own network, nobody in between. A
  /// path over Bluetooth or the LAN alone does not say so: a neighbour passes
  /// on what it heard of from a hub, and an archive that is switched off was
  /// "nearby" for as long as anybody remembered it.
  bool _isBeside(Uint8List? dest) =>
      dest != null && _pathIsLocal(dest) && (_transport?.pathFor(dest)?.hops ?? 99) <= 1;

  void _lxmfHere(String destHex) {
    final d = destHex.toLowerCase();
    if (!lxmfAway.here(d)) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final e in _lxmfRetries) {
      if (e['dest'] == d) e['at'] = now;
    }
    _armLxmfPump();
    _lxmfBack.add(d);
  }

  /// [destHex] may be back: the oldest thing waiting for it finds out.
  void _lxmfHint(String destHex) {
    final d = destHex.toLowerCase();
    if (d.isEmpty || !lxmfAway.hint(d)) return;
    for (final e in _lxmfRetries) {
      if (e['dest'] != d) continue;
      e['at'] = DateTime.now().millisecondsSinceEpoch;
      _armLxmfPump();
      return;
    }
  }
  final StreamController<String> _nodeBack =
      StreamController<String>.broadcast();
  // Per-uplink last-inbound wall-clock, keyed by the uplink's via tag
  // ('tcp:host:port'). The global _lastInboundMs above masks a single wedged hub
  // when another hub is still trickling packets; this lets the watchdog spot and
  // reconnect JUST the silent uplink instead of tearing the whole mesh down.
  final Map<String, int> _lastInboundPerVia = {};
  Timer? _linkWatchdog;
  static const Duration _linkSilenceTimeout = Duration(seconds: 30);

  /// How long a station's hub may be quiet before it is redialled: long
  /// enough for a hub with few nodes behind it, short enough to catch a
  /// socket left half-open by a network change ([_watchdogTick]).
  static const Duration _stationLinkSilenceTimeout = Duration(minutes: 10);
  // Reachability self-heal: if the observed network collapses to zero reachable
  // devices while we still hold hub uplinks, some segment wedged silently (the
  // "tank2 showed zero devices until restart" case). We track the high-water mark
  // of reachable XPRS devices this session and the wall-clock we first saw the
  // collapse, then force a full mesh redial if it persists.
  int _reachHighWater = 0;
  int _reachZeroSinceMs = 0;
  static const Duration _reachCollapseGrace = Duration(minutes: 3);
  // LAN auto-peering interface for same-LAN discovery (co-located devices):
  // announces broadcast, data unicast to learned peers (no broadcast storm).
  RnsLanInterface? _lan;
  // WiFi Direct data plane (deliberately separate from hub bookkeeping so the
  // uplink reconnect logic never touches these). GO side runs a server bound to
  // the group interface; the client side dials it. speedRank 4 > lan(3), so
  // paths repoint onto the P2P pipe even when both devices share a WiFi LAN.
  RnsTcpServerInterface? _wfdServer;
  final List<RnsTcpInterface> _wfdClients = [];
  // Set by the WiFi-Direct coordinator: given a peer dest hash, try to bring up
  // a rank-4 P2P path to it (returns true if one is now available). Called
  // before a bulk fetch when the peer's best path is BLE. Null = no coordinator
  // (rns_service keeps zero wifi_direct imports).
  Future<bool> Function(String destHex)? onWantFastPath;
  // Fixed UDP port every XPRS node broadcasts/listens on for LAN auto-peering.
  static const int _lanDiscoveryPort = 42671;

  // Content-addressed file sharing over this node. The serve source is pluggable
  // (set [fileServeSource] before start to serve from MediaArchive); a fetcher
  // needs no source. Inbound link/file packets are routed here from _onInbound.
  FileTransferNode? _files;
  FileSource? fileServeSource;

  /// Serve another source over the `xprs/files` lane as well: a directory of
  /// files a person publishes (XPRS.md 7.7.3, the firmware folder). Added to
  /// the live composite, so it takes effect without restarting the node.
  /// One added before the node is up is kept and served once it is (and
  /// again after a restart of the node).
  void addFileSource(FileSource s) {
    if (_extraSources.contains(s)) return;
    _extraSources.add(s);
    _composite?.add(s);
  }

  /// Stops serving a source added with [addFileSource].
  void removeFileSource(FileSource s) {
    _extraSources.remove(s);
    _composite?.remove(s);
  }

  final List<FileSource> _extraSources = [];
  // LXMF messaging (interop with Sideband/NomadNet/MeshChat).
  LxmfRouter? _lxmf;
  NomadNode? _nomad; // NomadNet page fetcher
  /// Protocol wires that reached the inbound funnel and would not parse.
  /// Exposed because a wire nobody can read is a producer bug somewhere,
  /// and it must be findable without a build.
  int lxmfMalformedWires = 0;

  void _malformedWire() {
    lxmfMalformedWires++;
    if (lxmfMalformedWires == 1 || lxmfMalformedWires % 64 == 0) {
      LogService.instance.add('LXMF: $lxmfMalformedWires protocol wire(s) '
          'arrived that do not parse — not shown, not ingested');
    }
  }

  final List<Map<String, dynamic>> _lxmfInbox = [];

  /// Envelope hashes of LXMF messages already accepted. Retries now re-send
  /// the SAME packed bytes (same hash), so the hash IS the message identity —
  /// a content-based window here once silently swallowed a user genuinely
  /// sending the same text twice, which is worse than any duplicate.
  final Set<String> _lxmfSeenHashes = <String>{};

  // Distributed NOSTR-like relay/archiver: a local event store + search, a relay
  // endpoint over Reticulum, a directory of peer archivers, a capacity-driven
  // role, and LXMF store-and-forward. The DB path is set by the app before start
  // (persistent); if unset we fall back to an in-memory store.
  String? relayStorePath;

  /// Fired the instant one of OUR OWN kind-1 notes is signed + stored in the
  /// relay store (before any network round-trip). The Social wapp uses it to
  /// echo the author's just-published post straight into the Nomadnet archive —
  /// no poll, no fire-and-forget race — carrying the real event id so the later
  /// mesh poll dedups against it. Argument is the signed event JSON.
  void Function(Map<String, dynamic> eventJson)? onSelfNotePublished;

  /// Fired when a reticulum-native (`z=rns`) event is PUSHED to us by a peer
  /// archiver — the fan-out EVENT lands in our store via [RelayNode.onEvent].
  /// The Nomadnet feed uses it as a push trigger: a peer's new post/reaction
  /// refreshes the open feed instantly, no poll, no socket. kind-1 → a new row;
  /// kind-6/7 → a reaction on an existing post. Argument is the signed event
  /// JSON.
  void Function(Map<String, dynamic> eventJson)? onNomadnetInbound;

  /// Persisted per-target pull cursor: target relay identity `hexHash` → the
  /// newest `created_at` (sec) we have received FROM it. Lets the Nomadnet pull
  /// ask each archiver only for what is new since our last contact with THAT
  /// archiver, instead of one global `since` that re-requests or skips.
  final Map<String, int> _relayCursor = {};
  String? relayCursorsPath;
  Timer? _relayCursorSaveTimer;

  /// Where builds before the people record kept the peers they had heard
  /// (`call_peers.json`). Read once at start, moved into XprsPeople, and
  /// removed ([_importCallPeersFile]); nothing writes it. The host still
  /// names the path so an upgraded install's file is found.
  String? callPeersPath;

  /// Directory for resumable-download partials (set by the app before start). When
  /// set, fetches survive a drop/app-restart by resuming from the last completed
  /// segment; unset = today's in-memory, all-or-nothing behaviour.
  String? partialStoreDir;
  PartialStore? _partialStore;
  RelayEventStore? _relayStore;
  RelayEventStore? get relayStore => _relayStore;
  RelayNode? _relay;
  final RelayDirectory _relayDir = RelayDirectory();
  RelayRoleManager? _relayRole;
  StoreForward? _storeForward;
  // NOSTR relay pipeline — runs entirely on a background isolate (NostrEngine);
  // this proxy just sends commands + reads caches. Plus the LAN wss server.
  NostrClient? _nostrHub;
  NostrWsServer? _nostrWs;

  /// Host email→npub resolver (NIP-05 ladder), injected at boot by
  /// rns_autostart (EmailResolveService lives above this service — a direct
  /// import here would cycle). Consumed by the WS relay's mailto REQ trigger
  /// and by hal_relay_resolve when the target contains '@'.
  Future<Map<String, dynamic>?> Function(String email)? emailResolver;

  /// Retention tier of an author (0 self / 1 followed / 2 stranger) — the one
  /// classification both relay front doors (RNS RelayNode + WS server) use.
  int _tierIndexOf(String pub) => tierOf(
        pub,
        selfPubHex: selfPubHex,
        followsHex: _mirroredAuthors,
      ).index;

  /// Per-tier admission shared by both relay front doors: self always;
  /// kind-4 DMs always (transient store-and-forward mailbox items, deleted by
  /// the recipient via authorized DROP); strangers refused past their monthly
  /// note / storage caps. Text notes only here (isMedia false).
  String? _admitHostedEvent(NostrEvent ev, int tier) {
    if (tier == Tier.self.index) return null;
    if (ev.kind == NostrEventKind.encryptedDirectMessage) return null;
    final store = _relayStore;
    if (store == null) return null;
    final u = store.hostUsage();
    final bytes = jsonEncode(ev.toJson()).length;
    final d = admit(
      Tier.values[tier],
      bytes,
      isMedia: false,
      totalHostedBytes: u.totalBytes,
      strangerHostedBytes: u.strangerBytes,
      strangerNotesThisMonth: u.strangerNotesThisMonth,
      q: hostQuota(),
    );
    return d.ok ? null : d.reason;
  }

  // Store-and-forward hosting: the set of NOSTR pubkeys (hex) the local user
  // follows, used to classify hosted content into the "followed" retention tier.
  // Populated by the APRS wapp bridging its callsign follows (social.follow /
  // social.unfollow). Persisted at [followsPath]; in-memory if unset.
  String? followsPath;
  final FollowSet _follows = FollowSet();
  FollowSet get follows => _follows;
  final StreamController<void> _followChanges =
      StreamController<void>.broadcast();
  Stream<void> get followChanges => _followChanges.stream;

  /// Our own NOSTR pubkey (lowercase hex) from the active profile, or null.
  // Cache the decoded self pubkey: decodeNpub is bech32 work and this getter is
  // called on hot paths (per event for tiering, per relay link). Re-derive only
  // when the active profile's npub changes.
  String? _selfPubCacheNpub;
  String? _selfPubCacheHex;
  String? get selfPubHex {
    try {
      final npub = ProfileService.instance.activeProfile?.npub;
      if (npub == null || npub.isEmpty) return null;
      if (npub == _selfPubCacheNpub) return _selfPubCacheHex;
      final hex = NostrCrypto.decodeNpub(npub).toLowerCase();
      _selfPubCacheNpub = npub;
      _selfPubCacheHex = hex;
      return hex;
    } catch (_) {
      return null;
    }
  }

  // IPNS-like mutable folders (folder = secp256k1 identity; events on the relay).
  // The keystore (owned master keys) persists at [folderStorePath]; set by the
  // app before start (else in-memory). Browsed states are cached for the wapp.
  String? folderStorePath;
  FolderService? _folders;
  FolderRelay? _folderRelay;
  final Map<String, String> _folderCache = {}; // folderId -> FolderState JSON

  // Per-file serve statistics (times served, bucketed by day) — drives the
  // folder info/stats panel. Persisted at [serveStatsPath]; in-memory if unset.
  String? serveStatsPath;

  // Persistent node identity: the same dest/identity is kept across restarts so
  // peers' learned routes, DHT records and callsign mappings stay valid (a fresh
  // identity each launch made every reconnect look like a brand-new node). The
  // 64-byte private key is stored at [identityPath]; ephemeral if unset.
  String? identityPath;
  ServeStats? _serveStats;
  // Device-local torrent-folder popularity over time (per-month seeders and
  // unique leechers). Kept ON THIS DEVICE, never in the folder. Persisted at
  // [popularityPath]; in-memory if unset.
  String? popularityPath;
  FolderPopularity? _popularity;
  // Memoized local reductions: re-running reduceFolder (which Ed25519-verifies
  // every op) on each browse — and the tick browses every few seconds — would
  // burn the UI isolate. The op-log is append-only, so the op count is a safe
  // validity key: reuse the cached reduction until a new op appears.
  final Map<String, FolderState> _localReduceCache = {};
  final Map<String, int> _localReduceCount = {};
  // Reverse index sha256(hex) -> folderIds we share it in, for the popularity
  // metric (which folder(s) a just-served file belongs to). Rebuilt lazily with
  // a short TTL — serves are infrequent and this only feeds a best-effort count.
  final Map<String, Set<String>> _shaFolderIndex = {};
  int _shaFolderIndexAt = 0;

  // Disk-backed owner folders + consumer subscriptions. Serve source is a
  // composite so disk-folder bytes are served straight from disk (no archive
  // copy), alongside the MediaArchive.
  String? diskFoldersPath;
  String? subscriptionsPath;
  // Durable index of files served straight from disk (sha -> path/metadata).
  String? diskIndexPath;
  DiskIndex? _diskIndex;
  CompositeFileSource? _composite;
  DiskFolderManager? _diskMgr;
  FolderSubscriptions? _subs;
  Timer? _diskSyncTimer;
  Timer? _autoSyncTimer;
  Timer? _hostPruneTimer;

  /// Capacity class we advertise in our provider records (set from connectivity:
  /// home/wifi/cellular/ble). Affects how peers rank us. Default unknown.
  int selfCapacity = kCapUnknown;

  bool _up = false;
  bool _starting = false;
  // Wall-clock the node first came up this run; drives the advertised uptime
  // (relay announce + /api/rns/status) peers use to rank stable nodes.
  DateTime? _startedAt;
  // Count of verified inbound announces — proves a link really speaks Reticulum.
  int _rxAnnounces = 0;
  // WHO a callsign is, and which Reticulum identities its devices have, is
  // asked of XprsPeople ([identityForCallsign]). This holds only the key
  // material of the XPRS peers heard (identity hash -> identity), which a
  // hash alone cannot give: newest last, bounded, and refilled at start from
  // the stored node list, which keeps each node's public key.
  //
  // It replaces two maps keyed by callsign (identity, chat destination) that
  // grew with every peer and were saved to a JSON file of their own.
  final Map<String, RnsIdentity> _peerIds = {};
  static const int _peerIdsMax = 512;

  /// Identity hashes whose key was not found, and when that was learned.
  final Map<String, int> _peerIdMiss = {};

  void _keepPeerId(RnsIdentity id) {
    final h = id.hexHash;
    _peerIdMiss.remove(h);
    _peerIds.remove(h); // re-insert: newest last
    if (_peerIds.length >= _peerIdsMax) _peerIds.remove(_peerIds.keys.first);
    _peerIds[h] = id;
  }

  /// The identity whose hash is [hash] (hex), from the peers heard, the live
  /// node list, or the stored one. Null when its key was never seen.
  RnsIdentity? _identityByHash(String hash) {
    final h = hash.trim().toLowerCase();
    final held = _peerIds[h];
    if (held != null) return held;
    final live = _observed[h]?.publicKeyHex;
    String? stored;
    if (live == null || live.isEmpty) {
      // A key that is not in the store is not asked for again for ten
      // minutes: a store query per call, for an answer that was "no" the
      // last time, is the miss nobody cached (performance.md 3.2).
      final nowM = DateTime.now().millisecondsSinceEpoch;
      final missed = _peerIdMiss[h];
      if (missed != null && nowM - missed < 10 * 60 * 1000) return null;
      stored = _obStore?.pubkeyOf(h);
      if (stored == null || stored.isEmpty) {
        if (_peerIdMiss.length >= 256) {
          _peerIdMiss.remove(_peerIdMiss.keys.first);
        }
        _peerIdMiss[h] = nowM;
        return null;
      }
    }
    final pub = _hexToBytes(live != null && live.isNotEmpty ? live : stored!);
    if (pub == null || pub.isEmpty) return null;
    try {
      final id = RnsIdentity.fromPublicKey(pub);
      _keepPeerId(id);
      return id;
    } catch (_) {
      return null;
    }
  }

  /// Where the chat destination of [callsign] is (hex), or null when the
  /// station is not known. Every destination of a node follows from its
  /// identity, so this needs no table of its own.
  String? _chatDestFor(String callsign) {
    final id = identityForCallsign(callsign);
    return id == null ? null : _hex(RnsDestination.hash(id, _app, _aspects));
  }

  // callsign -> that peer's NOSTR pubkey (hex), bridged from the APRS wapp's
  // pubkey beacons (social.identity). Drives the npub shown on Activity posts
  // and the profile screen.
  final Map<String, String> _callPub = {};
  /// [onlyIfUnknown] refuses to overwrite a binding we already hold. Used by
  /// keys learned off an open bearer (`t:identity`, section 9.3), where anybody
  /// can transmit a callsign that is not theirs: since the archive DROPS
  /// packets that fail against the key it holds, letting the last speaker win
  /// would be enough to make a station's genuine traffic look forged.
  void recordCallsignPubkey(String callsign, String? key,
      {bool onlyIfUnknown = false}) {
    final c = callsign.trim();
    if (c.isEmpty || key == null || key.isEmpty) return;
    if (onlyIfUnknown && (_callPub[c]?.isNotEmpty ?? false)) return;
    final hex = FollowSet.toHex(key); // accepts hex / npub / base64url
    // A callsign held by another key keeps its holder (6.4.2): an announce
    // or a key typed into Search does not rebind it.
    final holder = XprsPeople.instance.leaseHolder(c);
    if (hex != null && holder != null && _hexOfHolder(holder) != hex) {
      keyConflicts++;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _keyConflictLogMs > 60000) {
        _keyConflictLogMs = now;
        LogService.instance.add('XPRS: another key offered for $c, which '
            'its holder keeps (6.4.2)');
      }
      return;
    }
    if (hex != null) {
      final fresh = _callPub[c] != hex;
      _callPub[c] = hex;

      // The people record learns it too, as what it is: the key's own
      // callsign by arithmetic, or else a pairing this station was told of.
      // (A verified identity packet has already claimed it as signed, in
      // XprsIngest; evidence only rises, so this never weakens that.)
      try {
        XprsPeople.instance.note(NostrCrypto.encodeNpub(hex),
            XprsPeople.callType(c), c,
            evidence: NostrCrypto.callsignMatchesKey(c, hex)
                ? XprsIdEvidence.derived
                : XprsIdEvidence.observed);
      } catch (_) {/* a key that does not encode is not a person */}
      // ...and under the BARE name too, when this one carries a device suffix
      // (XPRS.md 3.1: the bare callsign is the person). `t:identity f:CT1ABC-9`
      // was filed as `CT1ABC-9` and nothing else, so pubkeyForCallsign('CT1ABC')
      // missed a key we were holding. Pre-existing, and it bites a derived
      // callsign with a suffix exactly as hard.
      final bare = NostrCrypto.bareCallsign(c);
      if (bare.isNotEmpty && bare != c && !(_callPub[bare]?.isNotEmpty ?? false)) {
        _callPub[bare] = hex;
      }
      // A name we are entitled to believe has changed, so the memo of who is
      // called what has to go. Only on a real change: a station repeats the
      // same binding for as long as it runs, and XprsIngest._bound already
      // suppresses the repeat before it reaches here.
      _nameMemo.clear();
      // A closed group we already hold acts for: persist its key so the roster
      // survives a restart even if the identity arrives after the grants.
      if (XprsGroups.instance.known.contains(c)) {
        try {
          XprsGroupKeys.instance.rememberGroupKey(c, NostrCrypto.encodeNpub(hex));
        } catch (_) {}
      }
      // Whoever held something for this key (a sealed message that came
      // before it) opens it now, whichever way the key arrived.
      if (fresh) {
        final beacon = _lxWaiting.remove(_bareUpper(c));
        if (beacon != null) noteSignedLx(beacon);
        XprsIngest.onKeyLearned?.call(c);
      }
      // Learning a followed callsign's key may unblock fetching its profile.
      _maybeFetchFollowedProfile(c);
      // ...and it is what a message waiting in the outbox for this person
      // was waiting for: seal it and send it now (XprsKeyWait).
      XprsKeyWait.instance.keyLearned(c);
      // ...and it may be the moment we learn that a name we have been hearing
      // belongs to someone we follow. Promote it on the spot: one comparison
      // here, versus deriving a callsign from a key on every packet.
      if (_follows.asSet.contains(hex.toLowerCase())) {
        final base = NostrCrypto.bareCallsign(c);
        if (base.isNotEmpty && !XprsArchive.instance.followed.contains(base)) {
          XprsArchive.instance.followed = {
            ...XprsArchive.instance.followed,
            base,
          };
          XprsArchive.instance.retier(promoted: {base});
        }
      }
    }
  }

  /// The key (hex) this station holds for [callsign], or null.
  ///
  /// From the bindings learned this run, and, for a callsign the key itself
  /// derives (`X1` to `X5`), from the people record, which outlives a
  /// restart: the table here is memory, so a station that restarted could
  /// verify nobody until each identity packet had been heard again. A
  /// derived callsign's key is safe to remember by arithmetic (the record
  /// marks it derived only when the key gives that callsign). An issued
  /// callsign has no such tie (6.4.2) and is still answered from this run's
  /// bindings alone.
  String? pubkeyForCallsign(String callsign) {
    final c = callsign.trim();
    if (c.isEmpty) return null;
    // A leased callsign (every one with a key, XPRS.md 6.4.2): the key that
    // holds its lease, and no other. Not this run's table: whoever spoke
    // first this run is not thereby the holder.
    final holder = XprsPeople.instance.leaseHolder(c);
    if (holder != null) return _hexOfHolder(holder);
    // An issued callsign nobody holds has no key at all: arithmetic cannot
    // name one.
    if (XprsPeople.callType(c) == XprsIdType.licence) return null;
    final held = _callPub[c];
    if (held != null) return held;
    final npub = XprsPeople.instance
        .personWith(XprsIdType.callsign, c, min: XprsIdEvidence.derived);
    if (npub == null) return null;
    try {
      final hex = NostrCrypto.decodeNpub(npub);
      if (hex.length != 64) return null;
      _callPub[c] = hex; // one bech32 decode a callsign, not one a packet
      return hex;
    } catch (_) {
      return null;
    }
  }

  /// npub -> key hex, for the holders of callsigns: one bech32 decode a
  /// holder, not one a packet. Bounded.
  final Map<String, String> _leaseKeyHex = {};

  String? _hexOfHolder(String npub) {
    final memo = _leaseKeyHex[npub];
    if (memo != null) return memo;
    try {
      final hex = NostrCrypto.decodeNpub(npub);
      if (hex.length != 64) return null;
      if (_leaseKeyHex.length >= 1024) {
        _leaseKeyHex.remove(_leaseKeyHex.keys.first);
      }
      return _leaseKeyHex[npub] = hex;
    } catch (_) {
      return null;
    }
  }

  /// Keys offered for a callsign another key holds (an announce, a key
  /// typed into Search): refused, counted for the archive status.
  int keyConflicts = 0;
  int _keyConflictLogMs = 0;

  /// Hand the packet archive the base callsigns we follow — the middle tier of
  /// XPRS.md 12, and the only reason a phone with "public archiver" off keeps
  /// anything beyond its own words.
  ///
  /// Computed HERE because this is the class that owns callsign↔key, and only
  /// when the follow list or the map changes: the receive funnel then costs one
  /// set lookup instead of a bech32 encode per packet (performance.md 4.2).
  /// Rows already on the stranger shelf are promoted (and demoted on unfollow)
  /// so an unfollow actually releases the bytes the byte cap is allowed to take.
  /// The set itself is [xprsFollowedCallsigns], which is pure and tested.
  void _pushFollowedCallsigns() {
    final stations = <String>{
      for (final c in followedStations)
        if (NostrCrypto.bareCallsign(c).isNotEmpty) NostrCrypto.bareCallsign(c)
    };
    final want = xprsFollowedCallsigns(
      followedHex: _follows.asSet,
      callPub: _callPub,
      derive: _derivedCallsign,
      base: NostrCrypto.bareCallsign,
      stations: stations,
    );
    XprsArchive.instance.followedGroups =
        (PreferencesService.instanceSync?.xprsFollowedGroups ?? const [])
            .toSet();
    final hadStations = XprsArchive.instance.followedStations;
    if (stations.length != hadStations.length ||
        !stations.containsAll(hadStations)) {
      XprsArchive.instance.followedStations = stations;
    }
    final had = XprsArchive.instance.followed;
    if (want.length == had.length && want.containsAll(had)) return;
    XprsArchive.instance.followed = want;
    XprsHosting.instance.changed();
    XprsArchive.instance.retier(
      promoted: want.difference(had),
      demoted: had.difference(want),
    );
  }


  /// The bech32 npub for [callsign] if we've learned its key, else null.
  String? npubForCallsign(String callsign) {
    final h = pubkeyForCallsign(callsign);
    if (h == null) return null;
    try {
      return NostrCrypto.encodeNpub(h);
    } catch (_) {
      return null;
    }
  }

  /// A human callsign for a NOSTR pubkey [hex] — the OBSERVED callsign if we've
  /// seen one (APRS/beacon → [_callPub]), otherwise the one DERIVED from the key
  /// (`X1<short>`). Never returns raw hex: a feed should show a callsign, not a
  /// key. Empty only if [hex] is not a 64-char key.
  String callsignForHex(String hex) {
    final h = hex.toLowerCase();
    if (h.length != 64) return '';
    for (final e in _callPub.entries) {
      if (e.value.toLowerCase() == h) return e.key;
    }
    try {
      return 'X1${NostrCrypto.deriveCallsign(h)}';
    } catch (_) {
      return '';
    }
  }

  /// The people this device knows, as pickable contacts — those seen on APRS
  /// (callsign↔pubkey, from [_callPub]) and those followed ([_follows]), each
  /// {npub, callsign, nick}. [query] filters case-insensitively across all three
  /// (empty = everyone); the result is sorted by callsign. Generic and exposed to
  /// wapps via the hal_contacts_* HAL so any wapp can offer an "add from contacts"
  /// picker. A callsign is always derivable from the key (`X1<short>`), and the
  /// observed APRS callsign overrides it when known.
  List<Map<String, dynamic>> contacts(String query) {
    final q = query.trim().toLowerCase();
    final byPub = <String, Map<String, dynamic>>{};
    String nickFor(String hex) {
      final ev = _relayStore?.profileOf(hex);
      if (ev == null) return '';
      try {
        final m = jsonDecode(ev.content);
        if (m is Map) {
          final n = m['display_name'] ?? m['name'];
          if (n is String && n.trim().isNotEmpty) return n.trim();
        }
      } catch (_) {}
      return '';
    }

    void add(String hex, {String? callsign}) {
      hex = hex.toLowerCase();
      if (hex.length != 64) return;
      final e = byPub.putIfAbsent(
        hex,
        () => <String, dynamic>{
          'npub': NostrCrypto.encodeNpub(hex),
          'callsign': '',
          'nick': '',
        },
      );
      if (callsign != null && callsign.trim().isNotEmpty) {
        e['callsign'] = callsign.trim();
      }
      if ((e['callsign'] as String).isEmpty) {
        e['callsign'] = 'X1${NostrCrypto.deriveCallsign(hex)}';
      }
      if ((e['nick'] as String).isEmpty) e['nick'] = nickFor(hex);
    }

    _callPub.forEach((cs, hex) => add(hex, callsign: cs));
    for (final hex in _follows.asSet) {
      add(hex);
    }

    var list = byPub.values.toList();
    if (q.isNotEmpty) {
      list = list
          .where(
            (e) =>
                (e['npub'] as String).toLowerCase().contains(q) ||
                (e['callsign'] as String).toLowerCase().contains(q) ||
                (e['nick'] as String).toLowerCase().contains(q),
          )
          .toList();
    }
    list.sort(
      (a, b) => (a['callsign'] as String).compareTo(b['callsign'] as String),
    );
    return list;
  }

  /// People search for the Messages "find a user" box: the union of our local
  /// database ([contacts] — callsign↔pubkey + follows) and everyone currently
  /// visible on the Reticulum network (the observed-announce registry, matched by
  /// callsign). [query] is a case-insensitive callsign/nick/npub substring; an
  /// empty query returns nothing (the caller shows the conversation list). Each
  /// entry is {npub, callsign, nick, online, devices}: `online` is true when at
  /// least one of the person's devices announced within [_onlineWindowMs] and
  /// `devices` is how many distinct Reticulum identities announce under the
  /// callsign. Sorted online-first, then by callsign. Generic (people/RNS), so it
  /// belongs on the host, not in any one wapp.
  List<Map<String, dynamic>> searchPeople(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final now = DateTime.now().millisecondsSinceEpoch;

    // Aggregate the observed-announce registry (the live network) by callsign:
    // device count + whether any device is currently online, keyed by uppercased
    // callsign with the original case preserved for display.
    final devCount = <String, int>{};
    final anyOnline = <String, bool>{};
    final callCase = <String, String>{};
    for (final n in _observed.values) {
      final cs = (n.callsign ?? '').trim();
      if (cs.isEmpty) continue;
      final key = cs.toUpperCase();
      callCase[key] = cs;
      devCount[key] = (devCount[key] ?? 0) + 1;
      if (now - n.lastSeenMs < _onlineWindowMs) anyOnline[key] = true;
    }

    final byCall = <String, Map<String, dynamic>>{};
    void put(String callsign, String npub, String nick) {
      final key = callsign.trim().toUpperCase();
      if (key.isEmpty) return;
      final e = byCall.putIfAbsent(
        key,
        () => <String, dynamic>{
          'npub': npub,
          'callsign': callsign.trim(),
          'nick': nick,
          'online': anyOnline[key] ?? false,
          'devices': devCount[key] ?? 0,
        },
      );
      if ((e['npub'] as String).isEmpty && npub.isNotEmpty) e['npub'] = npub;
      if ((e['nick'] as String).isEmpty && nick.isNotEmpty) e['nick'] = nick;
    }

    // 1) Local database (already query-filtered, carries npub + nick).
    for (final e in contacts(query)) {
      put(
        e['callsign'] as String,
        (e['npub'] as String?) ?? '',
        (e['nick'] as String?) ?? '',
      );
    }
    // 2) Reticulum network: observed callsigns matching the query (npub only when
    //    we happen to also know it locally — announces carry the callsign, not the
    //    NOSTR key).
    for (final entry in callCase.entries) {
      if (!entry.value.toLowerCase().contains(q)) continue;
      final pub = pubkeyForCallsign(entry.value);
      put(entry.value, pub != null ? NostrCrypto.encodeNpub(pub) : '', '');
    }

    final list = byCall.values.toList();
    list.sort((a, b) {
      final ao = (a['online'] as bool) ? 0 : 1;
      final bo = (b['online'] as bool) ? 0 : 1;
      if (ao != bo) return ao - bo;
      return (a['callsign'] as String).compareTo(b['callsign'] as String);
    });
    return list;
  }

  /// The Reticulum devices a user is using, for the profile panel's device list.
  /// [callsign] is matched against the observed-announce registry — each distinct
  /// identity that announces under the callsign is one device (a user's phone,
  /// dongle, desktop … all beacon the same callsign). Returns, freshest-first,
  /// {dest, hops, ageSec, online, services, via}: `dest` is the short identity
  /// hash, `ageSec` is seconds since its last announce, `online` is true within
  /// the freshness window. Empty when we've never heard the callsign on the mesh.
  List<Map<String, dynamic>> devicesForCallsign(String callsign) {
    final want = callsign.trim().toUpperCase();
    if (want.isEmpty) return const [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final out = <Map<String, dynamic>>[];
    for (final n in _observed.values) {
      if ((n.callsign ?? '').trim().toUpperCase() != want) continue;
      out.add(<String, dynamic>{
        'dest': n.identityHex,
        'hops': n.hops,
        'ageSec': ((now - n.lastSeenMs) / 1000).round(),
        'online': now - n.lastSeenMs < _onlineWindowMs,
        'services': (n.services.toList()..sort()).join(', '),
        'via': n.via,
      });
    }
    out.sort((a, b) => (a['ageSec'] as int).compareTo(b['ageSec'] as int));
    return out;
  }

  // Local services (identity, store, folders, disk-folder adoption) are built
  // once and survive failed/slow bootstrap connects, so the user's own shared
  // folders are usable offline and a reconnect doesn't rebuild/rescan them.
  bool _localReady = false;
  String _mode = '';
  /// The last announces heard, for `/api/rns/inbox`. A RING: every announce a
  /// public hub relays lands here (about two a second on a busy hub), and as a
  /// plain list it held 60,091 of them after ten hours on the C61 and grew for
  /// the life of the process (docs/performance.md 8.18).
  final List<Map<String, dynamic>> _inbox = [];
  static const int _inboxMax = 64;

  /// LXMF wapp datagrams routed to a wapp inbox: a counter on /api/rns/status,
  /// not a log line each (performance.md 8.10).
  int _wappLxmfIn = 0;

  // Per-wapp datagram channel: wapps (e.g. circles) exchange opaque, app-tagged
  // datagrams over the dedicated "xprs/wapp" destination. Inbound datagrams
  // are demultiplexed by tag into these per-tag queues, drained by the calling
  // wapp's engine; the payload is whatever bytes the wapp sent (it encrypts
  // end-to-end itself — this channel is a dumb pipe).
  final Map<String, List<Map<String, dynamic>>> _wappInbox = {};

  /// The BLE radios in use, so a delivery can tell them which destination it
  /// is actually waiting on. Their path-request budget is deliberately tiny
  /// (the advert channel is for the room, not for resolving a 600-entry
  /// directory), and without this the one request somebody is waiting on
  /// queued behind the sweep and was dropped with it.
  final List<BleRnsRadio> _bleRadios = [];

  /// Ask every BLE radio to let a path request for [destHash] through.
  void _wantPathOverBle(Uint8List destHash) {
    for (final r in _bleRadios) {
      r.wantPathTo(destHash);
    }
  }

  /// Last announced app_data and a periodic re-announce so the node stays
  /// visible to the mesh (and so repeaters keep an "in range" view of it). The
  /// CONTENT is supplied by the caller (e.g. the device callsign) — kept generic.
  String _announceText = 'online';
  Timer? _announceTimer;
  // Adaptive re-announce cadence: frequent when the device is a good always-on
  // citizen (charging AND on Wi-Fi/Ethernet), infrequent otherwise to spare
  // low-bandwidth links and phone batteries. The first announce is immediate
  // (on connect); this only governs the periodic refresh.
  static const Duration _announceFast = Duration(
    seconds: 30,
  ); // charging + wifi/eth
  static const Duration _announceSlow = Duration(
    minutes: 5,
  ); // battery / cellular
  /// A program that knows better how often it has to be said that it is there
  /// (the keeper of the `xprs` command: a hub forgets nobody for an hour, and
  /// a public one mutes who says it all the time). Null: the pace below.
  Duration? announceEvery;

  Duration _announceInterval() {
    if (announceEvery case final d?) return d;
    final g = CapacityGovernor.instance;
    final goodNet = g.lastNet == NetKind.wifi || g.lastNet == NetKind.ethernet;
    // A phone on battery with no hub: the wide announce reaches only the
    // room, which the BLE and LAN beacons already tell every minute or
    // three. Six announces, each signed, every five minutes, for nobody
    // past the room — stretched (docs/performance.md 8.23).
    if (PowerState.instance.profile.value == PowerProfile.normal &&
        _clients.isEmpty) {
      return _announceLocalOnly;
    }
    return (g.lastCharging && goodNet) ? _announceFast : _announceSlow;
  }

  static const Duration _announceLocalOnly = Duration(minutes: 15);

  /// Schedule the next periodic re-announce, re-reading the power/network state
  /// each time so the cadence adapts (plug in / move to Wi-Fi → speeds up; unplug
  /// / cellular → slows down) without a fixed timer locking in one rate.
  void _scheduleAnnounce() {
    _announceTimer?.cancel();
    _announceTimer = Timer(_announceInterval(), () {
      if (_up) _announceNow();
      _scheduleAnnounce();
    });
  }

  /// When we last told the network we exist. Read by [pumpAnnounce] so the
  /// timer and the native heartbeat cannot double-announce.
  int _lastAnnounceMs = 0;

  /// When this install last announced itself (ms since epoch, 0 = not yet).
  /// Read-only, for a page that shows it.
  int get lastAnnounceMs => _lastAnnounceMs;

  void _announceNow() {
    _lastAnnounceMs = DateTime.now().millisecondsSinceEpoch;
    announce(_announceText);
    _announceServiceDests();
  }

  /// Last LAN-only presence beacon.
  int _lastLanBeaconMs = 0;
  Timer? _lanBeaconTimer;
  /// How often we say "I am on this LAN". Deliberately NOT the adaptive
  /// [_announceInterval]: that one is throttled to 5 minutes off-charger to
  /// spare the hubs and the battery, which is right for the wide network and
  /// wrong for the room you are standing in — a phone in a pocket dropped out
  /// of its neighbour's "nearby" list between beats. A broadcast datagram on
  /// the local subnet costs nothing anyone is paying for.
  int get _lanBeaconEveryMs =>
      PowerState.instance.profile.value == PowerProfile.normal
          ? _beaconIdleMs
          : 90 * 1000;

  /// The beacons' idle band on a phone on battery (docs/mesh.md 7): the LAN
  /// beacon in the normal profile, the BLE beacon in an empty room. Each is
  /// a signed announce and, on BLE, an advert slot refresh; neither was
  /// following the room or the charger (docs/performance.md 8.23).
  static const int _beaconIdleMs = 3 * 60 * 1000;

  /// Broadcast our announce on the LAN interface ONLY. Same packet the wide
  /// announce sends, but it never touches a hub uplink, so it can be frequent.
  Future<void> _lanBeacon() async {
    final lan = _lan;
    if (!_up || _id == null || lan == null) return;
    _lastLanBeaconMs = DateTime.now().millisecondsSinceEpoch;
    final pkt = await RnsAnnounceBuilder.build(
      _id!,
      _app,
      _aspects,
      appData: Uint8List.fromList(utf8.encode(_announceText)),
    );
    lan.send(pkt.pack());
  }

  /// Last BLE-only presence announce.
  int _lastBleBeaconMs = 0;

  /// How often we say "I am here" on Bluetooth.
  ///
  /// The wide announce backs off to five minutes on battery or without wifi —
  /// correct for hubs on the far side of the internet, useless for the device
  /// on the table next to you, which is the ONLY device a Bluetooth-only phone
  /// can talk to. A phone with wifi off announced every 5 minutes into a
  /// 35-second advert TTL: its neighbour never learned its address, so no
  /// message could be addressed to it in either direction. Airing an advert
  /// costs no one's bandwidth and no hub anything.
  int get _bleBeaconEveryMs =>
      PowerState.instance.alone.value ? _beaconIdleMs : 60 * 1000;

  /// Broadcast our announce on the BLE interface ONLY (never a hub uplink).
  Future<void> _bleBeacon() async {
    final ble = _ble;
    if (!_up || _id == null || ble == null) return;
    _lastBleBeaconMs = DateTime.now().millisecondsSinceEpoch;
    final pkt = await RnsAnnounceBuilder.build(
      _id!,
      _app,
      _aspects,
      appData: Uint8List.fromList(utf8.encode(_announceText)),
    );
    ble.send(pkt.pack());
    // The identity announce alone is presence, not reachability: a peer needs
    // the LXMF delivery destination to address a message to us.
    _announceServiceDestsOn(ble);
  }

  /// Re-announce if we are overdue. Called from the Android foreground
  /// service's native heartbeat.
  ///
  /// The periodic announce above is a Dart [Timer], and Dart timers are frozen
  /// while the app is backgrounded or the screen is off (that is precisely why
  /// BgService drives a native Handler at all). So a phone in someone's pocket
  /// went quiet: it held its wifi lock, it stayed reachable, and it simply
  /// stopped saying it was there — the desktop next to it saw it drop off the
  /// map after a few minutes. Announcing from the native tick keeps presence
  /// alive exactly as long as the service is alive.
  void pumpAnnounce() {
    if (!_up) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastLanBeaconMs >= _lanBeaconEveryMs) unawaited(_lanBeacon());
    if (now - _lastBleBeaconMs >= _bleBeaconEveryMs) unawaited(_bleBeacon());
    if (now - _lastAnnounceMs < _announceInterval().inMilliseconds) return;
    _announceNow();
  }

  // Re-publish our DHT provider records well under their 45-minute TTL so they
  // survive and follow churn (the k-closest set changes as nodes come and go).
  Timer? _republishTimer;
  static const Duration _republishEvery = Duration(minutes: 30);

  bool get isUp => _up;

  Completer<void>? _upWait;

  /// Up now, or as soon as it is within [within]: a program that was just
  /// started says things into nothing until then.
  Future<bool> awaitUp(Duration within) async {
    if (_up) return true;
    try {
      await (_upWait ??= Completer<void>()).future.timeout(within);
      return true;
    } on TimeoutException {
      return _up;
    }
  }

  bool get isStarting => _starting;
  String? get identityHex => _id?.hexHash;
  String? get destHex => _destHash == null ? null : _hex(_destHash!);
  String get mode => _mode;
  List<Map<String, dynamic>> get inbox => List.unmodifiable(_inbox);

  /// Live hub uplinks (mesh). 'host:port' of each connected bootstrap hub.
  Set<String> get connectedHubs => Set.unmodifiable(_connectedHubs);

  /// Ask the network for a path to [destHex] (32-hex destination hash). The pull
  /// half of RNS path-finding: reaches a destination whose announce never
  /// passively flooded to us. The response (a PATH_RESPONSE announce) is learned
  /// asynchronously; poll [hasPathTo] to see when the path lands.
  bool requestPath(String destHex) {
    final t = _transport;
    if (t == null) return false;
    final bytes = _hexToBytes(destHex);
    if (bytes == null || bytes.length != kRnsDestHashBytes) return false;
    t.requestPath(bytes);
    return true;
  }

  final Map<String, List<Completer<bool>>> _pathWaiters = {};

  /// A path to [destHex]: true at once when one is held; otherwise asked for,
  /// and true when its announce arrives, or what is held after [within].
  Future<bool> pathTo(String destHex, {Duration within = const Duration(seconds: 12)}) async {
    if (hasPathTo(destHex)) return true;
    if (!requestPathIfUnknown(destHex, waiting: true)) return hasPathTo(destHex);
    final c = Completer<bool>();
    final key = destHex.toLowerCase();
    (_pathWaiters[key] ??= []).add(c);
    try {
      return await c.future.timeout(within, onTimeout: () => hasPathTo(destHex));
    } finally {
      final l = _pathWaiters[key];
      l?.remove(c);
      if (l != null && l.isEmpty) _pathWaiters.remove(key);
    }
  }

  /// Ask for a path to [destHex] only when we hold none.
  ///
  /// Fed by the XPRS beacon's `lx:` field: a neighbour we can hear but cannot
  /// address. Already-known destinations cost nothing here, and the transport's
  /// per-destination backoff bounds the rest. [waiting]: somebody waits for it
  /// now, so it goes before those asked for in advance.
  bool requestPathIfUnknown(String destHex, {bool waiting = false}) {
    final t = _transport;
    final bytes = _hexToBytes(destHex);
    if (t == null || bytes == null || bytes.length != kRnsDestHashBytes) {
      return false;
    }
    if (t.hasPath(bytes)) return false;
    t.requestPath(bytes, force: waiting);
    return true;
  }

  /// Whether we currently hold a path to [destHex] (32-hex destination hash).
  bool hasPathTo(String destHex) {
    final t = _transport;
    final bytes = _hexToBytes(destHex);
    if (t == null || bytes == null) return false;
    return t.hasPath(bytes);
  }

  /// Can we reach [callsign] over Reticulum RIGHT NOW? Resolve it to its LXMF
  /// delivery dest and ask the transport whether a path to that dest is held.
  /// This is the internet half of the chat's presence dot: a peer reachable
  /// only over the hubs is not "heard on the air" (XprsMonitor), but it IS
  /// reachable, and the dot must be green. Bounded resolve + a local path-table
  /// lookup -- no crypto, no poll, safe on the main isolate.
  bool reachableByCallsign(String callsign) {
    final dest = lxmfDestForCallsign(callsign);
    return dest.isNotEmpty && hasPathTo(dest);
  }

  /// Completes true once [callsign] is [reachableByCallsign]: at once when a
  /// path is held, else after one path request, when the transport says the
  /// path came (the path event, never a look on a clock); false after
  /// [within], or when no address is known for it yet.
  Future<bool> awaitReachable(String callsign, Duration within) async {
    if (reachableByCallsign(callsign)) return true;
    final dest = lxmfDestForCallsign(callsign);
    final dh = dest.isEmpty ? null : _hexToBytes(dest);
    if (dh == null || !_up) return false;
    requestPathIfUnknown(dest, waiting: true);
    return _awaitPathFor(dh, within);
  }

  /// The way to the files of [callsign] asked for again, whatever way is held:
  /// it came up a moment ago (XprsKnock) and its old connection is gone, which
  /// nobody on the way says. True when an answer newer than this call is here.
  Future<bool> filesPathAnew(String callsign, Duration within) async {
    final t = _transport;
    if (t == null || !_up) return false;
    final c = _bareUpper(callsign);
    final ids = {
      if (identityForCallsign(c) case final i?) i.hexHash,
      ...XprsPeople.instance.reachCall(c, XprsIdType.reticulum),
    }.take(3);
    final since = DateTime.now().millisecondsSinceEpoch;
    final got = Completer<bool>();
    final all = <Future<void>>[];
    for (final h in ids) {
      final hex = destOfIdentityHash(h, _app, _aspectsFiles);
      final dest = hex == null ? null : _hexToBytes(hex);
      if (dest == null) continue;
      t.pathFailed(dest, reason: '$c came up again');
      all.add(t.awaitPath(dest, within, until: (e) => e.updatedMs >= since).then((ok) {
        if (ok && !got.isCompleted) got.complete(true);
      }));
    }
    unawaited(Future.wait(all).whenComplete(() {
      if (!got.isCompleted) got.complete(false);
    }));
    final ok = await got.future;
    LogService.instance.add('RNS: $c: ${ok ? 'a new way' : 'no new way'} after '
        '${DateTime.now().millisecondsSinceEpoch - since} ms');
    return ok;
  }

  /// Whether a file can be read from [callsign] over Reticulum now or after
  /// one path request: its identity is known (heard, or stated and signed,
  /// 6.3.3) though it may have no message address. A phone's device
  /// callsign is a holder of this kind: no LXMF, its files destination
  /// reached by the identity ([readRangeFromCallsign], [reachIdentity]).
  /// [reachableByCallsign] said no for it, so a tap on a file it holds never
  /// asked it (bench 2026-12-08).
  bool filesReachable(String callsign) {
    if (reachableByCallsign(callsign)) return true;
    final c = _bareUpper(callsign);
    if (c.isEmpty) return false;
    return identityForCallsign(c) != null ||
        XprsPeople.instance.reachCall(c, XprsIdType.reticulum).isNotEmpty;
  }

  /// The presence verdict a screen draws as a dot, decided here once: in reach
  /// when heard on the air lately (XprsMonitor) OR reachable over the
  /// internet (a peer behind the hubs is no air sighting, but a message to it
  /// leaves now). A room ('#...') has no single peer to reach. The screen used
  /// to combine the two itself (audit 2026-11-04; architecture.md "Who is on
  /// the mesh, decided once").
  bool inReach(String callsign) {
    if (callsign.isEmpty || callsign.startsWith('#')) return false;
    return XprsMonitor.instance.heardRecently(callsign) ||
        reachableByCallsign(callsign);
  }

  /// Diagnostic, for a screen that shows how a station is heard: the newest
  /// Reticulum announce of [callsign] as it arrived here. `hops` (1 = a
  /// neighbour), `via` the interface it came in on and its `kind` (ble, lan,
  /// lora, radio, internet), `relayer` the callsign of the node that handed
  /// it to us when that node is known by one ('' otherwise), `ageMs`. Null
  /// when it never announced. Nothing routes on this.
  Map<String, dynamic>? announcedVia(String callsign) {
    final want = _bareUpper(callsign);
    if (want.isEmpty) return null;
    _ObservedNode? best;
    for (final n in _observed.values) {
      if (n.bareCall != want) continue;
      if (best == null || n.lastSeenMs > best.lastSeenMs) best = n;
    }
    if (best == null) return null;
    final r = best.relayerHex;
    return {
      'hops': best.hops,
      'via': best.via,
      // Relayed onto our network from elsewhere is the internet's way.
      'kind': rnsIfaceKind(best.via) == 'lan' &&
              !rnsArrivedLocally(best.via, best.hops - 1)
          ? 'internet'
          : rnsIfaceKind(best.via),
      'relayer': r == null ? '' : (_observed[r]?.bareCall ?? ''),
      'ageMs': DateTime.now().millisecondsSinceEpoch - best.lastSeenMs,
    };
  }

  /// Diagnostic: our routing to [destHex] (next hop, interface, hops, age) plus
  /// our live interfaces and passive state — to debug WHY addressed packets to a
  /// destination do or don't get forwarded.
  Map<String, dynamic> routeInfo(String destHex) {
    final t = _transport;
    final bytes = _hexToBytes(destHex);
    return {
      'dest': destHex,
      'path': (t == null || bytes == null) ? null : t.pathInfo(bytes),
      'interfaces': t?.interfaceLabels ?? const [],
      'passive': t?.passive ?? false,
    };
  }

  static Uint8List? _hexToBytes(String hex) {
    final s = hex.trim();
    if (s.isEmpty || s.length.isOdd) return null;
    final out = Uint8List(s.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final b = int.tryParse(s.substring(i * 2, i * 2 + 2), radix: 16);
      if (b == null) return null;
      out[i] = b;
    }
    return out;
  }

  void _dropClient(RnsTcpInterface c) {
    _transport?.removeInterface(c);
    _ifaces.remove(c);
    _clients.remove(c);
    _connectedHubs.remove('${c.host}:${c.port}');
    _lastInboundPerVia.remove('tcp:${c.host}:${c.port}');
    // ignore: discarded_futures
    c.close();
  }

  /// One uplink's socket closed/errored. Drop it; if it was the LAST uplink the
  /// node has no internet path, so go down and reconnect the whole mesh from the
  /// current network. While other uplinks remain, the periodic autostart top-up
  /// re-adds the dropped hub. Keeps local services + LAN/gateway intact.
  void _onUplinkDown(RnsTcpInterface c, String why) {
    if (!_clients.contains(c)) return; // already removed
    LogService.instance.add('RNS: uplink ${c.host}:${c.port} down ($why)');
    _dropClient(c);
    _uplinkDowns.add('${c.host}:${c.port}');
    // A node that lives on its local bearers (ble5 mode: a phone on battery,
    // whose hub was a session's) keeps running without one; the session
    // re-dials on its next request. It used to return before the drop in
    // that mode, so a dead session hub stayed in `_clients`, `connectUplink`
    // answered true on the stale key and no session could ever bring a hub
    // up again (docs/performance.md 8.23). Only a node that EXISTS through
    // its uplinks goes down with the last one.
    if (_clients.isEmpty && _mode == 'tcpclient') _allLinksDown(why);
  }

  /// No uplink left (all sockets dead, or the watchdog saw total silence after a
  /// network change). Mark down, tear any stragglers, and trigger an immediate
  /// reconnect of the full hub mesh.
  void _allLinksDown(String why) {
    if (_mode != 'tcpclient') return;
    if (!_up && _clients.isEmpty) return;
    LogService.instance.add('RNS: all hub uplinks down ($why) — reconnecting');
    _up = false;
    _rxAnnounceAbort();
    _linkWatchdog?.cancel();
    _linkWatchdog = null;
    for (final c in List.of(_clients)) {
      _dropClient(c);
      _uplinkDowns.add('${c.host}:${c.port}');
    }
    final cb = onLinkDown;
    if (cb != null) cb();
  }

  /// The silence watchdog, armed once: at a tcpclient start, and by
  /// [connectUplink] for a hub a session adds to a node that started on its
  /// local bearers (that node had none, so a half-open session hub was never
  /// noticed). Idle while there is no uplink.
  void _armLinkWatchdog() {
    // Alive only while a hub uplink is held: a station's day, or a phone's
    // session. The last uplink going cancels it; the next one re-arms it.
    // arch-ignore: no-sub-minute-poll runs only while a hub is held, never on a phone on its local bearers
    _linkWatchdog ??= Timer.periodic(const Duration(seconds: 10), (_) {
      if (_clients.isEmpty) {
        _linkWatchdog?.cancel();
        _linkWatchdog = null;
        return;
      }
      if (!_up) return;
      _watchdogTick();
    });
  }

  /// Watchdog tick (every 10s while up with ≥1 uplink). Two layers of self-heal:
  ///
  ///  1. Per-uplink silence: a live hub floods signed announces continuously, so
  ///     a single uplink going quiet past the timeout means THAT socket wedged
  ///     (half-open after a network change). Reconnect just it. Only when EVERY
  ///     uplink is silent do we tear the whole mesh down. This fixes the case a
  ///     global silence check missed: one trickling hub kept the mesh "alive"
  ///     while the hub carrying our device announces was dead.
  ///
  ///  2. Reachability collapse: even with a live-looking uplink, if the observed
  ///     network drops from "we've seen XPRS devices" to zero-reachable and
  ///     stays there past the grace window, some segment wedged silently. Force a
  ///     full mesh redial (the "restart the app fixed it" recovery, automated).
  void _watchdogTick() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    // Layer 1: per-uplink silence.
    //
    // A station holds every hub it is configured with (performance.md 8.20),
    // so a quiet one is kept and redialled only after a long silence. A hub
    // is not a firehose: one with few nodes behind it is quiet for minutes,
    // and redialling it at 30 s made X3PTZM a NEW interface on the hub every
    // few minutes, and a hub holds the announces of a new interface that
    // relays a burst (RNS ingress control: under two hours old, over three
    // announces a second). Its own announces were never forwarded: a fresh
    // client on the same hub could not learn the archiver existed.
    final station = PowerState.instance.profile.value == PowerProfile.station;
    final silence =
        station ? _stationLinkSilenceTimeout : _linkSilenceTimeout;
    final silentClients = <RnsTcpInterface>[];
    for (final c in List.of(_clients)) {
      final via = 'tcp:${c.host}:${c.port}';
      final last = _lastInboundPerVia[via] ?? 0;
      // A freshly-added uplink hasn't necessarily heard anything yet; give it a
      // grace period before judging it silent.
      if (last == 0) {
        _lastInboundPerVia[via] = nowMs;
        continue;
      }
      if (nowMs - last > silence.inMilliseconds) {
        silentClients.add(c);
      }
    }
    if (silentClients.isNotEmpty) {
      // A session's hub on a node that lives on its local bearers: dropped,
      // not redialled. The session asks for one again when it needs it
      // (8.22). A station's hubs are not sessions: they are redialled below.
      if (_mode != 'tcpclient' && !station) {
        for (final c in silentClients) {
          LogService.instance.add(
              'RNS: session hub ${c.host}:${c.port} silent — dropped');
          _dropClient(c);
        }
        return;
      }
      // Every hub silent: a client of the hubs redials the whole mesh. A node
      // that also lives on its LAN keeps it, and only its hubs are redialled.
      if (_mode == 'tcpclient' && silentClients.length >= _clients.length) {
        _allLinksDown(
          'no inbound on any uplink for '
          '${silence.inSeconds}s+',
        );
        return; // mesh redial in flight; skip the reachability check
      }
      for (final c in silentClients) {
        final key = '${c.host}:${c.port}';
        LogService.instance.add(
          'RNS: uplink $key silent — reconnecting just it',
        );
        _lastInboundPerVia.remove('tcp:$key');
        // ignore: discarded_futures
        _reconnectUplink(c);
      }
    }

    // Layer 2: reachability collapse self-heal.
    final reachable = _reachableXPRSCount(nowMs);
    if (reachable > _reachHighWater) _reachHighWater = reachable;
    if (reachable > 0) {
      _reachZeroSinceMs = 0; // healthy — reset the collapse clock
      return;
    }
    // reachable == 0. Only treat it as a wedge if we HAD reachable devices this
    // session (an empty network is legitimately zero and must not trigger churn).
    if (_reachHighWater == 0) return;
    if (_reachZeroSinceMs == 0) {
      _reachZeroSinceMs = nowMs;
      return;
    }
    if (nowMs - _reachZeroSinceMs > _reachCollapseGrace.inMilliseconds) {
      LogService.instance.add(
        'RNS: reachable devices collapsed to 0 for '
        '${(nowMs - _reachZeroSinceMs) ~/ 1000}s while up — forcing mesh '
        'redial (was $_reachHighWater)',
      );
      _reachZeroSinceMs = 0;
      _reachHighWater = 0;
      _allLinksDown('reachability collapse');
    }
  }

  /// Count of XPRS devices reachable right now — the same freshness gate the
  /// wapp headline uses ([graphSnapshot]'s isFresh), so the self-heal fires on
  /// exactly the number the user sees hit zero.
  int _reachableXPRSCount(int nowMs) {
    var n = 0;
    for (final node in _observed.values) {
      if (nowMs - node.lastSeenMs > _onlineWindowMs) continue; // gone quiet
      if (_announcesXprsService(node)) n++;
    }
    return n;
  }

  /// Who is out there, counted ONCE so every surface agrees.
  ///
  /// The launcher's status bar and the Reticulum wapp's badge used to disagree
  /// wildly — "8 devices" against "209 devices" — because they were counting
  /// different populations under the same word. They are not the same thing and
  /// never were:
  ///
  ///   * [xprs] — devices running this app. The ones you can actually DO
  ///     something with: message them, share a folder, sync a circle.
  ///   * [others] — every other Reticulum peer heard through the hubs
  ///     (Sideband, NomadNet, plain LXMF nodes). Real, but not ours.
  ///
  /// Both use the graph's freshness rule, including the re-announce gate that
  /// keeps a hub's connect-flood from inventing hundreds of ghosts. Anything
  /// The XPRS devices this station knows about, named and classified.
  ///
  /// ONE answer to "is this an XPRS device, who is it, and can I reach it",
  /// for every surface: the Mesh screen's counts, the persisted stat, the
  /// watchdog's collapse detector. Three separate rules used to answer it and
  /// two of them disagreed by one word, which is how a screen came to say 715
  /// XPRS devices on a network of six (docs/store-and-forward.md is not the
  /// place for this; `xprs_presence.dart` states the rule and tests it).
  ///
  /// Two populations are merged on the BARE CALLSIGN, so one operator heard on
  /// BLE and reachable over Reticulum is one device rather than two rows:
  ///
  ///   - Reticulum announces (`_observed`), named by their own key or by a
  ///     name that key could have produced;
  ///   - XPRS wires (`XprsMonitor`), which are XPRS by construction — including
  ///     the ones that arrived over the internet, which the graph could not
  ///     see at all because it only ever walked the air-heard table.
  ///
  /// Hubs are not devices and never appear here (they are infrastructure; see
  /// [reachability]).
  List<XprsDevice> xprsPresence({int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final hubIds = _hubIdentities(now);
    final out = <String, XprsDevice>{};
    // Never ourselves. This station is not one of the devices it can reach,
    // and listing it put the operator in their own People list with a "send"
    // button pointed at their own phone.
    final self =
        NostrCrypto.bareCallsign(XprsArchive.instance.selfCallsign).toUpperCase();

    // Pass 1: what the internet announced.
    for (final n in _observed.values) {
      if (hubIds.contains(n.identityHex)) continue;
      if (!_isFreshNode(n, now)) continue;
      final d = classifyXprs(XprsCandidate(
        announcedCallsign: n.callsign ?? n.lxmfCall,
        pairedCallsign: _lxmfCallsign[n.identityHex] ?? '',
        derivedCallsign: _derivedCallsign(n.nostrPubHex),
        nostrPubHex: n.nostrPubHex ?? '',
        identityHex: n.identityHex,
        services: n.services,
        announceBearer: n.localVia.isNotEmpty
            ? rnsIfaceBearer(n.localVia)
            : rnsIfaceBearer(n.via, wireHops: n.hops - 1),
        announceFresh: true,
        firstSeenMs: n.firstSeenMs,
        lastSeenMs: n.lastSeenMs,
      ));
      if (d != null && d.callsign != self) out[d.callsign] = d;
    }

    // Pass 2: what we heard as XPRS wires, which outranks an announce — a
    // packet from the station beats anything said about it.
    final mon = XprsMonitor.instance;
    final window = XprsMonitor.staleAfter.inMilliseconds;
    for (final st in mon.stations.values) {
      final call = NostrCrypto.bareCallsign(st.callsign).toUpperCase();
      final d = classifyXprs(XprsCandidate(
        announcedCallsign: call,
        heardOnAir: true,
        // First-hand only: a copy somebody re-aired (a history replay, a
        // web visitor's post) says what its author said, not that its
        // author is on our LAN or radio. Those stations stay listed, with
        // no air bearer, so the station list files them as Global.
        airBearers: st.bearersFirstHand(now, window),
        reachableOnAir: st.bearersFirstHand(now, window).isNotEmpty,
        rnsPathHeld: reachableByCallsign(call),
        services: st.services.toSet(),
        identityHex: out[call]?.identityHex ?? '',
        firstSeenMs: st.firstMs,
        lastSeenMs: st.lastMs,
      ));
      if (d != null && d.callsign != self) out[d.callsign] = d;
    }

    // Pass 3: XPRS wires that arrived over Reticulum and nowhere else. These
    // are devices in every sense and the screen has never shown one: the
    // monitor keeps them apart from the air-heard table, and the graph only
    // ever read that table.
    for (final e in mon.remote.entries) {
      final call = NostrCrypto.bareCallsign(e.key).toUpperCase();
      if (out.containsKey(call)) continue;
      if (now - e.value > window) continue;
      final d = classifyXprs(XprsCandidate(
        announcedCallsign: call,
        heardOverRns: true,
        rnsPathHeld: reachableByCallsign(call),
        lastSeenMs: e.value,
        firstSeenMs: e.value,
      ));
      if (d != null && d.callsign != self) out[d.callsign] = d;
    }
    return out.values.toList();
  }

  /// Fresh nodes announcing one of our service aspects that we cannot name.
  ///
  /// They are almost certainly real XPRS devices whose announce carried
  /// neither a callsign nor a key. Hidden from every list and every count —
  /// naming is what makes a device addressable — but counted here, so the
  /// strictness is visible instead of silent.
  int _unnamedXprsCount(int nowMs, List<XprsDevice> present) {
    final hubIds = _hubIdentities(nowMs);
    final named = <String>{
      for (final d in present)
        if (d.identityHex.isNotEmpty) d.identityHex,
    };
    var n = 0;
    for (final o in _observed.values) {
      if (!_isFreshNode(o, nowMs)) continue;
      if (hubIds.contains(o.identityHex)) continue;
      if (named.contains(o.identityHex)) continue;
      if (_announcesXprsService(o)) n++;
    }
    return n;
  }

  /// The identities that relay for somebody we can hear. Infrastructure, not
  /// peers — shared by [reachability], [xprsPresence] and [graphSnapshot] so
  /// "what is a hub" is also answered once.
  Set<String> _hubIdentities(int nowMs) {
    final hubIds = <String>{};
    for (final n in _observed.values) {
      if (!_isFreshNode(n, nowMs)) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) hubIds.add(r);
      hubIds.addAll(n.relayers);
    }
    return hubIds;
  }

  /// that shows a device count must come through here.
  ({int xprs, int reachable, int others, int hubs}) reachability() {
    sweepObserved();
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    // A hub is an identity that relays for somebody we can hear — it is
    // infrastructure, not a peer, and counting it as a "device" is a lie.
    final hubIds = <String>{};
    for (final n in _observed.values) {
      if (!_isFreshNode(n, nowMs)) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) hubIds.add(r);
      hubIds.addAll(n.relayers);
    }

    // XPRS through the one rule (`xprsPresence`), everything else counted the
    // way it always was. Before this, "xprs" here meant "announced a service
    // that is not LXMF", which counted every nameless destination on our own
    // service hashes as one of our devices.
    var others = 0;
    for (final n in _observed.values) {
      if (!_isFreshNode(n, nowMs)) continue;
      if (hubIds.contains(n.identityHex)) continue;
      if (!_announcesXprsService(n)) others++;
    }
    final present = xprsPresence(nowMs: nowMs);
    return (
      xprs: present.length,
      reachable: present.where((d) => d.reachable).length,
      others: others,
      hubs: _connectedHubs.length
    );
  }

  /// Is this node reachable RIGHT NOW — one rule, used everywhere.
  ///
  /// The gate that matters: a node must have RE-announced (twice, spread over
  /// time) before we call it reachable. When we link to a hub it dumps its whole
  /// cached announce table at us, so we hear a single stale announce for every
  /// device that was online *at any point recently* — and stamping lastSeen=now
  /// on receipt makes all of them look live.
  ///
  /// XPRS devices used to be exempt from that gate, on the theory that our
  /// own devices are never flood ghosts. They absolutely are: a hub replays a
  /// cached announce from a XPRS device that has been off for days exactly
  /// like any other. That exemption is why the launcher claimed 23 xprs
  /// devices on a network where four were running.
  ///
  /// Only the LAN keeps the fast path: a peer on our own subnet is heard
  /// directly, not replayed by anyone, so a single announce IS proof of life.
  bool _isFreshNode(_ObservedNode n, int nowMs) {
    if (nowMs - n.lastSeenMs > _onlineWindowMs) return false;
    // Heard locally within the window: one announce IS proof of life, and this
    // survives a lost race with the hub copy (which used to demote a LAN peer
    // off the graph mid-conversation).
    if (n.lastLocalMs > 0 && nowMs - n.lastLocalMs <= _onlineWindowMs) {
      return true;
    }
    return n.heardCount >= 2 &&
        n.lastSeenMs - n.firstHeardMs >= _reannounceMinSpanMs;
  }

  /// Everyone this device could start a conversation with, in ONE list:
  /// NomadNet/Sideband peers heard on the mesh (LXMF) and XPRS people
  /// (callsign / npub), newest-heard first, each row saying where it came from.
  ///
  /// Deliberately NOT gated by [_isFreshNode]. That gate answers "is this
  /// device online right now" — it needs a second announce 25s after the
  /// first, because a hub replays its cached announce table on connect and
  /// every replayed device would otherwise look live. For a MESSAGING
  /// directory the same rule is wrong twice over: LXMF stores and forwards, so
  /// a peer heard once is still perfectly messageable, and the replayed table
  /// is exactly the population a NomadNet client lists. Applying the liveness
  /// gate here is what showed zero people while the mesh had hundreds.
  ///
  /// `live` still reports the strict answer, so the UI can say "online now"
  /// versus "heard 12m ago" without hiding anybody.
  /// Is this LXMF peer live right now — the same freshness [messagingDirectory]
  /// reports as `live`, for ONE destination.
  ///
  /// The directory builds a row per observed node and is the wrong thing to
  /// call to answer a question about one peer (docs/performance.md 8.7: if the
  /// answer is one value, do not build the list). This walks the observed table
  /// and stops at the match; it is a scan of a small in-memory map, cheap
  /// enough for a widget build.
  ///
  /// "Live" means heard recently, which is what decides whether a message goes
  /// out now or waits — not whether a path happens to be cached.
  bool lxmfPeerLive(String destHex) {
    final want = destHex.trim().toLowerCase();
    if (want.isEmpty) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final n in _observed.values) {
      if (!n.services.contains('lxmf')) continue;
      if (_lxmfDestHexForPub(n.publicKeyHex).toLowerCase() != want) continue;
      return _isFreshNode(n, now);
    }
    return false;
  }

  List<Map<String, dynamic>> messagingDirectory(String query) {
    sweepObserved();
    final q = query.trim().toLowerCase();
    final now = DateTime.now().millisecondsSinceEpoch;
    final out = <Map<String, dynamic>>[];

    // ── LXMF peers (NomadNet, Sideband, other XPRS devices) ──
    var lxmfTagged = 0, destOk = 0;
    for (final n in _observed.values) {
      if (!n.services.contains('lxmf')) continue;
      lxmfTagged++;
      final dest = _lxmfDestHexForPub(n.publicKeyHex);
      if (dest.isEmpty) continue;
      destOk++;
      final name = n.lxmfName ?? '';
      // An announce carries no callsign; a beacon does. Prefer what the peer
      // announced, fall back to what it beaconed, so a station met only over
      // Bluetooth still shows as a callsign rather than hex.
      var call = n.callsign ?? '';
      if (call.isEmpty) call = _lxmfCallsign[dest] ?? '';
      if (q.isNotEmpty) {
        final hay = '$name $call ${n.identityHex} $dest'.toLowerCase();
        if (!hay.contains(q)) continue;
      }
      out.add({
        'kind': 'lxmf',
        'dest': dest,
        'name': name,
        'callsign': call,
        'identity': n.identityHex,
        'xprs': _announcesXprsService(n),
        'hops': n.hops,
        'via': n.via,
        'lastSeen': n.lastSeenMs,
        'live': _isFreshNode(n, now),
      });
    }

    // ── Stations known only from an XPRS beacon ──
    // A row above needs an lxmf ANNOUNCE. A neighbour met over Bluetooth may
    // have beaconed for minutes without one reaching us, and then it has no row
    // at all — which is why filling in a missing callsign was not enough on its
    // own, and the peer stayed listed as raw hex. The beacon already gave both
    // halves of what a row needs: who it is, and where to write to it.
    final seen = {for (final e in out) e['dest'] as String? ?? ''};
    for (final entry in _lxmfCallsign.entries) {
      if (seen.contains(entry.key)) continue;
      final at = _lxmfCallsignAt[entry.key] ?? 0;
      if (q.isNotEmpty) {
        final hay = '${entry.value} ${entry.key}'.toLowerCase();
        if (!hay.contains(q)) continue;
      }
      out.add({
        'kind': 'lxmf',
        'dest': entry.key,
        'name': '',
        'callsign': entry.value,
        'identity': '',
        'xprs': true, // it speaks XPRS, so it is one of ours
        'hops': 1, // heard directly on the radio
        'via': 'ble5',
        'lastSeen': at,
        'live': now - at < 90000,
      });
    }

    // ── XPRS people (their 1:1 is NOSTR kind-4, handled by Messages) ──
    for (final p in searchPeople(q)) {
      out.add({
        'kind': 'xprs',
        'callsign': p['callsign'] ?? '',
        'npub': p['npub'] ?? '',
        'nick': p['nick'] ?? '',
        'devices': p['devices'] ?? 0,
        'live': p['online'] == true,
        'lastSeen': 0,
      });
    }

    out.sort((a, b) {
      final al = a['live'] == true, bl = b['live'] == true;
      if (al != bl) return al ? -1 : 1;
      return ((b['lastSeen'] as int?) ?? 0)
          .compareTo((a['lastSeen'] as int?) ?? 0);
    });
    // Why the picker is empty is otherwise unanswerable from outside: log the
    // funnel (observed -> lxmf.delivery announce -> derivable dest) once per
    // change, so a silent stage shows up instead of "nobody heard yet".
    // Keyed on the funnel alone, NOT on the query: the wapp polls this once a
    // second to resolve peer names, and including q would log on every poll.
    final tally = '${_observed.length}/$lxmfTagged/$destOk';
    if (tally != _lastDirectoryTally) {
      _lastDirectoryTally = tally;
      LogService.instance.add(
        'RNS: directory observed=${_observed.length} lxmfAnnounce=$lxmfTagged '
        'destOk=$destOk',
      );
    }
    return out;
  }

  /// XPRS devices reachable right now — the number the launcher shows.
  int get reachableDevices => reachability().xprs;

  /// Posts from [authors] we have stored since [sinceMs]. What the launcher
  /// means by "new posts": written by someone you follow, after the last time
  /// you looked.
  int nostrNewPostCount(List<String> authors, int sinceMs) {
    final store = _relayStore;
    if (store == null || authors.isEmpty) return 0;
    try {
      return store.count(
        NostrFilter(kinds: const [1], authors: authors, since: sinceMs ~/ 1000),
      );
    } catch (_) {
      return 0;
    }
  }

  /// Kind-1 posts we are holding — all of them, or only those written by
  /// [authors]. An indexed COUNT, cheap enough for the launcher's status bar.
  int nostrPostCount({List<String>? authors}) {
    final store = _relayStore;
    if (store == null) return 0;
    try {
      return store.count(NostrFilter(kinds: const [1], authors: authors));
    } catch (_) {
      return 0;
    }
  }

  /// Drop one wedged uplink and immediately redial the same host:port. Best-
  /// effort: on connect failure the periodic autostart top-up retries it later.
  Future<void> _reconnectUplink(RnsTcpInterface c) async {
    if (_mode != 'tcpclient' || _transport == null) return;
    final host = c.host, port = c.port;
    _dropClient(c);
    if (_clients.isEmpty) {
      // That was the last uplink — fall back to the full-mesh recovery path.
      _allLinksDown('last uplink wedged');
      return;
    }
    try {
      await _attachTcpUplink(host, port);
      _lastInboundPerVia['tcp:$host:$port'] =
          DateTime.now().millisecondsSinceEpoch;
      LogService.instance.add('RNS: reconnected uplink $host:$port');
      // Re-announce on the fresh socket so peers behind it re-learn us promptly.
      await announce(_announceText);
      await _announceServiceDests();
    } catch (e) {
      LogService.instance.add('RNS: uplink $host:$port reconnect failed: $e');
    }
  }

  /// Build, connect and register a single TCP uplink — the ONE place a Reticulum
  /// TCP connection is created. Both initial start (tcpclient mode) and later
  /// mesh additions ([connectUplink]) route through here so the connect + wiring
  /// (clients / connectedHubs / transport / ifaces) never drift apart. Throws on
  /// connect failure; the caller decides how to react.
  Future<RnsTcpInterface> _attachTcpUplink(
    String host,
    int port, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final key = '$host:$port';
    final tag = 'tcp:$key';
    late final RnsTcpInterface c;
    c = RnsTcpInterface(
      host: host,
      port: port,
      label: tag,
      // A shared hub somebody else runs: an announce heard here is never
      // re-aired onto another such hub (RnsInterface.uplink).
      uplink: true,
      onPacket: (raw) => _onInbound(raw, tag),
      log: (m) => LogService.instance.add('RNS/tcp: $m'),
      onDisconnect: () => _onUplinkDown(c, 'socket closed'),
    );
    await c.connect(timeout: timeout);
    _clients.add(c);
    _connectedHubs.add(key);
    _transport!.addInterface(c);
    _ifaces.add(c);
    onUplinkUp?.call();
    _uplinkUps.add(null);
    unawaited(fetchLxmfFromNodes());
    return c;
  }

  /// Add an extra hub uplink to the already-up node (the mesh). Idempotent per
  /// host:port. Best-effort: a hub that won't connect is just skipped. Returns
  /// true if an uplink to [host]:[port] is now held.
  Future<bool> connectUplink(String host, int port) async {
    if (!_up || _transport == null) return false;
    final key = '$host:$port';
    if (_connectedHubs.contains(key)) return true;
    try {
      await _attachTcpUplink(host, port);
      _armLinkWatchdog();
      LogService.instance.add('RNS: added hub uplink $key (mesh)');
      // Announce on the new interface so this hub (and peers reachable via it)
      // learn our destinations promptly instead of waiting for the next cycle.
      await announce(_announceText);
      await _announceServiceDests();
      return true;
    } catch (e) {
      LogService.instance.add('RNS: uplink $key failed: $e');
      return false;
    }
  }

  // True once this node holds a BLE edge interface and relays it onto the hubs.
  bool _bleBridge = false;

  /// The BLE interface, kept so presence can be aired on IT alone — see
  /// [_bleBeacon].
  RnsBleInterface? _ble;

  /// Whether this program may carry traffic for others when it runs on a
  /// machine that could (it then opens the hub port). Not for one that ends
  /// in a minute, beside the program whose port that is.
  bool mayBeHub = true;

  /// Bring up this node's BLE radio as an EDGE interface and turn on scoped
  /// edge-bridge relaying, so BLE-only peers (no internet) become reachable from
  /// across the world through us (A —BLE→ us —TCP→ hubs → C). Only the
  /// announces/packets for those BLE peers cross to/from the hubs — the internet
  /// announce flood is never re-aired onto BLE (see [RnsTransport.edgeBridge]),
  /// so BLE air and the APRS traffic sharing it are protected. Automatic,
  /// idempotent, non-fatal: a device without BLE5 (e.g. desktop) just stays a
  /// leaf.
  /// Promote or demote this node as a TRANSPORT hub for its neighbours, on the
  /// same capacity gate that makes it an archiver (mains + Wi-Fi/Ethernet).
  ///
  /// Promoted: the transport rebroadcasts announces across ALL its interfaces
  /// (not only edge→core as the BLE bridge does) and a LAN TCP hub is bound on
  /// [_lanHubPort], so nearby stations route through this always-on node
  /// instead of each dialling a third-party hub. Those hubs enforce
  /// announce_rate_target / announce_rate_grace / announce_rate_penalty per
  /// destination and an announce_cap (Reticulum interface config): a burst of
  /// small announcers trips the grace and is queued for hours, after which
  /// their paths never form — measured on two phones that could not see each
  /// other. Traffic between LAN peers then never touches a public hub. The
  /// passive governor still sheds under load. Demoted (unplugged / cellular):
  /// back to the scoped edge bridge, LAN hub closed.
  ///
  /// A promoted node is a transport node for the whole network it can reach,
  /// not merely for its own LAN. Reticulum routes on announce-derived hop
  /// memory keyed on the destination hash, so the stations attached here become
  /// reachable from anywhere their announces propagate, and packets for them
  /// come back down the links this node already established. Whether it dialled
  /// out or was dialled decides nothing about routing; it only decides who can
  /// open the next connection.

  Future<void> _applyHubRole(bool unlimited) async {
    final t = _transport;
    if (t == null || _id == null) return;
    if (!mayBeHub) unlimited = false;
    if (unlimited && !_hubPromoted) {
      t
        ..transportId = _id!.hash
        // Forward for the whole network, but never re-air the hubs' announce
        // flood onto BLE — that radio is shared and cannot afford it.
        ..edgeQuiet = true
        ..edgeBridge = false;
      // A node started in tcpserver mode on the hub port already accepts
      // neighbours there (the server edition): that IS the LAN hub.
      if (_server?.port == _lanHubPort) {
        _lanHub = _server;
      } else {
        try {
        final hub = RnsTcpServerInterface(
          port: _lanHubPort,
          transport: t,
          onPacket: _onInbound,
          log: (m) => LogService.instance.add('RNS/lanhub: $m'),
          labelPrefix: 'lanhub',
          onPlainText: XprsTcp.attach,
        );
        // Claimed before the await: a tcpserver start on the same port that
        // runs meanwhile waits for this bind and shares it (see start()).
        _lanHub = hub;
        final binding = hub.bind();
        _lanHubBinding = binding;
        await binding;
      } catch (e) {
        _lanHub = null;
        LogService.instance.add(
            'RNS: LAN hub not bound on $_lanHubPort ($e); forwarding only');
      } finally {
        _lanHubBinding = null;
      }
      }
      _hubPromoted = true;
      LogService.instance.add('RNS: hub role ON — transport for neighbours'
          '${_lanHub != null ? ", LAN hub on :$_lanHubPort" : ""}');
    } else if (!unlimited && _hubPromoted) {
      if (!identical(_lanHub, _server)) await _lanHub?.close();
      _lanHub = null;
      // Back to the scoped bridge: still relay BLE peers up if that is on,
      // never re-air the hub flood across uplinks.
      t
        ..edgeQuiet = false
        ..edgeBridge = true;
      _hubPromoted = false;
      LogService.instance.add('RNS: hub role OFF (capacity dropped)');
    }
  }

  Future<void> _enableBleBridge() async {
    if (_bleBridge || _transport == null || _id == null) return;
    // Not granted (Android runtime permission): an interface built now would
    // be deaf and mute while every log said it was up. [radioGranted] comes
    // back here the moment the person allows it.
    if (!CoreHost.radioAllowed()) return;
    try {
      // The chunking radio, not the bare Ble5Radio: an announce that does not
      // fit one extended advert used to have nowhere to go and was dropped.
      final radio = CoreHost.newBle5RnsRadio();
      if (radio == null || !await radio.supported()) return; // no BLE5 here — remain a leaf
      await radio.startScan();
      _bleRadios.add(radio);
      final iface = RnsBleInterface(
        radio: radio,
        edge: true,
        // The label MUST match the `via` inbound packets are tagged with:
        // everything downstream looks the interface up by that string, and a
        // default 'ble' against a 'ble5' tag meant _ifaceByLabel never found
        // it — so the edge-bridge never rebroadcast a BLE announce onto the
        // hubs and no link route over BLE was ever learned.
        label: 'ble5',
        onPacket: (raw) => _onInbound(raw, 'ble5'),
        log: (m) => LogService.instance.add('RNS/ble5: $m'),
      );
      _transport!
        ..addInterface(iface)
        // Scoped relay work is tiny; never auto-shed it (would stop bridging).
        ..setPassive(false, auto: false);
      _ifaces.add(iface);
      _ble = iface;
      _bleBridge = true;
      // The bridge itself (transport id + edge bridge) is a station's: a
      // phone on battery holds no hub to bridge onto, and the role only
      // costs it the LAN re-air of every BLE announce and the path answers
      // for others. The profile switch turns it on with the charger.
      _restoreTransportRole();
      unawaited(_bleBeacon()); // say we are here NOW, not in five minutes
      LogService.instance.add(_transport!.edgeBridge
          ? 'RNS: BLE edge-bridge ON (relaying BLE peers onto the hubs)'
          : 'RNS: BLE interface up, no bridge (normal profile)');
    } catch (e) {
      LogService.instance.add('RNS: BLE edge-bridge unavailable: $e');
    }
  }

  /// Whether this node is acting as a BLE↔internet edge-bridge.
  bool get isBleBridge => _bleBridge && (_transport?.edgeBridge ?? false);

  /// The host was just allowed to use Bluetooth (CoreHost.radioAllowed turned
  /// true mid-session). A node already up on a hub adds its BLE side now; one
  /// that is down is brought up over BLE by the autostart's next tick.
  Future<void> radioGranted() async {
    if (!isUp) return;
    await _enableBleBridge();
  }

  // ── WiFi Direct data plane ──
  // The P2P group is formed/joined by the WiFi Direct coordinator (BLE
  // negotiation); these methods only attach/detach the RNS interfaces over it.

  /// GO side: serve RNS on the group interface. Announce right after so
  /// clients repoint their paths onto the rank-4 pipe.
  Future<bool> enableWfdServer(
    int port, {
    String bindHost = '192.168.49.1',
  }) async {
    if (!_up || _transport == null) return false;
    if (_wfdServer != null) return true; // one group, one server
    final s = RnsTcpServerInterface(
      port: port,
      bindHost: bindHost,
      transport: _transport!,
      onPacket: _onInbound,
      shared: false,
      connSpeedRank: 4,
      labelPrefix: 'wfd',
      // A client just joined the group — re-announce our destinations over the
      // fresh link so it learns a rank-4 path to each (RNS routes per-dest; an
      // announce sent before it joined never reached it).
      onConnect: () {
        // ignore: discarded_futures
        announce(_announceText);
        // ignore: discarded_futures
        _announceServiceDests();
      },
      log: (m) => LogService.instance.add('RNS/wfd: $m'),
    );
    // The GO's 192.168.49.1 is assigned to the p2p interface a moment AFTER
    // createGroup returns, so the first bind can fail with errno 99 (address
    // not yet assignable). Retry until the interface is configured.
    for (var attempt = 0; attempt < 8; attempt++) {
      try {
        await s.bind();
        _wfdServer = s;
        LogService.instance.add('RNS: WiFi-Direct server on $bindHost:$port');
        await announce(_announceText);
        await _announceServiceDests();
        return true;
      } catch (e) {
        LogService.instance.add('RNS: WiFi-Direct bind ${attempt + 1}/8: $e');
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    }
    return false;
  }

  /// Client side: dial the GO's RNS server over the P2P link. Retries a few
  /// times — the client's DHCP lease can lag the connection event by seconds.
  Future<bool> attachWfdClient(String goIp, int port) async {
    if (!_up || _transport == null) return false;
    if (_wfdClients.any((c) => c.label == 'wfd:$goIp:$port' && c.isConnected)) {
      return true;
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        late RnsTcpInterface iface;
        iface = RnsTcpInterface(
          host: goIp,
          port: port,
          speedRank: 4,
          label: 'wfd:$goIp:$port',
          onPacket: (raw) => _onInbound(raw, iface.label),
          onDisconnect: () {
            _wfdClients.remove(iface);
            _transport?.removeInterface(iface);
            _ifaces.remove(iface);
            LogService.instance.add(
              'RNS: WiFi-Direct link down (${iface.label})',
            );
          },
          log: (m) => LogService.instance.add('RNS/wfd: $m'),
        );
        await iface.connect(timeout: const Duration(seconds: 5));
        _wfdClients.add(iface);
        _transport!.addInterface(iface);
        _ifaces.add(iface);
        LogService.instance.add('RNS: WiFi-Direct link up ($goIp:$port)');
        await announce(_announceText);
        await _announceServiceDests();
        return true;
      } catch (e) {
        LogService.instance.add(
          'RNS: WiFi-Direct dial ${attempt + 1}/3 failed: $e',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
    return false;
  }

  /// Tear down all WiFi-Direct RNS interfaces (group is going away).
  Future<void> detachWfd() async {
    final s = _wfdServer;
    _wfdServer = null;
    try {
      await s?.close();
    } catch (_) {}
    for (final c in List.of(_wfdClients)) {
      _wfdClients.remove(c);
      _transport?.removeInterface(c);
      _ifaces.remove(c);
      try {
        await c.close();
      } catch (_) {}
    }
    if (s != null) LogService.instance.add('RNS: WiFi-Direct detached');
  }

  /// Active WiFi-Direct RNS interface labels (server conns + client dials).
  List<String> wfdIfaceLabels() => [
    for (final c in _wfdClients) c.label,
    if (_wfdServer != null) 'wfd-server:${_wfdServer!.connectionCount}',
  ];

  /// Which interface (label) the current path to [destHex] uses, or null.
  /// Validation/diagnostics: proves a transfer would ride 'wfd…' vs 'lan'.
  String? pathViaFor(String destHex) {
    final dh = _bytesFromHex(destHex);
    if (dh == null) return null;
    return _transport?.pathFor(dh)?.via;
  }

  // ── WiFi-Direct coordinator support ──
  // Our node's 16-byte identity hash (the WFD negotiation addresses by it).
  Uint8List? get identityHash16 => _id?.hash;

  /// A heard XPRS peer's identity by its 16-byte hash, or null.
  RnsIdentity? identityByHash16(Uint8List h16) {
    return _identityByHash(_hex(h16));
  }

  /// Encrypt [data] to the peer whose 16-byte identity hash is [destHash16]
  /// (ECDH to its heard public key). Null if that peer is unknown — the caller
  /// then skips the WFD negotiation and the transfer stays on its current path.
  Future<Uint8List>? encryptToIdentityHash(
    Uint8List destHash16,
    Uint8List data,
  ) => identityByHash16(destHash16)?.encrypt(data);

  /// Decrypt a token encrypted TO US (our identity's private key).
  Future<Uint8List>? decryptForSelf(Uint8List token) => _id?.decrypt(token);

  /// Is the best current path to [destHex] a BLE-only (rank ≤ 1) interface —
  /// i.e. a WiFi-Direct upgrade would meaningfully speed a bulk transfer to it.
  bool isBlePath(String destHex) {
    final via = pathViaFor(destHex);
    if (via == null) return false;
    return (_transport?.speedRankOf(via) ?? 2) <= 1;
  }

  /// Completes true once the path to [destHex] leaves the Bluetooth lanes
  /// ([isBlePath] false), at once if it already has; otherwise when a faster
  /// path is reported, or with the verdict at the end of [within]. For a
  /// caller that just brought a faster bearer up (Wi-Fi Direct) and waits for
  /// the peer's announce to move the path onto it.
  Future<bool> awaitPathOffBle(String destHex, Duration within) async {
    if (!isBlePath(destHex)) return true;
    final dh = _bytesFromHex(destHex);
    if (dh == null) return false;
    await _awaitPathFor(dh, within,
        until: (e) => (_transport?.speedRankOf(e.via) ?? 2) > 1);
    return !isBlePath(destHex);
  }

  /// The 16-byte identity hash of the peer that owns [destHex] (from its path
  /// entry), or null if we have no path — the WFD coordinator addresses the
  /// peer by it.
  Uint8List? identityHash16ForDest(String destHex) {
    final dh = _bytesFromHex(destHex);
    if (dh == null) return null;
    return _transport?.pathFor(dh)?.identity.hash;
  }

  /// Seconds this node's Reticulum stack has been up this run (0 when down).
  /// Advertised on the wire (relay announce) and the API so peers can prefer
  /// stable, long-running nodes (likely archivers) when warm-starting discovery.
  int get uptimeSeconds {
    final t = _startedAt;
    if (!_up || t == null) return 0;
    return DateTime.now().difference(t).inSeconds;
  }

  Map<String, dynamic> status() => {
    'up': _up,
    'starting': _starting,
    'uptimeSeconds': uptimeSeconds,
    'mode': _mode,
    'identity': identityHex,
    'dest': destHex,
    'paths': _transport?.pathCount ?? 0,
    // Edge-bridge: this node relays BLE-only peers onto the internet hubs.
    'bridge': isBleBridge,
    // Passive = shedding relay work under CPU load (still meshed + sending/
    // receiving our own traffic); annRate = inbound announces/sec driving it.
    'passive': _transport?.passive ?? false,
    'annRate': (_transport?.announceRatePerSec ?? 0).round(),
    // Announces shed for want of a verify token. `priVerifyShed` must stay flat:
    // our own overlay (an XPRS 1:1 rides an `xprs/wapp` announce) now has its own
    // verify budget, so a busy node no longer drops inbound 1:1s under foreign
    // announce load.
    'verifyShed': verifyBudgetShed,
    'priVerifyShed': priVerifyBudgetShed,
    'connections': _server?.connectionCount ?? 0,
    'hubRole': _hubPromoted,
    'lanHubConns': _lanHub?.connectionCount ?? 0,
    // Path requests answered for OTHER stations: what the hub role is worth.
    'pathAnswers': _transport?.pathAnswersServed ?? 0,
    'selfEcho': _transport?.selfEchoDropped ?? 0,
    // The LAN interface's own accounting: frames of ours it refused to hand
    // back, relayed announces it had nobody to give to, peers it knows.
    'lanSelfDropped': _lan?.selfDropped ?? 0,
    'lanNobodyDropped': _lan?.nobodyDropped ?? 0,
    'lanSpared': _lan?.spared ?? 0,
    'lanPeers': _lan?.peerCount ?? 0,
            'lxmfAway': lxmfAway.count,
        'datagrams': {
      'sent': datagramsSent,
      'noPath': datagramsNoPath,
      'tooBig': datagramsTooBig,
      'opened': singlePacketsOpened,
      'proved': _lxmf?.singlePacketsProved ?? 0,
      'retriesProved': lxmfRetriesProved,
    },
    // The station lane, both ways: raw XPRS wires in single packets on the
    // xprs/wapp destination, the only addressed form an ESP32 station speaks.
    'lxmfProp': lxmfPropStats,
    'lxmfBridge': XprsLxmfBridge.instance.stats(),
    'stamped': stampedServices,
    'stationLane': {
      'stations': _wappStation.length,
      'names': _wappStation.keys.take(16).toList(),
      'sent': stationLaneSent,
      'noPath': stationLaneNoPath,
      'in': stationLaneIn,
      'undecryptable': stationLaneUndecryptable,
    },
    'interfaces': _ifaces.length + (_server != null ? 1 : 0),
    'inbox': _inbox.length,
    'announcesHeard': _rxAnnounces,
    'announcesRebroadcast': _transport?.announcesRebroadcast ?? 0,
    // Announces a shared hub was spared: what we relay, one per destination
    // per hour on each hub (XPRS.md 12.12.1), and our xprs/wapp wires.
    'uplinkAnnouncesHeld': _transport?.uplinkAnnouncesHeld ?? 0,
    'wappLxmfIn': _wappLxmfIn,
    'provided': _files?.providedCount ?? 0,
    'dhtStored': _files?.dhtStoredKeys ?? 0,
    // What this node left alone while on battery.
    'dhtResting': {
      'callersRefused': _files?.callersRefused ?? 0,
      'publishesKept': _files?.dht?.publishesKept ?? 0,
      'lookupsSpared': _files?.dht?.lookupsSpared ?? 0,
    },
    'dhtReplicas': _files?.dhtReplicasStored ?? 0,
    'dhtDemoted': _files?.dhtProvidersDemoted ?? 0,
    'dhtRejected': _files?.dhtStoresRejected ?? 0,
    'dhtPeers': _files?.dhtRoutingSize ?? 0,
    'dhtPeerIds': _files?.dhtPeerHexes ?? const <String>[],
    'lxmfDest': lxmfDeliveryHex,
    'lxmfPropDest': lxmfPropagationHex,
    'lxmfInbox': _lxmfInbox.length,
    'selfCapacity': selfCapacity,
    'net': CapacityGovernor.instance.lastNet.name,
    'charging': CapacityGovernor.instance.lastCharging,
    if (_files != null) 'serveQuota': _files!.serveQuota.status(),
    if (_relay != null) 'relayDest': relayDestHex,
    if (_relayRole != null) 'relayRole': _relayRole!.current.role.name,
    if (_relayStore != null) 'relayEvents': _relayStore!.count(),
    if (_relayStore != null) 'relayMailbox': _relayStore!.sfCount(),
    'relayArchivers': _relayDir.archivers().length,
    'observed': _observed.length,
  };

  // ─────────────────────────────────────────────────────────────────────────
  // Observed-node registry — the network as THIS node has heard it, fed by the
  // inbound-announce path (_observeAnnounce, called from _onInbound). A "node" is
  // an identity; one identity announces several service destinations (chat/files/
  // dht/wapp/relay/lxmf/rv), so we accumulate the services per identity. This is
  // a SAMPLED, capped, stale-swept view — never a hub's full client roster (a
  // leaf cannot enumerate a hub's clients). The reticulum wapp visualizes it; the
  // HAL exposes graphSnapshot()/hubsInfo() read-only (see hal_rns_nodes/_hubs).
  // ─────────────────────────────────────────────────────────────────────────
  static const int _observedCap = 4096;
  static const int _observedStaleMs =
      30 * 60 * 1000; // drop entries idle >30min
  // A device counts as "online" if it announced within this window. The periodic
  // re-announce cadence is 30s (charging+wifi) … 5min (battery/cellular), so this
  // is a little over 2× the slow cadence to avoid flapping a battery peer offline
  // between announces, while staying well under the 30-min stale sweep.
  static const int _onlineWindowMs = 11 * 60 * 1000;
  // A node counts as reachable only once we've heard it RE-announce — at least
  // two announces spread over this span. Bursty connect-flood replays (the hub
  // dumping its cached announce table on link-up) all land within a second or
  // two, so they never clear this bar even though their lastSeen looks recent.
  static const int _reannounceMinSpanMs = 25 * 1000;
  final Map<String, _ObservedNode> _observed = {};

  // Persistent on-disk cache of observed nodes (set [observedStorePath] before
  // start; the app points it at the reticulum wapp's per-profile data folder).
  // Keeps "first seen by you" across restarts and answers fast count/xprs
  // queries over the full history, not just the live (capped/swept) set.
  String? observedStorePath;
  ObservedStore? _obStore;
  final Map<String, int> _firstSeenByHex = {}; // durable first-seen per id
  /// The observed store's thread starting (null before the store opens).
  Future<void>? _obWorkerUp;
  final Set<String> _obDirty = {}; // ids changed since the last flush
  Timer? _obFlushTimer;
  bool _obWroteSinceCount = false;
  int _obCountedMs = 0;
  static const int _obCountEveryMs = 5 * 60 * 1000;
  Map<String, dynamic> _obStats = const {
    'total': 0,
    'xprs': 0,
    'oldest': 0,
    'seen24h': 0,
  };

  /// Flush the dirty observed nodes to disk and refresh the cached stats. Cheap:
  /// one batched transaction, only the nodes that changed. Called on a slow
  /// timer and at stop().
  void _flushObserved() {
    final st = _obStore;
    if (st == null || !st.isOpen) return;
    if (_obDirty.isNotEmpty) {
      final rows = <Map<String, Object?>>[];
      for (final id in _obDirty) {
        final n = _observed[id];
        if (n == null) continue;
        rows.add({
          'id': n.identityHex,
          'pubkey': n.publicKeyHex,
          'callsign': n.callsign ?? '',
          'services': (n.services.toList()..sort()).join(','),
          // THE ONE RULE, written to disk. This used to be a service test that
          // differed from the live graph's by a single word ('node'), which is
          // how Settings came to claim 715 XPRS devices while the map drew
          // six. Now both ask `classifyXprs`.
          'xprs': classifyXprs(XprsCandidate(
                    announcedCallsign: n.callsign ?? n.lxmfCall,
                    derivedCallsign: _derivedCallsign(n.nostrPubHex),
                    nostrPubHex: n.nostrPubHex ?? '',
                    identityHex: n.identityHex,
                    services: n.services,
                  )) ==
                  null
              ? 0
              : 1,
          // The old question, kept for the DHT warm start, which wants every
          // peer running our software whether or not we can name it.
          'svcXprs':
              n.services.any((s) => s != 'lxmf' && s != 'lxmf-prop') ? 1 : 0,
          'hops': n.hops,
          'via': n.via,
          'uptime': n.uptimeSeconds,
          'firstSeen': n.firstSeenMs,
          'lastSeen': n.lastSeenMs,
        });
      }
      if (rows.isNotEmpty) {
        st.upsertMany(rows);
        _obWroteSinceCount = true;
      }
      _obDirty.clear();
    }
    // Counted where the rows are written (its own thread when it runs): the
    // status screens read the last answer. Three of the five counts read
    // every row, so it is asked only when rows were written since the last
    // count, and at most every five minutes: asked with every flush it read
    // the whole file (31 MB on the Pi's server) every twenty seconds, for a
    // number nobody was looking at, and pushed what the station does read
    // out of the page cache (2026-11-26).
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_obWroteSinceCount && now - _obCountedMs >= _obCountEveryMs) {
      _obWroteSinceCount = false;
      _obCountedMs = now;
      unawaited(st.statsSoon().then((s) => _obStats = s));
    }
  }

  // Note: the observed registry is NOT hydrated from disk on boot. Cache entries
  // can't be confirmed reachable (no live re-announce), and showing them led to
  // ghost devices that had long gone away. The graph now fills only from live
  // re-announces; the on-disk cache still backs the persistent stats and the DHT
  // warm-start ([_warmStartFromCache], which reads the cache directly).

  /// Warm-start discovery from the persistent observed-node cache: seed the DHT
  /// routing table from the public keys of known XPRS peers (so resolve /
  /// publish act immediately), then pull transport paths to the steadiest peers
  /// (highest advertised uptime → likely archivers) FIRST, so the first folder /
  /// file lookup is routable within seconds instead of waiting minutes for live
  /// announces to re-converge. Runs once on boot, after the node is up.
  Future<void> _warmStartFromCache() async {
    final st = _obStore;
    final f = _files;
    if (st == null || f == null || !_up) return;
    // On the store's thread, once it is up (performance.md 8.41).
    await _obWorkerUp?.catchError((Object _) {});
    final rows = await st.topXprsPeersSoon(limit: 64);
    if (rows.isEmpty || !_up) return;
    final pubs = <Uint8List>[];
    for (final r in rows) {
      final pub = _bytesFromHex((r['pubkey'] as String?) ?? '');
      if (pub != null && pub.length == 64) pubs.add(pub);
    }
    final seeded = f.seedPeers(pubs);
    // Rows are already ordered uptime-desc, last-seen-desc. Path-request the top
    // few (the steadiest) — a cheap PULL their hub answers — so they're reachable
    // first; don't flood the mesh with a request for every cached node.
    var pathed = 0;
    for (final r in rows.take(8)) {
      final pub = _bytesFromHex((r['pubkey'] as String?) ?? '');
      if (pub == null || pub.length != 64) continue;
      try {
        f.requestPeerPaths(RnsIdentity.fromPublicKey(pub));
        pathed++;
      } catch (_) {
        /* skip a malformed key */
      }
    }
    LogService.instance.add(
      'RNS: warm-start seeded $seeded cached peer(s), path-requested top $pathed',
    );
  }

  // (serviceLabel, app, aspects) tuples. A destination hash binds an identity to
  // a (app, aspects) name, so we classify an announce by recomputing the hash for
  // the announcing identity and matching. XPRS software ⇔ announces any
  // non-LXMF service here (generic Reticulum nodes announce only lxmf/*).
  static final List<(String, String, List<String>)> _serviceTuples = [
    ('chat', _app, _aspects),
    ('files', _app, _aspectsFiles),
    ('dht', _app, _aspectsDht),
    ('wapp', _app, _aspectsWapp),
    ('relay', kRelayApp, kRelayAspects),
    ('lxmf', kLxmfApp, kLxmfDeliveryAspects),
    ('lxmf-prop', kLxmfApp, kLxmfPropagationAspects),
    ('rv', _rvApp, _rvAspects),
    // NomadNet node (serves pages/files; often also an LXMF propagation node).
    ('node', 'nomadnetwork', ['node']),
  ];

  /// Which service destination this announce is, or null if it's none we know.
  String? _classifyAnnounce(RnsIdentity id, Uint8List destHash) {
    final hashes = _serviceHashesOf(id);
    for (var i = 0; i < hashes.length; i++) {
      if (RnsCrypto.constantTimeEquals(destHash, hashes[i])) return _serviceTuples[i].$1;
    }
    return null;
  }

  /// Each service destination of an identity, in [_serviceTuples]' order,
  /// worked out once per identity: nine hashes per announce, and the same
  /// identities announce again and again (4% of the main isolate on TANK2,
  /// 2026-12-13). Bounded, the oldest dropped first.
  static final Map<String, List<Uint8List>> _serviceHashes = {};
  static List<Uint8List> _serviceHashesOf(RnsIdentity id) {
    final k = id.hexHash;
    final kept = _serviceHashes[k];
    if (kept != null) return kept;
    if (_serviceHashes.length >= 2048) _serviceHashes.remove(_serviceHashes.keys.first);
    return _serviceHashes[k] = [
      for (final (_, app, aspects) in _serviceTuples) RnsDestination.hash(id, app, aspects),
    ];
  }

  /// Fold one inbound announce into the observed registry. [wireHops] is the
  /// packet's hop count (RNS convention: +1 for the stored path hops). [via] is
  /// the interface label. Skips our own announces.
  void _observeAnnounce(RnsAnnounce ann, int wireHops, String via) {
    // The graph moved. Coalesced by CoreState, which matters here more than
    // anywhere: a hub dumps its whole cached announce table on connect, so
    // this runs hundreds of times in a second and a wapp that redraws the
    // graph must be told once, not hundreds of times.
    CoreState.instance.changed(CoreState.rnsGraph);
    if (_id != null &&
        RnsCrypto.constantTimeEquals(ann.identity.hash, _id!.hash)) {
      return;
    }
    final key = ann.identity.hexHash;
    final now = DateTime.now().millisecondsSinceEpoch;
    final svc = _classifyAnnounce(ann.identity, ann.destHash);
    // The relayer (transport node) we reach this destination through, if any.
    final relayer = _transport?.pathFor(ann.destHash)?.nextHop;
    var n = _observed[key];
    if (n == null) {
      if (_observed.length >= _observedCap) _evictOldestObserved();
      // Preserve the true first-seen across restarts/evictions: reuse the
      // persisted value if we've ever recorded this node before.
      final firstSeen = _firstSeenByHex[key] ?? now;
      _firstSeenByHex[key] = firstSeen;
      n = _ObservedNode(
        identityHex: key,
        publicKeyHex: _hex(ann.publicKey),
        firstSeenMs: firstSeen,
      );
      _observed[key] = n;
    }
    // Liveness tracking (this run). A genuinely-reachable node RE-announces on
    // its periodic cadence; a node we only know from the hub's connect-flood (it
    // dumps its cached announce table when we link) is heard exactly ONCE and
    // then goes silent — yet we stamp lastSeen=now on receipt, so "heard
    // recently" alone wrongly marks it reachable. So we require a re-announce
    // spread over time before treating a node as reachable (see graphSnapshot).
    if (n.firstHeardMs == 0 ||
        now - n.lastSeenMs > 600000 ||
        (n.via.isNotEmpty && n.via != via)) {
      _nodeBack.add(key);
      _lxmfHint(_lxmfDestHexForPub(n.publicKeyHex));
    }
    if (n.firstHeardMs == 0) n.firstHeardMs = now;
    n.heardCount++;
    n.lastSeenMs = now;
    n.hops = wireHops + 1;
    n.via = via;
    if (rnsArrivedLocally(via, wireHops)) {
      n.localVia = via;
      n.lastLocalMs = now;
    }
    n.relayerHex = relayer == null ? null : _hex(relayer);
    if (relayer != null) n.relayers.add(_hex(relayer));
    if (svc != null) {
      n.services.add(svc);
      if (svc == 'chat') {
        // The callsign, then (for a node with a relay role) a NUL and the
        // relay announcement, which [_onValidatedAnnounce] gives the relay
        // directory. Read whole as the callsign, it failed the length test
        // for every node with a role, so no archiver was ever listed by
        // [announcedCallsigns] and nobody asked one.
        final a = ann.appData;
        final nul = a.indexOf(0);
        final cs = utf8
            .decode(nul < 0 ? a : a.sublist(0, nul), allowMalformed: true)
            .trim();
        if (cs.isNotEmpty && cs.length <= 20 && !cs.contains(' ')) {
          n.callsign = cs;
        }
      } else if (svc == 'lxmf') {
        // An lxmf.delivery announce carries the peer's DISPLAY NAME — the
        // "FixedComp" a NomadNet/Sideband user goes by. Newer LXMF msgpacks
        // [name, stampCost]; older stacks send the raw utf8 name. Dropping it
        // (as this method used to) left every NomadNet peer an anonymous hex
        // string in any UI that wants to offer "message this person".
        final nm = _lxmfAnnounceName(ann.appData);
        if (nm.isNotEmpty) n.lxmfName = nm;
        XprsLxmfBridge.instance.noteAnnounce(ann.destHash, ann.publicKey, nm,
            appData: ann.appData);
      } else if (svc == 'lxmf-prop') {
        // Where a message for an LXMF person who is away can be left.
        XprsLxmfBridge.instance.noteNode(ann.destHash, ann.publicKey, ann.appData,
            hops: n.hops);
      } else if (svc == 'relay') {
        // The relay announce carries the peer's advertised uptime (warm-start
        // ranking) and its NOSTR pubkey (for the npub shown per device).
        final ra = RelayAnnouncement.decode(ann.appData);
        if (!n.relayHeard) {
          n.relayHeard = true;
          _relayPeerFound.add(null);
        }
        if (ra != null) {
          if (ra.uptimeSeconds > 0) n.uptimeSeconds = ra.uptimeSeconds;
          if (ra.pubkey != null && ra.pubkey!.isNotEmpty) {
            n.nostrPubHex = ra.pubkey;
            // Once a peer is genuinely reachable (re-announced), pull its kind-0
            // profile directly from it so we can show its real nickname. Gating
            // on heardCount keeps the connect-flood from spamming queries.
            if (n.heardCount >= 2) {
              _maybeFetchObservedProfile(ra.pubkey!.toLowerCase());
            }
          }
        }
      }
    }
    // Write the peer into the durable directory while we can still hear it —
    // AFTER every aspect of this announce has been folded in, because the
    // callsign and the LXMF address arrive on different announces and either
    // can be the one that completes the pair. The peer a carrier is FOR is by
    // definition the one that has stopped announcing, so a name learned only
    // while it was live is a name we no longer have when it matters.
    {
      final cs = (n.callsign ?? '').trim().isNotEmpty
          ? n.callsign!.trim()
          : n.lxmfCall.trim();
      if (cs.isNotEmpty) {
        final dh = _lxmfDestHexForPub(n.publicKeyHex);
        if (dh.isNotEmpty) rememberLxmfIdentity(dh, cs);
      }
    }
    _notePerson(n);
    // Mark for the next periodic flush to disk.
    if (_obStore != null) _obDirty.add(key);
  }

  /// An LXMF field map rendered JSON-safe for the wapp bridge: keys become
  /// decimal strings (msgpack keys are ints — 0x0B group, 0x08 thread, …),
  /// byte values become utf8 when they are text and hex when they are not, and
  /// nesting is flattened one level. Unknown shapes stringify rather than
  /// throw: a wapp reading an unfamiliar field is better than a dropped
  /// message.
  static Map<String, dynamic> _lxmfFieldsJson(Map<Object?, Object?> fields) {
    Object? val(Object? v) {
      if (v == null || v is num || v is bool || v is String) return v;
      if (v is List<int> || v is Uint8List) {
        final b = Uint8List.fromList(List<int>.from(v as Iterable));
        // Printable ASCII/utf8 → text (a sender name); else hex (a hash).
        final printable = b.every((c) => c == 9 || c == 10 || c >= 32);
        if (printable) {
          try {
            return utf8.decode(b);
          } catch (_) {}
        }
        return _hex(b);
      }
      if (v is List) return [for (final e in v) val(e)];
      if (v is Map) {
        return {for (final e in v.entries) '${e.key}': val(e.value)};
      }
      return v.toString();
    }

    return {for (final e in fields.entries) '${e.key}': val(e.value)};
  }

  /// The display name inside an lxmf.delivery announce's app_data.
  ///
  /// LXMF wraps it as msgpack — usually `[name, stamp_cost]`, sometimes the
  /// bare name — and the name itself may be any of msgpack's five string/bin
  /// widths. Guessing at one width and slicing blindly is what produced
  /// "��Anonymous Peer��" in the picker: the framing bytes
  /// were decoded as text. So walk the encoding properly, and fall back to a
  /// printable-run scan rather than to raw bytes.
  static String _lxmfAnnounceName(Uint8List d) {
    if (d.isEmpty) return '';
    var i = 0;
    // Unwrap an array header ([name, stampCost] and friends).
    if (d[0] >= 0x90 && d[0] <= 0x9f) {
      i = 1; // fixarray
    } else if (d[0] == 0xdc && d.length > 3) {
      i = 3; // array16
    }
    String? take(int off, int len) {
      if (len < 0 || off + len > d.length) return null;
      return utf8.decode(Uint8List.sublistView(d, off, off + len),
          allowMalformed: true);
    }

    String? s;
    if (i < d.length) {
      final t = d[i];
      if (t >= 0xa0 && t <= 0xbf) {
        s = take(i + 1, t & 0x1f); // fixstr
      } else if (t == 0xd9 || t == 0xc4) {
        s = d.length > i + 1 ? take(i + 2, d[i + 1]) : null; // str8 / bin8
      } else if (t == 0xda || t == 0xc5) {
        s = d.length > i + 2
            ? take(i + 3, (d[i + 1] << 8) | d[i + 2])
            : null; // str16 / bin16
      }
    }
    // Not msgpack we recognise: keep the longest printable ASCII run, which is
    // what a bare-utf8 sender gives us and what survives an unknown wrapper.
    if (s == null || s.trim().isEmpty) {
      final whole = utf8.decode(d, allowMalformed: true);
      var best = '';
      for (final run in whole.split(RegExp(r'[^\x20-\x7e -￿]+'))) {
        if (run.trim().length > best.trim().length) best = run;
      }
      s = best;
    }
    // A name, not a payload: printable, trimmed, short. Replacement chars mean
    // we mis-sliced — never show them.
    var out = s
        .replaceAll(RegExp(r'[\x00-\x1f\x7f�]'), '')
        .trim();
    if (out.length > 32) out = out.substring(0, 32);
    return out;
  }

  void _evictOldestObserved() {
    String? oldestKey;
    var oldest = 1 << 62;
    _observed.forEach((k, v) {
      if (v.lastSeenMs < oldest) {
        oldest = v.lastSeenMs;
        oldestKey = k;
      }
    });
    if (oldestKey != null) _observed.remove(oldestKey)?.unname();
  }

  /// Drop nodes not heard for [_observedStaleMs]. Called on a slow periodic
  /// sweep (rns_autostart) and at the head of graphSnapshot so a stale view is
  /// never returned.
  void sweepObserved() {
    final cutoff = DateTime.now().millisecondsSinceEpoch - _observedStaleMs;
    _observed.removeWhere((_, v) {
      if (v.lastSeenMs >= cutoff) return false;
      v.unname();
      return true;
    });
  }

  /// Encode a NOSTR pubkey hex to an npub for display, or '' if absent/malformed.
  String _npubOrEmpty(String? pubHex) {
    if (pubHex == null || pubHex.isEmpty) return '';
    try {
      return NostrCrypto.encodeNpub(pubHex);
    } catch (_) {
      return '';
    }
  }

  /// A peer's friendly name from its cached kind-0 profile (display_name/name),
  /// or '' if we haven't fetched one. Used as the device "nickname".
  String _profileNameFor(String? pubHex) {
    if (pubHex == null || pubHex.length != 64) return '';
    final m = _parseProfileContent(_relayStore?.profileOf(pubHex)?.content);
    if (m == null) return '';
    final n = m['display_name'] ?? m['name'];
    return (n is String) ? n.trim() : '';
  }

  static const List<(int, String)> _capNames = [
    (1 << 0, 'search'),
    (1 << 1, 'firehose'),
    (1 << 2, 'store-forward'),
    (1 << 3, 'archive'),
  ];

  /// The `archive` capability bit, read from [_capNames] rather than written
  /// out again, so the role filter and the `meta.caps` list a node is shown
  /// with can never drift apart.
  static bool _relayArchives(RelayEntry? relay) {
    if (relay == null) return false;
    for (final (bit, name) in _capNames) {
      if (name == 'archive') return relay.announcement.caps & bit != 0;
    }
    return false;
  }

  /// Does a node in bucket ([isAlwaysOn], [isArchiver]) belong under [role]?
  /// One predicate for both filter sites -- the RNS lane and the XPRS-station
  /// lane decide membership differently but must agree on what the words mean.
  static bool _roleMatches(String role,
      {required bool isAlwaysOn, required bool isArchiver}) {
    switch (role) {
      case 'alwayson':
      // The retired spelling, honoured for one release so an installed wapp
      // built against it keeps filtering rather than silently showing
      // everything (an unknown bucket filters nothing).
      case 'super':
        return isAlwaysOn;
      case 'archive':
        return isArchiver;
      case 'normal':
        return !isAlwaysOn && !isArchiver;
      default:
        return true; // an undefined bucket filters nothing
    }
  }

  static String _shortHex(String h) => h.length > 8 ? h.substring(0, 8) : h;

  // A XPRS device carries a XPRS service (chat/relay/wapp/files/dht) — our
  // own network. Bare LXMF and NomadNet ('node') services are NOT xprs.
  static const _nonGeoSvc = {'lxmf', 'lxmf-prop', 'node'};

  /// Does this node announce on one of OUR service aspects?
  ///
  /// Renamed from `_isXprsNode`, which is what it was being used as and never
  /// was: announcing on a hash we associate with chat or files says the
  /// software might be ours, not that we know whose device it is. It is now
  /// one input to [classifyXprs] and the "is it XPRS" question is answered
  /// there, once, by whether we can NAME the device.
  bool _announcesXprsService(_ObservedNode n) =>
      n.services.any((s) => !_nonGeoSvc.contains(s));

  /// Build a graph node JSON for an observed node (shared by [graphSnapshot] and
  /// [observedDevices]).
  Map<String, dynamic> _nodeJson(
    _ObservedNode n,
    String kind,
    Map<String, RelayEntry> relayByHex, {
    /// This node's verdict, when it is one of ours. Passed in rather than
    /// computed here so the naming rule runs once per snapshot and not once
    /// per node (docs/performance.md §4.2 — the cheap call in a hot loop).
    XprsDevice? device,
  }) {
    final relay = relayByHex[n.identityHex];
    final caps = <String>[];
    if (relay != null) {
      for (final (bit, name) in _capNames) {
        if (relay.announcement.caps & bit != 0) caps.add(name);
      }
    }
    // In XPRS the CALLSIGN is npub-derived (X1<4>); the NICKNAME is the peer's
    // kind-0 display_name when fetched, else its announced text.
    final pub = n.nostrPubHex;
    final announced = (n.callsign ?? '').trim();
    final callsign = _callsignFor(pub, announced);
    final profileName = _profileNameFor(pub);
    final nickname = profileName.isNotEmpty ? profileName : announced;
    final String label;
    if (callsign.isNotEmpty &&
        nickname.isNotEmpty &&
        nickname.toUpperCase() != callsign.toUpperCase()) {
      label = '$nickname ($callsign)';
    } else if (callsign.isNotEmpty) {
      label = callsign;
    } else if (nickname.isNotEmpty) {
      label = nickname;
    } else {
      label = _shortHex(n.identityHex);
    }
    return {
      'id': n.identityHex,
      'label': device?.callsign.isNotEmpty == true ? device!.callsign : label,
      'kind': kind,
      // What this device IS, decided in the core and rendered by whoever draws
      // it: `user` (X1, a person), `station` (X3), `bot` (X2), `device`
      // (X4 equipment), or empty for anything that is not one of ours.
      'class': device?.kindWord ?? '',
      'mobility': device == null
          ? ''
          : device.kind == XprsKind.station
              ? (device.fixed ? 'fixed' : 'movable')
              : '',
      'services': n.services.toList()..sort(),
      'dm': kind == 'self'
          ? ''
          : n.services.contains('lxmf')
          ? 'lxmf'
          : n.services.contains('lxmf-prop')
          ? 'sf'
          : n.services.contains('chat')
          ? 'chat'
          : '',
      'xprs': _announcesXprsService(n),
      'hops': n.hops,
      'via': n.via,
      'relayer': n.relayerHex ?? '',
      'meta': {
        'callsign': device?.callsign ??
            (callsign.isNotEmpty ? callsign : announced),
        'nickname': nickname,
        // Every way this device can be reached right now — `ble`, `lan`,
        // `lora`, `rns` — rather than the single bearer its last announce came
        // in on. A phone on the LAN that is also on BLE is reachable both
        // ways, and the row should say so.
        if (device != null) 'bearers': device.bearers,
        if (device != null) 'reachable': device.reachable,
        // WHY we believe the name: heard on the air, heard over Reticulum,
        // paired in a beacon, or verified against the key that announced it.
        if (device != null) 'evidence': device.evidence.name,
        'pubkey': n.publicKeyHex,
        'npub': _npubOrEmpty(n.nostrPubHex),
        'role': relay?.announcement.role.name ?? '',
        'caps': caps,
        'capacity': relay?.announcement.capacity ?? 0,
        'firstSeen': n.firstSeenMs,
        'lastSeen': n.lastSeenMs,
        // Reachable WITHOUT the internet, and on what. Sticky (see
        // _ObservedNode.lastLocalMs) so a lost announce race cannot flip it.
        // The graph colours by it; the Chat wapp's nearby list IS it.
        'local': n.lastLocalMs > 0 &&
            DateTime.now().millisecondsSinceEpoch - n.lastLocalMs <=
                _onlineWindowMs,
        'ifaceKind': n.localVia.isNotEmpty
            ? rnsIfaceKind(n.localVia)
            : (rnsArrivedLocally(n.via, n.hops - 1)
                ? rnsIfaceKind(n.via)
                : 'internet'),
        // Every relayer/hub this node is currently reachable through.
        'relayers': n.relayers.toList(),
        // NomadNet/LXMF messaging handles: the announced display name and the
        // 32-hex delivery destination (what hal_lxmf_send addresses). Present
        // only for nodes announcing lxmf.delivery — this is what lets a UI
        // offer "message FixedComp" instead of a bare identity hash.
        if (n.lxmfName != null && n.lxmfName!.isNotEmpty) 'name': n.lxmfName,
        if (n.services.contains('lxmf'))
          'lxmfDest': _lxmfDestHexForPub(n.publicKeyHex),
      },
    };
  }

  /// 32-hex lxmf.delivery destination for a node's public key ('' on garbage).
  /// Cached — the dest hash is a few hashes over immutable inputs, but the
  /// graph snapshot calls this per node per render.
  final Map<String, String> _lxmfDestCache = {};
  String _lastDirectoryTally = '';

  /// Callsign for an LXMF delivery destination, learned from an XPRS beacon.
  ///
  /// A beacon states its sender's callsign AND its `lx:` destination in the
  /// same frame, so the pairing costs nothing and cannot be wrong. An announce
  /// carries no callsign of its own, which is why a peer met over Bluetooth was
  /// listed by the first bytes of its hash while the very frames that named it
  /// went by. Bounded: a street's worth of stations, oldest evicted.
  final Map<String, String> _lxmfCallsign = {};
  final Map<String, int> _lxmfCallsignAt = {};
  static const int _maxLxmfCallsigns = 256;

  /// A station's second name on the same LXMF address: a phone's or a
  /// desktop's own X3 (DeviceIdentity), which beacons the install's one `lx:`
  /// beside the person's X1. Kept apart so the address still names the
  /// PERSON (an inbound chat is theirs), while a sender looking for the X3
  /// -- the archiver -- finds where to write. Callsign -> dest, bounded.
  final Map<String, String> _lxmfAlias = {};

  /// A second name on a person's address: the device's `X3`, or a bot the
  /// install runs (`X2`, XPRS.md 3.3), which is reached where its host is.
  static bool _isStationCall(String c) =>
      c.startsWith('X3') || c.startsWith('X2');

  void noteLxmfCallsign(String destHex, String callsign) {
    final d = destHex.trim().toLowerCase();
    final c = callsign.trim().toUpperCase();
    if (d.length != 32 || c.isEmpty) return;
    _lxmfCallsignAt[d] = DateTime.now().millisecondsSinceEpoch;
    _lxmfHint(d);
    if (_lxmfCallsign[d] == c) return;
    final held = _lxmfCallsign[d] ?? '';
    if (held.isNotEmpty && held != c) {
      // Two names on one address: the person's and the device's. The
      // station name is the alias, whichever was heard first.
      if (_isStationCall(c) && !_isStationCall(held)) {
        _noteLxmfAlias(c, d);
        return;
      }
      if (!_isStationCall(c) && _isStationCall(held)) _noteLxmfAlias(held, d);
    }
    // ONE TRUSTED DEST PER CALLSIGN. This map is the station's own `lx:`
    // statement of where to write to it, and the send resolver treats a dest
    // named here as authoritative for the callsign. A station that changed
    // identity (a recreated profile, a new dest) beacons its NEW dest -> we
    // bind it here, but the OLD `oldDest -> X1WATT` row stayed, leaving two
    // "trusted" dests for one callsign and the send racing between them (bench
    // 2026-09-05: sends went to a dead old dest while the live one sat unused).
    // The callsign has one current address; drop any prior dest that named it.
    _lxmfCallsign.removeWhere((dest, name) {
      final drop = name == c && dest != d;
      if (drop) _lxmfCallsignAt.remove(dest);
      return drop;
    });
    if (_lxmfCallsign.length >= _maxLxmfCallsigns) {
      final oldest = _lxmfCallsign.keys.first;
      _lxmfCallsign.remove(oldest);
      _lxmfCallsignAt.remove(oldest);
    }
    _lxmfCallsign[d] = c;
  }

  void _noteLxmfAlias(String call, String dest) {
    if (_lxmfAlias[call] == dest) return;
    _lxmfAlias.remove(call);
    if (_lxmfAlias.length >= _maxLxmfCallsigns) {
      _lxmfAlias.remove(_lxmfAlias.keys.first);
    }
    _lxmfAlias[call] = dest;
  }

  /// A station's own answer that came over LXMF says where to write to that
  /// station: the LXMF envelope authenticates the source address, the
  /// signature the station name. This is how an internet-only asker learns
  /// the address of a phone's X3, the archiver, which no announce names.
  ///
  /// Only a fresh `t:result` to this device counts. Any other packet may be
  /// a replay: an archive hands on what others signed unchanged and without
  /// a `via:`, so every station it told of got the archive's own address,
  /// and what was meant for them ended there (2026-12-27: a torrent's
  /// holders, on three desktops and TANK2). A result is never archived
  /// ([kXprsNeverArchived]). The signature is checked only when the pairing
  /// would change (docs/performance.md 8.15).
  @visibleForTesting
  void noteStationSender(String sourceHex, String wire) {
    final src = sourceHex.trim().toLowerCase();
    if (src.length != 32) return;
    final p = XprsPacket.parse(wire);
    if (p == null || p.type != 'result' || p.has('via') || !p.has('sig')) {
      return;
    }
    final sent = xprsTsEpoch(p['ts']) ?? 0;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if ((nowSec - sent).abs() > 300) return;
    final f = _bareUpper(p['f'] ?? '');
    if (!_isStationCall(f) || _lxmfAlias[f] == src) return;
    // A station whose announce names it is found that way already.
    if (_lxmfCallsign[src] == f) return;
    final key = XprsArchive.instance.keyResolver?.call(f);
    if (key == null || xprsVerify(p, key) != XprsSigState.verified) return;
    _noteLxmfAlias(f, src);
  }

  /// A signed observation names where to write to its sender (`lx:`), and
  /// the signature binds the two, so the pairing holds however the packet
  /// came: a station lane (anonymous), a hub, or an archiver's replay. This
  /// is how an asker that never heard a phone's beacon learns where its X3,
  /// the archiver, is. Verified only when the pairing would change.
  void noteSignedLx(XprsPacket p) {
    if (!p.has('sig')) return;
    final lx = (p['lx'] ?? '').trim().toLowerCase();
    if (lx.length != 32) return;
    final f = _bareUpper(p['f'] ?? '');
    if (f.isEmpty) return;
    // A group's identity: where its admin is written to (XprsGroupAct.ownLx).
    // A second name on the admin's address, as a phone's X3 is: the address
    // still names the person, and a sender looking for the group finds it.
    if (p.type == 'identity' && f.startsWith('X5')) {
      if (_lxmfAlias[f] == lx) return;
      final key = XprsArchive.instance.keyResolver?.call(f);
      if (key == null || xprsVerify(p, key) != XprsSigState.verified) return;
      _noteLxmfAlias(f, lx);
      return;
    }
    if (p.type != 'observation') return;
    final at = xprsTsEpoch(p['ts']) ?? 0;
    final held = _lxSaid[f];
    // An archive replays old beacons as they were signed: one written before
    // the statement held says where the station was, not where it is.
    if (held != null && held.lx != lx && at <= held.at) return;
    final paired = _lxmfCallsign[lx] == f || _lxmfAlias[f] == lx;
    final current =
        held != null && held.lx == lx && at - held.at < _lxSaidStepSec;
    if (paired && current) return;
    final key = XprsArchive.instance.keyResolver?.call(f);
    if (key == null) {
      // Replayed before the station's key (newest first): read again when
      // the key is learned.
      _lxWaiting.remove(f);
      if (_lxWaiting.length >= 256) {
        _lxWaiting.remove(_lxWaiting.keys.first);
      }
      _lxWaiting[f] = p;
      return;
    }
    if (xprsVerify(p, key) != XprsSigState.verified) return;
    // A time ahead of ours would shut out every true statement after it.
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (at > 0 && at <= nowSec + 300) {
      _lxSaid.remove(f);
      if (_lxSaid.length >= _maxLxmfCallsigns) {
        _lxSaid.remove(_lxSaid.keys.first);
      }
      _lxSaid[f] = (lx: lx, at: at);
    }
    if (paired) return;
    noteLxmfCallsign(lx, f);
    XprsPeople.instance
        .noteForCall(f, XprsIdType.lxmf, lx, evidence: XprsIdEvidence.signed);
  }

  /// Beacons whose sender's key is not held yet ([noteSignedLx]).
  final Map<String, XprsPacket> _lxWaiting = {};

  /// Callsign -> the LXMF address its newest verified beacon named, and when
  /// that beacon was written. A callsign can have several addresses on
  /// record (a profile opened on another device, a reinstall, a name taken
  /// from an announce); this is the one it says it is at now, so it is tried
  /// first ([identitiesForCallsign]). Bounded, oldest out.
  final Map<String, ({String lx, int at})> _lxSaid = {};

  /// A repeat of the same address is verified again only this much later
  /// (performance.md 8.15): a beacon comes every few seconds.
  static const int _lxSaidStepSec = 600;

  /// The callsign known for an LXMF delivery destination, or '' if none.
  ///
  /// The beacon pairing (`lx:` beside `f:`) is the first source, but it only
  /// exists for a peer we have heard DIRECTLY. A thread the rail can already
  /// name (announce registry, persisted directory — [identityFor]'s sources)
  /// must resolve here too: a private 1:1 was refused (hal_lxmf_send2 → -1,
  /// "No key for them yet") for a dest whose callsign AND key were both on
  /// disk, only because the peer's own beacon had never reached this phone
  /// without a station in between.
  String callsignForLxmfDest(String destHex) {
    final want = destHex.trim().toLowerCase();
    final hit = _lxmfCallsign[want] ?? '';
    if (hit.isNotEmpty) return hit;
    // identityFor's sources, WITHOUT its per-miss diagnostic line: this sits
    // on the send path, where an unresolved peer is retried on a ladder — a
    // log line per attempt is section 8.10's shape (docs/performance.md, the
    // ring fills with the one miss it cannot fix). The announce scan is
    // bounded by the registry and _lxmfDestHexForPub memoises per key.
    var found = '';
    for (final n in _observed.values) {
      if (_lxmfDestHexForPub(n.publicKeyHex).toLowerCase() != want) continue;
      found = (n.callsign ?? '').trim();
      if (found.isEmpty) found = n.lxmfCall.trim();
      if (found.isNotEmpty) break;
    }
    if (found.isEmpty) {
      if (!_lxmfDirLoaded) {
        _lxmfDirLoaded = true;
        _loadLxmfDirectory();
      }
      found = (_lxmfNames[want] ?? '').trim();
    }
    // Remember a hit so the next send resolves on the map alone.
    if (found.isNotEmpty) noteLxmfCallsign(want, found);
    return found;
  }
  /// Is [destHex] the LXMF address of one of our stations? Only a callsign
  /// its identity announced on an XPRS service counts; an LXMF display name
  /// does not (a Sideband user is named whatever they like, "CT1ABC" too),
  /// which is why [callsignForLxmfDest] cannot answer this.
  bool _isXprsLxmfSender(String destHex) {
    final want = destHex.trim().toLowerCase();
    for (final n in _observed.values) {
      if ((n.callsign ?? '').trim().isEmpty) continue;
      if (_lxmfDestHexForPub(n.publicKeyHex).toLowerCase() == want) return true;
    }
    return false;
  }

  String _lxmfDestHexForPub(String pubkeyHex) {
    final hit = _lxmfDestCache[pubkeyHex];
    if (hit != null) return hit;
    var out = '';
    try {
      final pub = _hexToBytes(pubkeyHex);
      if (pub != null) {
        final id = RnsIdentity.fromPublicKey(pub);
        out = _hex(RnsDestination.hash(id, kLxmfApp, kLxmfDeliveryAspects));
      }
    } catch (_) {}
    _lxmfDestCache[pubkeyHex] = out;
    return out;
  }

  /// Who this LXMF destination belongs to: `{callsign, npub}`, both possibly
  /// empty. NOT liveness-gated — a peer whose radios are off is exactly the one
  /// the courier needs to name on an envelope.
  Map<String, String> identityFor(String destHex) {
    final want = destHex.trim().toLowerCase();
    if (want.isEmpty) return const {'callsign': '', 'npub': ''};
    var call = '';
    var matched = 0;
    for (final n in _observed.values) {
      if (_lxmfDestHexForPub(n.publicKeyHex).toLowerCase() != want) continue;
      matched++;
      // A XPRS device announces its callsign as the LXMF display name, so
      // either field names the same person. Requiring `callsign` alone made
      // every peer we know only through its LXMF announce unaddressable.
      call = (n.callsign ?? '').trim();
      if (call.isEmpty) call = n.lxmfCall.trim();
      if (call.isNotEmpty) break;
    }
    if (call.isEmpty && matched == 0) {
      LogService.instance.add(
          'RNS: no observed node derives to $want (directory '
          '${_lxmfNames.length} entries)');
    }
    if (!_lxmfDirLoaded) {
      _lxmfDirLoaded = true;
      _loadLxmfDirectory();
    }
    // The live announce table only holds who is on the air. The peer a carrier
    // is FOR is by definition the one that stopped announcing, so fall back to
    // the name this conversation has always had — the same label the thread
    // header shows.
    if (call.isEmpty) call = (_lxmfNames[want] ?? '').trim();
    if (call.isEmpty) return const {'callsign': '', 'npub': ''};
    final pub = pubkeyForCallsign(call);
    var npub = '';
    if (pub != null && pub.isNotEmpty) {
      try {
        npub = NostrCrypto.encodeNpub(pub);
      } catch (_) {}
    }
    return {'callsign': call, 'npub': npub};
  }

  /// The LXMF delivery address of a callsign we have heard announce, or ''.
  ///
  /// Three places name the same person, and this used to read only the first:
  ///
  ///  1. `callsign` on an observed node -- set when the announce carried an
  ///     XPRS app-data block we parsed.
  ///  2. `lxmfName` -- an XPRS station announces its CALLSIGN as its LXMF
  ///     display name, so a peer we know only through its LXMF announce is
  ///     named there and nowhere else.
  ///  3. The persisted LXMF directory (destHex -> label), which is what still
  ///     knows a peer that has gone quiet since we last heard it.
  ///
  /// Matching (1) alone is why two stations on different networks could see
  /// each other's announces all day and still not address each other: this
  /// returned '', every directed packet fell back to a broadcast announce, and
  /// the public hubs throttle those (12.12.1) -- so a cmd:history ask, its
  /// replay, and Global chat with it, went nowhere. [lxmfPeerIdentity] above
  /// already reads all three for the REVERSE direction; this is the same
  /// lookup, the other way round.
  String lxmfDestForCallsign(String callsign) {
    final want = _bareUpper(callsign);
    if (want.isEmpty) return '';

    // SELECT THE RIGHT DEST, NOT THE FIRST ONE HEARD.
    //
    // A callsign names ONE identity, and the LXMF dest is a pure function of
    // that identity's key (`_lxmfDestHexForPub`). But the observed table can
    // hold two entries wearing the same name -- an old identity (a recreated
    // profile) or a stranger who set that display name (12.12.2) -- and the
    // old code returned whichever was inserted first, with no recency, no key
    // check and no path test. A peer that changed networks or reinstalled then
    // became unreachable: every send resolved a dead dest, held for relay,
    // retried forever (bench 2026-09-05: 49 messages queued to a hash nothing
    // had a path to, while the live dest sat unused). So: rank the candidates.
    //
    //   1. a dest the station ITSELF paired to this callsign in its signed
    //      `lx:` beacon (`_lxmfCallsign`, section 10.6 -- "the one place that
    //      pairing is free and authoritative") beats a bare observed-name
    //      match, which any announce can wear (12.12.2);
    //   2. among equal trust, the FRESHEST sighting (lastSeenMs) -- the device
    //      currently on the air, not an old identity's ghost;
    //   3. among equally fresh, one we currently have a PATH to.
    //
    // The callsign is NOSTR-derived while an observed node's key is the
    // RETICULUM identity, so the two cannot be checked against each other; the
    // station's own `lx:` statement is the trust signal instead.
    String? best;
    int bestScore = -1;
    int bestSeen = -1;
    for (final n in _ObservedNode.named[want] ?? const <_ObservedNode>{}) {
      final d = _lxmfDestHexForPub(n.publicKeyHex);
      if (d.isEmpty) continue;
      final trusted = _bareUpper(_lxmfCallsign[d.toLowerCase()] ?? '') == want;
      final score = (trusted ? 2 : 0) | (hasPathTo(d) ? 1 : 0);
      if (score > bestScore ||
          (score == bestScore && n.lastSeenMs > bestSeen)) {
        best = d;
        bestScore = score;
        bestSeen = n.lastSeenMs;
      }
    }
    if (best != null) return best;

    // A station's second name on an address it shares with its person (a
    // phone's X3, the archiver): no announce names it, its signed `lx:` does.
    final phone = _wappStation[want];
    if (phone != null &&
        (_observed[phone.hexHash]?.services.contains('lxmf') ?? false)) {
      _wappStation.remove(want); // its message announce came second
      _writesByLxmf(want, phone);
    }
    final alias = _lxmfAlias[want];
    if (alias != null) return alias;

    // Known by the Reticulum identity it stated and signed (6.3.3): its
    // address is worked out from that alone, as every destination of a node
    // is. An archive that names a station hands this statement over with it.
    for (final h in XprsPeople.instance.reachCall(want, XprsIdType.reticulum,
        min: XprsIdEvidence.signed)) {
      if (_notStation.contains('$want|$h')) continue;
      final d = destOfIdentityHash(h, kLxmfApp, kLxmfDeliveryAspects);
      if (d != null) return d;
    }

    // Off the air right now, or announced with no app-data we could parse.
    // The on-disk directory is the last resort and is NOT authoritative over a
    // live announce -- reached only when nothing is observed. It still keeps
    // one row per callsign (see rememberLxmfIdentity), so there is no stale
    // twin to pick the wrong one from.
    if (!_lxmfDirLoaded) {
      _lxmfDirLoaded = true;
      _loadLxmfDirectory();
    }
    // By name, kept until the directory changes: scanning it and
    // normalising every name on each miss was 7% of TANK2's main isolate
    // (performance.md 8.35). The first entry in the map's order wins, as
    // the scan did.
    final byName = _lxmfByName ??= () {
      final m = <String, String>{};
      for (final e in _lxmfNames.entries) {
        final k = e.key.trim();
        if (k.isNotEmpty) m.putIfAbsent(_bareUpper(e.value), () => k);
      }
      return m;
    }();
    return byName[want] ?? '';
  }

  /// [_lxmfNames] by bare upper name; null when it changed since.
  Map<String, String>? _lxmfByName;

  /// A callsign without its device suffix, upper-cased (section 3.1): the two
  /// halves of one person's traffic must resolve to one address.
  static String _bareUpper(String s) =>
      NostrCrypto.bareCallsign(s.trim()).toUpperCase();

  /// The callsign inside an LXMF display name. An XPRS install announces its
  /// callsign there; from a later release it announces "nick CALLSIGN"
  /// (docs/lxmf.md), so the callsign is the last word when that word has the
  /// callsign shape and a numeral, else the name as it is. Readers that take
  /// the name as a callsign go through this, so the switch breaks nobody.
  static String lxmfCallOf(String? name) {
    final s = (name ?? '').trim();
    if (s.isEmpty) return '';
    final sp = s.lastIndexOf(RegExp(r'\s'));
    if (sp < 0) return s;
    final last = s.substring(sp + 1);
    return xprsIsCallsignShaped(last) && last.contains(RegExp(r'[0-9]'))
        ? xprsNormaliseCallsign(last)
        : s;
  }

  /// The callsign an observed node's key implies (section 3.1: in XPRS the
  /// callsign is npub-derived). Shared with [_nodeJson], which shows the same
  /// name -- a node must not be findable under a name it is not displayed by.
  static String _derivedCallsign(String? nostrPubHex) {
    final pub = nostrPubHex;
    if (pub == null || pub.length != 64) return '';
    try {
      return 'X1${NostrCrypto.deriveCallsign(pub)}';
    } catch (_) {
      return '';
    }
  }

  /// The callsign to show for a node: the one it ANNOUNCED when that name is
  /// arithmetically its own, else the `X1`+4 we can derive ourselves.
  ///
  /// Spec section 3: a callsign is `X1`/`X3`/`X4`/`X5` plus two to five
  /// characters of the holder's key, and BOTH halves are the holder's choice --
  /// `X1` a person, `X3` a station, and the length "the holder's own choice,
  /// and four is the default". This used to derive `X1`+4 unconditionally and
  /// let it OVERRIDE the announcement, so a station calling itself `X3ARK`
  /// appeared to the whole mesh as `X1ARKL`: a second name for one device,
  /// invented by the observer.
  ///
  /// Believing the announcement costs nothing here because it is CHECKED, not
  /// trusted: [NostrCrypto.callsignMatchesKey] re-derives the body from this
  /// node's own key at the announced length, so a node can pick its prefix and
  /// its length but can never wear a name its key cannot produce.
  ///
  /// An issued callsign (`CT1ABC`, section 6.4.2) has no arithmetic relation to
  /// any key, so it cannot pass that test. It has a SECOND proof instead, and
  /// section 3.0.1 says which one: "What makes a callsign canonical is the
  /// identity announcement that declares it (section 15.6), which is signed."
  ///
  /// So a licensed callsign is believed when, and only when, we hold the
  /// binding a verified `t:identity` gave us. [_callPub] is written from
  /// `XprsIngest.onIdentity`, which `_bindIdentity` reaches only after the
  /// packet's self-signature verified against the `k:` it carried. The
  /// announcement is therefore still CHECKED, exactly as this function has
  /// always promised; what changed is that there are now two ways to earn it.
  ///
  /// Without this, a licensed peer announcing `CT1ABC` was silently renamed to
  /// the `X1`+4 its key derives, in [_nodeJson] and on the whole graph: the
  /// same "a second name for one device, invented by the observer" defect this
  /// function was written to end, just for the other kind of callsign.
  ///
  /// First speaker wins, because [recordCallsignPubkey] is called with
  /// `onlyIfUnknown: true`. Section 6.4.2 is explicit that "a second station
  /// can announce the same callsign with a different key, and both
  /// announcements will verify", so this is **a record this node keeps, and
  /// never a verdict it transmits**. Nothing here goes on the wire.
  static String _callsignFor(String? nostrPubHex, String announced) {
    final pub = nostrPubHex;
    final a = announced.trim().toUpperCase();
    if (a.isEmpty || pub == null || pub.length != 64) {
      return _derivedCallsign(pub);
    }
    final memo = _nameMemo['$pub|$a'];
    if (memo != null) return memo;
    final name = _believeName(a, pub) ? a : _derivedCallsign(pub);
    if (_nameMemo.length >= 256) _nameMemo.remove(_nameMemo.keys.first);
    _nameMemo['$pub|$a'] = name;
    return name;
  }

  /// Are we entitled to call this key by this name? The two proofs.
  static bool _believeName(String a, String pub) {
    // 1. Arithmetic (section 3): the name IS a function of the key, at
    //    whatever length its holder chose.
    if (NostrCrypto.callsignMatchesKey(a, pub)) return true;
    // 2. A signed identity announcement (sections 3.0.1 and 6.4.2), which is
    //    the only proof an issued callsign can offer. Bare form too, because
    //    a station announcing `CT1ABC-9` is the person `CT1ABC` (3.1).
    final held = instance._callPub;
    if (held[a] == pub) return true;
    final bare = NostrCrypto.bareCallsign(a);
    return bare.isNotEmpty && held[bare] == pub;
  }

  /// Test seam for the two proofs: arithmetic, and a verified `t:identity`.
  @visibleForTesting
  static String debugCallsignFor(String? pubHex, String announced) =>
      _callsignFor(pubHex, announced);

  /// Test seam: the memo below outlives a test's expectations otherwise.
  @visibleForTesting
  static void debugClearNameMemo() => _nameMemo.clear();

  /// Test seam: take a validated announce as one arriving on [via] is taken
  /// (the observed nodes, the callsign map, the relay directory).
  @visibleForTesting
  Future<void> debugObserveAnnounce(RnsAnnounce ann, {String via = 'tcp:hub'}) =>
      _onValidatedAnnounce(ann, 1, via);

  /// `'<pub>|<announced>'` to the name we settled on.
  ///
  /// [_callsignFor] runs per node per graph build, from [_nodeJson] and from
  /// three places on the graph, and both of its answers cost real work: a
  /// bech32 encode for the derived name (docs/architecture.md: never derive a
  /// callsign from a key per packet) and a map lookup for the binding.
  /// Bounded and drop-first, the shape XprsIngest._derived already uses.
  static final Map<String, String> _nameMemo = {};

  /// Protocol wires refused at the inbox door, for the diagnostics.
  int inboxRefusedProtocol = 0;

  /// THE ONE DOOR INTO WHAT A PERSON READS.
  ///
  /// Everything the chat shows arrives in `_lxmfInbox`: a message delivered
  /// over Reticulum, and a message the courier carried over the radio. The
  /// rule that PROTOCOL NEVER REACHES A PERSON therefore belongs here, on the
  /// door, once.
  ///
  /// It was enforced at five different call sites instead — each at the end of
  /// a different path, each with its own slightly different test — and every
  /// one of them was a separate bug: one asked "can I recover this wire?"
  /// instead of "is this a wire?", one wanted `t:` first, one wanted `t:` AND
  /// `f:` and so missed every fragment. A caller that forgets the rule cannot
  /// break it from here, and there is one place to correct when the rule is
  /// wrong.
  bool _admitToInbox(Map<String, dynamic> row) {
    final content = (row['content'] ?? '').toString();
    if (content.isEmpty) return false;
    if (xprsLooksLikeWire(content)) {
      inboxRefusedProtocol++;
      return false;
    }
    // The last [_inboxMax] admitted, for /api/rns/status and debugging only.
    // Nothing reads it any more (`hal_lxmf_recv`, which drained it, is gone):
    // it was unbounded and kept every message's words for the life of the
    // process (audit 2026-11-04, docs/performance.md 8.18).
    _lxmfInbox.add(row);
    if (_lxmfInbox.length > _inboxMax) {
      _lxmfInbox.removeRange(0, _lxmfInbox.length - _inboxMax);
    }

    // AND PUBLISH IT, ADDRESSED. This is the delivery: the core picks the
    // topic and the broker hands it only to the engines that subscribed.
    //
    // The bus is the replacement: the core picks the topic, the broker fans
    // it out to the engines that asked for that topic and wakes them, and a
    // wapp that did not subscribe is not told. That is what makes installing
    // somebody else's wapp safe.
    final title = (row['title'] ?? '').toString();
    // Delivery must never be able to refuse admission: the message is in the
    // inbox by the line above, and a subscriber that throws is a delivery
    // problem, not a reason to lose it.
    try {
      WappDelivery.instance.deliverMessage(
        from: (row['from'] ?? '').toString(),
        content: (row['content'] ?? '').toString(),
        title: title,
        ts: row['ts'],
        id: (row['id'] ?? '').toString(),
        call: (row['call'] ?? '').toString(),
        sig: (row['sig'] ?? '').toString(),
      );
    } catch (e) {
      LogService.instance.add('Delivery: publish failed, message kept: $e');
    }
    return true;
  }

  /// Other Reticulum devices ALIVE right now — NOT our XPRS devices and
  /// NOT hubs/relayers. Gated like [graphSnapshot]'s isFresh: a hub dumps its
  /// cached announce table at us on connect and stamps hundreds of long-dead
  /// nodes "heard just now", so being recent is not enough — a generic remote
  /// node must re-announce over a span to count as online. LAN neighbours are
  /// never flood ghosts and count immediately. Newest-heard first.
/// Callsigns this node has learned from Reticulum ANNOUNCES and can address,
  /// freshest first.
  ///
  /// Not [observedDevices]: that one answers "what should the mesh screen
  /// draw", so it hides anything without a re-announce span, anything a hub
  /// relays for, and anything whose announcement did not advertise a service.
  /// This answers a different question -- "who could I send a directed packet
  /// to right now" -- and the two must not share a filter. Measured on the
  /// bench: a phone whose XPRS device list showed exactly one entry resolved
  /// `X3ARK` to an LXMF destination two hops away through a public hub in the
  /// same second, because the address was known all along and only the display
  /// rule had rejected it.
  ///
  /// The callsign is the point (section 3): `X3` is a station, relay or
  /// unattended equipment, so a caller looking for an archiver to ask needs
  /// nothing more than this list and a prefix test.
  /// [prefix] filters BEFORE the list is built and sorted. The caller wants
  /// stations (section 3's `X3`), and this runs on a poll: building every name
  /// the node has ever heard, sorting it, and discarding all but a handful is
  /// work paid once a minute for one answer.
  /// The archivers the relay directory knows (their relay announcement, on
  /// its own destination or riding the chat announce) that are stations and
  /// announced a callsign, freshest first: who a station with nobody in
  /// earshot can lean on (XPRS.md 12.3), found through the transport with
  /// nothing configured. Stations only (X3, or a licence): the relay role follows
  /// capacity, so a person's phone charging on Wi-Fi announces itself an
  /// archiver under its X1 (one of two on the public hub, 2026-11-21), and
  /// mail left with it is in a pocket tomorrow.
  List<({String callsign, int lastSeenMs, int uptimeS})> announcedArchivers(
      {int max = 16}) {
    final rows = <({String callsign, int lastSeenMs, int uptimeS})>[];
    final seen = <String>{};
    for (final e in _relayDir.archivers()) {
      final call = _observed[e.idHex]?.bareCall ?? '';
      if (call.isEmpty || xprsKindOf(call) != XprsKind.station) continue;
      if (!seen.add(call)) continue;
      rows.add((
        callsign: call,
        lastSeenMs: e.lastSeenMs,
        uptimeS: e.announcement.uptimeSeconds,
      ));
      if (rows.length >= max) break;
    }
    return rows;
  }

  List<String> announcedCallsigns({int max = 32, String prefix = ''}) {
    final rows = <MapEntry<String, int>>[];
    final seen = <String>{};
    for (final n in _observed.values) {
      // BOTH names, exactly as lxmfDestForCallsign matches on both. Reading
      // only `callsign` here was the difference between a peer this node can
      // demonstrably address -- whois resolved X3ARK to a destination two hops
      // away -- and a peer it never listed, because the name had arrived on
      // the other field. The spec warns about precisely this: a resolver must
      // read every name the transport offers, and the two directions grow
      // apart when they are written separately (12.12.2).
      for (final raw in [n.callsign ?? '', n.lxmfCall]) {
        final call = _bareUpper(raw);
        if (call.isEmpty) continue;
        if (prefix.isNotEmpty && !call.startsWith(prefix)) continue;
        if (!seen.add(call)) continue;
        rows.add(MapEntry(call, n.lastSeenMs));
      }
    }
    rows.sort((a, b) => b.value.compareTo(a.value));
    return [for (final e in rows.take(max)) e.key];
  }

    List<Map<String, dynamic>> observedDevices() {
    sweepObserved();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    bool alive(_ObservedNode n) {
      if (nowMs - n.lastSeenMs > _onlineWindowMs) return false; // gone quiet
      if (n.via == 'lan') return true; // our LAN — real
      return n.heardCount >= 2 &&
          n.lastSeenMs - n.firstHeardMs >= _reannounceMinSpanMs;
    }

    final relayByHex = <String, RelayEntry>{};
    for (final e in _relayDir.entries()) {
      relayByHex[e.idHex] = e;
    }
    // Hubs = identities that relay for some recently-heard node.
    final hubIds = <String>{};
    for (final n in _observed.values) {
      if (nowMs - n.lastSeenMs > _onlineWindowMs) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) hubIds.add(r);
    }
    final out = <Map<String, dynamic>>[];
    for (final n in _observed.values) {
      if (!alive(n)) continue; // live now, not a connect-flood ghost
      if (hubIds.contains(n.identityHex)) continue; // it's a hub
      if (_announcesXprsService(n)) continue; // XPRS → its own list
      out.add(_nodeJson(n, 'leaf', relayByHex));
    }
    out.sort(
      (a, b) => ((b['meta'] as Map)['lastSeen'] as int).compareTo(
        (a['meta'] as Map)['lastSeen'] as int,
      ),
    );
    return out;
  }

  /// A snapshot of the observed network as a {nodes,edges} graph for the wapp's
  /// webview. Topology is hub-centric: [self] in the centre, identified transport
  /// nodes (the relayers other nodes are reached through) as hubs, and the
  /// remaining nodes as leaves clustered under their relayer (or direct neighbours
  /// of self). [service] filters to nodes announcing that service; [xprsOnly]
  /// hides generic Reticulum nodes; [search] matches callsign/identity/service.
  /// [localOnly] answers a different question from the rest: not "what is the
  /// network" but "who is in the room" — every node heard on something other
  /// than the internet, XPRS or not, newest first, capped at [limit]. The
  /// Chat wapp's nearby list is built from exactly this, so the list and the
  /// graph can never disagree about who is local.
  /// [includeXprs] merges the XPRS stations this device has heard over the
  /// air (XprsMonitor) into the same picture, as `kind:"xprs"` nodes edged to
  /// self — the Mesh wapp's view of the whole street. Off by default so the
  /// `localOnly` consumers (the Chat wapp's nearby list) are unchanged.
  /// Which gateways brought each node of another network in today
  /// (XprsArchive.broughtBy), read at most twice a minute: the graph asks
  /// every two seconds while it is open.
  Map<String, List<String>> _broughtToday(int nowMs) {
    if (nowMs - _broughtAt > 30000 ||
        nowMs < _broughtAt ||
        !identical(_broughtFrom, graphBroughtBy)) {
      _broughtAt = nowMs;
      _broughtFrom = graphBroughtBy;
      _brought = graphBroughtBy(nowMs - 86400000);
    }
    return _brought;
  }

  Object? _broughtFrom;

  Map<String, List<String>> _brought = const {};
  int _broughtAt = 0;

  /// The archive's answer to "who brought whom in", replaced by a test.
  static Map<String, List<String>> Function(int sinceMs) graphBroughtBy =
      (since) => XprsArchive.instance.broughtBy(since);

  Map<String, dynamic> graphSnapshot({
    String? service,
    bool xprsOnly = false,
    String? search,
    bool localOnly = false,
    int limit = 0,
    bool includeXprs = false,
    String? role,
  }) {
    sweepObserved();
    final q = (search ?? '').trim().toLowerCase();
    // What a node is FOR: 'super' (an always-on archiver, XPRS.md 12.9.4),
    // 'archive' (an archiver that is not a super -- the two buckets are
    // disjoint, or neither answers a question), 'normal' (neither), null for
    // any. Hubs are exempt: they are emitted before this filter runs, because
    // a role filter asks which of these CLAIMS to be a super and a gateway
    // claims nothing -- it is the wire the stations hang off.
    //
    // The operator's named list is the only honest bridge to the internet
    // lane: an archiver reached solely over the internet is never heard on a
    // radio, so it has no beacon and no `serve:` list to read (the same fact
    // XprsCatchup records). Computed once, outside both filter sites.
    final namedAlwaysOn = <String>{
      for (final c
          in PreferencesService.instanceSync?.xprsNamedArchivers ??
              const <String>[])
        _bareUpper(c),
    }..remove('');
    // Relay roles, keyed by identity hex, joined in for meta.role/caps.
    final relayByHex = <String, RelayEntry>{};
    for (final e in _relayDir.entries()) {
      relayByHex[e.idHex] = e;
    }
    // A XPRS device carries a XPRS service (chat/relay/wapp/files/dht) —
    // our own network. LXMF and NomadNet ('node') services are NOT xprs.
    bool isXPRS(_ObservedNode n) => _announcesXprsService(n);

    // Which observed nodes to show. A recent lastSeen alone isn't enough: linking
    // a hub floods its cached announce table at us, so every long-dead node it
    // ever heard gets stamped "now" ONCE. Those connect-flood ghosts (generic,
    // remote, heard once and then silent) must stay hidden.
    //
    // BUT the strict "re-announced ≥2× spread over 25s" test also hid the user's
    // OWN devices: a LAN peer's announce often arrives twice within a few ms (two
    // interfaces), so its heardCount is 2 but the spread is ~0 — and a xprs
    // node we just heard shouldn't need a full re-announce cycle to appear. So we
    // trust the two categories that are never flood ghosts — LAN peers and
    // XPRS devices — as soon as they're heard, and keep the strict spread gate
    // only for generic remote nodes (to filter the flood).
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // ONE rule (see _isFreshNode). This used to wave XPRS devices through on
    // a single announce, which meant every stale XPRS announce a hub replayed
    // from its cache counted as a live device.
    bool isFresh(_ObservedNode n) => _isFreshNode(n, nowMs);

    // Hub set = every identity that is a relayer for some node reachable now.
    final hubIds = <String>{};
    for (final n in _observed.values) {
      if (!isFresh(n)) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) hubIds.add(r);
    }

    // THE DEVICES, NAMED. Built once and consulted by identity and by
    // callsign, so a node carries its verdict rather than the widget guessing
    // one from the label (`xprs_presence.dart`).
    //
    // And only who counts (XprsActivity, 2026-12-31): a device that said
    // something in the last 24 h or is heard now. An announce alone named 340
    // people on a phone whose day held 89, and the graph drew and counted
    // them all while the list beside it said 207. "Who is in the room"
    // (localOnly) is another question and keeps everybody it hears.
    final act = localOnly ? null : XprsActivity.now();
    final activeCalls = <String>{
      if (act != null)
        for (final r in act.day)
          if (r.isXprs) _bareUpper(r.call),
    };
    final present = act == null
        ? xprsPresence(nowMs: nowMs)
        : [
            for (final d in xprsPresence(nowMs: nowMs))
              if (activeCalls.contains(_bareUpper(d.callsign))) d,
          ];
    final deviceById = <String, XprsDevice>{
      for (final d in present)
        if (d.identityHex.isNotEmpty) d.identityHex: d,
    };
    final deviceByCall = <String, XprsDevice>{
      for (final d in present) d.callsign: d,
    };

    bool matchesFilters(_ObservedNode n) {
      // `xprsOnly` now means what the Mesh screen always meant by it: OUR
      // devices. It used to mean "announces a service that is not LXMF", which
      // let every nameless destination on one of our own service hashes
      // through — and the screen then offered it a Follow and a Chat button.
      //
      // Gated on the flag rather than applied unconditionally because the
      // chat "who is nearby" list shares this call with `localOnly` and must
      // keep seeing a NomadNet box on the same LAN: it IS in the room.
      if (xprsOnly && !deviceById.containsKey(n.identityHex)) return false;
      if (service != null &&
          service.isNotEmpty &&
          !n.services.contains(service)) {
        return false;
      }
      if (role != null) {
        // This lane has NO super concept to read. RelayCap.archive (bit 3,
        // _capNames) is a NOSTR relay capability and RelayAnnouncement.wide
        // means something else again -- neither is section 12.9.4. So here a
        // node is a super only because the operator SAID so, and
        // `n.services.contains('super')` is deliberately absent: it can never
        // be true, and writing it would look like coverage this lane does not
        // have.
        //
        // Matched on all three handles for the same reason lxmfDestForCallsign
        // does: an internet-only super shows up as an LXMF node whose announce
        // text may be a display name rather than a callsign.
        final isAlwaysOn = namedAlwaysOn.contains(n.bareCall) ||
            namedAlwaysOn.contains(n.bareLxmf) ||
            namedAlwaysOn.contains(_bareUpper(_derivedCallsign(n.nostrPubHex)));
        final isArch = !isAlwaysOn && _relayArchives(relayByHex[n.identityHex]);
        if (!_roleMatches(role, isAlwaysOn: isAlwaysOn, isArchiver: isArch)) {
          return false;
        }
      }
      if (q.isNotEmpty) {
        // Searchable handles: callsign, identity hash, services, the LXMF
        // display name ("FixedComp") AND the LXMF delivery address — the two
        // things a NomadNet user actually knows about a peer.
        final hay =
            '${n.callsign ?? ''} ${n.identityHex} ${n.services.join(' ')} '
                    '${n.lxmfName ?? ''} '
                    '${n.services.contains('lxmf') ? _lxmfDestHexForPub(n.publicKeyHex) : ''}'
                .toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }

    final nodes = <Map<String, dynamic>>[];
    final edges = <Map<String, dynamic>>[];
    final emitted = <String>{};
    final childCount = <String, int>{};

    String shortHex(String h) => _shortHex(h);
    Map<String, dynamic> nodeJson(_ObservedNode n, String kind) =>
        _nodeJson(n, kind, relayByHex,
            // A hub is infrastructure and never one of ours, so it is never
            // handed a verdict (12.8's "a gateway claims nothing").
            device: kind == 'hub' ? null : deviceById[n.identityHex]);

    void emit(_ObservedNode n, String kind) {
      if (emitted.add(n.identityHex)) nodes.add(nodeJson(n, kind));
    }

    // Self node (centre).
    nodes.add({
      'id': identityHex ?? 'self',
      'label': _announceText.isNotEmpty ? _announceText : 'this node',
      'kind': 'self',
      'services': const [],
      'xprs': true,
      'hops': 0,
      'via': '',
      'relayer': '',
      'meta': {
        'callsign': _announceText,
        'pubkey': '',
        'role': '',
        'caps': const [],
        'capacity': 0,
        'firstSeen': 0,
        'lastSeen': DateTime.now().millisecondsSinceEpoch,
      },
    });
    emitted.add(identityHex ?? 'self');

    // Pass 1: emit hubs (the structure) + count the XPRS devices behind each.
    //
    // It used to count every fresh child, so a hub wore a badge of 119 —
    // strangers' Reticulum destinations, none of them running this software,
    // on a screen whose entire subject is who does. What a reader wants from a
    // hub is "how many of MY people are behind it", which is usually nought,
    // one or two.
    // From the list above: made three times per snapshot, it was most of what
    // a redraw of the Mesh page cost (stall gate, 2026-12-28).
    final xprsIdentities = <String>{
      for (final d in present)
        if (d.identityHex.isNotEmpty) d.identityHex,
    };
    for (final n in _observed.values) {
      if (!isFresh(n)) continue;
      if (!xprsIdentities.contains(n.identityHex)) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) childCount[r] = (childCount[r] ?? 0) + 1;
    }
    for (final hubId in hubIds) {
      final hub = _observed[hubId];
      if (hub != null) {
        emit(hub, 'hub');
      } else {
        // Relayer we route through but never heard announce directly — synth.
        nodes.add({
          'id': hubId,
          'label': 'hub ${shortHex(hubId)}',
          'kind': 'hub',
          'services': const [],
          'xprs': false,
          'hops': 1,
          'via': '',
          'relayer': '',
          'meta': {
            'callsign': '',
            'pubkey': '',
            'role': '',
            'caps': const [],
            'capacity': 0,
            'firstSeen': 0,
            'lastSeen': 0,
          },
        });
        emitted.add(hubId);
      }
      edges.add({'from': identityHex ?? 'self', 'to': hubId, 'kind': 'uplink'});
    }
    // Annotate hub child counts (the "≈N heard (sample)" badge).
    for (final node in nodes) {
      if (node['kind'] == 'hub') {
        (node['meta'] as Map)['children'] = childCount[node['id']] ?? 0;
      }
    }

    // Pass 2: emit the reachable-now leaves / direct neighbours and their edges.
    for (final n in _observed.values) {
      if (hubIds.contains(n.identityHex)) continue; // already a hub
      if (!isFresh(n)) continue; // gone quiet — keep it off the canvas
      if (!matchesFilters(n)) continue;
      final r = n.relayerHex;
      if (r != null && r.isNotEmpty) {
        emit(n, 'leaf');
        edges.add({'from': r, 'to': n.identityHex, 'kind': 'relay'});
      } else {
        emit(n, 'leaf');
        edges.add({
          'from': identityHex ?? 'self',
          'to': n.identityHex,
          'kind': 'direct',
        });
      }
    }

    // XPRS stations heard over the air (docs/XPRS.md §10.6), as nodes edged
    // directly to self — they were heard HERE, that IS the topology. Skipped
    // when a station's callsign already labels an RNS node (one device, two
    // protocols); the dongle may still appear twice when its RNS announce
    // label ("tdongle-s3") differs from its XPRS callsign ("X3JS7Y") — two
    // identities on the wire, honestly shown. `xprsOnly` keeps them (an XPRS
    // station is xprs-speaking by definition).
    //
    // A `service:` filter used to hide every one of them, on the reasoning that
    // a beacon announces no services. It does now: `t:service serve:archive`
    // (§24) is exactly how an archiver says what it is, so these stations are
    // filtered on what they claim like anything else.
    if (includeXprs && !localOnly) {
      final mon = XprsMonitor.instance..sweep();
      final knownCalls = <String>{
        for (final node in nodes)
          (((node['meta'] as Map?)?['callsign'] as String?) ?? '')
              .toUpperCase(),
      }..remove('');
      // THE WAY TO EACH, not a line from here to everybody (2027-01-01). A
      // station heard first-hand on a local bearer is a neighbour, with a
      // line per bearer. One heard only through another station hangs from
      // that station. A node of a radio network hangs from every gateway
      // that brought it in. One whose way is not known says so.
      final mine = <String>{
        for (final c in XprsActivity.me()) _bareUpper(c),
      }..remove('');
      bool isMine(String c) =>
          mine.contains(c) || DeviceIdentity.instance.isDevice(c);
      final monByCall = <String, XprsStation>{
        for (final st in mon.stations.values) _bareUpper(st.callsign): st,
      };
      // Bare callsign of the station each node hangs from, resolved to a
      // node below: the station may be drawn after whoever hangs from it.
      final hangs = <Map<String, dynamic>, List<String>>{};
      ({List<String> links, String through}) wayTo(XprsStation? st) {
        if (st == null) return (links: const <String>[], through: '');
        final links = [
          for (final b in st.bearersFirstHand(
              nowMs, XprsMonitor.staleAfter.inMilliseconds))
            if (b != 'rns') b,
        ];
        if (links.isNotEmpty) return (links: links, through: '');
        final v = _bareUpper(st.lastVia);
        return (
          links: const <String>[],
          through: v.isEmpty || isMine(v) ? '' : v,
        );
      }

      for (final s in mon.stations.values) {
        if (service != null &&
            service.isNotEmpty &&
            !s.services.contains(service)) {
          continue;
        }
        final call = s.callsign.toUpperCase();
        // Only who counts, as for the announced devices above. The monitor
        // keeps an entry for every author a packet of whom came by, a
        // replay and a node a gateway brought in among them: a Meshtastic
        // node was drawn here as an XPRS station, beside its own dot below,
        // and the graph said 45 people where the list said 29 (2027-01-01).
        if (act != null && !activeCalls.contains(_bareUpper(call))) continue;
        // The lane where the role filter is REAL: `serve:archive` (24) reaches
        // us here as a word on the air, and 12.9.4's qualities -- deep or long
        // awake, and addressable -- say whether it is one to lean on. The
        // operator's list still counts, for the archiver reachable only over
        // the internet that no radio ever hears.
        final isAlwaysOn = xprsLooksAlwaysOn(
          // Bare: the operator writes down a station, not one of its devices,
          // and `X3WWAJ-2` is the same station as `X3WWAJ` (3.1).
          callsign: _bareUpper(call),
          services: s.services,
          bearer: s.bearer,
          count: s.count ?? 0,
          uptimeSeconds: xprsUptimeSeconds(s.uptime),
          named: namedAlwaysOn,
        );
        // Disjoint on purpose: an always-on archiver also announces `archive`,
        // so an "Archivers" bucket that held it too would answer no question
        // the other bucket had not already answered.
        final isArch = !isAlwaysOn && s.services.contains('archive');
        if (role != null &&
            !_roleMatches(role, isAlwaysOn: isAlwaysOn, isArchiver: isArch)) {
          continue;
        }
        if (knownCalls.contains(call)) continue;
        if (q.isNotEmpty && !call.toLowerCase().contains(q)) continue;
        final id = 'xprs:$call';
        final verdict = deviceByCall[call];
        final way = wayTo(s);
        final node = <String, dynamic>{
          'id': id,
          'label': call,
          'kind': 'xprs',
          'class': verdict?.kindWord ?? '',
          'mobility': verdict == null
              ? ''
              : verdict.kind == XprsKind.station
                  ? (verdict.fixed ? 'fixed' : 'movable')
                  : '',
          'services': s.services,
          'xprs': true,
          'hops': way.through.isEmpty ? 1 : s.lastHops + 1,
          // The bearer doubles as the via tag, so the scene colours the orb
          // by the network it was actually heard on (ble/lan/lora).
          'via': way.links.isNotEmpty ? way.links.first : s.bearer,
          'relayer': '',
          'meta': {
            'callsign': call,
            // The local bearers it is heard on first-hand: a line each.
            if (way.links.isNotEmpty) 'links': way.links,
            // Heard neither first-hand nor through a named station.
            if (way.links.isEmpty && way.through.isEmpty) 'path': 'unknown',
            'pubkey': npubForCallsign(call) ?? '',
            // The one word the panel reads as a role, and the whole
            // difference between a station worth asking for history and a
            // phone that walked past.
            //
            // The word on the wire is `archive` (section 24), not `index`:
            // section 24 folds keeping a spool, answering cmd:history and
            // holding mail into that single claim, and section 36 calls the
            // station doing it an archiver. This read `contains('index')`,
            // which xprsServices can never return because `index` is not in
            // kXprsServices -- so the role was unreachable and every archiver
            // on the air rendered as an ordinary station.
            // Shown as words in the mesh view: the machine is an archive
            // (2026-12-19), the person running it may be an archiver.
            'role': isAlwaysOn
                ? 'always-on archive'
                : s.services.contains('archive')
                    ? 'archive'
                    : '',
            'caps': const <String>[],
            'capacity': 0,
            'firstSeen': s.firstMs,
            'lastSeen': s.lastMs,
            'bearer': s.bearer,
            // EVERY way this station is reachable right now, not just the one
            // its last packet came in on. A dongle on BLE5 and ESP-NOW, or a
            // phone on the LAN that is also advertising, is reachable several
            // ways at once and the panel says so.
            // Every lane, including Reticulum: a station on the LAN that we
            // also hold a path to is reachable both ways, and the panel that
            // says "REACHABLE OVER" should name both.
            'bearers': verdict?.bearers ??
                s.bearersFresh(DateTime.now().millisecondsSinceEpoch,
                    XprsMonitor.staleAfter.inMilliseconds),
            'reachable': verdict?.reachable ?? true,
            'evidence': verdict?.evidence.name ?? 'air',
            'rssi': s.rssi,
            'packets': s.packets,
            // Whatever it last measured -- temperature, battery, what powers
            // it. Text as sent, unit included (section 4.4).
            if (s.readings.isNotEmpty) 'readings': s.readings,
            // What its signatures turned out to be (§9.1), as judged by the
            // spool. Absent when nothing of its has been judged yet, which is
            // not the same as unsigned.
            if (s.sigHeadline != null) 'sig': s.sigHeadline!.name,
            if (s.sigForged > 0) 'sigForged': s.sigForged,
            if (s.sigVerified > 0) 'sigVerified': s.sigVerified,
            // What it archives (§12.9) and who it says it hears (§10.6.3).
            if (s.count != null) 'count': s.count,
            if (s.hears.isNotEmpty) 'hears': s.hears,
            if (s.peers != null) 'peers': s.peers,
            if (s.mail != null) 'mail': s.mail,
            if (s.uptime != null) 'uptime': s.uptime,
            if (s.lifetime != null) 'lifetime': s.lifetime,
          },
        };
        nodes.add(node);
        if (way.through.isNotEmpty) hangs[node] = [way.through];
      }
      // Whoever a gateway brought in from a network on the air (Meshtastic,
      // MeshCore, APRS: XprsNetworkRules.inReach), as the day holds them.
      // They are reached by radio through a gateway, so they stand with the
      // radio lanes. A network behind an account (Telegram) is not drawn.
      if (act != null && (service == null || service.isEmpty) && role == null) {
        final brought = _broughtToday(nowMs);
        for (final r in act.day) {
          if (r.isXprs || !r.inReach) continue;
          final call = r.call.toUpperCase();
          if (q.isNotEmpty && !call.toLowerCase().contains(q)) continue;
          final id = 'net:${r.net}:$call';
          // Every gateway that brought it in today, the one of the newest
          // packet heard first. Our own radio is a gateway too: then the
          // node is heard here.
          final gateways = <String>[];
          var heardHere = false;
          void gateway(String g) {
            final b = _bareUpper(g);
            if (b.isEmpty) return;
            if (isMine(b)) {
              heardHere = true;
            } else if (!gateways.contains(b)) {
              gateways.add(b);
            }
          }

          final live = monByCall[_bareUpper(call)]?.lastViaPath;
          if (live != null && live.isNotEmpty) gateway(live.first);
          for (final g in brought[call] ?? const <String>[]) {
            gateway(g);
          }
          final node = <String, dynamic>{
            'id': id,
            'label': call,
            'kind': 'xprs',
            'class': 'user',
            'mobility': '',
            'services': const <String>[],
            'xprs': false,
            'hops': 1,
            'via': 'radio',
            'relayer': '',
            'meta': {
              'callsign': call,
              'pubkey': '',
              'role': xprsNetworkRules(r.net).name,
              'net': r.net,
              'caps': const <String>[],
              'capacity': 0,
              'firstSeen': r.tsMs,
              'lastSeen': r.tsMs,
              'reachable': r.online,
              if (gateways.isNotEmpty) 'gateways': gateways,
              if (gateways.isEmpty && !heardHere) 'path': 'unknown',
            },
          };
          nodes.add(node);
          if (gateways.isNotEmpty && !heardHere) hangs[node] = gateways;
        }
      }

      // Resolve who each hangs from to a node. A station that carried
      // somebody and is not drawn yet is drawn for that: it is the way.
      if (hangs.isNotEmpty) {
        final idOfCall = <String, String>{};
        for (final n in nodes) {
          if (n['kind'] == 'self') continue;
          final c = _bareUpper(
              (((n['meta'] as Map?)?['callsign'] as String?) ?? ''));
          if (c.isNotEmpty) idOfCall.putIfAbsent(c, () => n['id'] as String);
        }
        final pending = hangs.entries.toList();
        // A carrier drawn for the purpose may itself hang from a third:
        // bounded, a path is at most nine stations long (XPRS.md 13).
        for (var i = 0; i < pending.length && i < 20000; i++) {
          final node = pending[i].key;
          final ids = <String>[];
          for (final c in pending[i].value) {
            var id = idOfCall[c];
            if (id == null) {
              final st = monByCall[c];
              final way = wayTo(st);
              id = 'xprs:$c';
              idOfCall[c] = id;
              final carrier = <String, dynamic>{
                'id': id,
                'label': c,
                'kind': 'xprs',
                'class': deviceByCall[c]?.kindWord ?? 'station',
                'mobility': '',
                'services': st?.services ?? const <String>[],
                'xprs': true,
                'hops': 1,
                'via': way.links.isNotEmpty ? way.links.first : (st?.bearer ?? 'rns'),
                'relayer': '',
                'meta': {
                  'callsign': c,
                  'pubkey': npubForCallsign(c) ?? '',
                  'role': '',
                  'caps': const <String>[],
                  'capacity': 0,
                  'firstSeen': st?.firstMs ?? 0,
                  'lastSeen': st?.lastMs ?? 0,
                  'reachable': deviceByCall[c]?.reachable ?? false,
                  if (way.links.isNotEmpty) 'links': way.links,
                  if (way.links.isEmpty && way.through.isEmpty)
                    'path': 'unknown',
                },
              };
              nodes.add(carrier);
              if (way.through.isNotEmpty && way.through != c) {
                pending.add(MapEntry(carrier, [way.through]));
              }
            }
            if (id != node['id'] && !ids.contains(id)) ids.add(id);
          }
          if (ids.isEmpty) continue;
          node['relayer'] = ids.first;
          (node['meta'] as Map)['relayers'] = ids;
          for (final id in ids) {
            edges.add({'from': id, 'to': node['id'], 'kind': 'relay'});
          }
        }
      }
      // A line from here only to who is heard here, one per bearer.
      final here = identityHex ?? 'self';
      for (final n in nodes) {
        final k = n['kind'];
        if (k != 'xprs' || (n['relayer'] as String).isNotEmpty) continue;
        final meta = n['meta'] as Map;
        if (meta['path'] == 'unknown') continue;
        edges.add({
          'from': here,
          'to': n['id'],
          'kind': 'xprs',
          if (meta['links'] != null) 'bearers': meta['links'],
        });
      }
    }

    // Headline counts for the wapp: devices reachable right now (the same fresh
    // set the canvas shows) and how many of those accept LXMF. Deliberately
    // UNFILTERED so the search/service/XPRS chips don't shrink them.
    var online = 0;
    var lxmfReachable = 0; // online peers that announced an LXMF delivery dest
    var xprsReachable = 0; // online peers running XPRS software
    for (final n in _observed.values) {
      if (isFresh(n)) {
        online++;
        if (n.services.contains('lxmf')) lxmfReachable++;
        if (isXPRS(n)) xprsReachable++;
      }
    }

    if (localOnly) {
      // "Who is in the room": local nodes only, newest first, capped — and NO
      // trailing objects after nodes[], so a wasm caller walking the JSON with
      // a flat parser cannot wander into edges/stats.
      final local = <Map<String, dynamic>>[
        for (final node in nodes)
          if ((node['meta'] as Map?)?['local'] == true &&
              node['kind'] != 'self')
            node,
      ]..sort((a, b) {
          final an = ((a['meta'] as Map?)?['lastSeen'] as int?) ?? 0;
          final bn = ((b['meta'] as Map?)?['lastSeen'] as int?) ?? 0;
          return bn.compareTo(an);
        });
      return {
        'nodes': limit > 0 && local.length > limit
            ? local.sublist(0, limit)
            : local,
        'edges': const <Map<String, dynamic>>[],
        'localOnly': true,
        'observed': _observed.length,
      };
    }

    // THE VERDICT, COUNTED ONCE. Every surface that shows "how many devices"
    // reads this rather than counting the canvas: the three that counted for
    // themselves disagreed, and one of them said 715.
    //
    // `seen` is everything named; `reachable` is what can be addressed right
    // now. Both are answers about the same population, which is what lets the
    // header say "2 of 3" honestly.
    Map<String, int> tally(bool Function(XprsDevice) pick) {
      final rows = present.where(pick);
      return {
        'seen': rows.length,
        'reachable': rows.where((d) => d.reachable).length,
      };
    }

    return {
      'nodes': nodes,
      'edges': edges,
      'sample': true, // honest: this is what we heard, not a full roster
      'observed': _observed.length,
      'online': online,
      'lxmfReachable': lxmfReachable,
      'xprsReachable': xprsReachable,
      'counts': {
        'users': tally((d) => d.kind == XprsKind.user),
        'stations': tally(
            (d) => d.kind == XprsKind.station || d.kind == XprsKind.device),
        'bots': tally((d) => d.kind == XprsKind.bot),
        'devices': tally((_) => true),
        'hubs': hubIds.length,
        // Nodes running our software that we cannot name, so cannot show and
        // will not count. Reported so a real device never disappears without
        // trace and the strict rule stays auditable.
        'unnamed': _unnamedXprsCount(nowMs, present),
      },
      'passive': _transport?.passive ?? false,
      // Persistent all-time counts from the on-disk cache (total/xprs/oldest).
      'stats': _obStats,
    };
  }

  /// The configured bootstrap hubs (PreferencesService.rnsBootstrapServers)
  /// joined with which we currently hold an uplink to. Drives the Hubs screen.
  List<Map<String, dynamic>> hubsInfo() {
    final prefs = PreferencesService.instanceSync;
    final servers = prefs?.rnsBootstrapServers ?? const <String>[];
    final out = <Map<String, dynamic>>[];
    for (final s in servers) {
      final t = s.trim();
      if (t.isEmpty) continue;
      out.add({'endpoint': t, 'connected': _connectedHubs.contains(t)});
    }
    return out;
  }

  /// Add a bootstrap hub: persist it (if new) and dial an uplink immediately.
  /// [endpoint] is "host:port". Returns true if an uplink is now held.
  Future<bool> addBootstrap(String endpoint) async {
    final (host, port) = _parseEndpoint(endpoint);
    if (host == null) return false;
    final ep = '$host:$port';
    final prefs = PreferencesService.instanceSync;
    if (prefs != null) {
      final list = List<String>.from(prefs.rnsBootstrapServers);
      if (!list.contains(ep)) {
        list.add(ep);
        prefs.rnsBootstrapServers = list;
      }
    }
    return connectUplink(host, port);
  }

  /// Remove a bootstrap hub: drop any uplink and forget it from preferences.
  void removeBootstrap(String endpoint) {
    final (host, port) = _parseEndpoint(endpoint);
    final ep = host == null ? endpoint.trim() : '$host:$port';
    final prefs = PreferencesService.instanceSync;
    if (prefs != null) {
      prefs.rnsBootstrapServers = [
        for (final s in prefs.rnsBootstrapServers)
          if (s.trim() != ep) s,
      ];
    }
    if (host != null) disconnectUplink(host, port);
  }

  /// Drop the live uplink to [host]:[port] without forgetting the bootstrap
  /// entry (so a later connect re-dials it).
  void disconnectUplink(String host, int port) {
    final ep = '$host:$port';
    for (final c in List.of(_clients)) {
      if ('${c.host}:${c.port}' == ep) {
        LogService.instance.add('RNS: disconnecting uplink $ep (user)');
        _dropClient(c);
      }
    }
  }

  /// Connect (idempotently) to an already-known bootstrap endpoint.
  Future<bool> connectBootstrap(String endpoint) async {
    final (host, port) = _parseEndpoint(endpoint);
    if (host == null) return false;
    return connectUplink(host, port);
  }

  /// Pin passive (relay-shedding) mode on/off. Passive still meshes and carries
  /// our own traffic; it just stops doing relay work for others.
  void setPassive(bool value) => _transport?.setPassive(value);

  static (String?, int) _parseEndpoint(String endpoint) {
    final t = endpoint.trim();
    final i = t.lastIndexOf(':');
    if (i <= 0) return (t.isEmpty ? null : t, 4242);
    final host = t.substring(0, i).trim();
    final port = int.tryParse(t.substring(i + 1).trim()) ?? 4242;
    return (host.isEmpty ? null : host, port);
  }

  /// Start the node. [mode] is 'tcpserver' (LAN hub), 'tcpclient' (connect to a
  /// hub at host:port), or 'ble' (connectionless broadcast). [announceName] is
  /// the app_data broadcast in the initial + periodic announces (e.g. the
  /// device callsign); kept generic — the caller decides the content.
  // ── The power profile (docs/performance.md 8.20) ─────────────────────────
  //
  // A station holds its hubs, republishes its files to the DHT every half
  // hour, pulls auto-sync folders and followed profiles, and forwards for its
  // neighbours. A phone on battery does none of that: it keeps its local
  // bearers (Bluetooth, LAN) and reaches the internet through its archiver
  // when something needs it. The switch is the charger (PowerState.profile).

  bool _stationTimersArmed = false;

  void _armStationTimers() {
    if (_stationTimersArmed) return;
    _stationTimersArmed = true;
    _republishTimer?.cancel();
    _republishTimer = Timer.periodic(_republishEvery, (_) {
      if (_up) _files?.republishAll();
      // Reclaim stale/abandoned resumable-download partials (week-old or over a
      // 2 GB budget) so they don't accumulate on disk.
      // ignore: discarded_futures
      _partialStore?.gc(
        maxAge: const Duration(days: 7),
        maxBytes: 2 * 1024 * 1024 * 1024,
      );
    });
    // Pull newer versions of files the user downloaded from auto-sync folders.
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      if (_up) {
        _autoSyncTick();
        refreshFollowedProfiles(); // keep followed nicknames/avatars current
      }
    });
    // Keep trying, every now and then, to fetch followed profiles we still
    // don't have (the author may have been unreachable on earlier attempts).
    _profileRetryTimer?.cancel();
    _profileRetryTimer = Timer.periodic(const Duration(seconds: 90), (_) {
      if (_up) _retryWantedProfiles();
    });
  }

  void _cancelStationTimers() {
    _stationTimersArmed = false;
    _republishTimer?.cancel();
    _republishTimer = null;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _profileRetryTimer?.cancel();
    _profileRetryTimer = null;
  }

  /// The charger came or went (or the user chose). Station: arm the clocks
  /// and republish once; the hubs are the autostart's to connect. Normal:
  /// drop every public hub and the clocks. The local bearers, the node and
  /// the identity are untouched either way — a phone that was reachable over
  /// Bluetooth a second ago still is.
  void applyPowerProfile(PowerProfile p) {
    if (!_up) return;
    switch (p) {
      case PowerProfile.station:
        _armStationTimers();
        _restoreTransportRole();
        if (_files != null) unawaited(_files!.republishAll());
        LogService.instance.add('RNS: station profile — clocks armed');
      case PowerProfile.normal:
        _cancelStationTimers();
        _shedTransportRole();
        releaseHubs('normal profile');
    }
  }

  /// On battery the node forwards for nobody (docs/performance.md 8.20).
  /// An unplugged phone used to keep the transport id and the edge bridge
  /// it had as a station, and went on re-airing every BLE announce onto the
  /// LAN, answering path requests for others and growing its path table,
  /// with no hub left to bridge anything onto (8.23).
  void _shedTransportRole() {
    final t = _transport;
    if (t == null) return;
    if (t.transportId == null && !t.edgeBridge && !t.edgeQuiet) return;
    t
      ..transportId = null
      ..edgeBridge = false
      ..edgeQuiet = false;
    LogService.instance.add('RNS: transport role off (normal profile)');
  }

  /// The BLE edge bridge, back with the charger. A promoted hub
  /// ([_applyHubRole]) owns the flags and is left alone.
  void _restoreTransportRole() {
    final t = _transport;
    if (t == null || _id == null || _hubPromoted || !_bleBridge) return;
    if (PowerState.instance.profile.value != PowerProfile.station) return;
    if (t.transportId != null && t.edgeBridge) return;
    t
      ..transportId = _id!.hash // 16-byte relay id (truncated identity hash)
      ..edgeBridge = true;
    LogService.instance.add('RNS: BLE edge-bridge ON (station profile)');
  }

  /// Drop every public hub uplink and keep everything else: the local
  /// bearers, the node, the identity. What the normal profile does on the
  /// charger going, and what a session (RnsSession) does when its last
  /// reason has let go. Not a link failure: nothing reconnects after this.
  void releaseHubs(String why) {
    final hubs = List.of(_clients);
    for (final c in hubs) {
      _dropClient(c);
    }
    LogService.instance.add(hubs.isEmpty
        ? 'RNS: $why — no hubs held'
        : 'RNS: $why — ${hubs.length} hub uplink(s) released, '
            'Bluetooth and LAN stay up');
  }

  Future<bool> start({
    required String mode,
    String host = '127.0.0.1',
    int port = 4242,
    String announceName = 'online',
    bool localGateway = true,
    int localGatewayPort = 37242,
  }) async {
    if (_up || _starting) return _up;
    _starting = true;
    try {
      // ── Local services: built ONCE and kept alive across failed connects, so
      // the user's own disk folders are listable/editable even when the
      // bootstrap is unreachable, and a reconnect never rebuilds or re-scans. ──
      if (!_localReady) {
        _id = await _loadOrCreateIdentity();
        _applyStampTargets();
        _destHash = RnsDestination.hash(_id!, _app, _aspects);
        // LEAF node (no transportId): like a reference RNS client with
        // enable_transport=False. A phone must NOT act as a transport node —
        // relaying the public hubs' whole announce flood across every uplink
        // saturates its CPU + bandwidth and starves real traffic (it made large
        // file transfers crawl/stall). The hubs do the routing; we still announce
        // ourselves and reach peers through them.
        // The packet plane lives in its own isolate (RnsTransportClient →
        // rns-transport engine): announce validation, dedup, path tables,
        // transit + rebroadcast never touch the UI isolate. Validated
        // announces come back via onAnnounce (wired below, after the observed
        // registry and wapp channels exist).
        _transport = await RnsTransportClient.spawn(
          log: (m) => LogService.instance.add('RNS: $m'),
        );
        _transport!.onAnnounce = (ann, hops, via) {
          // ignore: discarded_futures
          _onValidatedAnnounce(ann, hops, via);
        };
        // Never let the public-hub announce flood drown out OUR overlay's
        // announces: register the name_hashes of every XPRS destination so the
        // transport's per-second verify budget always processes them. Without
        // this, peers fail to discover each other (no media fetch / FEED backfill)
        // on busy hubs. The name_hash is constant per app+aspects.
        _transport!.setPriorityAnnounceNames([
          _hex(RnsDestination.nameHash(_app, _aspects)), // chat (callsign)
          _hex(RnsDestination.nameHash(_app, _aspectsFiles)), // files
          _hex(RnsDestination.nameHash(_app, _aspectsDht)), // dht
          _hex(RnsDestination.nameHash(kRelayApp, kRelayAspects)), // relay
          _hex(RnsDestination.nameHash(kLxmfApp, kLxmfDeliveryAspects)), // lxmf
          _hex(RnsDestination.nameHash(_app, _aspectsWapp)), // wapp datagrams
          // Short-code rendezvous beacons (circles/rv). Flood-exempt so a joiner
          // ALWAYS ingests the owner's beacon under a busy hub — that ingest is
          // exactly what makes the joiner's pathFor(rvDest) resolve the address.
          _hex(RnsDestination.nameHash(_rvApp, _rvAspects)),
        ]);
        _mode = mode;
        // One serve source that fans out: the MediaArchive plus any owner disk
        // folders (added later by the DiskFolderManager) — disk bytes are never
        // copied into the archive.
        _composite = CompositeFileSource([
          // Read the serve source LIVE. It used to capture `fileServeSource` at
          // this moment, so a node that had it assigned only AFTER start (the
          // autostart ordering) served an empty source forever and answered an
          // internet fetcher "provider does not have the file" for blobs it
          // held — found on two phones on different networks. The live wrapper
          // means a later assignment takes effect without rebuilding the node.
          _LiveFileSource(() => fileServeSource),
          ..._extraSources,
        ]);
        // Resumable downloads: persist completed segments so a fetch resumes after a
        // drop or app restart. Generic — every fetch consumer (media, folders, wapp
        // store, updates, profiles) inherits it through fetch/resolveAndFetch.
        _partialStore = partialStoreDir == null
            ? null
            : FilePartialStore(fs.directory(partialStoreDir!));
        _files =
            FileTransferNode(
                identity: _id!,
                source: _composite!,
                send: (raw) => _transport?.sendLinkAware(raw),
                log: (m) => LogService.instance.add('RNS/files: $m'),
                enableDht: true,
                partialStore: _partialStore,
                // Relaxed Kademlia fanout, now that persistence anchors (below) guarantee
                // findability independent of XOR distance/k: resolve queries the always-on
                // anchors FIRST and publish stores to them, so the XOR-walk is only a
                // secondary/redundancy path. We therefore no longer need k to span the
                // whole overlay (the old k=96 was a workaround for records living only on
                // their holder). k=20/alpha=6 (vs the library's safe 96/12 default for
                // consumers WITHOUT anchors) cuts per-lookup RPCs and burst substantially.
                dhtK: 20,
                dhtAlpha: 6,
                // Run DHT RPC links over the CHAT destination, not the dedicated
                // xprs/dht dest. Public hubs rate-limit announces and routinely drop
                // the xprs/dht announce, so peers have no transport path to each
                // other's dht dest and STOREs never land (replication failed; resolve
                // only worked because the holder kept its own record + k=96). The chat
                // announce is the most reliably propagated one, so routing RPC there
                // makes any chat-reachable peer DHT-reachable. The Kademlia node id is
                // still derived from xprs/dht locally and is unaffected.
                rpcApp: _app, // 'xprs'
                rpcAspects: _aspects, // ['chat']
                // The chat dest is shared: DHT accepts its links first, so relay
                // RPC frames (tag 0x02) that arrive on a DHT-owned link are
                // demuxed to the relay node here. Lazy: _relay is built after this
                // node, but the closure runs only when a frame arrives.
                onRelayFrame: (body) =>
                    _relay?.answerRelayFrame(body) ?? Future.value(null),
                // Persistence anchors: the always-on relay archivers. The DHT also STOREs
                // provider records to them and queries them FIRST on resolve, so records
                // survive churn of the ephemeral k-closest and stay findable regardless
                // of XOR distance (the enabler for shrinking k later). We pick the most
                // stable (lowest kCap) fresh archivers, excluding ourselves, capped to a
                // few to bound the extra traffic. Empty when none are known → unchanged.
                stableAnchors: () {
                  final selfHash = _id?.hash;
                  final list =
                      _relayDir
                          .archivers()
                          .where((e) {
                            final c = e.announcement.capacity;
                            return c >= kCapArchive && c <= kCapHomeWifi;
                          })
                          .where(
                            (e) =>
                                selfHash == null ||
                                !RnsCrypto.constantTimeEquals(
                                  e.identity.hash,
                                  selfHash,
                                ),
                          )
                          .toList()
                        ..sort((a, b) {
                          final c = a.announcement.capacity.compareTo(
                            b.announcement.capacity,
                          );
                          return c != 0
                              ? c
                              : b.lastSeenMs.compareTo(a.lastSeenMs);
                        });
                  return [for (final e in list.take(6)) e.identity];
                },
                nextHopFor: (peer) => _transport?.nextHopForIdentity(peer),
                // Per-destination routing (Reticulum routes per-dest, not per-identity):
                // the files/dht dests of a node may be reached via different hubs, so the
                // link request must be transport-addressed to the hub that has a route to
                // THIS dest — using any of the identity's paths sent it to the wrong hub,
                // which dropped it (the silent device-to-device link failure).
                nextHopForDest: (h) => _transport?.pathFor(h)?.nextHop,
                hasPathForDest: (h) => _transport?.hasPath(h) ?? false,
                // Link MTU discovery: offer the next-hop interface's HW MTU so file
                // links over TCP negotiate large resource parts (much higher throughput).
                nextHopMtuForDest: (h) =>
                    _transport?.nextHopInterfaceHwMtu(h) ?? kRnsMtu,
                // Pull a path to a peer we know by identity but have no cached route to
                // (its announce was never flooded to us) so DHT resolve + file fetch
                // links are routable — the fix that makes device-to-device folder
                // discovery work on busy/asymmetric public hubs.
                awaitPathForDest: _awaitPathFor,
                requestPath: (h) {
                  // Jump the BLE path-request trickle, exactly as LXMF delivery
                  // does. Without this a file fetch over Bluetooth could never
                  // start: the radio's budget is deliberately tiny (the advert
                  // channel is for the room, not for resolving a directory), so
                  // the one request the fetch was waiting on was dropped with
                  // the sweep, the link request was never sent, and the
                  // transfer sat at parts=0/0 until it timed out. Somebody
                  // asking for a FILE is "reach this peer", which is precisely
                  // what the budget's escape hatch is for.
                  _wantPathOverBle(h);
                  _transport?.requestPath(h);
                },
                requestPathNow: (h) {
                  _wantPathOverBle(h);
                  _transport?.requestPath(h, force: true);
                },
                // Pin an outbound file link to its dest's path interface (the LAN) up
                // front, so our GET_FILE/resource traffic can't be flipped onto a slow
                // hub by a proof copy arriving there.
                pathFailed: (h) =>
                    _transport?.pathFailed(h, reason: 'file link'),
                onLinkOpened: (linkId, destHash) {
                  final via = _transport?.pathFor(destHash)?.via;
                  if (via != null) _transport?.noteLinkIface(linkId, via);
                },
                // (LAN link-failure demotion intentionally NOT wired: the LAN lane is
                // reliable unicast now, so demoting it on a transient miss only flapped
                // co-located transfers onto a slower/again-failing hub. noteLinkFailure
                // stays available for a future, less trigger-happy policy.)
                // Count a download whenever we serve a file's manifest to another node.
                // Both the media-archive metric (for archived files) and the serve-stats
                // store (works for disk-folder files too — they're never in the archive).
                onServed: (h, requesterId) {
                  final hex = _hex(h);
                  XprsGiving.instance.left(hex);
                  final now = DateTime.now().millisecondsSinceEpoch;
                  final src = fileServeSource;
                  if (src is MediaFileSource) {
                    src.archive.incrementDownloads(hex);
                  }
                  _serveStats?.record(hex, now);
                  // Popularity: this served file belongs to zero or more folders
                  // we share; count the requester as a leecher of each. The
                  // requester key (serve link id) is a session-unique proxy for a
                  // downloader — good enough to gauge reach.
                  if (_popularity != null && requesterId.isNotEmpty) {
                    for (final fid in _foldersContainingSha(hex)) {
                      _popularity!.recordLeecher(fid, requesterId, now);
                    }
                  }
                },
                // Store-and-forward Blossom hosting: a peer asks us to keep a blob.
                onDepositOffer: _depositOffer,
                onDepositStore: (sha, bytes, originPubHex, tier, ext) {
                  final src = fileServeSource;
                  if (src is! MediaFileSource) return;
                  src.archive.putHosted(
                    bytes,
                    ext,
                    originPubHex: originPubHex,
                    tier: tier,
                  );
                  // Auto-seed: advertise ourselves as a provider so the network can fetch
                  // the blob we now host.
                  unawaited(dhtPublish(sha));
                  LogService.instance.add(
                    'RNS/host: stored ${_hex(sha).substring(0, 8)} '
                    '(${bytes.length}B, tier $tier) from '
                    '${originPubHex.substring(0, 8)}',
                  );
                },
              )
              // When we answer "these devices have it", say what we know about each
              // of them — so the caller wakes the box on mains rather than a phone
              // on a metered plan (docs/NOSTR.md).
              ..holderHint = _holderHintFor;
        _files!.plane = await _startFilePlane(_files!);
        _lxmf = LxmfRouter(
          identity: _id!,
          send: (raw) => _transport?.sendLinkAware(raw),
          nextHopFor: (peer) => _transport?.nextHopForIdentity(peer),
          // The live path first; then the key kept for a person on LXMF, so
          // a reply after a restart is encrypted to the right device and a
          // message from them still verifies (app/docs/lxmf.md 1).
          identityForDest: (h) =>
              _transport?.pathFor(h)?.identity ??
              XprsLxmfBridge.instance.identityFor(h),
          // A message is waiting on this one, so it jumps the BLE radio's
          // path-request trickle — see [_wantPathOverBle].
          awaitPathForDest: _awaitPathFor,
          requestPath: (h) {
            _wantPathOverBle(h);
            _transport?.requestPath(h);
          },
          onUnverified: XprsLxmfBridge.instance.holdUnverified,
          onMessage: (m) {
            _lxmfHere(_hex(m.sourceHash));
            // Wapp datagrams ride LXMF too — route them to the wapp inbox instead
            // of surfacing them as chat messages.
            if (_routeWappLxmf(m)) {
              _wappLxmfIn++;
              return;
            }
            // The SAME message can arrive twice — the sender's direct push
            // and the propagation-mailbox copy race, and a failed push retries
            // with the identical bytes. Same bytes = same hash, so the hash is
            // a complete dedup key. NEVER key on content: a user really does
            // say "ok" twice, and dropping the second was silent data loss.
            final mh = _hex(m.hash);
            if (_lxmfSeenHashes.contains(mh)) {
              LogService.instance.add(
                'LXMF: duplicate envelope ${mh.substring(0, 8)} dropped',
              );
              return;
            }
            _lxmfSeenHashes.add(mh);
            if (_lxmfSeenHashes.length > 1024) {
              _lxmfSeenHashes.remove(_lxmfSeenHashes.first);
            }
            // An XPRS wire that travelled as an LXMF message is PROTOCOL, not
            // correspondence: a cmd:history ask, the t:result that answers it,
            // a status being pushed to an archiver. It goes to the XPRS funnel
            // and stops there. It must never reach the LXMF inbox, because
            // everything in that inbox is a message somebody wrote to you --
            // the chat wapp files each one as a 1:1 bubble, so routine
            // machinery started appearing in people's conversations as
            // "t:result f:X10G3D d:...". A protocol packet the user can read
            // is a bug whichever direction it travelled.
            //
            // The test used to be `startsWith('t:')`, and that is exactly how
            // the bug above kept happening despite the paragraph above it. A
            // wire whose first field is not `t:` -- observed on the bench as
            // `x:<sealed> t:message f:X3ARK d:X1VCVM ts:... n:2/3 sig:...` --
            // failed it, was filed here as ordinary correspondence, and arrived
            // on the other phone as a chat bubble AND an Android notification.
            // Hundreds of them. `xprsLooksLikeWire` asks whether the content is
            // SHAPED like a packet instead of where its first field happens to
            // sit.
            final xprsWire = m.contentString;
            if (xprsLooksLikeWire(xprsWire)) {
              // Longer than any door reads as a packet: not one, whatever
              // it starts with, and nothing is kept of it.
              if (xprsWire.length > XprsPacket.maxReadBytes) {
                _malformedWire();
                return;
              }
              try {
                // Through the door, not around it. This is how two of our
                // stations talk over the internet, so the packet gets the
                // same treatment as one off a radio -- funnel AND delivery
                // to the wapps that subscribed to its type. Calling
                // XprsIngest directly skipped the second half, which is why
                // a wapp saw messages from BLE and LAN but not from here.
                PacketGateway.instance.receiveInternet(
                    _hex(m.sourceHash),
                    Uint8List.fromList(utf8.encode(xprsWire)));
                noteStationSender(_hex(m.sourceHash), xprsWire);
              } catch (_) {}
              // A wire the funnel cannot parse is still not correspondence, so
              // it stops here either way. Count it and say so ONCE per run of
              // them: docs/performance.md section 8.7's third shape -- "a guard
              // that logs every occurrence of something that happens in a loop"
              // -- is what put a phone into swap, and these arrive in bursts.
              if (XprsPacket.parse(xprsWire) == null) _malformedWire();
              return;
            }
            // A person on LXMF (Sideband, NomadNet), not one of our
            // stations: their words become a t:message from LX… through the
            // receive door, like every other message (app/docs/lxmf.md 4).
            if (!_isXprsLxmfSender(_hex(m.sourceHash))) {
              final w = XprsLxmfBridge.instance.inbound(
                source: m.sourceHash,
                title: m.titleString,
                content: m.contentString,
                timestamp: m.timestamp,
                hash: m.hash,
                fields: m.fields,
              );
              // Who and how much, never what (no-content-in-log). Nothing
              // from a person falls through to the old LXMF inbox.
              LogService.instance.add('LXMF: from '
                  '${XprsLxmfBridge.shortName(m.sourceHash)} '
                  '(${m.contentString.length} chars), '
                  '${w == null ? 'nothing to show' : w.startsWith('t:reaction') ? 'translated, a reaction' : w.contains(' r:') ? 'translated, a reply' : 'translated'}');
              return;
            }
            _admitToInbox({
              'from': _hex(m.sourceHash),
              'title': m.titleString,
              'content': m.contentString,
              'hash': _hex(m.hash),
              'ts': m.timestamp,
              // The decoded LXMF field map, JSON-safe. Dropping it meant a wapp
              // could not tell a distribution-group message from a direct one
              // (both arrive with `from` = the sending NODE), nor recover who
              // actually wrote it. Nothing new on the wire — the fields were
              // already parsed and then discarded here.
              if (m.fields.isNotEmpty) 'fields': _lxmfFieldsJson(m.fields),
            });
            // Surface it as a conversation (keyed by the sender's delivery dest —
            // the address we reply to). LXMF ts is epoch seconds → ms.
            _recordLxmf(
              _hex(m.sourceHash),
              incoming: true,
              text: m.contentString,
              title: m.titleString,
              tsMs: (m.timestamp * 1000).round(),
            );
            // Who and how much, never what: /api/log is served, and a
            // person's words do not belong in a debug ring (no-content-in-log).
            LogService.instance.add(
              'LXMF: from ${_hex(m.sourceHash)} (${m.contentString.length} chars)',
            );

          },
          log: (msg) => LogService.instance.add('RNS/lxmf: $msg'),
          // Wapp datagrams carry their own app-layer signature (verified inside the
          // wapp), so deliver them even when we never heard the sender's announce —
          // otherwise a first-contact join request from a peer whose announce hasn't
          // reached us (asymmetric/quiet hubs) would be dropped before the wapp can
          // authenticate it.
          acceptUnverified: (m) => m.fields.containsKey(_kWappLxmfField),
        );
        // Bring back the outgoing-packet queue persisted before the last stop:
        // any receipt or 1:1 that had not confirmed delivery resumes its ladder
        // now, instead of being lost to a restart. Runs once _lxmf exists and
        // the store is open.
        XprsLxmfBridge.instance
          // Our name toward them; a headless server's own name is its X3.
          ..selfFor = ((peer) {
            final s = XprsSelf.instance.forPeer(peer);
            return s.isNotEmpty ? s : XprsArchive.instance.selfCallsign;
          })
          ..gateway = (() => XprsArchive.instance.archiverName)
          ..toDoor = ((from, w) =>
              PacketGateway.instance.receiveInternet(from, w))
          // A held message from a sender whose key just arrived.
          ..deliverVerified = ((m) => _lxmf?.onMessage?.call(m))
          // Mail an LXMF client left for us on a node we just heard of.
          ..onNodeHeard = ((n) => unawaited(fetchLxmfFromNodes(only: n)))
          ..sendLxmf = ((a, c, f, onHash, cost) => sendLxmf(
              destHex: a,
              content: c,
              fields: f,
              arm: false,
              onCreated: onHash,
              stampCost: cost))
          ..delivered = ((id, peer) => XprsOutbox.instance
              .noteReceipt(id, state: 'ack', peer: peer));
        _restoreOutboundQueue();
        // Route LXMF link requests by the DELIVERY DEST's own path — the
        // legacy per-identity hop picked an arbitrary destination's next hop
        // (often the hub, which never cross-forwards between clients) while a
        // live LAN path sat unused. And tell the router when that path is
        // local, so the post-handshake body grace drops 500ms -> 150ms.
        _lxmf!
          // A delivery that never lands is evidence about the ROUTE, not just
          // about this message: the peer that was on Wi-Fi when we learned it
          // may be on Bluetooth only now, and nothing else in the path table
          // ever learns from failure. Forget the entry and ask again, so the
          // retry is not posted into the same dead hub route.
          ..pathFailed = ((h) {
            // Once a minute per peer, not once per failed handshake. Measured:
            // every control reply whose link timed out dropped the path, four
            // times in two minutes, and the datagrams that were flowing fine
            // between the drops were refused for want of a path.
            final key = _hex(h);
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            final last = _lastPathDropMs[key] ?? 0;
            if (nowMs - last < 60 * 1000) return;
            if (_lastPathDropMs.length >= 64) {
              _lastPathDropMs.remove(_lastPathDropMs.keys.first);
            }
            _lastPathDropMs[key] = nowMs;
            _wantPathOverBle(h); // the re-ask must not queue behind the sweep
            _transport?.pathFailed(h, reason: 'lxmf delivery');
          })
          ..nextHopForDest = ((h) => _transport?.pathFor(h)?.nextHop)
          // Nobody's hub in between: nearby, or connected to our own hub from
          // wherever they are.
          ..pathIsLocal = _pathIsLocal
          // It arrived: whatever still waited to be sent again is done.
          ..onProved = _lxmfProved
          // One connectionless packet to a delivery dest — how a message
          // crosses Bluetooth, where a link handshake mostly times out.
          ..sendDataTo = ((h, d) => _transport?.sendDataTo(h, d))
          // LXMF's own single-packet form for the people the bridge writes
          // to; XPRS installs before 1.18 read only the old one.
          ..standardSinglePacket = XprsLxmfBridge.instance.sendsStandard
          // What one frame toward this peer holds — the BLE advert cap on a
          // Bluetooth path. Anything larger takes the link, where Reticulum
          // fragments with acknowledged Resources.
          ..mtuForDest = ((h) {
            final mtu = _transport?.nextHopInterfaceHwMtu(h) ?? kRnsMtu;
            return mtu > 64 ? mtu - 64 : mtu; // room for the RNS envelope
          });

        // Answer path requests aimed at any of OUR destinations by
        // re-announcing them. Between two Dart nodes there is no reference
        // transport node to answer, so a LAN peer that missed our periodic
        // announce had NO way to learn e.g. our lxmf.delivery dest for up to 5
        // minutes — the "message to the device in the same room takes forever"
        // case. The transport rate-limits the callback; we re-announce
        // everything at once so one request resolves every service.
        _transport!.onPathRequest = (Uint8List wanted) {
          final id = _id;
          if (id == null) return;
          if (_classifyAnnounce(id, wanted) == null) return; // not ours
          LogService.instance
              .add('RNS: answering path request for our ${_hex(wanted).substring(0, 8)}');
          _announceNow();
          unawaited(_announceLxmfDests());
        };

        // NomadNet page fetcher — reads pages from nomadnetwork.node peers.
        _nomad = NomadNode(
          identity: _id!,
          send: (raw) => _transport?.sendLinkAware(raw),
          nextHopFor: (peer) => _transport?.nextHopForIdentity(peer),
          nextHopForDest: (h) => _transport?.pathFor(h)?.nextHop,
          hasPathForDest: (h) => _transport?.hasPath(h) ?? false,
          nextHopMtuForDest: (h) =>
              _transport?.nextHopInterfaceHwMtu(h) ?? kRnsMtu,
          awaitPathForDest: _awaitPathFor,
          requestPath: (h) => _transport?.requestPath(h),
          log: (m) => LogService.instance.add('RNS/nomad: $m'),
        );

        // Per-file serve statistics (best-effort; never blocks node start).
        try {
          _serveStats = ServeStats.open(serveStatsPath ?? ':memory:');
        } catch (e) {
          LogService.instance.add('RNS/stats: disabled ($e)');
          _serveStats = null;
        }

        // Per-folder popularity over months (best-effort).
        try {
          _popularity = FolderPopularity.open(popularityPath ?? ':memory:');
        } catch (e) {
          LogService.instance.add('RNS/popularity: disabled ($e)');
          _popularity = null;
        }

        // Store-and-forward follow set (who we host with "followed" treatment).
        if (followsPath != null) _follows.load(followsPath!);
        _pushFollowedCallsigns();

        // Durable on-disk file index (best-effort).
        try {
          _diskIndex = DiskIndex.open(diskIndexPath ?? ':memory:');
        } catch (e) {
          LogService.instance.add('RNS/diskindex: disabled ($e)');
          _diskIndex = null;
        }

        // Distributed relay/archiver: local event store + search + serve endpoint.
        try {
          _relayStore = RelayEventStore.open(relayStorePath ?? ':memory:',
              keyHex: relayStorePath == null
                  ? null
                  : storeSecretFor(relayStorePath!));
          _relay = RelayNode(
            identity: _id!,
            store: _relayStore!,
            send: (raw) => _transport?.sendLinkAware(raw),
            // Run relay RPC links (REQ/EVENT/COUNT/SYNC) over the CHAT
            // destination, not the dedicated xprs/relay dest. Public hubs
            // rate-limit and DROP the xprs/relay announce, so peers have no
            // transport path to each other's relay dest and every REQ/sync link
            // times out ("0 answered"). The chat announce is the one that
            // reliably propagates (and now carries the piggybacked relay role),
            // so routing links there makes any chat-reachable peer relay-
            // reachable. Same fix already applied to DHT RPC (FileTransferNode).
            // The relay identity/role classification is unaffected.
            rpcApp: _app,
            rpcAspects: _aspects,
            // The chat dest is shared with the DHT (which accepts its links
            // first), so tag our link frames so the host demuxes them to us.
            rpcTag: kRelayRpcTag,
            // Query peers WITHOUT a link where they support it: a probe costs
            // neither side a handshake, and a peer holding nothing answers with
            // silence. Falls back to a link automatically for older nodes.
            probeQuery: _probeRelay,
            nextHopFor: (peer) => _transport?.nextHopForIdentity(peer),
            nextHopForDest: (h) => _transport?.pathFor(h)?.nextHop,
            hasPathForDest: (h) => _transport?.hasPath(h) ?? false,
            awaitPathForDest: _awaitPathFor,
            requestPath: (h) => _transport?.requestPath(h),
            spam: SpamPolicy.lenient(),
            log: (m) => LogService.instance.add('RNS/relay: $m'),
            // Always answer relay queries when hosting isn't disabled, so peers can
            // fetch events we published (e.g. our own kind-0 profile) directly from
            // us — this is request-driven and cheap. The capacity gate still limits
            // the heavy role (accepting OTHERS' content) via admitEvent below.
            serve: PreferencesService.instanceSync?.hostEnabled ?? true,
            // Even when NOT hosting the network, answer queries for OUR OWN posts
            // so a peer can pull what we published directly from us (the poster) —
            // the decentralised "ask the device by callsign for its content" path.
            selfPubHex: () => selfPubHex,
            // Classify an author into a retention tier (0 self / 1 followed /
            // 2 stranger) for hosting quota + eviction. Shared with the WS
            // front door below — one policy, two doors.
            tierOfPub: _tierIndexOf,
            // Per-tier admission: self always; strangers refused past their
            // monthly note / storage caps. Text notes only here (isMedia false).
            admitEvent: _admitHostedEvent,
            // A peer archiver just PUSHED an event into our store (fan-out). If
            // it is reticulum-native (z=rns), hand it to the Nomadnet feed as a
            // live push trigger — the open feed updates immediately, no poll.
            onEvent: (ev) {
              try {
                if (ev.tags.any(
                  (t) => t.length >= 2 && t[0] == 'z' && t[1] == 'rns',
                )) {
                  onNomadnetInbound?.call(ev.toJson());
                }
              } catch (_) {}
            },
          );
          // A relay role is advertised whenever hosting is enabled; the capacity
          // profile decides leaf vs archiver + which caps (storeForward, archive).
          final p = PreferencesService.instanceSync;
          _relayRole = (p?.hostEnabled ?? true)
              ? RelayRoleManager(
                  selfPubkey: selfPubHex,
                  uptimeProvider: () => uptimeSeconds,
                  // Power, uplink, radios, coverage — read fresh on every
                  // announce (docs/NOSTR.md, the physical profile).
                  nodeProfileProvider: NodeProfileService.instance.build,
                  onChanged: (_) => _announceRelayDest(),
                )
              : null;
          // The owner's decision beats the charger. Without this, picking
          // "Always" set a preference and changed nothing on the wire.
          _relayRole?.volunteer = p?.archiverVolunteer ?? 'auto';
          // …and what they volunteered to index. Topics persist; an interest
          // set that resets to empty on every launch is not a setting.
          for (final t in p?.archiverTopics ?? const <String>[]) {
            _relayRole?.interests.addTopic(t);
          }
          // The pointer log this device syncs with other archivers. Its epoch is
          // derived from the identity, so a rebuilt log gets a new epoch and a
          // peer's stale cursor is DETECTED rather than silently honoured.
          _pointerLog = PointerLog(
            epoch:
                'e${_hex(_id!.hash).substring(0, 8)}'
                '-${DateTime.now().millisecondsSinceEpoch ~/ 3600000}',
          );
          _relay!.pointerServer = PointerSyncServer(_pointerLog!);
          _storeForward = StoreForward(
            node: _relay!,
            router: _lxmf!,
            directory: _relayDir,
            log: (m) => LogService.instance.add('RNS/sf: $m'),
          );
          // NOSTR client hub: transport-abstract relays (wss:// internet, rns://
          // Reticulum, local device) all merging into the SAME _relayStore. Plus a
          // local wss:// server so any stock NOSTR app on the LAN (or, when the
          // device is port-forwarded/public, the internet) uses THIS device as a
          // relay, and its subscribers see mesh + internet events live. The WS
          // door runs the SAME admission policy as the RNS door above, and it
          // answers mailto→npub conversion REQs via the host email resolver.
          // NOSTR is retired (PreferencesService.nostrEnabled): neither the
          // inbound relay server nor the engine below starts unless it is
          // switched back on.
          final nostrOn = p?.nostrEnabled ?? false;
          if (nostrOn && (p?.nostrWsRelayEnabled ?? true) && (p?.hostEnabled ?? true)) {
            _nostrWs = NostrWsServer(
              _relayStore!,
              port: p?.nostrWsRelayPort ?? 4848,
              spam: SpamPolicy.lenient(),
              tierOf: _tierIndexOf,
              admitEvent: _admitHostedEvent,
              resolveMailto: (email) async {
                await emailResolver?.call(email);
              },
              relayInfo: () => {
                'name': 'xprs',
                'description':
                    'XPRS device relay — REQ kind 30078 #d mailto:<email> '
                        'to resolve an email address into a verified npub',
                'pubkey': selfPubHex,
                'software': 'xprs',
                'supported_nips': [1, 9, 11, 50],
                'limitation': {'max_message_length': 131072},
              },
              log: (m) => LogService.instance.add('NOSTR/wss: $m'),
            );
            // ignore: discarded_futures
            _nostrWs!.start();
          }
          // Every durably stored event — mesh push, publish, batch merge, WS
          // ingest — live-pushes to any open WS subscription.
          _relayStore!.onPut = (ev) => _nostrWs?.broadcast(ev);
          // The NOSTR relay pipeline (WebSocket receive, decode, verify, store,
          // like/reply/profile tallies) all runs on a DEDICATED background isolate
          // via NostrEngine — the UI isolate only sends commands + reads caches, so
          // a public firehose can never make the app unresponsive. Its store is a
          // separate zx file (nostr_feed.zx) opened INSIDE that isolate.
          final base = relayStorePath?.replaceAll(RegExp(r'[^/]*$'), '');
          if (base != null && !nostrOn) {
            LogService.instance.add(
              'NOSTR: retired (nostr.enabled=false) — engine not spawned, '
              'no relay connections',
            );
          }
          if (base != null && nostrOn) {
            final feedPath = '${base}nostr_feed.zx';
            // ignore: discarded_futures
            NostrClient.spawn(
                  storePath: feedPath,
                  persistPath: '${base}nostr_relays.json',
                  selfPubHex: selfPubHex,
                  // Inside an encrypted profile the feed is real user
                  // content: the engine isolate has no keyring, so it gets
                  // the store's secret.
                  dbKeyHex: storeSecretFor(feedPath),
                )
                .then((c) {
                  LogService.instance.add('NOSTR: engine up (feed $feedPath)');
                  _nostrHub = c
                    ..onChanged = _notifyNostrListeners
                    ..onLog = (m) => LogService.instance.add('NOSTR: $m');
                  CoreHost.keepAlive.addTickListener(
                    _nostrBackgroundTick,
                  );
                  unawaited(CoreHost.keepAlive.hold('nostr'));
                  // Hand the engine what the user has already refused to carry.
                  // A mute is persisted, so it must be in force from the first
                  // event of the session — not only from the next time it is
                  // toggled.
                  _pushMutedToEngine();
                  // Start keeping (and serving) what the people we follow post.
                  startFollowsMirror();
                  // …and finish any keeps the last run left unfinished. This runs in
                  // whichever isolate owns RnsService — including the headless engine
                  // behind the Android background service — so a like made in a
                  // tunnel is archived once there is a network again, app open or not.
                  KeepService.instance.resume();
                  // Archivers spread the pointer map among themselves, so the phones
                  // never have to answer for it. This device only runs the loop when
                  // it IS an archiver, and only talks to peers that say they are too.
                  PointerSyncService.instance.start();
                  // An Archiver takes the weight off the phones around it: pull what
                  // they share, then publish ourselves so the DHT stops waking them.
                  MirrorService.instance.start();
                  // A reaction the user is never told about might as well not have
                  // happened — and the panel is not always open. The pump owns the
                  // announce cadence; a widget drawing a badge must never be what
                  // makes a notification appear.
                  _notifTimer?.cancel();
                  _notifTimer = Timer.periodic(
                    const Duration(seconds: 30),
                    (_) => _pumpNotifications(),
                  );
                  _pumpNotifications();
                })
                .catchError((Object e) {
                  // A pipeline that never comes up must SAY so. This one used to
                  // fail into silence and take the whole hero with it.
                  LogService.instance.add('NOSTR: engine spawn FAILED: $e');
                });
          }
        } catch (e) {
          LogService.instance.add(
            'RNS/relay: disabled (store open failed: $e)',
          );
          _relay = null;
        }

        // Peers a build before the people record saved in a file of its own.
        _importCallPeersFile();
        // Restore per-archiver Nomadnet pull cursors so we resume asking each
        // archiver from where we left off (incremental), not the cold window.
        _loadRelayCursors();

        // Mutable folders: owned-key store + service. Discovery is peer-to-peer via
        // the DHT (no archiver): any holder advertises itself under the folder key
        // and a browser resolves providers by that key — exactly like sha256 files.
        try {
          final store = _relayStore;
          if (store != null) {
            _folderRelay = FolderRelay(
              store: store,
              publishProvider: (key) async {
                await _files?.publishKey(key, capacity: selfCapacity);
              },
              resolveProviders: (key) async =>
                  (await _files?.resolveProviders(key)) ?? const [],
              queryProvider: (p, f) async =>
                  (await _relay?.query(
                    p,
                    f,
                    timeout: const Duration(seconds: 12),
                  )) ??
                  const [],
              log: (m) => LogService.instance.add('RNS/folders: $m'),
            );
            _folders = FolderService(
              keystore: FolderKeystore.open(folderStorePath ?? ':memory:'),
              publish: (ev) => relayPublish(ev.toJson()),
              query: (f) => _folderRelay!.query(f),
              adminPrivHex: _profilePrivHex,
              log: (m) => LogService.instance.add('RNS/folders: $m'),
            );
            _subs = FolderSubscriptions.open(subscriptionsPath ?? ':memory:');
            _diskMgr = DiskFolderManager(
              folders: _folders!,
              localState: _localFolderState,
              publishFolderProvider: (fid) => _folderRelay!.publish(fid),
              publishFileProvider: (sha, pieces) async {
                await _files?.publishKey(sha,
                    capacity: selfCapacity, manifestHash: pieces);
              },
              registerSource: (src) => _composite?.add(src),
              unregisterSource: (src) => _composite?.remove(src),
              // The piece-hash list of a published file is stored like any other
              // blob and named (signed) by the addFile op. Downloaders fetch it
              // by that sha, which is what authenticates every piece hash in it.
              storePieceHashes: (blob) async {
                final src = fileServeSource;
                if (src is! MediaFileSource) return null;
                try {
                  final token = await src.archive.putBytesAsync(blob, 'pieces');
                  final sha = MediaRef.parse(token)?.sha256 ?? '';
                  final hex = sha.isEmpty ? null : MediaRef.b64uToHex(sha);
                  if (hex == null || hex.length != 64) return null;
                  // Advertise it: a downloader must be able to FIND the list, or
                  // the file falls back to a whole-file fetch for no reason.
                  final shaB = _bytesFromHex(hex);
                  if (shaB != null) {
                    await _files?.publishKey(shaB, capacity: selfCapacity);
                  }
                  return hex;
                } catch (e) {
                  LogService.instance.add(
                    'folders: could not store a piece-hash list: $e',
                  );
                  return null;
                }
              },
              registryPath: diskFoldersPath ?? ':memory:',
              indexFiles: (folderId, files) {
                final di = _diskIndex;
                if (di == null) return;
                di.replaceFolder(folderId, [
                  for (final f in files)
                    DiskIndexEntry(
                      f.sha,
                      f.path,
                      f.size,
                      f.mtimeMs,
                      folderId,
                      f.name,
                    ),
                ]);
              },
              log: (m) => LogService.instance.add('RNS/folders: $m'),
            );
            _diskMgr!.defaultDownloadRoot = _defaultDownloadRoot();
            await _diskMgr!.load();
          }
        } catch (e) {
          LogService.instance.add('RNS/folders: disabled ($e)');
          _folders = null;
          _folderRelay = null;
          _diskMgr = null;
          _subs = null;
        }

        // A progress bar redraws when a fetch's bytes move, not on a timer.
        _files?.onFetchProgress = (h) => onFileFetchProgress?.call(h);
        // The shared file directory is a station's work: on battery this
        // node keeps no records for others, publishes to nobody and answers
        // no caller, until the charger is in (applyPowerProfile publishes
        // what waited). A lookup is somebody's wish: with nobody looking, a
        // wanted file is asked of the holders the archives named, and no
        // further (performance.md 8.62).
        _files?.dht
          ?..takesPart = (() => PowerState.instance.worksForOthers)
          ..asksAround = (() =>
              PowerState.instance.worksForOthers || CoreHost.anyoneLooking());
        // Who was told "I have it" comes to fetch it, whatever the battery.
        XprsFileServer.instance.onAccepted =
            () => _files?.expectCallers(const Duration(minutes: 5));
        XprsGiving.instance.onComing = (d) => _files?.expectCallers(d);

        // Auto-configure the serving budget + advertised capacity from the device
        // situation (charger + Wi-Fi => unlimited; cellular => off/sparing; etc.).
        await CapacityGovernor.instance.start(
          apply: (p) {
            selfCapacity = p.capacity;
            final q = _files?.serveQuota;
            if (q != null) {
              p.applyTo(q);
              // Bandwidth belongs to the owner of this device. The people they
              // follow (and their own other devices) are unmetered — handing
              // their data back to them is the whole reason we kept it. Everyone
              // else shares one budget, and on cellular that budget is zero.
              q.trustOf = _requesterTrust;
              q.decided = (sha, bytes) =>
                  XprsGiving.instance.mayLeave(HEX.encode(sha), bytes);
              q.onPurpose = (sha) =>
                  sharedOnPurpose?.call(HEX.encode(sha)) ?? false;
              q.strangerDailyBudgetBytes = p.capacity == kCapCellular
                  ? 0
                  : (PreferencesService.instanceSync?.strangerServeMb ?? 512) *
                        1024 *
                        1024;
            }
            // Keep the physical profile honest: one sample per hour of whether
            // this device actually had power. poweredPct is then an observation,
            // not a boast (docs/NOSTR.md — observed beats claimed).
            NodeProfileService.instance.sample(
              powered: p.unlimited || p.servingAllowed,
            );
            _relayRole?.applyCapacity(p);
            // An archiver keeps sealed LXMF mail for others too (lxmf.md 3).
            _applyPropagationNode();
            // The same gate promotes this node to a transport hub for its
            // neighbours (and demotes it when the charger goes).
            unawaited(_applyHubRole(p.unlimited).catchError((Object e) {
              LogService.instance.add('RNS: hub role change failed: $e');
            }));
            // Keep the responder answering queries (so peers can fetch our published
            // profile/notes) regardless of capacity; only the heavy hosting role is
            // capacity-gated, via admitEvent.
            if (_relay != null) {
              _relay!.serve =
                  PreferencesService.instanceSync?.hostEnabled ?? true;
            }
          },
        );

        // Re-index owned disk folders so on-disk edits get signed + synced. Runs
        // even before/without a connection, so local browsing reflects disk edits
        // and the changes upload as soon as a link comes up.
        _diskSyncTimer?.cancel();
        // A station walks its folders every minute. A phone on battery is
        // not publishing them (8.20), and the walk — an isolate per folder,
        // every file stat'ed — was 1,440 a day per folder for a listing
        // nobody was pulling; it walks only while the screen is on, which is
        // when its owner may be editing them (docs/performance.md 8.23).
        _diskSyncTimer = Timer.periodic(const Duration(seconds: 60), (_) {
          if (_diskMgr == null) return;
          if (PowerState.instance.profile.value == PowerProfile.normal &&
              PowerState.instance.tier.value != PowerTier.active) {
            return;
          }
          _diskMgr!.syncAll();
        });

        // Tier-aware retention sweep: drop hosted stranger text past its retention
        // age (our own + followed text are never pruned). Hourly is plenty; the
        // LXMF mailbox + media archive get their own sweeps.
        _hostPruneTimer?.cancel();
        _hostPruneTimer = Timer.periodic(const Duration(hours: 1), (_) {
          final store = _relayStore;
          if (store == null) return;
          final days =
              PreferencesService.instanceSync?.hostStrangerRetentionDays ??
              1825;
          try {
            final n = store.pruneHosted(strangerMaxAge: Duration(days: days));
            if (n > 0) {
              LogService.instance.add('RNS/relay: pruned $n stranger note(s)');
            }
            store.sfPrune();
            // Tier-aware media eviction: drop hosted stranger blobs past retention,
            // and, only under ceiling pressure, followed-people's media (largest
            // first). Our own media (hosted=0) is never in this inventory.
            final src = fileServeSource;
            if (src is MediaFileSource) {
              final inv = src.archive.hostedInventory();
              if (inv.isNotEmpty) {
                final items = [
                  for (final r in inv)
                    StoredItem(
                      r.sha,
                      Tier.values[r.tier.clamp(0, 2)],
                      r.bytes,
                      r.receivedAtMs,
                      true,
                    ),
                ];
                final del = planEviction(
                  items,
                  hostQuota(),
                  nowMs: DateTime.now().millisecondsSinceEpoch,
                );
                for (final id in del) {
                  src.archive.delete(id);
                }
                if (del.isNotEmpty) {
                  LogService.instance.add(
                    'RNS/host: evicted ${del.length} hosted blob(s)',
                  );
                }
              }
            }
          } catch (_) {}
        });

        // Persistent observed-node cache (path chosen by the app — the reticulum
        // wapp's data folder). Load the durable first-seen map so restarts keep
        // the true first-seen, and flush dirty nodes on a slow timer.
        if (observedStorePath != null && _obStore == null) {
          final st = ObservedStore(observedStorePath!);
          if (st.open()) {
            _obStore = st;
            // The known peers (without waiting for their announces), the
            // batch write, the counts and the first-seen map on the
            // store's own thread, once it is up: started before them, or
            // both were read here (performance.md 8.41).
            _obCountedMs = DateTime.now().millisecondsSinceEpoch;
            unawaited((_obWorkerUp = st.startWorker()).then((_) async {
              await _seedPeersFromStore();
              // A node heard meanwhile was given "now"; the stored first
              // sighting is older and wins.
              // Tens of thousands of them: in slices, with a turn for
              // everybody else between (performance.md 8.69).
              final slice = Stopwatch()..start();
              for (final MapEntry(key: id, value: seen)
                  in (await st.loadFirstSeenSoon()).entries) {
                final had = _firstSeenByHex[id];
                if (had == null || seen < had) _firstSeenByHex[id] = seen;
                if (slice.elapsedMilliseconds < 8) continue;
                await Future<void>.delayed(Duration.zero);
                slice.reset();
              }
              LogService.instance.add('RNS: observed cache: ${_firstSeenByHex.length} known');
              _obStats = await st.statsSoon();
            }).catchError((Object _) {}));
            _obFlushTimer = Timer.periodic(
              const Duration(seconds: 20),
              (_) => _flushObserved(),
            );
            LogService.instance.add(
              'RNS: observed cache at $observedStorePath',
            );
          }
        }

        _localReady = true;
      } // end if (!_localReady)

      // ── Network interface: (re)connect to the bootstrap. Cheap now that local
      // services exist — a failed connect is just retried, no rebuild/rescan. ──
      switch (mode) {
        case 'tcpserver':
          // A node that accepts clients IS a transport for them: without
          // this, two stations dialled into the same server could not hear
          // each other's announces at all -- each ESP32 archiver announced
          // serve:archive into a socket and nobody else ever learned it.
          // transportId is what tags the rebroadcast as HEADER_2, per RNS.
          _transport!.transportId = _id!.hash;
          // Promoted first (on mains, the hub role binds the LAN hub on its
          // port): the same port is the same listener, not a second bind.
          if (_lanHub != null && _lanHub!.port == port) {
            try {
              await _lanHubBinding;
            } catch (_) {}
            if (_lanHub != null) {
              _server = _lanHub;
              break;
            }
          }
          _server = RnsTcpServerInterface(
            port: port,
            transport: _transport!,
            onPacket: _onInbound,
            log: (m) => LogService.instance.add('RNS/tcps: $m'),
            // Dual-protocol port (docs/XPRS.md section 24.4): a connection
            // whose first byte is not the HDLC flag speaks XPRS as text.
            onPlainText: XprsTcp.attach,
          );
          await _server!.bind();
          break;
        case 'tcpclient':
          await _attachTcpUplink(host, port);
          break;
        case 'ble':
          if (!CoreHost.radioAllowed()) {
            throw StateError('Bluetooth not granted on this host');
          }
          final radio = CoreHost.newGattRnsRadio();
          if (radio == null) throw StateError('no BLE GATT radio on this host');
          final b = RnsBleInterface(
            radio: radio,
            onPacket: (raw) => _onInbound(raw, 'ble'),
            log: (m) => LogService.instance.add('RNS/ble: $m'),
          );
          _transport!.addInterface(b);
          _ifaces.add(b);
          break;
        case 'ble5':
          if (!CoreHost.radioAllowed()) {
            throw StateError('Bluetooth not granted on this host');
          }
          final radio = CoreHost.newBle5RnsRadio();
          if (radio == null || !await radio.supported()) {
            throw StateError('BLE5 extended advertising unsupported');
          }
          await radio.startScan();
          _bleRadios.add(radio);
          final b5 = RnsBleInterface(
            radio: radio,
            label: 'ble5', // must match the inbound `via` tag — see above
            onPacket: (raw) => _onInbound(raw, 'ble5'),
            log: (m) => LogService.instance.add('RNS/ble5: $m'),
          );
          _transport!.addInterface(b5);
          _ifaces.add(b5);
          break;
        default:
          throw StateError('unknown mode $mode');
      }

      // Edge-bridge: an internet-connected node ALSO brings up its BLE radio and
      // relays BLE-side peers onto the hubs, so a BLE-only phone becomes
      // reachable from across the world (A —BLE→ us —TCP→ hubs → C). Automatic
      // and non-fatal: skipped where BLE5 is unsupported (e.g. desktop), leaving
      // a normal leaf. BLE-only nodes (ble/ble5 modes) are the leaf being
      // bridged, so they don't add a second BLE interface here.
      if (mode == 'tcpclient' || mode == 'tcpserver') {
        await _enableBleBridge();
      }

      // Local loopback gateway: let other XPRS apps on this device share this
      // node (one identity, one set of uplinks) instead of each binding their
      // own ports. Loopback-only and non-fatal if the port is taken.
      if (localGateway && _gateway == null) {
        try {
          final g = RnsTcpServerInterface(
            port: localGatewayPort,
            bindHost: '127.0.0.1',
            transport: _transport!,
            onPacket: _onInbound,
            shared: false,
            log: (m) => LogService.instance.add('RNS/gw: $m'),
            // The same dual-protocol contract as the public port (24.4), so
            // a local tool can speak XPRS text to its own node.
            onPlainText: XprsTcp.attach,
          );
          await g.bind();
          _gateway = g;
          LogService.instance.add(
            'RNS: local gateway on 127.0.0.1:$localGatewayPort',
          );
        } catch (e) {
          LogService.instance.add('RNS: local gateway unavailable: $e');
        }
      }

      // LAN auto-peering: a UDP broadcast interface so co-located XPRS
      // devices (same Wi-Fi/LAN) discover each other and exchange announces +
      // links DIRECTLY — without depending on the public hub to cross-forward
      // between its clients (which it doesn't). This is what makes media fetch
      // and FEED backfill work between devices on the same network even with no
      // always-on relay. Best-effort + non-fatal (e.g. no UDP on the platform).
      if (_lan == null && XprsLan.enabled && mode != 'ble' && mode != 'ble5') {
        try {
          final lan = RnsLanInterface(
            port: _lanDiscoveryPort,
            onPacket: (raw) => _onInbound(raw, 'lan'),
            log: (m) => LogService.instance.add('RNS/lan: $m'),
            label: 'lan',
          )
            // Who exists, for a neighbour with no hub: the announce that
            // carries a callsign, a station's address, a room being joined.
            // Not the LXMF one: that is every LXMF user of the public
            // network, thousands a minute to a phone in a pocket. A
            // neighbour that needs one asks, and is answered
            // (performance.md 8.54).
            ..overlayNames = {
              _hex(RnsDestination.nameHash(_app, _aspects)),
              _hex(RnsDestination.nameHash(_app, _aspectsWapp)),
              _hex(RnsDestination.nameHash(_rvApp, _rvAspects)),
            };
          await lan.bind();
          _lan = lan;
          _transport!.addInterface(lan);
          _ifaces.add(lan);
          LogService.instance.add(
            'RNS: LAN on UDP $_lanDiscoveryPort (announce bcast + unicast data)',
          );
        } catch (e) {
          LogService.instance.add('RNS: LAN auto-peering unavailable: $e');
        }
      }

      _up = true;
      _startedAt ??= DateTime.now();
      _wireBeaconAddresses();
      await announce(announceName);
      await _announceServiceDests();

      // Validate the bootstrap really speaks Reticulum before declaring "up": a
      // live hub floods cryptographically-signed announces; a wrong/dead/non-RNS
      // endpoint (e.g. a web server that accepts the TCP connect) never will.
      // We announce first so even a quiet hub routes traffic back to us.
      if (mode == 'tcpclient' &&
          !await _awaitRnsTraffic(const Duration(seconds: 8))) {
        LogService.instance.add(
          'RNS: $host:$port connected but spoke no Reticulum — trying next',
        );
        _up = false;
        for (final i in _ifaces) {
          _transport?.removeInterface(i);
        }
        for (final c in _clients) {
          // ignore: discarded_futures
          c.close();
        }
        _clients.clear();
        _connectedHubs.clear();
        _ifaces.clear();
        return false;
      }

      LogService.instance.add(
        'RNS: node up mode=$mode id=${_id!.hexHash} dest=$destHex',
      );
      _upWait?.complete();
      _upWait = null;
      // Warm-start discovery from the persistent peer cache: seed the DHT overlay
      // and pull paths to the steadiest known XPRS nodes first, so folder/file
      // discovery works within seconds instead of waiting minutes for live
      // announces to converge.
      unawaited(_warmStartFromCache());
      _scheduleAnnounce();
      _lanBeaconTimer?.cancel();
      // Ticks at the fast cadence; the beacon itself goes when it is due at
      // the cadence of the moment (the pump below does the same).
      _lanBeaconTimer = Timer.periodic(
        const Duration(seconds: 90),
        (_) {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - _lastLanBeaconMs >= _lanBeaconEveryMs) {
            unawaited(_lanBeacon());
          }
        },
      );
      // …and a second, un-throttleable clock for the same job. On Android the
      // Dart timer above stops firing once the screen goes off; the foreground
      // service's native heartbeat does not. Both call the same pump, which
      // no-ops unless we are actually overdue.
      CoreHost.keepAlive.addTickListener(pumpAnnounce);
      // The station's clocks: DHT republish, auto-sync, profile retries. A
      // normal-profile phone (on battery) arms none of them; the profile
      // switch arms them when the charger arrives (applyPowerProfile).
      if (PowerState.instance.profile.value == PowerProfile.station) {
        _armStationTimers();
      }
      // Hub-uplink watchdog: a connected hub floods signed announces nonstop, so
      // a stretch of total silence while "up" means the uplink died — typically a
      // network change (Wi-Fi⇄cellular, AP roam) that kills the socket without a
      // clean FIN. Reconnect on that silence (the socket onDisconnect handles the
      // clean-close case faster). Only the tcpclient uplink needs this.
      _linkWatchdog?.cancel();
      _linkWatchdog = null;
      if (mode == 'tcpclient') {
        _lastInboundPerVia.clear();
        _reachHighWater = 0;
        _reachZeroSinceMs = 0;
        _armLinkWatchdog();
      }
      return true;
    } catch (e) {
      LogService.instance.add('RNS: start error: $e');
      // Only the connect attempt failed — keep the local services (disk folders
      // stay usable offline) and just clean up the half-open interface so the
      // next retry reconnects without rebuilding or re-scanning anything.
      try {
        await _server?.close();
        await _lanHub?.close();
        _lanHub = null;
        _hubPromoted = false;
      } catch (_) {}
      try {
        await _gateway?.close();
      } catch (_) {}
      _server = null;
      _gateway = null;
      for (final c in _clients) {
        // ignore: discarded_futures
        c.close();
      }
      _clients.clear();
      _connectedHubs.clear();
      _ifaces.clear();
      _up = false;
      return false;
    } finally {
      _starting = false;
    }
  }

  /// Load the persisted node identity (64-byte private key at [identityPath]),
  /// or generate one and save it. Keeps the device's Reticulum address stable
  /// across restarts so peers don't have to re-learn it every launch.
  Future<RnsIdentity> _loadOrCreateIdentity() async {
    final path = identityPath;
    if (path != null && path.isNotEmpty) {
      try {
        // SecureProfileFile: the 64-byte private key is encrypted at rest
        // when the profile is encrypted, plain file otherwise.
        final prv = SecureProfileFile.readBytes(path);
        if (prv != null && prv.length == 64) {
          final id = await RnsIdentity.fromPrivateKey(Uint8List.fromList(prv));
          LogService.instance.add('RNS: loaded identity ${id.hexHash}');
          return id;
        }
      } catch (e) {
        LogService.instance.add(
          'RNS: identity load failed ($e) — regenerating',
        );
      }
    }
    final id = await RnsIdentity.generate();
    final prv = id.getPrivateKey();
    if (path != null && path.isNotEmpty && prv != null) {
      try {
        SecureProfileFile.writeBytes(path, prv);
        LogService.instance.add('RNS: new identity ${id.hexHash} (saved)');
      } catch (e) {
        LogService.instance.add('RNS: identity save failed ($e)');
      }
    }
    return id;
  }

  /// Wait up to [window] for at least one verified inbound RNS announce — proof
  /// the freshly-connected interface is genuinely talking Reticulum. Returns as
  /// soon as one arrives. Bails early if the node was torn down.
  ///
  /// Woken by the announce itself ([_onValidatedAnnounce] completes
  /// [_rxAnnounceWaiter]) or by the node going down ([_rxAnnounceAbort]); it
  /// used to look at the counter every 200 ms.
  Future<bool> _awaitRnsTraffic(Duration window) async {
    _rxAnnounceAbort(); // one wait at a time: an older one ends unanswered
    final w = _rxAnnounceWaiter = Completer<bool>();
    try {
      return await w.future.timeout(window, onTimeout: () => false);
    } finally {
      if (identical(_rxAnnounceWaiter, w)) _rxAnnounceWaiter = null;
    }
  }

  Completer<bool>? _rxAnnounceWaiter;

  /// The node went down (or a newer wait began): the waiting bootstrap fails.
  void _rxAnnounceAbort() {
    final w = _rxAnnounceWaiter;
    _rxAnnounceWaiter = null;
    if (w != null && !w.isCompleted) w.complete(false);
  }

  /// The name our `lxmf.delivery` announce carries, what Sideband and
  /// NomadNet show (2026-12-14). The Bridges page sets it ("nick CALLSIGN"
  /// from the profile, or the owner's own); unset, the callsign as before.
  /// Only this announce: the XPRS announce keeps the bare callsign, which
  /// readers take only without a space. The callsign is always the last
  /// word, so every reader finds it (lxmfCallOf).
  String Function()? lxmfDisplayName;

  /// The name [lxmfDisplayName] gives, ending in our callsign; the callsign
  /// alone when there is none.
  String get lxmfAnnounceName =>
      lxmfNameWith(_announceText, lxmfDisplayName?.call());

  /// [name] ending in [callsign] (appended when its last word is another),
  /// whitespace folded; [callsign] alone when [name] is empty.
  static String lxmfNameWith(String callsign, String? name) {
    final call = callsign.trim();
    final n = (name ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
    if (n.isEmpty) return call;
    if (!xprsIsCallsignShaped(call) ||
        lxmfCallOf(n).toUpperCase() == call.toUpperCase()) {
      return n;
    }
    return '$n $call';
  }

  /// [lxmfDisplayName] now gives another name: announced again, paced like
  /// every requested announce ([announce]).
  void lxmfNameChanged() {
    if (_up) unawaited(announce(_announceText));
  }

  /// Announce our destination carrying [text] as app_data — a one-to-many
  /// "chat" message. One transmission per interface; peers reassemble + record.
  Future<void> announce(String text) async {
    if (!_up || _id == null) return;
    _announceText = text; /* remember for the periodic re-announce */
    // Never burst. A public hub enforces announce_rate_target per destination
    // and, past announce_rate_grace, adds announce_rate_penalty: hours in which
    // this node's announces sit behind everyone else's, so a peer never learns
    // its path. Measured: an API driven to re-announce every few seconds left
    // two phones unable to see each other at all. The periodic re-announce is
    // the paced one; a requested burst collapses to a single announce.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastRequestedAnnounceMs < _announceMinGap.inMilliseconds) {
      LogService.instance.add('RNS: announce throttled '
          '(min ${_announceMinGap.inSeconds}s between requests, hub grace)');
      return;
    }
    _lastRequestedAnnounceMs = nowMs;
    // Piggyback our relay/archiver announcement (role, services, hardware
    // capacity, pubkey, optional coords) onto the CHAT announce — the one that
    // reliably survives the public hubs' announce rate-limiting. The dedicated
    // relay-dest announce is frequently dropped, so peers never learned each
    // other were archivers (sync had no partner). Format: callsign, a NUL, then
    // the msgpack RelayAnnouncement. A node with no relay role sends the plain
    // callsign, unchanged.
    final csBytes = utf8.encode(text);
    final relayData = _relayRole?.announcementAppData();
    final Uint8List appData;
    // Guard the announce MTU: the callsign announce MUST keep propagating even
    // if the relay payload is large. If the combined app_data would risk the
    // packet budget, send the callsign alone (the dedicated relay-dest announce
    // still carries the role separately).
    if (relayData != null &&
        relayData.isNotEmpty &&
        csBytes.length + 1 + relayData.length <= 380) {
      appData = Uint8List(csBytes.length + 1 + relayData.length)
        ..setRange(0, csBytes.length, csBytes)
        ..[csBytes.length] = 0
        ..setRange(csBytes.length + 1, csBytes.length + 1 + relayData.length,
            relayData);
    } else {
      appData = Uint8List.fromList(csBytes);
    }
    final pkt = await RnsAnnounceBuilder.build(
      _id!,
      _app,
      _aspects,
      appData: appData,
    );
    _transport!.sendAnnounce(pkt.pack(), pkt.destHash);
    LogService.instance.add('RNS: announced "$text"');
  }

  /// Announce our FILES and DHT destinations so transport nodes (rnsd) learn a
  /// route to them and peers can open file/DHT links to us across the network.
  /// (The chat dest is announced separately by [announce] with the callsign.)
  /// Store-and-forward hosting: a peer asks us to keep a blob.
  DepositVerdict _depositOffer(Uint8List sha, int size, String ext,
      String pubHex, String sigHex, String linkIdHex) {
    if (!hostingActive) {
      return const DepositVerdict.reject('not hosting');
    }
    final src = fileServeSource;
    if (src is! MediaFileSource) {
      return const DepositVerdict.reject('no archive');
    }
    // Verify the compact NOSTR auth binds this depositor to this blob.
    final shaHex = _hex(sha);
    final msg = depositAuthMessageHex(shaHex);
    if (!NostrCrypto.schnorrVerify(msg, sigHex, pubHex)) {
      return const DepositVerdict.reject('bad deposit auth');
    }
    final tier = tierOf(
      pubHex,
      selfPubHex: selfPubHex,
      followsHex: _mirroredAuthors,
    );
    final totals = src.archive.hostedTotals();
    final u = _relayStore?.hostUsage();
    final d = admit(
      tier,
      size,
      isMedia: true,
      totalHostedBytes: totals.totalHostedBytes,
      strangerHostedBytes: totals.strangerBytes,
      strangerNotesThisMonth: u?.strangerNotesThisMonth ?? 0,
      q: hostQuota(),
    );
    if (!d.ok) return DepositVerdict.reject(d.reason);

    // The Archiver's own contract with its owner, on top of the host
    // quota. The LINK matters here: a peer that reached us over the LAN,
    // Bluetooth or LoRa has no route to anywhere else, and its data dies
    // if we refuse it — so those links get in on the strength of the
    // link alone, if the owner offered them. Everything else has to be
    // something the owner actually volunteered for (docs/NOSTR.md).
    final policy = ArchiverService.instance.policy;
    if (policy.isArchiving) {
      // The link IS the policy. We recorded the arrival interface when
      // the packet came in (_noteLinkVia), so a peer that reached us
      // over the LAN, Bluetooth or LoRa is recognised as what it is: a
      // peer with no route to anywhere else, whose data dies if we
      // refuse it. An unknown link is read as "the internet" — the
      // conservative default, because the direct-link exception is
      // generous and must never be granted by accident.
      final via = ArchiverService.arrivedOver(
        linkIdHex.isEmpty ? null : interfaceOfLink(linkIdHex),
      );
      final verdict = admitToArchive(
        policy: policy,
        tier: tier,
        bytes: size,
        usedBytes: totals.totalHostedBytes,
        via: via,
        // A station that chose this archiver (its
        // `t:mailbox hold:` names us) hands it the files of
        // its public posts once, for the others to copy
        // (archiver.md, "Attachments of public messages").
        authorFollowed: tier == Tier.followed ||
            XprsArchive.instance
                .hasActiveDecl(_derivedCallsign(pubHex)),
      );
      if (!verdict.accept) {
        // A refusal always says why: a node that goes silent when it is
        // full teaches its neighbours nothing, and they keep trying.
        return DepositVerdict.reject(verdict.reason);
      }
    }
    return DepositVerdict.accept(tier.index, pubHex, ext);
  }

  /// The port a server answers "from where do you see me?" on
  /// (stun_server_io.dart), the usual one.
  static const int stunPort = 3478;

  /// Who tells a device how it is seen from outside: our own hub.
  static const List<String> directStun = ['$kXprsPrimaryHost:$stunPort'];

  /// The owner's switch for direct lanes ([PreferencesService.directLanes]).
  /// Off closes what is open.
  void setDirectLanes(bool on) {
    PreferencesService.instanceSync?.directLanes = on;
    _files?.plane?.direct = on;
  }

  /// Everything that carries file bytes in an isolate of its own
  /// (reticulum-dart file_plane.dart, docs/performance.md 8.45): this one
  /// draws. Null in a browser, where the node does it here.
  Future<FilePlane?> _startFilePlane(FileTransferNode node) => FilePlane.spawn(
        FilePlaneHost(
          identity: node.identity,
          transport: _transport!,
          source: node.source,
          quota: node.serveQuota,
          onPacket: _onInbound,
          requestPath: node.requestPathNow ?? node.requestPath,
          onServed: node.onServed,
          onDepositOffer: _depositOffer,
          onDepositStore: node.onDepositStore,
          onProgress: node.noteProgress,
          partialDir: partialStoreDir,
          direct: PreferencesService.instanceSync?.directLanes ?? true,
          stun: directStun,
          log: (m) => LogService.instance.add('RNS/$m'),
          onLoad: (l) => LogService.instance.add('perf: rns-files '
              'busy=${l.busyMs}ms in=${l.inBytes} pieces=${l.ranges} '
              'served=${l.served} (its own isolate)'),
        ),
      );

  Future<void> _announceServiceDests() async {
    if (!_up || _id == null) return;
    // No xprs/dht announce: DHT RPC rides the chat dest now (the dht dest is
    // never dialled), and overlay membership is learned from the chat/files
    // announces. Dropping it removes one of the per-cycle service announces so the
    // ones that matter are less likely to hit the hubs' announce budget. The
    // Kademlia node id is still derived from xprs/dht locally — it needs no
    // announce.
    for (final aspects in [_aspectsFiles]) {
      final pkt = await RnsAnnounceBuilder.build(
        _id!,
        _app,
        aspects,
        appData: Uint8List(0),
      );
      _transport!.sendAnnounce(pkt.pack(), pkt.destHash);
    }
    // xprs/wapp itself, tag only. Wires no longer ride announces onto the
    // hubs ([wappBroadcast]), and a station answering us addresses this
    // destination through its hub, which needs a path to it.
    final wapp = await RnsAnnounceBuilder.build(
      _id!,
      _app,
      _aspectsWapp,
      appData: Uint8List.fromList([4, ...utf8.encode('xprs')]),
    );
    _transport!.sendAnnounce(wapp.pack(), wapp.destHash);
    await _announceLxmfDests();
    // Announce our relay role + interest set so peers can find/rank us.
    await _announceRelayDest();
  }

  /// Announce our LXMF delivery + propagation destinations so peers (and other
  /// LXMF clients, e.g. Sideband/NomadNet) can route messages to us, and so a
  /// path request for either can be answered by the hub we're attached to. Split
  /// out so the rendezvous re-announce can keep these fresh at a FAST cadence
  /// while we have joinable circles — a short-code applicant resolves our beacon
  /// quickly but then must PATH-REQUEST our delivery dest to push its join
  /// request, and the normal 30s–5min service-announce cadence is too slow.
  Future<void> _announceLxmfDests() async {
    if (!_up || _id == null || _transport == null) return;
    _applyPropagationNode();
    // Aired when built, never awaited: both are stamped, and a destination's
    // first stamp (2^25 hashes, kept per identity after) took a fresh
    // server's start past a minute at random, with no hub attached and
    // nothing announced until it was done (2026-12-14, tool/lxmf).
    unawaited(_lxmfAnnounces((pkt) => _transport?.sendAnnounce(pkt.pack(), pkt.destHash)));
  }

  /// Build the two LXMF announces (delivery, propagation) and hand each to
  /// [send] as soon as it is built.
  Future<void> _lxmfAnnounces(void Function(RnsPacket pkt) send) async {
    try {
      final id = _id;
      if (id == null) return;
      send(await RnsAnnounceBuilder.build(
        id,
        kLxmfApp,
        kLxmfDeliveryAspects,
        appData: Uint8List.fromList(utf8.encode(lxmfAnnounceName)),
      ));
      send(await RnsAnnounceBuilder.build(
        id,
        kLxmfApp,
        kLxmfPropagationAspects,
        appData: _lxmf?.propagationAnnounceData(),
        // Python RNS 1.6.2 (Sideband, NomadNet) drops an unstamped announce;
        // nothing of ours reads this one's app_data, so it is stamped now,
        // ahead of the fleet switch (RnsStamps.stampAnnounces).
        forceStamp: _lxmf?.propagationNode != null,
      ));
    } catch (e) {
      LogService.instance.add('RNS: LXMF announce failed: $e');
    }
  }

  /// The LXMF destinations, aired on ONE interface instead of every one.
  ///
  /// Presence is not reachability: a peer that has only heard our identity
  /// announce still cannot address a message to us — it needs the LXMF
  /// delivery destination. On a Bluetooth-only link these are the two packets
  /// that decide whether the device next to you can be written to at all, so
  /// they ride the frequent local beacon rather than the five-minute wide
  /// cadence, and they never touch a hub uplink.
  Future<void> _announceServiceDestsOn(RnsInterface iface) async {
    if (!_up || _id == null) return;
    _applyPropagationNode();
    unawaited(_lxmfAnnounces((pkt) => iface.send(pkt.pack())));
  }

  /// Announce the relay destination carrying our role/capacity/interest summary
  /// (RelayAnnouncement). Peers collect these into their RelayDirectory.
  /// Record a peer's relay/archiver role from a RelayAnnouncement [appData],
  /// whether it arrived on the dedicated relay dest OR piggybacked on the chat
  /// announce. Shared so both paths converge the archiver directory identically.
  void _observeRelayAnnouncement(
    RnsIdentity identity,
    Uint8List appData,
    int hops,
  ) {
    final e = _relayDir.observe(identity, appData, hops: hops);
    // Being able to SEE the other archivers is the precondition for syncing with
    // them. Logged once per peer per role change, not per announce — a hub flood
    // must not become a log flood.
    if (e != null) {
      final id = _hex(identity.hash).substring(0, 8);
      final role = e.announcement.isArchiver ? 'archiver' : 'leaf';
      if (_relaySeenRole[id] != role) {
        _relaySeenRole[id] = role;
        LogService.instance.add(
          'relay: heard $role $id '
          '(${_relayDir.archivers().length} archiver(s) known)',
        );
      }
    }
    // If this relay belongs to a followed author we couldn't reach before, its
    // npub→identity is now known — try fetching its profile.
    final pk = e?.announcement.pubkey;
    if (pk != null && _follows.contains(pk.toLowerCase())) {
      _maybeFetchFollowedProfileByPub(pk.toLowerCase());
    }
  }

  Future<void> _announceRelayDest() async {
    if (!_up || _id == null || _relayRole == null) return;
    _relayRole!.selfPubkey = selfPubHex; // advertise our npub for profile fetch
    final pkt = await RnsAnnounceBuilder.build(
      _id!,
      kRelayApp,
      kRelayAspects,
      appData: _relayRole!.announcementAppData(),
    );
    _transport!.sendAnnounce(pkt.pack(), pkt.destHash);
  }

  static const List<String> _aspectsFiles = kFilesAspects;
  static const List<String> _aspectsDht = kDhtAspects;

  // ── Wapp datagram channel ───────────────────────────────────────────────────

  /// Start queueing inbound datagrams for wapp [tag] (the calling wapp's id).
  /// Idempotent; call again on each wapp load.
  ///
  /// Anything that arrived for this tag while the wapp was not loaded is handed
  /// over here, oldest first. That mail used to be dropped: an unregistered tag
  /// meant a null queue, and the router still reported the datagram as
  /// delivered.
  void wappRegister(String tag) {
    final q = _wappInbox.putIfAbsent(tag, () => []);
    final held = WappMailbox.instance.drain(tag);
    if (held.isEmpty) return;
    q.addAll(held.map((e) => e.toDrainMap()));
    while (q.length > 1024) {
      q.removeAt(0);
    }
    LogService.instance
        .add('RNS/wapp: handed ${held.length} stored datagram(s) to "$tag"');
  }

  /// Stop queueing for [tag] and drop any buffered datagrams.
  void wappUnregister(String tag) => _wappInbox.remove(tag);

  /// Asked to start a wapp that has mail waiting. Set by the wapp layer (the
  /// node has no business knowing how a wapp is loaded); a null hook simply
  /// means the datagram waits in the mailbox until something starts the wapp.
  void Function(String tag)? onWappWanted;

  /// Queue one inbound datagram for [tag]: straight to the running wapp, else
  /// to the durable mailbox, and ask for the wapp to be started.
  ///
  /// [via] is the interface label the datagram arrived on. It is carried all
  /// the way to the wapp (as `via`, in the bearer vocabulary) because the wapp
  /// has no other way to know: the Reticulum lane is where a datagram is
  /// HANDED OVER, not where it travelled, and dropping the label here is what
  /// made a message from the board on the bench -- over Bluetooth, ESP-NOW,
  /// LoRa or the LAN -- announce itself to the reader as "Reticulum".
  void _deliverWappDatagram(String tag, String from, Uint8List payload,
      {String via = '', int wireHops = 0}) {
    final bearer = rnsIfaceBearer(via, wireHops: wireHops);
    // Core tap for XPRS off the hub lane: archived under the mailbox-
    // declaration rule (docs/XPRS.md sections 13.12 and 12.3), never shown
    // as an air sighting. The wapp inbox below still gets its copy.
    if (tag == 'xprs' && payload.length <= XprsPacket.maxReadBytes) {
      try {
        PacketGateway.instance.receiveInternet(from, payload, bearer: bearer);
      } catch (_) {}
    }
    // And TELL the wapp. Its queue is durable and read the same way as
    // before; what this removes is the second-by-second question "did
    // anything arrive", which on a quiet link is answered "no" 86,400 times a
    // day. Coalesced like every other core topic: a burst is one wake-up, and
    // the wapp drains its whole queue when it gets there.
    if (_wappInbox.containsKey(tag)) {
      CoreState.instance.changed(CoreState.datagram(tag));
    }
    final q = _wappInbox[tag];
    if (q != null) {
      q.add({
        'from': from,
        'payload': base64.encode(payload),
        'ts': DateTime.now().millisecondsSinceEpoch,
        'via': bearer,
      });
      while (q.length > 1024) {
        q.removeAt(0);
      }
      return;
    }
    // The core took an XPRS wire above. A station with no wapp reading the
    // lane (a server) has lost nothing, and said "LOST" for every packet it
    // was handed: half its log.
    if (tag == 'xprs' && !WappMailbox.instance.isOpen) return;
    final kept = WappMailbox.instance.put(tag, from, payload, via: bearer);
    if (!kept) {
      LogService.instance.add(
          'RNS/wapp: datagram for "$tag" LOST — no mailbox and the wapp is not '
          'running');
      return;
    }
    LogService.instance.add(
        'RNS/wapp: stored ${payload.length}B for "$tag" (not running) — '
        'starting it');
    try {
      onWappWanted?.call(tag);
    } catch (e) {
      LogService.instance.add('RNS/wapp: on-demand start of "$tag" failed: $e');
    }
  }

  /// Broadcast [payload] to every reachable peer running wapp [tag]. Returns
  /// false if the node isn't up. The payload must fit one packet (a few hundred
  /// bytes) — larger transfers should be chunked by the wapp. Content privacy is
  /// the wapp's responsibility (encrypt before calling).
  Future<bool> wappBroadcast(String tag, Uint8List payload) async {
    if (!_up || _id == null) return false;
    // RAW app_data: [tagLen:1][tag][payload]. Earlier this JSON-wrapped a base64
    // payload, which inflated it ~33% and pushed the announce past the 500B MTU —
    // so a ~300B datagram (e.g. a join request) silently failed to send at all
    // (pack() throws inside a fire-and-forget async). Raw bytes avoid the inflation
    // so the same datagram fits one announce; we still guard the MTU and skip
    // (logging) anything too big rather than throwing into the void.
    final tagB = utf8.encode(tag);
    final appData = Uint8List(1 + tagB.length + payload.length)
      ..[0] = tagB.length & 0xff
      ..setRange(1, 1 + tagB.length, tagB)
      ..setRange(1 + tagB.length, 1 + tagB.length + payload.length, payload);
    final pkt = await RnsAnnounceBuilder.build(
      _id!,
      _app,
      _aspectsWapp,
      appData: appData,
    );
    Uint8List raw;
    try {
      raw = pkt.pack();
    } catch (_) {
      LogService.instance.add(
        'RNS/wapp: broadcast for "$tag" too big for one announce (${appData.length}B app_data) — skipped',
      );
      return false;
    }
    // Never onto a shared hub. Every wire was an announce of our xprs/wapp
    // destination, and a hub mutes a destination that announces that often
    // (RnsTransport.sendAnnounce); public traffic crosses the internet in
    // addressed copies to archivers instead (XPRS.md 12.12.2).
    _transport!.sendAnnounce(raw, pkt.destHash, uplinks: false);
    return true;
  }

  /// Drain queued inbound datagrams for wapp [tag]. Each entry is
  /// {from: identityHex, payload: base64, ts: epochMs}.
  List<Map<String, dynamic>> wappDrain(String tag) {
    final q = _wappInbox[tag];
    if (q == null || q.isEmpty) return const [];
    final out = List<Map<String, dynamic>>.from(q);
    q.clear();
    return out;
  }

  /// LXMF field key marking a message as a wapp datagram: value = [tag, payload].
  /// Lets the reliable LXMF transport (direct + store-and-forward) carry wapp
  /// datagrams ADDRESSED to a specific peer, instead of the broadcast announce
  /// channel — the receiving wapp gets them on the same [_wappInbox] queue.
  static const int _kWappLxmfField = 0xB0;

  /// Reliably deliver wapp datagram [payload] for [tag] to ONE peer's LXMF
  /// delivery dest [destHex] (direct if reachable, else held for the peer to
  /// pull). Returns true on direct delivery (false also means "stored to relay").
  ///
  /// True when a link confirmed it arrived. With [sentIsEnough], also when it
  /// went out as one unacknowledged packet, which is how a small wire to a
  /// peer on a local path always leaves: for a sender that has its own way
  /// of learning about a loss (an asker asks again), "it went out" is the
  /// answer, and "nothing went out" the failure. Read as a failure, every
  /// directed history page from n5 stopped after its 202 (212 of 252 in
  /// three hours, 2026-12-10).
  ///
  /// [proofWithin]: how long to wait for the peer's proof of such a packet
  /// before calling it unacknowledged, for a sender that would otherwise try
  /// another lane with the same words.
  Future<bool> wappSendTo(String tag, String destHex, Uint8List payload,
      {bool sentIsEnough = false,
      Duration proofWithin = Duration.zero}) async {
    if (!_up || _id == null) return false;
    return sendLxmf(
      destHex: destHex,
      fields: {
        _kWappLxmfField: [tag, payload],
      },
      sentIsEnough: sentIsEnough,
      proofWithin: proofWithin,
    );
  }

  /// One connectionless packet to [destHex], carrying [payload] as a wapp
  /// datagram, and nothing else: no link handshake, no copy held for relay, no
  /// retry ladder, no courier, no chat row. The receiver's path is the one
  /// every wapp datagram already takes (a single-packet LXMF to the delivery
  /// destination, routed to the wapp inbox), so nothing changes on that side.
  ///
  /// This is the lane for something that is sent many times and verified as a
  /// whole at the far end, a chunk of a small file (XPRS.md 7.7.6): the
  /// receiver says what it lacks and the sender re-sends that, so a lost
  /// packet costs one packet later, not a ten-second handshake now. Measured
  /// before this existed: fifty-one chunks, each awaiting a fresh link, took
  /// thirty-eight minutes.
  ///
  /// Refused, and the path requested, when we hold no path: a datagram with
  /// nowhere to go would fall back to a broadcast that no hub forwards. The
  /// caller sends that chunk again on its next pass. Refused over
  /// [kRnsEncryptedMdu]: a bigger payload needs a link, and this is not one.
  Future<bool> sendDatagramTo(String destHex, Uint8List payload,
      {String tag = 'xprs'}) async {
    final t = _transport;
    if (!_up || _id == null || t == null) return false;
    final dh = _bytesFromHex(destHex);
    if (dh == null) return false;
    final path = t.pathFor(dh);
    final rid = path?.identity;
    if (rid == null) {
      datagramsNoPath++;
      t.requestPath(dh);
      return false;
    }
    final sw = Stopwatch()..start();
    // Unsigned: the wire authenticates itself and the receiver delivers it
    // under its self-authenticating rule. One Ed25519 sign per chunk was
    // seconds on a phone.
    final msg = await LxmfMessage.create(
      destinationHash: dh,
      source: _id!,
      fields: {
        _kWappLxmfField: [tag, payload],
      },
      sign: false,
    );
    final createMs = sw.elapsedMilliseconds;
    if (msg.packed.length > kRnsEncryptedMdu) {
      datagramsTooBig++;
      return false;
    }
    // One ephemeral key per peer per ten minutes: the curve is paid once for
    // the stream, each packet gets its own IV.
    final now = DateTime.now().millisecondsSinceEpoch;
    var enc = _datagramEnc[destHex];
    if (enc == null || now - enc.$2 > 10 * 60 * 1000) {
      enc = (await rid.encryptor(), now);
      if (_datagramEnc.length >= 16) _datagramEnc.remove(_datagramEnc.keys.first);
      _datagramEnc[destHex] = enc;
    }
    final ct = enc.$1.encrypt(msg.packed);
    final encryptMs = sw.elapsedMilliseconds - createMs;
    t.sendDataTo(dh, ct);
    datagramsSent++;
    if (datagramsSent % 25 == 1) {
      LogService.instance.add('RNS: datagram ${ct.length} B -> '
          '${destHex.substring(0, 8)} via ${path!.via} (${path.hops} hops; '
          'pack $createMs ms, encrypt $encryptMs ms)');
    }
    return true;
  }

  final Map<String, (RnsEncryptor, int)> _datagramEnc = {};
  final Map<String, int> _lastPathDropMs = {};

  /// Packet-lane accounting, in /api/rns/status: what left, and why not.
  int datagramsSent = 0;
  int datagramsNoPath = 0;
  int datagramsTooBig = 0;
  int get singlePacketsOpened => _lxmf?.singlePacketsOpened ?? 0;

  // The station lane.
  //
  // An ESP32 station has no LXMF. On Reticulum it announces one destination,
  // xprs/wapp, with a signed wire after the "xprs" tag, and it reads only
  // single packets addressed to that destination, each one raw XPRS wire
  // encrypted to its identity (firmware xprs_bearer_rns). Every directed wire
  // this core sent a station went as LXMF to a delivery destination nothing
  // listens on, or as an announce the public hubs do not cross-forward, and a
  // station's answers, addressed to OUR xprs/wapp, were received by nothing.
  // Measured 2026-10-15 with a C3 under QEMU on two public hubs: a reference
  // client using this lane got its q:policy answered both ways on each.

  /// Callsign to the identity that announced xprs/wapp under it, only for
  /// identities with no LXMF (a phone is reached by LXMF; sending it this too
  /// would double every directed packet). The newest announce wins, bounded,
  /// oldest dropped first.
  ///
  /// Trust is the same as [lxmfDestForCallsign]'s observed-name rule: the
  /// announce is signed by the identity, the name inside it is a claim. What
  /// rides this lane is signed XPRS, checked by the station before it acts.
  final Map<String, RnsIdentity> _wappStation = {};
  static const int _wappStationMax = 256;
  Uint8List? _ownWappDest;
  String _ownWappFor = '';

  static const int _stationPathStaleMs = 2 * 60 * 1000;

  int stationLaneSent = 0;
  int stationLaneNoPath = 0;
  int stationLaneIn = 0;
  int stationLaneUndecryptable = 0;

  /// What a station's beacon said: `lx:` beside `f:` (MeshService), the
  /// authoritative pairing. The key comes with the path: bound now when the
  /// path is already held, else when the announce answering the path request
  /// arrives (the wapp branch of [_onValidatedAnnounce]).
  void noteStationAddress(String destHex, String callsign) {
    final d = destHex.trim().toLowerCase();
    final c = _bareUpper(callsign);
    if (d.length != 32 || c.isEmpty) return;
    _lxStation.remove(d);
    if (_lxStation.length >= _wappStationMax) {
      _lxStation.remove(_lxStation.keys.first);
    }
    _lxStation[d] = c;
    final dh = _hexToBytes(d);
    final e = dh == null ? null : _transport?.pathFor(dh);
    if (e != null &&
        RnsCrypto.constantTimeEquals(
            dh!, RnsDestination.hash(e.identity, _app, _aspectsWapp))) {
      _bindStation(c, e.identity);
    }
  }

  final Map<String, String> _lxStation = {};

  /// A beacon's `lx:` (where to write to its sender) and ours. These were
  /// wired by the BLE service, so a node without Bluetooth (the desktop)
  /// heard `lx:` on the LAN and did nothing with it: no path request, no
  /// name for the destination, no station lane. They are Reticulum's, and
  /// the mesh is told them here, whatever radios this node has.
  void _wireBeaconAddresses() {
    MeshService.instance.onPeerAddress = (destHex, callsign) {
      // Ask for a path when we hold none, so the NEXT message goes direct;
      // the transport's per-destination backoff makes it one question.
      requestPathIfUnknown(destHex);
      // The beacon named its own sender, so this destination has a callsign
      // whether or not its announce ever carried one.
      noteLxmfCallsign(destHex, callsign);
      XprsPeople.instance.noteForCall(callsign, XprsIdType.lxmf, destHex,
          evidence: XprsIdEvidence.observed, via: 'beacon');
      // And if it is an ESP32 station's xprs/wapp destination, that is where
      // a directed wire to it goes ([wireToStation]).
      noteStationAddress(destHex, callsign);
    };
    MeshService.instance.ourLxmfDest = () => lxmfDeliveryHex;
    XprsGroupAct.ownLx = () => lxmfDeliveryHex;
    XprsIngest.onSignedLx = noteSignedLx;
  }

  void _noteWappStation(RnsIdentity id, List<int> wire) {
    final p = XprsPacket.parse(utf8.decode(wire, allowMalformed: true));
    final call = _bareUpper(p?['f'] ?? '');
    if (call.isEmpty || xprsKindOf(call) != XprsKind.station) return;
    if (!_wireIsSenders(p!, call, id)) return;
    // Where its visitor API answers, whatever else it runs: a server-edition
    // station announces LXMF too and is still browsed here, which is a
    // different question from which lane its mail takes.
    if (_apiStation.remove(call) == null && _apiStation.length >= _wappStationMax) {
      _apiStation.remove(_apiStation.keys.first);
    }
    _apiStation[call] = id;
    _bindStation(call, id);
  }

  /// Stations whose xprs/wapp destination announced: where a visit's link
  /// goes ([stationRequests]). Bounded like [_wappStation].
  final Map<String, RnsIdentity> _apiStation = {};

  /// True when [callsign] announced the destination its visitor API answers on.
  bool offersApi(String callsign) => _apiIdentity(_bareUpper(callsign)) != null;

  /// The identity whose xprs/wapp destination answers for station [c] (bare,
  /// upper case). Its wapp announce is the first source, but the hubs' budget
  /// drops announces, so one arriving after each start was a wait of minutes
  /// with nothing to browse. Every destination of a node hangs off one
  /// identity: a station bound by its beacon's `lx:`, or one whose named
  /// announce was heard (kept across restarts with the other peers), is as
  /// well known. The name is still a claim; the visit checks the station's
  /// proof before it believes anything ([stationProofFault]).
  RnsIdentity? _apiIdentity(String c) {
    final id = _apiStation[c] ?? _wappStation[c];
    if (id != null || c.isEmpty) return id;
    return xprsKindOf(c) == XprsKind.station ? _identityOfCall(c) : null;
  }

  void _bindStation(String call, RnsIdentity id) {
    final n = _observed[id.hexHash];
    if (n != null && n.services.contains('lxmf')) return _writesByLxmf(call, id);
    final had = _wappStation.remove(call);
    if (_wappStation.length >= _wappStationMax) {
      _wappStation.remove(_wappStation.keys.first);
    }
    _wappStation[call] = id;
    if (had?.hexHash != id.hexHash) {
      LogService.instance.add('RNS: $call is a station on the xprs/wapp lane '
          '(identity ${id.hexHash.substring(0, 8)})');
    }
  }

  /// [call] is a device with messages of its own (a phone, a desktop): it is
  /// written to there, at the address its key gives. Known only as "not a
  /// board", an answer to what a phone asked as its device went nowhere: the
  /// list of a torrent was sent and refused in the same moment (2026-12-28).
  void _writesByLxmf(String call, RnsIdentity id) {
    if (!_isStationCall(call) || _lxmfAlias.containsKey(call)) return;
    _noteLxmfAlias(call, _hex(RnsDestination.hash(id, kLxmfApp, kLxmfDeliveryAspects)));
  }

  /// Whether [p], carried by [id]'s xprs/wapp announce, is the station
  /// [call]'s own wire and not one it passes on. A station carries other
  /// stations' wires on that lane: a relay (`via:`), and an archiver's
  /// answer to a history ask, which replays the stored wires as they were
  /// signed. Taking every `f:` as the carrier's bound each author to the
  /// archiver that answered, and a reader then linked to the archiver for a
  /// file only the author held (bench 2026-12-08). So: no `via:`, no other
  /// callsign announced by this identity, no signed statement of another
  /// Reticulum identity (6.3.3) for [call].
  bool _wireIsSenders(XprsPacket p, String call, RnsIdentity id) {
    if (p.has('via')) return false;
    final own = _observed[id.hexHash]?.callsign;
    if (own != null && own.isNotEmpty && _bareUpper(own) != call) return false;
    final stated = XprsPeople.instance
        .reachCall(call, XprsIdType.reticulum, min: XprsIdEvidence.signed);
    return stated.isEmpty || stated.contains(id.hexHash);
  }

  /// True when [callsign] is a station reached on the station lane.
  bool isWappStation(String callsign) =>
      _wappStation.containsKey(_bareUpper(callsign));

  /// True when [callsign] is a station on this lane AND a route to it is
  /// held now: a wire handed to [wireToStation] would leave. A table
  /// lookup, no request made.
  bool stationInReach(String callsign) {
    final t = _transport;
    final id = _wappStation[_bareUpper(callsign)];
    if (t == null || id == null) return false;
    return t.pathFor(RnsDestination.hash(id, _app, _aspectsWapp)) != null;
  }

  /// One XPRS wire to [callsign]'s xprs/wapp destination, in one packet,
  /// encrypted to the identity it announced. False when [callsign] is not a
  /// station on this lane, or when there is no path yet: then the path is
  /// requested and the caller's other lanes carry this one.
  ///
  /// One ephemeral key and one ECDH per packet, on the crypto worker. That is
  /// fine for what goes to a station (commands, asks, answers); a stream of
  /// chunks would want [RnsIdentity.encryptor] instead (performance.md 8.13).
  Future<bool> wireToStation(String callsign, Uint8List wire) async {
    final t = _transport;
    if (!_up || _id == null || t == null) return false;
    final call = _bareUpper(callsign);
    final id = _wappStation[call];
    if (id == null) return false;
    // Its wapp announce can beat its LXMF one: a phone is not a station.
    if (_observed[id.hexHash]?.services.contains('lxmf') ?? false) {
      _wappStation.remove(call);
      _writesByLxmf(call, id);
      return false;
    }
    if (wire.length > kRnsEncryptedMdu) return false;
    final dest = RnsDestination.hash(id, _app, _aspectsWapp);
    final path = t.pathFor(dest);
    if (path == null) {
      stationLaneNoPath++;
      t.requestPath(dest);
      return false;
    }
    // A route learned a while ago may lead nowhere now: a station that
    // rebooted is a new connection at its hub, and the path answer that came
    // first may have been a neighbour's stale one (measured: four hops
    // through a hub the station had left, kept because nothing asked again).
    // Ask again, as the firmware does before it uses an old route; this
    // packet goes on the route we have.
    if (DateTime.now().millisecondsSinceEpoch - path.updatedMs >
        _stationPathStaleMs) {
      t.requestPath(dest, force: true);
    }
    final ct = await id.encrypt(wire);
    t.sendDataTo(dest, ct);
    stationLaneSent++;
    return true;
  }

  // ---- the station's API over a Reticulum link, and gateway clients -------
  //
  // spec/API-HTTP.md, "The same API over a Reticulum link": a browser (or any
  // client) opens a link to our xprs/wapp destination and sends requests; the
  // host registers what answers them ([serveRequests]). A gateway's browsers
  // attach as quiet frame interfaces ([attachFrameClient]).

  RnsRequestServer? _requests;
  final Map<String, RnsRequestHandler> _requestHandlers = {};
  bool _gatewayHeld = false;

  /// Answer link requests for [path] on our own xprs/wapp destination.
  void serveRequests(String path, RnsRequestHandler handler) {
    _requestHandlers[path] = handler;
    _requests?.register(path, handler);
  }

  /// The channel of [link], one of the links [serveRequests] answers on: for
  /// a handler that starts a conversation (RnsRequestServer.channelOf).
  RnsChannel? requestChannel(RnsLink link) => _requests?.channelOf(link);
  void closeRequestLink(RnsLink link) => _requests?.closeLink(link);

  /// The identity [_requests] was made for.
  RnsIdentity? _requestsFor;

  RnsRequestServer? _ensureRequests() {
    final me = _id;
    if (me == null || _requestHandlers.isEmpty) return null;
    final have = _requests;
    // The same identity: the same destination, without hashing it again for
    // every inbound packet (5% of the main isolate on TANK2, 2026-12-13).
    if (have != null && identical(_requestsFor, me)) return have;
    final dest = RnsDestination.hash(me, _app, _aspectsWapp);
    _requestsFor = me;
    if (have != null && RnsCrypto.constantTimeEquals(have.destHash, dest)) return have;
    final r = RnsRequestServer(
      identity: me,
      destHash: dest,
      send: (raw) => _transport?.sendLinkAware(raw),
      // Terminals stay for as long as somebody sits there (at most
      // TerminalRns.maxSessions); visitors keep the 16 they had.
      maxLinks: 40,
      log: (m) => LogService.instance.add('RNS/api: $m'),
    );
    _requestHandlers.forEach(r.register);
    return _requests = r;
  }

  /// A fresh announce of our xprs/wapp destination, packed: what a gateway
  /// hands a client of its own that asks for this station, so the client has
  /// the path at once rather than after the hubs' announce budget allows one.
  Future<Uint8List?> ownWappAnnounce() async {
    final me = _id;
    if (me == null) return null;
    return (await RnsAnnounceBuilder.build(me, _app, _aspectsWapp)).pack();
  }

  // ---- the other side: this node visiting a station's API ----------------

  final Map<String, RnsRequestClient> _apiClients = {};

  /// The identity of station [call] at its `xprs/wapp` destination, asking
  /// the network when only its address is known.
  Future<RnsIdentity?> reachStation(String call) =>
      reachIdentity(call, aspects: _aspectsWapp);

  /// A request link to station [call]'s xprs/wapp destination (opened on its
  /// first request), or null while Reticulum is down or the station has not
  /// announced that destination. One per station, kept until
  /// [dropStationRequests]: the visit's proof and session belong to the link.
  RnsRequestClient? stationRequests(String call) {
    final c = _bareUpper(call);
    final have = _apiClients[c];
    if (have != null) return have;
    // A person's phone may answer too (it says so only when asked: there is
    // no word for it on the air), so whoever asks decides whom to try.
    final id = _toVisit(c).firstOrNull;
    if (!_up || _transport == null || id == null) return null;
    return _apiClients[c] = RnsRequestClient(
      peer: id,
      appName: _app,
      aspects: _aspectsWapp,
      send: (raw) => _transport?.sendLinkAware(raw),
      nextHopForDest: (h) => _transport?.pathFor(h)?.nextHop,
      hasPathForDest: (h) => _transport?.hasPath(h) ?? false,
      nextHopMtuForDest: (h) => _transport?.nextHopInterfaceHwMtu(h) ?? kRnsMtu,
      awaitPathForDest: _awaitPathFor,
      requestPath: (h) => _transport?.requestPath(h, force: true),
      log: (m) => LogService.instance.add('RNS/visit: $m'),
    );
  }

  /// A link to [call] got no answer although a path was held: the path is
  /// forgotten and asked for again.
  void stationPathFailed(String call) {
    final id = _apiClients[_bareUpper(call)]?.peer;
    final t = _transport;
    if (id == null || t == null) return;
    final dest = RnsDestination.hash(id, _app, _aspectsWapp);
    if (t.hasPath(dest)) t.pathFailed(dest, reason: 'no link');
  }

  final StationWays _ways = StationWays();

  /// Every device [c] is known by, the one to ask first in front.
  List<RnsIdentity> _toVisit(String c) {
    final ids = <String, RnsIdentity>{};
    if (_apiIdentity(c) case final id?) ids[id.hexHash] = id;
    for (final h in XprsPeople.instance.reachCall(c, XprsIdType.reticulum).take(8)) {
      if (_notStation.contains('$c|$h')) continue;
      if (_identityByHash(h) case final id?) ids[id.hexHash] ??= id;
    }
    if (ids.length < 2) return ids.values.toList();
    return [for (final h in _ways.order(c, ids.keys, (h) => _hasWay(ids[h]!))) ids[h]!];
  }

  bool _hasWay(RnsIdentity id) => _transport?.hasPath(RnsDestination.hash(id, _app, _aspectsWapp)) ?? false;

  /// Close the link to [call]'s API and forget it. [failed]: this device of theirs
  /// gave no link, and the others are asked before it; true when one is left to try.
  bool dropStationRequests(String call, {bool failed = false}) {
    final c = _bareUpper(call);
    final l = _apiClients.remove(c);
    l?.close();
    if (l == null || !failed) return false;
    _ways.failed(c, l.peer.hexHash);
    // One known by its address alone becomes one to ask when its way is known.
    for (final h in XprsPeople.instance.reachCall(c, XprsIdType.reticulum).take(8)) {
      final dest = _notStation.contains('$c|$h') ? null : destOfIdentityHash(h, _app, _aspectsWapp);
      if (dest != null) requestPathIfUnknown(dest);
    }
    final next = _toVisit(c).firstOrNull;
    return next != null && !_ways.hasFailed(c, next.hexHash);
  }

  /// The device of [call] that answered does not have what was asked for: true when
  /// another one of theirs can be reached, and is asked from now on.
  bool askAnotherOf(String call) {
    final c = _bareUpper(call), at = _apiClients[c]?.peer.hexHash;
    if (at == null ||
        !_toVisit(c).any((id) => id.hexHash != at && _hasWay(id) && !_ways.hasFailed(c, id.hexHash))) {
      return false;
    }
    return dropStationRequests(c, failed: true);
  }

  /// The device at [id] proved it is not station [call] (its visit proof
  /// named another callsign): the link to it is closed and the address
  /// leaves [call]'s record, so the next [stationRequests] takes the next
  /// one [call] is known by. An address reaches a callsign's record from an
  /// announce that names it, which is a claim (see [_notePerson]); the proof
  /// is what decides. Remembered for this run, because the same announce
  /// would file it again within the hour.
  void stationIsNot(String call, RnsIdentity id) {
    final c = _bareUpper(call);
    final h = id.hexHash;
    dropStationRequests(c);
    if (_apiStation[c]?.hexHash == h) _apiStation.remove(c);
    if (_wappStation[c]?.hexHash == h) _wappStation.remove(c);
    if (_notStation.length >= _notStationMax) {
      _notStation.remove(_notStation.first);
    }
    _notStation.add('$c|$h');
    final n = XprsPeople.instance.disown(c, XprsIdType.reticulum, h);
    LogService.instance.add('RNS: ${h.substring(0, 8)} is not $c'
        '${n > 0 ? ' (off its record)' : ''}');
  }

  /// `CALL|identity hash` pairs a proof contradicted ([stationIsNot]).
  final Set<String> _notStation = <String>{};
  static const int _notStationMax = 256;

  /// Links open to our API now (for the station's status).
  int get apiLinks => _requests?.openLinks ?? 0;

  /// A client of this node that sends and takes whole packets as frames (a
  /// browser on the gateway's WebSocket): added to the transport as a quiet
  /// interface (no announce flood). Feed its frames to [RnsFrameClient.deliver];
  /// [RnsFrameClient.detach] when it goes. Null while Reticulum is not up.
  RnsFrameClient? attachFrameClient(String label, void Function(Uint8List frame) send) {
    final t = _transport;
    if (t == null) return null;
    final iface = RnsFrameInterface(label, send, quiet: true, speedRank: 2);
    t.addInterface(iface);
    // A gateway forwards its clients' links and answers their path requests:
    // it must never shed to a leaf under the hubs' announce flood.
    if (!_gatewayHeld) {
      _gatewayHeld = true;
      t.setPassive(false, auto: false);
      LogService.instance.add('RNS: a gateway client: this node stays a full transport node');
    }
    return RnsFrameClient._(iface, (raw) => _onInbound(raw, label), () => t.removeInterface(iface));
  }

  /// The Reticulum identity of station [call] (ours, or one heard on the
  /// xprs/wapp lane), or null.
  RnsIdentity? stationIdentity(String call) {
    final c = _bareUpper(call);
    final me = _id;
    if (me != null && c == _bareUpper(XprsArchive.instance.selfCallsign)) return me;
    // A person's phone is a station when its owner says so: whoever asks
    // tries it, as [stationRequests] does.
    return _apiIdentity(c) ?? _identityOfCall(c);
  }

  /// Our own xprs/wapp destination, worked out once per identity: the test
  /// below runs on every packet that is not an announce.
  bool _isOwnWappPacket(RnsPacket p) {
    final me = _id;
    if (me == null ||
        p.packetType != RnsPacketType.data ||
        p.destType != RnsDestType.single) {
      return false;
    }
    if (_ownWappDest == null || _ownWappFor != me.hexHash) {
      _ownWappDest = RnsDestination.hash(me, _app, _aspectsWapp);
      _ownWappFor = me.hexHash;
    }
    return RnsCrypto.constantTimeEquals(p.destHash, _ownWappDest!);
  }

  /// A station answering us: its wire, encrypted to our identity, through
  /// the door every XPRS packet from the internet takes.
  Future<void> _stationLaneIn(RnsPacket p, String via) async {
    final Uint8List plain;
    try {
      plain = await _id!.decrypt(p.data);
    } catch (_) {
      stationLaneUndecryptable++;
      return;
    }
    stationLaneIn++;
    _deliverWappDatagram('xprs', '', plain, via: via, wireHops: p.hops);
  }

  /// Pull store-and-forwarded wapp datagrams a peer holds for us from its
  /// propagation dest [propDestHex]. Delivered datagrams land on [_wappInbox].
  Future<int> wappPull(String propDestHex) => pullLxmf(propDestHex);

  /// If [m] is a wapp datagram (carries [_kWappLxmfField]), route it to the
  /// matching wapp inbox and return true (so it isn't shown as an LXMF chat).
  bool _routeWappLxmf(LxmfMessage m) {
    final f = m.fields[_kWappLxmfField];
    if (f is! List || f.length < 2) return false;
    final tag = f[0];
    final payload = f[1];
    if (tag is! String || payload is! List) return false;
    final bytes = Uint8List.fromList(List<int>.from(payload));
    _deliverWappDatagram(tag, _hex(m.sourceHash), bytes);
    // The source here is an LXMF address (the envelope is signed by it), so
    // a station's own wire says where to write to that station.
    if (tag == 'xprs') {
      try {
        noteStationSender(
            _hex(m.sourceHash), utf8.decode(bytes, allowMalformed: true));
      } catch (_) {}
    }
    return true;
  }

  /// Packets that could not be read: damaged, or sealed with a key that is
  /// not the one of their link. Anybody can send one, so it costs a count and
  /// nothing else.
  int unreadable = 0;

  /// Every packet from every interface. What a handler throws ends here: the
  /// callers do not wait for the answer, so an error would be nobody's, and a
  /// program without an error zone of its own ended with it (the `xprs`
  /// command, 2026-12-29: one packet with a wrong HMAC closed it).
  Future<void> _onInbound(Uint8List raw, String via) async {
    try {
      await _handleInbound(raw, via);
    } catch (e) {
      unreadable++;
      if (unreadable == 1 || unreadable % 100 == 0) {
        LogService.instance.add('RNS: a packet via $via could not be read '
            '(${e.runtimeType}), $unreadable so far');
      }
    }
  }

  @visibleForTesting
  Future<void> debugInbound(Uint8List raw, String via) => _onInbound(raw, via);

  Future<void> _handleInbound(Uint8List raw, String via) async {
    final p = RnsPacket.parse(raw);
    if (p == null) return;
    // Liveness for the hub-uplink watchdog: only a hub uplink ('tcp' or
    // 'tcp:host:port') keeps the mesh "alive"; LAN/gateway/server ('tcps#…')
    // chatter must not mask all hubs being dead.
    if (via == 'tcp' || via.startsWith('tcp:')) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      _lastInboundPerVia[via] = nowMs; // per-uplink liveness (see watchdog)
    }
    // Remember which interface a link's traffic arrives on, so our outbound link
    // packets (resource parts, etc.) go ONLY there instead of every hub uplink.
    // A link being asked for: its proof and everything after go back the way
    // the request came (a quiet gateway client is never sent anything "on all").
    if (p.packetType == RnsPacketType.linkRequest) {
      _transport?.noteLinkIface(RnsLink.linkIdFromRequest(p), via);
    }
    if (p.destType == RnsDestType.link) {
      _transport?.noteLinkIface(p.destHash, via);
      // …and remember it HERE too. The transport engine lives on its own
      // isolate, so asking it later would be an async round-trip — and the one
      // caller that needs the answer (the Archiver's deposit gate) has to answer
      // synchronously, in the middle of a link command. For an Archiver the link
      // IS the policy: a peer that reached us over the LAN, Bluetooth or LoRa
      // has no route to anywhere else, and its data dies if we refuse it.
      _noteLinkVia(p.destHash, via);
      // A Reticulum initiator's keepalive on a link we answer: 0xFE back, or
      // a Python peer closes the idle link as stale. Still handed on below.
      final ka = RnsLink.keepaliveAnswer(p);
      if (ka != null) _transport?.sendLinkAware(ka.pack());
    }
    // Connectionless NOSTR-encrypted probe (NPD). Handled FIRST and returned
    // immediately: the whole point is that a "do you have this?" query never
    // touches the link machinery. When we hold nothing we answer with silence,
    // which costs no crypto at all — that case was 98 of 98 inbound queries and
    // was buying a full Curve25519 handshake each time.
    if (p.destType == RnsDestType.plain &&
        p.packetType == RnsPacketType.data &&
        p.context == kNpdContext) {
      await _handleNpdInbound(p, via);
      return;
    }
    // Link / file-transfer packets (link requests + link-addressed data) are
    // handled by the files node, not the announce path.
    if (p.packetType != RnsPacketType.announce) {
      if (_isOwnWappPacket(p)) {
        await _stationLaneIn(p, via);
        return;
      }
      // Pass the arrival interface's HW MTU so the responder caps the link MTU
      // it confirms to what this return path can actually carry (MTU discovery).
      final arrivalMtu = _transport?.hwMtuForVia(via) ?? kRnsMtu;
      final traced = p.packetType == RnsPacketType.linkRequest &&
          p.headerType == RnsHeaderType.header2;
      void took(String who) {
        // A link request addressed through us that a local handler kept: worth
        // a line, because it is then never forwarded to its destination.
        if (traced && who != 'the transport') {
          LogService.instance.add('RNS: link request to ${_hex(p.destHash).substring(0, 8)} via $via taken by $who');
        }
      }
      if (await _files?.handlePacket(p, arrivalHwMtu: arrivalMtu) ?? false) {
        took('files');
        return;
      }
      if (await _lxmf?.handlePacket(p) ?? false) {
        took('lxmf');
        return;
      }
      if (await _nomad?.handlePacket(p, arrivalHwMtu: arrivalMtu) ?? false) {
        took('nomad');
        return;
      }
      if (await _relay?.handlePacket(p) ?? false) {
        took('relay');
        return;
      }
      if (_apiClients.isNotEmpty) {
        var mine = false;
        for (final c in _apiClients.values.toList()) {
          if (await c.handlePacket(p)) {
            mine = true;
            break;
          }
        }
        if (mine) {
          took('visit');
          return;
        }
      }
      if (await _ensureRequests()?.handlePacket(p, arrivalHwMtu: arrivalMtu) ?? false) {
        took('requests');
        return;
      }
      if (_rvInboundDests.isNotEmpty && await _handleRvInbound(p)) {
        took('rv');
        return;
      }
      took('the transport');
    }
    // Announce path: validation, dedup, path learning, transit + rebroadcast
    // all happen in the transport engine ISOLATE — the hub flood never costs
    // this isolate crypto or table work. Validated announces come back via
    // onAnnounce → _onValidatedAnnounce below.
    _transport?.ingestRaw(raw, via);
  }

  /// A validated (or trusted re-) announce from the transport engine. This is
  /// the continuation of what _onInbound used to do inline after ingest.
  Future<void> _onValidatedAnnounce(
    RnsAnnounce ann,
    int hops,
    String via,
  ) async {
    // A cryptographically-valid announce proves the link really speaks
    // Reticulum (a wrong/dead endpoint can't forge one) — used to validate a
    // bootstrap before declaring the node up.
    _rxAnnounces++;
    final waiting = _rxAnnounceWaiter;
    if (waiting != null && !waiting.isCompleted) waiting.complete(true);
    // Skip our own announces.
    if (_id != null &&
        RnsCrypto.constantTimeEquals(ann.identity.hash, _id!.hash)) {
      return;
    }
    // Fold every (non-self) announce into the observed-node registry so the
    // reticulum wapp can visualize the network we've heard. Done BEFORE the
    // wapp-channel early-return below so wapp/rv destinations are observed too.
    _observeAnnounce(ann, hops, via);
    // Whoever waits for a path to this destination ([pathTo]) has it now.
    if (_pathWaiters.isNotEmpty) {
      final w = _pathWaiters.remove(_hex(ann.destHash));
      if (w != null) {
        for (final c in w) {
          if (!c.isCompleted) c.complete(true);
        }
      }
    }
    // Wapp datagram channel: a datagram arrives as an announce of the sender's
    // "xprs/wapp" destination carrying RAW app_data [tagLen:1][tag][payload].
    // Route it to the matching per-tag queue and stop — not a chat/route announce.
    final wappHash = RnsDestination.hash(ann.identity, _app, _aspectsWapp);
    if (RnsCrypto.constantTimeEquals(ann.destHash, wappHash)) {
      try {
        final a = ann.appData;
        if (a.isNotEmpty) {
          final tagLen = a[0];
          if (a.length >= 1 + tagLen) {
            final tag = utf8.decode(
              a.sublist(1, 1 + tagLen),
              allowMalformed: true,
            );
            final payload = a.sublist(1 + tagLen);
            if (tag == 'xprs') {
              final lxCall = _lxStation[_hex(ann.destHash)];
              if (lxCall != null) {
                _bindStation(lxCall, ann.identity);
              } else {
                _noteWappStation(ann.identity, payload);
              }
            }
            _deliverWappDatagram(tag, ann.identity.hexHash, payload,
                via: via, wireHops: hops);
          }
        }
      } catch (_) {}
      return;
    }
    // Learn the peer as a DHT contact from ANY of its XPRS-app announces (dht
    // OR files; the chat announce below adds it too). Every XPRS node runs the
    // DHT, and a contact's DHT id is derived from its IDENTITY regardless of
    // which aspect we heard — so keying overlay membership off ONLY the dedicated
    // "xprs/dht" announce was fragile: the public hubs rate-limit announce
    // propagation, and that single announce is frequently dropped while the same
    // node's files/chat announces get through (observed live: a peer's chat
    // announce arrived but its dht announce never did, so it never joined the
    // overlay and folder discovery failed). Matching any "xprs" dest is still
    // a cryptographic identity↔name proof, so non-XPRS identities
    // (Sideband/NomadNet/rnsd) — which never announce a "xprs" dest — are
    // still never added; lookups don't waste rounds on nodes that can't answer.
    final dhtHash = RnsDestination.hash(ann.identity, _app, _aspectsDht);
    final filesHash = RnsDestination.hash(ann.identity, _app, _aspectsFiles);
    if (RnsCrypto.constantTimeEquals(ann.destHash, dhtHash) ||
        RnsCrypto.constantTimeEquals(ann.destHash, filesHash)) {
      _files?.addPeerFromAnnounce(ann.identity);
    }
    // Relay directory: record a peer's relay role announcement.
    final relayHash = RnsDestination.hash(
      ann.identity,
      kRelayApp,
      kRelayAspects,
    );
    if (RnsCrypto.constantTimeEquals(ann.destHash, relayHash)) {
      _observeRelayAnnouncement(ann.identity, ann.appData, hops + 1);
    }
    // Store-and-forward: a recipient's LXMF dest came online — flush its mail.
    final lxHash = RnsDestination.hash(
      ann.identity,
      kLxmfApp,
      kLxmfDeliveryAspects,
    );
    if (RnsCrypto.constantTimeEquals(ann.destHash, lxHash) &&
        (_relay?.hasMailFor(ann.identity) ?? false)) {
      _storeForward?.onRecipientOnline(ann.identity);
    }
    // The CHAT announce appData is `callsign`, optionally followed by a NUL and a
    // piggybacked RelayAnnouncement (see [announce]). Split on the first NUL so
    // callsign + log stay clean and the relay bytes can be parsed out.
    final rawAppData = ann.appData;
    final nulIdx = rawAppData.indexOf(0);
    final relayPiggyback = (nulIdx >= 0 && nulIdx + 1 < rawAppData.length)
        ? rawAppData.sublist(nulIdx + 1)
        : null;
    final text = utf8.decode(
      nulIdx < 0 ? rawAppData : rawAppData.sublist(0, nulIdx),
      allowMalformed: true,
    );
    // Map a peer's callsign (the appData of its CHAT announce) -> that peer's
    // chat dest, so media referenced in its messages can be fetched DIRECTLY
    // from it over Reticulum. Direct fetch from the known sender is far more
    // reliable than the file-DHT on a large foreign public testnet (where the
    // XOR-closest provider nodes are reference nodes that ignore our overlay).
    String? newCallsign;
    final chatHash = RnsDestination.hash(ann.identity, _app, _aspects);
    if (RnsCrypto.constantTimeEquals(ann.destHash, chatHash)) {
      // A chat announce is also proof of an XPRS node → DHT overlay member
      // (its dedicated dht announce may have been dropped in the hubs' announce
      // budget). This is the announce most reliably propagated, so it is the key
      // one for overlay convergence.
      _files?.addPeerFromAnnounce(ann.identity);
      final cs = text.trim();
      if (cs.isNotEmpty && cs.length <= 20 && !cs.contains(' ')) {
        // New to this run: its key was not held. (Who it is was filed by
        // [_notePerson] when the announce was observed, and is kept in
        // people.zx; the key is in the stored node list.)
        final isNewPeer = !_peerIds.containsKey(ann.identity.hexHash);
        if (isNewPeer) newCallsign = cs;
        _keepPeerId(ann.identity);
        // Now that we can reach this peer directly, fetch its profile if we
        // follow it and don't have it yet.
        _maybeFetchFollowedProfile(cs);
      }
      // Piggybacked relay/archiver announcement rides the chat announce, so a
      // peer's archiver role is learned from the announce that survives the hubs
      // — the fix for "archivers seen=0". Feed the relay directory just like a
      // dedicated relay-dest announce would.
      if (relayPiggyback != null) {
        _observeRelayAnnouncement(ann.identity, relayPiggyback, hops + 1);
      }
    }
    _inbox.add({
      'from': ann.identity.hexHash,
      'dest': _hex(ann.destHash),
      'text': text,
      'via': via,
    });
    if (_inbox.length > _inboxMax) {
      _inbox.removeRange(0, _inbox.length - _inboxMax);
    }
    // No line per announce: a busy hub relays about two a second, which was
    // most of the log ring (performance.md 8.10). The count is
    // `announcesHeard` on /api/rns/status; a callsign learned for the first
    // time is the one fact worth a line.
    if (newCallsign != null) {
      LogService.instance.add(
        'RNS: learned $newCallsign at ${ann.identity.hexHash} via $via',
      );
      _peerLearned.add(newCallsign);
    }
  }

  /// Fetch a file by its sha256 (32B) from a peer we have a path to. [peerDestHex]
  /// is any destination hash of that peer we have heard announce (e.g. its chat
  /// dest) — its identity is reused to address the peer's files destination.
  /// Returns the verified bytes, or null if no path / not held / timeout. (Multi-
  /// source discovery via the DHT is a later layer; this fetches from one known
  /// provider.)
  Future<Uint8List?> fetchFileFrom(
    Uint8List fileHash,
    String peerDestHex, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final f = _files;
    if (!_up || f == null) return null;
    // Bulk transfer: if the peer's best path is BLE, try to bring up a
    // WiFi-Direct fast path first (self-organized, hands-free). Non-fatal AND
    // strictly bounded — the fetch must NOT stall on this. A cold BLE
    // negotiation can take ~a minute, but we only wait a short window here (a
    // standing/already-up group attaches fast); if WiFi Direct isn't ready by
    // then, we proceed on the existing (BLE/hub) path rather than block the
    // caller. (Without this bound the hook could hang a fetch for its full
    // negotiation budget — the endpoint-fetch stall seen in testing.)
    final hook = onWantFastPath;
    if (hook != null && isBlePath(peerDestHex)) {
      try {
        await hook(
          peerDestHex,
        ).timeout(const Duration(seconds: 20), onTimeout: () => false);
      } catch (_) {}
    }
    final dh = _bytesFromHex(peerDestHex);
    if (dh == null) return null;
    final entry = _transport?.pathFor(dh);
    if (entry == null) {
      LogService.instance.add('RNS/files: no path to $peerDestHex');
      return null;
    }
    return f.fetch(fileHash, entry.identity, timeout: timeout);
  }

  /// Fetch a file by sha256 DIRECTLY from a peer identified by its [callsign]
  /// (learned from its chat announce). Returns null if we haven't heard that
  /// callsign announce or the fetch fails. The reliable cross-network path for
  /// media referenced in a known sender's message.
  Future<Uint8List?> fetchFileFromCallsign(
    Uint8List fileHash,
    String callsign, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final f = _files;
    if (!_up || f == null) return null;
    // Every destination of a node hangs off one identity, so its file
    // destination follows from whatever taught that identity (XprsPeople).
    if (await reachIdentity(callsign, aspects: _aspectsFiles) == null) {
      return null;
    }
    // The address it signed for last, then the others on its record: one of
    // them may be a device it left, and stopping there left a mail's picture
    // on the phone for good (2026-12-22).
    for (final id in identitiesForCallsign(callsign)) {
      final dest = _hex(RnsDestination.hash(id, _app, _aspects));
      // With a path, through [fetchFileFrom]: it may bring up a faster one.
      final bytes = hasPathTo(dest)
          ? await fetchFileFrom(fileHash, dest, timeout: timeout)
          : await f.fetch(fileHash, id, timeout: timeout);
      if (bytes != null) return bytes;
    }
    // A holder serving a collection where it lies answers ranges only.
    return fetchByRangesFrom(fileHash, callsign);
  }

  static List<int> _sha256Of(Uint8List b) => crypto.sha256.convert(b).bytes;

  /// The most [fetchByRangesFrom] takes in memory; past it a file is the
  /// piece engine's (plan-collections §2d.7).
  static int rangeFetchMaxBytes = 64 << 20;

  /// [fileHash] from [callsign] read by byte ranges and verified by its
  /// hash. A holder serving a collection's files where they lie (plan
  /// -collections §2c) answers ranges and pieces, never the whole file at
  /// once, and has published no piece list: this is how such a holder,
  /// named by an archiver (`404 m:try`, 12.9.2), is read. The first range
  /// says the size; one link carries every range (FileTransferNode
  /// .readRange). Null when not reached, too large, or the bytes are wrong.
  Future<Uint8List?> fetchByRangesFrom(
      Uint8List fileHash, String callsign) async {
    const step = 1 << 20;
    final tag = _hex(fileHash).substring(0, 8);
    final first = await readRangeFromCallsign(callsign, fileHash, 0, step);
    if (first == null) return null;
    final size = first.size;
    if (size <= 0 || size > rangeFetchMaxBytes) {
      LogService.instance.add('RNS/files: $tag from $callsign: $size bytes, '
          'not read by ranges');
      return null;
    }
    final out = BytesBuilder(copy: false)..add(first.bytes);
    while (out.length < size) {
      final at = out.length;
      final r = await readRangeFromCallsign(
          callsign, fileHash, at, size - at < step ? size - at : step);
      if (r == null || r.bytes.isEmpty) {
        LogService.instance.add(
            'RNS/files: $tag from $callsign: stopped at $at of $size bytes');
        return null;
      }
      out.add(r.bytes);
    }
    final bytes = out.takeBytes();
    // Off the UI isolate: up to [rangeFetchMaxBytes] of hashing.
    final got = bytes.length > step
        ? await offThread(_sha256Of, bytes)
        : crypto.sha256.convert(bytes).bytes;
    if (bytes.length != size || _hex(Uint8List.fromList(got)) != _hex(fileHash)) {
      LogService.instance.add('RNS/files: $tag from $callsign: bytes do not '
          'match the hash, dropped');
      return null;
    }
    LogService.instance.add('RNS/files: $tag from $callsign: $size bytes by ranges');
    return bytes;
  }

  /// The ([app], [aspects]) destination (hex) of the identity whose hash is
  /// [identityHex], without its key: a destination hash is the name hash
  /// and the identity hash, nothing else (RnsDestination.hash). Null when
  /// [identityHex] is not 32 hex characters.
  static String? destOfIdentityHash(
      String identityHex, String app, List<String> aspects) {
    final h = identityHex.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(h)) return null;
    final nh = RnsDestination.nameHash(app, aspects);
    final b = Uint8List(nh.length + 16)..setRange(0, nh.length, nh);
    for (var i = 0; i < 16; i++) {
      b[nh.length + i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
    }
    final d = RnsCrypto.truncatedHash(b);
    return d.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  }

  /// [callsign]'s Reticulum identity, reached when only its hash is known.
  ///
  /// A station that never heard the device's announce (a client of another
  /// hub, which does not pass its clients' announces on) may still know the
  /// identity's hash: the device states it, signed by its X3 (XPRS.md
  /// 6.3.3, `idtype:reticulum`), and archivers pass that on. Every
  /// destination of a node follows from the hash alone, so the path to its
  /// ([app], [aspects]) destination is asked for; a transport node that
  /// holds it answers with the announce, which carries the key. Waits on
  /// that announce ([pathTo]), at most [within]. Null, logged as "no path"
  /// or "unknown", when neither works.
  Future<RnsIdentity?> reachIdentity(String callsign,
      {String? app,
      List<String>? aspects,
      Duration within = const Duration(seconds: 15)}) async {
    await _learnSaid(callsign, within: within);
    final known = identityForCallsign(callsign);
    if (known != null) return known;
    final c = _bareUpper(callsign);
    if (c.isEmpty) return null;
    final hashes = [
      for (final h
          in XprsPeople.instance.reachCall(c, XprsIdType.reticulum))
        if (!_notStation.contains('$c|$h')) h,
    ].take(3).toList();
    if (hashes.isEmpty || _transport == null) {
      LogService.instance.add('RNS: no Reticulum identity known for "$c"');
      return null;
    }
    await Future.wait([
      for (final h in hashes)
        if (destOfIdentityHash(h, app ?? _app, aspects ?? _aspects)
            case final dest?)
          pathTo(dest, within: within),
    ]);
    for (final h in hashes) {
      final id = _identityByHash(h);
      if (id != null) return id;
    }
    LogService.instance.add('RNS: no path to "$c" (${hashes.length} '
        'stated identit${hashes.length == 1 ? 'y' : 'ies'} asked for)');
    return null;
  }

  /// Bytes `[offset, offset+length)` of the file [fileHash] held by
  /// [callsign], read over its files destination, with the file's size as it
  /// holds it now. The link stays open for the next range (FileTransferNode
  /// .readRange). Null when the callsign is not known or not reached, or
  /// does not hold the file.
  Future<({Uint8List bytes, int size})?> readRangeFromCallsign(
      String callsign, Uint8List fileHash, int offset, int length) async {
    final f = _files;
    if (!_up || f == null) return null;
    final id = await reachIdentity(callsign, aspects: _aspectsFiles);
    if (id == null) return null;
    try {
      return await f.readRange(id, fileHash, offset, length);
    } catch (e) {
      LogService.instance.add('RNS/files: range of ${_hex(fileHash).substring(0, 8)} '
          'from $callsign failed: $e');
      return null;
    }
  }

  /// [readRangeFromCallsign] from a holder known by its identity.
  Future<({Uint8List bytes, int size})?> readRangeOf(
      RnsIdentity id, Uint8List fileHash, int offset, int length) async {
    final f = _files;
    if (!_up || f == null) return null;
    return f.readRange(id, fileHash, offset, length);
  }

  /// A download in pieces over this node (FileTransferNode.pieceSwarm), or
  /// null while Reticulum is down.
  PieceSwarm? torrentSwarm({
    required Uint8List fileHash,
    required int size,
    required int pieceSize,
    required Uint8List hashes,
    required Future<bool> Function(int piece, Uint8List bytes) verify,
    Iterable<int> already = const [],
    PieceOrder order = PieceOrder.any,
    void Function()? onProgress,
  }) =>
      !_up
          ? null
          : _files?.pieceSwarm(
              fileHash: fileHash,
              size: size,
              pieceSize: pieceSize,
              hashes: hashes,
              verify: verify,
              accept: (_, _) async {},
              already: already,
              order: order,
              onProgress: onProgress);

  /// The Reticulum identity of [callsign], from whatever taught it: its chat
  /// or station announce, or any other announce, beacon or signed word that
  /// tied one of its devices to it (XprsPeople). Null when nothing did.
  ///
  /// It read only the chat announce, which a hub forwards hourly and not
  /// every time: a station that had the archiver's LXMF announce and its
  /// verified messages could not open a file link to it, and a 4 kB groups
  /// index waited half an hour for that one announce.
  RnsIdentity? identityForCallsign(String callsign) {
    final c = _bareUpper(callsign);
    if (c.isEmpty) return null;
    // What the station signed (6.3.3) outranks what was worked out from
    // the traffic it was seen in, and a guess that contradicts it is no
    // answer: with its key not heard yet, [reachIdentity] asks for a path
    // to the stated identity instead.
    final stated = XprsPeople.instance
        .reachCall(c, XprsIdType.reticulum, min: XprsIdEvidence.signed);
    if (stated.isNotEmpty) {
      for (final h in stated) {
        if (_notStation.contains('$c|$h')) continue;
        final id = _identityByHash(h);
        if (id != null) return id;
      }
      final guess = _apiStation[c] ?? _wappStation[c];
      return guess != null && stated.contains(guess.hexHash) ? guess : null;
    }
    return _identitySaid(c) ??
        _apiStation[c] ??
        _wappStation[c] ??
        _identityOfCall(c) ??
        _identityOfLxmf(c);
  }

  /// The identity at the address [c] last signed for ([_lxSaid]), or null
  /// when it said none or that identity's key is not held.
  RnsIdentity? _identitySaid(String c) {
    final lx = _lxSaid[c]?.lx;
    if (lx == null) return null;
    final dh = _bytesFromHex(lx);
    final onPath = dh == null ? null : _transport?.pathFor(dh)?.identity;
    if (onPath != null) {
      // The address may be a station's xprs/wapp one; either way it hangs
      // off this identity.
      return onPath;
    }
    for (final h in XprsPeople.instance.reachCall(c, XprsIdType.reticulum)) {
      if (destOfIdentityHash(h, kLxmfApp, kLxmfDeliveryAspects) != lx) continue;
      return _identityByHash(h);
    }
    return null;
  }

  /// Every identity [callsign] may be reached at, the likeliest first
  /// ([identityForCallsign]), then the others on its record, newest first:
  /// a person has several devices, and an address on record may be one the
  /// station has left. At most [max].
  List<RnsIdentity> identitiesForCallsign(String callsign, {int max = 3}) {
    final c = _bareUpper(callsign);
    final out = <RnsIdentity>[];
    void add(RnsIdentity? id) {
      if (id == null || out.length >= max) return;
      if (_notStation.contains('$c|${id.hexHash}')) return;
      if (!out.any((o) => o.hexHash == id.hexHash)) out.add(id);
    }

    if (c.isEmpty) return out;
    add(identityForCallsign(c));
    final stated = XprsPeople.instance
        .reachCall(c, XprsIdType.reticulum, min: XprsIdEvidence.signed);
    for (final h in XprsPeople.instance.reachCall(c, XprsIdType.reticulum)) {
      if (out.length >= max) break;
      // What the station signed for is not widened by what was guessed.
      if (stated.isNotEmpty && !stated.contains(h)) continue;
      add(_identityByHash(h));
    }
    return out;
  }

  /// Ask for the path to the address [callsign] last signed for, when its
  /// identity is not known yet: the answer carries the key. At once when
  /// there is nothing to ask.
  Future<void> _learnSaid(String callsign, {required Duration within}) async {
    final c = _bareUpper(callsign);
    final lx = _lxSaid[c]?.lx;
    if (lx == null || _transport == null || _identitySaid(c) != null) return;
    await pathTo(lx, within: within);
  }

  /// The identity behind [c]'s LXMF destination, from the path to it: every
  /// destination of a node hangs off one identity, so its files destination
  /// follows. A device known only by its LXMF announce (a desktop or a phone
  /// that is a leaf of a hub) is reached for files this way.
  RnsIdentity? _identityOfLxmf(String c) {
    final dest = lxmfDestForCallsign(c);
    final dh = dest.isEmpty ? null : _bytesFromHex(dest);
    return dh == null ? null : _transport?.pathFor(dh)?.identity;
  }

  /// The identity of one of [c]'s devices, through the people record: the
  /// best-attested Reticulum identity whose key is held.
  RnsIdentity? _identityOfCall(String c,
      {XprsIdEvidence min = XprsIdEvidence.relayed}) {
    for (final hash
        in XprsPeople.instance.reachCall(c, XprsIdType.reticulum, min: min)) {
      if (_notStation.isNotEmpty && _notStation.contains('$c|$hash')) continue;
      final id = _identityByHash(hash);
      if (id != null) return id;
    }
    return null;
  }

  /// What an announce taught about a person: the Reticulum identity and
  /// LXMF address of the device that sent it, filed under the key when the
  /// announce carried one and under the callsign when it only named itself.
  /// Observed, never more: the announce is signed by the device, and the
  /// name inside it is a claim.
  void _notePerson(_ObservedNode n) {
    // An announce arrives hundreds of times a minute on a public hub, and
    // nearly all of them say what the last one from that node said. What is
    // filed depends on three strings, so those are compared first: the
    // bech32 encodes, the callsign arithmetic and the regular expression
    // below run when a node is new or says something new, and otherwise
    // once an hour to keep its last-seen time (performance.md 8.13; and the
    // note on [_nameMemo]: never derive a callsign from a key per packet).
    final sig = '${n.callsign}|${n.lxmfName}|${n.nostrPubHex}';
    final nowP = DateTime.now().millisecondsSinceEpoch;
    if (n.peopleSig == sig && nowP - n.peopleAtMs < 60 * 60 * 1000) return;
    n.peopleSig = sig;
    n.peopleAtMs = nowP;
    final people = XprsPeople.instance;
    final call = _bareUpper(
        (n.callsign ?? '').trim().isNotEmpty ? n.callsign! : n.lxmfCall);
    final pubHex = (n.nostrPubHex ?? '').trim().toLowerCase();
    final lx = _lxmfDestHexForPub(n.publicKeyHex);
    if (pubHex.length == 64) {
      String npub;
      try {
        npub = NostrCrypto.encodeNpub(pubHex);
      } catch (_) {
        return;
      }
      people.note(npub, XprsIdType.reticulum, n.identityHex,
          evidence: XprsIdEvidence.observed, via: 'rns');
      if (lx.isNotEmpty) {
        people.note(npub, XprsIdType.lxmf, lx,
            evidence: XprsIdEvidence.observed, via: 'rns');
      }
      // The callsign the key derives is the person's by arithmetic; any
      // other name in an announce stays the announce's claim.
      if (call.isNotEmpty && NostrCrypto.callsignMatchesKey(call, pubHex)) {
        people.claim(npub, XprsIdType.callsign, call,
            evidence: XprsIdEvidence.derived);
      }
      _leftByOthers(n.identityHex, lx, call, npub);
      return;
    }
    if (call.isEmpty || !xprsIsCallsignShaped(call)) return;
    people.noteForCall(call, XprsIdType.reticulum, n.identityHex,
        evidence: XprsIdEvidence.observed, via: 'rns');
    if (lx.isNotEmpty) {
      people.noteForCall(call, XprsIdType.lxmf, lx,
          evidence: XprsIdEvidence.observed, via: 'rns');
    }
    _leftByOthers(n.identityHex, lx, call, null);
  }

  /// The device at [identityHex] announces itself as [call] now: any other
  /// person whose name it announced before is not there any more. An app
  /// up to 1.17.28 that changed profile announced the new name from the old
  /// profile's identity until it was restarted, and a station went on
  /// looking for that person there. Only the device itself can say this (the
  /// announce is signed by the identity), and only about its own address.
  void _leftByOthers(
      String identityHex, String lx, String call, String? npub) {
    if (call.isEmpty) return;
    final kind = xprsKindOf(call);
    if (kind == XprsKind.station || kind == XprsKind.bot) return;
    final people = XprsPeople.instance;
    final keep = {if (npub != null) npub, people.holderOfCall(call)};
    people.leftAddress(XprsIdType.reticulum, identityHex, keep: keep);
    if (lx.isNotEmpty) people.leftAddress(XprsIdType.lxmf, lx, keep: keep);
  }

  /// Deposit [bytes] to a host (identified by its [peerDestHex]) for
  /// store-and-forward hosting. We sign a compact NOSTR auth with our profile key
  /// so the host can classify our tier. Returns true if the host stored it.
  Future<bool> depositFileTo(
    Uint8List bytes,
    String ext,
    String peerDestHex, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final f = _files;
    if (!_up || f == null) return false;
    final privHex = _profilePrivHex();
    final pubHex = selfPubHex;
    if (privHex == null || pubHex == null) {
      LogService.instance.add('RNS/host: cannot deposit (no profile key)');
      return false;
    }
    final dh = _bytesFromHex(peerDestHex);
    if (dh == null) return false;
    final entry = _transport?.pathFor(dh);
    if (entry == null) {
      LogService.instance.add('RNS/host: no path to $peerDestHex');
      return false;
    }
    final sha = Uint8List.fromList(crypto.sha256.convert(bytes).bytes);
    final shaHex = _hex(sha);
    final sigHex = NostrCrypto.schnorrSign(
      depositAuthMessageHex(shaHex),
      privHex,
    );
    final pub = _bytesFromHex(pubHex);
    final sig = _bytesFromHex(sigHex);
    if (pub == null || pub.length != 32 || sig == null || sig.length != 64) {
      return false;
    }
    return f.deposit(
      sha,
      bytes,
      ext,
      pub,
      sig,
      entry.identity,
      timeout: timeout,
    );
  }

  /// Deposit to a host by its [callsign] (route learned from its chat announce).
  Future<bool> depositFileToCallsign(
    Uint8List bytes,
    String ext,
    String callsign, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final dest = _chatDestFor(callsign);
    if (dest == null) {
      LogService.instance.add('RNS/host: no route to callsign "$callsign"');
      return false;
    }
    return depositFileTo(bytes, ext, dest, timeout: timeout);
  }

  /// Read a file WE host locally by its sha256 — from the media archive or any
  /// shared disk folder (the same composite source we serve to peers). Lets the
  /// sender render a shared-folder image it referenced (which isn't in the
  /// archive) by copying the bytes in. Null if we don't hold it.
  Uint8List? localFileBytes(Uint8List fileHash) => _composite?.read(fileHash);

  /// Live download progress (received, total bytes) for an in-flight
  /// content-addressed fetch of [fileHash] (32B) over Reticulum, or null when
  /// nothing is downloading for it. Drives the chat media progress label.
  ({int received, int total})? fileFetchProgress(Uint8List fileHash) {
    final whole = _files?.fetchProgress(fileHash);
    if (whole != null) return whole;
    // A piece fetch counts pieces, not bytes; a bar wants a ratio either way.
    final pieces = _files?.pieceProgressFor(fileHash);
    if (pieces == null) return null;
    return (received: pieces.have, total: pieces.total);
  }

  /// Resolve providers for [fileHash] (sha256, 32B) via the DHT and fetch the
  /// bytes from the best available provider over a Reticulum link. Returns the
  /// verified bytes or null. No fixed peer needed — discovery is the DHT.
  Future<Uint8List?> dhtResolveFetch(
    Uint8List fileHash, {
    Duration timeout = const Duration(seconds: 30),
    int size = 0,
  }) async {
    final f = _files;
    if (!_up || f == null) return null;
    // Pieces first, from every holder at once (docs/torrents.md §8 step 2).
    //
    // The piece engine — GET_HAVE, GET_RANGE, rarest-first, per-piece
    // verification against a list the folder owner signed — was built and
    // served on both ends, and NOTHING CALLED IT. Every by-sha fetch took the
    // whole-file resource path from one provider, and that path is the one
    // that stalled on the bench at parts 1019/1021 of a 35 MB transfer, for
    // five minutes, until the updater gave up and went to the web.
    //
    // A downloader that knows only the file's sha256 finds the piece list
    // through the provider record's manifestHash; [size] tells it the piece
    // size (the same deterministic rule the publisher used) and the count.
    // Unknown size, no list, or a swarm that cannot finish: the whole-file
    // path below, exactly as before.
    if (size > 0) {
      final swarm = await _fetchPiecesBySha(f, fileHash, size, timeout);
      if (swarm != null && swarm.isNotEmpty) return swarm;
    }
    return f.resolveAndFetch(fileHash, timeout: timeout);
  }

  /// The smallest piece (spec 7.7.2): a file no longer than this is one
  /// piece and is fetched whole.
  static const int kPieceMinBytes = 65536;

  /// [also]: a station named as a holder (the sender of the message, the one
  /// that answered `202`); its identity joins the providers the records name.
  /// Who holds [fileHash] and where its piece list is, as the DHT and the
  /// station named [also] say; null when no holder or no list is known.
  Future<({List<RnsIdentity> providers, Uint8List manifest})?> _pieceSources(
      FileTransferNode f, Uint8List fileHash,
      {String? also}) async {
    final d = f.dht;
    if (d == null) return null;
    final self = _hex(f.identity.hash);
    final named = <RnsIdentity>[];
    if ((also ?? '').trim().isNotEmpty) {
      await _learnSaid(also!, within: const Duration(seconds: 15));
      named.addAll(
          identitiesForCallsign(also).where((id) => id.hexHash != self));
    }
    // The station named as holder is asked for its own record first: it
    // keeps one, with the piece list's hash, wherever its replicas landed.
    final records = await d.resolve(fileHash,
        holders: named);
    final providers = <RnsIdentity>[];
    Uint8List? manifest;
    for (final r in records) {
      if (_hex(r.providerIdentity.hash) == self) continue;
      providers.add(r.providerIdentity);
      manifest ??= r.manifestHash;
    }
    for (final id in named) {
      if (!providers.any((p) => p.hexHash == id.hexHash)) providers.add(id);
    }
    final tag = _hex(fileHash).substring(0, 8);
    if (providers.isEmpty || manifest == null) {
      // Said out loud: a silent return here looked like thirty seconds of
      // nothing before the whole-file path started.
      LogService.instance.add('RNS/files: $tag: not by pieces — '
          '${providers.length} holder(s), '
          '${manifest == null ? 'no piece list known' : 'piece list known'}');
      return null;
    }
    return (providers: providers, manifest: manifest);
  }

  Future<Uint8List?> _fetchPiecesBySha(
      FileTransferNode f, Uint8List fileHash, int size, Duration timeout,
      {String? also}) async {
    final src = await _pieceSources(f, fileHash, also: also);
    if (src == null) return null;
    final tag = _hex(fileHash).substring(0, 8);
    return fetchByPieces(f,
        fileHash: fileHash,
        size: size,
        providers: src.providers,
        manifest: src.manifest,
        timeout: timeout,
        log: (m) => LogService.instance.add('RNS/files: $tag: $m'));
  }

  // ── Archiver↔Archiver pointer sync (docs/NOSTR.md) ──────────────────────────
  //
  // The map of who-has-what is spread between ARCHIVERS, so the phones never have
  // to answer for it. Everything below is addresses; no content moves.

  PointerLog? _pointerLog;

  /// This device's pointer log, or null until the node is up. The epoch is tied
  /// to the identity, and it changes whenever the log is rebuilt — which is what
  /// lets a peer detect a stale cursor instead of silently missing everything
  /// that happened while it was away.
  PointerLog? get pointerLog => _pointerLog;

  RelayNode? get relayNode => _relay;
  RelayDirectory get relayDirectory => _relayDir;
  RelayRoleManager? get relayRole => _relayRole;

  /// The DHT node, for the counters the Archiver wapp shows. A role nobody can
  /// inspect is a role nobody trusts.
  DhtNode? get dhtNode => _files?.dht;

  /// Are we an Archiver right now? Derived from the hardware (charger + a real
  /// uplink), never from a wish — a phone on battery is a leaf, and leaves are
  /// left alone.
  bool get isArchiver => _isArchiverHost();

  /// Our services whose announces are stamped (the owner's choice, empty by
  /// default; the propagation node's is stamped whenever it runs).
  List<String> get stampedServices =>
      PreferencesService.instanceSync?.rnsStampServices ?? const [];

  /// Stamp the announces of these services only, for a bridge to Sideband
  /// or NomadNet users (Python RNS 1.6.2 drops unstamped announces). An XPRS
  /// release before 1.17 reads the stamp as part of the name, so this is
  /// for the services that need it, not a default. Unknown labels are
  /// dropped; returns what was kept.
  List<String> setStampedServices(List<String> labels) {
    final known = {for (final t in _serviceTuples) t.$1};
    final keep = [
      for (final l in labels.map((e) => e.trim().toLowerCase()).toSet())
        if (known.contains(l)) l,
    ];
    PreferencesService.instanceSync?.rnsStampServices = keep;
    _applyStampTargets();
    return keep;
  }

  void _applyStampTargets() {
    RnsStamps.stampDestinations.clear();
    final id = _id;
    if (id == null) return;
    final want = stampedServices.toSet();
    if (want.isEmpty) return;
    final hashes = _serviceHashesOf(id);
    for (var i = 0; i < _serviceTuples.length; i++) {
      if (want.contains(_serviceTuples[i].$1)) {
        RnsStamps.stampDestinations.add(_hex(hashes[i]));
      }
    }
    LogService.instance.add('RNS: stamping announces of ${want.join(',')}');
  }

  // ── The LXMF propagation node an archiver runs (app/docs/lxmf.md 3) ─────
  LxmfPropZxStore? _propStore;

  /// What the node keeps and serves, for /api/rns/status `lxmfProp`; null
  /// while this host is not an archiver.
  Map<String, Object?>? get lxmfPropStats {
    final n = _lxmf?.propagationNode;
    if (n == null) return null;
    return {...n.stats(), ...?_propStore?.stats()};
  }

  /// Run the standard LXMF propagation node while this host is an archiver,
  /// and stop it when it no longer is. Called on a capacity change and
  /// before the propagation destination is announced; cheap when nothing
  /// changed.
  void _applyPropagationNode() {
    final lx = _lxmf;
    final id = _id;
    if (lx == null || id == null) return;
    if (!_isArchiverHost()) {
      if (lx.propagationNode != null) {
        lx.propagationNode = null;
        _propStore?.close();
        LogService.instance.add('LXMF: propagation node off (not an archiver)');
      }
      return;
    }
    if (lx.propagationNode != null) return;
    // Beside the service's other stores; in memory when it has none (tests).
    final p = serveStatsPath;
    final slash = p?.lastIndexOf('/') ?? -1;
    final LxmfPropagationStore store = p != null && slash > 0
        ? (_propStore ??= LxmfPropZxStore(p.substring(0, slash)))
        : LxmfMemoryPropagationStore();
    // Named for the station that keeps it: the X3, as everywhere else
    // the archiver is named (architecture.md, "The device and its people").
    final name = XprsArchive.instance.archiverName;
    lx.propagationNode = LxmfPropagationNode(
      identity: id,
      store: store,
      name: name,
      version: 'xprs',
      onForUs: lx.deliverPropagated,
      log: (m) => LogService.instance.add('LXMF prop: $m'),
    );
    LogService.instance.add('LXMF: propagation node on'
        '${name.isEmpty ? '' : ' as $name'}');
  }

  /// A pointer another Archiver told us about. It is already VERIFIED against the
  /// provider that signed it (PointerSyncClient does that before we ever see it),
  /// so a relaying Archiver cannot forge, retarget or resurrect one.
  Future<bool> acceptSyncedPointer(ProviderRecord rec) async {
    final files = _files;
    if (files == null) return false;
    final dht = files.dht;
    if (dht == null) return false;
    final stored = await dht.storeLocal(rec);
    if (stored) {
      _pointerLog?.add(rec);
      // CONTENT-PULL AFTER POINTER SYNC. Pointer sync only tells us "provider P
      // holds key K" — it never carries the note bytes. So the moment we learn a
      // new provider for a key, fetch that author's reticulum-native notes from
      // P over the link that just synced (which reliably forms, unlike the cold
      // fan-out/REQ paths). This is what actually makes a post cross between two
      // archivers over Reticulum.
      unawaited(_pullAuthorNotesFrom(rec.providerIdentity, rec.sha256));
    }
    return stored;
  }

  final Set<String> _authorPullInFlight = {};

  /// Fetch a synced author's reticulum-native notes (kind-1/6/7, `z=rns`) from
  /// [provider] and feed them into the Nomadnet feed. Called right after a
  /// pointer sync tells us [provider] holds notes from [authorKey] (a 32B x-only
  /// pubkey). Deduped in-flight; incremental via the per-author cursor. A key
  /// that is actually a file/other pointer simply yields no author matches.
  Future<void> _pullAuthorNotesFrom(
    RnsIdentity provider,
    Uint8List authorKey,
  ) async {
    final relay = _relay;
    if (relay == null || authorKey.length != 32) return;
    final authorHex = _hex(authorKey);
    if (authorHex == selfPubHex?.toLowerCase()) return; // our own notes
    final cursorKey = 'author:$authorHex';
    final flightKey = '${_hex(provider.hash)}:$authorHex';
    if (!_authorPullInFlight.add(flightKey)) return;
    try {
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final since = _relayCursor[cursorKey] ?? (nowSec - 6 * 60 * 60);
      final evs = await relay.query(
        provider,
        NostrFilter(
          kinds: const [1, 6, 7],
          authors: [authorHex],
          tags: const {'z': ['rns']},
          since: since,
          limit: 100,
        ),
        timeout: const Duration(seconds: 40),
      );
      if (evs.isEmpty) return;
      // Verify + store (so we can re-serve/re-sync them), then surface each on
      // the open Nomadnet feed via the inbound sink.
      final store = _relayStore;
      var maxSec = since;
      var kept = 0;
      for (final e in evs) {
        if (!e.verify()) continue;
        if (e.createdAt > maxSec) maxSec = e.createdAt;
        onNomadnetInbound?.call(e.toJson());
        kept++;
      }
      if (store != null) store.putAllVerified(evs, tier: Tier.stranger.index);
      _relayCursor[cursorKey] = maxSec + 1;
      _scheduleRelayCursorSave();
      if (kept > 0) {
        LogService.instance.add(
          'sync-pull: $kept note(s) for ${authorHex.substring(0, 12)} '
          'from provider ${_hex(provider.hash).substring(0, 8)}',
        );
      }
    } catch (_) {
      // link cold / no answer — the next sync round retries
    } finally {
      _authorPullInFlight.remove(flightKey);
    }
  }

  /// "This provider no longer holds that key." A removal travels like an
  /// insertion — an Archiver that never propagated them would hand out dead
  /// addresses for ever.
  void dropSyncedPointer(Uint8List key, Uint8List providerPub) {
    final dropped = _files?.dht?.demoteProvider(key, providerPub) ?? false;
    if (dropped) _pointerLog?.remove(key, providerPub);
  }

  // Which interface each live link arrived on. Bounded: a hostile peer opening
  // links must not turn this into a leak.
  final Map<String, String> _linkVia = {};

  /// Peer id → the role we last logged for it, so hearing a hub flood does not
  /// turn into a log flood.
  final Map<String, String> _relaySeenRole = {};
  static const int _maxLinkVia = 256;

  void _noteLinkVia(Uint8List linkId, String via) {
    final k = _hex(linkId);
    if (_linkVia.length >= _maxLinkVia && !_linkVia.containsKey(k)) {
      _linkVia.remove(_linkVia.keys.first);
    }
    _linkVia[k] = via;
  }

  /// The interface a link arrived on ('lan', 'ble', a hub name…), or null when
  /// we never saw it — which the Archiver reads as "the internet", the
  /// conservative reading, because the direct-link exception is generous and
  /// must never be granted by accident.
  String? interfaceOfLink(String linkIdHex) =>
      _linkVia[linkIdHex.toLowerCase()];

  /// What we can honestly say about a holder when the DHT hands it out.
  ///
  /// The DHT knows freshness. Only WE know the hardware — the relay directory
  /// holds every peer's announce, which carries its power, uplink and radios —
  /// so we fill that in, and a caller can then prefer the box on mains over
  /// somebody's phone on a metered plan (docs/NOSTR.md).
  ///
  /// It is a hint, not a credential: it is what this node believes, and whether
  /// the holder actually serves the bytes is the only real evidence.
  HolderHint? _holderHintFor(Uint8List providerPub) {
    try {
      final id = RnsIdentity.fromPublicKey(providerPub);
      final entry = _relayDir.byIdentity(id);
      if (entry == null) return null;
      final p = entry.announcement.profile;
      final ageSec =
          ((DateTime.now().millisecondsSinceEpoch - entry.lastSeenMs) ~/ 1000)
              .clamp(0, 0xffff);
      return HolderHint(
        lastHeardSec: ageSec,
        source: HintSource.direct, // we heard this announce ourselves
        power: p.power.index,
        uplink: p.uplink.index,
        links: p.links,
      );
    } catch (_) {
      return null;
    }
  }

  // ── "Who has notes from npub X?" — author provider records ────────────────
  //
  // The DHT stores POINTERS, never content: a signed ProviderRecord saying
  // "this device holds material under key K". Folders already publish under
  // their 32-byte folder key — and a NOSTR pubkey is exactly 32 bytes, so an
  // author is the same kind of key. Publishing one turns "where can I find
  // npub X" into a DHT resolve whose answer is a LIST OF DEVICES, not a server
  // (docs/NOSTR.md, road item 1).
  //
  // We publish for an author when this device is genuinely a home for them:
  // they are followed, kept, or the user touched one of their notes. Records
  // carry a 45-minute TTL and are re-published by FileTransferNode.republishAll
  // on the existing 30-minute timer, so a device that goes away simply stops
  // being an answer.

  final Set<String> _authorRecords = {}; // pubkeys we advertise (deduped)

  /// Advertise "I hold notes from [pubHex]" in the DHT. Idempotent and cheap to
  /// call repeatedly; the record itself is refreshed by the republish timer.
  Future<void> publishAuthorProvider(String pubHex) async {
    final key = _hexToBytes(pubHex.toLowerCase());
    if (key == null || key.length != 32 || _files == null) return;
    if (!_authorRecords.add(pubHex.toLowerCase())) return; // already advertised
    try {
      final holders = await _files!.publishKey(key, capacity: selfCapacity);
      // Into our own pointer log too, so the archivers that sync with us learn
      // that this device is a home for that author — without anyone having to
      // ask us.
      final rec = await ProviderRecord.create(
        providerIdentity: _id!,
        sha256: key,
        capacity: selfCapacity,
      );
      _pointerLog?.add(rec);
      LogService.instance.add(
        'social: advertising notes from ${pubHex.substring(0, 12)} '
        '($holders holder(s) took the pointer)',
      );
    } catch (e) {
      _authorRecords.remove(pubHex.toLowerCase());
      LogService.instance.add('social: author record failed: $e');
    }
  }

  /// Replace the archiver's topic set ("what I'm comfortable indexing"),
  /// persist it, and RE-ANNOUNCE — a decision the network never hears is not a
  /// decision. Empty = wide, when the hardware allows it.
  Timer? _topicsDebounce;

  void setArchiverTopics(List<String> topics) {
    final clean = [
      for (final t in topics)
        if (t.trim().isNotEmpty) t.trim().toLowerCase(),
    ];
    PreferencesService.instanceSync?.archiverTopics = clean;
    final role = _relayRole;
    if (role == null) return;
    role.interests.topics
      ..clear()
      ..addAll(clean);
    // The topics field is LIVE — it fires per keystroke. The pref and the
    // in-memory set track every edit (cheap), but the ANNOUNCE waits for two
    // quiet seconds: typing "offgrid" must not broadcast seven half-words to
    // the whole mesh.
    _topicsDebounce?.cancel();
    _topicsDebounce = Timer(const Duration(seconds: 2), () {
      final prof = CapacityGovernor.instance.lastProfile;
      if (prof != null) role.applyCapacity(prof);
      _announceRelayDest();
      LogService.instance.add(
        'archiver: topics=${clean.isEmpty ? '(everything)' : clean.join(',')} — re-announced',
      );
    });
  }

  /// Remove pointers older than [age] — preview with [dryRun]. Every REAL
  /// removal is paired with a pointer-log entry so the deletion travels to the
  /// archivers we sync with: an archiver that cleans up silently keeps its
  /// neighbours serving ghosts.
  int sweepPointersOlderThan(Duration age, {bool dryRun = false}) {
    final dht = _files?.dht;
    if (dht == null) return 0;
    final n = dht.sweepOlderThan(
      age,
      dryRun: dryRun,
      onRemoved: (r) => _pointerLog?.remove(r.sha256, r.providerPub),
    );
    if (!dryRun && n > 0) {
      LogService.instance.add(
        'archiver: swept $n pointer(s) older than ${age.inDays}d',
      );
    }
    return n;
  }

  /// Evict one provider's pointers across all keys — preview with [dryRun].
  int sweepProviderPointers(String providerPubHex, {bool dryRun = false}) {
    final dht = _files?.dht;
    final pub = _hexToBytes(providerPubHex);
    if (dht == null || pub == null) return 0;
    final n = dht.dropProviderEverywhere(
      pub,
      dryRun: dryRun,
      onRemoved: (r) => _pointerLog?.remove(r.sha256, r.providerPub),
    );
    if (!dryRun && n > 0) {
      LogService.instance.add(
        'archiver: evicted $n pointer(s) from ${providerPubHex.substring(0, 12)}',
      );
    }
    return n;
  }

  /// Lifetime query totals (DHT answers + relay REQ/COUNT + probes) — the
  /// sampler in NodeRoleApi turns deltas of this into requests-per-hour.
  int get queryTotals =>
      (_files?.dht?.queriesAnswered ?? 0) +
      (_relay?.reqsServed ?? 0) +
      (_relay?.probesAnswered ?? 0);

  /// Every author this device advertises itself as a home for.
  Set<String> get advertisedAuthors => Set.unmodifiable(_authorRecords);

  /// Advertise "I hold the note [eventIdHex]" in the DHT.
  ///
  /// An event id is a sha256 — exactly the 32-byte key the DHT already speaks —
  /// so a note we chose to keep becomes findable by id, not merely present. That
  /// is the difference between an archive and a shoebox.
  Future<void> publishNoteProvider(String eventIdHex) async {
    final key = _hexToBytes(eventIdHex.toLowerCase());
    if (key == null || key.length != 32 || _files == null) return;
    try {
      await _files!.publishKey(key, capacity: selfCapacity);
      final rec = await ProviderRecord.create(
        providerIdentity: _id!,
        sha256: key,
        capacity: selfCapacity,
      );
      _pointerLog?.add(rec);
    } catch (_) {
      // A pointer we failed to publish costs discoverability, never the note.
    }
  }

  /// Fetch one note BY ID over Reticulum — resolve who holds it, ask them,
  /// verify off the UI isolate, store.
  ///
  /// This is the privacy-ordered path: a `REQ` to a public relay tells that
  /// relay who you are looking for and when you are awake. A mesh fetch tells it
  /// nothing, because there is no "it" — only a destination hash and a peer who
  /// answers.
  Future<Map<String, dynamic>?> fetchNoteFromMesh(String eventIdHex) async {
    final files = _files;
    final relay = _relay;
    final store = _relayStore;
    final hub = _nostrHub;
    if (files == null || relay == null || store == null || hub == null) {
      return null;
    }
    final key = _hexToBytes(eventIdHex.toLowerCase());
    if (key == null || key.length != 32) return null;

    final providers = await files.resolveProviders(key);
    if (providers.isEmpty) return null;

    for (final p in providers.take(3)) {
      try {
        final events = await relay.query(
          p,
          NostrFilter(ids: [eventIdHex.toLowerCase()], limit: 1),
          timeout: const Duration(seconds: 12),
        );
        if (events.isEmpty) continue;
        // Signatures are checked on the engine isolate: RNS runs on main, and
        // secp256k1 must never (docs/performance.md §3.1).
        final verified = await hub.verifyEvents([events.first.toJson()]);
        if (verified.isEmpty) continue;
        final ev = NostrEvent.fromJson(verified.first);
        final tier = tierOf(
          ev.pubkey,
          selfPubHex: selfPubHex,
          followsHex: _mirroredAuthors,
        );
        store.putAllVerified([ev], tier: tier.index);
        LogService.instance.add(
          'social: note ${eventIdHex.substring(0, 8)} came from the MESH '
          '(no relay, no IP)',
        );
        return verified.first;
      } catch (_) {
        // That provider did not answer. The next one might; and the DHT demotes
        // a holder that never does.
      }
    }
    return null;
  }

  /// Ask the mesh: who holds [pubHex], and what do they have?
  ///
  /// Resolve the author key in the DHT → get devices → query the best few over
  /// Reticulum → verify **in the engine isolate** → store. This is the
  /// Reticulum-first path for notes: no relay, no internet, nobody's IP.
  Future<int> fetchAuthorFromMesh(String pubHex, {int limit = 50}) async {
    final files = _files;
    final relay = _relay;
    final store = _relayStore;
    final hub = _nostrHub;
    if (files == null || relay == null || store == null || hub == null) {
      return 0;
    }
    final key = _hexToBytes(pubHex.toLowerCase());
    if (key == null || key.length != 32) return 0;

    final providers = await files.resolveProviders(key);
    if (providers.isEmpty) return 0;

    final raw = <Map<String, dynamic>>[];
    // Three is plenty: the redundancy is there so we can pick a live one, not
    // so we can ask everybody and pay for it N times.
    for (final p in providers.take(3)) {
      try {
        final events = await relay.query(
          p,
          NostrFilter(
            authors: [pubHex.toLowerCase()],
            kinds: const [0, 1],
            limit: limit,
          ),
          timeout: const Duration(seconds: 12),
        );
        for (final e in events) {
          raw.add(e.toJson());
        }
        if (raw.isNotEmpty) break; // one good answer is an answer
      } catch (_) {
        // A provider that does not answer is demoted by the fetch path itself.
      }
    }
    if (raw.isEmpty) return 0;

    // Signatures are checked on the nostr-engine isolate. RNS runs on main, and
    // secp256k1 must never (docs/performance.md §3.1).
    final verified = await hub.verifyEvents(raw);
    if (verified.isEmpty) return 0;

    final batch = <NostrEvent>[];
    for (final j in verified) {
      try {
        batch.add(NostrEvent.fromJson(j));
      } catch (_) {}
    }
    final tier = tierOf(
      pubHex.toLowerCase(),
      selfPubHex: selfPubHex,
      followsHex: _mirroredAuthors,
    );
    final stored = store.putAllVerified(batch, tier: tier.index);
    LogService.instance.add(
      'social: mesh gave ${verified.length} note(s) from '
      '${pubHex.substring(0, 12)} (stored $stored, no internet involved)',
    );
    return stored;
  }

  // ── Reticulum first, the internet second ──────────────────────────────────
  //
  // Not for speed — for exposure. A Blossom fetch is content-addressed HTTPS:
  // the sha256 you ask for IS the identity of the content, and the request
  // carries your IP address on it. So a server, and everyone on the path to it,
  // learns exactly what you are reading. A Reticulum fetch carries neither: the
  // destination is a cryptographic hash and the device that answers knows a
  // destination, not a person at an address.
  //
  // A slow private fetch beats a fast one that publishes your reading list, so
  // the mesh is tried FIRST even when it is slower, and the internet is a
  // fallback the user can switch off entirely (docs/NOSTR.md, road item 8d).

  /// A 64-hex sha256 embedded in a media URL (Blossom names a blob by its hash),
  /// or null when the URL is not content-addressed and only the internet has it.
  static String? shaFromMediaUrl(String url) {
    final clean = url.split('?').first;
    final name = clean.split('/').last;
    final base = name.contains('.') ? name.split('.').first : name;
    return RegExp(r'^[0-9a-f]{64}$').hasMatch(base.toLowerCase())
        ? base.toLowerCase()
        : null;
  }

  /// Fetch media, mesh first. Returns the bytes and **which network served
  /// them**, because a privacy property nobody can observe is one nobody should
  /// believe — the UI shows the user which path was taken.
  Future<({Uint8List? bytes, String source})> fetchMediaPreferMesh(
    String url, {
    int maxBytes = 8 * 1024 * 1024,
    Duration meshTimeout = const Duration(seconds: 25),
  }) async {
    final sha = shaFromMediaUrl(url);

    // 1. The mesh. Only possible for content-addressed blobs — which is exactly
    //    what Blossom URLs are, so this covers the common case.
    if (sha != null && _up) {
      final key = _hexToBytes(sha);
      if (key != null && key.length == 32) {
        try {
          final bytes = await dhtResolveFetch(key, timeout: meshTimeout);
          if (bytes != null && bytes.isNotEmpty) {
            LogService.instance.add(
              'media: served over RETICULUM (${bytes.length}B, no IP)',
            );
            return (bytes: bytes, source: 'reticulum');
          }
        } catch (_) {
          // Nobody on the mesh has it (yet). Fall through — deliberately.
        }
      }
    }

    // 2. The internet, if the user still allows it.
    if (!(PreferencesService.instanceSync?.internetMediaFallback ?? true)) {
      LogService.instance.add(
        'media: not on the mesh, and the internet fallback is OFF',
      );
      return (bytes: null, source: 'none');
    }
    final bytes = await MediaDiskCache.instance.fetch(url, maxBytes: maxBytes);
    return (bytes: bytes, source: bytes == null ? 'none' : 'internet');
  }

  /// Is the file with this hash (hex) one of a torrent made on this device
  /// (the shelf says)? Then it is given to whoever asks, not from the budget
  /// for strangers.
  bool Function(String shaHex)? sharedOnPurpose;

  /// The serving budget / anti-abuse guard (null until the node has started).
  ServeQuota? get serveQuota => _files?.serveQuota;

  /// Who is asking for bytes: someone we know, or a stranger?
  ///
  /// A requester is identified by the key on its link. We recognise our own
  /// pubkey, the people we follow, and the accounts the user asked this device
  /// to be a home for. Everything else is a stranger — including a peer whose
  /// identity we simply cannot read, which is the safe reading of not knowing.
  Requester _requesterTrust(String requester) {
    final r = requester.toLowerCase();
    if (r.isEmpty) return Requester.stranger;
    final me = selfPubHex?.toLowerCase();
    if (me != null && r == me) return Requester.trusted;
    if (_follows.contains(r) || keepDataPubkeys.contains(r)) {
      return Requester.trusted;
    }
    return Requester.stranger;
  }

  /// Allow or forbid serving files (e.g. set false on metered/cellular). When
  /// off, we still fetch; we just decline to serve and let our records age out.
  set servingAllowed(bool v) {
    final q = _files?.serveQuota;
    if (q != null) q.servingAllowed = v;
  }

  /// Announce ourselves as a provider of [fileHash] (auto-seed): publish a signed
  /// provider record into the DHT. Returns the number of holders that accepted.
  Future<int> dhtPublish(Uint8List fileHash, {int? capacity}) async {
    if (!_up) return 0;
    return _files?.publishProvider(
          fileHash,
          capacity: capacity ?? selfCapacity,
          manifestHash: await _pieceListFor(fileHash),
        ) ??
        0;
  }

  /// The reference of the piece list of a file this node holds, as `ph:`
  /// writes it (`<43 base64url>.xpl`, spec 7.7.2), or null when the file is
  /// one piece or not held.
  Future<String?> pieceListRefFor(String shaHex) async {
    final sha = _bytesFromHex(shaHex.toLowerCase());
    if (sha == null) return null;
    final list = await _pieceListFor(sha);
    if (list == null) return null;
    final b64 = MediaRef.hexToB64u(_hex(list));
    return b64 == null ? null : '$b64.xpl';
  }

  /// File hash (hex) to the hash of its piece list, for files this node
  /// already cut. Bounded; a miss only costs hashing the file again.
  final Map<String, Uint8List> _pieceListOf = {};

  /// The piece list of a file this node holds, stored and advertised like any
  /// blob, as the hash a provider record names; null for a file of one piece
  /// or one not in the serve archive.
  ///
  /// Only a published FOLDER attached one. Everything else a station shared
  /// or re-seeded (chat media, a fetched release) was advertised without, so
  /// a downloader found no list and took the whole file from one holder, the
  /// path that stalls (docs/torrents.md 16.4). Now every holder of a file of
  /// more than one piece says where its piece list is.
  Future<Uint8List?> _pieceListFor(Uint8List fileHash) async {
    final hex = _hex(fileHash);
    final known = _pieceListOf[hex];
    if (known != null) return known;
    final src = fileServeSource;
    if (src is! MediaFileSource) return null;
    try {
      Uint8List? blob;
      final size = src.archive.sizeOf(hex);
      if (size != null) {
        blob = await pieceListOfRanged(
            size, (off, len) => src.archive.readRange(hex, off, len));
      } else {
        // A file this station serves from disk (a mirrored release, a
        // firmware image): its pieces hashed on a worker, a piece of it in
        // memory at a time, never the file whole (performance.md 8.9).
        final held = XprsFileServer.instance.heldFor(hex);
        if (held == null || held.path.isEmpty || held.size <= kPieceMinBytes) {
          return null;
        }
        // A top-level function, not a closure here: a closure shares this
        // method's context, and the media source the closure above holds
        // (an open file) cannot be sent to the worker.
        blob = await _pieceListOfDiskFile(held.path, held.size);
      }
      if (blob == null) return null;
      final token = await src.archive.putBytesAsync(blob, 'pieces');
      final listHex = MediaRef.b64uToHex(MediaRef.parse(token)?.sha256 ?? '');
      final list = listHex == null ? null : _bytesFromHex(listHex);
      if (list == null) return null;
      // A downloader must be able to FIND the list too.
      await _files?.publishKey(list, capacity: selfCapacity);
      if (_pieceListOf.length >= 256) {
        _pieceListOf.remove(_pieceListOf.keys.first);
      }
      _pieceListOf[hex] = list;
      LogService.instance.add('RNS/files: piece list for '
          '${hex.substring(0, 8)} (${blob.length ~/ 32} pieces)');
      return list;
    } catch (e) {
      LogService.instance
          .add('RNS/files: piece list for ${hex.substring(0, 8)} failed: $e');
      return null;
    }
  }

  /// THE single content-addressed fetch path over Reticulum, used by folders /
  /// updates / the wapp store AND APRS shared media. Given a file's [sha] (32B):
  ///   1. return a local copy if we already hold it (instant, no network);
  ///   2. if [fromCallsign] is set, fetch DIRECTLY from that sender (the most
  ///      reliable cross-network path — it's exactly who referenced the file);
  ///   3. otherwise / on miss, discover providers via the DHT and multi-source
  ///      fetch.
  /// The bytes are sha256-verified by the file layer (every chunk + the whole
  /// file), then stored in the serve archive under [ext] and re-advertised (a
  /// provider record) so this node becomes a holder others can pull from — every
  /// downloader becomes a seeder. Returns the verified bytes, or null on failure.
  Future<Uint8List?> fetchContentAddressed(
    Uint8List sha, {
    String ext = '',
    String? fromCallsign,
    Duration timeout = const Duration(seconds: 30),
    int size = 0,
  }) async {
    // 1) Local hit — content is addressed by sha, so a copy we hold is identical
    // and instant. Lets a mirror answer when the owner is offline. Already a
    // holder, so no re-seed needed.
    final local = localFileBytes(sha);
    if (local != null) return local;
    if (!_up) return null;
    Uint8List? bytes;
    // 2) A file of more than one piece, when its exact length is known: by
    // pieces from every holder first (spec 7.7.2). The whole file from one
    // holder used to be tried first, and it is the path that stalls on a
    // large file (docs/torrents.md 16.4); pieces resume, verify as they
    // arrive and do not depend on one holder staying up.
    final f = _files;
    if (size > kPieceMinBytes && f != null) {
      bytes = await _fetchPiecesBySha(f, sha, size, timeout,
          also: fromCallsign);
    }
    // 3) Direct from the named sender (route learned from its chat announce).
    if ((bytes == null || bytes.isEmpty) &&
        fromCallsign != null &&
        fromCallsign.isNotEmpty) {
      bytes = await fetchFileFromCallsign(sha, fromCallsign, timeout: timeout);
    }
    // 4) DHT discovery + multi-source fetch.
    if (bytes == null || bytes.isEmpty) {
      bytes = await dhtResolveFetch(sha, timeout: timeout, size: size);
    }
    if (bytes == null || bytes.isEmpty) return null;
    await _archiveAndReseed(sha, bytes, ext);
    return bytes;
  }

  /// [fetchContentAddressed] for a file too big to hold (an app update): by
  /// pieces from every holder, each piece written into `<path>.part` as it
  /// verifies, resumed from the pieces already there, the whole hashed on a
  /// worker and renamed to [path]. Never on the heap whole and never copied
  /// into the media store. A copy this station holds is copied on disk.
  /// True once [path] holds the verified file.
  Future<bool> fetchContentAddressedToFile(
    Uint8List sha,
    String path, {
    required int size,
    String? fromCallsign,
    Duration timeout = const Duration(minutes: 20),
  }) async {
    final hex = _hex(sha);
    final held = XprsFileServer.instance.heldFor(hex);
    if (held != null && held.path.isNotEmpty && held.path != path) {
      try {
        await fs.file(held.path).copy(path);
        return true;
      } catch (_) {}
    }
    final f = _files;
    if (!_up || f == null || size <= kPieceMinBytes) return false;
    final src = await _pieceSources(f, sha, also: fromCallsign);
    final tag = hex.substring(0, 8);
    if (src == null) return false;
    final part = '$path.part';
    final ok = await fetchByPiecesToFile(f,
        fileHash: sha,
        size: size,
        providers: src.providers,
        manifest: src.manifest,
        partPath: part,
        timeout: timeout,
        log: (m) => LogService.instance.add('RNS/files: $tag: $m'));
    if (!ok) return false;
    final got =
        await BackgroundService.runOffThread(() => flashSha256OfFile(part));
    if (got != hex) {
      LogService.instance.add('RNS/files: $tag: pieces verified but the file '
          'does not hash to its digest');
      for (final p in [part, '$part.have']) {
        try {
          await fs.file(p).delete();
        } catch (_) {}
      }
      return false;
    }
    await fs.file(part).rename(path);
    try {
      await fs.file('$part.have').delete();
    } catch (_) {}
    LogService.instance.add('RNS/files: $tag: $size B by pieces from '
        '${src.providers.length} holder(s), to disk');
    return true;
  }

  /// Store verified content-addressed [bytes] in the serve archive and advertise
  /// ourselves as a provider so peers can fetch them from us (re-seed).
  Future<void> _archiveAndReseed(
      Uint8List sha, Uint8List bytes, String ext) async {
    final src = fileServeSource;
    if (src is MediaFileSource) {
      try {
        await src.archive.putBytesAsync(bytes, ext);
      } catch (e) {
        // A missing/non-media extension (e.g. an empty ext) must NOT discard a
        // file we already fetched successfully — the caller still gets the
        // bytes. We just can't honestly re-seed what we couldn't store, so skip
        // advertising ourselves as a provider in that case.
        LogService.instance.add(
          'RNS/files: archive skipped for ${_hex(sha).substring(0, 8)} ($e)',
        );
        return;
      }
    }
    // Become a provider, saying where the piece list is ([dhtPublish]).
    // ignore: discarded_futures
    dhtPublish(sha);
  }

  /// This node's LXMF delivery destination hash (peers address messages here).
  String? get lxmfDeliveryHex {
    final h = _lxmf?.deliveryDestHash;
    return h == null ? null : _hex(h);
  }

  /// Received LXMF messages (verified). Newest appended.
  List<Map<String, dynamic>> get lxmfInbox => List.unmodifiable(_lxmfInbox);

  // ── Outbound retry ─────────────────────────────────────────────────────
  //
  // "Held for relay" is not delivery. It means the recipient must PULL from our
  // mailbox — which only happens if they already know us as a contact. Between
  // two devices that just met (the Reticulum graph → Message path), nobody ever
  // pulls, and the message sits in memory forever. Observed live: a message
  // between a phone and a desktop ON THE SAME LAN, one hop apart, never arrived.
  //
  // So we keep trying the direct link on a backoff for as long as the app is up.
  //
  // TWO RULES this queue lives by, both learned the hard way on-device:
  //  - The retry re-sends the SAME PACKED BYTES. Re-creating the message put a
  //    fresh timestamp inside the hashed payload, so every retry was a new
  //    envelope with a new hash — the receiver's hash dedup was blind to it and
  //    the user saw the same text as two or three bubbles. Identical bytes make
  //    every dedup on the pipeline (wapp gseen, mailbox content key) just work.
  //  - The ladder starts FAST. A LAN link that failed its first handshake (a
  //    stale hub-pinned path, healed moments later) is deliverable within
  //    seconds; waiting 20-30s made same-room messaging feel broken because it
  //    was.
  final List<Map<String, Object?>> _lxmfRetries = [];
  Timer? _lxmfRetryTimer;
  static const List<int> _lxmfBackoffSec = [2, 5, 10, 20, 60, 300, 1800];

  /// How long a retry waits when there is no evidence the peer can be reached.
  /// Re-checking is free (no transmission); only the check repeats.
  static const int _lxmfParkMs = 60 * 1000;

  /// A beacon older than this is not evidence that the peer is still in range.
  /// Three times the beacon period, so one missed beacon does not park a peer
  /// that is simply having a bad minute.
  static const int _lxmfAudibleMs = 3 * 60 * 1000;

  /// Is there any reason to believe a transmission would reach [destHex]?
  ///
  /// Two kinds of evidence, and either will do: a path the transport holds
  /// (which covers the internet, LAN and WiFi Direct, where no beacon exists
  /// and airtime is not rationed), or the peer's XPRS beacon heard recently —
  /// the same beacon that already tells us its callsign and where to write to
  /// it (section 10.6).
  /// Test hook for the rule above: is a retry to [destHex] worth airtime?
  /// Beacon evidence only — the path half needs a live transport.
  @visibleForTesting
  bool debugRetryWorthwhile(String destHex) {
    final heard = _lxmfCallsignAt[destHex.trim().toLowerCase()];
    if (heard == null) return false;
    return DateTime.now().millisecondsSinceEpoch - heard < _lxmfAudibleMs;
  }

  bool _peerReachable(String destHex, Uint8List dh) {
    if (_transport?.hasPath(dh) ?? false) return true;
    final heard = _lxmfCallsignAt[destHex.trim().toLowerCase()];
    if (heard == null) return false;
    return DateTime.now().millisecondsSinceEpoch - heard < _lxmfAudibleMs;
  }

  /// Stable key for the outgoing-queue row: one logical send is one row across
  /// restarts, so a message re-queued before its persisted copy loaded does not
  /// double. Content-keyed on the packed bytes (their LXMF hash is what the peer
  /// dedups on anyway), scoped by destination.
  static String _txKey(String destHex, Uint8List packed) =>
      '$destHex:${MeshStore.contentKey(packed)}';

  void _queueLxmfRetry(String destHex, Uint8List packed, String title,
      String content, Map<int, Object?>? fields) {
    // Wapp datagrams have their own delivery story; only user messages retry.
    if (fields != null && fields.containsKey(_kWappLxmfField)) return;
    final key = _txKey(destHex, packed);
    if (_lxmfRetries.any((e) => e['key'] == key)) return; // already queued
    final at = DateTime.now().millisecondsSinceEpoch + _lxmfBackoffSec[0] * 1000;
    _lxmfRetries.add({
      'key': key,
      'dest': destHex,
      'packed': packed,
      'title': title, // display only (pending strip)
      'content': content,
      'try': 0,
      'at': at,
    });
    // Persist it: the core's outgoing-packet queue survives a restart, so an
    // undelivered receipt is retried until the target confirms rather than lost
    // when the app is swiped away (docs/store-and-forward.md; the wapp keeps no
    // outbound state, this is the core's).
    MeshStore.instance.txPut(key, destHex, packed, title, content, 0, at);
    if (_lxmfRetries.length > 100) {
      final dropped = _lxmfRetries.removeAt(0);
      MeshStore.instance.txDrop(dropped['key'] as String? ?? '');
    }
    _notifyLxmf();
    _armLxmfPump();
  }

  /// Does the path to [dest] stay clear of the internet: nobody's hub in
  /// between, nearby or connected to our own hub from wherever they are?
  bool _pathIsLocal(Uint8List dest) {
    final via = _transport?.pathFor(dest)?.via ?? '';
    return via.startsWith('lanhub#') || rnsIfaceIsLocal(rnsIfaceKind(via));
  }

  /// [_pathIsLocal] for an LXMF address in hex; false without a path.
  bool lxmfPathIsLocal(String destHex) {
    final dh = _bytesFromHex(destHex);
    return dh != null && _pathIsLocal(dh);
  }

  /// Retries ended by the recipient's proof, for status.
  int lxmfRetriesProved = 0;

  /// The recipient proved [m]: it has it, so nothing is sent again.
  void _lxmfProved(LxmfMessage m) {
    _lxmfHere(_hex(m.destinationHash));
    final key = _txKey(_hex(m.destinationHash), m.packed);
    final i = _lxmfRetries.indexWhere((e) => e['key'] == key);
    if (i < 0) return;
    _lxmfRetries.removeAt(i);
    MeshStore.instance.txDrop(key);
    lxmfRetriesProved++;
    _notifyLxmf();
  }

  /// Wake when the next retry is due, and not before. This was a one-second
  /// scan for as long as anything was queued: a phone holding one message
  /// for a peer who left (parked for [_lxmfParkMs]) woke 3,600 times an hour
  /// to compare one timestamp. One shot at the earliest `at`; each run arms
  /// the next. Background delivery rides the native heartbeat instead (see
  /// [_armLxmfBackground]).
  void _armLxmfPump() {
    _lxmfRetryTimer?.cancel();
    _lxmfRetryTimer = null;
    if (_lxmfRetries.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var next = _lxmfRetries.first['at'] as int;
    for (final e in _lxmfRetries) {
      final at = e['at'] as int;
      if (at < next) next = at;
    }
    // Not up yet: nothing can leave, and a due entry would otherwise arm a
    // timer of zero in a loop. A minute is what bringing the node up costs.
    final ready = _up && _lxmf != null && _id != null;
    final wait = ready ? (next - now).clamp(250, 600000) : 60000;
    _lxmfRetryTimer = Timer(Duration(milliseconds: wait), () {
      _lxmfRetryTimer = null;
      unawaited(_runLxmfRetries());
    });
  }

  /// The foreground [Timer] above is throttled to nothing once Android
  /// backgrounds the app (docs/performance.md 8.2), so the queue's retries
  /// ALSO ride the 2 s native heartbeat — the same stack XprsCatchup uses. The
  /// scan is a no-op when nothing is due, so a shared tick costs nil.
  bool _lxmfBgArmed = false;
  void _armLxmfBackground() {
    if (_lxmfBgArmed || !platform.isAndroid) return;
    _lxmfBgArmed = true;
    CoreHost.keepAlive.addTickListener(_onLxmfNativeTick);
  }

  void _onLxmfNativeTick() => unawaited(_runLxmfRetries());

  /// Reload the persistent outgoing-packet queue at startup and resume its
  /// ladder. An `at` in the past (queued before the restart) is simply due, so
  /// the first scan attempts it at once. Also arms the background driver.
  void _restoreOutboundQueue() {
    if (MeshStore.instance.ready) {
      var restored = 0;
      for (final e in MeshStore.instance.txLoad()) {
        final key = e['key'] as String? ?? '';
        if (key.isEmpty || _lxmfRetries.any((x) => x['key'] == key)) continue;
        _lxmfRetries.add(e);
        restored++;
        if (_lxmfRetries.length > 100) {
          final dropped = _lxmfRetries.removeAt(0);
          MeshStore.instance.txDrop(dropped['key'] as String? ?? '');
        }
      }
      if (restored > 0) {
        LogService.instance.add('RNS/lxmf: restored $restored queued outgoing '
            'packet(s) — resuming delivery');
        _notifyLxmf();
        _armLxmfPump();
      }
    }
    _armLxmfBackground();
  }

  // One scan at a time. Each entry AWAITS a send that can take 12s, while the
  // timer keeps firing every second — so scans overlapped, the same message was
  // pushed several times over, and the log filled with a line a second. The
  // scan is a no-op when nothing is due; it must also be a no-op while the
  // previous one is still working.
  bool _lxmfRetryBusy = false;

  Future<void> _runLxmfRetries() async {
    if (_lxmfRetries.isEmpty) return;
    // The run in progress arms the next wake when it ends.
    if (_lxmfRetryBusy) return;
    final r = _lxmf;
    if (!_up || r == null || _id == null) {
      _armLxmfPump(); // a minute from now (see there)
      return;
    }
    _lxmfRetryBusy = true;
    try {
      await _runLxmfRetriesInner(r);
    } finally {
      _lxmfRetryBusy = false;
      _armLxmfPump();
    }
  }

  Future<void> _runLxmfRetriesInner(LxmfRouter r) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final e in List<Map<String, Object?>>.from(_lxmfRetries)) {
      if ((e['at'] as int) > now) continue;
      // Proved while an earlier entry was being sent.
      if (!_lxmfRetries.contains(e)) continue;
      final destHex = e['dest'] as String;
      final dh = _bytesFromHex(destHex);
      if (dh == null) {
        _lxmfRetries.remove(e);
        MeshStore.instance.txDrop(e['key'] as String? ?? '');
        continue;
      }
      final t = _transport;
      // A retry is only worth airtime if something changed since the last
      // attempt, and on a radio the thing that changes is whether the peer is
      // still there. Re-airing into a room the peer walked out of tells us
      // nothing and costs a duty cycle everyone else shares — on LoRa at SF9 a
      // single packet owes seconds of silence (docs/XPRS.md section 31.1: a
      // retry is not a new packet).
      //
      // So a rung is spent only against evidence of reachability: a live path,
      // or the peer's own beacon heard recently. With neither, the entry is
      // PARKED — not dropped, not counted as a try — and the message stays
      // held for pickup. A peer that returns in an hour resumes its ladder
      // instead of having spent it into an empty room.
      if (!_peerReachable(destHex, dh)) {
        if (t != null) t.requestPath(dh); // cheap, throttled, and it is the ask
        e['at'] = now + _lxmfParkMs;
        MeshStore.instance
            .txAdvance(e['key'] as String? ?? '', e['try'] as int, e['at'] as int);
        continue;
      }
      // Nobody answers there: all that waits for it waits for one attempt. In
      // memory only, a hundred rows of it are not worth a hundred writes.
      final away = destHex.toLowerCase();
      if (!lxmfAway.mayTry(away) && !_isBeside(dh)) {
        final next = lxmfAway.nextAt(away);
        e['at'] = next > now ? next : now + 2000;
        continue;
      }
      if (t != null && !t.hasPath(dh)) t.requestPath(dh);
      // Same bytes as the original attempt — same hash end to end.
      final msg = LxmfMessage.unpack(e['packed'] as Uint8List);
      if (msg == null) {
        _lxmfRetries.remove(e);
        MeshStore.instance.txDrop(e['key'] as String? ?? '');
        continue;
      }
      // A rung of the ladder is not fresh evidence about the route: it must
      // not drop the path everything else to this peer is using.
      final attempt = lxmfAway.begin(away);
      final outcome = await r.deliver(msg,
          timeout: const Duration(seconds: 12), dropPathOnFailure: false);
      _lxmfSaid(away, outcome, attempt);
      if (!_lxmfRetries.contains(e)) continue; // proved meanwhile
      // Only a CONFIRMED delivery retires a retry. An unacknowledged single
      // packet keeps its place in the ladder, which is the whole point.
      final ok = outcome == LxmfDelivery.confirmed;
      final who = destHex.length >= 8 ? destHex.substring(0, 8) : destHex;
      final n = (e['try'] as int) + 1;
      final key = e['key'] as String? ?? '';
      if (ok) {
        _lxmfRetries.remove(e);
        MeshStore.instance.txDrop(key);
        _notifyLxmf();
        LogService.instance
            .add('RNS/lxmf: retry $n delivered to $who over a direct link');
      } else if (n >= _lxmfBackoffSec.length) {
        // Give up on pushing; the copy stays in the mailbox for a pull.
        _lxmfRetries.remove(e);
        MeshStore.instance.txDrop(key);
        _notifyLxmf();
        LogService.instance.add(
            'RNS/lxmf: $who unreachable after $n tries — left for relay pickup');
      } else {
        e['try'] = n;
        e['at'] = now + _lxmfBackoffSec[n] * 1000;
        MeshStore.instance.txAdvance(key, n, e['at'] as int);
      }
    }
  }

  void _lxmfSaid(String dest, LxmfDelivery outcome, int attempt) {
    switch (outcome) {
      case LxmfDelivery.confirmed:
        lxmfAway.unsaid(dest);
        _lxmfHere(dest);
      // Sent as one packet. Beside us that is all there is to know; passed on
      // by a neighbour it counts as not answered until the proof is here, which
      // ends the pause and sends the rest.
      case LxmfDelivery.sentUnconfirmed:
        _isBeside(_bytesFromHex(dest)) ? lxmfAway.unsaid(dest) : lxmfAway.failed(dest, attempt);
      case LxmfDelivery.failed:
        lxmfAway.failed(dest, attempt);
    }
  }

  static final RegExp _wireTypeRe = RegExp(r'(?:^| )t:([a-z]+)');
  static String _wireType(String wire) => _wireTypeRe.firstMatch(wire)?.group(1) ?? '';

  /// Send an LXMF message to [destHex] (a peer's LXMF delivery destination hash,
  /// learned from its announce). Returns true once delivered over the link.
  Future<bool> sendLxmf({
    required String destHex,
    String title = '',
    String content = '',
    Map<int, Object?>? fields,
    /// The form the sender chose for THIS message (docs/XPRS.md section 9.2:
    /// `x:` sealed, `m:` plain). Private is the default for a direct message
    /// (9.4). It is a per-message argument and not a stored mode, because the
    /// wire form is per packet and either side may switch at any point.
    bool private = true,
    /// Hand a copy to the courier if this does not arrive (12.7).
    ///
    /// False for a wire this station did not write: an archiver replaying its
    /// spool is not the sender of that mail, and parking it made it re-air
    /// other people's old correspondence on every page it served, and file it
    /// as its own (2026-09-16).
    bool arm = true,
    /// Return true for a message handed to the radio unacknowledged, too
    /// (see [wappSendTo]). The retry ladder is the same either way.
    bool sentIsEnough = false,
    /// See [wappSendTo].
    Duration proofWithin = Duration.zero,
    /// Told the LXMF message hash once the message is made (the bridge
    /// matches a later reply or reaction to it).
    void Function(Uint8List hash)? onCreated,
    /// The stamp the recipient's announce asks for (0: none).
    int stampCost = 0,
  }) async {
    final r = _lxmf;
    if (!_up || r == null || _id == null) return false;
    final dh = _bytesFromHex(destHex);
    if (dh == null) return false;
    // Record the outgoing chat optimistically NOW (before the path-heal wait
    // below, which can take seconds) so it shows in the thread immediately. Skip
    // wapp-datagram sends (0xB0), which aren't user chat.
    if (fields == null || !fields.containsKey(_kWappLxmfField)) {
      _recordLxmf(destHex, incoming: false, text: content, title: title);
    }
    // The recipient is in the room: hand this to the radio, not to the hubs.
    //
    // An LXMF destination is a Reticulum address, so a message addressed to one
    // goes looking for a Reticulum path — and BLE does not carry Reticulum
    // (docs/architecture.md section 4). Measured on the bench: a DM to a phone
    // one desk away, with no internet, took ten minutes while the sender kept
    // posting it into an eighteen-hop hub route that could not possibly reach
    // it.
    //
    // When that destination belongs to a callsign whose radio we can hear
    // ourselves, the same message is ALSO armed for the courier, which packs it
    // as a signed XPRS 1:1 to the callsign — the lane BLE actually carries.
    // `waitFirst: false` because there is nothing to wait for: the usual
    // twenty-second head start exists to let Reticulum win when Reticulum has
    // a chance, and here it does not.
    //
    // The LXMF send still goes ahead. Whichever arrives first wins and the
    // other is deduplicated on the derived identifier, exactly as a message
    // heard twice over two bearers always has been.
    final peerCall = callsignForLxmfDest(destHex);
    if (arm &&
        peerCall.isNotEmpty &&
        content.isNotEmpty &&
        MeshService.instance.isDirectNeighbour(peerCall)) {
      MeshCourier.instance.armLxmf(
          destHex: destHex,
          text: content,
          waitFirst: false,
          private: private);
    }

    // Self-heal: if we have no path to the recipient yet, pull one (path
    // request) and wait briefly. This lets delivery reach a peer whose announce
    // never passively flooded to us over busy/asymmetric public hubs.
    final t = _transport;
    // Nobody answers there: this waits with the rest for the next attempt.
    final away = destHex.trim().toLowerCase();
    final waits = !lxmfAway.mayTry(away,
            urgent: arm && (title != 'xprs' || _wireType(content) == 'message')) &&
        !_isBeside(dh);
    if (!waits && t != null && !t.hasPath(dh)) {
      t.requestPath(dh);
      // 3s, not more: on a LAN the (now answered — see onPathRequest) path
      // request resolves in well under a second, and on WAN the fast retry
      // ladder covers the slow case. The old 12s poll was the single biggest
      // fixed delay in the pipeline.
      // Woken by the path's arrival (awaitPath), not a look every 150 ms.
      await t.awaitPath(dh, const Duration(seconds: 3));
    }
    final msg = await LxmfMessage.create(
      destinationHash: dh,
      source: _id!,
      title: title,
      content: content,
      fields: fields,
      stampCost: stampCost,
    );
    onCreated?.call(msg.hash);
    if (waits) {
      r.hold(msg);
      // An ask or a sighting is old by the time somebody is back.
      final soon = lxmfAway.nextAt(away) - DateTime.now().millisecondsSinceEpoch < 60000;
      if (soon ||
          !const {'command', 'observation'}.contains(title == 'xprs' ? _wireType(content) : '')) {
        _queueLxmfRetry(destHex, msg.packed, title, content, fields);
      }
      if (arm) {
        MeshCourier.instance
            .armLxmf(destHex: destHex, text: content, private: private);
      }
      return false;
    }
    final attempt = lxmfAway.begin(away);
    // Say which of the two things actually happened. The router logs "stored
    // message for relay" BEFORE it tries the direct link (deliberately — see
    // LxmfRouter.send_), so that line alone reads as failure even when the
    // message went straight through. Without this, "did my LXMF message get
    // there?" is unanswerable from the log.
    // 10s, not the 30s default: on any healthy path the handshake completes in
    // well under a second, and the fast retry ladder (first rung 2s) plus the
    // router's own broadcast failover recover the rest. Waiting 30s only
    // delayed the retry that would actually deliver.
    final outcome = await r.deliver(msg,
        timeout: const Duration(seconds: 10), proofWithin: proofWithin);
    final ok = outcome == LxmfDelivery.confirmed;
    _lxmfSaid(away, outcome, attempt);
    final who = destHex.length >= 8 ? destHex.substring(0, 8) : destHex;
    LogService.instance.add(switch (outcome) {
      LxmfDelivery.confirmed => 'RNS/lxmf: delivered to $who over a direct link',
      // Handed to the radio with nothing acknowledging it. Saying "delivered"
      // here is what let a reply vanish: no retry was queued, and both ends
      // believed it had arrived.
      // (A wapp datagram is not retried: [_queueLxmfRetry] says so.)
      LxmfDelivery.sentUnconfirmed => fields != null &&
              fields.containsKey(_kWappLxmfField)
          ? 'RNS/lxmf: one packet to $who, unacknowledged'
          : 'RNS/lxmf: one packet to $who, unacknowledged — retrying until it is',
      LxmfDelivery.failed =>
        'RNS/lxmf: no direct link to $who — held for relay pickup',
    });
    // Anything not confirmed gets the ladder. An unacknowledged datagram is
    // exactly the case that needs it; the recipient drops the duplicate if the
    // first copy did land (LxmfRouter dedups on the envelope hash).
    if (!ok) _queueLxmfRetry(destHex, msg.packed, title, content, fields);
    // A person on LXMF who is away fetches from a propagation node: leave a
    // copy with one, as their own client would (app/docs/lxmf.md 4). The
    // direct ladder goes on; whichever arrives first, the other is dropped
    // on the message hash.
    if (!ok && (r.standardSinglePacket?.call(dh) ?? false)) {
      unawaited(_leaveWithNode(r, msg));
    }
    // Whether this needed a carrier is not knowable yet — MeshCourier asks the
    // retry queue twenty seconds from now, when "did it arrive" has an answer.
    if (arm) {
      MeshCourier.instance
          .armLxmf(destHex: destHex, text: content, private: private);
    }
    return ok || (sentIsEnough && outcome == LxmfDelivery.sentUnconfirmed);
  }

  Future<int>? _nodeFetch;

  /// Fetch the mail LXMF clients left for us on the nearest propagation
  /// nodes heard (app/docs/lxmf.md 4), or on [only] when it is one of them.
  /// One fetch at a time; each node's link is closed after. Our own node
  /// needs no fetch: what it takes for us is delivered at once.
  Future<int> fetchLxmfFromNodes({LxmfNode? only}) {
    final running = _nodeFetch;
    if (running != null) return running;
    final f = _nodeFetch = _fetchNodes(only).whenComplete(() => _nodeFetch = null);
    return f;
  }

  Future<int> _fetchNodes(LxmfNode? only) async {
    final r = _lxmf;
    final me = _id;
    final t = _transport;
    if (!_up || r == null || me == null || t == null) return 0;
    var nodes = XprsLxmfBridge.instance.nearestNodes(except: r.propagationDestHash);
    if (only != null) nodes = [for (final n in nodes) if (n.destHex == only.destHex) n];
    var got = 0;
    for (final n in nodes) {
      final key = 'lxmf-node:${n.destHex}';
      final c = _apiClients[key] = RnsRequestClient(
        peer: RnsIdentity.fromPublicKey(n.publicKey),
        appName: kLxmfApp,
        aspects: kLxmfPropagationAspects,
        send: (raw) => _transport?.sendLinkAware(raw),
        nextHopForDest: (h) => _transport?.pathFor(h)?.nextHop,
        hasPathForDest: (h) => _transport?.hasPath(h) ?? false,
        nextHopMtuForDest: (h) => _transport?.nextHopInterfaceHwMtu(h) ?? kRnsMtu,
        awaitPathForDest: _awaitPathFor,
        requestPath: (h) => _transport?.requestPath(h, force: true),
        log: (m) => LogService.instance.add('RNS/lxmf-node: $m'),
      );
      try {
        final msgs = await lxmfFetchFromNode(c, me);
        for (final m in msgs) {
          await r.deliverPropagated(m);
        }
        got += msgs.length;
        if (msgs.isNotEmpty) {
          LogService.instance.add('LXMF: fetched ${msgs.length} message(s) from '
              'node ${n.name.isEmpty ? n.destHex.substring(0, 8) : n.name}');
        }
      } catch (e) {
        LogService.instance.add('LXMF: fetch from a node failed ($e)');
      } finally {
        c.close();
        _apiClients.remove(key);
      }
    }
    return got;
  }

  /// Leave [msg] with the nearest propagation node heard, or with our own
  /// when we run one and hear no other.
  Future<void> _leaveWithNode(LxmfRouter r, LxmfMessage msg) async {
    final bridge = XprsLxmfBridge.instance;
    final node = bridge.nodeFor(except: r.propagationDestHash);
    try {
      if (node != null) {
        final ok = await r.propagate(msg, RnsIdentity.fromPublicKey(node.publicKey),
            node.stampCost,
            hop: _transport?.pathFor(node.dest)?.nextHop);
        if (ok) bridge.leftWithNode++;
        return;
      }
      final own = r.propagationNode;
      final rid = r.identityForDest?.call(msg.destinationHash);
      if (own == null || rid == null) {
        LogService.instance.add('LXMF: no propagation node heard to leave a '
            'message with');
        return;
      }
      final entry = await lxmfPropagationEntry(msg, rid, own.stampCost);
      final got = await own.ingest([
        DateTime.now().millisecondsSinceEpoch / 1000.0,
        [entry],
      ]);
      if ((got?.accepted ?? 0) > 0) {
        bridge.leftWithNode++;
        LogService.instance.add('LXMF: kept a message for '
            '${XprsLxmfBridge.shortName(msg.destinationHash)} on our own node');
      }
    } catch (e) {
      LogService.instance.add('LXMF: leaving a message with a node failed ($e)');
    }
  }

  /// This node's LXMF propagation (cooperative mailbox) destination hash, hex.
  String? get lxmfPropagationHex {
    final lx = _lxmf;
    return lx == null ? null : _hex(lx.propagationDestHash);
  }

  /// Pull store-and-forwarded messages a peer is holding for us from its
  /// propagation destination [propDestHex]. We initiate the link (works even
  /// when our inbound is unreachable). Returns the number of messages delivered.
  Future<int> pullLxmf(String propDestHex) async {
    final lx = _lxmf;
    final dh = _bytesFromHex(propDestHex);
    if (!_up || lx == null || dh == null) return 0;
    return lx.pullFrom(dh);
  }

  // ── Short-code rendezvous (discovery without a directory) ──────────────────
  // A public short code (e.g. a circle's "5cc-d08") is deterministically mapped
  // to an RNS identity. A circle owner/member ANNOUNCES a "circles/rv" dest of
  // that identity carrying its real address; a joiner holding only the short
  // code derives the same identity, PATH-REQUESTS the dest, and reads the
  // address — bootstrapping addressed contact. Not secret (the code is public);
  // it is only a meeting point, membership is still owner-approved + encrypted.
  final Map<String, Uint8List> _rvCache = {}; // seedHex -> resolved appData
  final Set<String> _rvPending = {};
  // Active rendezvous beacons we (the owner) keep fresh: seedHex -> (appData,
  // lastRefreshMs). The wapp re-asserts each via rvAnnounce roughly once per
  // circle_tick (~15s), but a fresh circle needs its beacon propagated FAST and
  // OFTEN for a joiner's path request to land, so a host timer re-announces every
  // few seconds independent of the slow wapp tick. Entries not re-asserted for a
  // while (circle deleted / no longer owned) expire so this never grows unbounded.
  final Map<String, ({Uint8List appData, int lastMs, String tag})> _rvActive =
      {};
  Timer? _rvTimer;
  static const Duration _rvReannounceEvery = Duration(seconds: 8);
  static const int _rvActiveTtlMs = 90 * 1000;
  // rvDestHashHex -> the rv identity we (the owner) hold for it, so we can RECEIVE
  // a join request sent connectionlessly to our rendezvous dest and decrypt it.
  // This is the first-contact channel: a non-member applicant can't be pulled and
  // the owner's normal delivery-dest inbound may be path-stale, but the rv dest is
  // re-announced every 8s (flood-exempt) so the hub keeps a fresh route to us.
  final Map<String, RnsIdentity> _rvInboundDests = {};

  /// rvDestHashHex -> the wapp that announced it: a join request arriving
  /// there goes to that wapp, whichever it is.
  final Map<String, String> _rvInboundTags = {};

  /// The rendezvous destination's Reticulum name (`circles.rv`). A wire
  /// constant, like `lxmf.delivery`: it is in every rendezvous hash already
  /// announced, so it is not renamed. Which wapp a rendezvous belongs to is
  /// not derived from it; it is the wapp that called [rvAnnounce].
  static const String _rvApp = 'circles';
  static const List<String> _rvAspects = ['rv'];

  void _emitRvAnnounce(Uint8List seed, Uint8List appData, String tag) {
    final t = _transport;
    if (!_up || t == null) return;
    unawaited(() async {
      final id = await _rvIdentity(seed);
      final dest = RnsDestination.hash(id, _rvApp, _rvAspects);
      _rvInboundDests[_hex(dest)] = id; // listen for inbound jr on this dest
      _rvInboundTags[_hex(dest)] = tag;
      final pkt = await RnsAnnounceBuilder.build(id, _rvApp, _rvAspects,
          appData: appData);
      t.sendAnnounce(pkt.pack(), pkt.destHash);
    }());
  }

  /// Owner side: a connectionless DATA packet to one of our rendezvous dests is a
  /// join request from an applicant that resolved our beacon. Decrypt it with the
  /// rv identity and hand the payload to the circles wapp inbox (it is the same
  // ── Connectionless NOSTR probe (NPD) ──────────────────────────────────────
  //
  // Counters so the win is provable rather than asserted: how many probes we
  // answered with SILENCE (the case that used to cost a full handshake), how
  // many we actually answered, and how many we rejected.
  int npdSilent = 0;
  int npdAnswered = 0;
  // Kept apart on purpose. A REPLAY is benign and expected — the same probe
  // reaches us once per interface, and NPD is dispatched ahead of the
  // transport's packet dedup. A BAD MAC is not benign: it means tampering, or a
  // bug. Lumping them into one "rejected" number would hide the second behind
  // the first.
  int npdReplay = 0;
  int npdShed = 0; // a stranger's question dropped, the crypto worker being full
  int npdBadMac = 0;
  int npdRateLimited = 0;

  /// Probes received, per interface, and the most hops one travelled: the
  /// proof that a connectionless packet survives a reference rnsd hub, as a
  /// count in the perf: line instead of a log line per probe (perf §8.10).
  final Map<String, int> _npdRxByVia = {};
  int _npdMaxHops = 0;

  Map<String, int> drainNpdStats() {
    final out = {
      'silent': npdSilent,
      'answered': npdAnswered,
      'replay': npdReplay,
      'shed': npdShed,
      'badmac': npdBadMac,
      'ratelimited': npdRateLimited,
      for (final e in _npdRxByVia.entries) 'rx.${e.key}': e.value,
      if (_npdRxByVia.isNotEmpty) 'maxhops': _npdMaxHops,
    };
    _npdRxByVia.clear();
    _npdMaxHops = 0;
    npdSilent = 0;
    npdAnswered = 0;
    npdReplay = 0;
    npdShed = 0;
    npdBadMac = 0;
    npdRateLimited = 0;
    return out;
  }

  // Replay window: a nonce we have already served. Bounded FIFO — an unbounded
  // set here would be a memory leak fed by strangers.
  final Set<String> _npdSeenNonces = {};
  final List<String> _npdNonceOrder = [];
  static const int _npdMaxNonces = 2048;

  // Anti-amplification: cap how often we will ANSWER a given peer. A silent
  // drop is free, so only replies are rate-limited.
  final Map<String, int> _npdLastReplyMs = {};
  static const int _npdMinReplyGapMs = 250;

  /// An inbound NOSTR Probe Datagram: a connectionless "do you have this?".
  ///
  /// The whole point is what does NOT happen here — no link, no handshake, and
  /// when we hold nothing, no reply and no crypto beyond a cached-key AES
  /// decrypt. The peer learns "you have nothing" from our silence.
  Future<void> _handleNpdInbound(RnsPacket p, String via) async {
    final privHex = _profilePrivHex();
    if (privHex == null) return;

    // Cleartext header first — no crypto. Junk dies here.
    final head = npdPeek(p.data);
    if (head == null) return; // not an NPD at all — not worth counting

    // Replay: we already served this exact probe.
    final nonceKey = '${_hex(head.senderPub)}:${_hex(head.nonce)}';
    if (!_npdSeenNonces.add(nonceKey)) {
      npdReplay++; // same probe on another interface: benign, and expected
      return;
    }
    _npdNonceOrder.add(nonceKey);
    while (_npdNonceOrder.length > _npdMaxNonces) {
      _npdSeenNonces.remove(_npdNonceOrder.removeAt(0));
    }

    // Decrypt with the CACHED pairwise key (one secp256k1 mult per peer, ever).
    // A bad MAC is indistinguishable from junk.
    final BigInt d;
    try {
      d = BigInt.parse(privHex, radix: 16);
    } catch (_) {
      return;
    }
    // Anybody can send one of these, so a stranger's key is never worked out
    // here: with the worker full the question is dropped, which reads to the
    // asker as "nothing held". Who we asked ourselves is in the cache already.
    if (!kIsWeb && !await RnsCrypto.xprsPrime(d, head.senderPub, shed: true)) {
      npdShed++;
      return;
    }
    final npd = npdDecode(p.data, d);
    if (npd == null) {
      npdBadMac++; // tampered, or encrypted to a key that is not ours
      return;
    }

    // The interface and hop count are the whole proof that a connectionless
    // PLAIN packet survives forwarding by a reference (Python) rnsd hub — the
    // one assumption in this design we cannot check by reading our own code.
    _npdRxByVia[via] = (_npdRxByVia[via] ?? 0) + 1;
    if (p.hops > _npdMaxHops) _npdMaxHops = p.hops;

    // An ANSWER to a probe we sent: match it to the waiting query by the nonce
    // it echoes back. (A reply carries the requester's nonce precisely so this
    // correlation needs no per-peer state.)
    if (npd.type == NpdType.result || npd.type == NpdType.have) {
      final waiting = _npdPending.remove(_hex(npd.nonce));
      if (waiting != null && !waiting.isCompleted) {
        waiting.complete(npd.body);
      }
      return;
    }
    if (npd.type != NpdType.req) return;

    // Route by the destination it was addressed to — the SAME dest hashes that
    // today receive LINKREQUESTs, so peers already hold paths to them.
    final answer = await _answerNpdQuery(p.destHash, npd);

    if (answer == null) {
      // We hold nothing. Say nothing. This is the 98-out-of-98 case.
      npdSilent++;
      return;
    }

    final peer = _hex(npd.senderPub);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final last = _npdLastReplyMs[peer] ?? 0;
    if (nowMs - last < _npdMinReplyGapMs) {
      npdRateLimited++; // anti-amplification: no peer can make us fire at will
      return;
    }
    // "I have it, but not in one packet": the asker opens a link for it.
    if (answer.type == NpdType.have) _files?.expectCallers();
    _npdLastReplyMs[peer] = nowMs;
    // Only the last gap matters, so an entry older than it is forgotten; a
    // stranger with a fresh key per probe cannot grow this (perf §8.18).
    if (_npdLastReplyMs.length > 512) {
      _npdLastReplyMs.removeWhere((_, t) => nowMs - t >= _npdMinReplyGapMs);
    }

    final selfPub = selfPubHex;
    if (selfPub == null) return;
    final reply = npdEncode(
      type: answer.type,
      d: d,
      senderPub: _hexToBytes(selfPub)!,
      peerPub: npd.senderPub,
      replyDest: Uint8List(16), // we are answering; nobody replies to a reply
      body: answer.body,
      // ECHO the requester's nonce: it is how they match this answer to the
      // query they are waiting on, without either side keeping per-peer state.
      nonce: npd.nonce,
    );
    if (reply == null) return;

    // Route the answer back to the dest the prober named. sendDataTo picks
    // HEADER_2 + transport when a path is known, which is what makes this work
    // multi-hop.
    _transport?.sendPlainTo(npd.replyDest, reply, context: kNpdContext);
    npdAnswered++;
  }

  // Outstanding probes we sent, keyed by nonce, awaiting an answer.
  final Map<String, Completer<Uint8List?>> _npdPending = {};

  /// How long to wait before concluding a peer's SILENCE means "I hold nothing".
  ///
  /// Silence is the signal, so this is also how long a dropped packet takes to
  /// look like an empty answer. Kept short: these queries are re-run on the
  /// feed's refresh cycle, so a lost probe costs freshness, never correctness.
  static const Duration _npdSilenceTimeout = Duration(seconds: 4);

  // Destinations whose path we have recently asked for, and when.
  final Map<String, int> _pathWarmedAt = {};
  static const int _pathWarmCooldownMs = 5 * 60 * 1000;

  /// Ask for a path to [destHash] — but no more than once per
  /// [_pathWarmCooldownMs] per destination.
  ///
  /// Every relay/feed cycle re-probes every peer it knows, and each miss asked
  /// for a path again: a phone that had once been on the internet held hundreds
  /// of destinations it could no longer reach, and re-requested all of them
  /// forever — measured at ~47 path requests a second on a device whose only
  /// link was Bluetooth. That is the entire capacity of an advertising channel
  /// spent asking about peers that are not there, drowning the announces the
  /// neighbour in the room actually needs.
  void _warmPath(Uint8List destHash) {
    final t = _transport;
    if (t == null) return;
    final key = _hex(destHash);
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _pathWarmedAt[key];
    if (last != null && now - last < _pathWarmCooldownMs) return;
    _pathWarmedAt[key] = now;
    if (_pathWarmedAt.length > 2048) {
      _pathWarmedAt.remove(_pathWarmedAt.keys.first);
    }
    t.requestPath(destHash);
  }

  /// Query [peer] with a connectionless probe instead of a link. Wired into
  /// [RelayNode.probeQuery]; see that field for the tri-state contract.
  Future<({bool supported, Uint8List? body})> _probeRelay(
    RnsIdentity peer,
    Uint8List reqBytes,
  ) async {
    const no = (supported: false, body: null);

    // Only probe a peer that advertises it (RelayCap.probe) and whose NOSTR
    // pubkey we know — both come from its relay announcement, so there is
    // nothing to guess and no timeout to wait out for older nodes.
    final entry = _relayDir.byIdentity(peer);
    final ann = entry?.announcement;
    final peerPubHex = ann?.pubkey;
    if (ann == null ||
        (ann.caps & RelayCap.probe) == 0 ||
        peerPubHex == null ||
        peerPubHex.isEmpty) {
      return no;
    }

    final privHex = _profilePrivHex();
    final selfPub = selfPubHex;
    final t = _transport;
    if (privHex == null || selfPub == null || t == null) return no;

    // A probe is one shot with no handshake, so it can only travel where we
    // already hold a path. Without one, let the link path run — it knows how to
    // pull a path first (RnsLink.ensurePath).
    final destHash = RnsDestination.hash(peer, kRelayApp, kRelayAspects);
    if (!t.hasPath(destHash)) {
      _warmPath(destHash); // for next time — at most once in a while per dest
      return no;
    }

    final peerPub = _hexToBytes(peerPubHex);
    final myPub = _hexToBytes(selfPub);
    if (peerPub == null || myPub == null || peerPub.length != 32) return no;

    final BigInt d;
    try {
      d = BigInt.parse(privHex, radix: 16);
    } catch (_) {
      return no;
    }

    final nonce = Uint8List(8);
    final rnd = Random.secure();
    for (var i = 0; i < 8; i++) {
      nonce[i] = rnd.nextInt(256);
    }

    // The key of a peer asked for the first time, worked out off this thread:
    // a round of questions reaches a dozen of them in one turn.
    await RnsCrypto.xprsPrime(d, peerPub);
    final packet = npdEncode(
      type: NpdType.req,
      d: d,
      senderPub: myPub,
      peerPub: peerPub,
      // Answer to OUR relay dest — peers already hold paths to it, so the reply
      // routes home multi-hop with nothing extra to set up.
      replyDest: _relay?.relayDestHash ?? Uint8List(16),
      body: reqBytes,
      nonce: nonce,
    );
    if (packet == null) return no; // does not fit a datagram -> use a link

    final key = _hex(nonce);
    final done = Completer<Uint8List?>();
    _npdPending[key] = done;
    final path = t.pathInfo(destHash);
    LogService.instance.add(
      'RNS: npd tx req to ${_hex(destHash).substring(0, 8)} '
      'via ${path?['via']} hops=${path?['hops']}',
    );
    t.sendPlainTo(destHash, packet, context: kNpdContext);

    // Silence IS the answer: a peer holding nothing simply never replies.
    final body = await done.future
        .timeout(_npdSilenceTimeout, onTimeout: () => null)
        .whenComplete(() => _npdPending.remove(key));
    LogService.instance.add(
      'RNS: npd ${body == null ? 'silence' : 'answer'} '
      'from ${_hex(destHash).substring(0, 8)}',
    );
    return (supported: true, body: body);
  }

  /// Evaluate a probe against whichever node owns [destHash]. Returns null when
  /// we hold nothing — the caller then stays silent.
  Future<({int type, Uint8List body})?> _answerNpdQuery(
    Uint8List destHash,
    Npd npd,
  ) async {
    final relay = _relay;
    if (relay != null &&
        RnsCrypto.constantTimeEquals(destHash, relay.relayDestHash)) {
      return relay.answerProbe(npd.body);
    }
    final files = _files;
    if (files != null &&
        RnsCrypto.constantTimeEquals(destHash, files.rpcDestHash)) {
      return files.answerProbe(npd.body);
    }
    return null;
  }

  /// signed `jr` datagram the wapp would get over LXMF; handle_jr verifies it).
  Future<bool> _handleRvInbound(RnsPacket p) async {
    if (p.packetType != RnsPacketType.data ||
        p.destType != RnsDestType.single) {
      return false;
    }
    final id = _rvInboundDests[_hex(p.destHash)];
    final tag = _rvInboundTags[_hex(p.destHash)];
    if (id == null || tag == null) return false;
    try {
      final plain = await id.decrypt(p.data);
      // Through the same door every other wapp datagram uses, to the wapp
      // that announced this rendezvous ([rvAnnounce]); the core names none.
      _deliverWappDatagram(tag, '', plain, via: 'rns');
      LogService.instance.add(
        'RNS/rv: join request received on rendezvous dest ${_hex(p.destHash).substring(0, 8)} (${plain.length}B)',
      );
    } catch (_) {
      // Not addressed to us / undecryptable — ignore.
    }
    return true;
  }

  /// Applicant side: send [payload] (a signed join-request datagram) to the
  /// rendezvous dest derived from [seed] (the circle's short code) as ONE
  /// encrypted connectionless packet. The owner listens there (see
  /// [_handleRvInbound]). No link handshake, so it survives a flaky owner inbound.
  void rvSend(Uint8List seed, Uint8List payload) {
    final t = _transport;
    if (!_up || t == null) return;
    unawaited(() async {
      final id = await _rvIdentity(seed);
      final dest = RnsDestination.hash(id, _rvApp, _rvAspects);
      final enc = await id.encrypt(payload);
      if (enc.length + 24 > 500) {
        LogService.instance.add(
          'RNS/rv: join request too big for one packet (${enc.length}B) — relying on direct/broadcast',
        );
        return;
      }
      // Self-heal a path to the rv dest so this works even without a prior beacon
      // resolution: without a path `sendDataTo` can only HEADER_1-broadcast, which
      // a hub may not forward toward a SINGLE dest. The owner announces the rv dest
      // flood-exempt every ~8s, so a path request is normally answered quickly.
      if (!t.hasPath(dest)) {
        t.requestPath(dest);
        await t.awaitPath(dest, const Duration(seconds: 12));
      }
      t.sendDataTo(dest, enc);
    }());
  }

  void _rvReannounceTick() {
    if (!_up || _transport == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _rvActive.removeWhere((_, v) => now - v.lastMs > _rvActiveTtlMs);
    if (_rvActive.isEmpty) return;
    for (final e in _rvActive.entries) {
      _emitRvAnnounce(
          _bytesFromHexOrEmpty(e.key), e.value.appData, e.value.tag);
    }
    // While we have joinable circles, keep our delivery/propagation dests fresh
    // too so an applicant that just resolved our beacon can immediately path to
    // our delivery dest and push its join request (the slow service-announce
    // cadence would otherwise leave that path unresolvable for minutes).
    unawaited(_announceLxmfDests());
  }

  Uint8List _bytesFromHexOrEmpty(String hex) =>
      _bytesFromHex(hex) ?? Uint8List(0);

  Future<RnsIdentity> _rvIdentity(Uint8List seed) async {
    final xPrv = Uint8List.fromList(
      crypto.sha256.convert([...utf8.encode('circles-rv-x|'), ...seed]).bytes,
    );
    final ePrv = Uint8List.fromList(
      crypto.sha256.convert([...utf8.encode('circles-rv-e|'), ...seed]).bytes,
    );
    final prv = Uint8List(64)
      ..setAll(0, xPrv)
      ..setAll(32, ePrv);
    return RnsIdentity.fromPrivateKey(prv);
  }

  /// Announce the rendezvous destination for [seed] carrying [appData] (e.g. the
  /// full circle id + our delivery dest). Sends immediately AND registers the
  /// beacon so a host timer keeps re-announcing it every few seconds (decoupled
  /// from the slow wapp tick), so a joiner's path request can be answered fast —
  /// critical for a freshly-created circle whose beacon isn't cached on any hub.
  ///
  /// [tag] is the wapp announcing it: a join request sent to the rendezvous
  /// lands on that wapp's inbound queue.
  void rvAnnounce(String tag, Uint8List seed, Uint8List appData) {
    final t = _transport;
    if (!_up || t == null || tag.isEmpty) return;
    _rvActive[_hex(seed)] = (
      appData: appData,
      lastMs: DateTime.now().millisecondsSinceEpoch,
      tag: tag,
    );
    _emitRvAnnounce(seed, appData, tag);
    _rvTimer ??= Timer.periodic(_rvReannounceEvery, (_) => _rvReannounceTick());
  }

  /// How long one rendezvous path request is given before it is asked again:
  /// the owner's re-announce interval, so each ask has an announce to catch.
  static const Duration _rvAskAgainAfter = Duration(seconds: 8);

  /// Resolve the rendezvous for [seed] — returns the announced appData, or empty
  /// while pending (kicks off the async path-request on first call). The joiner
  /// polls this until it returns the owner's address.
  Uint8List rvResolve(Uint8List seed) {
    final t = _transport;
    if (!_up || t == null) return Uint8List(0);
    final key = _hex(seed);
    final cached = _rvCache[key];
    if (cached != null) return cached;
    if (!_rvPending.contains(key)) {
      _rvPending.add(key);
      unawaited(() async {
        final id = await _rvIdentity(seed);
        final dest = RnsDestination.hash(id, _rvApp, _rvAspects);
        // Run well past one owner re-announce interval so a beacon that lands
        // mid-window is caught; the wapp's discovery_tick re-arms this between
        // windows. With the owner re-announcing every ~8s and the beacon now
        // flood-exempt, resolution typically lands within the first window.
        //
        // Woken by the path's arrival (awaitPath with appData), not a look every
        // 600 ms; and the path is asked for once per owner re-announce interval
        // that passes unanswered, not every 600 ms (66 requests per window).
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        bool named(RnsPathEntry e) => e.appData.isNotEmpty;
        while (true) {
          final left = deadline.difference(DateTime.now());
          if (left <= Duration.zero) break;
          t.requestPath(dest);
          final ok = await t.awaitPath(
            dest,
            left < _rvAskAgainAfter ? left : _rvAskAgainAfter,
            until: named,
          );
          final e = t.pathFor(dest);
          if (ok && e != null && named(e)) {
            _rvCache[key] = e.appData;
            break;
          }
          if (!_up || _transport != t) break; // torn down meanwhile
        }
        _rvPending.remove(key);
      }());
    }
    return Uint8List(0);
  }

  // ── Social relay / archiver (app-facing) ────────────────────────────────────

  /// This node's relay destination hash (peers open relay links here).
  String? get relayDestHex {
    final r = _relay;
    return r == null ? null : _hex(r.relayDestHash);
  }

  /// Register an interest (topic / author pubkey) so this node, when it is an
  /// archiver, advertises and aggregates it. Re-announces the role.
  void addRelayTopic(String topic) {
    _relayRole?.interests.addTopic(topic);
    final p = CapacityGovernor.instance.lastProfile;
    if (p != null) _relayRole?.interestsChanged(p);
  }

  void addRelayAuthor(String pubkeyHex) {
    _relayRole?.interests.addAuthor(pubkeyHex);
    final p = CapacityGovernor.instance.lastProfile;
    if (p != null) _relayRole?.interestsChanged(p);
  }

  /// Publish a signed NOSTR event (JSON, NIP-01). Stored locally and, if we know
  /// an archiver, pushed to the best one for it. Returns true if stored locally.
  /// Store one of OUR chat messages (a group bulletin or an Activity post) as a
  /// signed NOSTR note (kind 1) in the relay, so other nodes can request our
  /// posts later. [topic] tags the group/context for search. Self-tier (never
  /// evicted). No-op without a profile key or text. Returns the event id.
  Future<String?> publishNote(
    String text, {
    String? topic,
    String? parent,
  }) async {
    final t = text.trim();
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    if (t.isEmpty || pub == null || priv == null) return null;
    final tags = <List<String>>[];
    // Reticulum-native marker (§Nomadnet): a single-letter indexed tag so a
    // relay REQ can filter to ONLY posts an XPRS device published over the
    // mesh. Internet posts fetched from public wss relays never carry it, so
    // the Nomadnet feed stays strictly free of the internet firehose regardless
    // of whether the answering peer serves as a host or a self-scoped leaf.
    tags.add(const ['z', 'rns']);
    if (topic != null && topic.isNotEmpty) tags.add(['t', topic]);
    // Carry the reply parent (the APRS thread id) so a backfilled reply threads
    // under the right post instead of polluting the top-level feed.
    if (parent != null && parent.isNotEmpty) tags.add(['parent', parent]);
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.textNote,
      tags: tags,
      content: t,
    );
    try {
      ev.sign(priv);
    } catch (e) {
      LogService.instance.add('RNS/relay: note sign failed: $e');
      return null;
    }
    await relayPublish(ev.toJson());
    // Instant local echo of our own note (Nomadnet), same as nostrPost.
    onSelfNotePublished?.call(ev.toJson());
    // Advertise that WE hold notes from this author (self) so a synced archiver
    // learns to content-pull our posts from us (self-dedups after the first).
    final selfPub = selfPubHex;
    if (selfPub != null) unawaited(publishAuthorProvider(selfPub));
    return ev.id;
  }

  Future<bool> relayPublish(Map<String, dynamic> eventJson) async {
    final store = _relayStore;
    if (store == null) return false;
    final ev = NostrEvent.fromJson(eventJson);
    // Locally-published events are classified by author like any other, so our
    // own notes get the self tier (never evicted) and a followed author we
    // re-publish keeps the followed tier.
    final tier = tierOf(
      ev.pubkey,
      selfPubHex: selfPubHex,
      followsHex: _mirroredAuthors,
    );
    final stored = store.put(ev, tier: tier.index);
    // Replicate to EVERY known archiver (freshest first, capped), not just the
    // single "best" one. Redundant holders are the reliability fix: a joiner
    // queries archivers in parallel, so the more that hold this note, the more
    // likely at least one answers over the flaky public mesh (a single-holder
    // query frequently gets no response back).
    if (_relay != null) {
      final seen = <String>{};
      var fanned = 0;
      final to = <String>[];
      for (final ix in _relayDir.archivers()) {
        if (!seen.add(ix.identity.hexHash)) continue;
        // ignore: discarded_futures
        _relay!.publish(ix.identity, ev);
        to.add(ix.identity.hexHash.substring(0, 8));
        if (++fanned >= 5) break; // bound the fan-out
      }
      LogService.instance.add(
        'relay: fan-out EVENT ${(ev.id ?? '').padRight(8).substring(0, 8)} '
        '-> ${to.isEmpty ? 'NO ARCHIVERS' : to.join(',')}',
      );
    }
    return stored;
  }

  /// The callsign -> key file of builds before the people record
  /// (`call_peers.json`): read once into XprsPeople and the key cache, then
  /// removed. Nothing writes it any more; who a callsign is lives in
  /// people.zx and each node's key in the stored node list.
  @visibleForTesting
  void debugImportCallPeers() => _importCallPeersFile();

  void _importCallPeersFile() {
    final path = callPeersPath;
    if (path == null || path.isEmpty) return;
    try {
      final f = fs.file(path);
      if (!f.existsSync()) return;
      final m = jsonDecode(f.readAsStringSync());
      var n = 0;
      if (m is Map) {
        m.forEach((cs, ph) {
          if (cs is! String || ph is! String || n >= _peerIdsMax) return;
          final pub = _hexToBytes(ph);
          if (pub == null || pub.length != 64) return;
          final id = RnsIdentity.fromPublicKey(pub);
          _keepPeerId(id);
          XprsPeople.instance.noteForCall(cs, XprsIdType.reticulum, id.hexHash,
              evidence: XprsIdEvidence.observed, via: 'rns');
          n++;
        });
      }
      f.deleteSync();
      if (n > 0) {
        LogService.instance
            .add('RNS: $n known peer(s) moved from the old cache file');
      }
    } catch (_) {
      // an unreadable cache is no peers, as it always was
    }
  }

  /// The XPRS peers the stored node list names, newest first: their keys
  /// into the cache and who they are into the people record, so a returning
  /// node can ask known posters at once instead of waiting for announces.
  Future<void> _seedPeersFromStore() async {
    final st = _obStore;
    if (st == null) return;
    var n = 0;
    final slice = Stopwatch()..start();
    for (final r in (await st.namedPeersSoon(limit: _peerIdsMax ~/ 2)).reversed) {
      if (slice.elapsedMilliseconds >= 8) {
        await Future<void>.delayed(Duration.zero);
        slice.reset();
      }
      final pub = _hexToBytes('${r['pubkey'] ?? ''}');
      final call = '${r['callsign'] ?? ''}'.trim();
      if (pub == null || pub.isEmpty || call.isEmpty) continue;
      try {
        final id = RnsIdentity.fromPublicKey(pub);
        _keepPeerId(id);
        if (xprsIsCallsignShaped(call)) {
          XprsPeople.instance.noteForCall(
              call, XprsIdType.reticulum, id.hexHash,
              evidence: XprsIdEvidence.observed, via: 'rns');
        }
        n++;
      } catch (_) {/* a key that is not one */}
    }
    if (n > 0) LogService.instance.add('RNS: $n known peer(s) from the node list');
  }

  /// Backfill the FEED stream from Reticulum: ask every known relay peer (and
  /// the best archiver) for kind-1 notes tagged [topic] with created_at >=
  /// [sinceSec], so posts that were lost over APRS-IS get recovered. Each peer
  /// serves at least its own notes. Fetched notes are cached in our store and
  /// returned as raw maps {pub, text, parent, ts} (newest first); the caller
  /// reconstructs the feed entries (callsign from pubkey, etc.). NOSTR-native.
  Future<List<Map<String, dynamic>>> fetchFeedBackfill(
    int sinceSec, {
    String topic = 'activity',
    int limit = 300,
  }) async {
    final store = _relayStore;
    final filter = NostrFilter(
      kinds: const [1],
      tags: {
        't': [topic],
      },
      since: sinceSec,
      limit: limit,
    );
    final byId = await _fanOutQuery(filter, topic: topic, paced: topic);

    final out = <Map<String, dynamic>>[];
    final tierFollows = _follows.asSet;
    for (final e in byId.values) {
      // Cache the note in our store too (so we can serve it onward + keep it).
      store?.put(
        e,
        tier: tierOf(
          e.pubkey,
          selfPubHex: selfPubHex,
          followsHex: tierFollows,
        ).index,
      );
      String parent = '';
      for (final t in e.tags) {
        if (t.length >= 2 && t[0] == 'parent') parent = t[1];
      }
      out.add({
        'pub': e.pubkey,
        'text': e.content,
        'parent': parent,
        'ts': e.createdAt,
        'id': e.id ?? '',
        // NIP-92 media metadata (video poster/blurhash/dim) for the feed card.
        'meta': imetaMetaJson(e.tags),
      });
    }
    out.sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
    if (out.isNotEmpty) {
      LogService.instance.add(
        'RNS/relay: FEED backfill fetched ${out.length} note(s)',
      );
    }
    return out;
  }

  /// Query the RETICULUM mesh for events matching [filter]: our local relay
  /// store first, then every reachable relay/archiver + callsign peer, in
  /// parallel, deduped by event id. All over RNS Links on the main isolate — no
  /// WebSocket, so none of the engine-isolate socket freeze applies. Shared by
  /// [fetchFeedBackfill] and the Nomadnet feed.
  Future<Map<String, NostrEvent>> _fanOutQuery(
    NostrFilter filter, {
    String? topic,
    List<String>? localAuthors,
    int maxPeers = 12,
    Duration timeout = const Duration(seconds: 40),
    /// Leave out who was asked this and had nothing a moment ago
    /// ([BackfillPace]), so a round reaches whoever was not asked yet.
    String? paced,
  }) async {
    final pace = BackfillPace.instance;
    final startedMs = DateTime.now().millisecondsSinceEpoch;
    final relay = _relay;
    final store = _relayStore;
    final byId = <String, NostrEvent>{};
    void take(Iterable<NostrEvent> evs) {
      for (final e in evs) {
        if (e.id != null) byId.putIfAbsent(e.id!, () => e);
      }
    }

    if (store != null) {
      // The local store also holds internet-fetched posts. When [localAuthors]
      // is given (Nomadnet: just us), scope the LOCAL query to those authors so
      // only OUR own publications come from here — remote peers are already
      // self-scoped by the relay responder, so the mesh stays internet-free.
      final localFilter = localAuthors == null
          ? filter
          : NostrFilter(
              authors: localAuthors,
              kinds: filter.kinds,
              tags: filter.tags,
              since: filter.since,
              until: filter.until,
              limit: filter.limit,
            );
      take(store.query(localFilter));
    }
    if (relay == null) return byId;

    final targets = <RnsIdentity>[];
    final best = _relayDir.bestArchiver(topic: topic);
    if (best != null) targets.add(best.identity);
    for (final e in _relayDir.entries()) {
      targets.add(e.identity);
    }
    // Every callsign peer answers at least its OWN posts — the decentralised
    // path that does not depend on anyone hosting the network.
    for (final id in _peerIds.values) {
      targets.add(id);
    }
    final seen = <String>{};
    final unique = <RnsIdentity>[];
    for (final id in targets) {
      final h = _hex(id.hash);
      if (!seen.add(h)) continue;
      if (paced != null && !pace.mayAskPeer(paced, h, startedMs)) continue;
      unique.add(id);
    }
    final pick = unique.length <= maxPeers
        ? unique
        : unique.sublist(0, maxPeers);
    final results = await Future.wait(
      pick.map((id) async {
        var got = const <NostrEvent>[];
        try {
          got = await relay.query(id, filter, timeout: timeout);
        } catch (_) {}
        if (paced != null) pace.peer(paced, _hex(id.hash), startedMs, got: got.length);
        return got;
      }),
    );
    var answered = 0;
    for (final r in results) {
      if (r.isNotEmpty) answered++;
      take(r);
    }
    if (pick.isNotEmpty) {
      LogService.instance.add(
        'RNS/relay: fan-out queried ${pick.length} peer(s) ($answered answered)',
      );
    }
    return byId;
  }

  /// NOMADNET feed: fresh kind-1 notes from the Reticulum mesh (archivers +
  /// callsign peers) AND this device's local store. No topic tag — ALL posts.
  /// Returns raw NIP-01 event JSON so the caller can verify/build off-thread.
  Future<List<Map<String, dynamic>>> nomadnetFetch(
    int sinceSec, {
    int limit = 150,
  }) async {
    // Filter on the reticulum-native marker tag (`z=rns`) — NOT authors. This is
    // the real separation: the shared local store AND any host peer both also
    // hold internet-mirrored posts, and a host answers the WHOLE store, so an
    // author scope alone can't keep the internet out. Every leg (local, host,
    // self-scoped leaf) honours the tag in its NIP-01 filter, so the result is
    // strictly XPRS-over-Reticulum posts: our own + peers' own native notes.
    final byId = await _fanOutQuery(
      NostrFilter(
        kinds: const [1],
        tags: const {'z': ['rns']},
        since: sinceSec,
        limit: limit,
      ),
    );
    return [for (final e in byId.values) e.toJson()];
  }

  /// Fetch kind-0 profiles for [authorsHex] over the Reticulum mesh + local
  /// store, so Nomadnet posts show names/avatars instead of hex keys.
  Future<List<Map<String, dynamic>>> nomadnetProfiles(
    List<String> authorsHex,
  ) async {
    if (authorsHex.isEmpty) return const [];
    final byId = await _fanOutQuery(
      NostrFilter(
        kinds: const [0],
        authors: authorsHex,
        limit: authorsHex.length,
      ),
    );
    return [for (final e in byId.values) e.toJson()];
  }

  /// NOMADNET incremental pull. Asks EACH reachable archiver/peer only for events
  /// newer than the last one we received FROM it (a persisted per-target cursor),
  /// so bandwidth is spent on new content, and a newly-discovered archiver still
  /// gets its full backlog (from the cold window). Fetches kind-1 notes AND
  /// kind-6/7 reactions (all `z=rns`), so likes propagate over the mesh with the
  /// posts. Returns raw event JSON (mixed kinds); the caller splits + verifies.
  Future<List<Map<String, dynamic>>> nomadnetPull({
    int coldWindowSec = 6 * 60 * 60,
    int limit = 200,
    Duration timeout = const Duration(seconds: 40),
  }) async {
    final relay = _relay;
    final store = _relayStore;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final byId = <String, NostrEvent>{};
    void take(Iterable<NostrEvent> evs) {
      for (final e in evs) {
        if (e.id != null) byId.putIfAbsent(e.id!, () => e);
      }
    }

    NostrFilter filterSince(int since) => NostrFilter(
          kinds: const [1, 6, 7],
          tags: const {'z': ['rns']},
          since: since,
          limit: limit,
        );

    // Local store leg — its own cursor key.
    if (store != null) {
      final since = _relayCursor['local'] ?? (nowSec - coldWindowSec);
      final evs = store.query(filterSince(since));
      take(evs);
      _advanceRelayCursor('local', evs);
    }
    if (relay == null) {
      _scheduleRelayCursorSave();
      return [for (final e in byId.values) e.toJson()];
    }

    // Targets: best archiver + every heard relay + every callsign peer, deduped.
    final targets = <RnsIdentity>[];
    final best = _relayDir.bestArchiver();
    if (best != null) targets.add(best.identity);
    for (final e in _relayDir.entries()) {
      targets.add(e.identity);
    }
    for (final id in _peerIds.values) {
      targets.add(id);
    }
    final seen = <String>{};
    final unique = <RnsIdentity>[];
    for (final id in targets) {
      if (seen.add(_hex(id.hash))) unique.add(id);
    }

    // Per-target since: each archiver is asked only for what is new since our
    // last contact with IT.
    final results = await Future.wait(
      unique.map((id) async {
        final hash = _hex(id.hash);
        final since = _relayCursor[hash] ?? (nowSec - coldWindowSec);
        try {
          final evs = await relay.query(id, filterSince(since), timeout: timeout);
          return MapEntry(hash, evs);
        } catch (_) {
          return MapEntry(hash, const <NostrEvent>[]);
        }
      }),
    );
    var answered = 0;
    final hits = <String>[];
    for (final r in results) {
      if (r.value.isNotEmpty) {
        answered++;
        hits.add('${r.key.substring(0, 8)}:${r.value.length}');
        _advanceRelayCursor(r.key, r.value);
      }
      take(r.value);
    }
    LogService.instance.add(
      'nomadnet-pull: ${unique.length} target(s) ($answered answered'
      '${hits.isEmpty ? '' : ' [${hits.join(',')}]'}), ${byId.length} event(s)',
    );
    _scheduleRelayCursorSave();
    return [for (final e in byId.values) e.toJson()];
  }

  /// Advance a per-target cursor to the newest `created_at` we just received from
  /// it, so the next pull to that target asks only for events from that second on.
  ///
  /// Deliberately NOT `maxSec + 1`: two events can share a created_at second (a
  /// reply-to-reply typed seconds after its parent, or a peer whose clock runs a
  /// touch behind ours — exactly the "same account on several devices" case).
  /// `since = maxSec` re-includes that boundary second on the next pull; the
  /// event-id dedup (byId here, `seen` in _verifyPull, INSERT-OR-IGNORE by mid in
  /// the archive) makes the re-fetch free, whereas `+1` would skip the straggler
  /// PERMANENTLY once the cursor stepped past its second.
  void _advanceRelayCursor(String key, Iterable<NostrEvent> evs) {
    var maxSec = _relayCursor[key] ?? 0;
    for (final e in evs) {
      if (e.createdAt > maxSec) maxSec = e.createdAt;
    }
    if (maxSec > 0) _relayCursor[key] = maxSec;
  }

  void _scheduleRelayCursorSave() {
    _relayCursorSaveTimer?.cancel();
    _relayCursorSaveTimer = Timer(const Duration(seconds: 5), _saveRelayCursors);
  }

  Future<void> _saveRelayCursors() async {
    final path = relayCursorsPath;
    if (path == null || path.isEmpty) return;
    try {
      await fs.file(path).writeAsString(jsonEncode(_relayCursor), flush: true);
    } catch (_) {
      // best-effort cache
    }
  }

  void _loadRelayCursors() {
    final path = relayCursorsPath;
    if (path == null || path.isEmpty) return;
    try {
      final f = fs.file(path);
      if (!f.existsSync()) return;
      final m = jsonDecode(f.readAsStringSync());
      if (m is! Map) return;
      m.forEach((k, v) {
        if (k is String && v is int) _relayCursor[k] = v;
      });
    } catch (_) {
      // corrupt cache — start clean
    }
  }

  /// Fire our announces right now so a peer adds us to its archiver directory
  /// within seconds instead of waiting out the re-announce cadence — used when
  /// the user opens Nomadnet to speed discovery. Sends BOTH the callsign announce
  /// (reliably propagated) AND the relay/archiver + service announces (which carry
  /// our archiver role; the public hubs rate-limit these, so re-sending on demand
  /// improves the odds a peer hears we are an archiver).
  void announceRelayNow() {
    try {
      // ignore: discarded_futures
      announce(_announceText);
      // ignore: discarded_futures
      _announceServiceDests();
      // ignore: discarded_futures
      _announceRelayDest();
    } catch (_) {}
  }

  /// Publish OUR profile as a NOSTR kind-0 (set_metadata) event, so peers can
  /// fetch it by npub. [name]/[about]/[picture] map to the standard kind-0
  /// fields ({name, about, picture}); [picture] is a `file:<sha>.<ext>` media
  /// token (content-addressed, fetchable over the swarm). Replaceable: the relay
  /// keeps only our newest kind-0. Self-tier (never evicted). Returns event id.
  Future<String?> publishMetadata({
    String? name,
    String? about,
    String? picture,
  }) async {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    if (pub == null || priv == null) return null;
    final content = <String, dynamic>{};
    if (name != null && name.isNotEmpty) content['name'] = name;
    if (about != null && about.isNotEmpty) content['about'] = about;
    if (picture != null && picture.isNotEmpty) content['picture'] = picture;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.setMetadata,
      tags: const [],
      content: jsonEncode(content),
    );
    try {
      ev.sign(priv);
    } catch (e) {
      LogService.instance.add('RNS/relay: metadata sign failed: $e');
      return null;
    }
    await relayPublish(ev.toJson());
    return ev.id;
  }

  /// Fetch a peer's profile metadata (kind-0 content map: {name, about,
  /// picture}) by [npubOrHex]. Tries the local relay store first, then the best
  /// known archiver; a fetched event is cached locally for next time. Null if no
  /// metadata is known. (Direct by-npub peer fetch needs the peer's relay
  /// identity, which we don't always have — this is best-effort via archivers.)
  Future<Map<String, dynamic>?> fetchProfileMetadata(String npubOrHex) async {
    final hex = FollowSet.toHex(npubOrHex);
    if (hex == null) return null;
    Map<String, dynamic>? parse(NostrEvent? ev) {
      if (ev == null) return null;
      try {
        final m = jsonDecode(ev.content);
        if (m is Map) return m.cast<String, dynamic>();
      } catch (_) {}
      return null;
    }

    final local = parse(_relayStore?.profileOf(hex));
    if (local != null) return local;
    // Prefer a DIRECT query to the author (we may know its identity from a chat
    // announce) — no third-party archiver needed. Fall back to the best archiver.
    final id = _identityForPub(hex);
    try {
      if (id != null && _relay != null) {
        final evs = await _relay!.query(
          id,
          NostrFilter(authors: [hex], kinds: const [0], limit: 1),
        );
        if (evs.isNotEmpty) {
          final ev = evs.first;
          _relayStore?.put(
            ev,
            tier: tierOf(
              ev.pubkey,
              selfPubHex: selfPubHex,
              followsHex: _mirroredAuthors,
            ).index,
          );
          return parse(ev);
        }
      }
      final res = await _relayRun(
        NostrFilter(authors: [hex], kinds: const [0], limit: 1),
      );
      if (res.isNotEmpty) {
        final ev = NostrEvent.fromJson(res.first);
        final tier = tierOf(
          ev.pubkey,
          selfPubHex: selfPubHex,
          followsHex: _mirroredAuthors,
        );
        _relayStore?.put(ev, tier: tier.index); // cache for next time
        return parse(ev);
      }
    } catch (e) {
      LogService.instance.add('RNS/relay: metadata fetch failed: $e');
    }
    return null;
  }

  /// The RNS identity for a pubkey hex, so we can query that node's relay
  /// directly. Learned either from its chat announce (callsign→identity) or — more
  /// reliably on a busy hub — from its relay announce (which carries its npub and
  /// is kept in the directory with a TTL).
  RnsIdentity? _identityForPub(String pubHex) {
    for (final e in _callPub.entries) {
      if (e.value == pubHex) {
        final id = _identityOfCall(e.key);
        if (id != null) return id;
      }
    }
    return _relayDir.identityForPubkey(pubHex);
  }

  // ── Followed-profile auto-fetch + cache (drives nicknames/avatars on the
  //    Activity stream) ──────────────────────────────────────────────────────
  // callsign -> resolved kind-0 content map {name, about, picture}.
  final Map<String, Map<String, dynamic>> _profileMeta = {};
  final Map<String, int> _profileFetchedAt = {}; // callsign -> epoch ms
  final Set<String> _profileInFlight = {};
  static const int _profileTtlMs = 6 * 60 * 60 * 1000; // refetch after 6h

  // Callsigns the app says we follow (the wapp's follow list is authoritative).
  // Their profiles are retried periodically until we have them — see
  // [setFollowedCallsigns] + the retry timer.
  final Set<String> _wantProfiles = {};
  Timer? _profileRetryTimer;

  /// Tell the service which callsigns we follow, so it keeps trying to fetch
  /// their profiles in the background (even if earlier attempts failed).
  void setFollowedCallsigns(Iterable<String> callsigns) {
    _wantProfiles
      ..clear()
      ..addAll(callsigns.map((c) => c.trim()).where((c) => c.isNotEmpty));
    _retryWantedProfiles();
  }

  /// Retry fetching every followed callsign whose profile we don't have yet.
  void _retryWantedProfiles() {
    for (final cs in _wantProfiles) {
      if (!_profileMeta.containsKey(cs)) fetchFollowedProfile(cs);
    }
  }

  /// Fired whenever the NOSTR engine pushes fresh state to this isolate
  /// (events, stats, profiles) — lets an open feed/thread repaint with new
  /// like/reply counts without polling.
  final List<void Function()> _nostrListeners = [];
  void addNostrListener(void Function() cb) => _nostrListeners.add(cb);
  void removeNostrListener(void Function() cb) => _nostrListeners.remove(cb);
  void _notifyNostrListeners() {
    final followVersion = _nostrHub?.myFollowsVersion ?? 0;
    if (followVersion != _resolvedFollowSnapshotVersion) {
      _resolvedFollowSnapshotVersion = followVersion;
      _mergeMyFollows();
    }
    for (final c in List.of(_nostrListeners)) {
      try {
        c();
      } catch (_) {}
    }
  }

  final List<void Function()> _profileListeners = [];
  void addProfileListener(void Function() cb) => _profileListeners.add(cb);
  void removeProfileListener(void Function() cb) =>
      _profileListeners.remove(cb);
  void _notifyProfiles() {
    for (final c in List.of(_profileListeners)) {
      try {
        c();
      } catch (_) {}
    }
  }

  // ── LXMF conversations (NomadNet / Sideband / group nodes) ──────────────────
  // Every conversation is keyed by the PEER's LXMF delivery-dest hash (hex) —
  // the same address we send replies to. Peers can be XPRS devices, NomadNet
  // or Sideband users, or LXMF distribution-group nodes (group chat): they all
  // speak the same LXMF protocol, so one conversation model serves all of them.
  final Map<String, List<Map<String, dynamic>>> _lxmfConvos = {};
  final Map<String, String> _lxmfNames = {}; // destHex -> friendly label
  bool _lxmfDirLoaded = false;
  final List<void Function()> _lxmfListeners = [];
  void addLxmfListener(void Function() cb) => _lxmfListeners.add(cb);
  void removeLxmfListener(void Function() cb) => _lxmfListeners.remove(cb);
  void _notifyLxmf() {
    for (final c in List.of(_lxmfListeners)) {
      try {
        c();
      } catch (_) {}
    }
  }

  static String _shortId(String h) =>
      h.length > 12 ? '${h.substring(0, 12)}…' : h;

  /// Message history with [peerHex] (oldest→newest). Each: {in, text, title, ts}.
  List<Map<String, dynamic>> lxmfConversation(String peerHex) =>
      List.unmodifiable(_lxmfConvos[peerHex.toLowerCase()] ?? const []);

  /// All conversations, newest-activity first: {id, name, last, ts, unread}.
  List<Map<String, dynamic>> lxmfConversations() {
    final out = <Map<String, dynamic>>[];
    _lxmfConvos.forEach((id, msgs) {
      final last = msgs.isNotEmpty ? msgs.last : null;
      out.add({
        'id': id,
        'name': _lxmfNames[id] ?? _shortId(id),
        'last': (last?['text'] ?? '').toString(),
        'ts': (last?['ts'] as int?) ?? 0,
      });
    });
    out.sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
    return out;
  }

  /// How many messages to [destHex] are still waiting to go out (direct push
  /// failed, retries pending). Drives the "waiting to deliver" strip in the
  /// chat header: a message parked in the outbound mailbox used to look exactly
  /// like a delivered one, which is how "I sent it and nothing arrived" becomes
  /// a mystery instead of a status.
  int lxmfPendingFor(String destHex) {
    final k = destHex.toLowerCase();
    var n = 0;
    for (final e in _lxmfRetries) {
      if ((e['dest'] as String).toLowerCase() == k) n++;
    }
    return n;
  }

  /// The radio delivered what the internet was still trying to deliver: retire
  /// every pending LXMF retry addressed to [callsign].
  ///
  /// Called when custody of a 1:1 is handed to the TARGET ITSELF over a GATT
  /// session — not to a relay, which proves nothing about arrival. Without
  /// this, preferring the radio is only half done: the message crosses the room
  /// in two seconds and the sender then spends all seven rungs of the ladder,
  /// roughly half an hour, pushing the same bytes into hubs that cannot reach
  /// the recipient, while its own UI shows the message as unsent. Measured on
  /// the bench: a path request every two seconds for minutes after the message
  /// had already been read.
  ///
  /// Returns how many were retired.
  int retireLxmfRetriesFor(String callsign) {
    final want = callsign.trim().toUpperCase();
    if (want.isEmpty) return 0;
    final doomed = <Map<String, Object?>>[];
    for (final e in _lxmfRetries) {
      final dest = (e['dest'] as String).trim().toLowerCase();
      if ((_lxmfCallsign[dest] ?? '').toUpperCase() == want) doomed.add(e);
    }
    if (doomed.isEmpty) return 0;
    for (final e in doomed) {
      _lxmfRetries.remove(e);
    }
    _notifyLxmf();
    LogService.instance.add('RNS/lxmf: $want took ${doomed.length} message(s) '
        'over the radio — retiring the internet retries');
    return doomed.length;
  }


  /// Remember, on disk, that this LXMF address belongs to this callsign. Called
  /// for every announce that carries both — a device we can name today is a
  /// device we can still address for a carrier next week, after it has gone
  /// quiet and aged out of the live table.
  void rememberLxmfIdentity(String destHex, String callsign) {
    final k = destHex.trim().toLowerCase();
    final c = callsign.trim();
    if (k.isEmpty || c.isEmpty || _lxmfNames[k] == c) return;
    // ONE DEST PER CALLSIGN. A callsign is one identity, and the fallback
    // resolver returns the first directory row that matches the name. If a
    // peer changes identity (a recreated profile) its old dest lingered here
    // forever -- a dead hash the send path would pick when the peer was off
    // the air -- because the dedup only dropped the row for the SAME dest.
    // Drop every prior row for THIS callsign as well, in memory and on disk,
    // so a changed dest cannot leave an immortal twin.
    final cUp = _bareUpper(c);
    _lxmfNames.removeWhere((dest, name) => _bareUpper(name) == cUp);
    _lxmfNames[k] = c;
    _lxmfByName = null;
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return;
    final keep = <String>[
      for (final row in prefs.lxmfDirectory)
        if (!row.startsWith('$k|') && !_rowNamesCallsign(row, cUp)) row,
      '$k|$c',
    ];
    // Bounded: a busy hub can announce thousands of peers, and this is a
    // convenience directory, not a database.
    prefs.lxmfDirectory =
        keep.length <= 500 ? keep : keep.sublist(keep.length - 500);
  }

  /// True when a `dest|callsign` directory row names [wantBareUpper].
  static bool _rowNamesCallsign(String row, String wantBareUpper) {
    final i = row.indexOf('|');
    if (i <= 0) return false;
    return _bareUpper(row.substring(i + 1)) == wantBareUpper;
  }

  void _loadLxmfDirectory() {
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return;
    for (final row in prefs.lxmfDirectory) {
      final i = row.indexOf('|');
      if (i <= 0) continue;
      _lxmfNames.putIfAbsent(row.substring(0, i), () => row.substring(i + 1));
      _lxmfByName = null;
    }
  }

  /// Attach a friendly label to a peer address (e.g. the graph node's name).
  void lxmfSetName(String peerHex, String name) {
    final k = peerHex.toLowerCase();
    if (name.trim().isNotEmpty && _lxmfNames[k] != name.trim()) {
      _lxmfNames[k] = name.trim();
      _lxmfByName = null;
      _notifyLxmf();
    }
  }

  /// Ensure a conversation exists (so a freshly-opened/pasted address shows up
  /// in the list even before the first message).
  void lxmfEnsureConversation(String peerHex, {String name = ''}) {
    final k = peerHex.toLowerCase();
    _lxmfConvos.putIfAbsent(k, () => []);
    if (name.isNotEmpty) lxmfSetName(k, name);
    _notifyLxmf();
  }

  void _recordLxmf(
    String peerHex, {
    required bool incoming,
    required String text,
    String title = '',
    int? tsMs,
  }) {
    final k = peerHex.toLowerCase();
    final list = _lxmfConvos.putIfAbsent(k, () => []);
    list.add({
      'in': incoming,
      'text': text,
      'title': title,
      'ts': tsMs ?? DateTime.now().millisecondsSinceEpoch,
    });
    if (list.length > 500) list.removeRange(0, list.length - 500);
    _notifyLxmf();
  }

  /// The LXMF delivery-dest hash (hex) a peer's 64-byte public key maps to — the
  /// stable conversation key for a graph node. Null on a malformed key.
  String? lxmfDestForPubkey(String pubkeyHex) {
    final pub = _bytesFromHex(pubkeyHex);
    if (pub == null || pub.length != 64) return null;
    try {
      final id = RnsIdentity.fromPublicKey(pub);
      return _hex(RnsDestination.hash(id, kLxmfApp, kLxmfDeliveryAspects));
    } catch (_) {
      return null;
    }
  }

  // Muted accounts — hidden from the Social feed and from the Reticulum wapp's
  // device lists. Keyed the way the feed keys an author: a callsign, or the
  // first 12 hex chars of a NOSTR pubkey.
  //
  // PERSISTED. A mute the app forgets is not a mute — the spam is back on the
  // next restart. And it is keyed on the KEY, never the display name: a name and
  // an avatar are free to copy, which is exactly what a spam cluster does.
  Set<String>? _mutedCallsCache;
  Set<String> get _mutedCalls => _mutedCallsCache ??= {
    for (final c
        in PreferencesService.instanceSync?.mutedAuthors ?? const <String>[])
      c.trim().toUpperCase(),
  }..removeWhere((c) => c.isEmpty);

  /// Everyone the user has muted (upper-case keys). Read-only.
  Set<String> get mutedCallsigns => Set.unmodifiable(_mutedCalls);

  bool isMutedCallsign(String cs) =>
      _mutedCalls.contains(cs.trim().toUpperCase());

  void setMutedCallsign(String cs, bool muted) {
    final k = cs.trim().toUpperCase();
    if (k.isEmpty) return;
    final set = _mutedCalls;
    if (muted) {
      if (!set.add(k)) return;
    } else {
      if (!set.remove(k)) return;
    }
    PreferencesService.instanceSync?.mutedAuthors = set.toList();
    // The feed gate lives in the engine isolate and drops a muted author's posts
    // BEFORE they are ever stored, so a mute stops the flood at the door rather
    // than merely hiding it after the fact.
    _pushMutedToEngine();
  }

  /// Fetch a NomadNet page from a node. [pubkeyHex] is the node's 64-byte RNS
  /// identity public key (a `node` device's meta.pubkey); [path] e.g.
  /// "/page/index.mu". [fields] carries dynamic-page input, or null. Returns the
  /// raw micron bytes, or null.
  Future<Uint8List?> fetchNomadPage(
    String pubkeyHex,
    String path, {
    Map<String, Object?>? fields,
  }) async {
    final n = _nomad;
    if (!_up || n == null) return null;
    final pub = _bytesFromHex(pubkeyHex);
    if (pub == null || pub.length != 64) return null;
    final RnsIdentity id;
    try {
      id = RnsIdentity.fromPublicKey(pub);
    } catch (_) {
      return null;
    }
    return n.fetchPage(id, path, fields: fields);
  }

  /// Resolved profile metadata for [callsign] ({name, about, picture}) or null.
  Map<String, dynamic>? profileMetaFor(String callsign) =>
      _profileMeta[callsign.trim()];

  /// Fetch [callsign]'s profile because the app says we follow it (the wapp's
  /// follow list is authoritative; this bypasses the host pubkey follow-set,
  /// which may not have the key). Reaches the peer via its chat-announce identity
  /// or its relay announce (npub→identity). Deduped + TTL-gated; safe to call
  /// often (e.g. while rendering followed posts).
  void fetchFollowedProfile(String callsign) {
    final cs = callsign.trim();
    if (cs.isEmpty) return;
    final pub = _callPub[cs];
    if (pub == null) return; // need its key first (from the beacon)
    // Show a previously-fetched copy instantly (it persists in the relay store
    // across restarts) even before/without a live path to refresh it.
    _loadCachedProfile(cs, pub);
    if (_profileInFlight.contains(cs)) return;
    final last = _profileFetchedAt[cs] ?? 0;
    if (_profileMeta.containsKey(cs) &&
        DateTime.now().millisecondsSinceEpoch - last < _profileTtlMs) {
      return;
    }
    final id = _identityOfCall(cs) ?? _relayDir.identityForPubkey(pub);
    if (id == null) return; // no path yet — retried on the next announce/sweep
    _profileInFlight.add(cs);
    unawaited(_fetchProfileDirect(cs, id, pub));
  }

  /// Populate the display cache from a kind-0 already in our relay store (from a
  /// prior fetch), so a followed profile shows immediately on restart.
  void _loadCachedProfile(String cs, String pub) {
    if (_profileMeta.containsKey(cs)) return;
    final cached = _parseProfileContent(_relayStore?.profileOf(pub)?.content);
    if (cached != null) {
      _profileMeta[cs] = cached;
      _notifyProfiles();
    }
  }

  /// Auto-fetch the profile of a FOLLOWED callsign directly from it, if we don't
  /// already hold a fresh copy and we know how to reach it. Cheap to call often
  /// (deduped + TTL-gated). We deliberately fetch ONLY followed callsigns.
  void _maybeFetchFollowedProfile(String callsign) {
    final cs = callsign.trim();
    if (cs.isEmpty) return;
    final pub = _callPub[cs];
    if (pub == null || !_follows.contains(pub)) return; // followed only
    _loadCachedProfile(cs, pub); // instant display from a prior fetch
    if (_profileInFlight.contains(cs)) return;
    final last = _profileFetchedAt[cs] ?? 0;
    final fresh =
        _profileMeta.containsKey(cs) &&
        DateTime.now().millisecondsSinceEpoch - last < _profileTtlMs;
    if (fresh) return;
    // Reach the peer via its chat-announce identity, or (more reliably on a busy
    // hub) via its relay announce, which carries its npub in the directory.
    final id = _identityOfCall(cs) ?? _relayDir.identityForPubkey(pub);
    if (id == null) return; // can't reach it directly yet — retried on announce
    _profileInFlight.add(cs);
    unawaited(_fetchProfileDirect(cs, id, pub));
  }

  // De-dup / TTL state for observed-peer profile fetches (keyed by pubkey hex),
  // kept separate from the followed-callsign maps above.
  final Set<String> _obProfileInFlight = {};
  final Map<String, int> _obProfileFetchedAt = {};

  /// Best-effort fetch of an OBSERVED peer's kind-0 profile DIRECTLY from it (it
  /// runs a relay), so the reticulum wapp can show its real nickname instead of
  /// the generic announced text. Unlike [_maybeFetchFollowedProfile] this isn't
  /// gated on follow — any reachable XPRS device. Deduped + TTL'd; the result
  /// lands in [_relayStore] where [_profileNameFor] reads it next snapshot.
  void _maybeFetchObservedProfile(String pubHex) {
    final r = _relay;
    if (r == null || pubHex.length != 64) return;
    if (_obProfileInFlight.contains(pubHex)) return;
    final last = _obProfileFetchedAt[pubHex] ?? 0;
    final haveFresh =
        _relayStore?.profileOf(pubHex) != null &&
        DateTime.now().millisecondsSinceEpoch - last < _profileTtlMs;
    if (haveFresh) return;
    final id = _relayDir.identityForPubkey(pubHex);
    if (id == null) return; // can't reach it directly yet
    _obProfileInFlight.add(pubHex);
    unawaited(() async {
      try {
        final evs = await r.query(
          id,
          NostrFilter(authors: [pubHex], kinds: const [0], limit: 1),
        );
        if (evs.isNotEmpty) {
          final ev = evs.first;
          _relayStore?.put(
            ev,
            tier: tierOf(
              ev.pubkey,
              selfPubHex: selfPubHex,
              followsHex: _mirroredAuthors,
            ).index,
          );
          _obProfileFetchedAt[pubHex] = DateTime.now().millisecondsSinceEpoch;
          LogService.instance.add(
            'RNS/relay: fetched observed profile ${pubHex.substring(0, 8)}',
          );
        }
      } catch (_) {
        // best-effort — retried on the next announce
      } finally {
        _obProfileInFlight.remove(pubHex);
      }
    }());
  }

  /// Like [_maybeFetchFollowedProfile] but keyed by pubkey (resolves to the
  /// callsign we learned from the key beacon).
  void _maybeFetchFollowedProfileByPub(String pubHex) {
    for (final e in _callPub.entries) {
      if (e.value == pubHex) {
        _maybeFetchFollowedProfile(e.key);
        return;
      }
    }
  }

  Future<void> _fetchProfileDirect(
    String cs,
    RnsIdentity id,
    String pubHex,
  ) async {
    try {
      Map<String, dynamic>? content;
      if (_relay != null) {
        final evs = await _relay!.query(
          id,
          NostrFilter(authors: [pubHex], kinds: const [0], limit: 1),
        );
        if (evs.isNotEmpty) {
          final ev = evs.first;
          _relayStore?.put(
            ev,
            tier: tierOf(
              ev.pubkey,
              selfPubHex: selfPubHex,
              followsHex: _mirroredAuthors,
            ).index,
          );
          content = _parseProfileContent(ev.content);
        }
      }
      content ??= _parseProfileContent(_relayStore?.profileOf(pubHex)?.content);
      if (content != null) {
        // Only stamp "fetched" on success, so failures keep being retried.
        _profileFetchedAt[cs] = DateTime.now().millisecondsSinceEpoch;
        _profileMeta[cs] = content;
        LogService.instance.add(
          'RNS/relay: fetched profile of $cs (${content['name'] ?? '?'})',
        );
        _notifyProfiles();
      }
    } catch (e) {
      LogService.instance.add('RNS/relay: profile fetch for $cs failed: $e');
    } finally {
      _profileInFlight.remove(cs);
    }
  }

  Map<String, dynamic>? _parseProfileContent(String? content) {
    if (content == null || content.isEmpty) return null;
    try {
      final m = jsonDecode(content);
      if (m is Map) return m.cast<String, dynamic>();
    } catch (_) {}
    return null;
  }

  /// Sweep all followed callsigns and refresh any stale/missing profiles.
  /// Called periodically and right after a new follow.
  void refreshFollowedProfiles() {
    for (final e in _callPub.entries) {
      if (_follows.contains(e.value)) _maybeFetchFollowedProfile(e.key);
    }
  }

  /// Full-text search (NIP-50). Queries the best known archiver if available,
  /// otherwise the local store. Returns matching events as JSON.
  Future<List<Map<String, dynamic>>> relaySearch(
    String text, {
    List<int>? kinds,
    int limit = 50,
    String? topic,
  }) async {
    final filter = NostrFilter(search: text, kinds: kinds, limit: limit);
    return _relayRun(filter, topic: topic);
  }

  /// Run a NIP-01 filter (JSON form) against the best archiver or the local store.
  Future<List<Map<String, dynamic>>> relayQuery(
    Map<String, dynamic> filterJson, {
    String? topic,
  }) async {
    return _relayRun(NostrFilter.fromJson(filterJson), topic: topic);
  }

  /// LOCAL-only store lookup of one event's full JSON (tags included) by id —
  /// no network round-trip. Used to recover NIP-92 imeta for feed posts.
  Map<String, dynamic>? relayLocalEvent(String id) {
    if (id.isEmpty) return null;
    final evs =
        _relayStore?.query(NostrFilter(ids: [id], limit: 1)) ?? const [];
    return evs.isEmpty ? null : evs.first.toJson();
  }

  Future<List<Map<String, dynamic>>> _relayRun(
    NostrFilter filter, {
    String? topic,
  }) async {
    final best = _relayDir.bestArchiver(topic: topic);
    if (best != null && _relay != null) {
      final events = await _relay!.query(best.identity, filter);
      if (events.isNotEmpty) return [for (final e in events) e.toJson()];
    }
    final local = _relayStore?.query(filter) ?? const [];
    return [for (final e in local) e.toJson()];
  }

  /// Known peer archivers (for diagnostics / UI).
  int get relayArchiverCount => _relayDir.archivers().length;

  // ── NOSTR-relay store-and-forward DM backup (kind-4 NIP-04) ───────────────
  // The APRS wapp uses these (via hal_relay_*) to back up 1:1 messages to up to
  // 3 NOSTR relays reachable over Reticulum: publish each message as a kind-4
  // encrypted DM (BIP-340-signed by the profile key, NIP-04 content), poll the
  // pre-agreed relays for DMs addressed to us, and delete them once received.

  /// Up to [max] reachable relays (their RNS identity hashes, hex) that store +
  /// serve events — i.e. peers we've heard announce a relay role (they run with
  /// hosting on, so serve=true). Archivers are preferred, then any relay entry.
  List<String> relayReachable({int max = 3}) {
    final out = <String>[];
    final seen = <String>{};
    void take(Iterable<RelayEntry> es) {
      for (final e in es) {
        if (out.length >= max) return;
        final h = e.identity.hexHash;
        if (seen.add(h)) out.add(h);
      }
    }

    take(_relayDir.archivers());
    if (out.length < max) take(_relayDir.entries());
    return out;
  }

  /// Up to [max] relays chosen by RENDEZVOUS hashing on [pubkeyHexOrB64] (a
  /// recipient x-only pubkey, hex or the wapp's base64url form): rank every
  /// known relay by sha256(relayHash || pubkey) and take the top ranks. Both
  /// ends compute the SAME set from their own directory view, so the sender's
  /// publish set and the recipient's poll set meet without any control frame
  /// (the one-shot ?RLY announce is exactly what an offline receiver misses).
  List<String> relayDestsFor(String pubkeyHexOrB64, {int max = 3}) {
    var key = pubkeyHexOrB64.trim();
    // Accept the wapp's base64url npub form; normalize to lowercase hex.
    if (key.length != 64 || key.contains(RegExp(r'[^0-9a-fA-F]'))) {
      final b = _b64urlToBytes(key);
      if (b != null && b.length == 32) key = _hex(b);
    }
    key = key.toLowerCase();
    final seen = <String>{};
    final all = <RelayEntry>[
      for (final e in [..._relayDir.archivers(), ..._relayDir.entries()])
        if (seen.add(e.identity.hexHash)) e,
    ];
    final ranked = all.map((e) {
      final h = e.identity.hexHash;
      final score = crypto.sha256.convert(utf8.encode('$h|$key')).toString();
      return (h, score);
    }).toList()..sort((a, b) => a.$2.compareTo(b.$2));
    return [for (final r in ranked.take(max)) r.$1];
  }

  RnsIdentity? _relayIdentity(String hexHash) {
    for (final e in _relayDir.entries()) {
      if (e.identity.hexHash == hexHash) return e.identity;
    }
    return null;
  }

  BigInt _scalarFromHex(String hex) {
    var d = BigInt.zero;
    final b = _hexToBytes(hex);
    if (b == null) return d;
    for (final x in b) {
      d = (d << 8) | BigInt.from(x);
    }
    return d;
  }

  /// Decode a base64url (no-pad) x-only pubkey — the wapp's `hal_identity_pubkey`
  /// / pk-store format — to raw bytes. Returns null on error.
  Uint8List? _b64urlToBytes(String s) {
    try {
      final pad = (4 - s.length % 4) % 4;
      return base64Url.decode(s + ('=' * pad));
    } catch (_) {
      return null;
    }
  }

  /// Publish a kind-4 (NIP-04) DM of [plaintext] to recipient [recipientNpubB64]
  /// (base64url x-only pubkey, the wapp's pk-store format), signed by the active
  /// profile key, to each relay in [relayDestsHex] (+ stored locally). [msgId] is
  /// carried in a `d` tag so the recipient can dedup the relay copy against the
  /// directly-delivered copy. Returns the event id, or null.
  Future<String?> relayDmSend(
    String recipientNpubB64,
    String plaintext, {
    required List<String> relayDestsHex,
    String msgId = '',
  }) async {
    final pub = selfPubHex;
    final privHex = _profilePrivHex();
    if (pub == null || privHex == null) return null;
    final rpub = _b64urlToBytes(recipientNpubB64);
    if (rpub == null || rpub.length != 32) return null;
    final recipientPubHex = _hex(rpub);
    final content = XprsCrypto.nip04Encrypt(
      _scalarFromHex(privHex),
      rpub,
      utf8.encode(plaintext),
    );
    if (content == null) return null;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.encryptedDirectMessage,
      tags: [
        ['p', recipientPubHex.toLowerCase()],
        if (msgId.isNotEmpty) ['d', msgId],
      ],
      content: content,
    );
    try {
      ev.sign(privHex);
    } catch (e) {
      LogService.instance.add('RNS/relay: DM sign failed: $e');
      return null;
    }
    await relayPublish(ev.toJson()); // local store + best-archiver fan-out
    var sent = 0;
    final missing = <String>[];
    for (final hex in relayDestsHex) {
      final id = _relayIdentity(hex);
      if (id != null && _relay != null) {
        // ignore: discarded_futures
        _relay!.publish(id, ev);
        sent++;
      } else {
        missing.add(hex.substring(0, hex.length < 8 ? hex.length : 8));
      }
    }
    LogService.instance.add(
      'RNS/relay: DM ${ev.id?.substring(0, 8)} published to $sent relay(s)'
      '${missing.isEmpty ? '' : ' (unknown: ${missing.join(',')})'}',
    );
    return ev.id;
  }

  /// Fetch kind-4 DMs addressed to us (p-tag == our pubkey) with created_at >=
  /// [sinceSec] from [relayDestsHex] (+ the local store), decrypt them with the
  /// profile key, and return `[{id, from(hex), ts, text, mid}]` (deduped by id).
  Future<List<Map<String, dynamic>>> relayDmFetch(
    int sinceSec, {
    required List<String> relayDestsHex,
  }) async {
    final pub = selfPubHex;
    final privHex = _profilePrivHex();
    if (pub == null || privHex == null) return const [];
    final d = _scalarFromHex(privHex);
    final filter = NostrFilter(
      kinds: [NostrEventKind.encryptedDirectMessage],
      tags: {
        'p': [pub],
      },
      since: sinceSec,
      limit: 200,
    );
    final collected = <NostrEvent>[];
    var polled = 0;
    final missing = <String>[];
    for (final hex in relayDestsHex) {
      final id = _relayIdentity(hex);
      if (id != null && _relay != null) {
        try {
          collected.addAll(
            await _relay!.query(
              id,
              filter,
              timeout: const Duration(seconds: 12),
            ),
          );
          polled++;
        } catch (_) {}
      } else {
        missing.add(hex.substring(0, hex.length < 8 ? hex.length : 8));
      }
    }
    if (collected.isNotEmpty || missing.isNotEmpty) {
      LogService.instance.add(
        'RNS/relay: DM poll $polled/${relayDestsHex.length} relay(s), '
        '${collected.length} event(s)'
        '${missing.isEmpty ? '' : ' (unknown: ${missing.join(',')})'}',
      );
    }
    collected.addAll(_relayStore?.query(filter) ?? const []);
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final ev in collected) {
      final id = ev.id;
      if (id == null || !seen.add(id)) continue;
      // An event's id is the hash of its content: what it verifies and
      // decrypts to never changes. The poll asks for everything held, every
      // minute (the Mail wapp, since 0), so without this every stored
      // message cost a Schnorr check, a key agreement and a bech32 encode
      // again each minute, in one loop on the main isolate: about a second
      // of frozen screen a minute with eighteen messages (measured on the
      // C61, 2026-11-22; performance.md 8.15 and 8.7).
      final key = '$pub|$id';
      if (_dmDecoded.containsKey(key)) {
        final held = _dmDecoded[key];
        if (held != null) out.add(held);
        continue;
      }
      // The first time, one event a turn of the event loop, so a frame can
      // be drawn between two of them.
      await Future<void>.delayed(Duration.zero);
      void miss() {
        if (_dmDecoded.length >= _dmDecodedMax) {
          _dmDecoded.remove(_dmDecoded.keys.first);
        }
        _dmDecoded[key] = null; // a forgery or not for us: not asked again
      }

      // Verify the kind-4 BIP-340 signature: the author claim (ev.pubkey, which
      // we map to a callsign + show as verified) is only trustworthy if signed.
      // Drop forgeries rather than deliver them.
      if (!ev.verify()) {
        miss();
        continue;
      }
      final authorX = _hexToBytes(ev.pubkey);
      if (authorX == null || authorX.length != 32) {
        miss();
        continue;
      }
      final pt = XprsCrypto.nip04Decrypt(d, authorX, ev.content);
      if (pt == null) {
        miss();
        continue;
      }
      var mid = '';
      for (final t in ev.tags) {
        if (t.length >= 2 && t[0] == 'd') mid = t[1];
      }
      if (_dmDecoded.length >= _dmDecodedMax) {
        _dmDecoded.remove(_dmDecoded.keys.first);
      }
      out.add(_dmDecoded[key] = {
        'id': id,
        // base64url (the wapp's pk-store format) so the wapp can map author→callsign
        'from': base64Url.encode(authorX).replaceAll('=', ''),
        // Derived callsign fallback so a relay DM is still delivered when the
        // recipient has never heard the sender (e.g. APRS-IS was down, so no
        // public copy taught it the callsign). The wapp prefers a known callsign.
        'callsign': 'X1${NostrCrypto.deriveCallsign(ev.pubkey)}',
        'ts': ev.createdAt,
        'text': utf8.decode(pt, allowMalformed: true),
        'mid': mid,
      });
    }
    return out;
  }

  /// `<our key>|<event id>` -> what the event decoded to, or null when it
  /// did not verify or was not for us ([relayDmFetch]). Bounded, oldest out.
  final Map<String, Map<String, dynamic>?> _dmDecoded = {};
  static const int _dmDecodedMax = 512;

  /// How many direct messages have been verified and decrypted, for a test
  /// that the same one is not done twice.
  @visibleForTesting
  int get dmDecodedCount => _dmDecoded.length;

  /// Recipient-authorized delete of our received DMs [ids] from [relayDestsHex]
  /// (+ the local store). Signs sha256(ids.join(',')) with the profile key so a
  /// relay can verify we're the p-tagged recipient. Returns the count dropped.
  Future<int> relayDmDrop(
    List<String> ids, {
    required List<String> relayDestsHex,
  }) async {
    final pub = selfPubHex;
    final privHex = _profilePrivHex();
    if (pub == null || privHex == null || ids.isEmpty) return 0;
    final digest = crypto.sha256.convert(utf8.encode(ids.join(','))).bytes;
    final msgHex = _hex(Uint8List.fromList(digest));
    final String sig;
    try {
      sig = NostrCrypto.schnorrSign(msgHex, privHex);
    } catch (_) {
      return 0;
    }
    _relayStore?.dropForRecipient(ids, pub); // local copy
    var n = 0;
    for (final hex in relayDestsHex) {
      final id = _relayIdentity(hex);
      if (id != null && _relay != null) {
        try {
          n += await _relay!.dropForRecipient(id, ids, pub, sig);
        } catch (_) {}
      }
    }
    return n;
  }

  // ── Identity directory on relays (callsign ↔ npub, for cold-start 1:1) ──────
  // A node publishes a signed, replaceable kind-30078 (NIP-78 app-data) event so
  // peers can resolve its callsign → npub (+ Reticulum dests) by querying relays,
  // even if they have never heard its key beacon. Queryable by the `d` tag
  // (= the callsign), which the relay store indexes like any other tag.
  static const int _kIdentityKind = 30078;

  /// Publish OUR identity (callsign → our npub + Reticulum delivery/propagation
  /// dests) to [relayDestsHex] (+ the local store) as a signed kind-30078 event,
  /// keyed (replaceable) by the uppercased callsign, so others can resolve us by
  /// callsign later. No-op without a profile key / callsign.
  Future<void> publishIdentityToRelays(
    String callsign,
    String delivHex,
    String propHex, {
    required List<String> relayDestsHex,
  }) async {
    final pub = selfPubHex;
    final privHex = _profilePrivHex();
    final call = callsign.trim().toUpperCase();
    if (pub == null || privHex == null || call.isEmpty) return;
    final content = jsonEncode({
      'callsign': call,
      'deliv': delivHex,
      'prop': propHex,
    });
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: _kIdentityKind,
      tags: [
        ['d', call],
        ['callsign', call],
      ],
      content: content,
    );
    try {
      ev.sign(privHex);
    } catch (e) {
      LogService.instance.add('RNS/relay: identity sign failed: $e');
      return;
    }
    await relayPublish(ev.toJson()); // local store + best-archiver fan-out
    for (final hex in relayDestsHex) {
      final id = _relayIdentity(hex);
      if (id != null && _relay != null) {
        // ignore: discarded_futures
        _relay!.publish(id, ev);
      }
    }
  }

  /// Fan a [filter] out to each relay dest in [relayDestsHex] and collect every
  /// answer. Callers still verify signatures and pick newest — this is just the
  /// transport loop, shared by callsign and mailto resolution.
  Future<List<NostrEvent>> relayQueryDests(
    NostrFilter filter,
    List<String> relayDestsHex, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final collected = <NostrEvent>[];
    for (final hex in relayDestsHex) {
      final id = _relayIdentity(hex);
      if (id != null && _relay != null) {
        try {
          collected.addAll(await _relay!.query(id, filter, timeout: timeout));
        } catch (_) {}
      }
    }
    return collected;
  }

  /// Publish a signed email→npub mapping as a kind-30078 event keyed
  /// (replaceable) by `d = mailto:<email>`. The mapping is an ATTESTATION by
  /// THIS device's profile key: "I resolved this address via NIP-05 and
  /// [kind0Match] says whether the target's kind-0 nip05 field agreed".
  /// relayPublish stores it locally (→ onPut → WS broadcast reaches any open
  /// subscription waiting on the conversion) and fans it out to archivers, so
  /// offgrid peers can resolve the same address from the mesh later.
  Future<NostrEvent?> publishMailtoMapping({
    required String email,
    required String pubHex,
    required bool kind0Match,
  }) async {
    final pub = selfPubHex;
    final privHex = _profilePrivHex();
    final addr = email.trim().toLowerCase();
    if (pub == null || privHex == null || addr.isEmpty) return null;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: _kIdentityKind,
      tags: [
        ['d', 'mailto:$addr'],
      ],
      content: jsonEncode({
        'email': addr,
        'npub': pubHex,
        'method': 'nip05',
        'verified_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'kind0_match': kind0Match,
      }),
    );
    try {
      ev.sign(privHex);
    } catch (e) {
      LogService.instance.add('RNS/relay: mailto sign failed: $e');
      return null;
    }
    await relayPublish(ev.toJson());
    return ev;
  }

  /// Resolve [callsign] → identity by querying [relayDestsHex] (+ the local
  /// store) for the newest verified kind-30078 event keyed by that callsign.
  /// Returns `{callsign, npub(base64url), deliv, prop}` (npub in the wapp's
  /// pk-store format so it can be stored directly) or null if none is found.
  Future<Map<String, dynamic>?> relayResolveCallsign(
    String callsign, {
    required List<String> relayDestsHex,
  }) async {
    final call = callsign.trim().toUpperCase();
    if (call.isEmpty) return null;
    final filter = NostrFilter(
      kinds: [_kIdentityKind],
      tags: {
        'd': [call],
      },
      limit: 4,
    );
    final collected = await relayQueryDests(filter, relayDestsHex);
    collected.addAll(_relayStore?.query(filter) ?? const []);
    NostrEvent? best;
    for (final ev in collected) {
      if (!ev.verify()) continue;
      var ok = false;
      for (final t in ev.tags) {
        if (t.length >= 2 && t[0] == 'd' && t[1].toUpperCase() == call) {
          ok = true;
          break;
        }
      }
      if (!ok) continue;
      if (best == null || ev.createdAt > best.createdAt) best = ev;
    }
    if (best == null) return null;
    final authorX = _hexToBytes(best.pubkey);
    if (authorX == null || authorX.length != 32) return null;
    var deliv = '', prop = '';
    try {
      final m = jsonDecode(best.content);
      if (m is Map) {
        deliv = (m['deliv'] ?? '').toString();
        prop = (m['prop'] ?? '').toString();
      }
    } catch (_) {}
    return {
      'callsign': call,
      'npub': base64Url.encode(authorX).replaceAll('=', ''),
      'deliv': deliv,
      'prop': prop,
    };
  }

  // ── Stations followed by callsign (XPRS.md 12's middle tier) ─────────────
  /// The stations this operator follows by callsign, bare and uppercase.
  List<String> get followedStations =>
      PreferencesService.instanceSync?.xprsFollowedStations ?? const [];

  static final RegExp _followable = RegExp(r'^[A-Z0-9/]{2,16}$');

  /// Follow, or stop following, the station [call] by its callsign.
  ///
  /// For what has no person's key to follow: a device (XPRS.md 11.7.1) found
  /// nearby or in an archive. Its packets go on the followed shelf, presence
  /// included, and XprsCatchup asks the chosen archivers for it while it is
  /// out of earshot. No NOSTR mirror and no DHT record: this is a storage and
  /// fetch decision, not a social one. False for a callsign nothing can follow,
  /// empty, malformed, or a group (X5), whose membership is its own business.
  bool followStation(String call, bool on) {
    // An open group's name (7.3), or a closed group's X5, is followed as a
    // room, not a station.
    if (xprsAddressKind(call) == 'open' ||
        call.trim().replaceFirst('#', '').toUpperCase().startsWith('X5')) {
      return followGroup(call, on);
    }
    final base = NostrCrypto.bareCallsign(call);
    if (!_followable.hasMatch(base) || xprsKindOf(base) == null) return false;
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return false;
    final had = prefs.xprsFollowedStations;
    final next = on
        ? (had.contains(base) ? had : [...had, base])
        : had.where((c) => c != base).toList();
    if (next.length != had.length) {
      prefs.xprsFollowedStations = next;
      _pushFollowedCallsigns();
    }
    return true;
  }

  /// Follow (or stop following) an open group by its name (7.3): its talk is
  /// kept as a room's, served to whoever asks, and fetched while this station
  /// did not hear it (XprsCatchup), so somebody who joins sees what was said.
  bool followGroup(String name, bool on) {
    final g = name.trim().replaceFirst('#', '').toUpperCase();
    // An open group's name (7.3), or a closed group read from outside: a
    // public one (10.7.1) is readable by anyone who follows it.
    if (g.isEmpty ||
        (xprsAddressKind(g) != 'open' && !g.startsWith('X5'))) {
      return false;
    }
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return false;
    final had = prefs.xprsFollowedGroups;
    final next = on
        ? (had.contains(g) ? had : [...had, g])
        : had.where((c) => c != g).toList();
    if (next.length != had.length) prefs.xprsFollowedGroups = next;
    XprsArchive.instance.followedGroups = next.toSet();
    XprsHosting.instance.changed();
    // Somebody is looking at it now: what was said is asked for at once.
    if (on) XprsCatchup.instance.askNow(g);
    return true;
  }

  // ── Store-and-forward follow set (NOSTR-follow tier) ──────────────────────
  /// Mark [key] (hex / npub / base64url pubkey) as followed — its hosted notes
  /// and files get the "followed" retention tier (kept; media evicted only under
  /// pressure). Bridged from the APRS wapp's callsign follows.
  void followPubkey(String key) {
    final changed = _follows.add(key);
    // Remember it as OUR follow, and cancel any prior unfollow — otherwise the
    // mirror would mask it straight back out again.
    final mine = _followHex(key);
    if (mine != null) {
      final prefs = PreferencesService.instanceSync;
      if (prefs != null) {
        prefs.followsLocal = {...prefs.followsLocal, mine}.toList();
        prefs.followsUnfollowed = prefs.followsUnfollowed
            .where((h) => h.toLowerCase() != mine)
            .toList();
      }
    }
    // We just followed someone — pull their profile (if reachable) right away.
    refreshFollowedProfiles();
    startFollowsMirror();
    // Someone we follow is never a stranger to be vetted by the spam gate.
    pushTrustedAuthors();
    // Following is a storage decision here, so tell the mesh: this device is
    // now a home for them, and an Archiver can send people looking for their
    // notes to us. ignore: discarded_futures
    final hex = key.toLowerCase();
    if (hex.length == 64) unawaited(publishAuthorProvider(hex));
    if (changed) {
      _pushFollowedCallsigns();
      _followChanges.add(null);
    }
  }

  /// Drop [key] from the follow set.
  void unfollowPubkey(String key) {
    final changed = _follows.remove(key);
    // An unfollow must STICK. We do not rewrite the kind-3 on the relays, so the
    // next mirror would hand the account straight back — which is precisely how
    // an account the user had unfollowed kept reappearing under Following.
    // Recording the unfollow is what makes it durable.
    final gone = _followHex(key);
    if (gone != null) {
      final prefs = PreferencesService.instanceSync;
      if (prefs != null) {
        prefs.followsUnfollowed = {...prefs.followsUnfollowed, gone}.toList();
        prefs.followsLocal = prefs.followsLocal
            .where((h) => h.toLowerCase() != gone)
            .toList();
      }
    }
    startFollowsMirror();
    pushTrustedAuthors();
    if (changed) {
      _pushFollowedCallsigns();
      _followChanges.add(null);
    }
  }

  /// A follow key (npub or hex) as 64-char hex, or null if it is neither — a
  /// 12-char feed prefix is NOT a key, and silently accepting one is how an
  /// unfollow became a no-op.
  String? _followHex(String key) {
    final k = key.trim();
    if (k.length == 64 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(k)) {
      return k.toLowerCase();
    }
    if (k.toLowerCase().startsWith('npub1')) {
      try {
        return NostrCrypto.decodeNpub(k).toLowerCase();
      } catch (_) {}
    }
    return null;
  }

  // ── Keep data (this device is a home for these accounts) ───────────────────
  //
  // Every device is its own NOSTR relay and Blossom server. "Keep data" is how a
  // user says THIS account's things live here: their posts are mirrored into the
  // store we serve to other peers, and their media is PINNED in the archive, so
  // the storage sweep can never evict it however tight the quota gets.
  //
  // It is deliberately separate from following. You follow someone to read them;
  // you keep their data to host it. Usually the same people — but a user who
  // wants to be the archive for an account they don't follow can, and someone
  // who follows two hundred accounts is not signing up to store all of them.
  final Set<String> _keepData = {};
  bool _keepDataLoaded = false;

  Set<String> get keepDataPubkeys {
    if (!_keepDataLoaded) {
      _keepDataLoaded = true;
      final p = PreferencesService.instanceSync;
      if (p != null) _keepData.addAll(p.keepDataPubkeys);
    }
    return _keepData;
  }

  bool isKeepData(String pubHex) =>
      keepDataPubkeys.contains(pubHex.toLowerCase());

  void setKeepData(String pubHex, bool keep) {
    final k = pubHex.toLowerCase();
    if (k.length != 64) return;
    keepDataPubkeys; // ensure loaded
    if (keep) {
      if (!_keepData.add(k)) return;
    } else {
      if (!_keepData.remove(k)) return;
    }
    PreferencesService.instanceSync?.keepDataPubkeys = _keepData.toList();
    // Their posts must start (or stop) being mirrored into the store we serve,
    // and the spam gate must stop vetting someone we are deliberately hosting.
    startFollowsMirror();
    pushTrustedAuthors();
    LogService.instance.add(
      'social: keep-data ${keep ? 'on' : 'off'} for ${k.substring(0, 12)}',
    );
  }

  /// Everyone whose posts we mirror and serve: people we follow, plus the
  /// accounts the user explicitly keeps.
  Set<String> get _mirroredAuthors => {..._follows.asSet, ...keepDataPubkeys};

  // ── The follows mirror ─────────────────────────────────────────────────────
  //
  // Keep what the people we follow post, and SERVE it to other peers.
  //
  // The two stores are easy to confuse, and the difference is the whole reason
  // this exists: the NOSTR hub isolate writes `nostr_feed.zx` (its own
  // scratch cache of the public firehose), while RelayNode — the thing that
  // answers other Reticulum peers' REQs — serves `_relayStore`
  // (`social.zx`). Nothing ever copied between them, so a followed
  // author's posts lived only in a cache we never served and would happily
  // evict. This subscription is the copy.
  //
  // Once an event is in _relayStore, RelayNode serves it with no further work —
  // that is the entire "be a mini-relay for the people you follow" feature.

  String? _mirrorSub;
  String _mirrorKey = '';
  Timer? _mirrorTimer;

  /// (Re)arm the mirror for the current follow set. Idempotent; called on every
  /// follow/unfollow and once the hub comes up.
  void startFollowsMirror() {
    final hub = _nostrHub;
    if (hub == null || _relayStore == null) return;
    final follows = _mirroredAuthors.toList()..sort();
    final key = follows.join(',');
    if (key == _mirrorKey && (_mirrorSub != null || follows.isEmpty)) return;
    _mirrorKey = key;

    // Close the old one FIRST. A leaked NOSTR subscription keeps re-querying the
    // relays and paying a signature verify on every event it pulls, forever —
    // see docs/performance.md §3.5 (the discoF leak) and the engine-dispose fix
    // in wapp_engine.dart. Never let one dangle.
    final stale = _mirrorSub;
    if (stale != null) hub.unsubscribe(stale);
    _mirrorSub = null;

    if (follows.isEmpty) {
      _mirrorTimer?.cancel();
      _mirrorTimer = null;
      return;
    }

    // Kinds 0 (profile), 1 (notes), 3 (their contact list) — and deliberately
    // NOT 6/7. Persisting the reaction firehose is an unbatched INSERT per
    // inbound like, for rows nobody reads, and it pegged a core once already
    // (docs/performance.md §3.2). Likes/replies come from the engine's in-memory
    // tallies instead.
    _mirrorSub = nostrSubscribe(
      jsonEncode({
        'kinds': [0, 1, 3],
        'authors': follows,
        'limit': 500,
      }),
    );

    _mirrorTimer ??= Timer.periodic(
      const Duration(seconds: 10),
      (_) => _drainFollowsMirror(),
    );
  }

  void _drainFollowsMirror() {
    final sub = _mirrorSub;
    final store = _relayStore;
    final hub = _nostrHub;
    if (sub == null || store == null || hub == null) return;

    final raws = hub.drainEvents(sub, max: 100);
    if (raws.isEmpty) return; // cheap no-op — the common case

    final started = DateTime.now();
    final batch = <NostrEvent>[];
    var dropped = 0;
    for (final j in raws) {
      try {
        final ev = NostrEvent.fromJson(j);
        final tier = tierOf(
          ev.pubkey,
          selfPubHex: selfPubHex,
          followsHex: _mirroredAuthors,
        );
        // The subscription is by author, but a relay can send us anything.
        if (tier == Tier.stranger) {
          dropped++;
          continue;
        }
        batch.add(ev);
      } catch (_) {
        dropped++;
      }
    }
    if (batch.isEmpty) return;

    try {
      // putAllVerified, NOT put: these events were already verified inside the
      // nostr-engine isolate. put() re-checks the Schnorr signature, and this
      // store lives on the MAIN isolate — re-verifying a followed author's whole
      // history here would put secp256k1 back on the UI thread, which is the
      // pattern that froze the app for hours (docs/performance.md §3.1).
      // One transaction, so a batch of 100 is one fsync, not 100.
      final stored = store.putAllVerified(batch, tier: Tier.followed.index);
      // The core keeps followed authors' posts in its own event store (above)
      // and nowhere else. It also used to write a copy into the Social wapp's
      // private database (social_following), which nothing has read
      // since the Following tab became a filter over the main archive: a core
      // service writing a wapp's files, for no reader (audit 2026-11-04).
      final ms = DateTime.now().difference(started).inMilliseconds;
      if (stored > 0 || dropped > 0) {
        LogService.instance.add(
          'perf: hero mirror stored=$stored dropped=$dropped ms=$ms',
        );
      }
    } catch (e) {
      LogService.instance.add('RNS/relay: follows mirror failed: $e');
    }
  }

  /// True if [pubHex] (64-char hex) is followed.
  bool isFollowedPubkey(String pubHex) => _follows.contains(pubHex);

  /// The current host quota built from user settings (whole-node ceiling,
  /// strangers' slice + note cap + retention). Used by the relay/archive tiering.
  HostQuota hostQuota() {
    final p = PreferencesService.instanceSync;
    // 10 GB, not 100: at 100 the eviction planner ran hourly and never evicted
    // anything, which made the whole quota decorative. Text is never in the
    // evictable inventory (planEviction is fed hostedInventory(), which is blobs
    // only), so this bounds MEDIA — followed people's notes are kept whatever
    // happens to their pictures.
    final ceilingGb = p?.hostCeilingGb ?? 10;
    final sliceGb = p?.hostStrangerSliceGb ?? 2;
    final notes = p?.hostStrangerNotesPerMonth ?? 1000;
    final days = p?.hostStrangerRetentionDays ?? 1825;
    return HostQuota(
      ceilingBytes: ceilingGb * (1 << 30),
      strangerSliceBytes: sliceGb * (1 << 30),
      strangerNotesPerMonth: notes,
      strangerRetentionMs: days * 24 * 60 * 60 * 1000,
    );
  }

  /// The NOSTR engine proxy (relays + verification live on its own isolate).
  /// Exposed for the keep queue, which must never verify a signature on main.
  NostrClient? get nostrHub => _nostrHub;

  /// On a connection somebody is paying for by the megabyte. Discretionary
  /// prefetching (a kept note's pictures) waits for a network that is not.
  bool get onMeteredNetwork =>
      CapacityGovernor.instance.lastProfile?.capacity == kCapCellular;

  /// Whether this node should HOST for others right now: master switch on, and
  /// (if capacity-gated) only when the device is an unlimited provider (charging
  /// on Wi-Fi/Ethernet). Drives serve-mode + relay-role advertisement.
  bool get hostingActive {
    final p = PreferencesService.instanceSync;
    if (!(p?.hostEnabled ?? true)) return false;
    if (!(p?.hostCapacityGated ?? true)) return true;
    return CapacityGovernor.instance.lastProfile?.unlimited ?? false;
  }

  /// Re-apply hosting settings live (call after the Settings switch changes):
  /// flip serve on/off and create or drop the advertised relay role.
  void applyHostingSettings() {
    if (_relay == null) return;
    final enabled = PreferencesService.instanceSync?.hostEnabled ?? true;
    _relay!.serve = enabled; // responder on unless hosting is fully disabled

    // An existing role manager must learn the new decision too, and RE-ANNOUNCE
    // it: a device that changed its mind and never told the network has not
    // changed its mind as far as the network is concerned.
    final role = _relayRole;
    if (role != null) {
      final want = PreferencesService.instanceSync?.archiverVolunteer ?? 'auto';
      if (role.volunteer != want) {
        role.volunteer = want;
        final prof = CapacityGovernor.instance.lastProfile;
        if (prof != null) role.applyCapacity(prof);
        _announceRelayDest();
        LogService.instance.add(
          'relay: role re-announced (volunteer=$want, '
          '${role.current.isArchiver ? 'archiver' : 'leaf'})',
        );
      }
    }

    if (enabled && _relayRole == null) {
      _relayRole = RelayRoleManager(
        selfPubkey: selfPubHex,
        uptimeProvider: () => uptimeSeconds,
        // Read fresh on every re-announce, so a LoRa hat plugged in this
        // afternoon (or a move onto Starlink) reaches the network without a
        // restart.
        nodeProfileProvider: NodeProfileService.instance.build,
        onChanged: (_) => _announceRelayDest(),
      );
      _relayRole!.volunteer =
          PreferencesService.instanceSync?.archiverVolunteer ?? 'auto';
      for (final t
          in PreferencesService.instanceSync?.archiverTopics ??
              const <String>[]) {
        _relayRole!.interests.addTopic(t);
      }
      final prof = CapacityGovernor.instance.lastProfile;
      if (prof != null) _relayRole!.applyCapacity(prof);
      _announceRelayDest();
    } else if (!enabled) {
      _relayRole = null;
    }
  }

  /// The active profile's private key (hex) for signing folder edits as an admin.
  // ── NOSTR client (transport-abstract relays: wss:// + rns:// + local) ───────

  /// Relay list + live status for the "NOSTR servers" panel.
  List<Map<String, dynamic>> nostrRelays() =>
      _nostrHub?.relaysJson() ?? const [];

  /// Add/remove a relay by URI (`wss://…`, `rns://<idhash>`, `local`).
  bool nostrRelayAdd(String uri) => _nostrHub?.addRelay(uri) ?? false;
  bool nostrRelayRemove(String uri) => _nostrHub?.removeRelay(uri) ?? false;

  /// Turn a relay off without forgetting it (and back on).
  void nostrRelayEnable(String uri, bool on) =>
      _nostrHub?.setRelayEnabled(uri, on);

  // ── Blossom servers (the media tier of the internet side) ────────────────
  //
  // Images in the feed are fetched by sha256 from these; anything you share
  // goes UP to them. It used to be a hard-coded list in the transfer code, so
  // nobody could see which servers their media was going to, let alone choose.
  List<String> blossomServers() => List.of(BlossomServer.publicServers);

  void blossomSet(List<String> servers) {
    BlossomServer.publicServers = servers
        .where((s) => s.trim().isNotEmpty)
        .toList();
    PreferencesService.instanceSync?.blossomServers =
        BlossomServer.publicServers;
  }

  /// Restore the user's Blossom list at boot (empty = the shipped defaults).
  void blossomLoad() {
    final saved = PreferencesService.instanceSync?.blossomServers ?? const [];
    if (saved.isNotEmpty) BlossomServer.publicServers = List.of(saved);
  }

  bool blossomAdd(String uri) {
    var u = uri.trim();
    if (u.isEmpty) return false;
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = 'https://$u';
    }
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    if (BlossomServer.publicServers.contains(u)) return false;
    blossomSet([...BlossomServer.publicServers, u]);
    return true;
  }

  bool blossomRemove(String uri) {
    final next = BlossomServer.publicServers.where((s) => s != uri).toList();
    if (next.length == BlossomServer.publicServers.length) return false;
    blossomSet(next);
    return true;
  }

  /// Open a subscription from a NIP-01 filter (JSON object or array). Returns a
  /// subId the caller drains with [nostrDrain].
  String? nostrSubscribe(String filtersJson) {
    final hub = _nostrHub;
    if (hub == null) return null;
    try {
      final j = jsonDecode(filtersJson);
      final filters = <NostrFilter>[];
      if (j is List) {
        for (final f in j) {
          if (f is Map) {
            filters.add(NostrFilter.fromJson(f.cast<String, dynamic>()));
          }
        }
      } else if (j is Map) {
        filters.add(NostrFilter.fromJson(j.cast<String, dynamic>()));
      }
      if (filters.isEmpty) return null;
      return hub.subscribe(filters);
    } catch (_) {
      return null;
    }
  }

  /// Pop buffered events for a subscription (JSON list, oldest first).
  int _drained = 0;
  int _drainLogAt = 0;
  final Map<String, int> _drainAsks = {};
  List<Map<String, dynamic>> nostrDrain(String subId, {int max = 50}) {
    final evs = _nostrHub?.drainEvents(subId, max: max) ?? const [];
    _drained += evs.length;
    _drainAsks[subId] = (_drainAsks[subId] ?? 0) + evs.length;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _drainLogAt > 30000) {
      _drainLogAt = now;
      LogService.instance.add(
        'wapp drained: $_drained total; '
        'by sub ${_drainAsks.entries.map((e) => '${e.key}:${e.value}').join(' ')}',
      );
      _drained = 0;
      _drainAsks.clear();
    }
    return evs;
  }

  /// Discovery feed: a subId that only yields kind-1 posts which have gathered
  /// >2 reactions. This is a POPULAR feed, not a fresh one — by construction it
  /// cannot surface a post until that post is old enough to have collected
  /// likes. Rank with it (the launcher hero's cold start); never use it as an
  /// "All" tab, which is what made All show hour-old posts.
  String? nostrDiscovery() => _nostrHub?.subscribeDiscovery(minLikes: 3);

  /// The live firehose: kind-1 as the relays push it, sub-second, passed through
  /// the quality gate (feed_quality.dart) so obvious spam never surfaces. This
  /// is what a feed of strangers is *for* — finding people worth following.
  ///
  /// Also pushes the trust context the gate needs: our own key and everyone we
  /// follow bypass it entirely.
  String? nostrFirehose() {
    final hub = _nostrHub;
    if (hub == null) return null;
    pushTrustedAuthors();
    final id = hub.subscribeFirehose();
    LogService.instance.add('firehose subscribe -> $id');
    return id;
  }

  /// Only our own key bypasses public curation. Direct follows have their own
  /// complete subscription and database; trusting them here duplicated their
  /// notes into the curated archive and made All/Following indistinguishable.
  void pushTrustedAuthors() {
    final me = selfPubHex;
    _nostrHub?.setTrustedAuthors({if (me != null) me});
  }

  /// Pull-to-refresh: hand the feed the best N ranked posts, right now. The
  /// user asked for more; the curator's ten-second trickle is not an answer.
  Future<int> nostrRefreshBurst({int n = 100}) =>
      _nostrHub?.refreshBurst(n: n) ?? Future<int>.value(0);

  int _lastResumeMs = 0;

  /// The user is looking NOW (feed opened, pull-to-refresh, app resumed).
  ///
  /// Android freezes a backgrounded app's sockets: they sit "connected",
  /// deliver nothing, and error out together on the next keepalive — which is
  /// why the feed was minutes old at the moment it was opened. This reconnects
  /// any zombie socket immediately and re-asks the firehose once, bounded by
  /// the `since` watermark. Throttled, so calling it from a build is safe.
  void nostrResume() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastResumeMs < 20000) return;
    _lastResumeMs = now;
    _nostrHub?.resumeNetwork();
  }

  void _nostrBackgroundTick() {
    _nostrHub?.backgroundTick(DateTime.now().millisecondsSinceEpoch);
  }

  /// Authors the user muted — the wapp owns the list and pushes it on change.
  void nostrSetMuted(Iterable<String> pubkeys) =>
      _nostrHub?.setMutedAuthors(pubkeys);

  /// Hand the mute set to the feed gate in the engine isolate. The gate matches
  /// on the 12-char author key, so a muted account's posts are rejected before
  /// they are stored — not merely hidden once they are.
  void _pushMutedToEngine() => _nostrHub?.setMutedAuthors(_mutedCalls);

  /// What the firehose gate kept, held and dropped, by reason.
  Map<String, int> get nostrFirehoseStats =>
      _nostrHub?.drainFirehoseStatsForLog() ?? const {};

  /// Track engagement (likes/replies) for the given post ids (event ids on
  /// screen). The feed calls this as posts scroll into view.
  void nostrTrackStats(List<String> ids) => _nostrHub?.trackStats(ids);

  /// Profile (kind-0 metadata) for an author pubkey: {name, pic, about, nip05,
  /// website, lud16, banner, npub}. Parsed by the engine; empty until it arrives
  /// (this call also triggers the fetch).
  /// Transport-engine load: the inbound announce rate it is chewing through,
  /// the size of the path table, and whether it has shed relaying (passive).
  /// Parse/dedup/path/rebroadcast all happen BEFORE any signature check, so
  /// the crypto counters say nothing about this — it needs its own numbers.
  double get announceRatePerSec => _transport?.announceRatePerSec ?? 0;
  int get pathCount => _transport?.pathCount ?? 0;
  /// Completes when the transport holds a path to [destHash] that satisfies
  /// [until] (any path when null), false after [within]: what every "request
  /// a path, then wait" waits on, instead of looking again on a clock
  /// (RnsTransportClient.awaitPath, docs/performance.md 8.31).
  Future<bool> _awaitPathFor(Uint8List destHash, Duration within,
          {bool Function(RnsPathEntry e)? until}) =>
      _transport?.awaitPath(destHash, within, until: until) ??
      Future.value(false);

  bool get passive => _transport?.passive ?? false;
  // Announces the transport isolate dropped for want of a verify token, by
  // class. `priVerifyBudgetShed` climbing means our own overlay traffic (an
  // XPRS 1:1 rides an `xprs/wapp` announce) is being shed — the bug this build
  // fixes; it should stay flat now that priority has its own verify budget.
  int get verifyBudgetShed => _transport?.verifyBudgetShed ?? 0;
  int get priVerifyBudgetShed => _transport?.priVerifyBudgetShed ?? 0;

  /// Inbound relay-event rates from the NOSTR engine isolate (seen / stored /
  /// reactions / dropped since its last push). The public-relay firehose is
  /// that isolate's entire workload, so this is how its CPU gets attributed.
  Map<String, int> get nostrEventStats => _nostrHub?.eventStats ?? const {};

  Map<String, String> nostrProfile(String pubHex) =>
      _nostrHub?.profile(pubHex) ?? const {};

  /// Resolve a profile by the 12-char pubkey prefix (a post's `from`), from the
  /// engine's PERSISTENT store — so authors resolve even when they're not in the
  /// live feed (Saved tab, old threads). {} if unknown.
  Map<String, String> nostrProfileByShort12(String short12) =>
      _nostrHub?.profileByShort12(short12) ?? const {};

  /// Decode an `npub1…` to its 64-char hex pubkey (null on failure).
  String? nostrHexFromNpub(String npub) {
    try {
      return NostrCrypto.decodeNpub(npub.trim());
    } catch (_) {
      return null;
    }
  }

  /// Resolve a `npub1…` / `nprofile1…` mention to its display name (fetching the
  /// referenced profile if unknown). Returns null until the name is known.
  String? nostrMentionName(String token) {
    final hex = NostrNip19.decode(token.trim())?.pubkeyHex;
    if (hex == null || hex.length != 64) return null;
    // profile() also tracks it, so an unknown mentioned account is fetched.
    final name = _nostrHub?.profile(hex)['name'];
    if (name != null && name.isNotEmpty) return name;
    // Fall back to the persistent-store index (author seen before).
    final byIdx = _nostrHub?.profileByShort12(hex.substring(0, 12))['name'];
    return (byIdx != null && byIdx.isNotEmpty) ? byIdx : null;
  }

  /// (likes, replies, likedByMe) for a post id — 0/0/false until stats arrive.
  ({int likes, int replies, bool mine}) nostrStats(String id) {
    final s = _nostrHub?.statsOf(id, selfPubHex);
    if (s == null) return (likes: 0, replies: 0, mine: false);
    return (likes: s.$1, replies: s.$2, mine: s.$3);
  }

  /// Replies to [postId]: [{id, pubkey, content, ts}] — from the engine cache
  /// (the call also refreshes it).
  List<Map<String, dynamic>> nostrReplies(String postId) {
    final hub = _nostrHub;
    if (hub == null) return const [];
    return [
      for (final e in hub.replies(postId))
        {
          'id': e['id'] ?? '',
          'pubkey': e['pubkey'] ?? '',
          'content': e['content'] ?? '',
          'ts': e['ts'] ?? 0,
        },
    ];
  }

  /// Reply to [parentId]: publish a kind-1 note tagged `e` = parent. Returns id.
  Future<String?> nostrReply(String parentId, String text) async {
    final id = await nostrPost(1, text, [
      ['e', parentId, '', 'reply'],
    ]);
    // A reply with no conversation above it is worthless in ten years, so a
    // reply keeps the parent AND the thread it hangs from.
    KeepService.instance.keep(Touch.reply, parentId);
    return id;
  }

  /// Keep a note the user explicitly saved. The honest form of the same act as
  /// a like — and the one a user reaches for when they mean "I want this later".
  void nostrBookmark(String eventId, {String authorHex = ''}) =>
      KeepService.instance.keep(Touch.bookmark, eventId, authorHex: authorHex);

  /// How many touched notes are still being fetched/archived (UI + /api/status).
  int get keepPending => KeepService.instance.pendingCount;

  /// Like a post: publish a kind-7 '+' reaction referencing [eventId] by
  /// [authorHex], signed with the profile key. SYNCHRONOUS so the optimistic
  /// like is recorded before the wapp's immediate stats-refresh reads it (an
  /// async body would run after and the like would appear to do nothing).
  void nostrReact(String eventId, String authorHex) {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    // pub+priv is enough to sign + serve the like over Reticulum; the wss hub is
    // optional (see nostrVote/nostrPost — gating on it dropped the reaction).
    if (pub == null || priv == null) {
      LogService.instance.add(
        'NOSTR: react DROPPED — pub=${pub != null} priv=${priv != null}',
      );
      return;
    }
    if (eventId.isEmpty) {
      LogService.instance.add('NOSTR: react DROPPED — empty event id');
      return;
    }
    LogService.instance.add(
      'NOSTR: react + on '
      '${eventId.substring(0, eventId.length < 8 ? eventId.length : 8)}',
    );
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.reaction,
      tags: [
        ['e', eventId],
        if (authorHex.isNotEmpty) ['p', authorHex],
        // Reticulum-native marker — the like fans out to peer archivers.
        const ['z', 'rns'],
      ],
      // A heart, not "+". NIP-25 reads "+" as an upvote, and the post card now
      // has a real upvote next to the like — publishing "+" for both lit the
      // heart and the thumb for one single reaction.
      content: '❤️',
    );
    try {
      ev.sign(priv);
    } catch (_) {
      return;
    }
    // Reticulum first (local store + fan-out to peer archivers), wss best-effort.
    // ignore: discarded_futures
    relayPublish(ev.toJson());
    final hub = _nostrHub;
    if (hub != null) {
      hub.recordReaction(eventId, pub); // optimistic, synchronous
      // ignore: discarded_futures
      hub.publish(ev);
    }
    KeepService.instance.keep(Touch.react, eventId, authorHex: authorHex);
  }

  /// NOSTR lanes a host holds open for a while (a page's wss subscription),
  /// used by [react] after Reticulum. The host adds its lane when it opens one
  /// and removes it when it closes; the core decides the order.
  final Set<Future<void> Function(NostrEvent ev)> _nostrLanes = {};
  void addNostrLane(Future<void> Function(NostrEvent ev) lane) =>
      _nostrLanes.add(lane);
  void removeNostrLane(Future<void> Function(NostrEvent ev) lane) =>
      _nostrLanes.remove(lane);

  /// Like a post: sign the reaction and send it. The lanes are the core's to
  /// choose, in this order: Reticulum first (the local store, then the peer
  /// indexers) so the like reaches the author over the mesh, then every NOSTR
  /// lane a host holds open, best-effort. A screen used to make this choice
  /// itself (audit 2026-11-04).
  Future<void> react(String eventId, String authorHex) async {
    final ev = buildSignedReaction(eventId, authorHex);
    if (ev == null) return;
    unawaited(relayPublish(ev.toJson()));
    for (final lane in List.of(_nostrLanes)) {
      unawaited(lane(ev).catchError((_) {}));
    }
  }

  /// Build a signed kind-7 reaction so the MAIN isolate can publish it (the
  /// engine's sockets freeze and cannot be trusted to actually send). Returns
  /// null if we have no key to sign with.
  NostrEvent? buildSignedReaction(String eventId, String authorHex) {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    if (pub == null || priv == null || eventId.isEmpty) return null;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.reaction,
      tags: [
        ['e', eventId],
        if (authorHex.isNotEmpty) ['p', authorHex],
        // Reticulum-native marker so the like rides the Nomadnet content plane
        // (relayPublish → store + fan-out to peer archivers), reaching the post's
        // author over the mesh — not just wss.
        const ['z', 'rns'],
      ],
      content: '❤️',
    );
    try {
      ev.sign(priv);
    } catch (_) {
      return null;
    }
    return ev;
  }

  // ── Notifications: what other people did to MY posts ────────────────────
  //
  // NOSTR carries this for free: every reaction, reply and repost p-tags the
  // author it is about. One subscription on `#p = me` is the whole inbox.

  String? _notifSub;
  bool _notifReady = false;
  Timer? _notifTimer;
  final Set<String> _notifAnnounced = {};

  /// The newest event we have ever raised a card for, and the last time the user
  /// looked at the panel. BOTH persisted — see PreferencesService. Held in RAM,
  /// they were the bug: the standing `#p = me` subscription is answered out of
  /// the zx store, so every restart replayed the stored notifications and every replay
  /// popped again.
  int _notifAnnouncedMs = -1; // -1 = not loaded yet
  int _notifSeenMs = -1;

  int get _announcedMs {
    if (_notifAnnouncedMs < 0) {
      _notifAnnouncedMs =
          PreferencesService.instanceSync?.notifAnnouncedMs ?? 0;
    }
    return _notifAnnouncedMs;
  }

  int get _seenMs {
    if (_notifSeenMs < 0) {
      _notifSeenMs = PreferencesService.instanceSync?.notifSeenMs ?? 0;
    }
    return _notifSeenMs;
  }

  /// Newest first, READ FROM THE LOCAL STORE.
  ///
  /// Everything anyone does to my posts is kept here at tier `self` (see the
  /// hub), so this answers with the relays unreachable and after a restart —
  /// which is the point of an off-grid app. The standing subscription only
  /// keeps the store fed; it is not where the list comes from.
  List<Map<String, dynamic>> nostrNotifications() {
    _pumpNotifications();
    return _nostrHub?.notifications ?? const [];
  }

  /// Drain the standing subscription and announce whatever is genuinely NEW.
  ///
  /// Runs on a timer, not on a render. The LIST the panel shows is the store's,
  /// so nothing is lost when the app dies; this drain exists only to decide what
  /// deserves a card.
  ///
  /// "New" means: newer than the newest thing we have ever announced. That single
  /// comparison is what makes an announce happen ONCE, EVER — the subscription is
  /// answered out of the zx store, so every start re-injects the whole stored backlog
  /// into this drain, and an id set that dies with the process could never tell a
  /// new reaction from a replay of a week-old one.
  void _pumpNotifications() {
    final hub = _nostrHub;
    final me = selfPubHex;
    if (hub == null || me == null) return;
    if (!_notifReady) {
      _notifReady = true;
      hub.setSelfPubkey(me); // the store keeps MY corner of the network
      _notifSub ??= hub.subscribe([
        NostrFilter(
          kinds: const [1, 6, 7],
          tags: {
            'p': [me],
          },
          limit: 100,
        ),
      ]);
    }
    final sub = _notifSub;
    if (sub == null) return;

    final was = _announcedMs;
    var newest = was;

    // First run ever: adopt the backlog silently. A fresh install must not fire
    // a hundred cards for things that happened before it existed.
    final firstRun = was == 0;

    for (final e in hub.drainEvents(sub, max: 60)) {
      final id = (e['id'] ?? '').toString();
      if ((e['pubkey'] ?? '').toString() == me) continue;
      final ms = ((e['created_at'] as num?)?.toInt() ?? 0) * 1000;
      if (ms > newest) newest = ms;
      if (firstRun || ms <= was) continue; // a replay, or the initial backlog
      if (!_notifAnnounced.add(id)) continue; // cheap in-session guard
      _announceNotification(e);
    }

    if (newest > was) {
      _notifAnnouncedMs = newest;
      PreferencesService.instanceSync?.notifAnnouncedMs = newest;
    }
    // Bounded, but NEVER cleared wholesale: dropping the guard used to let
    // everything announce again. The high-water mark is the real defence, so
    // this only has to stay small.
    if (_notifAnnounced.length > 500) {
      _notifAnnounced.remove(_notifAnnounced.first);
    }
  }

  /// Also raise it on the launcher's bell — a reaction the user never learns
  /// about might as well not have happened. Same event, two places: the wapp's
  /// own panel and the host's notification list.
  /// Raise a notification for an interaction that reached us over RETICULUM (a
  /// kind-7 like / kind-6 repost / kind-1 reply that p-tags us), so
  /// notifications work on the mesh and don't depend on a wss relay. Deduped
  /// against the wss path by the shared [_notifAnnounced] guard (same event id).
  void maybeNotifyInbound(Map<String, dynamic> e) {
    final me = selfPubHex?.toLowerCase();
    if (me == null) return;
    final kind = (e['kind'] as num?)?.toInt() ?? 0;
    if (kind != 1 && kind != 6 && kind != 7) return;
    if ((e['pubkey'] ?? '').toString().toLowerCase() == me) return; // ours
    // Must p-tag us (an interaction directed at our posts/us).
    final tags = e['tags'];
    var forMe = false;
    if (tags is List) {
      for (final t in tags) {
        if (t is List &&
            t.length >= 2 &&
            t[0] == 'p' &&
            '${t[1]}'.toLowerCase() == me) {
          forMe = true;
          break;
        }
      }
    }
    if (!forMe) return;
    final id = (e['id'] ?? '').toString();
    if (id.isEmpty || !_notifAnnounced.add(id)) return; // already announced
    if (_notifAnnounced.length > 500) {
      _notifAnnounced.remove(_notifAnnounced.first);
    }
    _announceNotification(e);
  }

  void _announceNotification(Map<String, dynamic> e) {
    final kind = (e['kind'] as num?)?.toInt() ?? 0;
    final content = (e['content'] ?? '').toString().trim();
    final pubkey = (e['pubkey'] ?? '').toString();
    final short = pubkey.length >= 12 ? pubkey.substring(0, 12) : pubkey;
    final prof = nostrProfileByShort12(short);
    // Name resolution, best first: kind-0 nickname → a real callsign (observed or
    // derived from the key) → the 12-char key only as a last resort. Showing a
    // hex prefix in a notification was the "weird name" the user saw.
    final cs = pubkey.length == 64 ? callsignForHex(pubkey) : '';
    final who = (prof['name'] ?? '').isNotEmpty
        ? prof['name']!
        : (cs.isNotEmpty ? cs : short);
    final what = switch (kind) {
      7 =>
        content == '-'
            ? 'downvoted your post'
            : content == '+'
            ? 'upvoted your post'
            : 'liked your post',
      6 => 'reposted your post',
      _ => 'replied to you',
    };
    LogService.instance.add('NOSTR: notify $who $what (${e['id']})');
    CoreHost.notify(
      XprsNotification(
        level: NotificationLevel.info,
        title: '$who $what',
        body: kind == 1 && content.isNotEmpty ? content : null,
        // What it is about, not which wapp shows it: the host routes
        // core:nostr to the wapp that handles NOSTR (lib/boot).
        source: 'core:nostr',
        scope: NotificationScope.app,
        // The event id IS the identity of this notification. With it, the store
        // can collapse a repeat into the same row instead of minting a new one
        // and lighting the bell again.
        tag: 'nostr:${(e['id'] ?? '').toString()}',
      ),
    );
  }

  /// One event by id — from the store if we hold it, else asked of the relays
  /// (null now, there on a later call). Used to open the post a notification is
  /// about even when this device never saw it in its own feed.
  Map<String, dynamic>? nostrEventById(String id) => _nostrHub?.eventById(id);

  /// How many notifications arrived since the panel was last opened.
  ///
  /// A pure READ: it does not drain the subscription and cannot announce
  /// anything. It used to call nostrNotifications(), so merely rendering a badge
  /// could raise a card — a counter must never be able to CAUSE the thing it
  /// counts.
  int nostrNotificationsUnread() {
    final all = _nostrHub?.notifications ?? const [];
    final seen = _seenMs;
    var n = 0;
    for (final e in all) {
      final ts = ((e['created_at'] as num?)?.toInt() ?? 0) * 1000;
      if (ts > seen) n++;
    }
    return n;
  }

  /// The user has looked at them — by ANY route into the panel. Persisted, so a
  /// restart does not re-light a badge the user already cleared.
  void nostrNotificationsMarkRead() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _notifSeenMs = now;
    PreferencesService.instanceSync?.notifSeenMs = now;
  }

  /// (upvotes, downvotes, myVote ∈ {-1,0,1}) for a post.
  ({int up, int down, int mine}) nostrVotes(String id) {
    final v = _nostrHub?.votesOf(id) ?? (0, 0, 0);
    return (up: v.$1, down: v.$2, mine: v.$3);
  }

  /// Up/down vote a note. NIP-25: the verdict is the reaction's CONTENT — "+"
  /// is an upvote, "-" a downvote — so any NOSTR client reads it correctly and
  /// a downvote is not a like.
  void nostrVote(String eventId, String authorHex, int vote) {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    // Only pub+priv are required to sign + serve the vote over Reticulum; the
    // wss engine hub is OPTIONAL (null in the main-isolate architecture). Gating
    // the whole vote on it silently dropped every reaction — the same bug fixed
    // in nostrPost.
    if (pub == null || priv == null || eventId.isEmpty) {
      LogService.instance.add(
        'NOSTR: vote DROPPED — pub=${pub != null} priv=${priv != null}',
      );
      return;
    }
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.reaction,
      tags: [
        ['e', eventId],
        if (authorHex.isNotEmpty) ['p', authorHex],
        // Reticulum-native marker: the vote fans out to peer archivers and
        // reaches the post author over the mesh (see relayPublish below).
        const ['z', 'rns'],
      ],
      content: vote < 0 ? '-' : '+',
    );
    try {
      ev.sign(priv);
    } catch (_) {
      return;
    }
    // Serve it over Reticulum FIRST (local store + fan-out to peer archivers),
    // then the wss engine best-effort.
    // ignore: discarded_futures
    relayPublish(ev.toJson());
    final hub = _nostrHub;
    if (hub != null) {
      hub.recordVote(eventId, pub, vote); // optimistic, synchronous
      // ignore: discarded_futures
      hub.publish(ev);
    }
    // To touch it is to keep it: the note I voted on is now MINE to hold, and
    // it is served from this device over Reticulum whether or not the relay it
    // came from is still alive tomorrow (docs/NOSTR.md, the touch rule).
    KeepService.instance.keep(Touch.react, eventId, authorHex: authorHex);
    LogService.instance.add(
      'NOSTR: vote ${vote < 0 ? '-' : '+'} on '
      '${eventId.substring(0, eventId.length < 8 ? eventId.length : 8)} (relayPublish)',
    );
  }

  /// Repost a note (NIP-18 kind-6 "retweet"): publish a signed kind-6 that
  /// e-tags [eventId] (and p-tags [authorHex] when it's a full pubkey), so the
  /// repost is visible on any NOSTR client.
  void nostrRepost(String eventId, String authorHex) {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    if (pub == null || priv == null) return;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: 6,
      tags: [
        ['e', eventId],
        if (authorHex.length == 64) ['p', authorHex],
        // Reticulum-native marker so the repost fans out over the mesh.
        const ['z', 'rns'],
      ],
      content: '',
    );
    try {
      ev.sign(priv);
    } catch (_) {
      return;
    }
    // Reticulum first (store + fan-out to peer archivers), wss best-effort.
    // ignore: discarded_futures
    relayPublish(ev.toJson());
    final hub = _nostrHub;
    // ignore: discarded_futures
    if (hub != null) hub.publish(ev);
    // You put your name on it; you keep it.
    KeepService.instance.keep(Touch.repost, eventId, authorHex: authorHex);
  }

  void nostrUnsubscribe(String subId) => _nostrHub?.unsubscribe(subId);

  /// Build, sign (with the active profile key — nsec never leaves the host) and
  /// publish an event to the local store + every enabled relay. Returns its id.
  Future<String?> nostrPost(
    int kind,
    String content,
    List<List<String>> tags,
  ) async {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    // Only pub+priv are required to sign and serve a post over Reticulum. The
    // wss engine hub is OPTIONAL: in the main-isolate architecture (and whenever
    // the internet relays are unreachable) `_nostrHub` is null, and gating the
    // whole publish on it silently dropped every composed post — so it never
    // reached the relay store and never showed on Nomadnet. Reticulum first,
    // wss best-effort only if a hub exists.
    if (pub == null || priv == null) {
      LogService.instance.add(
        'NOSTR: post DROPPED — pub=${pub != null} priv=${priv != null}',
      );
      return null;
    }
    // Mark our own kind-1 publications (notes + replies) reticulum-native so the
    // Nomadnet feed can filter them in and the internet firehose out — see the
    // matching tag in publishNote. Only for kind-1; reactions/follows/etc. are
    // never surfaced in Nomadnet.
    final outTags = (kind == 1 && !tags.any((t) => t.isNotEmpty && t[0] == 'z'))
        ? [...tags, const ['z', 'rns']]
        : tags;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: kind,
      tags: outTags,
      content: content,
    );
    try {
      ev.sign(priv);
    } catch (e) {
      LogService.instance.add('NOSTR: sign failed: $e');
      return null;
    }
    // FIRST: put it in the Reticulum relay store (self-tier) and replicate it to
    // the reticulum archivers, so the post is served over Reticulum and shows up
    // in other devices' Nomadnet feed. Done first + awaited so an engine publish
    // that throws/stalls (frozen sockets) can never skip it — without this a
    // Social post lived only in the engine's internet store, invisible to the mesh.
    final relayed = await relayPublish(ev.toJson());
    LogService.instance.add(
      'NOSTR: post ${ev.id == null ? "?" : ev.id!.substring(0, 8)} '
      'relayPublish=$relayed',
    );
    // Echo our own note to any live listener (Nomadnet) the moment it is stored.
    if (kind == 1) onSelfNotePublished?.call(ev.toJson());
    // Advertise our authorship so a synced archiver content-pulls our posts from
    // us (self-dedups after the first advertise).
    if (kind == 1) unawaited(publishAuthorProvider(pub));
    // Then the internet relays (wss) via the engine — best-effort, never blocks,
    // and only when a hub exists (it may be null; the reticulum publish above is
    // what makes the post visible to the mesh + Nomadnet regardless).
    final hub = _nostrHub;
    if (hub != null) unawaited(hub.publish(ev));
    return ev.id;
  }

  /// Followed NOSTR pubkeys (hex) — the feed's author set.
  List<String> nostrFollows() {
    _mergeMyFollows();
    return _follows.asSet.toList();
  }

  void nostrFollow(String key) => followPubkey(key);
  void nostrUnfollow(String key) => unfollowPubkey(key);

  int _resolvedFollowSnapshotVersion = -1;

  /// Resolve the exact direct-follow set. The latest kind-3 snapshot and local
  /// follows are authoritative; archive tiers and legacy web-of-trust state are
  /// deliberately excluded because neither proves that the user followed an
  /// author.
  void _mergeMyFollows() {
    final prefs = PreferencesService.instanceSync;
    final hub = _nostrHub;
    final liveLoaded = hub?.myFollowsLoaded ?? false;
    if (liveLoaded && prefs != null) {
      final snapshot =
          hub!
              .myFollows()
              .where((h) => h.length == 64)
              .map((h) => h.toLowerCase())
              .toSet()
              .toList()
            ..sort();
      prefs.followsContactSnapshot = snapshot;
      prefs.followsContactSnapshotLoaded = true;
    }
    final contact = liveLoaded
        ? hub!.myFollows()
        : (prefs?.followsContactSnapshotLoaded ?? false)
        ? prefs!.followsContactSnapshot
        : const <String>[];
    final local = prefs?.followsLocal ?? const <String>[];
    final unfollowed = prefs?.followsUnfollowed ?? const <String>[];
    final desired = resolveDirectFollows(
      contactSnapshot: contact,
      localFollows: local,
      explicitUnfollows: unfollowed,
    );
    if (_follows.replaceAll(desired)) {
      LogService.instance.add(
        'follows: contactList=${contact.length} loaded=$liveLoaded '
        'local=${local.length} unfollowed=${unfollowed.length} '
        '-> ${_follows.asSet.length}',
      );
      pushTrustedAuthors(); // trust follows the follow set, both ways
      refreshFollowedProfiles();
      _pushFollowedCallsigns();
      _followChanges.add(null);
    }
  }

  /// What the follow resolution currently sees. For the log line and the tests —
  /// "Following is empty" must be answerable without guessing.
  Map<String, int> followsDebug() => {
    'contactList': _nostrHub?.myFollows().length ?? -1,
    'contactLoaded': (_nostrHub?.myFollowsLoaded ?? false) ? 1 : 0,
    'local': PreferencesService.instanceSync?.followsLocal.length ?? -1,
    'unfollowed':
        PreferencesService.instanceSync?.followsUnfollowed.length ?? -1,
    'follows': _follows.asSet.length,
  };

  /// My follows as the UI's post-key form: `short12(pubkey).toUpperCase()`, so
  /// the feed's "Following" filter (which matches a post's `from`) resolves.
  Set<String> nostrFollowShort12() {
    _mergeMyFollows();
    return {
      for (final h in _follows.asSet)
        if (h.length >= 12) h.substring(0, 12).toUpperCase(),
    };
  }

  /// Exact full pubkeys used by the Social Following filter.
  Set<String> nostrFollowPubkeys() => nostrFollows().toSet();

  /// Our own x-only pubkey (hex) — the Messages tab filters kind-4 by `#p`=this.
  String? nostrSelfHex() => selfPubHex;

  /// Encrypt (NIP-04, to [recipientHex]) + sign (profile key) + publish a kind-4
  /// DM across every enabled relay. Returns the event id.
  Future<String?> nostrDmSend(String recipient, String text) async {
    final pub = selfPubHex;
    final priv = _profilePrivHex();
    final hub = _nostrHub;
    if (pub == null || priv == null || hub == null || text.isEmpty) return null;
    // Accept an npub or a raw hex pubkey.
    var recipientHex = recipient.trim();
    if (recipientHex.startsWith('npub1')) {
      try {
        recipientHex = NostrCrypto.decodeNpub(recipientHex);
      } catch (_) {
        return null;
      }
    }
    final rpub = _hexToBytes(recipientHex);
    if (rpub == null || rpub.length != 32) return null;
    final content = XprsCrypto.nip04Encrypt(
      _scalarFromHex(priv),
      rpub,
      utf8.encode(text),
    );
    if (content == null) return null;
    final ev = NostrEvent(
      pubkey: pub,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      kind: NostrEventKind.encryptedDirectMessage,
      tags: [
        ['p', recipientHex.toLowerCase()],
      ],
      content: content,
    );
    try {
      ev.sign(priv);
    } catch (e) {
      LogService.instance.add('NOSTR: DM sign failed: $e');
      return null;
    }
    await hub.publish(ev);
    return ev.id;
  }

  /// Decrypt a kind-4 [content] sent by [senderHex] with the profile key
  /// (NIP-04). Returns plaintext, or null if it isn't ours / can't decrypt.
  String? nostrDmDecrypt(String senderHex, String content) {
    final priv = _profilePrivHex();
    if (priv == null) return null;
    final authorX = _hexToBytes(senderHex);
    if (authorX == null || authorX.length != 32) return null;
    final pt = XprsCrypto.nip04Decrypt(_scalarFromHex(priv), authorX, content);
    if (pt == null) return null;
    try {
      return utf8.decode(pt);
    } catch (_) {
      return null;
    }
  }

  /// Feed author set — the people we follow. The wapp subscribes kind-1 from
  /// THIS (empty → the wapp falls back to the reaction-gated discovery feed).
  List<String> nostrWot() {
    final s = nostrFollows();
    return s.length > 500 ? s.take(500).toList() : s;
  }

  /// Authors whose posts are exempt from firehose eviction (people we follow).
  List<String> nostrProtectedAuthors() => _follows.asSet.toList();

  String? _profilePrivHex() {
    final nsec = ProfileService.instance.activeProfile?.nsec;
    if (nsec == null || nsec.isEmpty) return null;
    try {
      return NostrCrypto.decodeNsec(nsec);
    } catch (_) {
      return null;
    }
  }

  // ── Mutable folders (app-facing) ────────────────────────────────────────────

  /// Create a folder; returns its folderId (hex; npub is the shareable address).
  /// The master key is stored locally; initial relay state is published async.
  String? folderCreate(
    String name, {
    String desc = '',
    String shareType = FolderShareType.private,
  }) {
    final f = _folders;
    if (f == null) return null;
    final folderId = f.createKey(name);
    // ignore: discarded_futures
    f.publishInitial(folderId, name: name, desc: desc, shareType: shareType);
    // A collab (synced) folder is one we also consume from our other devices /
    // co-members, so auto-subscribe it for download + re-seed convergence.
    if (FolderShareType.isCollab(shareType)) {
      // ignore: discarded_futures
      setFolderAutoSync(folderId, true);
    }
    // Advertise ourselves as a provider so peers find this folder by its key.
    // ignore: discarded_futures
    _folderRelay?.publish(folderId);
    return folderId;
  }

  /// Normalize a folderId to hex: accepts hex, an `npub1...` address, or an
  /// `ntorrent1...` pointer (docs/torrents.md §11) — whose provider hints are
  /// handed to the DHT so a cold open tries a known holder before walking it.
  String _normFolderId(String id) {
    final s = id.trim();
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(s)) return s.toLowerCase();
    final ref = Ntorrent.decode(s);
    if (ref != null) {
      if (ref.hints.isNotEmpty) _seedSwarmHints(ref.folderId, ref.hints);
      return ref.folderId;
    }
    if (s.startsWith('npub1')) {
      try {
        return NostrCrypto.decodeNpub(s);
      } catch (_) {}
    }
    return s;
  }

  /// Apply an edit to a folder (op JSON: addFile/rmFile/setMeta/link/unlink/
  /// grant/revoke). Fire-and-forget; the browse cache refreshes on next browse.
  void folderEdit(String folderIdOrNpub, Map<String, dynamic> op) {
    final f = _folders;
    if (f == null) return;
    final folderId = _normFolderId(folderIdOrNpub);
    final kind = op['op'];
    Future<bool>? fut;
    switch (kind) {
      case 'addFile':
        fut = f.addFile(
          folderId,
          _normShaHex('${op['x']}'),
          name: op['name'] as String?,
          desc: op['desc'] as String?,
          mime: op['mime'] as String?,
          size: op['size'] is int ? op['size'] as int : null,
        );
        break;
      case 'rmFile':
        fut = f.removeFile(folderId, '${op['x']}');
        break;
      case 'setMeta':
        fut = f.setMeta(
          folderId,
          name: op['name'] as String?,
          desc: op['desc'] as String?,
          tags: op['tags'] as String?,
        );
        break;
      case 'link':
        fut = f.linkFolder(
          folderId,
          _normFolderId('${op['f']}'),
          name: op['name'] as String?,
        );
        break;
      case 'unlink':
        fut = f.unlinkFolder(folderId, _normFolderId('${op['f']}'));
        break;
      case 'grant':
        fut = f.grantAdmin(
          folderId,
          '${op['p']}',
          role: (op['role'] ?? 'contributor').toString(),
        );
        break;
      case 'revoke':
        fut = f.revokeAdmin(folderId, '${op['p']}');
        break;
      default:
        return;
    }
    // Refresh the cache once the edit is on the relay.
    // ignore: discarded_futures
    fut.then((_) => folderRefresh(folderId));
  }

  /// Stop sharing an owned disk folder: unregister its disk source, drop it from
  /// the owned list/registry and clear its caches. The on-disk files are left
  /// untouched (only sharing stops). No-op for folders we don't own.
  void folderRemove(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    _diskMgr?.removeDisk(folderId);
    _folderCache.remove(folderId);
    _localReduceCache.remove(folderId);
    _localReduceCount.remove(folderId);
    _folderRefreshAt.remove(folderId);
  }

  /// Owned folders (we hold the master key): [{folderId, npub, name}].
  List<Map<String, dynamic>> folderList() {
    final f = _folders;
    if (f == null) return const [];
    return [
      for (final k in f.ownedFolders())
        {
          'folderId': k.folderId,
          'npub': k.npub,
          'name': k.name,
          // Disk-backed folders can be opened in the OS file manager to edit.
          'onDisk': _diskMgr?.owns(k.folderId) == true,
        },
    ];
  }

  /// Open an owned disk folder's directory in the OS file manager so the user can
  /// edit its files directly (changes sync on the next re-scan). Returns true if
  /// it's a known disk folder (the open itself runs asynchronously).
  bool folderOpenDir(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    final dir = _diskMgr?.dirOf(folderId);
    if (dir == null || dir.isEmpty) return false;
    unawaited(CoreHost.openFolder(dir));
    return true;
  }

  /// The cached state of a folder (may be empty until the first refresh). Always
  /// kicks off a background refresh so the next call returns fresh data.
  // Throttle network refreshes per folder so the wapp's periodic browse (every
  // few seconds) doesn't fire a relay query each time.
  final Map<String, int> _folderRefreshAt = {};

  Map<String, dynamic> folderBrowse(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    // For folders we own, the local store IS the source of truth — never hit the
    // network. Re-querying the relay re-stored our own ops, which grew the op
    // count, invalidated the reduce cache, forced a re-verify of every signature
    // on the UI isolate and a re-render — that was the scroll lag. For consumed
    // folders, refresh at most every 20s.
    final owned = _diskMgr?.owns(folderId) == true;
    if (!owned) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - (_folderRefreshAt[folderId] ?? 0) > 20000) {
        _folderRefreshAt[folderId] = now;
        folderRefresh(folderId);
      }
    }
    // Reduce the local op-log synchronously (cached by op count) — the real
    // current contents.
    final local = _localFolderStateSync(folderId);
    if (local.files.isNotEmpty ||
        local.links.isNotEmpty ||
        local.name != null ||
        _diskMgr?.owns(folderId) == true) {
      return local.toJson();
    }
    final cached = _folderCache[folderId];
    if (cached == null) return {'folderId': folderId};
    try {
      return jsonDecode(cached) as Map<String, dynamic>;
    } catch (_) {
      return {'folderId': folderId};
    }
  }

  /// Browse ONE directory level of a folder: the immediate subfolders and the
  /// files directly at [path] (which is "" for the root, else ends with '/').
  /// File `name` keeps its full relative path (so a download recreates the tree)
  /// and `base` is the leaf name for display. This keeps the payload — and the
  /// wapp's work — proportional to one level, not the whole folder. Each file
  /// also carries `dl` (times served) for the stats panel.
  Map<String, dynamic> folderBrowseLevel(String folderIdOrNpub, String path) {
    final folderId = _normFolderId(folderIdOrNpub);
    final full = folderBrowse(folderId);
    final files = (full['files'] as List?) ?? const [];
    final pl = path.length;
    final dirs = <String>{};
    final outFiles = <Map<String, dynamic>>[];
    for (final f in files) {
      if (f is! Map) continue;
      final name = (f['name'] as String?) ?? '';
      if (name.isEmpty) continue;
      if (pl > 0 && !name.startsWith(path)) continue;
      final rest = name.substring(pl);
      final slash = rest.indexOf('/');
      if (slash >= 0) {
        dirs.add(rest.substring(0, slash));
      } else {
        final m = Map<String, dynamic>.from(f);
        m['base'] = rest;
        m['dl'] = _serveStats?.countFor((f['x'] as String?) ?? '') ?? 0;
        outFiles.add(m);
      }
    }
    final dirList = dirs.toList()..sort();
    return {
      'folderId': folderId,
      'npub': NostrCrypto.encodeNpub(folderId),
      if (full['name'] != null) 'name': full['name'],
      if (full['owner'] != null) 'owner': full['owner'],
      'owned': _diskMgr?.owns(folderId) == true,
      'path': path,
      'dirs': [
        for (final d in dirList) {'name': d},
      ],
      'files': outFiles,
      if (pl == 0) 'links': full['links'] ?? const [],
    };
  }

  /// Folder info + serve statistics for the info panel: the shareable key, the
  /// file count and total bytes, and how often the folder's files have been
  /// served (all-time + last 24h / 7d / 30d, plus the most-served files).
  Map<String, dynamic> folderStats(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    final full = folderBrowse(folderId);
    final files = (full['files'] as List?) ?? const [];
    final shas = <String>[];
    var totalBytes = 0;
    final nameOf = <String, String>{};
    for (final f in files) {
      if (f is! Map) continue;
      final x = (f['x'] as String?) ?? '';
      if (x.isNotEmpty) {
        shas.add(x);
        final nm = (f['name'] as String?) ?? x;
        nameOf[x] = nm;
      }
      final s = f['size'];
      if (s is int) totalBytes += s;
    }
    final st =
        _serveStats?.forShas(shas, DateTime.now().millisecondsSinceEpoch) ??
        const FolderServeStats();
    return {
      'folderId': folderId,
      'npub': NostrCrypto.encodeNpub(folderId),
      if (full['name'] != null) 'name': full['name'],
      if (full['desc'] != null) 'desc': full['desc'],
      if (full['tags'] != null) 'tags': full['tags'],
      if (full['owner'] != null) 'owner': full['owner'],
      // The listing (mirrored from data/meta.json into the signed op-log), so a
      // client can show and filter a torrent it has not downloaded.
      if (full['title'] != null) 'title': full['title'],
      if (full['cat'] != null) 'cat': full['cat'],
      if (full['adult'] == true) 'adult': true,
      // The listing icon (favicon-style) as a media token, for the row avatar.
      if (folderIconToken(folderId).isNotEmpty) 'icon': folderIconToken(folderId),
      'owned': _diskMgr?.owns(folderId) == true,
      'fileCount': files.length,
      'totalBytes': totalBytes,
      'serves': st.totalServes,
      'last24h': st.last24h,
      'last7d': st.last7d,
      'last30d': st.last30d,
      'activeDays': st.days,
      'top': [
        for (final e in st.top)
          {'name': nameOf[e.key] ?? e.key, 'serves': e.value},
      ],
    };
  }

  /// The last time a folder's contents changed — the newest file timestamp in its
  /// reduced state (0 when unknown). Used to sort listings by "recently updated".
  int _folderUpdatedTs(String folderId) {
    var newest = 0;
    final files = (folderBrowse(folderId)['files'] as List?) ?? const [];
    for (final f in files) {
      if (f is Map && f['ts'] is int) {
        final t = f['ts'] as int;
        if (t > newest) newest = t;
      }
    }
    return newest;
  }

  /// Search the listings this node knows (owned + subscribed) — GENERIC, no
  /// torrent-specific logic. [jsonQuery] = {q, cat, sort}: match `q` against
  /// title/name/description/tags, optionally restrict to one `cat`, and sort by
  /// seeders (default) | updated | size. Also returns the categories that
  /// actually have listings (with counts) so a browser can hide empty ones.
  Map<String, dynamic> folderSearch(String jsonQuery) {
    var q = '';
    var cat = '';
    var sort = 'seeders';
    try {
      final m = jsonDecode(jsonQuery);
      if (m is Map) {
        q = '${m['q'] ?? ''}'.trim().toLowerCase();
        cat = '${m['cat'] ?? ''}'.trim();
        sort = '${m['sort'] ?? 'seeders'}'.trim();
      }
    } catch (_) {}

    // Union of every folder this node knows about.
    final ids = <String>{};
    for (final o in folderList()) {
      final id = o['folderId'];
      if (id is String && id.isNotEmpty) ids.add(id);
    }
    for (final o in folderSubscriptions()) {
      final id = o['folderId'];
      if (id is String && id.isNotEmpty) ids.add(id);
    }

    final catCount = <String, int>{};
    final rows = <Map<String, dynamic>>[];
    for (final id in ids) {
      final st = folderStats(id);
      final title = '${st['title'] ?? st['name'] ?? ''}';
      final c = '${st['cat'] ?? ''}';
      final desc = '${st['desc'] ?? ''}';
      final tags = '${st['tags'] ?? ''}';
      final seeders = folderSwarm(id).length;
      final size = st['totalBytes'] is int ? st['totalBytes'] as int : 0;
      final updated = _folderUpdatedTs(id);

      // Count categories over the WHOLE known set (not the filtered one) so the
      // category browser shows every non-empty bucket regardless of the query.
      if (c.isNotEmpty) catCount[c] = (catCount[c] ?? 0) + 1;

      if (cat.isNotEmpty && c != cat) continue;
      if (q.isNotEmpty) {
        final hay = '$title\n$desc\n$tags\n${st['name'] ?? ''}'.toLowerCase();
        if (!hay.contains(q)) continue;
      }
      rows.add({
        'folderId': id,
        'title': title.isEmpty ? '${st['name'] ?? id}' : title,
        'cat': c,
        'adult': st['adult'] == true,
        'seeders': seeders,
        'size': size,
        'updated': updated,
        if (st['icon'] != null) 'icon': st['icon'],
      });
    }

    int cmp(Map<String, dynamic> a, Map<String, dynamic> b) {
      switch (sort) {
        case 'size':
          return (b['size'] as int).compareTo(a['size'] as int);
        case 'updated':
          return (b['updated'] as int).compareTo(a['updated'] as int);
        default: // seeders, size as the tie-break
          final s = (b['seeders'] as int).compareTo(a['seeders'] as int);
          return s != 0 ? s : (b['size'] as int).compareTo(a['size'] as int);
      }
    }

    rows.sort(cmp);

    return {
      'q': q,
      'cat': cat,
      'sort': sort,
      'cats': [
        for (final c in kFolderCategories)
          if ((catCount[c] ?? 0) > 0) {'cat': c, 'count': catCount[c]},
      ],
      'results': rows,
    };
  }

  // ── Global (mesh) listing search ───────────────────────────────────────────
  //
  // The local index only knows folders this device owns or follows. But every
  // published listing already leaves the device: setMeta ops are kind-1064
  // events replicated to the archiver mesh, and a REQ whose filter carries a
  // `search` field is a NIP-50 full-text query any serve-node answers. So
  // "search the network" is a fan-out of that REQ — no new protocol, the
  // listings were already out there waiting to be asked for.
  //
  // The HAL is synchronous and the fan-out is seconds long, so this follows the
  // swarm-cache shape: answer from the snapshot at once, refresh in the
  // background, and say `busy` so the UI can show that the mesh is still being
  // asked. The miss is cached too.
  final Map<String, Map<String, dynamic>> _gSearchCache = {};
  final Map<String, int> _gSearchAt = {};
  final Set<String> _gSearchBusy = {};
  static const int _gSearchTtlMs = 120 * 1000;

  /// Search folder listings across the mesh AND the local index, merged.
  /// [jsonQuery] = {q, cat, sort} — same contract as [folderSearch], same
  /// result shape plus `busy` (a mesh refresh is still in flight) and a
  /// per-row `where`: 'local' | 'mesh' | 'both'.
  Map<String, dynamic> folderSearchGlobal(String jsonQuery) {
    var q = '';
    var cat = '';
    try {
      final m = jsonDecode(jsonQuery);
      if (m is Map) {
        q = '${m['q'] ?? ''}'.trim().toLowerCase();
        cat = '${m['cat'] ?? ''}'.trim();
      }
    } catch (_) {}

    // The local leg is cheap and synchronous — always fresh.
    final local = folderSearch(jsonQuery);
    final localRows = (local['results'] as List).cast<Map<String, dynamic>>();
    final localIds = {for (final r in localRows) '${r['folderId']}'};

    final key = '$q $cat';
    final now = DateTime.now().millisecondsSinceEpoch;
    final stale = now - (_gSearchAt[key] ?? 0) > _gSearchTtlMs;
    if (stale && !_gSearchBusy.contains(key)) {
      _gSearchBusy.add(key);
      // ignore: discarded_futures
      _refreshGlobalSearch(key, q, cat).whenComplete(() {
        _gSearchBusy.remove(key);
        _gSearchAt[key] = DateTime.now().millisecondsSinceEpoch;
      });
    }

    // Merge: local rows first (they carry seeders/size the mesh rows lack),
    // then mesh-only rows.
    final meshRows =
        (_gSearchCache[key]?['results'] as List?)?.cast<Map<String, dynamic>>() ??
        const [];
    final merged = <Map<String, dynamic>>[
      for (final r in localRows)
        {
          ...r,
          'where': meshRows.any((m) => m['folderId'] == r['folderId'])
              ? 'both'
              : 'local',
        },
      for (final r in meshRows)
        if (!localIds.contains('${r['folderId']}')) {...r, 'where': 'mesh'},
    ];

    // Category counts: the union of both worlds, so the browser shows every
    // non-empty bucket the network knows about, not just this device's.
    final catCount = <String, int>{};
    for (final c in (local['cats'] as List)) {
      if (c is Map) catCount['${c['cat']}'] = (c['count'] as int?) ?? 0;
    }
    for (final c in ((_gSearchCache[key]?['cats'] as List?) ?? const [])) {
      if (c is Map) {
        final k = '${c['cat']}';
        final n = (c['count'] as int?) ?? 0;
        if (n > (catCount[k] ?? 0)) catCount[k] = n;
      }
    }

    return {
      'q': q,
      'cat': cat,
      'busy': _gSearchBusy.contains(key),
      'cats': [
        for (final c in kFolderCategories)
          if ((catCount[c] ?? 0) > 0) {'cat': c, 'count': catCount[c]},
      ],
      'results': merged,
    };
  }

  Future<void> _refreshGlobalSearch(String key, String q, String cat) async {
    // One filter, two modes: with `q` it is a NIP-50 FTS query the serve-nodes
    // run against their whole index; without it, a plain kind-1064 pull —
    // "what listings does the network hold" — capped so a big archiver cannot
    // flood a phone.
    final filter = NostrFilter(
      kinds: const [kKindFolderOp],
      search: q.isEmpty ? null : q,
      limit: 300,
    );
    final events = await _fanOutQuery(
      filter,
      maxPeers: 8,
      timeout: const Duration(seconds: 15),
    );

    // Reduce to one row per folder: only setMeta ops carry the listing (title,
    // category, tags), and the newest one wins — the same rule the folder
    // reducer applies, minus the signature pass (these rows link to a folder
    // whose op-log is verified in full the moment it is opened).
    final newest = <String, NostrEvent>{};
    for (final e in events.values) {
      String fid = '';
      for (final t in e.tags) {
        if (t.length >= 2 && t[0] == kFolderTag) {
          fid = t[1];
          break;
        }
      }
      if (fid.isEmpty) continue;
      Map<String, dynamic> op;
      try {
        final d = jsonDecode(e.content);
        if (d is! Map<String, dynamic>) continue;
        op = d;
      } catch (_) {
        continue;
      }
      if ('${op['op']}' != 'setMeta') continue;
      final prev = newest[fid];
      if (prev == null || (e.createdAt) > (prev.createdAt)) newest[fid] = e;
    }

    final catCount = <String, int>{};
    final rows = <Map<String, dynamic>>[];
    for (final entry in newest.entries) {
      Map<String, dynamic> op;
      try {
        op = jsonDecode(entry.value.content) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final title = '${op['title'] ?? op['name'] ?? ''}';
      final c = '${op['cat'] ?? ''}';
      if (c.isNotEmpty) catCount[c] = (catCount[c] ?? 0) + 1;
      if (cat.isNotEmpty && c != cat) continue;
      // FTS ran remotely for `q`; the LOCAL store leg of the fan-out honours
      // `search` too, so no re-filter is needed here — but a category browse
      // (no q) still needs the cat cut above.
      rows.add({
        'folderId': entry.key,
        'title': title.isEmpty ? entry.key : title,
        'cat': c,
        'adult': op['adult'] == true,
        'seeders': 0, // unknown until someone opens it — a DHT walk per row
        //             would turn one search into fifty
        'size': 0,
        'updated': entry.value.createdAt * 1000,
      });
    }
    rows.sort(
      (a, b) => (b['updated'] as int).compareTo(a['updated'] as int),
    );

    _gSearchCache[key] = {
      'cats': [
        for (final c in catCount.entries) {'cat': c.key, 'count': c.value},
      ],
      'results': rows,
    };
  }

  // ── Torrents: the link, the swarm, and pinning (docs/torrents.md) ──────────

  // Who-has snapshots, per folderId. The DHT resolve is async and the HAL is
  // synchronous, so this follows the same shape as the browse cache: answer from
  // the snapshot at once, refresh in the background. The MISS is cached too — a
  // folder nobody holds must not re-walk the DHT on every render
  // (docs/performance.md §3.2, "cache the miss, not just the hit").
  final Map<String, List<Map<String, dynamic>>> _swarmCache = {};
  final Map<String, int> _swarmAt = {};
  static const int _swarmTtlMs = 60 * 1000;

  /// Provider hints carried in an `ntorrent1…` link: destination hashes worth
  /// asking before the DHT walk. Unsigned, so they are a hint and nothing more —
  /// a bad hint costs one failed link and can never alter a signed op-log.
  final Map<String, List<Uint8List>> _swarmHints = {};

  void _seedSwarmHints(String folderId, List<Uint8List> hints) {
    final list = _swarmHints.putIfAbsent(folderId, () => <Uint8List>[]);
    for (final h in hints) {
      if (h.length != 16) continue;
      if (list.any((e) => _bytesEq(e, h))) continue;
      list.add(h);
    }
    if (list.length > 8) list.removeRange(8, list.length);
  }

  static bool _bytesEq(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// The folder's shareable pointer: `ntorrent1…` (docs/torrents.md §11) — the
  /// folder key and up to 3 provider hints. Falls back to the npub if the key is
  /// not encodable (never, in practice).
  ///
  /// The publisher's npub (TLV 2) identifies WHO shared it, so it is **off by
  /// default** — a shared link should not name a person unless they opt in. Pass
  /// `"<folderId>\t1"` to include it (the torrents wapp gates this behind a
  /// Settings toggle, default off).
  String folderLink(String folderIdOrNpubMaybeFlag) {
    final tab = folderIdOrNpubMaybeFlag.indexOf('\t');
    final includeAuthor =
        tab >= 0 && folderIdOrNpubMaybeFlag.substring(tab + 1) == '1';
    final folderId = _normFolderId(
        tab >= 0 ? folderIdOrNpubMaybeFlag.substring(0, tab) : folderIdOrNpubMaybeFlag);
    final hints = <Uint8List>[];
    // Our own destination first when we hold the bytes: the person we are
    // sharing with should try us before anyone else.
    final own =
        _diskMgr?.owns(folderId) == true ||
        _subs?.isSubscribed(folderId) == true;
    final selfDest = own ? _files?.filesDestHash : null;
    if (selfDest != null && selfDest.length == 16) hints.add(selfDest);
    for (final p in _swarmCache[folderId] ?? const <Map<String, dynamic>>[]) {
      if (hints.length >= 3) break;
      final h = _hexToBytes('${p['dest'] ?? ''}');
      if (h == null || h.length != 16) continue;
      if (hints.any((e) => _bytesEq(e, h))) continue;
      hints.add(h);
    }
    try {
      return Ntorrent.encode(
        folderId,
        hints: hints,
        authorHex: (own && includeAuthor) ? selfPubHex : null,
      );
    } catch (_) {
      return NostrCrypto.encodeNpub(folderId);
    }
  }

  /// Who has this folder — the swarm, as the Archivers answer it: a list of
  /// holders, each with what a caller needs in order to choose well (NOSTR.md,
  /// "What an Archiver actually answers"). Returns the last snapshot immediately
  /// and refreshes in the background; call again for fresher data.
  List<Map<String, dynamic>> folderSwarm(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    final at = _swarmAt[folderId] ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - at > _swarmTtlMs) {
      _swarmAt[folderId] = now; // claim the slot first: no concurrent resolves
      // ignore: discarded_futures
      _refreshSwarm(folderId);
    }
    return _swarmCache[folderId] ?? const [];
  }

  Future<void> _refreshSwarm(String folderId) async {
    final files = _files;
    if (files == null) return;
    final key = _hexToBytes(folderId);
    if (key == null || key.length != 32) return;
    try {
      final providers = await files.resolveProviders(key);
      final now = DateTime.now().millisecondsSinceEpoch;
      final out = <Map<String, dynamic>>[];
      for (final p in providers) {
        // What we know about this holder ourselves: an announce we HEARD carries
        // the physical profile (power, uplink, radios, region) and a hop count.
        // A holder we only know from a DHT record is reported as such — the age
        // of the information is not the age of the device.
        final e = _relayDir.byIdentity(p);
        final ann = e?.announcement;
        final prof = ann?.profile;
        out.add({
          'dest': p.hexHash,
          if (ann?.pubkey != null) 'pubkey': ann!.pubkey,
          'provenance': e == null ? 'dht' : 'direct',
          if (e != null) 'lastHeardMs': now - e.lastSeenMs,
          if (e != null) 'hops': e.hops,
          if (ann != null) 'capacity': ann.capacity,
          if (ann != null) 'role': ann.role.name,
          if (prof != null) 'power': prof.power.name,
          if (prof != null) 'poweredPct': prof.poweredPct,
          if (prof != null) 'uplink': prof.uplink.name,
          if (prof != null) 'bwClass': prof.bwClass,
          if (prof != null && prof.geohash.isNotEmpty) 'region': prof.geohash,
          if (prof != null && prof.radios.isNotEmpty)
            'radios': [for (final r in prof.radios) r.mode],
        });
      }
      // An awake machine on mains and a real uplink first; a battery phone on a
      // metered link last, and only if nothing else has it. Ranking here (not in
      // the wapp) keeps the policy in one place for every caller.
      out.sort((a, b) => _holderScore(b).compareTo(_holderScore(a)));
      _swarmCache[folderId] = out;
    } catch (_) {
      // A resolve that fails leaves the previous snapshot in place; the TTL will
      // try again. It does NOT clear the list — a momentary DHT miss is not
      // evidence that the swarm is gone.
    }
  }

  /// Rank a holder the way the user would call fair (NOSTR.md): mains + a fat
  /// uplink beats a phone on cellular, an awake node beats a stale one, and a
  /// nearby node beats a distant one. Facts only — nothing self-declared.
  int _holderScore(Map<String, dynamic> h) {
    var score = 0;
    // PowerSource (node_profile.dart): a box that is still up next week beats a
    // phone that is precious for hours.
    switch ('${h['power'] ?? ''}') {
      case 'solarBattery':
      case 'windHydro':
      case 'gridUps':
        score += 400;
        break;
      case 'grid':
        score += 350;
        break;
      case 'solar': // daylight only
        score += 200;
        break;
      case 'vehicle':
        score += 50;
        break;
      case 'batteryOnly': // a phone
        score -= 250;
        break;
    }
    // UplinkKind: prefer the fat, unmetered line. Cellular is somebody's data
    // plan, and the network should feel that way to the person carrying it.
    switch ('${h['uplink'] ?? ''}') {
      case 'fibre':
        score += 300;
        break;
      case 'wifi':
        score += 200;
        break;
      case 'satellite':
        score += 120;
        break;
      case 'cellular':
        score -= 300;
        break;
      case 'none': // offgrid: reachable only over the mesh, if at all
        score -= 100;
        break;
    }
    final bw = h['bwClass'];
    if (bw is int) score += bw * 5; // measured throughput, log-bucketed
    final cap = h['capacity'];
    if (cap is int) score += (9 - cap) * 20;
    final hops = h['hops'];
    if (hops is int) score -= hops * 10;
    if ('${h['provenance']}' == 'direct') score += 60;
    final heard = h['lastHeardMs'];
    if (heard is int) score -= (heard ~/ 60000).clamp(0, 60); // minutes stale
    return score;
  }

  /// Pin/unpin a folder: keep a complete copy of it on this device and tell the
  /// Archivers we hold it, so the publisher's phone stops being the only source.
  /// A pin is a vote that the thing should survive (docs/torrents.md §5).
  void folderPin(String folderIdOrNpub, bool on) {
    final folderId = _normFolderId(folderIdOrNpub);
    setFolderAutoSync(folderId, on);
    if (!on) return;
    // Publish the provider record now, rather than after the first byte lands:
    // we have committed to holding this, and a swarm that learns about us early
    // is a swarm that stops waking the publisher.
    // ignore: discarded_futures
    _folderRelay?.publish(folderId);
    // ignore: discarded_futures
    _materializeThenDownload(folderId);
  }

  /// A pinned (kept) torrent becomes a real directory in the download library,
  /// so its files land on disk — indexed content-addressed and served from disk,
  /// browsable, and surviving a reinstall. Owned folders are already on disk.
  Future<void> _materializeThenDownload(String folderId) async {
    final mgr = _diskMgr;
    if (mgr != null &&
        mgr.dirOf(folderId) == null &&
        _folders?.keystore.owns(folderId) != true) {
      final st = _localFolderStateSync(folderId);
      final name = (st.title != null && st.title!.isNotEmpty)
          ? st.title!
          : (st.name ?? folderId.substring(0, 8));
      await mgr.addDownloaded(folderId, name);
    }
    await folderDownloadAll(folderId);
  }

  // ── Download library: where files live on disk, and how they are organized ──

  /// A sensible default download folder when the user has not chosen one:
  /// external storage on Android, the home dir elsewhere.
  String? _defaultDownloadRoot() {
    try {
      if (platform.isAndroid) {
        for (final r in const ['/storage/emulated/0', '/sdcard']) {
          if (fs.directory(r).existsSync()) return '$r/XPRS/Torrents';
        }
        return null;
      }
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) return '$home/XPRS/Torrents';
    } catch (_) {}
    return null;
  }

  /// The folder new downloads are written into (real files on the memory card).
  String folderDownloadRoot() => _diskMgr?.downloadRoot ?? '';

  /// Choose the download folder; adopts any torrents already under it.
  Future<void> folderSetDownloadRoot(String path) async {
    await _diskMgr?.setDownloadRoot(path);
  }

  /// One level of the organizing folder tree: subfolders + torrents at [relPath].
  /// The disk-backed tree (owned + materialized downloads) comes from the manager;
  /// at the root we also fold in subscriptions that are not on disk yet (archive
  /// only), so "All" shows EVERY torrent — a download that has not been pinned to
  /// the library included.
  Map<String, dynamic> folderLibraryLevel(String relPath) {
    final level = _diskMgr?.libraryLevel(relPath) ??
        <String, dynamic>{
          'root': '',
          'path': relPath,
          'dirs': const [],
          'torrents': <Map<String, dynamic>>[],
        };
    final rel = (level['path'] ?? '').toString();
    if (rel.isEmpty) {
      final torrents = ((level['torrents'] as List?) ?? const [])
          .whereType<Map>()
          .map((m) => m.cast<String, dynamic>())
          .toList();
      final have = {for (final t in torrents) t['folderId']};
      for (final s in folderSubscriptions()) {
        final fid = s['folderId'];
        if (fid is! String || have.contains(fid)) continue;
        final st = folderStats(fid);
        torrents.add({
          'folderId': fid,
          'name': '${st['title'] ?? st['name'] ?? fid}',
          'owned': false,
          'path': '',
        });
      }
      level['torrents'] = torrents;
    }
    return level;
  }

  /// Create an organizing subfolder under the download root.
  Future<bool> folderCreateSubfolder(String relPath) async =>
      await _diskMgr?.createSubfolder(relPath) ?? false;

  /// Move a torrent into a subfolder of the download root.
  Future<bool> folderMove(String folderIdOrNpub, String relPath) async =>
      await _diskMgr?.moveTorrent(_normFolderId(folderIdOrNpub), relPath) ??
      false;

  /// True when this device is pinning [folderIdOrNpub] (keeping a full copy and
  /// advertising itself as a holder).
  bool folderPinned(String folderIdOrNpub) =>
      _subs?.isAutoSync(_normFolderId(folderIdOrNpub)) == true;

  // ── The listing: data/meta.json + its artwork ──────────────────────────────

  /// The listing of a folder we OWN, read from `data/meta.json` on disk.
  /// An empty listing when the folder has none (the normal case).
  FolderMeta folderMeta(String folderIdOrNpub) =>
      _diskMgr?.readMeta(_normFolderId(folderIdOrNpub)) ?? const FolderMeta();

  /// Write the listing of a folder we own, then rescan — which publishes
  /// `data/meta.json` as an ordinary file AND mirrors its fields into the signed
  /// op-log, so a stranger sees the new title/category without downloading.
  Future<bool> folderSetMeta(String folderIdOrNpub, FolderMeta meta) async {
    final folderId = _normFolderId(folderIdOrNpub);
    final mgr = _diskMgr;
    if (mgr == null || !mgr.owns(folderId)) return false;
    if (!await mgr.writeMeta(folderId, meta)) return false;
    await mgr.sync(folderId);
    return true;
  }

  /// Copy a file into the folder's `data/` under a FIXED name, so a client knows
  /// what it is without being told: cover / banner / trailer / mediaN. Returns
  /// the name written (e.g. `media3.webm`), or null.
  ///
  /// Refuses anything over [kMetaMediaMaxBytes]: `data/` is what a browsing
  /// client pulls BEFORE it decides to download the torrent, so the artwork has
  /// to stay cheap — a 300 MB "cover" would make every listing expensive to look
  /// at, which defeats the point of having one.
  Future<String?> folderSetMedia(
    String folderIdOrNpub,
    String slot,
    String sourcePath,
  ) async {
    final folderId = _normFolderId(folderIdOrNpub);
    final mgr = _diskMgr;
    if (mgr == null || !mgr.owns(folderId)) return null;
    final dataDir = mgr.dataDirOf(folderId);
    if (dataDir == null) return null;

    final src = fs.file(sourcePath);
    if (!src.existsSync()) return null;
    final size = src.lengthSync();
    if (size <= 0 || size > kMetaMediaMaxBytes) {
      LogService.instance.add(
        'folders: ${sourcePath.split(pathSeparator).last} is '
        '${size ~/ (1024 * 1024)}MB — the listing caps media at '
        '${kMetaMediaMaxBytes ~/ (1024 * 1024)}MB',
      );
      return null;
    }

    final ext = _extOf(sourcePath).toLowerCase();
    final kind = MediaRef.classify(ext);
    // The icon accepts favicon formats (svg/ico too, which are not "image" to
    // MediaRef); every other slot is image-or-video.
    if (slot == 'icon') {
      if (!FolderMeta.iconExts.contains(ext)) return null;
    } else if (kind != MediaKind.image && kind != MediaKind.video) {
      return null;
    }

    var meta = folderMeta(folderId);
    String name;
    switch (slot) {
      case 'icon':
        // The well-known favicon file name, so a stranger resolves it without
        // meta.json — the same file becomes the browser tab icon when a torrent
        // is served as a website (docs/torrents-as-websites.md).
        name = 'favicon.$ext';
        break;
      case 'cover':
      case 'banner':
        if (kind != MediaKind.image) return null;
        name = '$slot.$ext';
        break;
      case 'trailer':
        if (kind != MediaKind.video) return null;
        name = 'trailer.$ext';
        break;
      case 'gallery':
        if (meta.gallery.length >= kMetaGalleryMax) {
          LogService.instance.add(
            'folders: the gallery already holds $kMetaGalleryMax items',
          );
          return null;
        }
        // mediaN, numbered from what is already there — the number is the order.
        var n = 1;
        final taken = meta.gallery.toSet();
        while (taken.any((g) => g.startsWith('media$n.'))) {
          n++;
        }
        name = 'media$n.$ext';
        break;
      default:
        return null;
    }

    try {
      final dir = fs.directory(dataDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      // A slot holds ONE file: replace any previous cover/banner/trailer/icon
      // whose extension differed, or the folder would publish two and the listing
      // would name only one. Match the file STEM (icon writes favicon.*).
      if (slot != 'gallery') {
        final stem = name.substring(0, name.lastIndexOf('.'));
        for (final f in dir.listSync()) {
          if (f is! File) continue;
          final leaf = f.path.split(pathSeparator).last;
          if (leaf.startsWith('$stem.') && leaf != name) f.deleteSync();
        }
      }
      await src.copy('$dataDir$pathSeparator$name');
    } catch (e) {
      LogService.instance.add('folders: could not add $name: $e');
      return null;
    }

    meta = switch (slot) {
      'icon' => meta.copyWith(icon: name),
      'cover' => meta.copyWith(cover: name),
      'banner' => meta.copyWith(banner: name),
      'trailer' => meta.copyWith(trailer: name),
      _ => meta.copyWith(gallery: [...meta.gallery, name]),
    };
    await folderSetMeta(folderId, meta);
    return name;
  }

  /// Which folders we share contain the file [shaHex] — the leecher metric maps a
  /// just-served file back to its folder(s). Backed by a lazily rebuilt reverse
  /// index (owned folders' cached reductions + subscriptions' downloaded shas).
  Set<String> _foldersContainingSha(String shaHex) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_shaFolderIndex.isEmpty || now - _shaFolderIndexAt > 30000) {
      _rebuildShaFolderIndex();
      _shaFolderIndexAt = now;
    }
    return _shaFolderIndex[shaHex.toLowerCase()] ?? const {};
  }

  void _rebuildShaFolderIndex() {
    final idx = <String, Set<String>>{};
    void add(String sha, String fid) {
      if (sha.isEmpty) return;
      (idx[sha.toLowerCase()] ??= <String>{}).add(fid);
    }

    final f = _folders;
    if (f != null) {
      for (final k in f.ownedFolders()) {
        final st = _localReduceCache[k.folderId];
        if (st != null) {
          for (final e in st.fileList) {
            add(e.sha, k.folderId);
          }
        }
      }
    }
    final subs = _subs;
    if (subs != null) {
      for (final fid in subs.folderIds()) {
        for (final sha in subs.downloadedOf(fid).values) {
          add(sha, fid);
        }
        final st = _localReduceCache[fid];
        if (st != null) {
          for (final e in st.fileList) {
            add(e.sha, fid);
          }
        }
      }
    }
    _shaFolderIndex
      ..clear()
      ..addAll(idx);
  }

  /// Device-local popularity of a folder over recent months: for each month, how
  /// many distinct seeders held it and how many unique leechers downloaded from
  /// us. Kept on THIS device only (never in the folder). Sampling the live swarm
  /// on read keeps the current month current when the panel opens.
  Map<String, dynamic> folderPopularity(String folderIdOrNpub, {int months = 12}) {
    final folderId = _normFolderId(folderIdOrNpub);
    final p = _popularity;
    if (p == null || folderId.isEmpty) {
      return {'folderId': folderId, 'months': const []};
    }
    final swarm = folderSwarm(folderId);
    final selfDest = _files?.filesDestHash;
    final seederIds = <String>[];
    for (final e in swarm) {
      final destHex = '${e['dest'] ?? ''}';
      if (destHex.isEmpty) continue;
      final d = _hexToBytes(destHex);
      if (selfDest != null && d != null && _bytesEq(d, selfDest)) continue;
      seederIds.add(destHex.toLowerCase());
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    p.sampleSeeders(folderId, seederIds, now);
    final series = p.series(folderId, now, months: months);
    return {
      'folderId': folderId,
      'months': [for (final m in series) m.toJson()],
    };
  }

  /// The listing's artwork as MEDIA TOKENS the UI can render.
  ///
  /// A wapp cannot touch bytes (there is no HAL that hands media into wasm), and
  /// the host renders exactly one thing: a `file:<sha>.<ext>` token. So this maps
  /// each `data/<name>` to the sha the folder's own op-log already published for
  /// it — the artwork is an ordinary file of the folder — and says whether the
  /// bytes are here yet.
  ///
  /// When they are not, the fetch is kicked off: `data/` is small, so the cover
  /// of a torrent you have NOT downloaded still fills in. That is the whole point
  /// of a listing.
  static String _fmtBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    if (n < 1024 * 1024 * 1024) return '${(n / 1048576).toStringAsFixed(1)} MB';
    return '${(n / 1073741824).toStringAsFixed(2)} GB';
  }

  Map<String, dynamic> folderMediaTokens(String folderIdOrNpub) {
    // Accept "folderId\tpath" so the same call returns the file list at a
    // directory level for the listing's compact browser (the wapp forwards it to
    // the gallery field; the host draws hero + files as one card).
    final tab = folderIdOrNpub.indexOf('\t');
    final path = tab >= 0 ? folderIdOrNpub.substring(tab + 1) : '';
    final folderId =
        _normFolderId(tab >= 0 ? folderIdOrNpub.substring(0, tab) : folderIdOrNpub);
    final state = folderBrowse(folderId);
    final files = (state['files'] as List?) ?? const [];

    // name (relative to data/) -> the published file entry
    final byName = <String, Map<String, dynamic>>{};
    for (final f in files) {
      if (f is! Map) continue;
      final n = (f['name'] as String?) ?? '';
      if (!n.startsWith('$kFolderDataDir/')) continue;
      byName[n.substring(kFolderDataDir.length + 1)] =
          Map<String, dynamic>.from(f);
    }

    // The listing itself: from disk when we own it, else from the op-log's
    // mirrored fields plus whatever data/ files the folder published.
    final meta = folderMeta(folderId);
    final archive = CoreHost.mediaArchive();

    Map<String, dynamic>? one(String? name) {
      if (name == null || name.isEmpty) return null;
      final entry = byName[name];
      if (entry == null) return null;
      final sha = (entry['x'] as String?) ?? '';
      if (sha.length != 64) return null;
      final ext = _extOf(name);

      // The UI renders a media TOKEN by reading its bytes from the archive
      // (MediaThumbnail). A folder we SERVE FROM DISK keeps its bytes on disk and
      // never in the archive — so for the artwork to show, the disk bytes have to
      // be copied in. This is cheap (art is capped at 30MB and usually KB) and it
      // is also correct: once the bytes are archived we can seed them to others.
      var have = archive?.has(sha) == true;
      if (!have) {
        final diskPath = _diskMgr?.filePathOf(folderId, sha);
        if (diskPath != null && archive != null) {
          try {
            final bytes = fs.file(diskPath).readAsBytesSync();
            final token = archive.putBytes(bytes, ext.isEmpty ? 'bin' : ext);
            have = archive.has(sha);
            LogService.instance.add(
              'folders: art $name -> archive ${have ? 'ok' : 'MISMATCH'} '
              '(${bytes.length}B, $token vs $sha)',
            );
          } catch (e) {
            LogService.instance.add('folders: art $name copy failed: $e');
          }
        } else {
          LogService.instance.add(
            'folders: art $name has no disk path (owned=$folderId)',
          );
        }
      }
      if (!have) {
        // Not on disk and not archived → fetch it. Small, and the user is looking
        // at it right now; the tile shows the progress until it lands.
        // ignore: discarded_futures
        folderDownloadFile(folderId, sha, '$kFolderDataDir/$name');
      }
      final b64u = MediaRef.hexToB64u(sha);
      return {
        'name': name,
        if (b64u != null) 'token': 'file:$b64u.$ext',
        'have': have,
        if (entry['size'] is int) 'size': entry['size'],
      };
    }

    // A folder we do NOT own has no meta.json on disk (yet); fall back to the
    // fixed names, which is exactly why the names are fixed.
    final coverName =
        meta.cover ??
        byName.keys.firstWhere((n) => n.startsWith('cover.'), orElse: () => '');
    final bannerName =
        meta.banner ??
        byName.keys.firstWhere(
          (n) => n.startsWith('banner.'),
          orElse: () => '',
        );
    final trailerName =
        meta.trailer ??
        byName.keys.firstWhere(
          (n) => n.startsWith('trailer.'),
          orElse: () => '',
        );
    final galleryNames = meta.gallery.isNotEmpty
        ? meta.gallery
        : (byName.keys.where((n) => n.startsWith('media')).toList()..sort());

    // The listing's icon (favicon-style): the name the listing gives, else the
    // well-known favicon.* / icon.* file it published.
    final iconName = _folderIconNameIn(meta, byName);

    // The compact file browser under the hero: one directory level at [path].
    // `data/` is chrome (it holds the listing's own art), so hide it at the root.
    final level = folderBrowseLevel(folderId, path);
    final browse = <Map<String, dynamic>>[];
    for (final d in (level['dirs'] as List? ?? const [])) {
      final dn = (d is Map ? d['name'] as String? : null) ?? '';
      if (dn.isEmpty) continue;
      if (path.isEmpty && dn == kFolderDataDir) continue;
      browse.add({'id': dn, 'title': dn, 'sub': '', 'icon': 'folder', 'dir': true});
    }
    for (final f in (level['files'] as List? ?? const [])) {
      if (f is! Map) continue;
      final base = (f['base'] as String?) ?? '';
      final sha = (f['x'] as String?) ?? '';
      if (base.isEmpty || sha.length != 64) continue;
      final size = f['size'] is int ? f['size'] as int : 0;
      browse.add({
        'id': '$sha\t${path.isEmpty ? '' : path}$base',
        'title': base,
        'sub': size > 0 ? _fmtBytes(size) : '',
        'icon': MediaRef.classify(_extOf(base)).name,
        'dir': false,
      });
    }

    // Whole-torrent totals (content only — data/ is chrome), so the gallery can
    // fall back to a "N files · X" line when there is nothing to preview.
    var totalFiles = 0;
    var totalBytes = 0;
    for (final f in files) {
      if (f is! Map) continue;
      final n = (f['name'] as String?) ?? '';
      if (n.startsWith('$kFolderDataDir/')) continue;
      totalFiles++;
      if (f['size'] is int) totalBytes += f['size'] as int;
    }

    // Seeders: how many OTHER holders the Archivers know of. Read from the cached
    // swarm snapshot (returned instantly; refreshed in the background), so opening
    // the info page costs no network round-trip. Also feeds the popularity store.
    final swarm = folderSwarm(folderId);
    final selfDest = _files?.filesDestHash;
    final seederIds = <String>[];
    for (final p in swarm) {
      final destHex = '${p['dest'] ?? ''}';
      if (destHex.isEmpty) continue;
      final d = _hexToBytes(destHex);
      if (selfDest != null && d != null && _bytesEq(d, selfDest)) continue;
      seederIds.add(destHex.toLowerCase());
    }
    final seeders = seederIds.length;
    _popularity?.sampleSeeders(
        folderId, seederIds, DateTime.now().millisecondsSinceEpoch);

    return {
      'folderId': folderId,
      'path': path,
      'files': browse,
      'fileCount': totalFiles,
      'totalBytes': totalBytes,
      'seeders': seeders,
      // The listing text rides along, from the SIGNED op-log (so it is here even
      // for a torrent we have not downloaded) — the gallery field draws one hero
      // card: banner, poster, title, category, tags, description, screenshots.
      if (state['title'] != null) 'title': state['title'],
      if (state['cat'] != null) 'cat': state['cat'],
      if (state['adult'] == true) 'adult': true,
      if (state['desc'] != null) 'desc': state['desc'],
      'tags': FolderMeta.tagsFromWire('${state['tags'] ?? ''}'),
      if (one(coverName) != null) 'cover': one(coverName),
      if (one(bannerName) != null) 'banner': one(bannerName),
      if (one(trailerName) != null) 'trailer': one(trailerName),
      if (one(iconName) != null) 'icon': one(iconName),
      'gallery': [
        for (final g in galleryNames.take(kMetaGalleryMax))
          if (one(g) != null) one(g)!,
      ],
    };
  }

  /// The icon file name for a listing: the one it names (`meta.icon`), else the
  /// well-known `favicon.*` / `icon.*` it published — the `/favicon.ico`
  /// convention. [byName] maps a `data/` file name to its published entry.
  String _folderIconNameIn(
      FolderMeta meta, Map<String, Map<String, dynamic>> byName) {
    if (meta.icon != null && byName.containsKey(meta.icon)) return meta.icon!;
    for (final stem in FolderMeta.iconStems) {
      for (final n in byName.keys) {
        if (n.startsWith('$stem.') &&
            FolderMeta.iconExts.contains(_extOf(n).toLowerCase())) {
          return n;
        }
      }
    }
    return '';
  }

  /// The listing icon of a folder as a MEDIA TOKEN (favicon-style), for the list
  /// row's avatar — resolvable even for a torrent we have not downloaded (the icon
  /// is a small published file). '' when the folder has no icon.
  String folderIconToken(String folderIdOrNpub) {
    final folderId = _normFolderId(folderIdOrNpub);
    final files = (folderBrowse(folderId)['files'] as List?) ?? const [];
    final byName = <String, Map<String, dynamic>>{};
    for (final f in files) {
      if (f is! Map) continue;
      final n = (f['name'] as String?) ?? '';
      if (!n.startsWith('$kFolderDataDir/')) continue;
      byName[n.substring(kFolderDataDir.length + 1)] =
          Map<String, dynamic>.from(f);
    }
    final name = _folderIconNameIn(folderMeta(folderId), byName);
    if (name.isEmpty) return '';
    final entry = byName[name];
    final sha = (entry?['x'] as String?) ?? '';
    if (sha.length != 64) return '';
    // Make sure the bytes are renderable: copy disk→archive, or fetch if absent.
    final archive = CoreHost.mediaArchive();
    if (archive?.has(sha) != true) {
      final diskPath = _diskMgr?.filePathOf(folderId, sha);
      if (diskPath != null && archive != null) {
        try {
          final ext = _extOf(name);
          archive.putBytes(fs.file(diskPath).readAsBytesSync(),
              ext.isEmpty ? 'bin' : ext);
        } catch (_) {}
      } else {
        // ignore: discarded_futures
        folderDownloadFile(folderId, sha, '$kFolderDataDir/$name');
      }
    }
    final b64u = MediaRef.hexToB64u(sha);
    return b64u == null ? '' : 'file:$b64u.${_extOf(name)}';
  }

  /// Open one file of a folder with whatever the system uses to view it — the
  /// gallery for a photo, a reader for a PDF, the installer for an APK.
  ///
  /// Two cases, and neither reads a large file on the UI isolate:
  ///  - a folder we serve **from disk**: the file already IS a file. Open it.
  ///  - a folder we **downloaded**: the bytes are a row in the content-addressed
  ///    archive, so they are exported to a real path on a WORKER isolate first
  ///    (`folder_export.dart`) and the export is reused on the next open.
  ///
  /// Returns false when we do not hold the bytes (the file was never downloaded)
  /// or no app on this device can open that type — both are honest outcomes the
  /// caller should say out loud, not silent failures.
  Future<bool> folderOpenFile(
    String folderIdOrNpub,
    String shaHex, {
    String? name,
  }) async {
    final folderId = _normFolderId(folderIdOrNpub);
    final sha = _normShaHex(shaHex);
    if (sha.length != 64) return false;

    // Served from disk: nothing to materialise.
    final onDisk = _diskMgr?.filePathOf(folderId, sha);
    if (onDisk != null) return CoreHost.openFile(onDisk);

    return openArchivedFile(sha, name: name, group: folderId.substring(0, 12));
  }

  /// Materialise one archived file and hand it to whatever the system uses to
  /// view that type. The archive keeps content as a database blob, so it has
  /// to become a real file first; the copy is streamed on a worker isolate
  /// straight out of the zx store (docs/performance.md §8.9), never read whole here.
  ///
  /// [group] keeps exports apart, so two folders each holding "readme.txt" do
  /// not overwrite each other. Used by the folders lane and by a wapp opening
  /// a file it was shown in a conversation.
  Future<bool> openArchivedFile(String shaHex,
      {String? name, String group = 'media'}) async {
    final sha = _normShaHex(shaHex);
    if (sha.length != 64) return false;
    final archive = CoreHost.mediaArchive();
    if (archive == null || !archive.has(sha)) return false;
    final key = MediaArchive.storageKeyOf(sha);
    if (key == null) return false;

    // Keep the file's real name, and therefore its extension — the OS routes
    // on it.
    final leaf = (name == null || name.isEmpty)
        ? sha
        : name.split('/').last.replaceAll(RegExp(r'[^\w.\- ]'), '_');
    final dir = _folderExportDir;
    if (dir == null) return false;
    final outPath = '$dir/$group/$leaf';

    final path = await exportArchiveFile(
      dbPath: archive.dbPath,
      storageKey: key,
      outPath: outPath,
    );
    if (path == null) {
      LogService.instance.add('media: export of $leaf failed (archive read)');
      return false;
    }
    final opened = await CoreHost.openFile(path);
    LogService.instance.add(
      opened
          ? 'media: opened $leaf with the system viewer'
          : 'media: no app on this device opens $leaf',
    );
    return opened;
  }

  /// Keep a copy of one archived file where the person keeps their own
  /// files, under its real name: Pictures/XPRS (a picture or a video, so the
  /// phone's gallery shows it) or Download/XPRS on Android, Downloads/XPRS
  /// elsewhere. The bytes are the file's own, untouched, streamed out of the
  /// store on a worker like [openArchivedFile]'s. A name already taken by
  /// another file gets a number; the same file saved twice is one copy.
  /// Answers the path written, or null (not held, or nowhere to write).
  /// [into]: another folder than [savedFilesDir]'s.
  Future<String?> saveArchivedFile(String shaHex,
      {String? name, String? into}) async {
    final sha = _normShaHex(shaHex);
    if (sha.length != 64) return null;
    final archive = CoreHost.mediaArchive();
    final key = MediaArchive.storageKeyOf(sha);
    if (archive == null || key == null) return null;
    final meta = archive.getMeta(sha);
    if (meta == null) return null;
    final dir = into ??
        savedFilesDir(
            MediaRef.parse('file:$key.${meta.ext}')?.kind ?? MediaKind.file);
    if (dir == null) return null;
    final said = (name == null || name.isEmpty) ? meta.name : name;
    var leaf = (said == null || said.isEmpty)
        ? '${key.substring(0, 10)}.${meta.ext}'
        : said.split('/').last.replaceAll(RegExp(r'[^\w.\- ]'), '_');
    if (!leaf.contains('.')) leaf = '$leaf.${meta.ext}';
    final dot = leaf.lastIndexOf('.');
    final stem = leaf.substring(0, dot), ext = leaf.substring(dot);
    try {
      for (var n = 1; n <= 99; n++) {
        final path = '$dir/${n == 1 ? leaf : '$stem ($n)$ext'}';
        final f = fs.file(path);
        if (await f.exists()) {
          if (await f.length() == meta.size) return path; // saved before
          continue;
        }
        final out = await exportArchiveFile(
            dbPath: archive.dbPath, storageKey: key, outPath: path);
        LogService.instance.add(out == null
            ? 'media: saving a file to $dir failed'
            : 'media: saved a file to $dir');
        return out;
      }
    } catch (e) {
      LogService.instance.add('media: saving a file to $dir failed ($e)');
    }
    return null;
  }

  /// Where [saveArchivedFile] writes a file of [kind]; null when this
  /// platform gives no such place.
  static String? savedFilesDir(MediaKind kind) {
    if (platform.isAndroid) {
      final shown = kind == MediaKind.image || kind == MediaKind.video;
      return '/storage/emulated/0/${shown ? 'Pictures' : 'Download'}/XPRS';
    }
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return home.isEmpty ? null : '$home/Downloads/XPRS';
  }

  /// Where exported files are materialised for the OS to open. Set by the app
  /// (a real directory the platform lets other apps read via the FileProvider).
  String? folderExportDir;
  String? get _folderExportDir => folderExportDir;

  /// Reduce a folder's current state from the LOCAL event store, synchronously
  /// (store.query is sync). Authoritative for owned folders.
  FolderState _localFolderStateSync(String folderId) {
    final q = _localFolderQuery(folderId);
    if (q.cached != null) return q.cached!;
    return _keepLocalReduce(
        folderId, q.count, reduceFolder(folderId, q.keyset, q.ops));
  }

  /// The local store's keyset and op-log for [folderId], and the reduction
  /// already made of them when the op count has not moved.
  ({NostrEvent? keyset, List<NostrEvent> ops, int count, FolderState? cached})
      _localFolderQuery(String folderId) {
    final store = _relayStore;
    if (store == null) {
      return (keyset: null, ops: const [], count: -1, cached: FolderState(folderId));
    }
    final ks = store.query(
      NostrFilter(authors: [folderId], kinds: [kKindFolderKeyset], limit: 1),
    );
    final ops = store.query(
      NostrFilter(
        kinds: [kKindFolderOp],
        tags: {
          'd': [folderId],
        },
        limit: 5000,
      ),
    );
    // The op-log only grows, so a stable (op count) means an unchanged
    // reduction — skip re-verifying every signature.
    final n = ops.length + ks.length;
    final cached =
        _localReduceCount[folderId] == n ? _localReduceCache[folderId] : null;
    return (
      keyset: ks.isEmpty ? null : ks.first,
      ops: ops,
      count: n,
      cached: cached,
    );
  }

  FolderState _keepLocalReduce(String folderId, int count, FolderState st) {
    _localReduceCache[folderId] = st;
    _localReduceCount[folderId] = count;
    return st;
  }

  /// Normalize a file id to 64-char sha256 hex. Accepts hex already, a
  /// `file:<b64u>.<ext>` media token, or a bare 43-char base64url sha — so the
  /// folder layer (hex, like file_meta) and the media archive (base64url) agree.
  String _normShaHex(String x) {
    var s = x.trim();
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(s)) return s.toLowerCase();
    if (s.startsWith('file:')) s = s.substring(5);
    final dot = s.indexOf('.');
    if (dot > 0) s = s.substring(0, dot);
    if (RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(s)) {
      try {
        final padded = s + '=' * ((4 - s.length % 4) % 4);
        final bytes = base64Url.decode(padded);
        if (bytes.length == 32) return _hex(bytes);
      } catch (_) {}
    }
    return x; // leave as-is; reducer will simply key on whatever was given
  }

  /// Trigger an async browse and update the cache (no-op if folders disabled).
  void folderRefresh(String folderIdOrNpub) {
    final f = _folders;
    if (f == null) return;
    final folderId = _normFolderId(folderIdOrNpub);
    // ignore: discarded_futures
    f
        .browse(folderId)
        .then((st) {
          _folderCache[folderId] = jsonEncode(st.toJson());
          // We now hold this folder's events — auto-seed so others can find it too.
          if (st.files.isNotEmpty || st.name != null) {
            // ignore: discarded_futures
            _folderRelay?.publish(folderId);
          }
        })
        .catchError((_) {});
  }

  // Published folder state from the LOCAL store only (no DHT) — used by the disk
  // sync to diff against what we've already published.
  //
  // A miss re-verifies the signature of every op (up to 5000), which took
  // 1.8 s of the UI isolate in one piece at startup on the desktop, so the
  // reduction runs on a worker. It is a pure function of the events.
  Future<FolderState> _localFolderState(String folderId) async {
    final q = _localFolderQuery(folderId);
    if (q.cached != null) return q.cached!;
    final st =
        await offThread(_reduceFolderOffThread, (folderId, q.keyset, q.ops));
    return _keepLocalReduce(folderId, q.count, st);
  }

  static FolderState _reduceFolderOffThread(
          (String, NostrEvent?, List<NostrEvent>) m) =>
      reduceFolder(m.$1, m.$2, m.$3);

  // ── Owner disk folders (app-facing) ─────────────────────────────────────────

  /// Register an on-disk directory as a folder we own (key file kept inside it),
  /// index it, and sync it to the network. Returns its folderId, or null.
  Future<String?> folderAddFromDisk(String dirPath) async {
    final m = _diskMgr;
    if (m == null) return null;
    try {
      return await m.addFromDisk(dirPath);
    } catch (e) {
      LogService.instance.add('RNS/folders: addFromDisk failed: $e');
      return null;
    }
  }

  /// Re-scan owned disk folders and sync any changes (all, or one).
  Future<void> folderRescan([String? folderId]) async {
    final m = _diskMgr;
    if (m == null) return;
    if (folderId == null) {
      await m.syncAll();
    } else {
      await m.sync(folderId);
    }
  }

  List<Map<String, dynamic>> ownedDiskFolders() =>
      _diskMgr?.owned() ?? const [];

  /// Whether the folder/disk-sharing layer is live (the Reticulum node is up).
  // Folder ops work as soon as the LOCAL services exist — no live link needed
  // (sharing/listing/editing disk folders is local; the network only carries
  // the sync). So this no longer requires _up.
  bool get foldersReady => _localReady && _diskMgr != null && _folders != null;

  // ── Consumer downloads + auto-sync (app-facing) ─────────────────────────────

  /// Download one file of a folder by its sha (fetched from any provider over the
  /// DHT), store it in the local archive, record it for this folder, and auto-seed.
  Future<bool> folderDownloadFile(
    String folderId,
    String shaHex,
    String name,
  ) async {
    final fid = _normFolderId(folderId);
    // The torrent path first: when the folder's SIGNED op-log carries piece
    // metadata for this file, fetch it from the swarm — many peers at once, each
    // piece checked on arrival (docs/torrents.md §8 step 2). Anything published
    // before the engine (no `ps`/`ph`) takes the whole-file path, which still
    // works and is what an older provider speaks.
    final bytes =
        await _folderFetchPieces(fid, shaHex, name) ??
        await folderFetchBytes(fid, shaHex, ext: _extOf(name));
    if (bytes == null) return false;
    _subs?.recordDownload(fid, name, shaHex);
    // A pinned torrent is disk-backed but NOT owned → write the file to its real
    // directory so it exists on disk, indexed content-addressed and served from
    // disk. Owned folders already hold their files on disk.
    final mgr = _diskMgr;
    if (mgr != null &&
        mgr.dirOf(fid) != null &&
        _folders?.keystore.owns(fid) != true) {
      await mgr.writeDownloadedFile(fid, name, bytes);
    }
    return true;
  }

  /// Fetch one file of a folder from a SWARM, or null when this file cannot be
  /// fetched that way (no piece metadata, no providers, or the swarm could not
  /// produce every piece — in which case the caller falls back rather than
  /// leaving the user with nothing).
  Future<Uint8List?> _folderFetchPieces(
    String folderId,
    String shaHex,
    String name,
  ) async {
    final files = _files;
    if (files == null) return null;
    final sha = _normShaHex(shaHex);
    final shaB = _bytesFromHex(sha);
    if (shaB == null) return null;

    // The piece metadata comes from the op the folder's owner signed.
    FileEntry? entry;
    for (final f in _localFolderStateSync(folderId).files.values) {
      if (f.sha == sha) {
        entry = f;
        break;
      }
    }
    if (entry == null || !entry.hasPieces) return null;
    final size = entry.size!;
    final pieceSize = entry.pieceSize!;

    // The piece-hash LIST is itself a content-addressed blob: fetch it like any
    // other file (it is small), and it is authenticated by the signed op naming
    // its sha — fetchContentAddressed verifies that hash, so a hostile peer
    // cannot hand us a list of hashes of its choosing.
    final listSha = _bytesFromHex(entry.piecesSha!);
    if (listSha == null) return null;
    final blob = await fetchContentAddressed(
      listSha,
      ext: 'pieces',
      timeout: const Duration(seconds: 60),
    );
    if (blob == null) return null;
    final hashes = unpackPieceHashes(blob);
    if (hashes == null || hashes.length != pieceCountFor(size, pieceSize)) {
      LogService.instance.add('folders: piece-hash list for $name is unusable');
      return null;
    }

    final providers = await files.resolveProviders(shaB);
    if (providers.isEmpty) return null;

    final bytes = await files.fetchFilePieces(
      fileHash: shaB,
      size: size,
      pieceSize: pieceSize,
      pieceHashes: hashes,
      providers: providers,
    );
    if (bytes == null) return null;

    // Keep + re-seed, exactly like a whole-file fetch: a device that downloaded
    // it is a holder now, and the swarm should know.
    await _archiveAndReseed(shaB, bytes, _extOf(name));
    LogService.instance.add(
      'folders: $name came from the SWARM (${hashes.length} pieces, '
      '${providers.length} provider(s) known)',
    );
    return bytes;
  }

  /// Fetch the raw bytes of a content-addressed file (sha256 hex) over
  /// Reticulum and return them. The bytes are stored in the serve archive (so
  /// this device re-seeds the hash to others — peer-to-peer distribution) and
  /// we advertise as a provider; [ext] is the archive's filename hint (empty is
  /// fine when the caller only wants the bytes, e.g. the decentralized updater,
  /// which verifies sha256(bytes)==shaHex and writes the binary itself).
  /// Returns null on failure.
  /// How many OTHER nodes advertise holding the content named by [shaHex].
  ///
  /// The question the updater has to ask BEFORE fetching: a content-addressed
  /// fetch is given a timeout sized for moving 60 MB, and when nobody holds
  /// the bytes it spends that whole timeout finding out. This is the DHT
  /// lookup on its own, bounded by [timeout], so "is there an always-on archiver
  /// to fetch from" costs seconds and a "no" falls straight through to the web.
  Future<int> contentProviderCount(String shaHex,
      {Duration timeout = const Duration(seconds: 20)}) async {
    final sha = _bytesFromHex(shaHex);
    final f = _files;
    if (sha == null || f == null || !_up) return 0;
    try {
      final list = await f.resolveProviders(sha).timeout(timeout);
      return list.length;
    } catch (_) {
      return 0;
    }
  }

  Future<Uint8List?> folderFetchBytes(
    String folderId,
    String shaHex, {
    String ext = '',
    Duration timeout = const Duration(seconds: 30),
    int size = 0,
  }) async {
    final shaB = _bytesFromHex(shaHex);
    if (shaB == null) return null;
    // One content-addressed path for everything: local hit → DHT multi-source →
    // verify → archive → re-seed. (No fromCallsign: a folder file is discovered
    // via the DHT, not tied to a specific sender.) [size], when the caller
    // knows it, is what makes the multi-source half possible by bare sha.
    return fetchContentAddressed(shaB, ext: ext, timeout: timeout, size: size);
  }

  /// Like [folderBrowse] but awaits a fresh network fetch of the folder's
  /// op-log instead of returning the cached/local reduction immediately. The
  /// updater calls this so a one-shot "Check for updates" sees the latest
  /// release the moment it runs, rather than on the next 20s background refresh.
  Future<Map<String, dynamic>> folderBrowseAsync(String folderIdOrNpub) async {
    final folderId = _normFolderId(folderIdOrNpub);
    final f = _folders;
    if (f == null) return folderBrowse(folderId);
    try {
      final st = await f.browse(folderId);
      _folderCache[folderId] = jsonEncode(st.toJson());
      if (st.files.isNotEmpty || st.name != null) {
        // ignore: discarded_futures
        _folderRelay?.publish(folderId);
      }
      // NOTE: browsing a folder does NOT mirror it. Pulling the whole folder is
      // a deliberate "host this folder" choice (setFolderAutoSync / the host
      // action), not a side effect of viewing it — the wapp store, for one, only
      // fetches the index of available wapps here, never the bytes. Phase 3
      // mirroring (survive-owner-offline) runs in _autoSyncTick for folders the
      // node was explicitly told to host, gated to always-on archiver nodes.
      return st.toJson();
    } catch (_) {
      return folderBrowse(folderId); // fall back to whatever we hold locally
    }
  }

  /// Download every file in a folder. Returns how many succeeded.
  Future<int> folderDownloadAll(String folderId) async {
    final f = _folders;
    if (f == null) return 0;
    final fid = _normFolderId(folderId);
    final st = await f.browse(fid);
    var n = 0;
    for (final file in st.fileList) {
      if (await folderDownloadFile(fid, file.sha, file.name ?? file.sha)) {
        n++;
      }
    }
    return n;
  }

  void setFolderAutoSync(String folderId, bool on) =>
      _subs?.setAutoSync(_normFolderId(folderId), on);

  /// Enable/disable pulling owner updates for a folder. `on == false` freezes the
  /// folder at the held version (no re-downloads); `true` resumes following.
  void folderSetUpdates(String folderIdOrNpub, bool on) =>
      _subs?.setFrozen(_normFolderId(folderIdOrNpub), !on);

  /// Whether this folder currently follows owner updates (the default). False
  /// means the user froze it.
  bool folderGetUpdates(String folderIdOrNpub) =>
      !(_subs?.frozenOf(_normFolderId(folderIdOrNpub)) ?? false);

  List<Map<String, dynamic>> folderSubscriptions() {
    final s = _subs;
    if (s == null) return const [];
    return [
      for (final fid in s.folderIds()) {'folderId': fid, ...s.status(fid)},
    ];
  }

  /// True when this node is a self-nominated ARCHIVER (always-on: charger +
  /// Wi-Fi/Ethernet, per RelayRole) AND hosting is enabled. Such nodes mirror
  /// the folders they discover so a folder stays reachable when its owner is
  /// offline. Leaf/battery nodes return false and never mirror others' folders.
  bool _isArchiverHost() {
    if (!(PreferencesService.instanceSync?.hostEnabled ?? true)) return false;
    return _relayRole?.current.isArchiver ?? false;
  }

  // Keep auto-sync folders current, and — on an archiver host — fully MIRROR them
  // (download every file, not just changed ones) so this node can serve both the
  // directory and the bytes after the owner sleeps. Runs on the background tick.
  Future<void> _autoSyncTick() async {
    final s = _subs, f = _folders;
    if (s == null || f == null) return;
    final mirror = _isArchiverHost();
    for (final fid in s.folderIds()) {
      if (!s.autoSyncOf(fid)) continue;
      final st = await f.browse(fid);
      // Re-cache + re-advertise as a folder provider so consumers resolve THIS
      // mirror by the folder key while the owner is offline.
      _folderCache[fid] = jsonEncode(st.toJson());
      if (mirror && (st.files.isNotEmpty || st.name != null)) {
        // ignore: discarded_futures
        _folderRelay?.publish(fid);
      }
      // Frozen: the user pinned a static version — keep serving what we hold but
      // pull NO owner updates (the bandwidth they opted out of). We still
      // re-cached/re-advertised above, so we stay a discoverable seeder of the
      // version we have.
      if (s.frozenOf(fid)) continue;
      final cur = <String, String>{
        for (final e in st.fileList) (e.name ?? e.sha): e.sha,
      };
      final have = s.downloadedOf(fid);
      for (final e in cur.entries) {
        final old = have[e.key];
        if (old == null) {
          // New / never-downloaded file: an archiver host mirrors it so it holds
          // (and re-seeds) the bytes; a leaf only tracks what it explicitly got.
          if (mirror) await folderDownloadFile(fid, e.value, e.key);
        } else if (old != e.value) {
          await folderDownloadFile(fid, e.value, e.key); // changed → refresh
        }
      }
    }
  }

  String _extOf(String name) {
    final dot = name.lastIndexOf('.');
    final slash = name.lastIndexOf('/');
    final e = (dot > slash && dot >= 0)
        ? name.substring(dot + 1).toLowerCase()
        : 'bin';
    return RegExp(r'^[a-z0-9]{1,18}$').hasMatch(e) ? e : 'bin';
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _announceTimer = null;
    _lanBeaconTimer?.cancel();
    _lanBeaconTimer = null;
    _republishTimer?.cancel();
    _republishTimer = null;
    _stationTimersArmed = false;
    _rvTimer?.cancel();
    _rvTimer = null;
    _rvActive.clear();
    _rvInboundDests.clear();
    _rvInboundTags.clear();
    _linkWatchdog?.cancel();
    _linkWatchdog = null;
    _notifTimer?.cancel();
    _notifTimer = null;
    _notifReady = false;
    _notifSub = null;
    _lxmf = null;
    _relay = null;
    _relayRole = null;
    _storeForward = null;
    _relayDir.clear();
    // ignore: discarded_futures
    _nostrHub?.close();
    _nostrHub = null;
    CoreHost.keepAlive.removeTickListener(_nostrBackgroundTick);
    CoreHost.keepAlive.removeTickListener(pumpAnnounce);
    CoreHost.keepAlive.removeTickListener(_onLxmfNativeTick);
    _lxmfBgArmed = false;
    unawaited(CoreHost.keepAlive.release('nostr'));
    // ignore: discarded_futures
    _nostrWs?.stop();
    _nostrWs = null;
    _relayStore?.close();
    _relayStore = null;
    _serveStats?.close();
    _serveStats = null;
    _popularity?.close();
    _popularity = null;
    _folders = null;
    _folderRelay = null;
    _folderCache.clear();
    _localReduceCache.clear();
    _localReduceCount.clear();
    _diskSyncTimer?.cancel();
    _diskSyncTimer = null;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _profileRetryTimer?.cancel();
    _profileRetryTimer = null;
    _hostPruneTimer?.cancel();
    _hostPruneTimer = null;
    _diskMgr = null;
    _subs = null;
    _composite = null;
    // Persist anything still dirty, then close the observed cache.
    _obFlushTimer?.cancel();
    _obFlushTimer = null;
    _flushObserved();
    _obStore?.close();
    _obStore = null;
    CapacityGovernor.instance.stop();
    await _server?.close();
    await _lanHub?.close();
    _lanHub = null;
    _hubPromoted = false;
    await _gateway?.close();
    for (final c in _clients) {
      // ignore: discarded_futures
      c.close();
    }
    _clients.clear();
    _connectedHubs.clear();
    await _lan?.close();
    _server = null;
    _gateway = null;
    _lan = null;
    _files?.plane?.close();
    _files = null;
    _ifaces.clear();
    _transport?.close(); // kill the transport engine isolate
    _transport = null;
    // The BLE bridge was NOT reset here, while its guard flag was: after any
    // stop/start cycle _enableBleBridge returned early, so the new transport
    // isolate had no BLE interface at all and nothing could be sent over
    // Bluetooth again until the process restarted.
    _bleBridge = false;
    _ble = null;
    _up = false;
    _rxAnnounceAbort();
    _localReady = false;
    _mode = '';
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List? _bytesFromHex(String hex) {
    final s = hex.trim();
    if (s.isEmpty || s.length.isOdd) return null;
    final out = Uint8List(s.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final b = int.tryParse(s.substring(i * 2, i * 2 + 2), radix: 16);
      if (b == null) return null;
      out[i] = b;
    }
    return out;
  }
}

/// One node the local RNS stack has heard announce(s) from. Accumulated per
/// identity (a node announces several service destinations). Lives only in
/// memory; capped and stale-swept by RnsService. See [RnsService.graphSnapshot].
class _ObservedNode {
  /// What [RnsService._notePerson] last filed for this node, and when.
  String peopleSig = '';
  int peopleAtMs = 0;

  final String identityHex;
  final String publicKeyHex;
  final int firstSeenMs;
  int lastSeenMs;

  /// The callsign, and its bare upper-case form made once when it is set:
  /// [RnsService.lxmfDestForCallsign] compares every node's names on each
  /// send, and normalising them there was 10% of TANK2's main isolate.
  String? get callsign => _callsign;
  set callsign(String? v) {
    _callsign = v;
    final was = bareCall;
    bareCall = RnsService._bareUpper(v ?? '');
    if (bareCall != was) _named(was);
  }

  /// The nodes by the names they go by, kept as the names are set: every
  /// packet asks for a name, and a walk of four thousand nodes for each was a
  /// seventh of the main isolate of a server (performance.md 8.67).
  static final Map<String, Set<_ObservedNode>> named = {};

  void _named(String was) {
    if (was.isNotEmpty && was != bareCall && was != bareLxmf) _drop(was);
    for (final n in [bareCall, bareLxmf]) {
      if (n.isNotEmpty) (named[n] ??= {}).add(this);
    }
  }

  void _drop(String name) {
    final s = named[name];
    if (s == null) return;
    s.remove(this);
    if (s.isEmpty) named.remove(name);
  }

  /// This node leaves the table.
  void unname() {
    _drop(bareCall);
    _drop(bareLxmf);
  }

  String? _callsign;
  String bareCall = '';
  final Set<String> services = {};
  int hops = 0;
  String via = '';
  // Last advertised uptime (seconds since the peer's RNS stack started), from
  // its relay announce. 0 = not advertised. Drives warm-start ranking: stable
  // (high-uptime) nodes are likely archivers and are tried first on next boot.
  int uptimeSeconds = 0;
  // Transport-id (hex) of the relayer we reach this node through; null = direct
  // neighbour of ours. Other nodes' relayer == a hub's identity.
  String? relayerHex;
  // EVERY relayer/hub this node has been heard through this run (a device can be
  // reachable via several hubs/bridges at once). Used for "found on N hubs".
  final Set<String> relayers = {};
  // This node's NOSTR pubkey (hex), learned from its relay announce — encoded to
  // an npub for display so peers with the same callsign/nickname are tellable
  // apart. Null until we hear a relay announce carrying it.
  String? nostrPubHex;
  // The display name from this node's lxmf.delivery announce (a NomadNet /
  // Sideband user's chosen name, e.g. "FixedComp"). Not persisted — announces
  // repeat on their own cadence, so it refills within minutes of a boot.
  String? get lxmfName => _lxmfName;
  set lxmfName(String? v) {
    _lxmfName = v;
    lxmfCall = RnsService.lxmfCallOf(v);
    final was = bareLxmf;
    bareLxmf = RnsService._bareUpper(lxmfCall);
    if (bareLxmf != was) _named(was);
  }

  String? _lxmfName;
  /// The callsign in [lxmfName] ([RnsService.lxmfCallOf]); '' without one.
  String lxmfCall = '';
  String bareLxmf = '';
  // Liveness this run (NOT persisted): how many announces we've heard and when
  // the first arrived. Used to separate a genuine re-announcing peer from a
  // one-shot hub connect-flood replay. Reset every run (cache hydration removed).
  int heardCount = 0;
  int firstHeardMs = 0;
  // A relay announce of this node was heard this run (RnsService.relayPeerFound).
  bool relayHeard = false;
  // The last time we heard this node WITHOUT the internet, and on what.
  //
  // `via`/`hops` above are last-write-wins per announce, and the transport
  // dedups announces on a hash that excludes the hops byte — so when the
  // hub-flooded copy of a round beats the LAN copy, a neighbour standing next
  // to us is suddenly recorded as `tcp:…`, two hops away. Anything that asks
  // "is this device in the room" must ask THESE fields instead, or it flickers
  // once per announce round. Not persisted: locality is a per-run fact.
  String localVia = '';
  int lastLocalMs = 0;

  _ObservedNode({
    required this.identityHex,
    required this.publicKeyHex,
    required this.firstSeenMs,
  }) : lastSeenMs = firstSeenMs;
}

/// A [FileSource] that delegates to whatever [RnsService.fileServeSource] is at
/// call time, so the serve node built once at start still reflects a source
/// assigned later (autostart ordering, a later /api/rns/start). Whole-file
/// read only — the interface's single method.
/// Forwards to whatever source is current. It is a [RangedFileSource] so a
/// ranged source behind it is used as one: as a plain FileSource it made every
/// piece request read the whole file (docs/performance.md 8.9).
class _LiveFileSource implements RangedFileSource, AsyncRangedFileSource {
  _LiveFileSource(this._get);
  final FileSource? Function() _get;

  @override
  Future<Uint8List?> readRangeAsync(
      Uint8List fileHash, int offset, int length) async {
    final s = _get();
    if (s is AsyncRangedFileSource) {
      return s.readRangeAsync(fileHash, offset, length);
    }
    return readRange(fileHash, offset, length);
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final s = _get();
    if (s is AsyncRangedFileSource) return s.pieceMaskAsync(fileHash, pieceSize);
    return pieceMask(fileHash, pieceSize);
  }
  @override
  Uint8List? read(Uint8List fileHash) => _get()?.read(fileHash);

  @override
  Uint8List? readRange(Uint8List fileHash, int offset, int length) {
    final s = _get();
    if (s == null) return null;
    if (s is RangedFileSource) return s.readRange(fileHash, offset, length);
    final whole = s.read(fileHash);
    if (whole == null || offset < 0 || offset >= whole.length) return null;
    final end = offset + length > whole.length ? whole.length : offset + length;
    return Uint8List.sublistView(whole, offset, end);
  }

  @override
  PieceMask? pieceMask(Uint8List fileHash, int pieceSize) {
    final s = _get();
    if (s == null) return null;
    if (s is RangedFileSource) return s.pieceMask(fileHash, pieceSize);
    final whole = s.read(fileHash);
    return whole == null ? null : PieceMask.full(whole.length, pieceSize);
  }
}

/// A frame client attached by [RnsService.attachFrameClient].
class RnsFrameClient {
  RnsFrameClient._(this.iface, this._deliver, this._detach);
  final RnsFrameInterface iface;
  final Future<void> Function(Uint8List raw) _deliver;
  final void Function() _detach;
  int framesIn = 0;

  /// One frame the client sent: a Reticulum packet.
  Future<void> deliver(Uint8List raw) {
    framesIn++;
    return _deliver(raw);
  }

  void detach() => _detach();
}

/// The packed piece list of the file at [path] ([size] bytes), worked out on
/// a worker a piece at a time; null for a file of one piece. Top-level so
/// that only the path and the size cross to the worker.
Future<Uint8List?> _pieceListOfDiskFile(String path, int size) =>
    BackgroundService.runOffThread(() async {
      final hashes =
          await pieceHashesOfFile(fs.file(path), pieceSizeForFile(size));
      return hashes.length < 2 ? null : packPieceHashes(hashes);
    });
