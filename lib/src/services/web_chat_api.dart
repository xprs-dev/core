/*
 * The station API a visitor's browser gets from this phone: just enough of
 * spec/API-HTTP.md for the web chat page (the sibling repo `portal`), and
 * nothing else.
 *
 * It is NOT the remote API. That one is loopback-only, off by default, and
 * switches bearers and administers groups; this one faces whoever joined the
 * hotspot, so it is an allowlist of three reads and one write, with the rules
 * that makes safe on a phone that holds its owner's mail:
 *
 *   GET  /api/services      what this host offers: which tabs, and `app`
 *   GET  /api/xprs/history  PUBLIC rows only (no `d:`, no mail, no group)
 *   POST /api/xprs/send     a finished wire the visitor signed in the browser
 *   GET/POST /api/admin     the station's administrator and their settings
 *   GET/POST /api/xprs/file/<ref>  a file by its content reference (XPRS.md
 *                           7.7): read when held and public, stored when the
 *                           bytes hash to the reference
 *
 * The administrator is a visitor who proved their key (a session, below).
 * A station with none lets the first such visitor ON ITS OWN NETWORK claim
 * it: that is the moment after a board is flashed or a server installed. A
 * visitor from the internet cannot, or the first stranger to find a public
 * station would own it. The settings say what visitors from outside the
 * station's network may see and who may post.
 *
 * Moderation is XPRS.md 10.10: the station is the group of its own rooms
 * (`d:` its callsign), its key signs the admin's acts (appoint, dismiss,
 * lift), and moderators sign theirs in the browser and post them like any
 * wire: `r:<id> remove:message` and `revoke:<call> [until:]`. The replay is
 * the core's XprsGroups, the one every closed group uses.
 *
 * Rooms the station hosts (XPRS.md 10.10.1) are closed groups whose key the
 * station holds: created by the administrator, public or private, posted to
 * through the station and filed here, never aired. Alerts (10.10.2) are the
 * `t:warning` and `t:info` the station holds; posting one through it is for
 * moderators and the administrator unless the administrator opens it.
 *
 * The browser holds the key and signs; this host never sees a private key and
 * never signs for the visitor. A wire is refused unless it is signed, is not
 * written as this station, is one of the few types a visitor may post, and
 * fits the packet. What it accepts goes through the core's one receive door
 * (the callback below); the bridge carries it on, so the rest of the mesh sees
 * the visitor's own packet, with the visitor's own signature.
 *
 * Pure over its callbacks (no sockets, no singletons) so every rule is tested
 * without a phone; ShareAppService is the socket half.
 */
import 'bridges/email/xprs_email_bridge.dart';
import 'xprs/xprs_presence.dart' show xprsKindOf;
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show HostedUpload, MediaArchive;

import '../platform/key_value_store.dart';
import '../util/observable.dart';
import 'folders/disk_folder.dart' show readFileRange;

import 'xprs/xprs_lxmf_bridge.dart';
import 'xprs/xprs_profiles.dart';
import 'xprs/xprs_group_act.dart' show xprsGroupNickShown;
import 'xprs/xprs_group_index.dart';
import 'xprs/xprs_archive.dart' show XprsArchive;
import 'xprs/xprs_file_acl.dart' show XprsFileAcl, XprsFileScope;
import 'xprs/xprs_files.dart' show XprsFileServer, XprsHeldFile, xprsFileSha, xprsFileExt;
import 'xprs/xprs_folder.dart' show xprsFileRefOf, xprsFileShaOf;
import 'xprs/xprs_group_mirror.dart';
import 'xprs/xprs_groups.dart';
import 'xprs/xprs_copies.dart';
import 'xprs/xprs_hosting.dart';
import 'xprs/xprs_id.dart';
import 'names/names_keeper.dart';
import 'xprs/xprs_history_server.dart' show XprsHistoryServer;
import 'xprs/xprs_origin.dart' show xprsStaysHere;
import 'xprs/xprs_packet.dart';
import 'xprs/xprs_parts.dart';
import 'xprs/xprs_open_group_mods.dart';
import 'xprs/xprs_public_moderators.dart';
import 'xprs/xprs_mesh_policy.dart';
import 'xprs/xprs_sig.dart';
import 'web_chat_forum.dart';
import 'bridges/xprs_bridges.dart';
import 'xprs/xprs_shared_position.dart'
    show XprsSharedPosition, kXprsPosRangesM, xprsParseLatLon;
import 'xprs/xprs_vocab.dart' show xprsParseTs, xprsScope, XprsScope;

/// How a station founds and runs the rooms it hosts (XPRS.md 10.10.1): a
/// room is a group the station founded with its own key, naming itself as
/// its chosen archiver, and administers with that key. No room has a key.
class WebChatRoomKeys {
  const WebChatRoomKeys(
      {required this.found, required this.scalar, required this.npub});

  /// The founding of a new room named [nick], signed by the station; its
  /// `f:` is the room's `X5`. Null when nothing could be signed.
  final XprsPacket? Function(String nick) found;

  /// The station's own private scalar, when it is the admin of [call] now;
  /// null otherwise.
  final BigInt? Function(String call) scalar;

  /// The station's own npub, which a room's later identities name in `k:`.
  final String? Function() npub;
}

/// One answer: a status and a JSON body.
/// Where the internet reaches a station's web chat (WebChatApi.addresses):
/// the addresses that work now and the names not yet shown reachable.
class WebAddresses {
  const WebAddresses({
    this.urls = const [],
    this.pending = const [],
    this.rnsPort,
    this.rnsOpen,
    this.dial,
  });
  final List<String> urls;
  final List<String> pending;

  /// The XPRS/Reticulum TCP port this station listens on (13.4), whether it
  /// was reached there from outside (null: not tested yet), and the `dial:`
  /// it announces because of it (null: none).
  final int? rnsPort;
  final bool? rnsOpen;
  final String? dial;
}

/// An upload under way ([WebChatApi.beginFilePut]): [reply] set means it was
/// refused before a byte was read.
class WebChatUpload {
  WebChatUpload._(this.reply, this._begin, this._cap, this._ref, [this._kept]);
  final void Function()? _kept;
  final WebChatReply? reply;

  /// Opens the upload in the store, on its worker (hashing and writing the
  /// pieces on the isolate that serves held every other visitor).
  final Future<HostedUpload?> Function()? _begin;
  Future<HostedUpload?>? _opening;
  final int _cap;
  final String _ref;
  int _size = 0;
  bool _over = false;

  Future<HostedUpload?> _w() => _opening ??= (_begin?.call() ?? Future.value(null));

  /// One piece of the body, in order; wait for it before the next.
  Future<void> add(List<int> chunk) async {
    if (_begin == null || _over) return;
    final w = await _w();
    if (w == null || _over) return;
    if (_size + chunk.length > _cap) {
      _over = true;
      await w.abort();
      return;
    }
    _size += chunk.length;
    await w.add(chunk);
  }

  /// Files it when its bytes hash to the reference.
  Future<WebChatReply> finish() async {
    if (reply != null) return reply!;
    if (_over) return const WebChatReply(413, {'ok': false, 'error': 'larger than this station keeps'});
    final w = await _w();
    if (w == null) return const WebChatReply(503, {'ok': false, 'error': 'no file store yet'});
    if (_size == 0) {
      await w.abort();
      return const WebChatReply(400, {'ok': false, 'error': 'no bytes'});
    }
    final sha = xprsFileSha(_ref);
    final want = sha == null ? null : base64Url.encode(HEX.decode(sha)).replaceAll('=', '');
    final key = await w.finish(expectKey: want);
    if (key == null) {
      return const WebChatReply(400, {'ok': false, 'error': 'the bytes do not match the reference'});
    }
    _kept?.call();
    return WebChatReply(200, {'ok': true, 'ref': _ref, 'size': _size});
  }

  /// The client went away.
  Future<void> abort() async {
    if (_opening != null) await (await _opening)?.abort();
  }
}

/// A held file to stream ([WebChatApi.openFile]).
class WebChatFile {
  WebChatFile._(this.reply, this.size, this.contentType, this.headers, this._read);
  final WebChatReply? reply;
  final int size;
  final String contentType;
  final Map<String, String> headers;
  final FutureOr<Uint8List?> Function(int offset, int length)? _read;

  /// A part of the file: at once from disk or the store, later from a file
  /// read in a worker (a collection's).
  Future<Uint8List?> read(int offset, int length) async =>
      _read?.call(offset, length);
}

class WebChatReply {
  final int status;
  final Map<String, dynamic> json;

  /// A body that is not JSON (a file by reference): its bytes, its type and
  /// the headers that go with it. The socket half writes these instead.
  final Uint8List? bytes;
  final String? contentType;
  final Map<String, String> headers;
  const WebChatReply(this.status, this.json)
      : bytes = null,
        contentType = null,
        headers = const {};
  const WebChatReply.bytes(this.status, Uint8List this.bytes, String this.contentType,
      {this.headers = const {}})
      : json = const {};
}

class WebChatApi {
  /// Rows of [types] that are PUBLIC (undirected), newest first.
  final List<Map<String, dynamic>> Function(
      {int? sinceMs,
      int? untilMs,
      required List<String> types,
      String? from,
      String? visitor,
      String? room,
      required int limit}) publicRows;

  /// How many public rows the archive holds (the page's "N packets held").
  final int Function(List<String> types) held;

  /// A visitor's wire, to the core's receive door as heard on the hotspot.
  /// That is all: carrying it on to the other bearers is the bridge's and the
  /// digipeater's job, under the owner's policy and the hop budget, the same
  /// as for a packet heard on any other bearer.
  final void Function(String wire) receive;

  /// The same door, told where the visitor is: `local` says the browser is
  /// on this station's own network ([isLocalPeer]), and `bearer` is the
  /// network the words came in on ([visitorBearer]): `lan` only from this
  /// station's own network, `rns` from a browser over a Reticulum link,
  /// `internet` from anywhere else. Used instead of [receive] when set. The
  /// host hands it to the gateway through the API (`viaApi: true,
  /// localLink: local`, XprsIngest.heard): a hearing from its own network is
  /// radio truth for the gossip's durable layer while one from across the
  /// internet is a live sighting only (12.9.4), and is never filed, shown or
  /// repeated as heard on the LAN.
  final void Function(String wire, {required bool local, required String bearer})?
      receiveFrom;

  /// A visitor proved their key (`POST /api/session`): the host hears them
  /// on `lan` through the API without a packet (MeshService.visitorHeard),
  /// so they are in `hears:` and a holder of their mail learns where they are.
  final void Function(String call, {required bool local})? onVisitor;

  /// Every request at this door, by peer (StationVisitors counts visits),
  /// and a peer's proof of who it is.
  final void Function(String peer)? onPeer;
  final void Function(String peer, String call)? onProven;

  /// Who holds mail for a callsign, in preference order (13.12,
  /// XprsArchive.holdersFor): the session reply's `holders`. A visitor this
  /// station serves and who has not declared yet is held here.
  final List<String> Function(String call)? holdersOf;

  /// The archivers that keep a callsign's words, best first (12.9, the
  /// redirect a `cmd:history` miss names in `m:try`: its declared holders,
  /// the archivers whose directories list it, where gossip saw it). Never
  /// this station. A history read for one `call=` answers it as `try`, so a
  /// visitor finds that person's archivers when their own devices are off.
  final List<String> Function(String call)? keepersOf;

  /// Offer this station as the visitor's mailbox (12.7): the station's
  /// callsign when it is a public archiver with room (13.0.2), else null.
  /// Asked only for a visitor with no holder; the page then declares it with
  /// a signed `t:mailbox hold:` posted through `/api/xprs/send`.
  final String? Function(String call)? offerMailbox;

  /// What this station holds that was said to [call] or by them to one other
  /// callsign or address, newest first; null: taken out of [publicRows].
  final List<Map<String, dynamic>> Function(
      {required String call, int? sinceMs, int? untilMs, required int limit})? mailRows;

  /// A visitor said something and it was taken: the packet, or the parts of
  /// it. The host hands copies to the archives they chose (XprsPersonCopies).
  final void Function(List<String> wires, {required String peer})? onSaid;

  /// How many packets this station holds for a callsign and would hand over
  /// (9.12.3's `q:mail`): the session reply's `mail`.
  final int Function(String call)? mailFor;

  /// Whether the core would air this packet (a closed group this station
  /// does not belong to is not ours to post into).
  final bool Function(XprsPacket p) mayAir;

  /// This station's own callsign, which a visitor must never write as `f:`.
  /// On a phone or a desktop it is the device's `X3`, not the person's `X1`.
  final String Function() selfCallsign;

  /// The people this station belongs to, when it is a device that people
  /// use (their `X1`s, XPRS.md 11.9): they run it, so they are its staff,
  /// and a visitor may not write as them either (the publisher would sign
  /// an unsigned wire in their name). Empty on a station that is its own
  /// identity (a server).
  final List<String> Function() stationOwners;

  /// The key a callsign is bound to, when this station has heard one.
  final Uint8List? Function(String baseCallsign) keyOf;

  /// The path of the download page, or null when this copy cannot be handed
  /// on (an app store install in pieces).
  final String? Function() appPath;

  final DateTime Function() now;

  /// Where the administrator and the settings are kept. Null: in memory
  /// (they last until the host restarts).
  final KeyValueStore? store;

  /// Switches the HOST defines and reads for itself, name -> default: the
  /// server edition's `auto_update`. The administrator sets one like any
  /// setting (true or false), the station stores it with the others and
  /// reports it in `settings`; the host reads it back from [store] under
  /// [settingsKey]. A station without the switch refuses the name.
  final Map<String, bool> hostSwitches;

  /// Whether a visitor's address is on this station's own network. Default
  /// [isPrivateAddress]; a host that knows its own public prefixes (an IPv6
  /// LAN has no private addresses) widens it.
  final bool Function(String peer) isLocalPeer;

  /// The network a visitor at [peer] reached this station on: `lan` for its
  /// own network, `rns` for a browser over a Reticulum link (the gateway's
  /// `rns:<link>` peer), `internet` for any other address. A visitor from
  /// across the internet is never "heard on the LAN".
  String visitorBearer(String peer) => isLocalPeer(peer)
      ? 'lan'
      : peer.startsWith('rns:')
          ? 'rns'
          : 'internet';

  /// The moderation record (XPRS.md 10.10). Null: no moderation here.
  final XprsGroups? groups;

  /// Sign a canonical wire as this station, or null when it cannot (no key).
  final XprsPacket? Function(String canonical)? signAsStation;

  /// [signAsStation] on the crypto worker, where the host has one.
  Future<XprsPacket?> Function(String canonical)? signAsStationAway;

  /// Who this station hears (`GET /api/xprs/devices`): the rows of
  /// `XprsMonitor.devicesForApi`. Null on a host that hears nothing itself.
  final List<Map<String, dynamic>> Function()? devices;

  /// Who this station is on the networks it bridges to, for its
  /// administrator (app/docs/plan-bridges.md): `GET /api/admin` carries its
  /// state, `POST` its `bridges.*` actions. Null: not offered on this host.
  XprsBridges? bridges;

  /// This station's own signed `t:identity`, for a host whose archive does
  /// not hold one (the proof of `/xprs/prove`).
  String? Function()? ownIdentity;

  /// Air a wire this station signed (its own moderation acts).
  final void Function(String wire)? publish;

  /// Air a visitor's wire exactly as they signed it. The station is the only
  /// link the page has: what it hands in goes out once, by the publisher's
  /// path choice, and does not wait in the digipeater's best-effort queue
  /// (13.2.1), which a busy station overflows.
  final void Function(String wire)? airVerbatim;

  /// The host's hook to ask a shared room's peers now (XprsGroupMirror.poke):
  /// the administrator pressed Sync, or just mirrored a room.
  void Function(String group)? onSync;

  /// Hosted rooms (10.10.1): their keys, filing a packet without airing it,
  /// and reading a room's rows back. All three, or no hosted rooms.
  final WebChatRoomKeys? roomKeys;
  final void Function(String wire)? keep;
  final List<Map<String, dynamic>> Function(
      {required String room,
      int? sinceMs,
      int? untilMs,
      required List<String> types,
      required int limit})? roomRows;

  /// Where the store's filing stands, and the identifiers filed after such a
  /// mark (null when it cannot say): `cursor` in a listing and `after` in
  /// the next ask (spec/API-HTTP.md), so that a page asking again is told
  /// only what this station took in since. Both, or neither.
  final String Function()? cursor;
  final Set<String>? Function(String cursor)? filedAfter;

  /// How many messages this station holds for a room (a group's callsign or
  /// name): a number asked of the store, never a page counted.
  final int Function(String room)? roomCount;

  /// Public groups ranked across this station's archivers (XPRS.md 12.9.7):
  /// `GET /api/xprs/groups?by=`. Null where the host keeps no ranking.
  final ({int sources, List<Map<String, Object?>> rows}) Function(String by)?
      groupRank;

  /// A link card for the web chat page (`GET /api/linkcard?url=&session=`):
  /// the page's title, summary, site and picture, made by this station so
  /// the browser never contacts the site and the card travels in the message
  /// as the app's does. `{ok:true, url, title, summary, site, file?}` or
  /// `{ok:false, error}`. Null on a host without the internet (a board): the
  /// page then sends a link with no card. See xprsLinkCardJson.
  Future<Map<String, dynamic>> Function(String url)? linkCard;

  /// Torrents and files by words, from the lists this archive indexes
  /// (`GET /api/xprs/torrents?q=&n=`). Null, or answering null, where nothing
  /// is indexed.
  Future<Map<String, dynamic>?> Function(String q, int n)? torrentSearch;

  /// The signed packets that say who the other archives are and how to reach
  /// them (`GET /api/xprs/archives`).
  List<String> Function()? archiveCards;

  /// Two archives of the same people compare their copies and exchange what one
  /// of them lacks (XPRS.md 12.9.9, `/api/xprs/copies`): [who] proved the key
  /// of an archive. Null refuses. See XprsTriplicate.
  Future<Map<String, dynamic>?> Function(
      String who, Map<String, String> query, Map<String, dynamic>? body)? copies;

  /// What this device has of torrent [x6], for whoever follows it and picks
  /// what is rare (`GET /api/xprs/torrents?holds=`); null: nothing to say.
  Map<String, dynamic>? Function(String x6)? torrentHeld;

  /// Which archives answer for the torrents this one knows of, without those in
  /// `not` (`GET /api/xprs/torrents?archives=1&not=`). Null where no archive is.
  Map<String, dynamic> Function(Set<String> not)? torrentArchives;

  /// The text screen of a wapp this station runs, for a visitor who proved
  /// their key (`POST /api/text`, body `{session, wapp, id?, lock?, cols?,
  /// rows?, in?, wait?}`): what they typed goes in, what the shell wrote
  /// comes back as `{ok, id, out, ended}` (StationText). Null on a host
  /// that runs no wapps as text.
  Future<(int, Map<String, dynamic>)> Function(String call, Map<String, dynamic> ask)? textScreen;

  /// Cards asked per session in the current minute: a visitor may not turn
  /// this station into a fetcher of anything at any rate.
  final Map<String, ({int minute, int n})> _cardsAsked = {};
  static const int cardsPerMinute = 20;

  /// The archivers that list one group in their index (12.9.7):
  /// `GET /api/xprs/groups?g=<name or X5 callsign>`. What a link to a group
  /// is resolved with. Null where the host keeps no ranking.
  List<String> Function(String group)? groupHolders;

  /// A visitor read [group] (`/api/xprs/history?room=<group>`). The host
  /// makes the station keep and fetch it as a reader would in the app: a
  /// page opened from the ranking or a link on a station that never kept the
  /// group was empty while its holders served it to others. Called with
  /// every read; the host decides whether it is new (a lookup). Null where
  /// the host fetches nothing.
  void Function(String group)? onGroupRead;

  /// Another station's API, for a world map this one does not hold: a GET
  /// of [path] with [headers] at [station] (a visit over Reticulum), as its
  /// status, bytes and headers; null when it was not reached. Null where
  /// the host makes no visits.
  Future<({int status, Uint8List? bytes, Map<String, String> headers})?> Function(
      String station, String path, Map<String, String> headers)? visitGet;

  /// Stations a world map may be borrowed from, in the order they are
  /// asked: the archivers this device chose, then the ones it knows in
  /// choosing order (docs/archiver.md, "Anything a person looks for ... is
  /// asked of the archivers"; never the heard table). The station the map
  /// came from last time is put first here.
  FutureOr<List<String>> Function()? mapSources;

