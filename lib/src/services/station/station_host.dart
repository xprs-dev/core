/*
 * This node as a station others visit (spec/API-HTTP.md): the one visitor
 * API, wired the same way whatever runs it, a server on a mast or a phone in
 * a pocket. Posts go in through the one receive door, reads come from the
 * archive, hosted rooms keep their keys in the group store and their traffic
 * filed and never aired.
 *
 * [stationWebChatApi] is that wiring; a host adds what only it has (where
 * settings are kept, its own network, the download page). [StationHost]
 * holds the API this node answers with, lets its owner use it as any visitor
 * does ([own], no link in between), makes the owner its administrator, and
 * answers it over Reticulum links while [serving].
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, Tier;

import '../../platform/core_host.dart';
import '../../platform/key_value_store.dart';
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../log_service.dart';
import '../preferences_service.dart';
import '../mesh/mesh_service.dart';
import '../receive/packet_gateway.dart';
import '../reticulum/rns_service.dart';
import '../people/xprs_person_copies.dart';
import '../people/xprs_people.dart';
import '../web_chat_api.dart';
import '../bridges/xprs_bridges.dart';
import '../collections/torrent_directory.dart';
import '../collections/torrent_search_io.dart';
import '../linkcards/xprs_link_cards_io.dart';
import '../xprs/xprs_bots.dart';
import '../web_chat_rns.dart';
import '../xprs/xprs_group_index.dart';
import '../xprs/xprs_group_rank_rows.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archivers_known.dart';
import '../xprs/xprs_digipeat.dart';
import '../xprs/xprs_group_act.dart';
import '../xprs/xprs_group_mirror.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_mesh_policy.dart';
import '../xprs/xprs_groups.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_monitor.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import 'station_api.dart';
import 'station_room_keep.dart';
import 'station_visitors.dart';
import 'station_visits.dart';
import '../bridges/terminal/xprs_terminal.dart';

/// The key for a callsign: what the core heard, or this node's own. A node
/// never hears its own identity, so without the fallback it could not verify
/// the acts it signs itself (XPRS.md 10.10: appointing a moderator).
Uint8List? stationKeyFor(String call) {
  final heard = XprsArchive.instance.keyResolver?.call(call);
  if (heard != null) return heard;
  // The device's own X3, which signs the rooms it founded (10.10.1).
  final dev = DeviceIdentity.instance;
  if (dev.ready && dev.isDevice(call) && dev.npub.startsWith('npub1')) {
    try {
      return Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(dev.npub)));
    } catch (_) {}
  }
  final me = MeshService.instance.tableCallsign.trim().toUpperCase().split('-').first;
  if (me.isEmpty || call.trim().toUpperCase().split('-').first != me) return null;
  final npub = ProfileService.instance.activeProfile?.npub ?? '';
  if (!npub.startsWith('npub1')) return null;
  try {
    return Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(npub)));
  } catch (_) {
    return null;
  }
}

/// The npub the station signs its rooms' acts with: the device's X3, or a
/// headless server's own profile (10.10.1).
String? _stationNpub() {
  final dev = DeviceIdentity.instance;
  if (dev.ready && dev.npub.startsWith('npub1')) return dev.npub;
  final npub = ProfileService.instance.activeProfile?.npub ?? '';
  return npub.startsWith('npub1') ? npub : null;
}

XprsPacket? _signAsStation(String canonical) {
  final p = XprsPacket.parse(canonical);
  final dev = DeviceIdentity.instance;
  final d = dev.ready ? dev.scalar : xprsProfileScalar();
  return p == null || d == null ? null : xprsSign(p, d);
}

/// [_signAsStation] on the crypto worker, for an answer that can wait for it.
Future<XprsPacket?> _signAsStationAway(String canonical) async {
  final p = XprsPacket.parse(canonical);
  final dev = DeviceIdentity.instance;
  final d = dev.ready ? dev.scalar : xprsProfileScalar();
  return p == null || d == null ? null : await xprsSignAway(p, d);
}

/// The API of a program that has torrents and is no station otherwise (the
/// `xprs` command): it proves who it is and says what it has of a torrent.
/// Everything else stays out of it, and out of the program.
WebChatApi torrentHolderApi() => WebChatApi(
    publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => const [],
    held: (_) => 0,
    receive: (_) {},
    mayAir: (_) => false,
    selfCallsign: () => XprsArchive.instance.archiverName,
    keyOf: stationKeyFor,
    appPath: () => null,
    signAsStation: _signAsStation)
  ..signAsStationAway = _signAsStationAway
  ..ownIdentity = (() =>
      XprsPublisher.instance.deviceIdentityWire() ?? XprsPublisher.instance.ownIdentityWire())
  ..torrentHeld = ((x6) => StationHost.torrentHeld?.call(x6));

/// The visitor API of this node, with hosted rooms (galleries, music, files,
/// chat rooms, forums). [store] keeps the administrator and the settings
/// across restarts; [appPath] is the download page when this copy can be
/// handed on.
WebChatApi stationWebChatApi({
  required String? Function() appPath,
  KeyValueStore? store,
  Map<String, bool> hostSwitches = const {},
  bool Function(String peer)? isLocalPeer,
}) {
  // What a bot here carries in from another network gets the same cards.
  XprsBots.instance.linkCard = xprsLinkCardJson;

  // The owner's figures of who visits: kept beside the station's settings;
  // the owners' own visits are not counted.
  StationVisitors.instance
    ..attach(store)
    ..isOwner = (c) =>
        DeviceIdentity.instance.ready && DeviceIdentity.instance.owners().contains(c);
  return WebChatApi(
      devices: () => XprsMonitor.instance.devicesForApi(),
      publicRows: archivePublicRows,
      cursor: () => XprsArchive.instance.cursor,
      filedAfter: XprsArchive.instance.filedAfter,
      held: (t) => XprsArchive.instance.countOf(types: t, undirected: true),
      // A visitor's wire is heard on `lan`, through the API: the bearer is
      // the network it came in on, and that it came through the page is the
      // core's internal flag (XprsIngest.heard `viaApi`), never a wire word.
      receive: (w) => PacketGateway.instance.receive(
          Uint8List.fromList(utf8.encode(w)),
          bearer: 'lan', lane: RxLane.datagram, viaApi: true),
      // Told where the visitor is, the wire is heard on the network it came
      // in on: only this station's own network is the LAN.
      receiveFrom: (w, {required local, required bearer}) =>
          PacketGateway.instance.receive(Uint8List.fromList(utf8.encode(w)),
              bearer: bearer,
              lane: RxLane.datagram,
              viaApi: true,
              localLink: local),
      // A visitor who proved their key is at this node's ear (12.8.1), and
      // the node may be their mailbox (12.7, 13.0.2).
      onVisitor: (call, {required local}) =>
          MeshService.instance.visitorHeard(call, local: local),
      // Who visits the page, and how often: the owner's figures.
      onPeer: StationVisitors.instance.request,
      onProven: StationVisitors.instance.proven,
      holdersOf: XprsArchive.instance.holdersFor,
      keepersOf: (c) => XprsHistoryServer.tryFor(c, selfBase: StationHost.instance.selfCall()),
      offerMailbox: MeshService.instance.offerMailbox,
      mailFor: MeshService.instance.mailFor,
      mailRows: archiveMailRows,
      // What a visitor says is kept by the archives they chose too. A page
      // posts the key of its visitor at each visit, which those archives
      // have; from the terminal it is said on purpose.
      onSaid: (wires, {required peer}) {
        if (!peer.startsWith(WebChatApi.terminalPeer) &&
            XprsPacket.parse(wires.first)?.type == 'identity') {
          return;
        }
        unawaited(XprsPersonCopies.instance.said(wires));
      },
      mayAir: XprsPublisher.instance.mayAir,
      // The station is the device (XPRS.md 12, "The archiver is a station"):
      // a phone or a desktop answers, proves a visit and signs its rooms'
      // acts as its X3, with the device key; the people on it are its
      // owners (stationOwners). A headless server's profile already is its X3.
      selfCallsign: () => XprsArchive.instance.archiverName,
      stationOwners: () => DeviceIdentity.instance.ready
          ? DeviceIdentity.instance.localOwners()
          : const <String>[],
      keyOf: stationKeyFor,
      appPath: appPath,
      // Files by reference (API-HTTP.md): the mesh's own content store.
      fileStore: () => MeshService.instance.media,
      store: store,
      hostSwitches: hostSwitches,
      isLocalPeer: isLocalPeer,
      // XPRS.md 10.10: the node is the group of its own rooms. Its key signs
      // the administrator's acts, and they go out like any of its packets.
      groups: XprsGroups.instance,
      signAsStation: _signAsStation,
      publish: (w) => unawaited(XprsPublisher.instance.publishWire(w)),
      // Rooms the node hosts (XPRS.md 10.10.1): founded by the station with
      // its own key, naming itself their chosen archiver, and run with it;
      // their traffic filed here and never aired, read back by `d:`.
      roomKeys: WebChatRoomKeys(
        found: (nick) {
          final dev = DeviceIdentity.instance;
          final d = dev.ready ? dev.scalar : xprsProfileScalar();
          final npub = _stationNpub();
          if (d == null || npub == null) return null;
          return XprsGroupAct.found(
              npub: npub,
              scalar: d,
              nick: nick,
              hold: [XprsArchive.instance.archiverName]);
        },
        scalar: (call) {
          if (!XprsGroups.instance.administers(call)) return null;
          final dev = DeviceIdentity.instance;
          return dev.ready ? dev.scalar : xprsProfileScalar();
        },
        npub: _stationNpub,
      ),
      keep: (w) {
        final p = XprsPacket.parse(w);
        if (p == null) return;
        XprsArchive.instance.admit(p, bearer: 'web', tier: Tier.self);
        // Visible to the next poll, not in twenty seconds.
        unawaited(XprsArchive.instance.flushNow());
      },
      roomCount: XprsArchive.instance.messagesTo,
      roomRows: ({required room, sinceMs, untilMs, required types, required limit}) =>
          XprsArchive.instance.query(
            sinceMs: sinceMs,
            untilMs: untilMs,
            types: types,
            to: [room],
            limit: limit,
          ),
      groupRank: (by) => xprsGroupRankRows(by),
      // A visitor's packet is not this station's: it leaves on the radios
      // and the LAN with this station in `via:` (XPRS.md, "What a station
      // passes on for somebody else says so"), or every listener reads the
      // visitor, wherever their browser is, as standing in the room.
      airVerbatim: (w) => unawaited(XprsPublisher.instance.publishWire(
          XprsPublisher.instance.relayedBy(w),
          verbatim: true,
          datagram: true)),
    )
      ..signAsStationAway = _signAsStationAway
      // The station proves a visit with the device's key binding.
      ..ownIdentity = (() =>
          XprsPublisher.instance.deviceIdentityWire() ?? XprsPublisher.instance.ownIdentityWire())
      ..groupHolders = XprsGroupRanking.instance.holdersOf
      // Who this station is on the networks it bridges to, for its owner
      // (app/docs/plan-bridges.md); the same service the app's pages read.
      ..bridges = (XprsBridges.instance..start())
      // A group a visitor reads that this station does not follow, and that
      // other archivers hold: followed as the app follows a group it opens,
      // so its posts are fetched from the holders. Only a group the ranking
      // knows of, so a visitor cannot make the station follow any name.
      ..onGroupRead = (g) {
        if (XprsArchive.instance.followedGroups.contains(g)) return;
        if (XprsGroupRanking.instance.othersHolding(g).isEmpty) return;
        RnsService.instance.followGroup(g, true);
      }
      // Link cards for the web chat page, made here as the phone's Link
      // cards wapp makes them (one maker, xprs_link_cards_io.dart).
      ..linkCard = xprsLinkCardJson
      ..torrentSearch = torrentSearchReply
      ..copies = ((who, query, body) async => StationHost.copies?.call(who, query, body))
      ..torrentHeld = ((x6) => StationHost.torrentHeld?.call(x6))
      ..archiveCards = (() => XprsHistoryServer.instance.archiveCards())
      ..torrentArchives =
          ((not) => TorrentDirectory.instance.reply(not: not, rank: torrentKeeperRank))
      // The wapps this station runs as text, played by a visitor from their
      // own device (StationText); a host without such wapps answers 404.
      ..textScreen = ((call, q) => XprsTerminal.instance.text.ask(call, q))
      // A station that shares no world map reads one through a visit to an
      // archiver that does (WebChatApi.borrowMaps).
      ..mapSources = (() async {
        final all = xprsMapSources(
          chosen: PreferencesService.instanceSync?.xprsArchivers ?? const [],
          known: [for (final k in await xprsKnownArchiversLater()) k.callsign],
        )..removeWhere(DeviceIdentity.instance.isDevice); // never itself
        LogService.instance.add('station: no world map of its own; asking ${all.take(8).join(', ')}');
        return all;
      })
      ..visitGet = (station, path, headers) async {
        final v = await StationVisits.instance.to(station);
        final r = await v?.call('GET', path, const {}, null, headers);
        if (r == null && !path.startsWith(WebChatApi.filePath)) {
          LogService.instance.add('station: $station did not answer $path '
              '(${StationVisits.instance.faultOf(station)})');
        }
        if (r == null) return null;
        // A JSON answer comes parsed; the API's caller reads bytes.
        final bytes = r.bytes ??
            (r.json.isEmpty ? null : Uint8List.fromList(utf8.encode(jsonEncode(r.json))));
        return (status: r.status, bytes: bytes, headers: r.headers);
      }
      // A file kept over the station API is advertised, with its piece list
      // when it has one (RnsService.dhtPublish): this station is a holder
      // other stations can find, not only the one a visitor happened to ask.
      ..fileKept = (shaHex) {
        try {
          unawaited(RnsService.instance
              .dhtPublish(Uint8List.fromList(HEX.decode(shaHex))));
        } catch (e) {
          LogService.instance.add('station: advertising a kept file failed: $e');
        }
      }
      // Who says an identity is theirs (XPRS.md 6.3.3): only a signed
      // statement, and only a person with a callsign. A Mini App finds the
      // person behind the Telegram account that opened it this way.
      ..provenOwner = ((idtype, data) => XprsPeople.instance.ownerOf(idtype, data) != null)
      ..statedBy = (idtype, data) {
        final people = XprsPeople.instance;
        final owner = people.ownerOf(idtype, data);
        return [
          for (final h in owner != null
              ? [owner]
              : people.holders(idtype, data, min: XprsIdEvidence.signed, people: true))
            ...people.valuesOf(h, XprsIdType.callsign).take(1).map((c) => c.trim().toUpperCase()),
        ];
      };
}

class StationHost {
  StationHost._();
  static final StationHost instance = StationHost._();

  WebChatApi? _api;
  bool _wired = false;
  StationVisit? _own;
  bool _claim = false, _profileHeard = false;

  /// Whether visitors are answered over Reticulum links now. The handlers
  /// stay registered either way: off, a visitor is told at once (nil proof,
  /// 404) rather than left to time out.
  bool serving = false;

  int answered = 0, refused = 0;

  /// The API this node answers with. The host builds it
  /// ([stationWebChatApi]) and hands it here once.
  WebChatApi? get api => _api;
  set api(WebChatApi? a) {
    _api = a;
    _own = null;
    if (a == null) return;
    // A hosted room's history goes only to whom the API says may read it.
    XprsHistoryServer.instance.hostedRoom = a.roomServable;
    XprsHistoryServer.instance.roomPeers = a.roomPeers;
  }

  /* ---- the archiver its administrator runs ---------------------------------
     A server and a phone are the same archiver: what the administrator sets
     in Administration (who reaches this station, which stations it trusts)
     and the rooms it shares with other stations work the same on both. The
     host calls [run] once, after the core is up, with the API it answers
     with. */

  bool _running = false;
  int _passAt = 0;
  String _meshSaid = '';

  /// Apply the administrator's mesh settings now and whenever they change,
  /// keep shared rooms in step with their peers (XPRS.md 10.10.1), and let
  /// the node verify its own acts by its own key. Once; a second call is
  /// ignored.
  void run(WebChatApi a) {
    api = a;
    if (_running) return;
    _running = true;
    // A station with no world map asks again when an archiver becomes known.
    xprsArchiverNews.addListener(() => api?.archiversChanged());
    final heard = XprsGroups.instance.keyResolver;
    XprsGroups.instance.keyResolver = (c) => heard?.call(c) ?? stationKeyFor(c);
    applyMesh(a.settings);
    a.onSettings = applyMesh;
    // The SSH door (app/docs/plan-ssh.md), as the owner set it.
    unawaited(XprsTerminal.instance.apply());
    final mirror = XprsGroupMirror.instance;
    mirror.store = a.store;
    mirror.selfCallsign = selfCall;
    // The rooms it shares, and every group this person is in, kept in step
    // with that group's chosen archivers: only what they recorded counts as
    // the admin's (XPRS.md 10.6.1).
    mirror.pairs = () => [
          ...a.mirrorPairs(),
          for (final w in XprsGroups.instance
              .witnessPairs(XprsArchive.instance.selfCallsign))
            MirrorPair(
                group: w.group,
                peer: w.peer,
                asker: XprsArchive.instance.selfCallsign),
        ];
    mirror.haveKey = (g) => XprsGroups.instance.foundingOf(g) != null;
    mirror.onMeshRoom = a.autoMirror;
    a.onSync = mirror.poke;
    // Every archive of the people whose rooms these are keeps them as well.
    _keep = StationRoomKeep(
        api: a,
        store: a.store,
        self: selfCall,
        holdersOf: XprsArchive.instance.holdersFor,
        visit: (to) async {
          final d = DeviceIdentity.instance;
          final key = d.ready ? d.scalar : xprsProfileScalar();
          if (key == null) return null;
          return StationVisits.instance.toAs(
              to,
              StationVisitor(
                  call: selfCall().toUpperCase().split('-').first,
                  identityWire: () =>
                      XprsPublisher.instance.deviceIdentityWire() ??
                      XprsPublisher.instance.ownIdentityWire(),
                  sign: (w) {
                    final p = XprsPacket.parse(w);
                    return p == null ? null : xprsSign(p, key).encode();
                  }));
        });
    a.foundingWire = (room) {
      final id = XprsGroups.instance.foundingOf(room)?.id;
      if (id == null) return null;
      for (final r in XprsArchive.instance.query(from: room, types: const ['identity'], limit: 20)) {
        if (r['id'] == id) return '${r['wire']}';
      }
      return null;
    };
    // One of them is enough: the others learn it from that one (12.9.9).
    a.onRoomSaid = (wires, keepers) => unawaited(() async {
          for (final k in keepers) {
            var all = true;
            for (final w in wires) {
              all = all && await XprsPublisher.instance.handTo(k, w);
            }
            if (all) return;
          }
        }());
    final prevResult = XprsIngest.onResult;
    XprsIngest.onResult = (p) {
      prevResult?.call(p);
      mirror.onResult(p);
    };
    final prevHeard = XprsIngest.onHeardAny;
    XprsIngest.onHeardAny = (p) {
      prevHeard?.call(p);
      mirror.noteHeard(p);
    };
    final prevAsked = XprsIngest.askedFor;
    XprsIngest.askedFor = (p) => (prevAsked?.call(p) ?? false) || mirror.askedFor(p);
    // A replayed act signed by somebody this station never heard (a
    // moderator who only ever visited the peer): ask the peer for their key.
    final prevUnknown = XprsGroups.instance.onUnknownSigner;
    XprsGroups.instance.onUnknownSigner = (c) {
      prevUnknown?.call(c);
      mirror.unknownSigner(c);
    };
    // Once a minute at most, on the host's heartbeat (a phone's survives
    // the screen going off; a Dart timer would not): a mesh group's roster
    // moves as acts arrive, and the mirror asks its peers.
    CoreHost.keepAlive.addTickListener(_pass);
  }

  void _pass() {
    final a = _api;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (a == null || now - _passAt < 60000) return;
    _passAt = now;
    applyMesh(a.settings);
    unawaited(XprsGroupMirror.instance.tick());
    unawaited(_keep?.pass());
  }

  StationRoomKeep? _keep;

  /// The administrator's mesh settings (docs/plan-mesh-trust.md) as the one
  /// snapshot the receive door, the digipeater and the history server read.
  void applyMesh(Map<String, Object> settings) {
    final a = _api;
    final followed = <String>{};
    for (final c in xprsCallsignList(settings['follow'])) {
      if (c.startsWith('NPUB1')) {
        try {
          followed.add('X1${NostrCrypto.deriveCallsign(NostrCrypto.decodeNpub(c.toLowerCase()))}');
        } catch (_) {
          // not an npub after all: the API checked the shape, not the checksum
        }
      } else {
        followed.add(c);
      }
    }
    // The trusted stations: the administrator's list, or the mesh group's
    // roster, which changes as acts arrive.
    final policy = XprsMeshPolicy.fromSettings(settings,
        followed: followed, peers: a?.trustedSet() ?? const {});
    XprsIngest.mesh = policy;
    XprsArchive.instance.followed = followed;
    XprsDigipeater.admits = XprsIngest.meshAdmits;
    XprsHistoryServer.trusted = policy.named ? policy.peers.contains : null;
    final said = 'alerts=${settings['reach_alerts']} posts=${settings['reach_posts']} '
        'chat=${settings['reach_chat']} mode=${settings['peers_mode']} '
        'peers=${policy.peers.join(',')} followed=${followed.length}';
    if (said != _meshSaid) {
      _meshSaid = said;
      LogService.instance.add('station: mesh $said');
    }
  }

  /// This node's own API as its owner uses it: the calls any visitor makes,
  /// answered here with no link in between, from the node's own network.
  StationVisit? own() {
    final a = _api;
    if (a == null) return null;
    return _own ??= StationVisit(
      selfCall().toUpperCase().split('-').first,
      stationRequestCarrier((data) => webChatLinkAnswer(a, data, 'self')),
      visitor: visitor(),
    );
  }

  /// Test seams. [selfCall] is this station's name: the device's X3 on a
  /// phone or a desktop (XprsArchive.archiverName), never the person on it.
  String Function() selfCall = () => XprsArchive.instance.archiverName;
  StationVisitor? Function() visitor = () => StationVisits.instance.visitor();

  /// The owner is the administrator: claimed the first time, before anybody
  /// on the node's network could. True when the owner holds it.
  Future<bool> ensureOwner() async {
    final v = own();
    final s = await v?.session();
    if (v == null || s == null) return false;
    final st = await v.call('GET', '/api/admin', {'session': s});
    if (st?.json['you'] == true) return true;
    if (st?.json['claimable'] != true) {
      LogService.instance.add('station: another key administers this node (${st?.json['admin']})');
      return false;
    }
    final r = await v.call('POST', '/api/admin', const {},
        Uint8List.fromList(utf8.encode(jsonEncode({'action': 'claim', 'session': s}))));
    final ok = r != null && r.ok;
    LogService.instance.add(ok ? 'station: its owner administers it' : 'station: the owner could not claim it (${r?.status})');
    return ok;
  }

  /// Compares copies with another archive of the same people
  /// (XprsTriplicate, set when it starts).
  static Future<Map<String, dynamic>?> Function(
      String who, Map<String, String> query, Map<String, dynamic>? body)? copies;

  /// What this device has of torrent [x6] (XprsCollectionShelf, once it runs). A
  /// seam and not an import: this file is in the web build, and the shelf is not.
  static Map<String, dynamic>? Function(String x6)? torrentHeld;

  /// This station announces itself as an archive for everybody.
  static bool Function() isArchive =
      () => PreferencesService.instanceSync?.xprsPublicArchiver ?? false;

  /// A question to the archive (what it keeps, a file, a key session, a
  /// packet left with it), not to the page or the rooms of its owner.
  ///
  /// The switch of the page used to close this too: a phone announced
  /// `serve:archive`, other archives came to it, and were told "not here"
  /// (three of the twelve asked on 2026-12-29). Who announces an archive
  /// answers as one.
  static bool asksArchive(Object? data) {
    final p = data is Map ? '${data['p'] ?? ''}' : '';
    return p.startsWith('/api/xprs/') || p == '/api/session' || p == '/api/services';
  }

  /// Answer visitors over Reticulum links, or stop. Needs [api].
  ///
  /// [claim]: the owner of this device becomes the administrator first (a
  /// phone). A server is claimed by its operator from a phone in the room
  /// instead, so it passes false.
  Future<void> serve(bool on, {bool claim = true}) async {
    _claim = on && claim;
    if (!_profileHeard) {
      // The person on this device can come later than the station: a first
      // start serves before the profile is made, and the claim then had no
      // key to claim with, and the visit kept that keyless visitor. Every
      // change of who is on the air drops it, and claims again while the
      // owner is to administer it.
      _profileHeard = true;
      ProfileService.instance.wireCallsignNotifier.addListener(() {
        _own = null;
        if (_claim && _api != null &&
            ProfileService.instance.wireCallsignNotifier.value.isNotEmpty) {
          unawaited(ensureOwner());
        }
      });
    }
    if (on && claim && _api != null) await ensureOwner();
    serving = on && _api != null;
    if (!_wired && _api != null) {
      _wired = true;
      final rns = RnsService.instance;
      rns.serveRequests(kXprsApiRequestPath, (data, link) async {
        final a = _api;
        if (a == null || !(serving || (isArchive() && asksArchive(data)))) {
          refused++;
          return {'s': 404, 't': 'application/json', 'b': utf8.encode('{"ok":false,"error":"not here"}')};
        }
        answered++;
        return webChatLinkAnswer(a, data, 'rns:${_hex(link.linkId)}');
      });
      rns.serveRequests(kXprsProveRequestPath, (data, link) async {
        final a = _api;
        if (a == null || !(serving || isArchive())) return null;
        return webChatLinkProof(a, data, link.linkId);
      });
    }
    LogService.instance.add(serving
        ? 'station: answering visitors over Reticulum'
        : 'station: not answering visitors');
  }

  static String _hex(List<int>? b) =>
      (b ?? const <int>[]).take(8).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