  WebChatApi({
    required this.publicRows,
    required this.held,
    required this.receive,
    required this.mayAir,
    required this.selfCallsign,
    this.stationOwners = _noOwners,
    required this.keyOf,
    required this.appPath,
    DateTime Function()? now,
    this.store,
    this.hostSwitches = const {},
    bool Function(String peer)? isLocalPeer,
    this.groups,
    this.signAsStation,
    this.devices,
    this.publish,
    this.roomKeys,
    this.keep,
    this.roomRows,
    this.roomCount,
    this.cursor,
    this.filedAfter,
    this.groupRank,
    this.airVerbatim,
    this.fileStore,
    this.fileMax = defaultFileMax,
    this.staffFileMax = defaultStaffFileMax,
    this.receiveFrom,
    this.onVisitor,
    this.onPeer,
    this.onProven,
    this.holdersOf,
    this.keepersOf,
    this.offerMailbox,
    this.mailFor,
    this.mailRows,
    this.onSaid,
  })  : now = now ?? DateTime.now,
        // `self` is the node's own owner through its own API
        // (StationHost.own): at home by definition, whatever the host's rule.
        isLocalPeer = ((p) => p == 'self' || (isLocalPeer ?? isPrivateAddress)(p)) {
    // A public room's files are anybody's, over the mesh too (11.2).
    XprsFileAcl.instance.openGroup =
        (g) => _hostedRoom(g) != null && _rooms[_base(g)]?['visibility'] != 'private';
    // A private room this station hosts is never in its groups index
    // (12.9.7): its posts are in the clear here, served to members only.
    XprsGroupIndex.instance.hostedPrivate =
        (g) => _hostedRoom(g) != null && _rooms[_base(g)]?['visibility'] == 'private';
    _placeFromOlderPage();
  }

  static final RegExp _posRe = RegExp(r'^-?\d{1,3}(\.\d{1,5})?,-?\d{1,3}(\.\d{1,5})?$');

  /// A place set by an older page (`pos`/`acc` as the beacon carried them,
  /// `page_pos` as "lat,lon,radius_km") becomes the owner's choice in the
  /// one system the app uses (XprsSharedPosition): its owner had chosen to
  /// share, so sharing stays on, at the finest of the app's ranges that is
  /// not finer than theirs (25 km is 100 km). Done once; the old keys go.
  void _placeFromOlderPage() {
    final raw = _json(_kSettings);
    final pos = '${raw['pos'] ?? ''}';
    final page = '${raw['page_pos'] ?? ''}';
    if (pos.isEmpty && page.isEmpty) return;
    final sp = XprsSharedPosition.instance;
    final at = xprsParseLatLon(page.split(',').take(2).join(',')) ?? xprsParseLatLon(pos);
    if (at != null && !sp.chosen()) {
      final a = raw['acc'];
      final km = page.split(',').length == 3 ? double.tryParse(page.split(',')[2]) : null;
      final wantM = km != null ? (km * 1000).round() : (a is int ? a : 0);
      final range = kXprsPosRangesM.reversed
          .firstWhere((r) => r >= wantM, orElse: () => kXprsPosRangesM.first);
      sp.choose(
          share: true,
          fixed: '${at.lat.toStringAsFixed(5)},${at.lon.toStringAsFixed(5)}',
          radiusM: range);
      unawaited(sp.refresh());
    }
    raw..remove('pos')..remove('acc')..remove('page_pos');
    _save(_kSettings, jsonEncode(raw));
  }

  /// Where this station is, as its administrator sees it on the page: the
  /// app's own choice (XprsSharedPosition), the exact point included. Only
  /// the administrator is shown this; everyone else gets what is aired.
  Map<String, Object> get _placeSettings {
    final sp = XprsSharedPosition.instance;
    return {
      'pos_share': sp.enabled(),
      'pos_chosen': sp.chosen(),
      'pos_at': sp.fixed(),
      'pos_range': sp.radiusM(),
    };
  }

  /// Whether this host tells a visitor where their mail is kept and how much
  /// waits (`holders`, `mail` on `/api/session`; `page.mailbox`).
  bool get _mailboxWired => holdersOf != null && mailFor != null;

  /// What a visitor may read: conversation, not machinery. An identity is a
  /// public broadcast and is how a browser finds the key a callsign is bound
  /// to, to seal to it or to open what it sealed.
  /// Rooms that are collections (API-HTTP.md): folders of items, added by
  /// the room's staff, liked by its readers. Pictures and films, music, and
  /// any file.
  static const Set<String> collectionKinds = {'gallery', 'music', 'library'};

  static const Set<String> readable = {
    'message', 'reaction', 'status', 'info', 'warning', 'event', 'blog', 'sos',
    'identity', 'file',
  };

  /// Announcements a visitor gets only by naming them (`kind=service`), never
  /// in the default listing: who serves what (XPRS.md 12.9, "how an archiver
  /// is found at all"), public broadcasts every station airs. A browser with
  /// no station of its own finds the archivers to keep its mail with this.
  static const Set<String> askable = {'service'};

  /// What a visitor may post. An identity so others can verify their
  /// signature; a command or a group act is never a visitor's to send.
  static const Set<String> postable = {
    'message', 'status', 'reaction', 'identity',
    // A post (18): the visitor's own signed words, like a status, kept and
    // read later. One longer than a packet comes as parts (7.6).
    'blog',
    // Alerts (10.10.2), under the station's setting.
    'warning', 'info',
    // A call for help is never refused (10.7), whoever asks through here.
    'sos',
    // Where the visitor's mail is kept (9.12), and the acknowledgement that
    // releases a held copy (9.7.1, 12.8.3 step 5). Both are ACTED on by
    // whoever hears them, so both must verify against a key this station
    // knows before they pass (`_send`).
    'mailbox', 'receipt',
  };

  /// Files by reference (XPRS.md 7.7): the content-addressed store they are
  /// read from and kept in, or null for a host that serves none. Generic: the
  /// same store every file lane ends in, not a blog's or a page's.
  final MediaArchive? Function()? fileStore;

  /// A file was kept by reference (its SHA-256 as hex). The host advertises
  /// the station as a holder of it; without that a file uploaded here was
  /// served to whoever asked this station and found by nobody else.
  void Function(String shaHex)? fileKept;

  /// The largest file a visitor may store, and read back, through this page.
  /// A walk-up page is not a bulk lane: larger files travel by `cmd:file`.
  final int fileMax;
  static const int defaultFileMax = 2 * 1024 * 1024;

  /// What the station's administrator and moderators may store: their files
  /// are the station's own (a gallery's photographs and films), kept and
  /// never evicted, as large as the storage takes. [fileMax] stays the
  /// stranger's limit.
  final int staffFileMax;
  static const int defaultStaffFileMax = 64 * 1024 * 1024 * 1024;
  static const Map<String, String> fileTypes = {
    'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png',
    'gif': 'image/gif', 'webp': 'image/webp', 'avif': 'image/avif',
    'bmp': 'image/bmp', 'txt': 'text/plain; charset=utf-8',
    'md': 'text/markdown; charset=utf-8', 'pdf': 'application/pdf',
    'mp3': 'audio/mpeg', 'ogg': 'audio/ogg', 'mp4': 'video/mp4',
    'm4v': 'video/mp4', 'mov': 'video/quicktime', 'webm': 'video/webm',
    'mkv': 'video/x-matroska', 'ogv': 'video/ogg', 'm4a': 'audio/mp4',
    'wav': 'audio/wav', 'heic': 'image/heic',
  };
  static const String filePath = '/api/xprs/file/';

  static const int maxLimit = 200;
  static const int defaultLimit = 30;

  /// One visitor, one address: no more than a few in a second and thirty in
  /// a minute. A walk-up page is not a bulk lane.
  static const int burst = 5;
  static const int perMinute = 30;
  final Map<String, List<int>> _sent = {};

  /// A visitor proves they hold the key behind a callsign before this host
  /// shows them mail addressed to it: anybody on the hotspot can WRITE any
  /// callsign. The host gives a one-time nonce, the browser signs it, and the
  /// host checks the signature against the key it has heard for that
  /// callsign. A session is that proof, kept for a day, and names one callsign.
  static const Duration nonceLife = Duration(minutes: 5);
  static const Duration sessionLife = Duration(hours: 24);
  static const int maxSessions = 64;
  final Map<String, DateTime> _nonces = {};
  final Map<String, ({String call, DateTime until})> _sessions = {};
  final Random _rng = Random.secure();

  String _token(int bytes) => [
        for (var i = 0; i < bytes; i++)
          _rng.nextInt(256).toRadixString(16).padLeft(2, '0')
      ].join();

  /// The callsign a session proves, or null (unknown, expired).
  String? sessionCall(String? token) {
    if (token == null || token.isEmpty) return null;
    final s = _sessions[token];
    if (s == null) return null;
    if (now().isAfter(s.until)) {
      _sessions.remove(token);
      return null;
    }
    return s.call;
  }

  /// Distinct visitors that have talked to this host since it started, and
  /// who to tell when another arrives (the Share screen's count).
  final Set<String> visitors = {};
  void Function(int count)? onVisitors;

  /// Largest body or value a visitor may send, a file's bytes apart: a
  /// signed wire is well under this. The same over HTTP and over a
  /// Reticulum link.
  static const int maxBody = XprsPacket.maxReadBytes;

  Future<WebChatReply> handle(
      String method, String path, Map<String, String> query, String body,
      {String peer = '', Uint8List? raw, String? range}) async {
    if (peer.isNotEmpty && visitors.add(peer)) onVisitors?.call(visitors.length);
    onPeer?.call(peer);
    if (method == 'GET' && path == '/api/services') {
      await borrowMaps();
      return _services();
    }
    if (method == 'GET' && path.startsWith(filePath) && isBorrowed(path.substring(filePath.length))) {
      return borrowedPart(path.substring(filePath.length), range);
    }
    if (method == 'GET' && path == '/api/xprs/history') {
      // A torrent (an X6, XPRS.md 10.11) is a closed group whose subject is
      // an archive: its room's history is what `cmd:history only:X6` is
      // answered with over the air, for a station that holds it.
      final x6 = (query['room'] ?? '').trim().toUpperCase();
      if (RegExp(r'^X6[A-Z0-9]{2,5}$').hasMatch(x6)) return _torrentHistory(x6, query);
      return _history(query, peer);
    }
    if (method == 'GET' && path == '/api/xprs/mail') return _mail(query);
    if (method == 'GET' && path == '/api/xprs/groups' && groupRank != null) {
      // One group: who keeps it, and what the ranking says of it.
      final one = (query['g'] ?? '').trim().toUpperCase();
      if (one.isNotEmpty) {
        if (!RegExp(r'^[A-Z0-9][A-Z0-9_-]{0,15}$').hasMatch(one) && !xprsIsOpenGroupName(one)) {
          return const WebChatReply(400, {'ok': false, 'error': 'g: a group name or X5 callsign'});
        }
        final row = groupRank!('active')
            .rows
            .where((r) => '${r['g']}'.toUpperCase() == one)
            .firstOrNull;
        // A torrent (X6, XPRS.md 10.11) is held by a device, which its own
        // key declares (`t:mailbox hold:`, 9.12): a link names only the X6.
        final x6 = RegExp(r'^X6[A-Z0-9]{2,5}$').hasMatch(one);
        return WebChatReply(200, {
          'ok': true,
          'g': one,
          'holders': [
            if (x6) ...?holdersOf?.call(one),
            if (!x6) ...?groupHolders?.call(one),
          ],
          'row': ?row,
        });
      }
      final by = query['by'] ?? 'active';
      if (!const {'active', 'members', 'growing'}.contains(by)) {
        return const WebChatReply(400, {'ok': false, 'error': 'by: active, members or growing'});
      }
      final r = groupRank!(by);
      return WebChatReply(200, {'ok': true, 'by': by, 'sources': r.sources, 'rows': r.rows});
    }
    // The archives this one knows, each with what it takes to call it
    // (XPRS.md 13.0.5).
    if (method == 'GET' && path == '/api/xprs/archives' && archiveCards != null) {
      return WebChatReply(200, {'ok': true, 'wires': archiveCards!()});
    }
    // The devices that follow a callsign and host it (XPRS.md 12.9.2), beside
    // the archives it named.
    if (method == 'GET' && path == '/api/xprs/hosts') {
      final c = (query['call'] ?? '').trim().toUpperCase();
      if (!RegExp(r'^[A-Z0-9/]{2,16}$').hasMatch(c)) {
        return const WebChatReply(400, {'ok': false, 'error': 'call: a callsign'});
      }
      return WebChatReply(200, {
        'ok': true,
        'call': c,
        'archives': holdersOf?.call(c) ?? const <String>[],
        'hosts': XprsHosting.instance.hostsOf(c, max: 32),
      });
    }
    // Another archive says what it follows and gives (12.9.2).
    if (method == 'POST' && path == '/api/xprs/hosts') {
      Object? j;
      try {
        j = jsonDecode(body);
      } catch (_) {
        // answered below
      }
      final calls = j is Map ? j['calls'] : null;
      if (calls is! List) {
        return const WebChatReply(400, {'ok': false, 'error': 'calls: a list of callsigns'});
      }
      final who = sessionCall('${(j as Map)['session'] ?? ''}');
      if (who == null) {
        return const WebChatReply(403, {'ok': false, 'error': 'prove your key first'});
      }
      return WebChatReply(200, {
        'ok': true,
        'took': XprsHosting.instance.toldBy(who, [
          for (final c in calls.take(XprsHosting.linesMax))
            if (c is String && c.length <= 16) c
        ]),
      });
    }
    if (path == '/api/xprs/copies' && copies != null) {
      Map<String, dynamic>? j;
      if (method == 'POST') {
        try {
          j = (jsonDecode(body) as Map).cast<String, dynamic>();
        } catch (_) {
          return const WebChatReply(400, {'ok': false, 'error': 'JSON expected'});
        }
      }
      final who = sessionCall('${j?['session'] ?? query['session'] ?? ''}');
      if (who == null) {
        return const WebChatReply(403, {'ok': false, 'error': 'prove your key first'});
      }
      final r = await copies!(who, query, j);
      return r == null
          ? const WebChatReply(403, {'ok': false, 'error': 'no person named both archives'})
          : WebChatReply(200, r);
    }
    if (method == 'GET' && path == '/api/xprs/torrents' && query['holds'] != null) {
      final c = query['holds']!.trim().toUpperCase();
      final r = RegExp(r'^X6[A-Z0-9]{2,5}$').hasMatch(c) ? torrentHeld?.call(c) : null;
      return r == null
          ? const WebChatReply(404, {'ok': false, 'error': 'not held here'})
          : WebChatReply(200, r);
    }
    if (method == 'GET' && path == '/api/xprs/torrents' &&
        query['archives'] == '1' && torrentArchives != null) {
      return WebChatReply(200, torrentArchives!({
        for (final c in (query['not'] ?? '').split(',').take(32))
          if (c.trim().isNotEmpty) c.trim().toUpperCase()
      }));
    }
    if (method == 'GET' && path == '/api/xprs/torrents' && torrentSearch != null) {
      final q = (query['q'] ?? '').trim();
      if (q.length < 2 || q.length > 100) {
        return const WebChatReply(400, {'ok': false, 'error': 'q: 2 to 100 characters'});
      }
      final r = await torrentSearch!(q, int.tryParse(query['n'] ?? '') ?? 50);
      return r == null
          ? const WebChatReply(404, {'ok': false, 'error': 'nothing is indexed here'})
          : WebChatReply(200, r);
    }
    if (method == 'GET' && path == '/api/linkcard' && linkCard != null) {
      final token = query['session'];
      if (sessionCall(token) == null) {
        return WebChatReply(403, {'ok': false, 'error': 'prove your key first'});
      }
      final minute = now().millisecondsSinceEpoch ~/ 60000;
      final was = _cardsAsked[token!];
      final n = was != null && was.minute == minute ? was.n + 1 : 1;
      _cardsAsked[token] = (minute: minute, n: n);
      if (n > cardsPerMinute) {
        return WebChatReply(429, {'ok': false, 'error': 'busy: too many cards asked'});
      }
      return WebChatReply(200, await linkCard!(query['url'] ?? ''));
    }
    if (method == 'POST' && path == '/api/text' && textScreen != null) {
      Map<String, dynamic> j;
      try {
        j = (jsonDecode(body) as Map).cast<String, dynamic>();
      } catch (_) {
        return const WebChatReply(400, {'ok': false, 'error': 'JSON expected'});
      }
      final who = sessionCall('${j['session'] ?? query['session'] ?? ''}');
      if (who == null) {
        return const WebChatReply(403, {'ok': false, 'error': 'prove your key first'});
      }
      final (status, json) = await textScreen!(who, j);
      return WebChatReply(status, json);
    }
    if (method == 'GET' && path == '/api/xprs/devices' && devices != null) {
      final rows = devices!();
      return WebChatReply(200, {'ok': true, 'count': rows.length, 'devices': rows});
    }
    if (path == '/api/admin') {
      if (method == 'GET') return _adminState(query['session'], peer);
      if (method == 'POST') {
        return await _bridgesAct(body, peer) ?? _adminAct(body, peer);
      }
    }
    if (path == '/api/rooms' && _hostsRooms) {
      if (method == 'GET') {
        final t = query['topics'];
        return t == null ? _roomList(query['session']) : _roomTopics(t, query['session']);
      }
      if (method == 'POST') return _roomAct(body);
    }
    if (path == '/api/session') {
      if (method == 'GET') return _challenge(peer);
      if (method == 'POST') return _prove(_wireOf(body), peer);
    }
    if (path == '/api/names' && names != null) {
      if (method == 'GET') {
        final (status, json) = names!.challenge(peer);
        return WebChatReply(status, json);
      }
      if (method == 'POST') {
        final (status, json) = await names!.claim(_wireOf(body), peer);
        return WebChatReply(status, json);
      }
    }
    if (path == '/api/xprs/send' && (method == 'POST' || method == 'GET')) {
      // GET with ?wire= is the fallback the page uses when a captive WebView
      // refuses a POST (spec/API-HTTP.md); it is the same send.
      final wire = method == 'GET' ? (query['wire'] ?? '') : _wireOf(body);
      return _send(wire, peer);
    }
    if (path.startsWith(filePath) && fileStore != null) {
      final ref = path.substring(filePath.length);
      if ((method == 'GET' || method == 'HEAD') && query['thumb'] == '1') {
        return _thumbGet(ref, query['session']);
      }
      if (method == 'GET' || method == 'HEAD') return _fileGet(ref, query['session']);
      if (method == 'POST') return _filePut(ref, raw, peer, query);
    }
    return const WebChatReply(404, {'ok': false, 'error': 'not here'});
  }

  List<Map<String, Object>> get _ownMaps => [
        // Wherever its bytes are (a disk folder, a collection): a held map.
        for (final f in XprsFileServer.instance.pinned)
          if ((f.path.isNotEmpty || f.reader != null) &&
              f.ext.toLowerCase() == 'pmtiles')
            {'ref': xprsFileRefOf(f.shaHex, 'pmtiles'), 'name': f.name, 'size': f.size},
      ];

  /* ---- a world map borrowed from another station -------------------------
     The page draws its base map from the station's own world map (a shared
     folder's pmtiles), never from a tile server. A station that shares none
     (a phone, a new server) asks the archivers it hears which maps they
     share, and reads the one the page picks through a visit, a range at a
     time: its visitors see the same map as the holder's. */
  List<Map<String, Object>> _borrowed = const [];
  final Map<String, String> _borrowedFrom = {};
  int _borrowAt = 0;
  Future<void>? _borrowing;
  bool _keptRead = false;

  /// Rises each time the borrowed maps change: a map on screen that found
  /// none is told at once, rather than asking again on a clock.
  final Observable<int> borrowedRevision = Observable(0);

  /// A search for a station that shares a map is running.
  bool get borrowing => _borrowing != null;

  /// Where the maps borrowed last are kept between runs: a reference names
  /// its bytes, so a kept one is never wrong, only perhaps not the newest
  /// (the page keeps its map the same way, `xprs.in.mapworld`).
  static const String borrowedKey = 'station.borrowedMaps';

  /// The station the map was borrowed from last, or null.
  String? get borrowedFromLast {
    _readKept();
    for (final m in _borrowed) {
      final f = '${m['from'] ?? ''}';
      if (f.isNotEmpty) return f;
    }
    return null;
  }

  void _readKept() {
    if (_keptRead) return;
    _keptRead = true;
    final raw = store?.getString(borrowedKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final got = <Map<String, Object>>[
        for (final m in jsonDecode(raw) as List)
          if (m is Map && _worldMap.hasMatch('${m['name']}') && _refSha('${m['ref']}') != null &&
              '${m['from'] ?? ''}'.isNotEmpty)
            {'ref': '${m['ref']}', 'name': '${m['name']}',
              'size': m['size'] is int ? m['size'] as int : 0, 'from': '${m['from']}'},
      ];
      if (got.isNotEmpty) _setBorrowed(got, keep: false);
    } catch (_) {}
  }

  void _setBorrowed(List<Map<String, Object>> got, {bool keep = true}) {
    _borrowed = got;
    _borrowedFrom
      ..clear()
      ..addEntries(got.map((m) => MapEntry('${m['ref']}', '${m['from']}')));
    if (keep) unawaited(store?.setString(borrowedKey, jsonEncode(got)));
    borrowedRevision.value = borrowedRevision.value + 1;
  }

  /// How long a station's map list is trusted, and how long after asking
  /// and finding none before asking again.
  static const int borrowKeepMs = 3600 * 1000, borrowRetryMs = 60 * 1000;

  /// How long the first visitor's /api/services waits for the answer.
  static const Duration borrowWait = Duration(seconds: 8);

  /// Whether [ref] is a map borrowed from another station (not held here).
  bool isBorrowed(String ref) => _borrowedFrom.containsKey(ref);

  /// Find a station that shares a world map, when this one shares none;
  /// waits ([borrowWait] at most) only while none is known yet.
  Future<void> borrowMaps() async {
    if (visitGet == null || mapSources == null || _ownMaps.isNotEmpty) return;
    _readKept();
    final at = now().millisecondsSinceEpoch;
    final stale = at - _borrowAt > (_borrowed.isEmpty ? borrowRetryMs : borrowKeepMs);
    if (_borrowing == null && stale) {
      _borrowAt = at;
      // The end of a search is news too: a map that found none says so
      // only once nobody is left to ask.
      _borrowing = _borrowFind().whenComplete(() {
        _borrowing = null;
        borrowedRevision.value = borrowedRevision.value + 1;
      });
    }
    final b = _borrowing;
    if (b != null && _borrowed.isEmpty) {
      await b.timeout(borrowWait, onTimeout: () {});
    }
  }

  /// An archiver became known (xprsArchiverNews): a station with no map and
  /// no search running asks again now, not when [borrowRetryMs] has passed.
  void archiversChanged() {
    if (visitGet == null || mapSources == null || _ownMaps.isNotEmpty) return;
    _readKept();
    if (_borrowing != null || _borrowed.isNotEmpty) return;
    _borrowAt = 0;
    unawaited(borrowMaps());
  }

  static final _worldMap = RegExp(r'^world-z\d{1,2}-\d+\.pmtiles$');

  /// How many stations one search asks at once.
  static const int borrowAsks = 8;

  /// Every candidate is asked at once (a board may never answer a visit);
  /// the first that lists a world map is the one borrowed from. The station
  /// it came from last time is asked first.
  Future<void> _borrowFind() async {
    final self = _base(selfCallsign());
    final asks = <String>[];
    for (final c in [?borrowedFromLast, ...await mapSources!()]) {
      final b = _base(c);
      if (b.isEmpty || b == self || asks.contains(b)) continue;
      asks.add(b);
      if (asks.length >= borrowAsks) break;
    }
    final done = Completer<void>();
    var left = asks.length;
    if (left == 0) return;
    for (final c in asks) {
      () async {
        try {
          final r = await visitGet!(c, '/api/services', const {});
          final b = r?.bytes;
          if (done.isCompleted || r == null || r.status != 200 || b == null) return;
          final maps = (jsonDecode(utf8.decode(b)) as Map)['maps'];
          if (maps is! List) return;
          final got = <Map<String, Object>>[
            for (final m in maps)
              if (m is Map && _worldMap.hasMatch('${m['name']}') && _refSha('${m['ref']}') != null)
                {'ref': '${m['ref']}', 'name': '${m['name']}',
                  'size': m['size'] is int ? m['size'] as int : 0, 'from': '${m['from'] ?? c}'},
          ];
          if (got.isEmpty || done.isCompleted) return;
          _setBorrowed(got);
          done.complete();
        } catch (_) {
        } finally {
          if (--left == 0 && !done.isCompleted) done.complete();
        }
      }();
    }
    return done.future;
  }

  /// One part of a borrowed map, read from the station that holds it: the
  /// range asked (at most a link's part; the page reads on from a short
  /// one), answered 206 as a held file's.
  Future<WebChatReply> borrowedPart(String ref, String? range) async {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final from = _borrowedFrom[ref];
    if (from == null || visitGet == null) return no(404, 'not held');
    final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch((range ?? 'bytes=0-').trim());
    if (m == null) return no(416, 'a range of bytes, please');
    final first = int.parse(m[1]!);
    var last = m[2]!.isEmpty ? first + borrowPart - 1 : int.parse(m[2]!);
    if (last < first) return no(416, 'a range of bytes, please');
    if (last - first + 1 > borrowPart) last = first + borrowPart - 1;
    final r = await visitGet!(from, '$filePath$ref', {'Range': 'bytes=$first-$last'});
    final b = r?.bytes;
    if (r == null || b == null) return no(504, '$from did not answer');
    if (r.status != 206 && r.status != 200) return WebChatReply(r.status, {'ok': false, 'error': 'not held'});
    return WebChatReply.bytes(r.status, b, fileTypes['pmtiles'] ?? 'application/octet-stream', headers: {
      if (r.headers['Content-Range'] case final cr?) 'Content-Range': cr,
      'Accept-Ranges': 'bytes',
      'Cache-Control': 'public, max-age=31536000, immutable',
    });
  }

  /// The most one borrowed part carries: what a link answers at once.
  static const int borrowPart = 256 * 1024;

  WebChatReply _services() {
    final app = appPath();
    final where = addresses?.call();
    return WebChatReply(200, {
      'ok': true,
      // The station's callsign, which the page shows next to its title.
      'station': selfCallsign(),
      // Where the internet reaches this web chat (API-HTTP.md): what works
      // now, and the names whose ports the router has not let in yet.
      if (where != null) 'urls': where.urls,
      if (where != null) 'urls_pending': where.pending,
      // The Reticulum node on 13.4's port: a stock Reticulum client and an
      // XPRS client both connect there.
      if (where != null && where.rnsPort != null)
        'rns': {
          'port': where.rnsPort,
          'reachable': where.rnsOpen,
          if (where.dial != null) 'dial': where.dial,
        },
      'features': <String, bool>{},
      // The e-mail this station takes and sends for people (XPRS.md 9.11.5),
      // so somebody whose archive it is writes from another station through it.
      if (XprsEmailBridge.here?.call() case final m?)
        'email': {'domain': m.domain, 'gateway': m.gateway, 'key': m.key, 'sends': m.sends},
      // Files by reference (GET/POST /api/xprs/file/<ref>).
      if (fileStore != null)
        'file': {'get': true, 'put': true, 'max': fileMax},
      // The maps this station shares from disk (a shared folder's
      // `.pmtiles`, read by range from /api/xprs/file/<ref>): the page draws
      // its base map from them at once, without looking for their
      // announcements in the history.
      // A station that shares none lists the maps a station it reaches
      // shares (`from`), read through it ([borrowedPart]).
      'maps': _ownMaps.isNotEmpty ? _ownMaps : _borrowed,
      'serve': <String>[],
      'page': {
        'tabs': ['chat', 'traffic', if (devices != null) 'devices', 'alerts', if (where != null) 'station'],
        // Who may post an alert through this station (10.10.2).
        'alerts': settings['who_may_alert'],
        // What the page defines for itself and the administrator set
        // (`page_<name>` settings): the banner, its CSS, its logo.
        for (final e in settings.entries)
          if (e.key.startsWith(pagePrefix)) e.key.substring(pagePrefix.length): e.value,
        // Where the station says it is, as it is aired (XPRS.md 6.2.1: the
        // square, never the exact point the administrator set).
        if (XprsSharedPosition.instance.current() case final at?)
          'place': {'pos': at.pos, 'acc': at.acc},
        // Rooms this station hosts (10.10.1): GET/POST /api/rooms.
        if (_hostsRooms) 'rooms': true,
        // And has the storage for collections: gallery, music and library
        // rooms (API-HTTP.md). `gallery` is the first name it had.
        if (_hostsRooms && fileStore != null) 'storage': true,
        if (_hostsRooms && fileStore != null) 'gallery': true,
        'config': false,
        // This host gives a visitor who proves their key their own mail.
        'session': true,
        // And makes link cards for what they share (GET /api/linkcard).
        'linkcard': linkCard != null,
        // And plays the wapps it runs as text for them (POST /api/text).
        if (textScreen != null) 'text': true,
        // And tells them where their mail is kept and how much waits
        // (`holders`, `offer`, `mail` on `/api/session`), and takes their
        // signed `t:mailbox` and `t:receipt` through `/api/xprs/send`.
        if (_mailboxWired) 'mailbox': true,
        // And has an administrator (GET/POST /api/admin).
        'admin': true,
        // And moderators (XPRS.md 10.10).
        if (groups != null) 'moderation': true,
        // And ranks public groups (GET /api/xprs/groups, XPRS.md 12.9.7).
        if (groupRank != null) 'groups': true,
        // And finds torrents by words (GET /api/xprs/torrents).
        if (torrentSearch != null) 'torrents': true,
        if (app != null) 'app': app,
      },
    });
  }

  /// `since`/`until` are epoch seconds or the packet timestamp form.
  static int? _when(String? v) {
    if (v == null || v.isEmpty) return null;
    final secs = int.tryParse(v);
    if (secs != null) return secs * 1000;
    return xprsParseTs(v);
  }

  WebChatReply _challenge(String peer) {
    if (!_allowed(peer)) return const WebChatReply(429, {'ok': false, 'error': 'slow down'});
    final t = now();
    _nonces.removeWhere((_, until) => t.isAfter(until));
    if (_nonces.length > 256) _nonces.clear();
    final nonce = _token(8);
    _nonces[nonce] = t.add(nonceLife);
    return WebChatReply(200, {'ok': true, 'nonce': nonce});
  }

  /// `t:session f:<call> ts:<stamp> sig:<..> m:<nonce>`: never aired, never
  /// filed; it exists only to be checked here.
  WebChatReply _prove(String wire, String peer) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final p = XprsPacket.parse(wire.trim());
    if (p == null || p.type != 'session') return no(400, 'malformed');
    final from = (p['f'] ?? '').trim().toUpperCase();
    final nonce = (p['m'] ?? '').trim();
    final until = _nonces[nonce];
    if (from.isEmpty || until == null || now().isAfter(until)) {
      return no(403, 'no such challenge');
    }
    final key = keyOf(from.split('-').first);
    // Without the key this host cannot tell who signed. The page sends its
    // identity first and asks again; the challenge stays good meanwhile.
    if (key == null) return no(409, 'identity unknown');
    if (xprsVerify(p, key) != XprsSigState.verified) return no(403, 'not signed by that key');
    _nonces.remove(nonce);
    final t = now();
    _sessions.removeWhere((_, s) => t.isAfter(s.until));
    while (_sessions.length >= maxSessions) {
      _sessions.remove(_sessions.keys.first);
    }
    final token = _token(16);
    final call = from.split('-').first;
    _sessions[token] = (call: call, until: t.add(sessionLife));
    // The visitor is at this station's ear now, through the page.
    onVisitor?.call(call, local: isLocalPeer(peer));
    onProven?.call(peer, call);
    // Where their mail is kept (13.12), and the offer to keep it here when
    // nobody does yet (12.7): the page answers the offer with a signed
    // declaration, and the next session sees the holder, not the offer.
    final holders = holdersOf?.call(call);
    final offer = offerMailbox != null && (holders == null || holders.isEmpty)
        ? offerMailbox!(call)
        : null;
    return WebChatReply(200, {
      'ok': true,
      'session': token,
      'call': from,
      if (holdersOf != null) 'holders': holders ?? const <String>[],
      if (offer != null && offer.isNotEmpty) 'offer': offer,
      if (mailFor != null) 'mail': mailFor!(call),
    });
  }

  /// `GET /api/xprs/mail?call=X&session=` (spec/API-HTTP.md): what this
  /// station holds FOR a callsign. Mail belongs to its two parties (XPRS.md
  /// 12.7), so the session must prove `call` itself or be the
  /// administrator's; the history shape, filtered to records addressed to
  /// `call`. This is what a returning visitor asks first (12.8.2), and the
  /// page asks it once per session when the reply said mail waits.
  WebChatReply _mail(Map<String, String> q) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final call = (q['call'] ?? '').trim().toUpperCase();
    if (call.isEmpty) return no(400, 'mail needs call=');
    final who = sessionCall(q['session']);
    final owner = _adminOf(q['session']) != null;
    if (!owner && (who == null || _base(who) != _base(call))) {
      return no(403, 'mail needs a session for that callsign');
    }
    final limit =
        (int.tryParse(q['limit'] ?? '') ?? defaultLimit).clamp(1, maxLimit);
    final mark = cursor?.call();
    // Both ways, for somebody reading their conversations from elsewhere:
    // asked for by name, because a page that asks for its mail draws every
    // row as received.
    final both = q['both'] == '1';
    final kept = mailRows;
    final rows = _filedSince(q, [
      // Their mail by itself. Taken out of the newest rows of everything, it
      // was gone from the answer of a busy archive after a few dozen lines of
      // public talk.
      if (kept != null)
        for (final r in kept(
            call: _base(call),
            sinceMs: _when(q['since']),
            untilMs: _when(q['until']),
            limit: limit))
          if (both || _base('${r['to'] ?? ''}') == _base(call)) r,
      if (kept == null)
      for (final r in publicRows(
        sinceMs: _when(q['since']),
        untilMs: _when(q['until']),
        types: readable.toList(),
        visitor: call,
        limit: limit,
      ))
        if (_base('${r['to'] ?? ''}') == _base(call)) r,
    ]);
    return WebChatReply(200, {
      'ok': true,
      'count': rows.length,
      'held': held(readable.toList()),
      'time': 'synced',
      if (both && kept != null) 'both': true,
      if (mark != null) 'cursor': mark,
      'rows': rows,
    });
  }

  /// `room=<GROUP>`: an open group's name (XPRS.md 7.3) or a closed group
  /// this station does not host (10), whose traffic it heard and filed.
  String? _groupOf(String? v) {
    if (v == null || v != v.toUpperCase()) return null; // `local` & co.
    final g = v.trim();
    if (g.startsWith('X5')) return _callRe.hasMatch(g) && !g.contains('-') ? g : null;
    return xprsIsOpenGroupName(g) ? g : null;
  }

  /// `after=`: the rows of a listing that were filed after the asker's
  /// mark, or all of them when the store cannot say.
  List<Map<String, dynamic>> _filedSince(
      Map<String, String> q, List<Map<String, dynamic>> rows) {
    final mark = q['after'];
    if (mark == null || mark.isEmpty) return rows;
    final ids = filedAfter?.call(mark);
    if (ids == null) return rows;
    return [
      for (final r in rows)
        if (ids.contains('${r['id']}')) r,
    ];
  }

  /// A group's conversation as this station holds it. An open group is
  /// anybody's (7.3); a closed one is shown as 10.7 displays it: what its
  /// members wrote at the moment they wrote it, less what its moderators
  /// took down. A private group's posts stay sealed (10.7.1): the page that
  /// holds the reading key opens them, nobody else.
  WebChatReply _groupHistory(String group, Map<String, String> q) {
    final rowsOf = roomRows;
    if (rowsOf == null) {
      return const WebChatReply(404, {'ok': false, 'error': 'no groups here'});
    }
    onGroupRead?.call(group);
    final limit =
        (int.tryParse(q['limit'] ?? '') ?? defaultLimit).clamp(1, maxLimit);
    var types = <String>[
      for (final t in (q['kind'] ?? q['only'] ?? '').split(','))
        if (readable.contains(t.trim())) t.trim(),
    ];
    if (types.isEmpty) types = const ['message', 'reaction'];
    final closed = group.startsWith('X5');
    final asker = sessionCall(q['session']);
    final g = groups;
    final roster = closed && g != null ? g.rosterOf(group) : null;
    // An open group's moderators (10.10.4): what they removed is left out
    // and told, and who they are is said, so the page can offer a moderator
    // the acts and take down a row it already drew.
    final openMods =
        !closed && xprsIsOpenGroupName(group) ? XprsOpenGroupMods.instance.rosterOf(group) : null;
    final removed = <String>{
      ...?openMods?.removed,
      ...?roster?.hidden,
      for (final m in roster?.moderation ?? const <XprsModeration>[])
        if (m.kind == 'remove') m.target,
    };
    final newest = closed && g != null ? g.newestAct(group) : null;
    final judged = <String, bool>{};
    bool stands(Map<String, dynamic> row) {
      if (roster == null || !roster.verified) return true; // fail open (10.7)
      if (_safety.contains('${row['type']}')) return true;
      final from = _base('${row['from'] ?? ''}');
      final ts = xprsParseTs(XprsPacket.parse('${row['wire'] ?? ''}')?['ts']);
      if (ts == null) return false;
      if (newest == null || ts >= newest.ts) {
        final role = roster.roles[from];
        return role == XprsRole.admin ||
            role == XprsRole.mod ||
            (role == XprsRole.member && !roster.closed);
      }
      final key = '$from|${g!.actsUpTo(group, ts)}';
      return judged[key] ??= g.postStands(group, from, ts);
    }

    final mark = cursor?.call();
    final rows = _filedSince(q, [
      for (final row in rowsOf(
          room: group,
          sinceMs: _when(q['since']),
          untilMs: _when(q['until']),
          types: types,
          limit: limit))
        if (!removed.contains('${row['id']}') && stands(row)) row,
    ]);
    return WebChatReply(200, {
      'ok': true,
      'count': rows.length,
      'held': rows.length,
      'time': 'synced',
      if (mark != null) 'cursor': mark,
      'rows': rows,
      if (openMods != null)
        'moderation': {
          'removed': openMods.removed.take(200).toList(),
          'moderators': [
            for (final e in openMods.mods.entries)
              {'call': e.key, 'by': e.value},
          ],
        },
      if (closed) ...{
        'group': {
          'state': roster != null && roster.closed ? 'closed' : 'open',
          'verified': roster?.verified ?? false,
          if (_groupNick(group) != null) 'name': _groupNick(group),
          // How many messages this station holds for it, all told (the rows
          // above are a page).
          if (roomCount != null) 'n': roomCount!(group),
          // The groups this one lists as part of itself (10.2), from its
          // cached roster: what lets the page draw its folders. Each is a
          // group of its own, asked for by its own callsign.
          if (roster != null &&
              roster.roles.values.contains(XprsRole.sub))
            'subs': [
              for (final e in roster.roles.entries)
                if (e.value == XprsRole.sub)
                  {
                    'g': e.key,
                    'name': _groupNick(e.key) ?? e.key,
                    // How many messages this station holds for it: what the
                    // page shows beside the folder.
                    if (roomCount != null) 'n': roomCount!(e.key),
                  },
            ].take(maxSubs).toList(),
          // The asker's place in it, from the record this station holds:
          // what lets the page offer Join, Leave or the moderator's menu.
          if (asker != null && roster != null) ...{
            'role': switch (roster.roles[_base(asker)]) {
              XprsRole.admin => 'admin',
              XprsRole.mod => 'mod',
              XprsRole.member => 'member',
              XprsRole.invited => 'invited',
              _ => 'none',
            },
            if (roster.offers[_base(asker)] != null) ...{
              'offer': roster.offers[_base(asker)],
              'offer_role':
                  roster.offerRoles[_base(asker)] == XprsRole.mod ? 'mod' : 'member',
            },
          },
        },
        'moderation': {
          'removed': removed.take(200).toList(),
          'away': const [],
          if (roster != null) 'edits': _editsOf(roster),
        },
      },
    });
  }

  /// How many folders of one group a reply lists.
  static const int maxSubs = 64;

  /// A group's name as its own `t:identity` gave it (6.3.2), shown with
  /// spaces; null when none was heard.
  static String? _groupNick(String group) {
    final n = XprsProfiles.instance.nickFor(group) ?? '';
    return n.isEmpty ? null : xprsGroupNickShown(n);
  }

  /// `room=` (spec/API-HTTP.md): one of the three chat rooms, else none.
  static String? _room(String? v) =>
      const {'local', 'regional', 'global'}.contains(v) ? v : null;

  /// When each proven visitor was last reported heard for a page poll, so a
  /// browser polling every few seconds costs one hearing a minute (the
  /// gossip and the release path throttle at that order themselves).
  final Map<String, int> _pollHeardMs = {};
  static const int _pollHeardEveryMs = 60000;

  /// The most lines a torrent's history answer carries (a listing of
  /// thousands of files is a page; `more` says some were left out).
  static const int torrentLinesMax = 5000;

  /// `GET /api/xprs/history?room=<X6>`: a torrent this station holds, as
  /// its own `t:identity`, the archive's `t:file tag:collection`, then a
  /// `t:file` per file (`m:` its path, `size:`, `file:` its reference, read
  /// at /api/xprs/file/). 404 when it is not held here or is private (its
  /// members read it through its door, not the open API).
  /// A private one is read with a proven session (`session=`) by a member,
  /// the part they were let into. Anybody else is answered as if it were not
  /// here, and its owner sees that they asked.
  Future<WebChatReply> _torrentHistory(String x6, Map<String, String> q) async {
    final answer = XprsHistoryServer.instance.collectionHistory;
    var lines = answer == null ? null : await answer(x6, '', null);
    final who = sessionCall(q['session']);
    final member = XprsHistoryServer.instance.memberCollectionHistory;
    if (lines == null && who != null && member != null) {
      lines = await member(x6, who, null);
    }
    // Its catalog may be kept here as the index (12.9.2): a reader who asks
    // for it (`kept=1`) sees what there is and who holds it, the holder away.
    final kept = lines == null && q['kept'] == '1'
        ? await XprsHistoryServer.instance.keptCollection?.call(x6)
        : null;
    lines ??= kept?.lines;
    if (lines == null) {
      return const WebChatReply(404, {'ok': false, 'error': 'that torrent is not here'});
    }
    // A described file's row also carries what it is (7.7.1): `about`, a
    // `t:file` with its title and description in `m:`; only on rows this
    // reader was given.
    final about = kept?.about ??
        await XprsHistoryServer.instance.collectionAbout?.call(x6) ?? const {};
    final thumbed = await XprsHistoryServer.instance.collectionThumbed?.call(x6) ?? const <String>{};
    final rows = [
      for (final p in lines.take(torrentLinesMax))
        {
          'type': p.type,
          'wire': p.encode(),
          if (about[xprsFileShaOf(p['file'] ?? '') ?? ''] case final a?) 'about': a.encode(),
          if (thumbed.contains(xprsFileShaOf(p['file'] ?? '') ?? '-')) 'thumb': 1,
        },
    ];
    return WebChatReply(200, {
      'ok': true,
      'room': x6,
      'count': rows.length,
      'rows': rows,
      if (lines.length > torrentLinesMax) 'more': true,
      if (kept != null) ...{'kept': true, 'holders': [...?holdersOf?.call(x6)]},
    });
  }

  WebChatReply _history(Map<String, String> q, String peer) {
    // Who says an identity is theirs (XPRS.md 6.3.3): `kind=identity`
    // with `idtype=` and `data=` answers with the signed statements that
    // claim it, public packets like any other identity.
    final idtype = (q['idtype'] ?? '').trim().toLowerCase();
    final idData = (q['data'] ?? '').trim();
    if (idtype.isNotEmpty && idData.isNotEmpty && statedBy != null) {
      return _stated(idtype, idData);
    }
    final hosted = _hostedRoom(q['room']);
    if (hosted != null) return _roomHistory(hosted, q);
    final group = _groupOf(q['room']);
    if (group != null) return _groupHistory(group, q);
    // A page polling with a proven session is the visitor still here: the
    // hearing 12.8.1 waits for, kept fresh while they read (a session proved
    // once and a page left open for an hour would otherwise fall out of
    // `hears:` after eleven minutes).
    final who = sessionCall(q['session']);
    if (who != null && onVisitor != null) {
      final t = now().millisecondsSinceEpoch;
      if (t - (_pollHeardMs[who] ?? 0) >= _pollHeardEveryMs) {
        _pollHeardMs[who] = t;
        if (_pollHeardMs.length > maxSessions) {
          _pollHeardMs.remove(_pollHeardMs.keys.first);
        }
        onVisitor!(who, local: isLocalPeer(peer));
      }
    }
    // Each chat room is read by whom its administrator says (room_<r>_read):
    // Local by the station's own network by default. A room this visitor
    // may not read answers empty, and its rows leave every other answer.
    final shut = {
      for (final r in chatRooms)
        if (!mayReadRoom(r, peer, who)) r,
    };
    final hideLocal = shut.contains('local');
    if (shut.contains(q['room'])) {
      return WebChatReply(200, {
        'ok': true, 'count': 0, 'held': 0, 'time': 'synced', 'rows': const [],
        'private': true,
      });
    }
    var types = <String>[
      for (final t in (q['kind'] ?? q['only'] ?? '').split(','))
        if (readable.contains(t.trim()) || askable.contains(t.trim())) t.trim(),
    ];
    // Asked for nothing readable, or for nothing in particular: conversation.
    if (types.isEmpty) types = readable.toList();
    final limit =
        (int.tryParse(q['limit'] ?? '') ?? defaultLimit).clamp(1, maxLimit);
    final mark = cursor?.call();
    var rows = _filedSince(
        q,
        publicRows(
          sinceMs: _when(q['since']),
          untilMs: _when(q['until']),
          types: types,
          from: (q['call'] ?? '').trim().isEmpty ? null : q['call']!.trim(),
          visitor: sessionCall(q['session']),
          room: _room(q['room']),
          limit: limit,
        ));
    // Whom the owner of this station follows privately is nobody else's to
    // know (XPRS.md 16.2).
    if (peer != 'self') {
      rows = [
        for (final r in rows)
          if (!XprsHosting.instance.hides('${r['from'] ?? ''}')) r
      ];
    }
    if (shut.isNotEmpty) {
      rows = [
        for (final r in rows)
          if (!(hideLocal && _isLocalRow(r)) && !shut.contains(_chatRoomOfRow(r))) r
      ];
    }
    final mod = _moderation();
    if (mod != null) {
      rows = [
        for (final r in rows)
          if ((!mod.removed.contains('${r['id']}') || _publicSpares(r)) &&
              !(mod.away.contains(_base('${r['from'] ?? ''}')) &&
                  !_safety.contains('${r['type']}')))
            r,
      ];
    }
    // One copy of each message, whatever the copies went through on the way
    // (xprsOneCopyEach: a damaged copy never shows as a second message).
    rows = xprsOneCopyEach(rows);
    final dir = q['dir'];
    if (dir == 'in') rows = [for (final r in rows) if (r['own'] != true) r];
    if (dir == 'out') rows = [for (final r in rows) if (r['own'] == true) r];
    final one = (q['call'] ?? '').trim();
    final keepers = one.isEmpty || one.contains(',') ? null : keepersOf?.call(one);
    return WebChatReply(200, {
      'ok': true,
      'count': rows.length,
      'held': held(types),
      'time': 'synced',
      if (mark != null) 'cursor': mark,
      'rows': rows,
      'try': ?keepers,
      // What a page already showing should take down (XPRS.md 10.10).
      if (mod != null)
        'moderation': {
          'removed': mod.removed.take(200).toList(),
          'away': mod.away.toList(),
        },
    });
  }

  static String _wireOf(String body) {
    final b = body.trim();
    if (b.startsWith('{')) {
      final m = RegExp(r'"wire"\s*:\s*"((?:[^"\\]|\\.)*)"').firstMatch(b);
      if (m == null) return '';
      return m[1]!
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', r'\')
          .replaceAll(r'\n', ' ');
    }
    // A form body, `wire=…`, or the packet itself.
    if (b.startsWith('wire=')) {
      return Uri.decodeQueryComponent(b.substring(5));
    }
    return b;
  }

  /// Whether the visitor behind [session] may have the bytes of [sha]
  /// (§11.2: the hash is public, the bytes are not). A file posted in a room
  /// this station hosts is served to whoever may read that room, decided now,
  /// so a room made private closes its old files too. Any other private file
  /// goes to the callsign a session proves, as to a signed `cmd:file`.
  bool _mayFetch(String sha, String? session) {
    final room = XprsFileAcl.instance.groupOf(sha);
    if (room != null && _hostedRoom(room) != null) return _mayRead(_base(room), session);
    final gate = XprsFileServer.instance.authorize;
    if (gate == null) return true;
    final who = sessionCall(session);
    return gate(sha, who ?? '', sigVerified: who != null);
  }

  /// A file of a private collection for the callsign [session] proves, when
  /// they are a member who may see it (XprsFileServer.memberFile).
  XprsHeldFile? _memberFile(String sha, String? session) {
    final who = sessionCall(session);
    final f = XprsFileServer.instance.memberFile;
    return who == null || f == null ? null : f(sha, who);
  }

  /// Cache-Control for [sha]: shared caches keep only an open file.
  String _cacheOf(String sha) =>
      '${XprsFileAcl.instance.isOpen(sha) ? 'public' : 'private'}, max-age=31536000, immutable';

  /// Every `file:` reference in [wire] (the field, and in the text) is now
  /// [room]'s: the newest post wins (11.2), as on the mesh.
  void _bindRoomFiles(String wire, String room) {
    for (final m in _fileRefRe.allMatches(wire)) {
      final sha = _refSha(m.group(1)!);
      if (sha != null) XprsFileAcl.instance.bind(sha, scope: XprsFileScope.group, group: room);
    }
  }

  static final _fileRefRe =
      RegExp(r'(?<![A-Za-z0-9_.-])file:([A-Za-z0-9_-]{43}\.[a-z0-9]{1,8}|[0-9a-fA-F]{64}\.[a-z0-9]{1,8})');

  /// `room=` on an upload: the hosted room the file is for, checked; bound
  /// before the post so a private picture is never open in between. An
  /// error reply when the visitor may not name it.
  ({String? room, WebChatReply? no}) _uploadRoom(Map<String, String> q) {
    final v = q['room'] ?? '';
    if (v.isEmpty) return (room: null, no: null);
    final room = _hostedRoom(v);
    if (room == null || !_mayRead(room, q['session'])) {
      return (room: null, no: const WebChatReply(403, {'ok': false, 'error': 'not a room you read'}));
    }
    return (room: room, no: null);
  }

  /// An upload naming [room] binds the file unless a post bound it already.
  static void _bindUpload(String sha, String? room) {
    if (room == null || XprsFileAcl.instance.scopeOf(sha) != null) return;
    XprsFileAcl.instance.bind(sha, scope: XprsFileScope.group, group: room);
  }

  /// The bytes of a held file, to whoever may have them ([_mayFetch]).
  /// A picture's thumbnail (`?thumb=1`), from the catalog of a torrent held
  /// here: to whoever may fetch the picture itself (a private torrent's to
  /// its members' sessions).
  Future<WebChatReply> _thumbGet(String ref, String? session) async {
    final sha = _refSha(ref);
    if (sha == null) return const WebChatReply(400, {'ok': false, 'error': 'not a file reference'});
    final thumb = XprsHistoryServer.instance.collectionThumb;
    final member = _memberFile(sha, session) != null;
    final jpg = thumb == null ? null : await thumb(sha, private: member);
    if (jpg == null) return const WebChatReply(404, {'ok': false, 'error': 'no thumbnail here'});
    return WebChatReply.bytes(200, jpg, 'image/jpeg', headers: {
      'Cache-Control': member ? 'private, max-age=86400' : 'public, max-age=86400',
      'X-Content-Type-Options': 'nosniff',
    });
  }

  Future<WebChatReply> _fileGet(String ref, String? session) async {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final sha = _refSha(ref);
    if (sha == null) return no(400, 'not a file reference');
    final store = fileStore!();
    final meta = store?.getMeta(sha);
    if (store == null || meta == null) {
      // On disk ([openFile]): whole only up to what a page is served.
      // A private collection's file is nobody's to hold but its members'.
      final member = XprsFileServer.instance.heldFile(sha) == null ? _memberFile(sha, session) : null;
      final held = member ?? XprsFileServer.instance.heldFile(sha);
      final reader = held?.reader;
      if (held == null || (held.path.isEmpty && reader == null)) {
        return WebChatReply(404, _notHeld(sha));
      }
      if (member == null && !_mayFetch(sha, session)) return no(403, 'not a public file');
      if (held.size > fileMax) return no(413, 'larger than this page serves');
      final bytes = held.path.isEmpty
          ? await reader!(0, held.size)
          : readFileRange(held.path, 0, held.size, size: held.size);
      if (bytes == null) return no(404, 'not held');
      return WebChatReply.bytes(200, bytes, fileTypes[xprsFileExt(ref)] ?? 'application/octet-stream',
          headers: {
            'Cache-Control': member != null ? 'private, max-age=31536000, immutable' : _cacheOf(sha),
            'ETag': '"$sha"',
            'X-Content-Type-Options': 'nosniff',
          });
    }
    if (!_mayFetch(sha, session)) return no(403, 'not a public file');
    if (meta.size > fileMax) return no(413, 'larger than this page serves');
    final bytes = store.get(sha);
    if (bytes == null) return no(404, 'not held');
    return WebChatReply.bytes(200, bytes,
        fileTypes[xprsFileExt(ref)] ?? 'application/octet-stream',
        headers: {
          'Cache-Control': _cacheOf(sha),
          'ETag': '"$sha"',
          'X-Content-Type-Options': 'nosniff',
        });
  }

  /// Keep a file a visitor sends, if its bytes hash to the reference it is
  /// sent under. Kept as a stranger's deposit, which the store may evict.
  WebChatReply _filePut(String ref, Uint8List? raw, String peer, Map<String, String> q) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final sha = _refSha(ref);
    if (sha == null) return no(400, 'not a file reference');
    final up = _uploadRoom(q);
    if (up.no != null) return up.no!;
    if (raw == null || raw.isEmpty) return no(400, 'no bytes');
    if (raw.length > fileMax) return no(413, 'larger than this station keeps');
    if (!_allowed(peer)) return no(429, 'slow down');
    if (crypto.sha256.convert(raw).toString() != sha) {
      return no(400, 'the bytes do not match the reference');
    }
    final store = fileStore!();
    if (store == null) return no(503, 'no file store yet');
    store.putHosted(raw, xprsFileExt(ref).isEmpty ? 'bin' : xprsFileExt(ref),
        originPubHex: '', tier: 2);
    _bindUpload(sha, up.room);
    // The station holds it now: the host says so to the network.
    try {
      fileKept?.call(sha);
    } catch (_) {}
    return WebChatReply(200, {'ok': true, 'ref': ref, 'size': raw.length});
  }

  /// Whether [session] proves the station's administrator, one of its
  /// moderators, or a moderator of one of the rooms it hosts.
  bool _isUploader(String? session) {
    if (_adminOf(session) != null) return true;
    final c = sessionCall(session);
    if (c == null) return false;
    if (_isStaff(c)) return true;
    for (final room in _rooms.keys) {
      final r = roleOf(_base(c), group: room);
      if (r == 'mod' || r == 'admin') return true;
    }
    return false;
  }

  /// An upload too large to hold (API-HTTP.md `POST /api/xprs/file/<ref>`):
  /// the host feeds the body to the answer's writer as it arrives and then
  /// calls [WebChatUpload.finish]. A refusal comes back as [WebChatUpload.reply]
  /// before any byte is read. [length] is the request's Content-Length.
  WebChatUpload beginFilePut(String ref, Map<String, String> q, String peer, int length) {
    WebChatUpload no(int status, String why) =>
        WebChatUpload._(WebChatReply(status, {'ok': false, 'error': why}), null, 0, '');
    if (fileStore == null) return no(404, 'not here');
    final sha = _refSha(ref);
    if (sha == null) return no(400, 'not a file reference');
    final up = _uploadRoom(q);
    if (up.no != null) return WebChatUpload._(up.no, null, 0, '');
    final staff = _isUploader(q['session']);
    final cap = staff ? staffFileMax : fileMax;
    if (length > cap) return no(413, 'larger than this station keeps');
    if (!staff && !_allowed(peer)) return no(429, 'slow down');
    final store = fileStore!();
    if (store == null) return no(503, 'no file store yet');
    final ext = xprsFileExt(ref).isEmpty ? 'bin' : xprsFileExt(ref);
    return WebChatUpload._(null,
        () => store.beginHostedAsync(ext, originPubHex: '', tier: staff ? 0 : 2, pin: staff),
        cap, ref, () {
      _bindUpload(sha, up.room);
      // Kept: the host says so to the network (as [_filePut] does).
      try {
        fileKept?.call(sha);
      } catch (_) {}
    });
  }

  /// A held file for a host that streams it (and answers ranges): its size,
  /// type and headers, and a reader of any part. The same audience rule as
  /// GET. A refusal comes back in [WebChatFile.reply].
  WebChatFile openFile(String ref, {String? session}) {
    WebChatFile no(int status, String why) =>
        WebChatFile._(WebChatReply(status, {'ok': false, 'error': why}), 0, '', const {}, null);
    WebChatFile notHeld(String sha) =>
        WebChatFile._(WebChatReply(404, _notHeld(sha)), 0, '', const {}, null);
    final sha = _refSha(ref);
    if (sha == null || fileStore == null) return no(400, 'not a file reference');
    final store = fileStore!();
    final meta = store?.getMeta(sha);
    final size = store?.sizeOf(sha);
    final headers = {
      'Cache-Control': _cacheOf(sha),
      'ETag': '"$sha"',
      'X-Content-Type-Options': 'nosniff',
    };
    final type = fileTypes[xprsFileExt(ref)] ?? 'application/octet-stream';
    if (store == null || meta == null || size == null) {
      // A file the station holds on disk (a shared folder, the update
      // mirror): read where it lies, a range at a time, never copied in.
      final member = XprsFileServer.instance.heldFile(sha) == null ? _memberFile(sha, session) : null;
      final held = member ?? XprsFileServer.instance.heldFile(sha);
      final reader = held?.reader;
      if (held == null || (held.path.isEmpty && reader == null)) {
        return notHeld(sha);
      }
      if (member == null && !_mayFetch(sha, session)) return no(403, 'not a public file');
      if (member != null) headers['Cache-Control'] = 'private, max-age=31536000, immutable';
      return WebChatFile._(null, held.size, type, headers,
          held.path.isEmpty
              ? reader!
              : (o, n) => readFileRange(held.path, o, n, size: held.size));
    }
    if (!_mayFetch(sha, session)) return no(403, 'not a public file');
    return WebChatFile._(null, size, type, headers, (o, n) => store.readRange(sha, o, n));
  }

  /// A file this station does not hold: who does, as a `q:have` miss says
  /// it (XPRS.md 8.1, 12.9.2, [XprsFileServer.triesFor]: the holders the
  /// index knows, else a few other archivers) and its size when they said
  /// it. The asker fetches from them; this station fetches nothing for it.
  Map<String, Object?> _notHeld(String sha) {
    final fs = XprsFileServer.instance;
    final tries = fs.triesFor(sha, asker: '', self: _station);
    final size = fs.holderSize?.call(sha);
    return {'ok': false, 'error': 'not held', if (tries.isNotEmpty) 'try': tries, 'size': ?size};
  }

  /// The SHA-256 hex a reference names, when it has the 7.7 shape.
  static String? _refSha(String ref) {
    if (!RegExp(r'^([A-Za-z0-9_-]{43}|[0-9a-fA-F]{64})\.[a-z0-9]{1,8}$')
        .hasMatch(ref)) {
      return null;
    }
    return xprsFileSha(ref);
  }

  bool _allowed(String peer) {
    // The node's own owner, through its own API (StationHost.own): never a
    // stranger to pace.
    if (peer == 'self') return true;
    final t = now().millisecondsSinceEpoch;
    final log = _sent.putIfAbsent(peer, () => <int>[]);
    log.removeWhere((x) => t - x > 60000);
    if (log.length >= perMinute) return false;
    final lastSecond = log.where((x) => t - x < 1000).length;
    // A sealed message from the terminal comes as up to nine packets at once,
    // each judged alone; that door lets one message a minute through.
    if (lastSecond >= burst && !peer.startsWith(terminalPeer)) return false;
    log.add(t);
    return true;
  }

  Future<WebChatReply> _send(String wire, String peer) async {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final p = XprsPacket.parse(wire.trim());
    if (p == null || !p.fits) return no(400, 'malformed');
    final from = (p['f'] ?? '').trim().toUpperCase();
    if (from.isEmpty) return no(400, 'no f:');
    if (p.type == 'moderate' && XprsPublicModerators.shaped(p)) {
      // About the public rooms (10.10.3): only a listed key's, and then it
      // is the room's record, filed and aired like what it removes.
      final mods = XprsPublicModerators.instance;
      if (mods.judge(p, nowMs: now().millisecondsSinceEpoch) == null) {
        return no(403, 'not a moderator of the public rooms');
      }
      final w = p.encode();
      final door = receiveFrom;
      if (door != null) {
        door(w, local: isLocalPeer(peer), bearer: visitorBearer(peer));
      } else {
        receive(w);
      }
      // The door judges it again and deletes; said here too for a host whose
      // door files without the funnel.
      if (mods.offer(p,
          nowMs: now().millisecondsSinceEpoch,
          outOfReach: XprsArchive.instance.publicOutOfReach)) {
        XprsArchive.instance.purgePublic(p['r']!.trim().toLowerCase());
      }
      airVerbatim?.call(w);
      onSaid?.call([w], peer: peer);
      return WebChatReply(200, {'ok': true, 'id': _idOf(p), 'wire': w});
    }
    if (p.type == 'moderate') {
      // About this station or a room it hosts: the station's to judge. About
      // somebody else's group (10): an act its members and moderators sign
      // -- an acceptance, a leave, a moderator's removal -- carried like a
      // post to that group, and judged by every replay of its record (10.4).
      final t = _base(p['d'] ?? '');
      final open = XprsOpenGroupMods.groupOf(p);
      if (open != null) {
        // An open group's record (10.10.4): a removal, an appointment, a
        // dismissal. Whoever signs it must be a moderator of that group at
        // this moment, by the published list or by the group's own record;
        // then it is the group's talk, filed and aired like what it acts on.
        final mods = XprsOpenGroupMods.instance;
        final id = _idOf(p);
        mods.offer(p);
        if (!mods.counts(open, id)) {
          // Refusals are paced like any visitor's posts. A moderator's own
          // acts are not: cleaning up after a wave of spam is thirty
          // removals in a minute, and "slow down" would stop exactly that
          // (the conformance run was told so on its eighth act).
          if (!_allowed(peer)) return no(429, 'slow down');
          return no(403, 'not a moderator of $open');
        }
        final w = p.encode();
        final door = receiveFrom;
        if (door != null) {
          door(w, local: isLocalPeer(peer), bearer: visitorBearer(peer));
        } else {
          receive(w);
        }
        airVerbatim?.call(w);
        onSaid?.call([w], peer: peer);
        return WebChatReply(200, {'ok': true, 'id': id, 'wire': w});
      }
      final foreign = t.startsWith('X5') && t != _station && _hostedRoom(t) == null;
      if (!foreign) return _moderateFromVisitor(p, from, peer);
      final key = keyOf(_base(from));
      if (key == null) return no(409, 'identity unknown');
      if (xprsVerify(p, key) != XprsSigState.verified) return no(400, 'forged');
      if (!_allowed(peer)) return no(429, 'slow down');
      groups?.offer(p);
      final w = p.encode();
      final door = receiveFrom;
      if (door != null) {
        door(w, local: isLocalPeer(peer), bearer: visitorBearer(peer));
      } else {
        receive(w);
      }
      airVerbatim?.call(w);
      onSaid?.call([w], peer: peer);
      return WebChatReply(200, {'ok': true, 'id': _idOf(p), 'wire': w});
    }
    // A hosted room decides what it takes (a forum room takes posts too,
    // which no visitor may air); everything else is the visitor's to send
    // only when [postable] says so.
    final room = _hostedRoom(p['d']);
    if (room != null) return _postInRoom(p, from, room);
    if (!postable.contains(p.type)) return no(403, 'not for a visitor to send');
    if ((p.type == 'warning' || p.type == 'info') &&
        !(p['remove'] ?? '').startsWith(p.type) &&
        settings['who_may_alert'] != 'everyone' &&
        !_isStaff(from)) {
      return no(403, 'on this station only moderators post alerts');
    }
    // Somebody sent away may not post, except a call for help (10.7).
    final mod = _moderation();
    if (mod != null && p.type != 'sos' && mod.away.contains(_base(from))) {
      return no(403, "you were sent away from this station's rooms");
    }
    // Never as this station: the publisher would sign an unsigned wire that
    // speaks as the phone, and a visitor would be writing in its owner's name.
    if (_isThisStation(from)) return no(403, 'not as this station');
    String base(String c) => c.split('-').first;
    if (!mayAir(p)) return no(403, 'not a member of that group');
    // A message or a post longer than one packet comes as its parts (7.6),
    // signed once over the whole on the last (9.1.1): a part alone is
    // neither signed nor verifiable. The parts are held until the set is
    // whole; the whole is judged as one packet is, and only then are the
    // parts passed on, as they came (one airs at most 250 bytes). To
    // everybody, an open group, or one callsign when the words are plain (a
    // sealed part is signed on its own, 6.2, and judged alone); one to a
    // hosted room went the room's way above. A set is paced once, on its
    // first part.
    final part = _isPart(p) &&
        (!p.has('d') ||
            xprsIsOpenGroupName(p['d']!) ||
            (!p.has('x') && xprsKindOf(p['d']!) != null));
    List<String>? parts;
    XprsPacket judged = p;
    if (part) {
      final key = xprsSetKey(p);
      if (key == null || int.tryParse((p['n'] ?? '').split('/').first) == null) {
        return no(400, 'a part needs ts: and n:');
      }
      if (!_openParts.containsKey(key) && !_allowed(peer)) return no(429, 'slow down');
      final held = _openParts.putIfAbsent(key, () => <String>[]);
      if (held.length >= XprsPartTable.maxParts) return no(400, 'too many parts');
      held.add(p.encode());
      while (_openParts.length > XprsPartTable.maxSets) {
        _openParts.remove(_openParts.keys.first);
      }
      final done = _parts.offer(p, clear: p['m'] ?? '', now: now());
      if (done == null) return WebChatReply(202, {'ok': true, 'held': held.length});
      parts = _openParts.remove(key);
      judged = done.sig == null ? done.packet : done.packet.with_('sig', done.sig!);
    } else if (!_allowed(peer)) {
      return no(429, 'slow down');
    }
    {
      final p = judged;
      if (!p.has('sig')) return no(400, 'unsigned');
      // When this station already knows the key that callsign is bound to,
      // the signature must hold; with none known it is relayed as
      // unverified, which is what every receiver will conclude for
      // themselves.
      final key = keyOf(base(from));
      final state = xprsVerify(p, key);
      if (state == XprsSigState.forged) return no(400, 'forged');
      // A chat room takes what its administrator lets it (room_<r>_write):
      // a message there goes out on this station's radios, in its name as
      // much as the writer's. Somebody let in by name must be who they say:
      // their signature verified against the key they asked with.
      final room = chatRoomOf(p);
      if (room != null) {
        final why = _roomWriteRefusal(room, peer, base(from),
            verified: state == XprsSigState.verified);
        if (why != null) return no(403, why);
      }
      // A mailbox declaration or a receipt is ACTED on, not only relayed: a
      // forged declaration collects somebody else's mail (9.12), a forged
      // receipt deletes a message from every holder (9.7.1). The funnel
      // will act only on a verified one, so an unverifiable one is refused
      // here, where the page can fix it: send the identity first (409), or
      // sign with the key that callsign is bound to (400).
      if (p.type == 'mailbox' || p.type == 'receipt') {
        if (key == null) return no(409, 'identity unknown');
        if (state != XprsSigState.verified) return no(400, 'forged');
      }
    }
    final door = receiveFrom;
    // To a person on LXMF (app/docs/lxmf.md 7): this station translates and
    // sends; nobody on the air could read it.
    final lx = parts == null && XprsLxmfBridge.isLx(p['d'] ?? '');
    for (final w in parts ?? [p.encode()]) {
      if (door != null) {
        door(w, local: isLocalPeer(peer), bearer: visitorBearer(peer));
      } else {
        receive(w);
      }
      // A part of a split post (7.6) is aired as given by the door's own
      // rule; a whole signed packet goes out once, now.
      if (parts == null && !lx) airVerbatim?.call(w);
    }
    onSaid?.call(parts ?? [p.encode()], peer: peer);
    if (lx) {
      unawaited(XprsLxmfBridge.instance
          .sendPacket(p['d']!.trim().toUpperCase(), judged, _idOf(judged)));
    }
    return WebChatReply(200, {
      'ok': true,
      'id': _idOf(judged),
      'wire': judged.encode(),
      if (parts != null) 'parts': parts.length,
    });
  }

  /// A part of a message or a post too long for one packet (7.6).
  static bool _isPart(XprsPacket p) =>
      (p.type == 'blog' || p.type == 'message') && p.has('n');

  /// Parts sent to everybody or an open group, held by set until whole.
  final Map<String, List<String>> _openParts = {};

  String _idOf(XprsPacket p) => xprsIdentifier(p);

  // ---- moderation (XPRS.md 10.10) ---------------------------------------

  /// Never hidden by a record (10.7): a call for help is shown whatever.
  static const Set<String> _safety = {'sos', 'warning', 'info'};

  static String _base(String c) => c.trim().toUpperCase().split('-').first;

  String get _station => _base(selfCallsign());

  static List<String> _noOwners() => const [];

  /// [call] is this station, or one of the people it belongs to.
  bool _isThisStation(String call) {
    final c = _base(call);
    if (c.isEmpty) return false;
    if (c == _station) return true;
    for (final o in stationOwners()) {
      if (_base(o) == c) return true;
    }
    return false;
  }

  /// The removed messages and the people sent away, as they stand now.
  ({Set<String> removed, Set<String> away})? _moderation() {
    final g = groups;
    final st = _station;
    final public = XprsPublicModerators.instance.removed;
    if (g == null || st.isEmpty) {
      return public.isEmpty ? null : (removed: {...public}, away: <String>{});
    }
    final r = g.rosterOf(st);
    final t = now().millisecondsSinceEpoch;
    return (
      removed: {
        // The public rooms' removals (10.10.3), newest kept when cut to fit.
        ...public.toList().reversed,
        ...r.hidden,
        for (final m in r.moderation)
          if (m.kind == 'remove') m.target,
      },
      away: {
        for (final e in r.away.entries)
          if (e.value == 0 || e.value > t) e.key,
      },
    );
  }

  /// [call]'s place in the record of [group] (default the station's rooms):
  /// admin, mod, member, invited, or none.
  String roleOf(String call, {String? group}) {
    final g = groups;
    if (g == null) return 'none';
    final role =
        g.rosterOf(group ?? _station).roles[_base(call)] ?? XprsRole.none;
    return switch (role) {
      XprsRole.admin => 'admin',
      XprsRole.mod => 'mod',
      XprsRole.member => 'member',
      XprsRole.invited => 'invited',
      _ => 'none',
    };
  }

  /// The station's administrator (by key) or one of its moderators.
  bool _isStaff(String call) {
    final c = _base(call);
    if (_isThisStation(c)) return true;
    final a = _json(_kAdmin);
    final key = keyOf(c);
    if (a['call'] == c && key != null && HEX.encode(key) == a['key']) {
      return true;
    }
    return roleOf(c) == 'mod';
  }

  // ---- rooms the station hosts (XPRS.md 10.10.1) --------------------------

  static const _kRooms = 'webchat.rooms';
  bool get _hostsRooms =>
      groups != null && roomKeys != null && keep != null && roomRows != null;

  /// call -> {name, about, visibility, posting, created}.
  Map<String, Map<String, dynamic>> get _rooms {
    final m = _json(_kRooms);
    return {
      for (final e in m.entries)
        if (e.value is Map) e.key: Map<String, dynamic>.from(e.value as Map),
    };
  }

  void _saveRooms(Map<String, Map<String, dynamic>> r) =>
      _save(_kRooms, jsonEncode(r));

  /// The hosted room [v] names, or null.
  String? _hostedRoom(String? v) {
    if (v == null || !_hostsRooms) return null;
    final c = _base(v);
    return c.startsWith('X5') && _rooms.containsKey(c) ? c : null;
  }

  bool _isMember(String room, String? call) {
    if (call == null) return false;
    final r = roleOf(call, group: room);
    return r == 'member' || r == 'mod' || r == 'admin';
  }

  /// Whether the visitor behind [session] may read [room].
  bool _mayRead(String room, String? session) {
    final meta = _rooms[room];
    if (meta == null) return false;
    if (meta['visibility'] != 'private') return true;
    return _isMember(room, sessionCall(session)) || _adminOf(session) != null;
  }

  ({Set<String> removed, Set<String> away}) _roomModeration(String room) {
    final r = groups!.rosterOf(room);
    final t = now().millisecondsSinceEpoch;
    return (
      removed: {
        ...r.hidden,
        for (final m in r.moderation)
          if (m.kind == 'remove') m.target,
      },
      away: {
        for (final e in r.away.entries)
          if (e.value == 0 || e.value > t) e.key,
      },
    );
  }

  /// A group's corrections (10.4.1): the newest that counts for each
  /// publication, as `{target: text}`, at most [max].
  static Map<String, String> _editsOf(XprsRoster r, {int max = 200}) {
    final newest = <String, XprsModeration>{};
    for (final m in r.moderation) {
      if (m.kind != 'edit') continue;
      final was = newest[m.target];
      if (was == null || m.tsMs >= was.tsMs) newest[m.target] = m;
    }
    return {for (final e in newest.entries.take(max)) e.key: e.value.text};
  }

  /// Asking to join, at most once an hour per person and room (10.3).
  final Map<String, int> _asked = {};
  static const int _askEveryMs = 3600 * 1000;

  WebChatReply _roomHistory(String room, Map<String, String> q) {
    if (!_mayRead(room, q['session'])) {
      return const WebChatReply(404, {'ok': false, 'error': 'no such room'});
    }
    final limit =
        (int.tryParse(q['limit'] ?? '') ?? defaultLimit).clamp(1, maxLimit);
    var types = <String>[
      for (final t in (q['kind'] ?? q['only'] ?? '').split(','))
        if (readable.contains(t.trim())) t.trim(),
    ];
    if (types.isEmpty) types = const ['message', 'reaction'];
    // A thread (7.4, 18.5): the post itself and what names it, oldest first.
    final root = _rootRe.hasMatch(q['root'] ?? '') ? q['root'] : null;
    final mod = _roomModeration(room);
    // A members-only room: a post by somebody who was no member at its
    // moment is a request to join (10.3), shown to the staff and marked so,
    // and to nobody else (10.7).
    final meta = _rooms[room]!;
    final membersOnly = meta['posting'] != 'anyone' &&
        !collectionKinds.contains(meta['kind']);
    final asker = sessionCall(q['session']);
    final staff = _adminOf(q['session']) != null ||
        (asker != null &&
            (_isStaff(asker) ||
                ['mod', 'admin'].contains(roleOf(asker, group: room))));
    final roster = groups!.rosterOf(room);
    final newest = groups!.newestAct(room);
    // Posts that see the same record are judged once (actsUpTo).
    final judged = <String, bool>{};
    bool isRequest(Map<String, dynamic> row) {
      if (!membersOnly) return false;
      final from = _base('${row['from'] ?? ''}');
      if (from == room || _isStaff(from)) return false;
      final ts = xprsParseTs(XprsPacket.parse('${row['wire'] ?? ''}')?['ts']);
      if (ts == null) return true;
      if (newest == null || ts >= newest.ts) {
        // The record has not changed since: the roster now is the one then.
        final role = roster.roles[from];
        return role != XprsRole.member &&
            role != XprsRole.mod &&
            role != XprsRole.admin;
      }
      final key = '$from|${groups!.actsUpTo(room, ts)}';
      return !(judged[key] ??= groups!.postStands(room, from, ts));
    }

    final mark = cursor?.call();
    var rows = <Map<String, dynamic>>[];
    for (final row in roomRows!(
        room: room,
        sinceMs: _when(q['since']),
        untilMs: _when(q['until']),
        types: types,
        limit: root == null ? limit : maxLimit)) {
      if (mod.removed.contains('${row['id']}') ||
          mod.away.contains(_base('${row['from'] ?? ''}'))) {
        continue;
      }
      if (isRequest(row)) {
        // The staff, and the person who asked, see it.
        final mine = asker != null && _base('${row['from'] ?? ''}') == _base(asker);
        if ((staff || mine) && row['type'] == 'message') {
          rows.add({...row, 'request': true});
        }
        continue;
      }
      rows.add(row);
    }
    if (root != null) {
      // The opening post's own rows: one, or the parts of a split one, whose
      // identifier is the whole's and so not on any row (7.6).
      final own = <String>{
        for (final p in forumPosts(rows))
          if (p.id == root) ...p.rowIds,
      };
      bool inThread(Map<String, dynamic> row) {
        if ('${row['id']}' == root || own.contains('${row['id']}')) return true;
        final p = XprsPacket.parse('${row['wire'] ?? ''}');
        return p != null && (p['root'] == root || p['r'] == root);
      }

      rows = rows.where(inThread).toList().reversed.take(limit).toList();
    }
    rows = _filedSince(q, rows);
    return WebChatReply(200, {
      'ok': true,
      'count': rows.length,
      'held': rows.length,
      'time': 'synced',
      if (mark != null) 'cursor': mark,
      'rows': rows,
      'moderation': {
        'removed': mod.removed.take(200).toList(),
        'away': mod.away.toList(),
        'edits': _editsOf(groups!.rosterOf(room)),
      },
    });
  }

  static final RegExp _rootRe = RegExp(r'^[0-9a-f]{6}$');

  /// `title:` is a label (XPRS.md 18.1): lowercase letters, digits and `-`.
  static final RegExp _labelRe = RegExp(r'^[a-z0-9][a-z0-9-]{0,39}$');

  /// The rows the topic index folds: the newest posts of a room. A window,
  /// not the room (performance.md: never a page fetched to count).
  static const int forumWindow = 500;

  /// Parts of split posts still short (7.6), by (f, ts). Nothing is filed
  /// until the whole verifies (9.1.1), and then it is the whole that is
  /// filed, as the receive door files a rejoined message: a part's `sig:`
  /// covers the whole and would read as forged on the part alone, and a
  /// reader wants the post, not its fragments.
  final XprsPartTable _parts = XprsPartTable();
  final Map<String, int> _partsHeld = {};

  /// What a `t:blog` in a forum room must be (18, 18.5): a topic has a
  /// title; a comment has none and names its post; a correction or a
  /// withdrawal names what it acts on. Null when it is one of those.
  static String? forumShape(XprsPacket p) {
    final title = p['title'];
    if (title != null) {
      return _labelRe.hasMatch(title) ? null : 'title: is a label: lowercase letters, digits and -';
    }
    if (p.has('r') || p.has('edit')) return null;
    return 'a post needs a title: to open a topic, or r: to comment on one';
  }

  /// A visitor's message (or reaction, or in a forum room a post) in a
  /// hosted room: filed, not aired.
  WebChatReply _postInRoom(XprsPacket p, String from, String room) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final meta = _rooms[room]!;
    if (meta['kind'] == 'mesh') return no(403, 'a mesh holds its roster, not posts');
    final forum = meta['kind'] == 'forum';
    final gallery = collectionKinds.contains(meta['kind']);
    if (gallery) {
      // A category of photographs (API-HTTP.md): events are titled posts,
      // pictures are messages with a preview and their t:file companions,
      // likes are reactions. Only the room's staff posts; readers like.
      if (p.type == 'blog') {
        final why = forumShape(p);
        if (why != null) return no(400, why);
        if ((p['title'] ?? '').isEmpty && !p.has('n')) {
          return no(400, 'an event is a post with a title');
        }
      } else if (p.type != 'message' && p.type != 'file' && p.type != 'reaction') {
        return no(403, 'a collection takes folders, items and likes');
      }
    } else if (p.type == 'blog') {
      if (!forum) return no(403, 'posts go in a forum room');
      final why = forumShape(p);
      if (why != null) return no(400, why);
    } else if (p.type != 'message' && p.type != 'reaction') {
      return no(403, 'only messages and reactions in a room');
    }
    // A split post is signed once, on its last part, over the packet the
    // parts reassemble into (9.1.1): the parts are held and the whole is
    // verified when it is complete. Who may post is decided before holding.
    final split = _isPart(p);
    if (!split &&
        xprsVerify(p, keyOf(_base(from))) != XprsSigState.verified) {
      // The record is judged by signature, so a room takes only a wire it can
      // verify: the visitor's page sends its identity first.
      return no(409, 'identity unknown');
    }
    if (_roomModeration(room).away.contains(_base(from))) {
      return no(403, 'you were sent away from this room');
    }
    // 10.4.2: while a room is closed only its admin and moderators post.
    if (groups!.rosterOf(room).closed) {
      final role = roleOf(_base(from), group: room);
      if (role != 'mod' && role != 'admin' && !_isStaff(from)) {
        return no(403, 'this room is closed to new posts');
      }
    }
    if (gallery) {
      final role = roleOf(_base(from), group: room);
      final staff = role == 'mod' || role == 'admin' || _isStaff(from);
      if (p.type != 'reaction' && !staff) {
        return no(403, 'only the moderators add events and pictures here');
      }
      // A like from anyone who may read the room.
      if (p.type == 'reaction' && meta['visibility'] == 'private' &&
          !_isMember(room, from) && !staff) {
        return no(403, 'only members like in this room');
      }
    } else {
      final membersOnly =
          meta['visibility'] == 'private' || meta['posting'] != 'anyone';
      if (membersOnly && !_isMember(room, from)) {
        // 10.3: asking to join is an ordinary message to the group. It is
        // filed and shown to the room's staff as a request, never to its
        // members. Only in a public room: a private one is not even listed.
        if (meta['visibility'] == 'private' || p.type != 'message' || split) {
          return no(403, 'only members post in this room');
        }
        final key = '$room|${_base(from)}';
        final t = now().millisecondsSinceEpoch;
        if (t - (_asked[key] ?? 0) < _askEveryMs) {
          return no(429, 'you asked already: the moderators will answer');
        }
        _asked[key] = t;
        if (_asked.length > maxSessions) _asked.remove(_asked.keys.first);
        final w = p.encode();
        keep!(w);
        return WebChatReply(
            200, {'ok': true, 'id': _idOf(p), 'wire': w, 'request': true});
      }
    }
    if (split) return _postPart(p, from, room);
    final w = p.encode();
    keep!(w);
    _bindRoomFiles(w, room);
    _roomSaid(room, w);
    return WebChatReply(200, {'ok': true, 'id': _idOf(p), 'wire': w});
  }

  WebChatReply _postPart(XprsPacket p, String from, String room) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final key = xprsSetKey(p);
    final n = int.tryParse((p['n'] ?? '').split('/').first);
    if (key == null || n == null) return no(400, 'a part needs ts: and n:');
    final done = _parts.offer(p, clear: p['m'] ?? '', now: now());
    if (_partsHeld.length >= XprsPartTable.maxSets && !_partsHeld.containsKey(key)) {
      _partsHeld.remove(_partsHeld.keys.first);
    }
    if (done == null) {
      final held = (_partsHeld[key] ?? 0) + 1;
      _partsHeld[key] = held;
      return WebChatReply(202, {'ok': true, 'held': held});
    }
    _partsHeld.remove(key);
    final whole = done.sig == null ? done.packet : done.packet.with_('sig', done.sig!);
    if (xprsVerify(whole, keyOf(_base(from))) != XprsSigState.verified) {
      return no(409, 'the signature does not cover the whole post, or the key is unknown');
    }
    final w = whole.encode();
    keep!(w);
    _bindRoomFiles(w, room);
    _roomSaid(room, w);
    return WebChatReply(200, {'ok': true, 'id': _idOf(whole), 'wire': w, 'parts': done.partIds.length});
  }

  /// The topic index of a forum room (API-HTTP.md, XPRS.md 18.5).
  WebChatReply _roomTopics(String call, String? session) {
    final room = _hostedRoom(call);
    if (room == null || !_mayRead(room, session)) {
      return const WebChatReply(404, {'ok': false, 'error': 'no such room'});
    }
    final k = _rooms[room]!['kind'];
    if (k != 'forum' && !collectionKinds.contains(k)) {
      return const WebChatReply(400, {'ok': false, 'error': 'not a forum or collection room'});
    }
    final mod = _roomModeration(room);
    final rows = roomRows!(room: room, types: const ['blog'], limit: forumWindow);
    return WebChatReply(200, {
      'ok': true,
      'room': room,
      'topics': forumTopics(rows, removed: mod.removed, away: mod.away),
    });
  }

  /// Sign [act] (the fields after `ts:`) as the station, the admin of
  /// [room], and file it.
  String? _roomSign(String room, Map<String, String?> act) {
    final scalar = roomKeys!.scalar(room);
    if (scalar == null) return 'this station is not the admin of that room';
    final ts = now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${ts.year}-${two(ts.month)}-${two(ts.day)}_'
        '${two(ts.hour)}:${two(ts.minute)}:${two(ts.second)}';
    final XprsPacket p;
    try {
      p = XprsPacket.of(
          {'t': 'moderate', 'f': _station, 'd': room, 'ts': stamp, ...act});
    } on ArgumentError {
      return 'malformed';
    }
    final signed = xprsSign(p, scalar);
    if (!groups!.offer(signed, nowMs: now().millisecondsSinceEpoch)) {
      return 'the act was not taken';
    }
    keep!(signed.encode());
    return null;
  }

  Map<String, dynamic> _roomJson(
      String call, Map<String, dynamic> meta, String? who, bool admin) {
    final r = groups!.rosterOf(call);
    final role = who == null ? 'none' : roleOf(who, group: call);
    final membersOnly =
        meta['visibility'] == 'private' || meta['posting'] != 'anyone';
    final sentAway =
        who != null && _roomModeration(call).away.contains(_base(who));
    List<String> having(XprsRole role) => [
          for (final e in r.roles.entries)
            if (e.value == role) e.key,
        ]..sort();
    return {
      'call': call,
      'name': meta['name'],
      'about': meta['about'] ?? '',
      'kind': meta['kind'] ?? 'chat',
      'visibility': meta['visibility'],
      // Sharing with other stations (10.10.1): the peers it lists, and the
      // ones that asked for it and were answered.
      'shared': meta['shared'] == true,
      'mesh': meta['mesh'] == true,
      if (meta['shared'] == true) ...{
        'peers': [for (final x in meta['peers'] as List? ?? const []) '$x'],
        'seen': [for (final x in meta['seen'] as List? ?? const []) '$x'],
      },
      if (meta['mirrored'] == true) ...{'mirrored': true, 'owner': meta['owner']},
      // Whose room it is, and the archives that keep it as well.
      'people': _peopleOf(meta).toList(),
      if (_keepers(meta) case final k when k.isNotEmpty) 'kept_by': k.toList(),
      'posting': meta['posting'],
      'role': role,
      if (role == 'invited' && who != null) ...{
        'offer': r.offers[_base(who)],
        'offer_role':
            r.offerRoles[_base(who)] == XprsRole.mod ? 'mod' : 'member',
      },
      // 10.4.2: open or closed to new posts.
      'state': r.closed ? 'closed' : 'open',
      'can_post': who != null &&
          !sentAway &&
          (r.closed
              ? role == 'mod' || role == 'admin'
              : (!membersOnly ||
                  role == 'member' ||
                  role == 'mod' ||
                  role == 'admin')),
      if (admin || role == 'mod') ...{
        'members': having(XprsRole.member),
        'moderators': having(XprsRole.mod),
        'invited': having(XprsRole.invited),
      },
      // A mesh: where this station stands in it, for the administrator.
      if (meta['kind'] == 'mesh') ...{
        'station_role': meta['mirrored'] == true ? roleOf(_station, group: call) : 'owner',
        if (r.offers[_station] != null) 'station_offer': r.offers[_station],
      },
    };
  }

  WebChatReply _roomList(String? session) {
    final who = sessionCall(session);
    final admin = _adminOf(session) != null;
    final out = <Map<String, dynamic>>[];
    final rooms = _rooms.entries.toList()
      ..sort((a, b) => '${a.value['name']}'.compareTo('${b.value['name']}'));
    for (final e in rooms) {
      final private = e.value['visibility'] == 'private';
      final role = who == null ? 'none' : roleOf(who, group: e.key);
      // A private room is not even listed to somebody who is not in it.
      if (private && !admin && role == 'none') continue;
      out.add(_roomJson(e.key, e.value, who, admin));
    }
    return WebChatReply(200, {'ok': true, 'rooms': out});
  }

  WebChatReply _roomAct(String body) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    Map<String, dynamic> b;
    try {
      b = Map<String, dynamic>.from(jsonDecode(body) as Map);
    } catch (_) {
      return no(400, 'malformed');
    }
    final session = '${b['session'] ?? ''}';
    if (b['action'] == 'keep') return _keepRooms(b, session);
    if (_adminOf(session) == null) {
      return no(403, "only the station's administrator manages rooms");
    }
    final rooms = _rooms;
    String? opt(String k, Set<String> allowed) {
      final v = b[k];
      if (v == null) return null;
      return allowed.contains(v) ? v as String : '';
    }

    final visibility = opt('visibility', const {'public', 'private'});
    final posting = opt('posting', const {'members', 'anyone'});
    final kind = opt('kind', const {'chat', 'forum', 'gallery', 'music', 'library', 'mesh'});
    if (visibility == '' || posting == '' || kind == '') {
      return no(400, 'visibility is public or private; posting members or anyone; kind chat, forum, gallery, music or library');
    }
    String clean(Object? v, int max) {
      final s = '${v ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
      return s.length > max ? s.substring(0, max) : s;
    }

    final action = b['action'];
    if (action == 'create') {
      final name = clean(b['name'], 32);
      if (name.isEmpty) return no(400, 'a room needs a name');
      final founding = roomKeys!.found(name);
      final call = founding?['f'];
      if (founding == null || call == null) {
        return no(503, 'could not found the room; try again');
      }
      groups!.offerIdentity(founding);
      keep!(founding.encode());
      if (kind == 'mesh' && _meshCall() != null) return no(409, 'this station is already in a mesh');
      rooms[call] = {
        'name': name,
        'about': clean(b['about'], 120),
        'kind': kind ?? 'chat',
        'visibility': visibility ?? 'public',
        'posting': visibility == 'private' ? 'members' : (posting ?? 'anyone'),
        'created': now().millisecondsSinceEpoch,
      };
      _saveRooms(rooms);
      // The administrator moderates the room too: offered, and accepted by
      // their own signature in the page (10.3.1).
      final admin = adminCall;
      if (admin != null && kind != 'mesh') _roomSign(call, {'grant': admin, 'role': 'mod'});
      return _roomListFor(session, call);
    }
    final call = _base('${b['call'] ?? ''}');
    if (action == 'mirror') {
      // A room another station holds (10.10.1, shared): this station keeps a
      // copy under the owner's record and never signs as the room.
      final owner = _base('${b['owner'] ?? ''}');
      if (!call.startsWith('X5') || !_callRe.hasMatch(call)) {
        return no(400, "call is the room's X5 callsign");
      }
      if (!_callRe.hasMatch(owner) || owner == _station || owner == call) {
        return no(400, 'owner is the station that holds the room');
      }
      if (rooms.containsKey(call)) return no(409, 'already a room here');
      if (kind == 'mesh' && _meshCall() != null) return no(409, 'this station is already in a mesh');
      final name = clean(b['name'], 32);
      rooms[call] = {
        'name': name.isEmpty ? call : name,
        'about': clean(b['about'], 120),
        'kind': kind ?? 'forum',
        'visibility': visibility ?? 'public',
        'posting': visibility == 'private' ? 'members' : (posting ?? 'anyone'),
        'mirrored': true,
        'owner': owner,
        'created': now().millisecondsSinceEpoch,
      };
      _saveRooms(rooms);
      onSync?.call(call);
      return _roomListFor(session, call);
    }
    final meta = rooms[call];
    if (meta == null) return no(404, 'no such room');
    switch (action) {
      case 'share':
        if (meta['mirrored'] == true) return no(400, 'a mirrored room is shared by its owner');
        // With the mesh (docs/plan-mesh-trust.md): served to every trusted
        // peer, who mirrors it on its own; a shared room, with the peers
        // being whoever the administrator trusts at the time.
        final mesh = b['mesh'] == true;
        final shared = b['shared'] == true || mesh;
        meta['mesh'] = mesh;
        final peers = <String>[
          for (final x in b['peers'] is List ? b['peers'] as List : const [])
            if (_callRe.hasMatch(_base('$x')) && _base('$x') != _station) _base('$x'),
        ];
        if (shared && meta['visibility'] == 'private' && peers.isEmpty) {
          return no(400, 'a private room is shared with named stations');
        }
        meta['shared'] = shared;
        meta['peers'] = peers.take(16).toList();
        if (!shared) meta.remove('seen');
        rooms[call] = meta;
        _saveRooms(rooms);
        return _roomListFor(session, call);
      case 'unmirror':
        if (meta['mirrored'] != true) return no(400, 'not a mirrored room');
        rooms.remove(call);
        _saveRooms(rooms);
        return _roomList(session);
      case 'sync':
        if (meta['mirrored'] != true && meta['shared'] != true) {
          return no(400, 'not a shared room');
        }
        onSync?.call(call);
        return _roomListFor(session, call);
      case 'update':
        if (b.containsKey('name')) {
          final name = clean(b['name'], 32);
          if (name.isEmpty) return no(400, 'a room needs a name');
          meta['name'] = name;
        }
        if (b.containsKey('about')) meta['about'] = clean(b['about'], 120);
        if (kind != null) meta['kind'] = kind;
        if (visibility != null) meta['visibility'] = visibility;
        if (posting != null) meta['posting'] = posting;
        if (meta['visibility'] == 'private') meta['posting'] = 'members';
        // Closed or open to new posts (10.4.2): an act the room signs, not
        // a setting, so every copy of the record agrees.
        final state = '${b['state'] ?? ''}';
        if (state == 'closed' || state == 'open') {
          final closedNow = groups!.rosterOf(call).closed;
          if (closedNow != (state == 'closed')) {
            final why = _roomSign(call, {'state': state});
            if (why != null) return no(409, why);
            onSync?.call(call);
          }
        }
        rooms[call] = meta;
        _saveRooms(rooms);
        return _roomListFor(session, call);
      case 'close':
        rooms.remove(call);
        _saveRooms(rooms);
        return _roomList(session);
      case 'add':
      case 'appoint':
      case 'remove':
        final who = _base('${b['member'] ?? ''}');
        if (!_callRe.hasMatch(who) || who == call) {
          return no(400, 'a callsign, please');
        }
        final body = switch (action) {
          'add' => {'grant': who},
          'appoint' => {'grant': who, 'role': 'mod'},
          _ => {'revoke': who},
        };
        // A mesh this station helps run but does not hold the key of: the
        // act is signed by this station, as the moderator it was made (10.3).
        final why = meta['mirrored'] == true && meta['kind'] == 'mesh'
            ? _stationAct(body, to: call, file: true)
            : _roomSign(call, body);
        if (why != null) return no(409, why);
        _trustedAt = 0;
        onSync?.call(call);
        return _roomListFor(session, call);
      case 'accept':
        // This station accepts what a mesh offered it, by its own signature
        // (26.3.1): the record carries the offer's identifier.
        final r = groups!.rosterOf(call);
        final offer = r.offers[_station];
        if (offer == null) return no(409, 'nothing offered to this station');
        final role = r.offerRoles[_station] == XprsRole.mod ? 'mod' : 'member';
        final why = _stationAct({'r': offer, 'accept': role}, to: call, file: true);
        if (why != null) return no(409, why);
        _trustedAt = 0;
        onSync?.call(call);
        return _roomListFor(session, call);
    }
    return no(400,
        'action must be create, update, close, add, appoint, remove, accept, share, mirror, unmirror or sync');
  }

  /// May [group]'s rows be served to [asker] over `cmd:history` (10.10.1)?
  /// Null: not a room here. False: a room not shared with them. True: a
  /// shared room's listed peer, anybody for a public room shared with no
  /// list, or the owner of a room this station mirrors. An unlisted asker a
  /// public room answered is remembered (bounded), so the room asks them back.
  bool? roomServable(String group, String asker) {
    final meta = _hostsRooms ? _rooms[_base(group)] : null;
    if (meta != null && _keepers(meta).contains(_base(asker))) return true;
    return _roomServable(group, asker);
  }

  /// Whether [who] may read the hosted room [group]; null: not a room here.
  bool? roomReadable(String group, String who) {
    final call = _hostedRoom(group);
    if (call == null) return null;
    return _rooms[call]!['visibility'] != 'private' || _isMember(call, _base(who));
  }

  /// Whose room it is: the people of this station, or the person whose archive
  /// this station is.
  Set<String> _peopleOf(Map<String, dynamic> meta) => {
        if (meta['mirrored'] == true)
          _base('${meta['person'] ?? ''}')
        else ...[
          for (final o in stationOwners()) _base(o),
          _base(adminCall ?? ''),
        ],
      }.where((c) => c.startsWith('X1')).toSet();

  /// The other stations that keep a public room: every archive its people
  /// declared (XPRS.md 10.10.1). A person is never what a room depends on; any
  /// one of their archives serves it and takes posts, and they bring each other
  /// up to date. Not a private room, nor one its owner took back (`shared` off).
  Set<String> _keepers(Map<String, dynamic> meta) {
    if (meta['kind'] == 'mesh' || meta['visibility'] == 'private') return const {};
    if (meta['mirrored'] != true && meta['shared'] == false) return const {};
    final of = holdersOf;
    if (of == null) return const {};
    return {for (final p in _peopleOf(meta)) ...of(p).map(_base)}..remove(_station);
  }

  /// The rooms of this station that [person]'s archives keep, as they are
  /// handed over ([_keepRooms]).
  List<Map<String, dynamic>> roomsToKeep(String person) {
    if (!_hostsRooms) return const [];
    return [
      for (final e in _rooms.entries)
        if (e.value['mirrored'] != true &&
            _keepers(e.value).isNotEmpty &&
            _peopleOf(e.value).contains(_base(person)))
          if (foundingWire?.call(e.key) case final id?)
            {
              'call': e.key,
              'name': e.value['name'],
              'about': e.value['about'] ?? '',
              'kind': e.value['kind'] ?? 'chat',
              'posting': e.value['posting'] ?? 'anyone',
              'identity': id,
            }
    ];
  }

  /// The people whose rooms this station holds as their own.
  Set<String> get roomPeople => {
        for (final e in _hostsRooms ? _rooms.values : const <Map<String, dynamic>>[])
          if (e['mirrored'] != true) ..._peopleOf(e)
      };

  /// The signed identity a room of this station was founded with, from the
  /// host's archive.
  String? Function(String room)? foundingWire;

  static const Set<String> _keptKinds = {'chat', 'forum', 'gallery', 'music', 'library'};

  /// `{"action":"keep","person":X1,"owner":X3,"rooms":[...]}`: the station
  /// [owner] of that person hands over the list of their public rooms, and this
  /// station, an archive the person declared, keeps them. The whole list each time:
  /// what is not in it any more is let go.
  WebChatReply _keepRooms(Map<String, dynamic> b, String session) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final who = _base(sessionCall(session) ?? '');
    final owner = _base('${b['owner'] ?? ''}'), person = _base('${b['person'] ?? ''}');
    if (who.isEmpty || (who != owner && who != person)) {
      return no(403, 'rooms are handed over by their station');
    }
    // The person's own signed list is the permission, for both stations.
    final holds = holdersOf?.call(person).map(_base).toSet() ?? const <String>{};
    if (owner == _station || !holds.contains(_station) || !holds.contains(owner)) {
      return no(403, 'this station is not an archive of that person');
    }
    final list = b['rooms'];
    if (list is! List) return no(400, 'rooms is a list');
    final rooms = _rooms;
    final kept = <String>{};
    for (final x in list) {
      if (x is! Map || kept.length >= _keptMax) continue;
      final call = _base('${x['call'] ?? ''}');
      final id = XprsPacket.parse('${x['identity'] ?? ''}');
      final kind = '${x['kind'] ?? 'chat'}';
      if (!call.startsWith('X5') || !_callRe.hasMatch(call) || !_keptKinds.contains(kind)) continue;
      // Founded by the station that hands it over, by the room's own word.
      if (id == null || _base(id['f'] ?? '') != call ||
          !xprsArchivesCsv(id).split(',').map(_base).contains(owner)) {
        continue;
      }
      final have = rooms[call];
      if (have != null && (have['mirrored'] != true || have['owner'] != owner)) continue;
      groups!.offerIdentity(id);
      if (groups!.foundingOf(call) == null) continue; // its signature did not hold
      if (have == null) keep!(id.encode());
      String words(String k, int max) {
        final t = '${x[k] ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
        return t.length > max ? t.substring(0, max) : t;
      }

      final name = words('name', 32);
      rooms[call] = {
        ..._mirroredMeta(owner, name.isEmpty ? call : name, kind, 'public',
            x['posting'] == 'members' ? 'members' : 'anyone'),
        'about': words('about', 120),
        'person': person,
        'created': have?['created'] ?? now().millisecondsSinceEpoch,
      };
      kept.add(call);
    }
    final gone = [
      for (final e in rooms.entries)
        if (e.value['mirrored'] == true && e.value['owner'] == owner &&
            e.value['person'] == person && !kept.contains(e.key))
          e.key
    ];
    gone.forEach(rooms.remove);
    _saveRooms(rooms);
    for (final c in kept) {
      onSync?.call(c);
    }
    return WebChatReply(200, {'ok': true, 'kept': kept.toList()});
  }

  /// Rooms of one person an archive keeps.
  static const int _keptMax = 64;

  /// Something was said in a room that others keep: [wires] go to one of
  /// [keepers] at once, and the rest learn it from there.
  void Function(List<String> wires, List<String> keepers)? onRoomSaid;

  void _roomSaid(String room, String wire) {
    final k = {
      ..._keepers(_rooms[room]!),
      if (_rooms[room]!['mirrored'] == true && _rooms[room]!['person'] != null)
        _base('${_rooms[room]!['owner']}'),
    };
    if (k.isNotEmpty) onRoomSaid?.call([wire], k.toList());
  }

  bool? _roomServable(String group, String asker) {
    if (!_hostsRooms) return null;
    final rooms = _rooms;
    final call = _base(group);
    final meta = rooms[call];
    if (meta == null) return null;
    final a = _base(asker);
    if (a.isEmpty || a == _station) return false;
    if (meta['kind'] == 'mesh') {
      // Its record to every station on its roster, the invited included (so
      // an invitee can read what it is offered), and to whoever holds it.
      if (a == _base('${meta['owner'] ?? ''}')) return true;
      return (groups?.rosterOf(call).roles[a] ?? XprsRole.none) != XprsRole.none;
    }
    if (meta['mirrored'] == true) return a == _base('${meta['owner'] ?? ''}');
    if (meta['shared'] != true) return false;
    if (meta['mesh'] == true) return isTrusted(a);
    final peers = [for (final x in meta['peers'] as List? ?? const []) '$x'];
    if (peers.contains(a)) return true;
    if (peers.isNotEmpty || meta['visibility'] == 'private') return false;
    final seen = [for (final x in meta['seen'] as List? ?? const []) '$x'];
    if (!seen.contains(a)) {
      seen.add(a);
      meta['seen'] = seen.length > 16 ? seen.sublist(seen.length - 16) : seen;
      rooms[call] = meta;
      _saveRooms(rooms);
    }
    return true;
  }

  /// The stations that hold a copy of [group] besides this one: a shared
  /// room's listed peers and the ones seen asking, a mirrored room's owner.
  /// Named in a `404 m:try` so a third station finds a holder (12.9).
  List<String> roomPeers(String group) {
    if (!_hostsRooms) return const [];
    final meta = _rooms[_base(group)];
    if (meta == null) return const [];
    if (meta['mirrored'] == true) {
      final o = _base('${meta['owner'] ?? ''}');
      return {if (o.isNotEmpty) o, ..._keepers(meta)}.toList();
    }
    if (meta['shared'] != true) return _keepers(meta).toList();
    if (meta['mesh'] == true) return {...trustedSet(), ..._keepers(meta)}.toList();
    return {
      ..._keepers(meta),
      for (final x in meta['peers'] as List? ?? const []) '$x',
      for (final x in meta['seen'] as List? ?? const []) '$x',
    }.toList();
  }

  /// The stations this one trusts (docs/plan-mesh-trust.md): in `named`
  /// mode the administrator's list; in `mesh` mode the roster of the mesh
  /// group (members, moderators and the station that holds it, never the
  /// invited); in `open` mode nobody. Recomputed at most every 30 seconds:
  /// the roster changes when an act arrives, and this is asked per packet.
  Set<String> trustedSet() {
    final t = now().millisecondsSinceEpoch;
    if (t - _trustedAt < 30000) return _trusted;
    _trustedAt = t;
    final s = settings;
    final mode = '${s['peers_mode']}';
    final out = <String>{};
    if (mode == 'named') {
      out.addAll(xprsCallsignList(s['peers']).map(_base));
    } else if (mode == 'mesh') {
      final g = _meshCall();
      if (g != null && groups != null) {
        final meta = _rooms[g]!;
        final owner = _base('${meta['owner'] ?? ''}');
        if (owner.isNotEmpty) out.add(owner);
        for (final e in groups!.rosterOf(g).roles.entries) {
          final c = _base(e.key);
          if (c.startsWith('X5')) continue; // the group itself, as its admin
          if (e.value == XprsRole.member || e.value == XprsRole.mod || e.value == XprsRole.admin) {
            out.add(c);
          }
        }
      }
    }
    out.remove(_station);
    return _trusted = out;
  }

  Set<String> _trusted = const {};
  int _trustedAt = 0;

  bool isTrusted(String call) => trustedSet().contains(_base(call));

  /// The mesh group this station is in, held or mirrored: one at most.
  String? _meshCall() {
    if (!_hostsRooms) return null;
    for (final e in _rooms.entries) {
      if (e.value['kind'] == 'mesh') return e.key;
    }
    return null;
  }

  /// Whom this station asks, of those it trusts (docs/plan-mesh-trust.md):
  /// every record is a signed original that each member keeps and serves,
  /// so a few peers carry the mesh as well as all of them, at a fraction of
  /// the asks. [syncFanout] of them, a different few each week so the load
  /// spreads, chosen the same way on every restart.
  static const int syncFanout = 4;
  List<String> syncSet() {
    final all = trustedSet().toList();
    if (all.length <= syncFanout) return all;
    final week = now().millisecondsSinceEpoch ~/ (7 * 86400000);
    int h(String c) {
      var x = 0x811c9dc5;
      for (final u in '$_station|$c|$week'.codeUnits) {
        x = ((x ^ u) * 0x01000193) & 0xffffffff;
      }
      return x;
    }
    all.sort((a, b) => h(a).compareTo(h(b)));
    return all.take(syncFanout).toList();
  }

  /// A room a trusted peer hosts and shares with the mesh, met in its answer
  /// (XprsGroupMirror.onMeshRoom): mirrored here when it is new.
  void autoMirror(String room, String peer, String nick) {
    if (!_hostsRooms) return;
    final call = _base(room), owner = _base(peer);
    if (!isTrusted(owner)) return;
    final rooms = _rooms;
    if (!call.startsWith('X5') || !_callRe.hasMatch(call)) return;
    final have = rooms[call];
    if (have != null) {
      // Met first by a post, named by its identity when that arrives.
      if (have['mirrored'] == true && have['owner'] == owner && have['name'] == call && nick.isNotEmpty) {
        have['name'] = _nickName(nick);
        rooms[call] = have;
        _saveRooms(rooms);
      }
      return;
    }
    rooms[call] = _mirroredMeta(owner, nick.isEmpty ? call : _nickName(nick), 'forum', 'public', 'anyone');
    _saveRooms(rooms);
    onSync?.call(call);
  }

  /// A room's nick is a label (`antenna-talk`, _roomIdentity); its name
  /// reads as words: `Antenna talk`.
  static String _nickName(String nick) {
    final w = nick.replaceAll('-', ' ').trim();
    return w.isEmpty ? nick : w[0].toUpperCase() + w.substring(1);
  }

  Map<String, Object?> _mirroredMeta(String owner, String name, String kind, String visibility, String posting) => {
        'name': name,
        'about': '',
        'kind': kind,
        'visibility': visibility,
        'posting': visibility == 'private' ? 'members' : posting,
        'mirrored': true,
        'owner': owner,
        'created': now().millisecondsSinceEpoch,
      };

  /// Every (group, peer) this station keeps in step (XprsGroupMirror): a
  /// mirrored room with its owner, a shared room with each peer it lists or
  /// has seen asking.
  List<MirrorPair> mirrorPairs() {
    if (!_hostsRooms) return const [];
    final out = <MirrorPair>[];
    for (final e in _rooms.entries) {
      final meta = e.value;
      if (meta['kind'] == 'mesh') {
        // The mesh's own record: with its holder, a few members, and every
        // station invited and not yet answered (its acceptance is here).
        final r = groups?.rosterOf(e.key);
        final peers = <String>{
          if (meta['mirrored'] == true) _base('${meta['owner'] ?? ''}'),
          ...syncSet(),
          for (final x in r?.roles.entries ?? const <MapEntry<String, XprsRole>>[])
            if (x.value == XprsRole.invited) _base(x.key),
        }..remove(_station)..remove('');
        for (final p in peers) {
          out.add(MirrorPair(group: e.key, peer: p));
        }
      } else if (meta['mirrored'] == true) {
        final owner = _base('${meta['owner'] ?? ''}');
        for (final p in {if (owner.isNotEmpty) owner, ..._keepers(meta)}) {
          out.add(MirrorPair(group: e.key, peer: p));
        }
      } else if (meta['shared'] != true) {
        for (final p in _keepers(meta)) {
          out.add(MirrorPair(group: e.key, peer: p));
        }
      } else {
        final peers = meta['mesh'] == true
            ? trustedSet()
            : <String>{
                ..._keepers(meta),
                for (final x in meta['peers'] as List? ?? const []) '$x',
                for (final x in meta['seen'] as List? ?? const []) '$x',
              };
        for (final p in peers) {
          out.add(MirrorPair(group: e.key, peer: p));
        }
      }
    }
    // The neighbours (12.9.3): each trusted peer's noticeboard, kept in step.
    for (final p in syncSet()) {
      out.add(MirrorPair(peer: p, kinds: XprsGroupMirror.neighbourKinds));
    }
    return out;
  }

  WebChatReply _roomListFor(String session, String call) {
    final r = _roomList(session);
    return WebChatReply(200, {...r.json, 'room': call});
  }

  /// A moderator's act, or a person's acceptance, signed in the browser.
  WebChatReply _moderateFromVisitor(XprsPacket p, String from, String peer) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    final g = groups;
    final st = _station;
    if (g == null || st.isEmpty) return no(403, 'no moderation here');
    final target = _base(p['d'] ?? '');
    final room = _hostedRoom(target);
    if (target != st && room == null) return no(403, "only this station's rooms");
    if (_base(from) == st || _base(from) == target) {
      return no(403, 'not as this station');
    }
    // A record is only as good as its signatures: an act this station cannot
    // verify changes nothing, so it is not taken in.
    if (xprsVerify(p, keyOf(_base(from))) != XprsSigState.verified) {
      return no(403, 'not signed by a key this station knows');
    }
    final self = p.has('accept') || p.has('leave');
    if (!self) {
      // Appointing and listing folders are the admin's, which the station
      // signs; a moderator may grant plain membership (10.3).
      if (p.has('grant') && p.has('role')) {
        return no(403, 'only the administrator appoints');
      }
      if (roleOf(from, group: target) != 'mod') {
        return no(403, 'not a moderator here');
      }
    }
    // Not paced like a post: only a verified moderator, or somebody answering
    // an offer made to them, gets this far.
    g.offer(p);
    final w = p.encode();
    // A hosted room's record stays at the station (10.10.1).
    if (room != null) {
      keep!(w);
    } else {
      receive(w);
    }
    return WebChatReply(200, {'ok': true, 'id': _idOf(p), 'wire': w});
  }

  /// Sign [act] (the fields after `ts:`) as this station about its own
  /// rooms, file it and air it.
  String? _stationAct(Map<String, String?> act, {String? to, bool file = false}) {
    final g = groups;
    final st = _station;
    final sign = signAsStation;
    if (g == null || sign == null || st.isEmpty) return 'no moderation here';
    final ts = now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${ts.year}-${two(ts.month)}-${two(ts.day)}_'
        '${two(ts.hour)}:${two(ts.minute)}:${two(ts.second)}';
    final p = sign(XprsPacket.of(
        {'t': 'moderate', 'f': st, 'd': to ?? st, 'ts': stamp, ...act}).encode());
    if (p == null) return 'this station cannot sign';
    if (!g.offer(p, nowMs: now().millisecondsSinceEpoch)) {
      return 'the act was not taken';
    }
    // A mesh's act is filed and travels by the mesh's own asks (10.10.1),
    // never aired: the record is the members' business.
    if (file) {
      keep!(p.encode());
    } else {
      (publish ?? receive)(p.encode());
    }
    return null;
  }

  static final RegExp _callRe = RegExp(r'^[A-Z0-9]{3,12}(-[A-Z0-9]{1,3})?$');

  /// An undirected row written for the Local room (`scope:local`).
  /// A row a public moderator's removal names but does not reach (10.10.3):
  /// only an undirected message said beyond the Local room is theirs. A
  /// removal can arrive before its target, so the row is judged when served.
  static bool _publicSpares(Map<String, dynamic> r) =>
      XprsPublicModerators.instance.removed.contains('${r['id']}') &&
      (r['type'] != 'message' ||
          '${r['to'] ?? ''}'.isNotEmpty ||
          _isLocalRow(r));

  static bool _isLocalRow(Map<String, dynamic> r) {
    final p = XprsPacket.parse('${r['wire'] ?? ''}');
    return p != null && xprsScope(p).scope == XprsScope.local;
  }

  // ---- the administrator -------------------------------------------------

  /// Store key holding the administrator as `{call, key}`. Public so a host
  /// installer can seed one before the station starts.
  static const adminKey = 'webchat.admin';
  static const _kAdmin = adminKey;

  /// The store key holding the settings as one JSON object (a host reads its
  /// own switches from it when the API is not running, e.g. from a timer).
  static const settingsKey = 'webchat.settings';
  static const _kSettings = settingsKey;
  final Map<String, String> _mem = {};

  String? _load(String k) => store != null ? store!.getString(k) : _mem[k];
  void _save(String k, String? v) {
    if (v == null) {
      if (store != null) {
        store!.remove(k);
      } else {
        _mem.remove(k);
      }
    } else if (store != null) {
      store!.setString(k, v);
    } else {
      _mem[k] = v;
    }
  }

  Map<String, dynamic> _json(String k) {
    try {
      final v = _load(k);
      return v == null ? {} : Map<String, dynamic>.from(jsonDecode(v) as Map);
    } catch (_) {
      return {};
    }
  }

  /// The administrator's callsign, or null when the station has none.
  String? get adminCall => _json(_kAdmin)['call'] as String?;

  /// The settings and their defaults. Kept to what the page can explain.
  static const Map<String, Object> settingDefaults = {
    // Who reads each chat room through this page: everyone, local (the
    // station's own network), nobody. Its administrator and moderators
    // always do.
    'room_local_read': 'local',
    'room_regional_read': 'everyone',
    'room_global_read': 'everyone',
    // Who writes in it: everyone, asked (people its administrator let in,
    // who asked from the page), local (the station's network), nobody.
    // What a visitor writes goes out on the station's radios, so nobody
    // does until let in.
    'room_local_write': 'asked',
    'room_regional_write': 'asked',
    'room_global_write': 'asked',
    // Who may post an alert (t:warning, t:info) through this station: the
    // moderators and the administrator, or everyone (XPRS.md 10.10.2).
    'who_may_alert': 'moderators',
    // The mesh (docs/plan-mesh-trust.md, xprs_mesh_policy.dart): how far
    // away a kind may come from and still be kept; whose words are fetched
    // from anywhere; which stations this one exchanges records with.
    'reach_alerts': 'regional',
    'reach_posts': 'regional',
    'reach_chat': 'global',
    'follow': '',
    'peers_mode': 'open',
    'peers': '',
  };

  /// Told after the administrator changed the settings, with the new map:
  /// the host rebuilds what reads them on a hot path (the mesh policy).
  void Function(Map<String, Object> settings)? onSettings;

  /// The names keeper (XPRS.md 13.0.3, `/api/names`), on a host that keeps a
  /// zone for other stations. Null: this station keeps no names.
  NamesKeeper? names;

  /// The callsigns whose signed statement (XPRS.md 6.3.3) says [idtype]
  /// [data] is theirs, strongest first. Null: this station keeps no people.
  List<String> Function(String idtype, String data)? statedBy;

  /// Is it known whose [data] is, from both sides (6.3.3)? [statedBy] then
  /// names that person alone; a page acts on nobody else.
  bool Function(String idtype, String data)? provenOwner;

  /// The statements behind [statedBy]: each claimant's newest identity
  /// packet of that kind that names [data].
  WebChatReply _stated(String idtype, String data) {
    final rows = <Map<String, Object?>>[];
    for (final call in statedBy!(idtype, data).take(4)) {
      for (final r in publicRows(
          types: const ['identity'], from: call, visitor: null, limit: 20)) {
        final p = XprsPacket.parse('${r['wire'] ?? ''}');
        if (p == null || p['idtype'] != idtype) continue;
        if (!(p['data'] ?? '').split(',').map((v) => v.trim()).contains(data)) continue;
        rows.add(r);
        break;
      }
    }
    return WebChatReply(200, {
      'ok': true,
      'count': rows.length,
      'rows': rows,
      if (rows.isNotEmpty && (provenOwner?.call(idtype, data) ?? false)) 'proven': true,
    });
  }

  /// Where the internet reaches this web chat, from the host's public-name
  /// service (the server edition): reported on /api/services as `urls` and
  /// `urls_pending`, and the page then offers its Station view. Null: the
  /// host has no such service (a hotspot, the app).
  WebAddresses Function()? addresses;

  static final RegExp _meshCallRe = RegExp(r'^X[1-5][A-Z0-9]{2,5}$');
  static final RegExp _npubRe = RegExp(r'^npub1[a-z0-9]{58}$');

  /// A setting the page defines for itself (`page_banner`, `page_css`,
  /// `page_logo`, whatever it adds next): a string the station stores as
  /// given and reports under `page` on /api/services. The page owns its
  /// meaning; the station owns nothing but the bound.
  static const String pagePrefix = 'page_';
  static const int maxPageSettingChars = 8000;

  Map<String, Object> get settings {
    final s = _json(_kSettings);
    // Before the rooms had their own: local_private (Local kept to the
    // network) and who_may_post (one rule for every room). A station whose
    // administrator chose them keeps that choice; "everyone", the old
    // default, is stored by any save and says nothing.
    if (s['room_local_read'] == null && s['local_private'] == false) {
      s['room_local_read'] = 'everyone';
    }
    final old = s['who_may_post'];
    if (old == 'local' || old == 'nobody') {
      for (final r in chatRooms) {
        s['room_${r}_write'] ??= old;
      }
    }
    return {
      for (final e in settingDefaults.entries)
        e.key: (s[e.key] ?? e.value) as Object,
      for (final e in hostSwitches.entries)
        e.key: (s[e.key] is bool ? s[e.key] : e.value) as Object,
      for (final e in s.entries)
        if (e.key.startsWith(pagePrefix) && e.value is String) e.key: e.value as Object,
    };
  }

  /// The three chat rooms, by the `scope:` of what is said in them.
  static const List<String> chatRooms = ['local', 'regional', 'global'];
  static const Set<String> roomReadModes = {'everyone', 'local', 'nobody'};
  static const Set<String> roomWriteModes = {'everyone', 'asked', 'local', 'nobody'};

  /// The chat room [p] is said in, or null when it is no room's (a message
  /// to somebody, a post, anything but a message).
  static String? chatRoomOf(XprsPacket p) {
    if (p.type != 'message' || p.has('d')) return null;
    final s = (p['scope'] ?? '').trim();
    return s == 'local' || s == 'regional' ? s : 'global';
  }

  static String? _chatRoomOfRow(Map<String, dynamic> r) {
    final p = XprsPacket.parse('${r['wire'] ?? ''}');
    return p == null ? null : chatRoomOf(p);
  }

  /// Whether [call] (a proven visitor, or null) reaching this page from
  /// [peer] may read [room].
  bool mayReadRoom(String room, String peer, String? call) {
    switch ('${settings['room_${room}_read']}') {
      case 'everyone':
        return true;
      case 'local':
        if (isLocalPeer(peer)) return true;
    }
    return call != null && _isStaff(call);
  }

  /// How a person logged in on this station's terminal is named as a peer
  /// (XprsPerson); no network address looks like it.
  static const String terminalPeer = 'term:';

  /// Why [call] may not write in [room] from [peer], or null when they may.
  String? _roomWriteRefusal(String room, String peer, String call,
      {required bool verified}) {
    final name = '${room[0].toUpperCase()}${room.substring(1)}';
    if (verified && _isStaff(call)) return null;
    if (!mayReadRoom(room, peer, verified ? call : null)) {
      return '$name is closed on this station';
    }
    switch ('${settings['room_${room}_write']}') {
      case 'everyone':
        return null;
      case 'local':
        return isLocalPeer(peer) ? null : "only from this station's network";
      case 'asked':
        if (verified && _writersOf(room).contains(call)) return null;
        // Logged in on this station's terminal, with their key: that door
        // lets one message a minute through (XprsPerson.pace), which is what
        // asking first is for.
        if (verified && peer.startsWith(terminalPeer)) return null;
        return 'ask to write in $name first';
    }
    return '$name is read-only on this station';
  }

  // Who was let in to write in a room, and who asked: kept on the station.
  static const _kWriters = 'webchat.writers';
  static const _kAsks = 'webchat.asks';
  static const int maxAsks = 200;

  Set<String> _writersOf(String room) {
    final w = _json(_kWriters)[room];
    return w is List ? {for (final c in w) '$c'} : <String>{};
  }

  void _setWriter(String room, String call, bool on) {
    final all = _json(_kWriters);
    final set = _writersOf(room);
    on ? set.add(call) : set.remove(call);
    all[room] = (set.toList()..sort());
    _save(_kWriters, jsonEncode(all));
  }

  List<Map<String, dynamic>> get _asks {
    final v = _load(_kAsks);
    if (v == null) return [];
    try {
      return [
        for (final a in jsonDecode(v) as List) Map<String, dynamic>.from(a as Map)
      ];
    } catch (_) {
      return [];
    }
  }

  void _dropAsk(String room, String call) => _save(
      _kAsks,
      jsonEncode([
        for (final a in _asks)
          if (!(a['room'] == room && a['call'] == call)) a
      ]));

  /// The rooms as [call] from [peer] finds them: the rules, and what they
  /// may do in each (the page shows a room it may not write in read-only,
  /// with a way to ask).
  Map<String, dynamic> _roomsFor(String? call, String peer) => {
        for (final r in chatRooms)
          r: {
            'read': settings['room_${r}_read'],
            'write': settings['room_${r}_write'],
            'may_read': mayReadRoom(r, peer, call),
            'may_write': call != null &&
                _roomWriteRefusal(r, peer, call, verified: true) == null,
            if (call != null)
              'asked': _asks.any((a) => a['room'] == r && a['call'] == call),
          },
      };

  /// The session's callsign when it is the administrator's, proven by the
  /// same key it was claimed with.
  String? _adminOf(String? session) {
    final call = sessionCall(session);
    // Whoever holds the station's own key is its operator.
    if (call != null && _isThisStation(call)) return call;
    final a = _json(_kAdmin);
    if (call == null || a['call'] != call) return null;
    final key = keyOf(call);
    if (key == null || HEX.encode(key) != a['key']) return null;
    return call;
  }

  WebChatReply _adminState(String? session, String peer) {
    final admin = adminCall;
    final you = _adminOf(session) != null;
    final local = isLocalPeer(peer);
    return WebChatReply(200, {
      'ok': true,
      'admin': admin,
      // The people this station belongs to (11.9, as its `s:policy` answer
      // says on the air): a person's page opened through one of their
      // devices checks it is theirs here. A phone has them from its first
      // start; an administrator only once somebody claimed it on the page.
      'owners': stationOwners(),
      'you': you,
      'local': local,
      // Who could claim now: nobody holds it and the asker is on the network.
      'claimable': admin == null && local,
      'rooms': _roomsFor(sessionCall(session), peer),
      if (you) 'settings': {...settings, ..._placeSettings},
      if (you) 'asks': _asks,
      if (you) 'writers': {for (final r in chatRooms) r: _writersOf(r).toList()..sort()},
      if (bridges != null && _bridgesOwner(session)) 'bridges': bridges!.state(),
      if (groups != null) ..._moderationState(session, you),
      // Whose removals this station honours in Regional and Global
      // (10.10.3); the page offers Delete to a visitor whose key is one.
      'public_moderators': [
        for (final m in XprsPublicModerators.instance.list)
          if (m.standsAt(now().millisecondsSinceEpoch)) m.npub,
      ],
    });
  }

  /// The asker's place in the record, and for a moderator or the admin the
  /// record itself: moderators, invitations, people sent away.
  Map<String, dynamic> _moderationState(String? session, bool you) {
    final call = sessionCall(session);
    final r = groups!.rosterOf(_station);
    final role = call == null ? 'none' : roleOf(call);
    final t = now().millisecondsSinceEpoch;
    final out = <String, dynamic>{
      'station': _station,
      'role': role,
      if (role == 'invited' && call != null) 'offer': r.offers[_base(call)],
    };
    if (you || role == 'mod') {
      out['moderators'] = [
        for (final e in r.roles.entries)
          if (e.value == XprsRole.mod) e.key,
      ]..sort();
      out['invited'] = [
        for (final e in r.roles.entries)
          if (e.value == XprsRole.invited && r.offers.containsKey(e.key)) e.key,
      ]..sort();
      out['away'] = [
        for (final e in r.away.entries)
          if (e.value == 0 || e.value > t)
            {
              'call': e.key,
              if (e.value > 0)
                'until': DateTime.fromMillisecondsSinceEpoch(e.value, isUtc: true)
                    .toIso8601String(),
            },
      ];
    }
    return out;
  }

  /// Whether [session] may see and change this station's identities on
  /// other networks: the administrator, and one of the station's owners
  /// (11.9) or the station itself. A phone's page can be claimed by a
  /// visitor on its network; that makes them its room administrator, never
  /// the keeper of its owner's identities.
  bool _bridgesOwner(String? session) {
    final a = _adminOf(session);
    if (a == null) return false;
    if (_isThisStation(a)) return true;
    final me = _base(a);
    return stationOwners().any((o) => _base(o) == me);
  }

  /// A `bridges.*` action of the administrator's, or null when the body is
  /// another action (for [_adminAct]).
  Future<WebChatReply?> _bridgesAct(String body, String peer) async {
    final br = bridges;
    if (br == null) return null;
    Map<String, dynamic> b;
    try {
      b = Map<String, dynamic>.from(jsonDecode(body) as Map);
    } catch (_) {
      return null;
    }
    final action = '${b['action'] ?? ''}';
    if (!action.startsWith('bridges.')) return null;
    final session = '${b['session'] ?? ''}';
    if (!_bridgesOwner(session)) {
      return WebChatReply(403, {'ok': false, 'error': 'not an owner of this station'});
    }
    final why = await br.act(b);
    if (why != null) return WebChatReply(400, {'ok': false, 'error': why});
    return _adminState(session, peer);
  }

  WebChatReply _adminAct(String body, String peer) {
    WebChatReply no(int status, String why) =>
        WebChatReply(status, {'ok': false, 'error': why});
    Map<String, dynamic> b;
    try {
      b = Map<String, dynamic>.from(jsonDecode(body) as Map);
    } catch (_) {
      return no(400, 'malformed');
    }
    final session = '${b['session'] ?? ''}';
    switch (b['action']) {
      case 'claim':
        // Paced like a post: claiming is the one act open to anybody.
        // Setting and releasing need the administrator's session already.
        if (!_allowed(peer)) return no(429, 'slow down');
        final call = sessionCall(session);
        if (call == null) return no(403, 'prove your key first (a session)');
        if (adminCall != null) return no(409, 'this station has an administrator');
        if (!isLocalPeer(peer)) {
          return no(403, "claim it from the station's own network");
        }
        final key = keyOf(call);
        if (key == null) return no(409, 'identity unknown');
        _save(_kAdmin, jsonEncode({'call': call, 'key': HEX.encode(key)}));
        // The administrator moderates too: the station offers them the role,
        // and their page accepts it with their own signature (10.3.1).
        if (groups != null && roleOf(call) != 'mod') {
          _stationAct({'grant': call, 'role': 'mod'});
        }
        return _adminState(session, peer);
      case 'appoint':
      case 'dismiss':
      case 'lift':
        if (_adminOf(session) == null) return no(403, 'not the administrator');
        final who = _base('${b['call'] ?? ''}');
        if (!_callRe.hasMatch(who)) return no(400, 'a callsign, please');
        if (who == _station) return no(400, 'not the station itself');
        // 10.10: a grant with role:mod appoints; a grant without a role makes
        // somebody an ordinary visitor again (dismisses, or lifts).
        final why = _stationAct(b['action'] == 'appoint'
            ? {'grant': who, 'role': 'mod'}
            : {'grant': who});
        if (why != null) return no(409, why);
        return _adminState(session, peer);
      case 'release':
        if (_adminOf(session) == null) return no(403, 'not the administrator');
        _save(_kAdmin, null);
        return _adminState(session, peer);
      case 'ask':
        // A visitor asks to write in a room its administrator lets people
        // into one by one; paced like a post.
        if (!_allowed(peer)) return no(429, 'slow down');
        final call = sessionCall(session);
        if (call == null) return no(403, 'prove your key first (a session)');
        final room = '${b['room'] ?? ''}';
        if (!chatRooms.contains(room)) return no(400, 'local, regional or global');
        if (settings['room_${room}_write'] != 'asked') {
          return no(409, 'this room takes no asks');
        }
        final who = _base(call);
        if (!_writersOf(room).contains(who) &&
            !_asks.any((a) => a['room'] == room && a['call'] == who)) {
          final asks = _asks
            ..add({
              'call': who,
              'room': room,
              'at': now().toUtc().toIso8601String(),
              if (isLocalPeer(peer)) 'local': true,
            });
          _save(_kAsks, jsonEncode(asks.length > maxAsks
              ? asks.sublist(asks.length - maxAsks)
              : asks));
        }
        return _adminState(session, peer);
      case 'allow':
      case 'refuse':
      case 'revoke':
        if (_adminOf(session) == null) return no(403, 'not the administrator');
        final room = '${b['room'] ?? ''}';
        if (!chatRooms.contains(room)) return no(400, 'local, regional or global');
        final who = _base('${b['call'] ?? ''}');
        if (!_callRe.hasMatch(who)) return no(400, 'a callsign, please');
        _dropAsk(room, who);
        if (b['action'] != 'refuse') _setWriter(room, who, b['action'] == 'allow');
        return _adminState(session, peer);
      case 'set':
        if (_adminOf(session) == null) return no(403, 'not the administrator');
        final want = b['settings'];
        if (want is! Map) return no(400, 'no settings');
        final next = Map<String, Object>.of(settings);
        final place = <String, Object>{};
        for (final e in want.entries) {
          final k = '${e.key}';
          final v = e.value;
          if (hostSwitches.containsKey(k)) {
            if (v is! bool) return no(400, '$k must be true or false');
            next[k] = v;
            continue;
          }
          switch (k) {
            // The two keys older pages send, as the rooms' own.
            case 'local_private':
              if (v is! bool) return no(400, '$k must be true or false');
              next['room_local_read'] = v ? 'local' : 'everyone';
            case 'who_may_post':
              if (!const {'everyone', 'local', 'nobody'}.contains(v)) {
                return no(400, '$k must be everyone, local or nobody');
              }
              for (final r in chatRooms) {
                next['room_${r}_write'] = v as String;
              }
            case 'room_local_read':
            case 'room_regional_read':
            case 'room_global_read':
              if (!roomReadModes.contains(v)) {
                return no(400, '$k must be everyone, local or nobody');
              }
              next[k] = v as String;
            case 'room_local_write':
            case 'room_regional_write':
            case 'room_global_write':
              if (!roomWriteModes.contains(v)) {
                return no(400, '$k must be everyone, asked, local or nobody');
              }
              next[k] = v as String;
            case 'who_may_alert':
              if (!const {'moderators', 'everyone'}.contains(v)) {
                return no(400, '$k must be moderators or everyone');
              }
              next[k] = v as String;
            case 'reach_alerts':
            case 'reach_posts':
            case 'reach_chat':
              if (!XprsMeshPolicy.kinds.contains(v)) {
                return no(400, '$k must be local, regional or global');
              }
              next[k] = v as String;
            // Where the station is (XPRS.md 15.1, 6.2.1): the app's own
            // choice, kept by XprsSharedPosition, which works out what the
            // beacon and the identity carry exactly as on a phone.
            case 'pos_share':
              if (v is! bool) return no(400, '$k must be true or false');
              place['share'] = v;
            case 'pos_at':
              if (v is! String) return no(400, 'pos_at is "lat,lon" or empty');
              if (v.isNotEmpty && (!_posRe.hasMatch(v) || xprsParseLatLon(v) == null)) {
                return no(400, 'pos_at is "lat,lon" in degrees, at most 5 decimals');
              }
              place['fixed'] = v;
            case 'pos_range':
              if (v is! int || !kXprsPosRangesM.contains(v)) {
                return no(400, 'pos_range is one of ${kXprsPosRangesM.join(', ')} metres');
              }
              place['range'] = v;
            case 'peers_mode':
              if (!const {'open', 'named', 'mesh'}.contains(v)) {
                return no(400, '$k must be open, named or mesh');
              }
              next[k] = v as String;
            case 'peers':
            case 'follow':
              if (v is! String) return no(400, '$k is a list of callsigns');
              final list = xprsCallsignList(v);
              final max = k == 'peers' ? 32 : 64;
              if (list.length > max) return no(400, '$k holds at most $max');
              for (final c in list) {
                final ok = _meshCallRe.hasMatch(c) ||
                    (k == 'follow' && _npubRe.hasMatch(c.toLowerCase()));
                if (!ok) return no(400, '$k: $c is not a callsign${k == 'follow' ? ' or an npub' : ''}');
              }
              next[k] = list.map((c) => c.startsWith('NPUB1') ? c.toLowerCase() : c).join(' ');
            default:
              if (!k.startsWith(pagePrefix) || k.length == pagePrefix.length) {
                return no(400, 'unknown setting $k');
              }
              if (v is! String || v.length > maxPageSettingChars) {
                return no(400, '$k is text of at most $maxPageSettingChars characters');
              }
              if (v.isEmpty) {
                next.remove(k);
              } else {
                next[k] = v;
              }
          }
        }
        next.remove('local_private');
        next.remove('who_may_post');
        _save(_kSettings, jsonEncode(next));
        _trustedAt = 0;
        if (place.isNotEmpty) {
          final sp = XprsSharedPosition.instance;
          sp.choose(
              share: place['share'] as bool?,
              fixed: place['fixed'] as String?,
              radiusM: place['range'] as int?);
          unawaited(sp.refresh());
        }
        onSettings?.call(settings);
        return _adminState(session, peer);
    }
    return no(400, 'action must be claim, release, set, appoint, dismiss or lift');
  }
}

/// Whether [address] (as a socket reports it) is on a private network:
/// loopback, RFC 1918, link-local, CGNAT's shared space, IPv6 ULA and
/// link-local, and IPv4 written as IPv6 (`::ffff:192.168.1.9`).
bool isPrivateAddress(String address) {
  var a = address.trim().toLowerCase();
  if (a.startsWith('[') && a.endsWith(']')) a = a.substring(1, a.length - 1);
  final pct = a.indexOf('%'); // zone id: fe80::1%eth0
  if (pct >= 0) a = a.substring(0, pct);
  if (a.startsWith('::ffff:') && a.contains('.')) a = a.substring(7);
  final v4 = a.split('.');
  if (v4.length == 4) {
    final b = v4.map(int.tryParse).toList();
    if (b.any((x) => x == null || x < 0 || x > 255)) return false;
    final o0 = b[0]!, o1 = b[1]!;
    return o0 == 127 ||
        o0 == 10 ||
        (o0 == 172 && o1 >= 16 && o1 < 32) ||
        (o0 == 192 && o1 == 168) ||
        (o0 == 169 && o1 == 254) ||
        (o0 == 100 && o1 >= 64 && o1 < 128);
  }
  if (!a.contains(':')) return false;
  if (a == '::1') return true;
  final first = int.tryParse(a.split(':').first.isEmpty ? '0' : a.split(':').first,
      radix: 16);
  if (first == null) return false;
  return (first & 0xfe00) == 0xfc00 || // fc00::/7 unique local
      (first & 0xffc0) == 0xfe80; // fe80::/10 link-local
}

/// The archive-backed [WebChatApi.mailRows]: what is kept that was said to
/// [call] by one other, or by them to one other. A group's talk is not mail,
/// and neither are the asks between stations.
List<Map<String, dynamic>> archiveMailRows(
    {required String call, int? sinceMs, int? untilMs, required int limit}) {
  final a = XprsArchive.instance;
  a.flushBeforeRead();
  const types = ['message', 'reaction', 'file'];
  bool one(Map<String, dynamic> r) {
    final to = '${r['to'] ?? ''}'.trim();
    return to.isNotEmpty && !to.startsWith('X5') && !to.startsWith('X6') &&
        !xprsIsOpenGroupName(to);
  }

  final rows = <Object?, Map<String, dynamic>>{
    for (final r in [
      ...a.query(sinceMs: sinceMs, untilMs: untilMs, types: types, to: [call], limit: limit),
      // Half of what somebody says is in rooms: read on until there is enough.
      ...a
          .query(
              sinceMs: sinceMs,
              untilMs: untilMs,
              types: types,
              from: call,
              limit: (limit * 4).clamp(1, 1000))
          .where(one)
          .take(limit),
    ])
      r['id']: r,
  }.values.toList()
    ..sort((x, y) => (y['ts'] as int).compareTo(x['ts'] as int));
  return rows.length > limit ? rows.sublist(0, limit) : rows;
}

/// The archive-backed [WebChatApi.publicRows]: undirected rows of [types]
/// only. A mailbox, a group's traffic and a direct message all carry a `d:`,
/// so `to: ['']` (the undirected shelf) leaves them out by construction.
///
/// For a [visitor] who proved a callsign it adds that callsign's own mail,
/// both ways (what was sent to it and what it sent), and nobody else's.
List<Map<String, dynamic>> archivePublicRows(
    {int? sinceMs,
    int? untilMs,
    required List<String> types,
    String? from,
    String? visitor,
    String? room,
    required int limit}) {
  final a = XprsArchive.instance;
  // A page reading the room is a reader waiting for what was just heard:
  // the rows still queued are sent to be written now, the way a station's
  // history ask does (XprsArchive.flushBeforeRead), so a line said in a
  // busy room shows on the next poll instead of after the archive's
  // twenty-second gap between timed writes.
  a.flushBeforeRead();
  final open = [
    for (final r in a.query(
      sinceMs: sinceMs,
      untilMs: untilMs,
      types: types,
      to: const [''],
      from: from,
      room: room,
      limit: limit,
    ))
      // Said on a simulated radio: for whoever tries it out in the app here.
      if (!'${r['wire'] ?? ''}'.contains(' zsim:') ||
          !xprsStaysHere(XprsPacket.parse('${r['wire']}') ?? XprsPacket.of(const {})))
        r,
  ];
  // A room is undirected traffic: a visitor's own mail is no room's.
  if (room != null || visitor == null || visitor.isEmpty) return open;
  final mine = <Map<String, dynamic>>[
    ...a.query(
        sinceMs: sinceMs,
        untilMs: untilMs,
        types: types,
        to: [visitor],
        from: from,
        limit: limit),
    ...a.query(
        sinceMs: sinceMs,
        untilMs: untilMs,
        types: types,
        from: visitor,
        limit: limit),
  ];
  final byId = <Object?, Map<String, dynamic>>{
    for (final r in [...open, ...mine]) r['id']: r,
  };
  final rows = byId.values.toList()
    ..sort((x, y) => (y['ts'] as int).compareTo(x['ts'] as int));
  return rows.length > limit ? rows.sublist(0, limit) : rows;
}
