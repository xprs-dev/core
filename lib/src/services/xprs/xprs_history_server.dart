/*
 * xprs_history_server — answering `cmd:history` from the spool.
 *
 * docs/XPRS.md section 25.2: the station replies `code:202`, re-airs the
 * ORIGINAL packets unchanged, newest first, then `code:200` — or `code:206`
 * when that was one page and more exists, and the requester continues by
 * moving `until:` to the oldest `ts:` it received. `code:404` for a window
 * not held, without apology (31.3). `code:429` over budget, out loud (31.2).
 *
 * Airtime is the scarce thing (section 30): one replay at a time on the
 * broadcast bearers, one packet every 1.5 s on a short-TTL advert slot so the
 * replay never camps on the presence beacons. An always-on archiver answers
 * further askers AT THE SAME TIME on a directed lane alone (XPRS.md 12.9.4,
 * "concurrent"): a pillar of the network must not make the internet queue
 * behind its radio. Every asker pays its own token bucket (a station that
 * declared us, or whose key we hold, gets more than a stranger; another device of OURS
 * is unmetered — section 3.1). The replay bytes are byte-identical to what
 * was stored: no via:, no re-sign — an archiver passes on the author's packet,
 * and the signature that travels with it is the author's (12.2).
 *
 * Commands arrive through XprsIngest ([install] hooks its onCommand). A
 * command off the Reticulum lane is logged and not answered in v1 — the
 * reply lane there would be wappSendTo, a slot deliberately left open.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import '../log_service.dart';
import '../mesh/mesh_store.dart';
import '../preferences_service.dart';
import '../collections/xprs_keep_for.dart';
import '../people/xprs_people.dart';
import 'xprs_fetch.dart' show xprsStates;
import 'xprs_archive.dart';
import 'xprs_archivers_known.dart' show kXprsArchiverStaleAfter;
import 'xprs_conditions.dart';
import 'xprs_files.dart';
import 'xprs_knock.dart';
import '../files/giving.dart';
import 'xprs_folder.dart' show xprsFileShaOf;
import '../social/archiver_service.dart';
import 'xprs_gossip.dart';
import 'xprs_hosting.dart';
import 'xprs_group_read.dart';
import 'xprs_group_index.dart' show xprsIsOpenGroupName;
import 'xprs_groups.dart';
import '../reticulum/rns_service.dart';
import 'xprs_group_chain.dart' show xprsIsFounding;
import 'xprs_group_keys.dart';
import 'xprs_id.dart';
import 'xprs_ingest.dart';
import 'xprs_origin.dart' show xprsStaysHere;
import 'xprs_owned_stations.dart';
import 'xprs_packet.dart';
import 'xprs_presence.dart' show xprsNetworkOf;
import 'xprs_archive_policy.dart';
import 'xprs_archiver_access.dart';
import 'xprs_checkin_point.dart';
import 'xprs_device_admin.dart';
import 'xprs_station_api.dart';
import 'xprs_publisher.dart';
import 'xprs_same_station.dart';
import 'xprs_sig.dart';
import 'xprs_presence.dart' show xprsIsEmailLetter, xprsIsOneWay, xprsOnlyForWhoAsks;
import 'xprs_vocab.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import '../../profile/device_identity.dart';
import 'xprs_self.dart';
import 'xprs_shared_position.dart';
import 'xprs_station_policy.dart';

class XprsHistoryServer {
  XprsHistoryServer._();
  static final XprsHistoryServer instance = XprsHistoryServer._();

  /// Packets per page: 12 re-aired wires ≈ 18 s of paced airtime, plus the
  /// probe row that decides 206-versus-200.
  static const int pageSize = 12;
  static const Duration interPacket = Duration(milliseconds: 1500);
  static const Duration answeredWindow = Duration(minutes: 10);

  /// Budgets (section 31.2): replays per hour. "Known" = an author that
  /// declared us as mailbox, or whose key we hold.
  /// Digests served to anyone regardless of budget (the firmware mirror's
  /// images). Set by the host; null means no exemptions.
  bool Function(String shaHex)? freelyServed;

  /// Is [group]'s record this station's hosted room, and may [asker] have
  /// it (XPRS.md 10.10.1: a hosted room never leaves the station unless it
  /// is shared)? Null: not a room here, served as any group's traffic is.
  /// False: a room, and not theirs: its rows are left out, and an ask that
  /// names it is answered 404. True: a shared room's peer, unmetered for it.
  /// Set by the host from the web chat API's rooms.
  bool? Function(String group, String asker)? hostedRoom;

  /// The other stations that hold a copy of a shared room (its listed peers,
  /// the ones seen asking, its owner): named in `m:try` when an ask for the
  /// room finds nothing here, so a third station finds the holders (12.9).
  List<String> Function(String group)? roomPeers;

  /// `cmd:history file:<collection> only:<folder> since:` (docs/plan-
  /// collections.md §3.1): what changed in a collection this station holds,
  /// as `t:file` packets without `f:`, `d:` or `sig:` (added here; one may
  /// carry its own `ts:`, the time of the version that wrote it), oldest
  /// first, or a packet signed by somebody else (aired as it is); null when
  /// the collection is not held here. Set by the collections
  /// (XprsServedCollection).
  Future<List<XprsPacket>?> Function(String fileRef, String only, int? sinceMs)?
      collectionHistory;

  /// The log of torrent [x6] for the signed question [ask] of [from]: wires to
  /// hand on as they are (collections/torrent_log_io.dart).
  List<String> Function(XprsPacket ask, String from, String x6)? collectionLog;

  /// A private collection's history for [who] (a callsign a session
  /// proved), as its door answers a member: null when [who] is not one, or
  /// it is not held here. Set by the collections.
  Future<List<XprsPacket>?> Function(String x6, String who, int? sinceMs)?
      memberCollectionHistory;

  /// The listing of a public collection whose catalog this archive keeps
  /// as the index of who holds what (12.9.2), for when its holder is away:
  /// the lines [collectionHistory] gives and what the described files are.
  /// Null when no such catalog is kept. Set by the collections.
  Future<({List<XprsPacket> lines, Map<String, XprsPacket> about})?> Function(String x6)?
      keptCollection;

  /// The name and size of private collection [x6] of this device when [who] was
  /// let into it, else null. Set by the collections.
  ({String name, int bytes})? Function(String x6, String who)? memberOf;

  /// What the described files of collection [x6] are (XPRS.md 7.7.1): by
  /// file hash (hex), a `t:file` with the title and description in `m:`
  /// and its tags. What the station API adds to a torrent's rows, so a
  /// browser shows a picture's title, not its filename. Set by the
  /// collections.
  Future<Map<String, XprsPacket>> Function(String x6)? collectionAbout;

  /// The pictures of torrent X6 that have a thumbnail in its catalog (their
  /// SHA-256, hex), for the station API to say so beside their rows.
  Future<Set<String>> Function(String x6)? collectionThumbed;

  /// The thumbnail of the picture with SHA-256 [shaHex] from the catalog of
  /// a torrent held here that lists it: public ones only unless
  /// [private] (the asker was let in already), else null.
  Future<Uint8List?> Function(String shaHex, {bool private})? collectionThumb;

  /// When a `q:identity` was last answered (once a minute at most).
  int _identityAnsweredMs = 0;

  /// A collection question is answered at most this often per asker,
  /// collection and folder.
  static const Duration collectionAskEvery = Duration(minutes: 1);
  /// What people did in it, a few small packets, asked while somebody looks.
  static const int actsAskFloorMs = 5000;
  final Map<String, int> _collectionAskAt = {};

  static const int knownPerHour = 6;
  static const int strangerPerHour = 2;
  static const int globalPerHour = 12;

  /// An asker on a short-range bearer (BLE, LAN/Wi-Fi: 9.11's local reach)
  /// costs nobody shared airtime: 60 answers an hour each, outside the
  /// station-wide [globalPerHour]. The 2–6 an hour of 31.2 stay for LoRa and
  /// the internet. Two phones on one table asking each other every period
  /// were refused "over budget" all afternoon (TANK2 and the C61,
  /// 2026-12-01).
  static const int nearPerHour = 60;
  final Map<String, List<int>> _asksNearBy = {};

  /// Test seams. [txOverride] captures airings without a radio; [signingKey]
  /// stands in for the profile scalar.
  Future<bool> Function(String key, Uint8List bytes, Duration ttl)? txOverride;
  BigInt? Function() signingKey = xprsProfileScalar;

  /// What this station serves (`xprsServeClaim`), for the device's
  /// `q:policy` answer. Set by the core (mesh_service); null claims nothing.
  String? Function()? serveClaim;

  int answered = 0, refused429 = 0;

  /// Bytes of stored records handed to askers since launch, on every lane
  /// (radio replay, directed, socket). The Archiver page folds the deltas
  /// into its daily log, as it does [answered].
  int bytesServed = 0;

  /// The same answers split by what they were, so a caller refused and
  /// re-asking can be read off the station rather than guessed at: the C61
  /// answered one phone every 25 s for an evening and nothing said whether
  /// those were pages, refusals or misses (2026-09-15).
  int pages200 = 0, pages206 = 0, notFound = 0, refusedBusy = 0,
      refusedBudget = 0;

  /// Deposits refused because the owner closed this archiver to the asker
  /// (XprsArchiverAccess).
  int refusedClosed = 0;

  /// Records served to another holder of the same people (12.9.9), and the
  /// partners this station keeps in step with.
  int coHeldServed = 0;

  /// At most this many records of the shared people ride a partner's first
  /// page beside its ordinary page (12.9.9).
  static const int kCoHeldFirstPage = 48;

  /// Records added to an answer because they came after the asker's last
  /// ask although written before it (11.2.1, [_cameLate]).
  int lateServed = 0;

  /// At most this many of them ride one answer; the rest ride the next ones.
  static const int kLateFirstPage = 24;

  /// Older than this they are history, which is asked for on purpose.
  static const Duration lateReach = Duration(days: 30);

  /// Taken off the asker's `since:` when it is read as a moment here: two
  /// clocks, and the seconds before a row that came is written down.
  static const Duration _lateSlack = Duration(minutes: 1);

  /// Where the last answer to an asker stopped when more had come late than
  /// it could carry. Bounded; lost with a restart.
  final Map<String, ({int at, String id})> _lateOwed = {};
  static const int _lateOwedMax = 512;

  /// The bearers whose airtime everybody in range shares: asked over one of
  /// these, an answer keeps to the window by the date of writing.
  static const Set<String> _slowBearers = {
    'ble', 'ble5', 'lora', 'espnow', 'halow', 'vhf', 'uhf', 'hf', 'cb', 'pmr',
    'custody',
  };

  /// What came in after [sinceMs] although it was written before it: words
  /// left with this station hours after they were said. An asker's `since:`
  /// is when it last asked, so by the date of writing it was never told of
  /// them. Only for the conversation ask itself; an ask with an `until:` is
  /// a window by the date of writing and gets that and nothing else, which
  /// is also how a station short of bandwidth asks.
  Iterable<_Read> _cameLate(XprsPacket p, void Function(List<Map<String, dynamic>>) done,
      {required String from,
      required String bearer,
      required int? sinceMs,
      required int now,
      required List<String> kinds,
      required bool ownOnly,
      required Set<String> shared}) sync* {
    if (sinceMs == null ||
        p.has('until') ||
        _slowBearers.contains(bearer.trim().toLowerCase())) {
      return;
    }
    final key = '$from|${kinds.join(',')}';
    final owed = _lateOwed[key];
    var at = sinceMs - _lateSlack.inMilliseconds, id = '';
    if (owed != null && owed.at < at) (:at, :id) = owed;
    final out = <Map<String, dynamic>>[];
    var full = false;
    const step = 32;
    var more = true;
    while (more && !full) {
      final read = _ReadLate(
          fromMs: at,
          afterId: id,
          beforeMs: sinceMs,
          writtenSinceMs: now - lateReach.inMilliseconds,
          types: ownOnly ? kinds.where(roomTalk.contains).toList() : kinds,
          limit: step);
      yield read;
      final some = read.late_;
      more = some.length == step;
      for (final l in some) {
        if (out.length >= kLateFirstPage) {
          full = true;
          break;
        }
        (at, id) = (l.at, l.id);
        final to = '${l.row['to'] ?? ''}'.toUpperCase();
        final by = '${l.row['from'] ?? ''}'.toUpperCase();
        // Said to everybody, to the asker, or by or to somebody both hold
        // for. Anybody else's mail is nobody's here (12.1).
        if (to.isNotEmpty &&
            (ownOnly || to != from) &&
            !shared.contains(to) &&
            !shared.contains(by)) {
          continue;
        }
        // Its scope keeps it off this lane (9.11): left out here, or an answer
        // of nothing else would be a 403 and the asker's window never close.
        if (_admitted(l.row, bearer)) out.add(l.row);
      }
    }
    _lateOwed.remove(key);
    if (full) {
      if (_lateOwed.length >= _lateOwedMax) {
        _lateOwed.remove(_lateOwed.keys.first);
      }
      _lateOwed[key] = (at: at, id: id);
    }
    done(out);
  }

  Map<String, dynamic> statusJson() => {
        'coHeldServed': coHeldServed,
        'lateServed': lateServed,
        'notHolderWithheld': notHolderWithheld,
        'partners': XprsArchive.instance.partners(max: 8),
        // Who answers as the archiver: the device's X3 where the install has
        // one; asks to the person's X1 are still served for old choosers.
        'archiver': XprsArchive.instance.archiverName,
        'answered': answered,
        'pages200': pages200,
        'pages206': pages206,
        'notFound': notFound,
        'refusedBusy': refusedBusy,
        'refusedBudget': refusedBudget,
        'refusedClosed': refusedClosed,
        'access': {
          'closed': XprsArchiverAccess.instance.closed,
          'members': XprsArchiverAccess.instance.members.length,
          'blocked': XprsArchiverAccess.instance.blocked.length,
        },
        'posAnswered': posAnswered,
        'posNotOwned': posNotOwned,
        'owned': XprsOwnedStations.instance.all,
        'asksLastHour': asksLastHour,
        'chainFor': _radio?.from,
        'directedReplays': [for (final r in _directed) r.from],
        'directedServed': directedServed,
        'directedLost': directedLost,
      };

  final Map<String, int> _answeredIds = {};

  /// A command answered elsewhere (inline on a text socket, xprs_tcp.dart)
  /// is not answered again here when the funnel hands it over.
  void markAnswered(String id) {
    _answeredIds[id] = DateTime.now().millisecondsSinceEpoch;
  }
  final Map<String, List<int>> _asksBy = {};
  final List<int> _asksGlobal = [];
  /// The replay on the broadcast bearers: one at a time, because airtime is
  /// shared (12.9.4, section 30). It also goes on the directed lane.
  _Replay? _radio;

  /// Replays running at the same time on directed lanes ONLY, for askers the
  /// station has a non-airtime path to (12.9.4 "concurrent"; 12.0 lets an
  /// expensive bearer hold back a page sent somewhere faster). Empty unless
  /// this station is an always-on archiver.
  final List<_Replay> _directed = [];

  bool get replaying => _radio != null || _directed.isNotEmpty;

  /// How many directed replays an always-on archiver runs at once, and how
  /// many different questions one asker may have running (12.9.4 reference
  /// numbers). An ordinary archiver runs none beside its radio replay.
  static const int directedMax = 16;
  static const int perAskerMax = 2;

  /// Directed pacing: no shared airtime to protect, only the transport's own
  /// queue, so a page goes out in a few seconds instead of eighteen.
  static const Duration directedInterPacket = Duration(milliseconds: 300);
  int directedServed = 0;

  /// Directed replays stopped because a send was not delivered.
  int directedLost = 0;

  /// Test seams for the directed lane: whether [to] has a path that is not
  /// shared airtime, and the send itself. Null is the real thing (the LXMF
  /// destination the network names for the callsign).
  bool Function(String to)? directedPathOverride;
  Future<bool> Function(String to, String wire)? directedTxOverride;

  /// Concurrency is the always-on archiver's quality (12.9.4).
  int get _directedCap =>
      (PreferencesService.instanceSync?.xprsAlwaysOn ?? false) ? directedMax : 0;

  bool _hasDirectedPath(String to) {
    final o = directedPathOverride;
    if (o != null) return o(to);
    return RnsService.instance.lxmfDestForCallsign(to).isNotEmpty;
  }

  Future<bool> _sendDirected(String to, String wire) {
    final o = directedTxOverride;
    if (o != null) return o(to, wire);
    final hex = RnsService.instance.lxmfDestForCallsign(to);
    if (hex.isEmpty) return Future.value(false);
    // Sent is what this lane can know: nothing acknowledges a datagram, and
    // an asker whose page did not arrive asks again (XprsCatchup). Only a
    // wire that never went out stops the replay.
    return RnsService.instance.wappSendTo(
        'xprs', hex, Uint8List.fromList(utf8.encode(wire)),
        sentIsEnough: true);
  }

  /// What an ask is asking, for "the same question narrowed" vs "another
  /// question beside it" (12.9.4): its types and its `only:`.
  static String _question(XprsPacket p) =>
      '${(_kinds(p) ?? const <String>[]).join(',')}|${_base(p['only'] ?? '')}'
      '|${p['idtype'] ?? ''}|${p['data'] ?? ''}';

  /// What a `kind:identity` ask wants to know the owner of (6.3.3 "the
  /// question the other way"), or null when it asks something else.
  static ({String idtype, String value})? _claimAsked(XprsPacket p) {
    final kinds = _kinds(p);
    if (kinds == null || kinds.length != 1 || kinds.first != 'identity') return null;
    final idtype = (p['idtype'] ?? '').trim().toLowerCase();
    final value = XprsIdType.normalise(idtype, p['data'] ?? '');
    return idtype.isEmpty || value.isEmpty ? null : (idtype: idtype, value: value);
  }

  /// Who says [value] is theirs: of each, the key, the callsigns issued to them
  /// with their bindings, and the statement, as they signed them. All in one
  /// answer: a stranger has few asks an hour (31.2), and three per account ran
  /// out at the first. The proven owner alone when there is one; else those who
  /// claim it, at most four, and the asker acts on none of them.
  List<Map<String, dynamic>> _claims(String idtype, String value,
      {required bool Function(String call) mayTell}) {
    final people = XprsPeople.instance;
    final out = <Map<String, dynamic>>[];
    final owner = people.ownerOf(idtype, value);
    for (final h in owner != null
        ? [owner]
        : people.holders(idtype, value, min: XprsIdEvidence.signed, people: true).take(4)) {
      final call = people.valuesOf(h, XprsIdType.callsign).firstOrNull ?? '';
      if (call.isEmpty || !mayTell(call)) continue;
      Map<String, dynamic>? key, said, licences;
      for (final r in XprsArchive.instance
          .query(from: call, types: const ['identity'], limit: 24)) {
        final p = XprsPacket.parse('${r['wire'] ?? ''}');
        if (p == null || !p.has('sig')) continue;
        if (!p.has('idtype') && p.has('k')) key ??= r;
        if (xprsStates(p, idtype, value)) said ??= r;
        if (p['idtype'] == XprsIdType.licence) licences ??= r;
        if (key != null && said != null && licences != null) break;
      }
      if (said == null) continue;
      out.addAll([?key, if (!identical(licences, said)) ?licences]);
      for (final c in people
          .valuesOf(h, XprsIdType.licence, min: XprsIdEvidence.signed)
          .where((c) => people.leaseHolder(c) == h)
          .take(3)) {
        for (final r in XprsArchive.instance.query(from: c, types: const ['identity'], limit: 8)) {
          if (XprsPacket.parse('${r['wire'] ?? ''}')?['k'] != h) continue;
          out.add(r);
          break;
        }
      }
      out.add(said);
    }
    return out;
  }

  void _stop(_Replay r) {
    r.stopped = true;
    r.timer?.cancel();
    if (identical(_radio, r)) _radio = null;
    _directed.remove(r);
  }

  /// Route heard commands here. Called once at mesh start.
  void install() {
    XprsIngest.onCommand = _onPacket;
  }

  /// Why a replay is NOT reordered by relevance.
  ///
  /// A page is continued by narrowing `until:` to the oldest packet received
  /// (25.2.1) -- there is no cursor. That only works while the page is
  /// chronological: reorder it and the client's next `until:` skips everything
  /// between the bands. So relevance is expressed by WHICH records are
  /// eligible, not by their order.
  ///
  /// With no `kind:`, a radio replay serves conversation and leaves presence
  /// and service chatter out. Measured on a bench station, the newest 200
  /// records were 120 `t:identity`, 69 `t:observation`, 11 `t:service` and no
  /// messages at all -- so an unfiltered page of twelve was twelve beacons,
  /// every time, and the talking was never reached. A caller that genuinely
  /// wants beacons asks for them by name with `kind:observation`.
  ///
  /// The packet types a `cmd:history` asked for, or null for every type.
  ///
  /// `kind:` names a type (section 25.2); `only:` names a CALLSIGN (12.6) and
  /// is passed through separately. They are different questions, and answering
  /// `only:` by matching a type name is what made `only:message` look like it
  /// worked while `only:X5A3F2` matched nothing.
  static List<String>? _kinds(XprsPacket p) {
    final k = (p['kind'] ?? '').trim();
    if (k.isEmpty) return null;
    final types = k
        .split(',')
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    return types.isEmpty ? null : types;
  }

  void _onPacket(XprsPacket p,
      {required String selfBase, required String bearer, String? arrived}) {
    // Section 7 carries a question in `q:` on a `t:request`; section 25 carries
    // an instruction in `cmd:` on a `t:command`. Both are addressed to us and
    // both are answered here, and reading only `t:command` meant a `q:identity`
    // asked the way section 7 spells it went unanswered.
    if (p.type != 'command' && p.type != 'request') return;
    // A station asking for an owner (XPRS.md 11.9) is a broadcast and not
    // this server's to answer: the claim is a person's decision, made on a
    // screen, and the wapp that offers it hears the ask on `xprs.request`.
    if (p.type == 'request' && p['q'] == 'owner') return;
    // `q:have` (§8.1): who holds a file? Answered broadcast or directed, before
    // the addressed-to-us gate — a station asks the street, and whoever holds
    // the bytes replies. It moves nothing and is not gated on the audience (the
    // hash is public); the BYTES are gated later, at `cmd:file`.
    if ((p['q'] ?? '') == 'have') {
      final from = _base(p['f'] ?? '');
      if (from.isEmpty) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final id = xprsIdentifier(p);
      _answeredIds.removeWhere((_, t) => now - t > answeredWindow.inMilliseconds);
      if (_answeredIds.containsKey(id)) return;
      _answeredIds[id] = now;
      // To the person or to the device's X3, the archiver: both are us, and
      // the answer goes out under the name that was asked.
      final asked = _base(p['d'] ?? '');
      final toDevice = asked != selfBase &&
          DeviceIdentity.instance.ready &&
          DeviceIdentity.instance.isDevice(asked);
      final directed = asked == selfBase || toDevice;
      if (toDevice) selfBase = DeviceIdentity.instance.callsign;
      // A directed ask is metered like any other command; a broadcast answer
      // only goes out when we actually hold it, so it needs no budget of its own.
      if (directed && from != selfBase && !_budgetAllows(from, now)) return;
      XprsFileServer.instance
          .onHave(p, selfBase: selfBase, from: from, directed: directed);
      return;
    }
    // Addressed to this device's own X3 (DeviceIdentity). The X3 IS the
    // archiver (docs/architecture.md, "The device and its people"): an ask
    // for the archive -- `cmd:history`, `cmd:file`, `cmd:put`, `q:mail` --
    // is served below exactly as one to the person was, answered as the X3
    // and signed with its key. What a station is asked about itself -- who
    // owns it (11.9 `q:policy`) and its key binding (`q:identity`) -- is
    // [_onDeviceAsk]'s. An ask still naming the person's X1 is served as
    // before, for the stations that chose it before the move.
    final dev = DeviceIdentity.instance;
    final person = selfBase;
    // A chaser's check-in at this station (11.9.1): the station gives it
    // itself when its owners opened a point (XprsCheckinPoint).
    if (dev.ready &&
        dev.isDevice(p['d'] ?? '') &&
        XprsCheckinPoint.isAsk(p)) {
      _onCheckinAsk(p, bearer: bearer);
      return;
    }
    // An owner's `cmd:set` to the device (11.9): the station being
    // administered, on whatever lane the command arrived (XprsDeviceAdmin).
    if (dev.ready &&
        dev.isDevice(p['d'] ?? '') &&
        _onAdminCommand(p, bearer: bearer, arrived: arrived ?? bearer)) {
      return;
    }
    if (dev.ready &&
        dev.callsign != selfBase &&
        dev.isDevice(p['d'] ?? '')) {
      if (!_isArchiveAsk(p)) {
        _onDeviceAsk(p);
        return;
      }
      selfBase = dev.callsign;
    }
    // A headless server's only profile IS its station (X3), so the branch
    // above never runs there, and `q:policy` went unanswered: nobody could
    // learn that a fresh server is waiting for an owner, or whose it is.
    // Asked of the station, it is the station's to answer, as above.
    if (dev.ready &&
        dev.callsign == selfBase &&
        dev.isDevice(p['d'] ?? '') &&
        p.type == 'request' &&
        (p['q'] ?? '').split(',').map((w) => w.trim()).contains('policy')) {
      _onDeviceAsk(p);
      return;
    }
    if (_base(p['d'] ?? '') != selfBase) return;
    // `q:identity` (section 18.1) asks for the key binding directly instead of
    // waiting up to thirty minutes for the next announcement. Answering costs
    // one advert and saves a peer half an hour of being unable to check a
    // single signature of ours.
    if ((p['q'] ?? '') == 'identity') {
      // Once a minute at most, whoever asks: the answer is aired, so one
      // airing answers every asker in reach, and each one signed every
      // binding this device holds again on the isolate that draws.
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _identityAnsweredMs < 60000) return;
      _identityAnsweredMs = now;
      unawaited(XprsPublisher.instance.publishIdentity());
      return;
    }
    // `q:pos` (section 8) from one of our own stations: a card in the
    // pocket asking where we both are, because the phone already knows and
    // the card's receiver costs it thirty milliamps a fix.
    if (p.type == 'request' &&
        (p['q'] ?? '').split(',').map((w) => w.trim()).contains('pos')) {
      _onPosAsk(p, selfBase: selfBase);
      return;
    }
    // `q:mail` (9.12.3): how much mail do we hold for `only:`? Zero is
    // answered too: "nothing for you" and "did not hear you" differ.
    if (p.type == 'request' &&
        (p['q'] ?? '').split(',').map((w) => w.trim()).contains('mail')) {
      final from = _base(p['f'] ?? '');
      if (from.isEmpty || from == selfBase) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final id = xprsIdentifier(p);
      _answeredIds.removeWhere((_, t) => now - t > answeredWindow.inMilliseconds);
      if (_answeredIds.containsKey(id)) return;
      _answeredIds[id] = now;
      final only = _base(p['only'] ?? from);
      final n = MeshStore.instance.ready
          ? MeshStore.instance.heldWiresFor(only).length
          : 0;
      final ans = _signed({
        't': 'observation', 'f': selfBase, 'd': from, 'ts': _ts(),
        's': 'mail', 'mail': '$n', 'only': only,
      });
      if (ans != null) {
        unawaited(_air('xprs-mail:$from', ans.encode(),
            const Duration(seconds: 30), to: from));
      }
      return;
    }
    final cmd = p['cmd'] ?? '';
    if (cmd != 'history' && cmd != 'file' && cmd != 'put') return;
    // The rns lane is served like every other (12.0). The refusal that used
    // to sit here guarded a reply lane that did not exist; _air now goes
    // through the publisher, whose reticulum bearer IS that lane.
    //
    // Both gates below are about the SPOOL, so they gate `cmd:history` only.
    // Serving a file is a different offer: what bounds it is whether anything
    // answers the digest at all (XprsFileServer.resolver) and section 31.2's
    // budget, which every command pays below.
    final archive = XprsArchive.instance;
    if (cmd == 'history') {
      // NOT a refusal any more. A station that keeps nothing for strangers
      // still "serves its own publications to whoever asks" (12): a zero-
      // archiver configuration is private, not mute. What changes is the
      // SCOPE — see `_ownOnlyFor` below.
      // (What is followed here is served too, asked for by name: following is
      // hosting, 12.9.2, except what is followed privately, 16.2.)
      // A question about a collection reads the collection, not the spool.
      if (!archive.ready &&
          !((p.has('file') || (p['only'] ?? '').startsWith('X6')) &&
              collectionHistory != null)) {
        return;
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final cmdId = xprsIdentifier(p);
    // The requester's advert re-airs the identical wire for its TTL and the
    // 0x58 path has no payload dedup: one answer per command, then quiet.
    _answeredIds.removeWhere(
        (_, t) => now - t > answeredWindow.inMilliseconds);
    if (_answeredIds.containsKey(cmdId)) return;
    _answeredIds[cmdId] = now;

    final from = _base(p['f'] ?? '');
    if (from.isEmpty) return;

    // A forged command deserves no airtime at all.
    if (p.has('sig')) {
      final state = xprsVerify(p, archive.keyResolver?.call(from));
      if (state == XprsSigState.forged) return;
    }

    // Flush so a window ending "now" sees what was heard seconds ago.
    if (cmd == 'history' && archive.ready) archive.flushBeforeRead(nowMs: now);

    final selfIsAsking = _isOwn(from, selfBase);
    // A file this station holds FOR everyone -- a firmware image its mirror
    // keeps (docs/plan-firmware-folders.md) -- is served to a stranger past
    // the 31.2 budget: the answer is one 202 and the bytes go over a link,
    // and a fleet of stations updating from one phone would otherwise be
    // refused after the second. The host says which digests those are.
    final freely = cmd == 'file' &&
        (freelyServed?.call(xprsFileShaOf(p['file'] ?? '') ?? '') ?? false);
    // An ask naming a hosted room: only a peer the room is shared with
    // (10.10.1). Theirs is a standing ask, not a stranger's, so not metered.
    final onlyBase = _base(p['only'] ?? '');
    final roomVerdict = cmd == 'history' && onlyBase.startsWith('X5')
        ? hostedRoom?.call(onlyBase, from)
        : null;
    if (roomVerdict == false) {
      _airControl(selfBase, from, cmdId, 404);
      return;
    }
    final servingRoom = roomVerdict == true;
    // A trusted peer (docs/plan-mesh-trust.md) keeps this station's
    // noticeboard in step on a standing ask beside its routine catch-up: the
    // two land in one second, and a 429 would hold the mesh back for ten
    // minutes. It is metered by its own cadence, as a shared room is.
    final peerAsking = trusted?.call(_base(from)) ?? false;
    // A question about a collection (a `file:` beside `cmd:history`): the
    // changes under `only:` since `since:`, answered from the collection,
    // not from the spool. The holder does nothing until somebody asks. Its
    // own meter, not the spool's (31.2): one answer a minute per asker and
    // collection, so a follower's catch-up does not spend its follows.
    final collections = collectionHistory;
    // A collection is asked by its archive (`file:`) or by its X6 (`only:`,
    // as a group's traffic is asked, plan-collections §2b.5).
    final askedX6 = (p['only'] ?? '').startsWith('X6');
    late final far = !selfIsAsking &&
        !freely &&
        xprsBearerReach(bearer) != XprsReach.local &&
        xprsLocalLaneOfStation(from, nowMs: now) == null;
    // Somebody far away who was let into a private torrent: its list goes
    // through its door, over a link. This ask makes the device come up for it.
    // Anybody else is answered as if it were not here, below.
    if (cmd == 'history' && askedX6 && far && p.has('sig')) {
      final x6 = _base(p['only'] ?? '');
      final m = memberOf?.call(x6, from);
      if (m != null &&
          xprsVerify(p, archive.keyResolver?.call(from)) == XprsSigState.verified) {
        void say(bool yes) => yes
            ? _airControl(selfBase, from, cmdId, 202)
            : _airControl(selfBase, from, cmdId, 403);
        final gives = XprsGiving.instance.wants(from, x6,
            of: x6, name: m.name, bytes: m.bytes, later: say);
        gives == null
            ? _airControl(selfBase, from, cmdId, 429, m: XprsKnock.askingWords)
            : say(gives);
        return;
      }
    }
    if (cmd == 'history' && (p.has('file') || askedX6) && collections != null) {
      final k = '$from|${p['file']}|${p['only'] ?? ''}|${p['kind'] ?? ''}';
      final last = _collectionAskAt[k];
      if (!selfIsAsking && !peerAsking && last != null &&
          now - last < (p['kind'] == 'moderate' ? actsAskFloorMs : collectionAskEvery.inMilliseconds)) {
        refused429++;
        _airControl(selfBase, from, cmdId, 429, m: 'busy');
        return;
      }
      _collectionAskAt[k] = now;
      if (_collectionAskAt.length > 4096) {
        _collectionAskAt.remove(_collectionAskAt.keys.first);
      }
      unawaited(_answerCollection(collections, p, selfBase, from, cmdId,
          askedX6: askedX6, bearer: bearer));
      return;
    }
    // A torrent to keep whole, for somebody the owner of this device allowed: the
    // device fetches it itself (XprsKeepFor). An agreement between two people
    // about one device, so neither who may use the archive nor the hour's budget
    // for strangers has a say: over that budget it answered 429, which reads "no
    // room for you" (bench 2026-12-29). Its own meter: one a second.
    if (cmd == 'put' && XprsKeepFor.isAbout(p)) {
      if (now - (_keepAskAt[from] ?? 0) < 1000) {
        // Not answered, so not "answered already": one ask comes twice within a
        // moment over two ways, and the one a minute later has to count.
        _answeredIds.remove(cmdId);
        return;
      }
      _keepAskAt[from] = now;
      if (_keepAskAt.length > 1024) _keepAskAt.remove(_keepAskAt.keys.first);
      final signer = archive.keyResolver?.call(from);
      if (signer == null && p.has('sig') && XprsKeepFor.instance.roomOf(from) > 0) {
        // Somebody who has room here and whose key is not known yet: it is on
        // its way, and their courier asks again within the minute (as for a
        // check-in, above). They were told "no room for you" (2026-12-30).
        _answeredIds.remove(cmdId);
        XprsKeepFor.instance.wantKey?.call(from);
        return;
      }
      final ok = p.has('sig') && xprsVerify(p, signer) == XprsSigState.verified;
      unawaited(XprsKeepFor.instance
          .asked(p, from: from, verified: ok, cmdId: cmdId)
          .then((r) => _airControl(selfBase, from, cmdId, r.code, m: r.m, size: r.size)));
      return;
    }
    // The next page of an answer this station left at 206 is the same
    // request (11.2.1: "206 closes a page rather than the request"), and is
    // not a new one against the hour's budget. Metered per page, a week back
    // at twelve a page could never finish: TANK2 and the C61 refused each
    // other "over budget" on every continuation (2026-12-01), and the
    // backlog stayed where the first page left it.
    final continuing = cmd == 'history' && _continues(from, p, now);
    // An ask for a file is a question about one torrent and costs a signature
    // check and an answer: its own meter, not the spool's.
    if (!selfIsAsking && !freely && !servingRoom && !peerAsking && !continuing &&
        !(cmd == 'file'
            ? _fileAskAllows(from, now)
            : _budgetAllows(from, now, bearer: bearer))) {
      refused429++;
      refusedBudget++;
      LogService.instance
          .add('XPRS: history for $from refused — over budget (429)');
      _airControl(selfBase, from, cmdId, 429);
      return;
    }

    // `cmd:file` (section 25.2): the ask in front of the bulk lane. Everything
    // above it is shared with `cmd:history` — for us, not a duplicate, not
    // forged, within budget — and everything below is the history reader.
    if (cmd == 'file') {
      // A private file is served only to a caller whose signature verifies as
      // the callsign it claims (§11.2). Compute that here, where the key
      // resolver lives; the server gates on it. The preamble above already
      // dropped a FORGED sig; this asks the stronger question, VERIFIED.
      final sigVerified = p.has('sig') &&
          xprsVerify(p, archive.keyResolver?.call(from)) ==
              XprsSigState.verified;
      XprsFileServer.instance.onCommand(p,
          selfBase: selfBase,
          from: from,
          cmdId: cmdId,
          sigVerified: sigVerified,
          far: far,
          // An acceptance states the file's exact length (spec 11.2), so the
          // asker can fetch by pieces without a second question.
          air: (code, {String? m}) => _airControl(selfBase, from, cmdId, code,
              m: m,
              size: code == 202
                  ? XprsFileServer.instance
                      .sizeOf(xprsFileSha(p['file']) ?? '')
                  : null));
      return;
    }

    // `cmd:put` (§11.2): a peer offers to deposit a file for us to host,
    // blossom style. Gated by the operator's archiver policy (§34.3) — silence
    // is not consent. The bytes follow on the per-bearer middle; the 202 here
    // only authorises and picks the lane.
    if (cmd == 'put') {
      if (!selfIsAsking) _recordAsk(from, now, bearer: bearer);
      // Not let in by the owner (XprsArchiverAccess): nothing of theirs is
      // kept here, files included. Said out loud, so their phone takes the
      // file elsewhere instead of waiting.
      if (!selfIsAsking && !XprsArchiverAccess.instance.admits(from)) {
        refusedClosed++;
        _airControl(selfBase, from, cmdId, 403, m: 'closed');
        return;
      }
      XprsFileServer.instance.onPut(p,
          selfBase: selfBase,
          from: from,
          cmdId: cmdId,
          via: ArchiverService.arrivedOver(bearer),
          air: (code, {String? m}) =>
              _airControl(selfBase, from, cmdId, code, m: m));
      return;
    }

    // The lane the page may leave on (9.11): where the ask came from, or a
    // short-range lane its station is heard on directly right now, by either
    // of its names (xprs_same_station.dart). An ask relayed in over a hub
    // from a phone on this table is answered on the air beside it; the
    // radio replay goes through the publisher, which airs each record only
    // on the bearers its scope admits.
    final lane = xprsBearerReach(bearer) == XprsReach.local
        ? bearer
        : (xprsLocalLaneOfStation(from, nowMs: now) ?? bearer);
    void answer(_Page paged) => _replay(p, paged,
        from: from,
        selfBase: selfBase,
        servingRoom: servingRoom,
        selfIsAsking: selfIsAsking,
        onlyBase: onlyBase,
        bearer: bearer,
        lane: lane,
        cmdId: cmdId,
        now: now);
    if (!archive.readsOffThread) {
      return answer(_page(p,
          from: from,
          person: person,
          selfBase: selfBase,
          servingRoom: servingRoom,
          onlyBase: onlyBase,
          bearer: lane,
          now: now,
          size: pageSize));
    }
    // Read on the archive's own thread: a page was 290 ms of reading on the
    // thread that draws (TANK2, 2027-01-01). One after the other, in the
    // order they were asked: who answers, and whom a new question replaces,
    // is decided when the page is there.
    _reading = _reading
        .then((_) => _pageLater(p,
            from: from,
            person: person,
            selfBase: selfBase,
            servingRoom: servingRoom,
            onlyBase: onlyBase,
            bearer: lane,
            now: now,
            size: pageSize))
        .then(answer)
        .catchError((Object e) {
      LogService.instance.add('XPRS: history for $from not answered: $e');
    });
  }

  /// The pages being read for the paced door, one after the other.
  Future<void> _reading = Future<void>.value();

  /// Say [paged] to [from], paced, on the radio or beside it.
  void _replay(XprsPacket p, _Page paged,
      {required String from,
      required String selfBase,
      required bool servingRoom,
      required bool selfIsAsking,
      required String onlyBase,
      required String bearer,
      required String lane,
      required String cmdId,
      required int now}) {
    final archive = XprsArchive.instance;
    var rows = paged.rows;
    answered++;

    // Held, but none of it may travel the way this answer can go: not
    // "nothing held" (404 would close the asker's window and move its mark
    // past what it is owed), but "not to you, this way" -- 403, which leaves
    // the window open for a lane that can carry it.
    if (rows.isEmpty && paged.until == null && paged.withheld > 0) {
      LogService.instance.add('XPRS: history for $from — ${paged.withheld} '
          'held, none may leave on $lane (403)');
      _airControl(selfBase, from, cmdId, 403, m: 'scope');
      return;
    }
    if (rows.isEmpty && paged.until == null) {
      // Logged because an unexpected 404 is the first thing a person
      // debugging a silent replay needs to see.
      LogService.instance
          .add('XPRS: history for $from — nothing held in that window (404)');
      notFound++;
      // A miss is not a dead end (12.9): when the ask named a callsign and
      // gossip knows who HAS heard it, the 404 carries `m:try` naming them.
      final tries = _triesFor(p, from: from, selfBase: selfBase, servingRoom: servingRoom);
      _airControl(selfBase, from, cmdId, 404,
          m: tries.isEmpty ? null : 'try ${tries.join(',')}');
      return;
    }
    // Who answers, and on what (12.9.4 "concurrent"):
    //  - the same question from the same asker supersedes its running
    //    replay: they narrowed the window, the old page is stale;
    //  - the radio carries one replay at a time (section 30);
    //  - an always-on archiver answers further askers at the same time on
    //    a directed lane alone, when it has one to them;
    //  - anyone else waits, told `429 m:busy`.
    final question = _question(p);
    for (final r in [if (_radio != null) _radio!, ..._directed]) {
      if (r.from == from && r.question == question) _stop(r);
    }
    final bool directedOnly;
    if (_radio == null) {
      directedOnly = false;
    } else if (_directed.length < _directedCap &&
        [if (_radio != null) _radio!, ..._directed]
                .where((r) => r.from == from)
                .length <
            perAskerMax &&
        _hasDirectedPath(from)) {
      directedOnly = true;
    } else if (_radio!.from == from && _directedCap == 0) {
      // An ordinary archiver: one replay, and a new question from the asker
      // it is serving replaces the old one, as it always has.
      _stop(_radio!);
      directedOnly = false;
    } else {
      refused429++;
      refusedBusy++;
      // Busy, not over budget: the channel is replaying to somebody else
      // for a few seconds. Said so, so a standing ask retries in a minute
      // rather than keeping 429's ten-minute distance.
      _airControl(selfBase, from, cmdId, 429, m: 'busy');
      return;
    }
    if (!selfIsAsking) _recordAsk(from, now, bearer: bearer);

    // The directed lane is Reticulum: what the page took for the air beside
    // the asker may not ride it.
    if (directedOnly && lane != bearer) {
      rows = [
        for (final r in rows)
          if (_admitted(r, 'rns')) r
      ];
    }
    final more = paged.until != null;
    final page = _withArchiverObservations(archive, rows, bearer: bearer);
    _keysFirst(page, rows, from: from, onlyBase: onlyBase, keys: paged.keys);
    final until = paged.until;
    void control(int code) {
      if (code == 206 && until != null) _left206(from, p, until, now);
      if (!directedOnly) {
        return _airControl(selfBase, from, cmdId, code,
            until: code == 206 ? until : null);
      }
      final r = _unsigned(selfBase, from, cmdId, code,
          until: code == 206 ? until : null);
      void send(XprsPacket p) => unawaited(_sendDirected(from, p.encode()));
      _signsAway
          ? unawaited(_signAway(selfBase, r).then(send))
          : send(_signHere(selfBase, r));
    }

    var i = 0;
    final replay = _Replay(from, question);
    if (directedOnly) {
      _directed.add(replay);
      directedServed++;
    } else {
      _radio = replay;
    }
    // The directed lane is a datagram nobody retries (RnsService keeps its
    // retry ladder for people's messages), so a send that fails is a page
    // that never arrives while the log said it was served. Seen on X3PTZM:
    // its route to a fresh station went the wrong way for forty seconds,
    // the six packets of a directory answer were all lost, and the asker,
    // told nothing, waited half an hour to ask again. A failed send stops
    // the replay and says so; the asker asks again (XprsCatchup).
    void lost(String what) {
      _stop(replay);
      directedLost++;
      LogService.instance.add('XPRS: history for $from — directed $what '
          'not delivered, replay stopped');
    }

    void start() {
      replay.timer = Timer.periodic(
          directedOnly ? directedInterPacket : interPacket, (t) {
        if (i < page.length) {
          // The stored wire, byte for byte — the author's packet, the
          // author's signature (11.2.1, 12.2).
          bytesServed += page[i].length;
          if (directedOnly) {
            final n = i;
            unawaited(_sendDirected(from, page[n]).then((ok) {
              if (!ok && !replay.stopped) lost('packet ${n + 1}');
            }));
          } else {
            unawaited(_air('xprs-hist:$i', page[i], const Duration(seconds: 10),
                to: from));
          }
          i++;
          return;
        }
        _stop(replay);
        if (more) {
          pages206++;
        } else {
          pages200++;
        }
        control(more ? 206 : 200);
      });
    }

    if (!directedOnly) {
      control(202);
      start();
    } else {
      final r = _unsigned(selfBase, from, cmdId, 202);
      unawaited(() async {
        final signed = _signsAway ? await _signAway(selfBase, r) : _signHere(selfBase, r);
        final ok = await _sendDirected(from, signed.encode());
        if (replay.stopped) return;
        if (!ok) return lost('202');
        start();
      }());
    }
    LogService.instance.add('XPRS: history for $from — ${page.length} '
        'packet${page.length == 1 ? "" : "s"}${more ? ", more held" : ""}'
        '${directedOnly ? " (directed, beside the radio replay)" : ""}');
  }

  /// The answers this station left at 206, by asker and question: where
  /// the page stopped, and when. A continuation names the same question with
  /// `until:` at that point (the asker adds the boundary second back, 11.2.1).
  final Map<String, ({int untilMs, int atMs})> _open206 = {};

  static String _chainKey(String from, XprsPacket p) =>
      '$from|${p['since'] ?? ''}|${p['kind'] ?? ''}|${p['only'] ?? ''}|${p['file'] ?? ''}';

  /// The keys ride the same page (12.9.4): an observation about the asked
  /// callsign is signed by its OBSERVER, and an asker who has never met
  /// that observer cannot verify it — so a page of sightings without the
  /// observers' identities is a page of claims the asker must discard.
  /// Prepend the newest stored `t:identity` of every observation signer on
  /// the page, once each, before the observations they vouch for.
  /// A group's page the same (2026-12-10): whether a post stands is decided
  /// against the roster, and a member's acts and posts verify only against
  /// that member's key. Served without the authors' identities, a station
  /// that never met them read every post of a closed group as a stranger's
  /// and showed none.
  ///
  /// [keys]: the identities read with the page ([_pageSteps]): a signer each,
  /// and '' for the group itself.
  void _keysFirst(List<String> page, Iterable<Map<String, dynamic>> rows,
      {required String from,
      required String onlyBase,
      required Map<String, List<Map<String, dynamic>>> keys}) {
    {
      final signers = _signersOf(rows, from: from, onlyBase: onlyBase);
      final ids = <String>[];
      // And the group's own identities, first: its founding names its key,
      // its name and its archives (10.1), and nothing else on the page can
      // be checked without them. Served only where the history reached back
      // to it, a fresh reader of Embaixada got eleven acts and no founding,
      // and showed a callsign with nothing in it (2026-12-22).
      // The founding is taken from the group's record too (XprsGroupKeys),
      // where it is kept with the acts: an archive that lost it to an older
      // rule still serves it.
      if (onlyBase.startsWith('X5') && rows.isNotEmpty) {
        final seen = <String>{
          for (final w in page)
            if (XprsPacket.parse(w) case final q?) xprsIdentifier(q),
        };
        void add(String w) {
          final q = XprsPacket.parse(w);
          if (q == null || q.type != 'identity' ||
              (q['f'] ?? '').trim().toUpperCase() != onlyBase) {
            return;
          }
          if (seen.add(xprsIdentifier(q))) ids.add(w);
        }
        void founding(String group) {
          for (final w in XprsGroupKeys.instance.firstOf(group)) {
            final q = XprsPacket.parse(w);
            if (q != null && xprsIsFounding(q)) {
              if (seen.add(xprsIdentifier(q))) ids.add(w);
              return;
            }
          }
        }

        // A folder (10.2): its group's founding and the act listing it come
        // first, so a reader who knows only the folder draws it inside its
        // group, not as a group of its own (Embaixada's topics, 2026-12-22).
        final listing = XprsGroups.instance.listingOf(onlyBase);
        if (listing != null) {
          founding(listing.parent);
          final act =
              XprsGroupKeys.instance.actWire(listing.parent, listing.id);
          final q = act == null ? null : XprsPacket.parse(act);
          if (q != null && seen.add(xprsIdentifier(q))) ids.add(act!);
        }
        founding(onlyBase);
        for (final r in (keys[''] ?? const []).reversed) {
          add(r['wire'] as String);
        }
      }
      for (final s in signers) {
        final id = keys[s] ?? const [];
        if (id.isNotEmpty) {
          final w = id.first['wire'] as String;
          if (!page.contains(w)) ids.add(w);
        }
      }
      page.insertAll(0, ids);
    }
  }

  /// Whose identity the records of a page need beside them ([_keysFirst]).
  static Set<String> _signersOf(Iterable<Map<String, dynamic>> rows,
      {required String from, required String onlyBase}) {
    final groupPage = onlyBase.startsWith('X5') || xprsIsOpenGroupName(onlyBase);
    final signers = <String>{};
    for (final r in rows) {
      if (r['type'] == 'observation' ||
          (groupPage && const {'message', 'reaction', 'moderate'}.contains(r['type']))) {
        final s = (r['from'] as String? ?? '').trim();
        if (s.isNotEmpty && s != from) signers.add(s);
      }
    }
    return signers;
  }

  void _left206(String from, XprsPacket p, String until, int now) {
    final u = xprsParseTs(until);
    if (u == null) return;
    _open206.removeWhere((_, v) => now - v.atMs > 3600000);
    if (_open206.length >= 1024) _open206.remove(_open206.keys.first);
    _open206[_chainKey(from, p)] = (untilMs: u, atMs: now);
  }

  /// Is [p] the next page of an answer this station left at 206 within the
  /// hour? Once per page: the entry is spent, and the next 206 sets another.
  bool _continues(String from, XprsPacket p, int now) {
    final u = xprsParseTs(p['until']);
    if (u == null) return false;
    final k = _chainKey(from, p);
    final open = _open206[k];
    if (open == null || now - open.atMs > 3600000) return false;
    if (u < open.untilMs || u > open.untilMs + 1000) return false;
    _open206.remove(k);
    return true;
  }

  /// Asks for files an hour: one person, and everybody together. The limits for
  /// history (6, 2 and 12) counted files, and a torrent has many: a phone
  /// refused 23 of 47 in a night (2026-12-30).
  static const int filesPerHour = 60, filesPerHourAll = 240;
  final Map<String, List<int>> _fileAsks = {};
  int _fileAsksFrom = 0, _fileAsksAll = 0;

  bool _fileAskAllows(String from, int now) {
    if (now - _fileAsksFrom > 3600000) {
      _fileAsksFrom = now;
      _fileAsksAll = 0;
      _fileAsks.clear();
    }
    final alwaysOnScale =
        (PreferencesService.instanceSync?.xprsAlwaysOn ?? false) ? 100 : 1;
    final mine = _fileAsks.putIfAbsent(from, () => [])
      ..removeWhere((t) => now - t > 3600000);
    if (mine.length >= filesPerHour * alwaysOnScale ||
        _fileAsksAll >= filesPerHourAll * alwaysOnScale) return false;
    mine.add(now);
    _fileAsksAll++;
    return true;
  }

  bool _budgetAllows(String from, int now, {String? bearer}) {
    if (bearer != null && xprsBearerReach(bearer) == XprsReach.local) {
      final near = _asksNearBy.putIfAbsent(from, () => [])
        ..removeWhere((t) => now - t > 3600000);
      return near.length < nearPerHour;
    }
    // An always-on archiver (12.9.4) exists to be leaned on: thousands of asks a
    // minute is its design point, so the reference budgets scale rather
    // than apply.
    final alwaysOnScale =
        (PreferencesService.instanceSync?.xprsAlwaysOn ?? false) ? 1000 : 1;
    void trim(List<int> l) => l.removeWhere((t) => now - t > 3600000);
    trim(_asksGlobal);
    final mine = _asksBy.putIfAbsent(from, () => []);
    trim(mine);
    if (_asksGlobal.length >= globalPerHour * alwaysOnScale) return false;
    // Somebody we follow is not a stranger asking for airtime (30.2's tiers):
    // they get the known budget, as a declared depositor does.
    final known = XprsArchive.instance.hasActiveDecl(from, nowMs: now) ||
        XprsArchive.instance.followed.contains(from) ||
        XprsArchive.instance.keyResolver?.call(from) != null;
    return mine.length <
        (known ? knownPerHour : strangerPerHour) * alwaysOnScale;
  }

  /// Is row [r] a `t:file` description of bytes this station holds?
  static bool _heldDescription(Map<String, dynamic> r, XprsFileServer files) {
    final p = XprsPacket.parse('${r['wire'] ?? ''}');
    if (p == null || p.type != 'file' || p['d'] != null) return false;
    final sha = xprsFileShaOf(p['file'] ?? '');
    return sha != null && files.holds(sha);
  }

  /// Does this asker get only our own traffic?
  ///
  /// A private station (Public archiver off) keeps other people's packets for
  /// nobody, so it has nothing of theirs to serve — but it still answers for
  /// its own publications, which is what 12 means by a zero-archiver station
  /// being "private, not findable", rather than mute. Ourselves and our own
  /// devices always see everything.
  static bool _ownOnlyFor(String from, {required String selfBase}) {
    if (_isOwn(from, selfBase)) return false;
    // A named mesh of record (xprs_mesh_policy.dart): a station not on the
    // list is a stranger, served this station's own publications only.
    if (trusted != null && !trusted!(_base(from))) return true;
    // Somebody the owner did not let in (XprsArchiverAccess): answered as a
    // private station answers a stranger.
    if (!XprsArchiverAccess.instance.admits(from)) return true;
    return !(PreferencesService.instanceSync?.xprsPublicArchiver ?? false);
  }

  /// A member asking for a closed group's own traffic (`only:<X5>`), of a
  /// station in that group too. Those packets are this station's own mail
  /// (XprsGroups.concernsUs keeps them whatever the archiver switch says),
  /// and a member who joined late or was away has nobody else to read them
  /// from: served as a private station serves its own publications. Only the
  /// group's rows, because `only:` narrows the query to it.
  static bool _fellowMember(String? only, String from, String selfBase) {
    final g = _base(only ?? '');
    // An open group (7.3) is public: anyone may post to it and read it, so
    // what this station kept of one it follows is served to whoever asks.
    if (XprsArchive.instance.followedGroups.contains(g)) return true;
    // So is a closed group made public (10.7.1): anyone reads it.
    if (g.startsWith('X5') && XprsGroupRead.instance.isPublic(g)) return true;
    if (!g.startsWith('X5')) return false;
    final roster = XprsGroups.instance.rosterOf(g);
    bool member(String c) {
      final r = roster.roles[_base(c)];
      return r == XprsRole.member || r == XprsRole.mod || r == XprsRole.admin;
    }
    // One of the group's chosen archivers serves its record to whoever is
    // in it or invited to it (XPRS.md 10.6.1).
    // A folder (10.2) is read by whoever is in its group: it keeps its
    // messages with the group's archivers, and nobody is invited to it.
    if (XprsGroups.instance.keeps(g)) {
      return member(from) ||
          roster.roles[_base(from)] == XprsRole.invited ||
          XprsGroups.instance.inFolderOf(g, from, invited: true);
    }
    return (member(from) || XprsGroups.instance.inFolderOf(g, from)) &&
        (member(selfBase) ||
            XprsGroups.instance.administers(g) ||
            XprsGroups.instance.inFolderOf(g, selfBase));
  }

  /// Set by the host in `peers_mode: named`: is [call] a trusted peer?
  /// Null means every station in reach is.
  static bool Function(String call)? trusted;

  /// What a room is made of (9.11.1): its undirected talk, the statuses
  /// (16), the reactions to them and its moderation. Served to any asker from whatever this station
  /// kept of the rooms, beside its own publications (XPRS.md 12).
  static const Set<String> roomTalk = {
    'message', 'reaction', 'moderate', 'status', //
  };

  /// Asks heard in the last hour, for the Archiver screen.
  int get asksLastHour {
    final now = DateTime.now().millisecondsSinceEpoch;
    _asksGlobal.removeWhere((t) => now - t > 3600000);
    return _asksGlobal.length;
  }

  void _recordAsk(String from, int now, {String? bearer}) {
    if (bearer != null && xprsBearerReach(bearer) == XprsReach.local) {
      _asksNearBy.putIfAbsent(from, () => []).add(now);
      if (_asksNearBy.length > 1024) _asksNearBy.remove(_asksNearBy.keys.first);
      return;
    }
    _asksGlobal.add(now);
    _asksBy.putIfAbsent(from, () => []).add(now);
  }

  /// The answer to a collection's history question: a page of signed
  /// `t:file` lines, one per file added or changed, then `200` (or `206`
  /// when more follow: the asker asks again from the last one's time). 404
  /// when the collection is not here or nothing changed.
  Future<void> _answerCollection(
      Future<List<XprsPacket>?> Function(String, String, int?) collections,
      XprsPacket p,
      String selfBase,
      String from,
      String cmdId,
      {bool askedX6 = false, String bearer = 'lan'}) async {
    // `kind:moderate`: what people did to it and who has which role, and not its
    // files: asked each time somebody looks at it.
    final acts = askedX6 && (_kinds(p)?.every((k) => k == 'moderate') ?? false);
    List<XprsPacket>? lines;
    try {
      if (!acts) lines = await collections(askedX6 ? p['only']! : p['file'] ?? '',
          askedX6 ? '' : p['only'] ?? '', xprsParseTs(p['since']));
    } catch (e) {
      LogService.instance.add('XPRS: collection history for $from failed: $e');
    }
    // What was sent to it and decided, for its own devices and its moderators
    // (TorrentLog): packets as they were signed. Before the word that ends the
    // answer, which stays what it is.
    if (askedX6) {
      final log = collectionLog?.call(p, from, _base(p['only']!)) ?? const <String>[];
      for (final (i, w) in log.indexed) {
        unawaited(_air('xprs-coll:$cmdId:l$i', w, const Duration(seconds: 60), to: from));
      }
      if (acts && log.isNotEmpty) {
        answered++;
        _airControl(selfBase, from, cmdId, 200);
        return;
      }
    }
    if (lines == null || lines.isEmpty) {
      notFound++;
      // Not held here: an X6 says who to ask (its `t:mailbox hold:`, 9.12),
      // so a link that names only the X6 still reaches its holder.
      // Held, and nothing new since: that names nobody else. A holder that
      // named the archives of its torrent there was left by its followers for
      // one of them (desktop to desktop, 2026-12-29).
      final tries = askedX6 && lines == null
          ? tryFor(p['only']!, selfBase: selfBase, asker: from)
          : const <String>[];
      // With it the keys kept here of the torrent and of who holds it: what
      // the asker needs next, and asked for one by one, each behind other
      // questions to the same archive, it took minutes (2026-12-28). Asked
      // for the key alone (`kind:identity`), that is the answer.
      if (askedX6) {
        final x6 = _base(p['only']!);
        final keys = [
          for (final c in [x6, ...tries])
            ..._identitiesFor(p, c, selfBase: selfBase, from: from, bearer: bearer)
        ];
        for (final (i, w) in keys.indexed) {
          unawaited(_air('xprs-coll:$cmdId:k$i', w,
              const Duration(seconds: 60), to: from));
        }
        final kinds = _kinds(p);
        if (keys.isNotEmpty && kinds != null && kinds.every((k) => k == 'identity')) {
          answered++;
          _airControl(selfBase, from, cmdId, 200);
          return;
        }
      }
      // Nothing to say of it yet: the next ask is not one too many (a torrent
      // just shared is asked for before its announcement is here).
      if (tries.isEmpty) {
        _collectionAskAt.remove('$from|${p['file']}|${p['only'] ?? ''}|${p['kind'] ?? ''}');
      }
      _airControl(selfBase, from, cmdId, 404, m: tries.isEmpty ? null : 'try ${tries.join(',')}');
      return;
    }
    answered++;
    final page = lines.take(pageSize).toList();
    var i = 0;
    for (final l in page) {
      if (l.has('sig')) {
        // Somebody else's signed packet (a collection's own t:identity):
        // aired as it is, its signature intact.
        unawaited(_air('xprs-coll:$cmdId:${i++}', l.encode(),
            const Duration(seconds: 60), to: from));
        continue;
      }
      final w = _signed({
        't': l.type, 'f': selfBase, 'd': from,
        'ts': l['ts'] ?? _ts(), 'r': cmdId,
        for (final e in l.fields)
          if (e.key != 't' && e.key != 'ts') e.key: e.value,
      });
      if (w == null) continue; // does not fit one packet
      unawaited(_air('xprs-coll:$cmdId:${i++}', w.encode(),
          const Duration(seconds: 60), to: from));
    }
    _airControl(selfBase, from, cmdId, lines.length > pageSize ? 206 : 200);
  }

  /// The `t:identity` packets of [call] this archive would serve [from] for
  /// `cmd:history kind:identity only:[call]`, by the same rules.
  List<String> _identitiesFor(XprsPacket ask, String call,
      {required String selfBase, required String from, required String bearer}) {
    final archive = XprsArchive.instance;
    if (!archive.ready) return const [];
    final p = XprsPacket.of({
      't': 'command',
      'f': ask['f'] ?? from,
      'd': ask['d'] ?? selfBase,
      'cmd': 'history',
      'kind': 'identity',
      'only': call,
    });
    final rows = _page(p,
            from: from,
            person: selfBase,
            selfBase: selfBase,
            servingRoom: false,
            onlyBase: call,
            bearer: bearer,
            now: DateTime.now().millisecondsSinceEpoch,
            size: 4)
        .rows;
    return [
      for (final r in rows)
        if (r['wire'] case final String w when w.isNotEmpty) w
    ];
  }

  /// The most acts of a group's record one first page carries, and the most
  /// identities of its folders beside them.
  static const int rosterMax = 128;

  /// The most authors of another network one page brings the names of.
  static const int foreignNamesMax = 32;

  /// An ask reaching back this far is a fresh look at a group: its whole
  /// roster rides the first page, whatever the acts' age. Embaixada's
  /// folders were made on 2026-12-21; filtered by a week's window, a member
  /// joining a week later would have been given none of them.
  static const Duration rosterFreshLook = Duration(days: 6);

  /// A row that is told to the person it is for, and to nobody else.
  static bool _isPersonalRow(Map<String, dynamic> r) {
    final w = '${r['wire'] ?? ''}';
    if (r['type'] != 'message' || !w.contains('@') && !xprsIsOneWay('${r['from'] ?? ''}')) return false;
    final q = XprsPacket.parse(w);
    return q != null && (xprsOnlyForWhoAsks(q) || xprsIsEmailLetter(q));
  }

  /// One page of a `cmd:history` answer, the same on every door: what [from]
  /// may be served of the asked window, newest first, at most [size].
  ///
  /// [until] is set when more is held than the page carries: the `ts:` of
  /// the oldest record the page covers, which the 206 says (11.2.1). It is
  /// taken BEFORE the records this answer may not carry are dropped (a scope
  /// the bearer does not admit, a hosted room not shared), so a page thinned
  /// by them still says 206 and still says where to go on from; counting
  /// after the drop answered 200 on a window that held more.
  ///
  /// Each question to the archive is handed out ([_Read]) and answered by
  /// whoever runs this: [_page] here, [_pageLater] on the reading thread. One
  /// body, so that both doors and both ways serve the same records.
  Iterable<_Read> _pageSteps(
      XprsPacket p, void Function(_Page) done,
      {required String from,
      required String person,
      required String selfBase,
      required bool servingRoom,
      required String onlyBase,
      required String bearer,
      required int now,
      required int size}) sync* {
    final archive = XprsArchive.instance;
    // Who writes e-mail to somebody, and to whom they write, is told to them
    // alone, and only when their signature says it is them: the words are
    // sealed, the address at the other end is not.
    bool proven() =>
        p.has('sig') &&
        xprsVerify(p, archive.keyResolver?.call(from)) == XprsSigState.verified;
    final sinceMs = xprsParseTs(p['since']);
    final untilMs = xprsParseTs(p['until']) ?? (now + 1);
    final kinds = _kinds(p) ?? XprsArchive.kXprsTalk.toList();
    final ownOnly = !servingRoom &&
        !_fellowMember(p['only'], from, person) &&
        _ownOnlyFor(from, selfBase: selfBase);
    if (_claimAsked(p) case final asked?) {
      final all = _claims(asked.idtype, asked.value,
          mayTell: (c) => !ownOnly || _isOwn(c, selfBase) || c == person);
      final may = [
        for (final r in all)
          if (_admitted(r, bearer) && !_notTheHolder(r)) r,
      ];
      done((rows: may, until: null, withheld: all.length - may.length, keys: const {}));
      return;
    }
    // `only:x1abcd@example.org`: the e-mail kept for that address, asked by
    // the person whose it is (architecture.md 4, "E-mail is asked for").
    // Served by any gateway, public archive or not: it is nowhere else.
    final mailbox = (p['only'] ?? '').trim();
    final mailAsk = mailbox.contains('@');
    final mine = mailAsk &&
        mailbox.split('@').first.toUpperCase() == from &&
        proven();
    // A fresh look at a group (a new member, a phone started again) gets each
    // message with its correction beside it. By their own dates the
    // corrections of a month of links, all made in one morning, were the
    // first ten pages, before any message they correct (2026-12-23).
    final beside = !ownOnly &&
        onlyBase.startsWith('X5') &&
        kinds.contains('message') &&
        now - (sinceMs ?? 0) >= rosterFreshLook.inMilliseconds;
    final read1 = _Read(XprsArchiveAsk(
              sinceMs: sinceMs,
              untilMs: untilMs,
              to: [from],
              types: const ['message'],
              fromEmail: true,
              limit: size + 1)),
        read2 = _Read(XprsArchiveAsk(
              sinceMs: sinceMs,
              untilMs: untilMs,
              from: from,
              types: const ['message'],
              toEmail: true,
              limit: size + 1)),
        read3 = _Read(XprsArchiveAsk(
          sinceMs: sinceMs,
          untilMs: untilMs,
          only: p['only'],
          types: kinds,
          ownOnly: ownOnly,
          // XPRS.md 12.1: mail is held for its addressee and never offered
          // to a third party. Without this a public archiver's page was
          // twelve of everybody's sealed DMs, and the asker's own mail
          // competed with all of them for the slots (the C61, 2026-09-15).
          mailFor: from,
          corrections: !beside,
          limit: size + 1));
    if (mailAsk && mine) {
      yield read1;
      yield read2;
    } else if (!mailAsk) {
      yield read3;
    }
    final raw = [
      if (mailAsk && mine)
        // What came in and what they wrote, so each of their devices has both.
        ...([
          ...read1.rows,
          ...read2.rows,
        ]..sort((a, b) =>
                ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0)))
            .take(size + 1)
      else if (!mailAsk)
      ...read3.rows
    ];
    // The rooms this station keeps are served to whoever asks, public
    // archiver or not (XPRS.md 12): a room is undirected talk said to
    // everybody in range, and a neighbour who was away has nobody else in
    // earshot to read it from. Answered from its own words alone, a private
    // phone left the phone beside it with a different Regional room for
    // days (C61 and TANK2, 2026-12-01).
    if (ownOnly) {
      final roomKinds = [
        for (final k in kinds)
          if (roomTalk.contains(k)) k
      ];
      if (roomKinds.isNotEmpty) {
        final have = {for (final r in raw) r['id']};
        final read4 = _Read(XprsArchiveAsk(
                sinceMs: sinceMs,
                untilMs: untilMs,
                only: p['only'],
                types: roomKinds,
                to: const [''],
                limit: size + 1));
        yield read4;
        raw
          ..addAll([
            for (final r in read4.rows)
              if (have.add(r['id'])) r
          ])
          ..sort((a, b) =>
              ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
      }
    }
    // What this device follows it hosts (12.9.2): asked for by name, the
    // public words of somebody followed here are served to anybody, though
    // this station is no archive for others. Never their mail, and nothing
    // of whom its owner follows privately.
    if (ownOnly && onlyBase.isNotEmpty && XprsHosting.instance.hosts(onlyBase)) {
      final have = {for (final r in raw) r['id']};
      final read5 = _Read(XprsArchiveAsk(
              sinceMs: sinceMs,
              untilMs: untilMs,
              from: onlyBase,
              types: kinds,
              to: const [''],
              limit: size + 1));
      yield read5;
      raw
        ..addAll([
          for (final r in read5.rows)
            if (have.add(r['id'])) r
        ])
        ..sort((a, b) =>
            ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
    }
    if (!_isOwn(from, selfBase)) {
      raw.removeWhere((r) => XprsHosting.instance.hides('${r['from'] ?? ''}'));
    }
    // The other holder of the same people (12.9.9): somebody who named both
    // this station and the asker as their archives is served to the asker,
    // their words and their mail, public archiver or not. Their own signed
    // declaration is the permission, so a station they did not name, or
    // dropped from their newest one, gets nothing of it. Each row still
    // verifies on its author's key and passes the asker's own admission.
    var coHeld = const <Map<String, dynamic>>[];
    var late_ = const <Map<String, dynamic>>[];
    if (!servingRoom && onlyBase.isEmpty && mailbox.isEmpty) {
      final shared = archive.sharedWith(from, nowMs: now);
      yield* _cameLate(p, (rows) => late_ = rows,
          from: from,
          bearer: bearer,
          sinceMs: sinceMs,
          now: now,
          kinds: kinds,
          ownOnly: ownOnly,
          shared: shared);
      if (shared.isNotEmpty) {
        final read6 = _Read(XprsArchiveAsk(
            sinceMs: sinceMs,
            untilMs: untilMs,
            types: kinds,
            about: shared,
            limit: kCoHeldFirstPage));
        yield read6;
        coHeld = read6.rows;
        final have = {for (final r in raw) r['id']};
        raw
          ..addAll([
            for (final r in coHeld)
              if (have.add(r['id'])) r
          ])
          ..sort((a, b) =>
              ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
      }
    }
    // A file this station holds the bytes of is served with its author's
    // signed description, public archiver or not (12.9.2): the bytes are
    // already offered to whoever asks by digest, and the description is a
    // public original that says what they are. This is how a phone with no
    // web learns a publisher's files (firmware, maps, updates) from a
    // neighbour that mirrors them; nothing else of a stranger's is served.
    if (ownOnly && kinds.contains('file')) {
      final have = {for (final r in raw) r['id']};
      final files = XprsFileServer.instance;
      final read7 = _Read(XprsArchiveAsk(
              sinceMs: sinceMs,
              untilMs: untilMs,
              only: p['only'],
              types: const ['file'],
              mailFor: from,
              limit: size + 1));
      yield read7;
      raw
        ..addAll([
          for (final r in read7.rows)
            if (_heldDescription(r, files) && have.add(r['id'])) r
        ])
        ..sort((a, b) =>
            ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
    }
    // Where somebody says their mail is left (9.12) is served to whoever
    // asks, private station or not: it is the routing fact a 404's `m:try`
    // already names to anybody (holdersFor), and a station asking to join a
    // group, or answering somebody, needs it from the one station that
    // signed it -- a group's key holder is a private phone. Only the
    // declarations of the callsign asked about.
    if (ownOnly && kinds.contains('mailbox') && onlyBase.isNotEmpty) {
      final have = {for (final r in raw) r['id']};
      final read8 = _Read(XprsArchiveAsk(
              sinceMs: sinceMs,
              untilMs: untilMs,
              from: onlyBase,
              types: const ['mailbox'],
              limit: 4));
      yield read8;
      raw
        ..addAll([
          for (final r in read8.rows)
            if (have.add(r['id'])) r
        ])
        ..sort((a, b) =>
            ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
    }
    // A closed group's acts are kept in its own record (26.4), and the
    // roster is rebuilt from there, not from the general archive. Served
    // from the archive alone, n5 knew Embaixada's 23 folders and handed a
    // reader the 16 its archive still held: the rest stood as groups of
    // their own, or not at all (2026-12-22). The roster within the asked
    // window, or whole for a fresh look ([rosterFreshLook]), rides the
    // first page, outside the page's size: paged
    // with the talk, a reader who lost its copy got eight folders, saw the
    // others as groups and was asked to join again, and the rest came one
    // page per ten minutes.
    final roster = <Map<String, dynamic>>[];
    if (!ownOnly && onlyBase.startsWith('X5') && p['until'] == null) {
      final want = {
        for (final k in kinds)
          if (k == 'moderate' || k == 'identity') k
      };
      if (want.isNotEmpty) {
        final have = {for (final r in raw) r['id']};
        final since = sinceMs ?? 0;
        final whole = now - since >= rosterFreshLook.inMilliseconds;
        for (final w in XprsGroupKeys.instance.actsFor(onlyBase)) {
          if (roster.length >= rosterMax) break;
          final q = XprsPacket.parse(w);
          if (q == null || !want.contains(q.type)) continue;
          final at = xprsParseTs(q['ts']);
          if (at == null || at >= untilMs) continue;
          if (!whole && at < since) continue;
          final id = xprsIdentifier(q);
          if (!have.add(id)) continue;
          roster.add({
            'id': id,
            'ts': at ~/ 1000,
            'type': q.type,
            'from': _base(q['f'] ?? ''),
            'wire': w,
            'own': true,
          });
        }
        // And who its folders are: each one's founding and its name now.
        // A reader draws a folder once it holds these; fetched folder by
        // folder, Embaixada's 22 took a phone six minutes to fill in
        // (TANK2, 2026-12-23).
        if (whole && want.contains('identity')) {
          final groups = XprsGroups.instance;
          var names = 0;
          for (final f in groups.foldersUnder([onlyBase])) {
            for (final id in groups.namedBy(f)) {
              if (names >= rosterMax || !have.add(id)) continue;
              final w = XprsGroupKeys.instance.actWire(f, id);
              final q = w == null ? null : XprsPacket.parse(w);
              final at = q == null ? null : xprsParseTs(q['ts']);
              if (at == null || at >= untilMs) continue;
              names++;
              roster.add({
                'id': id,
                'ts': at ~/ 1000,
                'type': 'identity',
                'from': f,
                'wire': w,
                'own': true,
              });
            }
          }
        }
      }
    }
    final more = raw.length > size;
    final covered = raw.take(size).toList();
    String? until;
    if (more) {
      var oldest = (covered.last['ts'] as num?)?.toInt();
      for (final r in covered) {
        final t = (r['ts'] as num?)?.toInt();
        if (t != null && (oldest == null || t < oldest)) oldest = t;
      }
      if (oldest != null) until = xprsNowTs(oldest * 1000);
    }
    // A partner's first page (no `until:` asked) carries the shared people's
    // records of the whole window, not only those as new as the page's
    // public talk: in a busy network their mail sat many pages back, and a
    // message left with one archive reached the other an hour later (n5 and
    // a second archive, 2026-12-20). The cursor above is taken before, so
    // the public talk still pages on from where it stopped.
    if (coHeld.isNotEmpty) {
      final ids = {for (final r in coHeld) r['id']};
      if (p['until'] == null) {
        final have = {for (final r in covered) r['id']};
        for (final r in coHeld) {
          if (have.add(r['id'])) covered.add(r);
        }
      }
      coHeldServed += covered.where((r) => ids.contains(r['id'])).length;
    }
    // Beside the page, like the shared people's: the cursor is the page's.
    if (late_.isNotEmpty) {
      final have = {for (final r in covered) r['id']};
      for (final r in late_) {
        if (have.add(r['id'])) {
          covered.add(r);
          lateServed++;
        }
      }
    }
    if (beside) {
      final read = _ReadFixes(onlyBase);
      yield read;
      final fixes = read.fixes;
      if (fixes.isNotEmpty) {
        for (var i = covered.length - 1; i >= 0; i--) {
          // Right after what it corrects, and by the same author only.
          final fix = fixes['${covered[i]['id']}|${covered[i]['from']}'];
          if (fix != null) covered.insert(i + 1, fix);
        }
      }
    }
    // Who wrote what another network's gateway carried in (9.11.5): nobody
    // signs for them, so their name is an identity of its own that no ask
    // for the group's traffic names. Sent with their words, or a member who
    // joined yesterday reads TG1255716829 (TANK2, 2026-12-23).
    if (!ownOnly && onlyBase.startsWith('X5') && kinds.contains('identity')) {
      final have = {for (final r in covered) r['id']};
      final authors = <String>{
        for (final r in covered)
          if (r['type'] == 'message' &&
              xprsNetworkOf('${r['from'] ?? ''}') != null)
            '${r['from']}',
      };
      for (final a in authors.take(foreignNamesMax)) {
        final read = _Read(XprsArchiveAsk(types: const ['identity'], from: a, limit: 4));
        yield read;
        final named = read.rows
            .where((r) =>
                XprsPacket.parse('${r['wire'] ?? ''}')?.has('nick') ?? false)
            .firstOrNull;
        if (named != null && have.add(named['id'])) covered.add(named);
      }
    }
    // The roster first, oldest first, as the acts were made (26.4).
    if (roster.isNotEmpty) covered.insertAll(0, roster);
    // XPRS.md 9.11: never served out of range. A record whose scope does
    // not admit the bearer this answer leaves on stays here (a Local-room
    // message asked for over Reticulum), and so does one heard on a bearer
    // wider than its scope. Our own records were sent in range.
    final held = covered.length;
    covered.removeWhere((r) => !_admitted(r, bearer));
    final withheld = held - covered.length;
    // 6.4.2: a key binding is served only for the key that holds the
    // callsign. Rows filed before the lease existed (or before this archive
    // heard hub1) stay in the spool and are not handed on.
    covered.removeWhere(_notTheHolder);
    if (covered.any(_isPersonalRow)) {
      final asker = proven() ? _base(from) : '';
      covered.removeWhere((r) =>
          _isPersonalRow(r) &&
          (asker.isEmpty || _base('${r['from'] ?? ''}') != asker && _base('${r['to'] ?? ''}') != asker));
    }
    // A hosted room's rows go to whom it is shared with and to nobody else
    // (10.10.1), whatever else the ask matched.
    if (hostedRoom != null) {
      covered.removeWhere((r) => _withheldRoomRow(r, onlyBase, from));
    }
    // The identities that go with the page ([_keysFirst]), read like it.
    final keys = <String, List<Map<String, dynamic>>>{};
    if (covered.isNotEmpty) {
      if (onlyBase.startsWith('X5')) {
        final read = _Read(XprsArchiveAsk(from: onlyBase, types: const ['identity'], limit: 4));
        yield read;
        keys[''] = read.rows;
      }
      for (final s in _signersOf(covered, from: from, onlyBase: onlyBase)) {
        final read = _Read(XprsArchiveAsk(from: s, types: const ['identity'], limit: 1));
        yield read;
        keys[s] = read.rows;
      }
    }
    done((rows: covered, until: until, withheld: withheld, keys: keys));
  }

  _Page _page(XprsPacket p,
      {required String from,
      required String person,
      required String selfBase,
      required bool servingRoom,
      required String onlyBase,
      required String bearer,
      required int now,
      required int size}) {
    late _Page page;
    for (final r in _pageSteps(p, (x) => page = x,
        from: from,
        person: person,
        selfBase: selfBase,
        servingRoom: servingRoom,
        onlyBase: onlyBase,
        bearer: bearer,
        now: now,
        size: size)) {
      r.read();
    }
    return page;
  }

  /// [_page] for a door that can wait: the archive is read on its own thread,
  /// and what is done here between two reads is a turn of its own.
  Future<_Page> _pageLater(XprsPacket p,
      {required String from,
      required String person,
      required String selfBase,
      required bool servingRoom,
      required String onlyBase,
      required String bearer,
      required int now,
      required int size}) async {
    await XprsArchive.instance.coHeldReady();
    late _Page page;
    for (final r in _pageSteps(p, (x) => page = x,
        from: from,
        person: person,
        selfBase: selfBase,
        servingRoom: servingRoom,
        onlyBase: onlyBase,
        bearer: bearer,
        now: now,
        size: size)) {
      await r.readLater();
    }
    return page;
  }

  /// Is [r] an identity row whose `k:` is not the key holding its callsign?
  /// Two lookups for an identity row (the lease is memoised), nothing for
  /// any other type: the type is a column, the wire is parsed only for an
  /// identity.
  static int notHolderWithheld = 0;
  static bool _notTheHolder(Map<String, dynamic> r) {
    if (r['type'] != 'identity') return false;
    final pk = XprsPacket.parse(r['wire'] as String? ?? '');
    final k = pk?['k'];
    if (pk == null || k == null || k.isEmpty) return false;
    final holder =
        XprsPeople.instance.leaseHolder(_base(pk['f'] ?? ''));
    if (holder == null || holder == k) return false;
    notHolderWithheld++;
    return true;
  }

  /// May [r] leave on [bearer]? Its scope must admit the bearer, and a
  /// record not our own must have been heard in range of it (9.11).
  static bool _admitted(Map<String, dynamic> r, String bearer) {
    final pk = XprsPacket.parse(r['wire'] as String? ?? '');
    if (pk == null) return true;
    if (xprsStaysHere(pk)) return false;
    final reach = xprsScopeReach(pk);
    if (!xprsReachAdmits(reach, xprsBearerReach(bearer))) return false;
    final own = r['own'] == true || r['own'] == 1;
    return own ||
        xprsReachAdmits(reach, xprsBearerReach(r['bearer'] as String? ?? ''));
  }

  void _airControl(String self, String to, String cmdId, int code,
      {String? m, int? size, String? until}) {
    // A slot per answer: keyed by the code alone, two askers answered the
    // same code within the slot's life shared one advert and the second
    // displaced the first.
    void air(XprsPacket p) => unawaited(_air('xprs-hist:c$code:$cmdId',
        p.encode(), const Duration(seconds: 30), to: to));
    final p = _unsigned(self, to, cmdId, code, m: m, size: size, until: until);
    _signsAway ? unawaited(_signAway(self, p).then(air)) : air(_signHere(self, p));
  }

  /// Answers are signed on the crypto thread (a signature is 10 ms here and
  /// tens on a phone, and half of what answering others cost the main isolate
  /// of n5 was that, 2026-12-31): where the host runs threads at all.
  static bool get _signsAway => XprsArchive.instance.writesOffThread;

  XprsPacket _signHere(String self, XprsPacket p) {
    final d = _keyFor(self);
    return d == null ? p : xprsSign(p, d);
  }

  Future<XprsPacket> _signAway(String self, XprsPacket p) async {
    final d = _keyFor(self);
    return d == null ? p : await xprsSignAway(p, d);
  }

  XprsPacket _unsigned(String self, String to, String cmdId, int code,
      {String? m, int? size, String? until}) {
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
    return XprsPacket.of({
      't': 'result', 'f': self, 'd': to, 'ts': ts, 'r': cmdId,
      'code': '$code', 'size': size?.toString(), 'until': until, 'm': m,
    });
  }

  /// The key a packet `f:` [self] is signed with: the device's own for its
  /// X3, the person's ([signingKey]) for everything else.
  BigInt? _keyFor(String self) {
    final dev = DeviceIdentity.instance;
    if (dev.ready && dev.isDevice(self)) return dev.scalar;
    return signingKey();
  }

  /// One station, two names: the person's callsigns and the device's X3
  /// are this station asking itself, served everything and never metered.
  static bool _isOwn(String from, String selfBase) {
    final b = _base(from);
    if (b.isEmpty) return false;
    if (b == _base(selfBase)) return true;
    if (DeviceIdentity.instance.isDevice(b)) return true;
    return XprsSelf.instance.isMine(b);
  }

  /// An ask for what the archiver keeps, as opposed to one about the
  /// station itself (owner, key binding).
  static bool _isArchiveAsk(XprsPacket p) {
    if (p.type == 'command') {
      final c = p['cmd'] ?? '';
      return c == 'history' || c == 'file' || c == 'put';
    }
    return p.type == 'request' &&
        (p['q'] ?? '').split(',').map((w) => w.trim()).contains('mail');
  }

  /// Serve a `cmd:history` INLINE — the TCP lane of section 24.4, where the
  /// reply travels the socket that carried the ask. No airtime, so no pacing
  /// and a larger page; no metering, because the asker's own connection is
  /// the budget. Returns the reply wires in order: the result code, the
  /// original packets newest first, then 200 or 206 — or a single 404.
  /// Empty when [cmd] is not a history command addressed to us.
  static const int inlinePageSize = 50;

  ///
  /// [bearer] is what the socket is: `lan` for a caller on this station's own
  /// network, `tcp` for one from the internet. What is said in a station's
  /// Local and Regional rooms is never served out of range (9.11), on this
  /// door as on the paced one, which had the rule alone.
  List<String> serveInline(XprsPacket cmd,
      {required String selfBase, String bearer = 'lan'}) {
    final a = _inline(cmd, selfBase: selfBase, bearer: bearer);
    return a == null
        ? []
        : [
            _signHere(a.self, a.head).encode(),
            ...a.records,
            if (a.tail case final t?) _signHere(a.self, t).encode(),
          ];
  }

  /// [serveInline] where there are threads (XprsTcp): the asker's signature and
  /// the result codes on the crypto worker, the page on the archive's reading
  /// thread.
  Future<List<String>> serveInlineLater(XprsPacket cmd,
      {required String selfBase, String bearer = 'lan'}) async {
    if (!_signsAway) return serveInline(cmd, selfBase: selfBase, bearer: bearer);
    if (cmd.has('sig')) {
      await xprsWarmVerdict(cmd, XprsArchive.instance.keyResolver?.call(_base(cmd['f'] ?? '')));
    }
    final q = _inlineAsk(cmd, selfBase: selfBase);
    if (q == null) return const [];
    final a = _inlineAnswer(
        cmd,
        q,
        q.refuse != null
            ? null
            : await _pageLater(cmd,
                from: q.from,
                person: q.person,
                selfBase: q.self,
                servingRoom: q.servingRoom,
                onlyBase: q.onlyBase,
                bearer: bearer,
                now: q.now,
                size: inlinePageSize),
        bearer: bearer);
    final signed = await Future.wait([
      _signAway(a.self, a.head),
      if (a.tail case final t?) _signAway(a.self, t),
    ]);
    return [signed.first.encode(), ...a.records, if (a.tail != null) signed.last.encode()];
  }

  /// Is [p] a question [serveInline] answers itself? Then the socket marks it
  /// answered BEFORE the funnel sees it, or the paced replay answers it too:
  /// marked afterwards, every ask on a socket was worked out, signed and sent
  /// twice (n5, 2026-12-31). A question about a torrent is the funnel's.
  bool answersInline(XprsPacket p) =>
      p.type == 'command' &&
      (p['cmd'] ?? '') == 'history' &&
      XprsArchive.instance.ready &&
      !(collectionHistory != null &&
          (p.has('file') || (p['only'] ?? '').startsWith('X6')));

  /// What is asked on a socket, ready to be read: who asks whom, past every
  /// check that needs no page. Null when it is nothing for this door.
  ({String self, String person, String from, String onlyBase, bool servingRoom, int now, int? refuse})?
      _inlineAsk(XprsPacket cmd, {required String selfBase}) {
    if (cmd.type != 'command' || (cmd['cmd'] ?? '') != 'history') return null;
    // A question about a torrent is answered from the torrent
    // ([_answerCollection], which the same line reached first), not from the
    // spool: the spool's empty 404 went out beside the real answer and the
    // asker took it as final (2026-12-27).
    if (collectionHistory != null &&
        (cmd.has('file') || (cmd['only'] ?? '').startsWith('X6'))) {
      return null;
    }
    // The device's X3 is the archiver; the person's X1 is still served for
    // the stations that chose it before the move (see [_onPacket]).
    final person = selfBase;
    final asked = _base(cmd['d'] ?? '');
    if (asked != selfBase) {
      final dev = DeviceIdentity.instance;
      if (!dev.ready || !dev.isDevice(asked)) return null;
      selfBase = dev.callsign;
    }
    final archive = XprsArchive.instance;
    if (!archive.ready) return null;
    final from = _base(cmd['f'] ?? '');
    if (from.isEmpty) return null;
    if (cmd.has('sig')) {
      final state = xprsVerify(cmd, archive.keyResolver?.call(from));
      if (state == XprsSigState.forged) return null;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    archive.flushBeforeRead(nowMs: now);
    // A hosted room on this lane as on the air (10.10.1): shared peers only.
    final onlyBase = _base(cmd['only'] ?? '');
    final roomVerdict = onlyBase.startsWith('X5') ? hostedRoom?.call(onlyBase, from) : null;
    return (
      self: selfBase,
      person: person,
      from: from,
      onlyBase: onlyBase,
      servingRoom: roomVerdict == true,
      now: now,
      refuse: roomVerdict == false ? 404 : null,
    );
  }

  ({String self, XprsPacket head, List<String> records, XprsPacket? tail})? _inline(
      XprsPacket cmd,
      {required String selfBase, required String bearer}) {
    final a = _inlineAsk(cmd, selfBase: selfBase);
    if (a == null) return null;
    return _inlineAnswer(
        cmd,
        a,
        a.refuse != null
            ? null
            : _page(cmd,
                from: a.from,
                person: a.person,
                selfBase: a.self,
                servingRoom: a.servingRoom,
                onlyBase: a.onlyBase,
                bearer: bearer,
                now: a.now,
                size: inlinePageSize),
        bearer: bearer);
  }

  ({String self, XprsPacket head, List<String> records, XprsPacket? tail}) _inlineAnswer(
      XprsPacket cmd,
      ({String self, String person, String from, String onlyBase, bool servingRoom, int now, int? refuse}) a,
      _Page? paged,
      {required String bearer}) {
    final archive = XprsArchive.instance;
    final selfBase = a.self, from = a.from, now = a.now;
    final cmdId = xprsIdentifier(cmd);
    ({String self, XprsPacket head, List<String> records, XprsPacket? tail}) only(
            int code, {String? m}) =>
        (
          self: selfBase,
          head: _unsigned(selfBase, from, cmdId, code, m: m),
          records: const [],
          tail: null
        );
    if (paged == null) return only(a.refuse ?? 404);
    final rows = paged.rows;
    answered++;
    if (rows.isEmpty && paged.until == null) {
      // As on the paced door: held but not to be told on this lane (403), and
      // who else to ask (12.9).
      if (paged.withheld > 0) return only(403, m: 'scope');
      final tries = _triesFor(cmd, from: from, selfBase: selfBase, servingRoom: a.servingRoom);
      return only(404, m: tries.isEmpty ? null : 'try ${tries.join(',')}');
    }
    if (!_isOwn(from, selfBase)) _recordAsk(from, now, bearer: bearer);
    if (paged.until != null) _left206(from, cmd, paged.until!, now);
    final records = _withArchiverObservations(archive, rows, bearer: bearer);
    _keysFirst(records, rows, from: from, onlyBase: a.onlyBase, keys: paged.keys);
    for (final w in records) {
      bytesServed += w.length;
    }
    return (
      self: selfBase,
      head: _unsigned(selfBase, from, cmdId, 202),
      records: records,
      tail: _unsigned(selfBase, from, cmdId, paged.until != null ? 206 : 200,
          until: paged.until),
    );
  }

  /// Who a 404 to [from] names (12.9), on either door.
  List<String> _triesFor(XprsPacket p,
      {required String from, required String selfBase, required bool servingRoom}) {
    final asked = _base(p['only'] ?? '');
    if (asked.isEmpty) return const [];
    if (!servingRoom) return tryFor(asked, selfBase: selfBase, asker: from);
    return [
      for (final c in roomPeers?.call(asked) ?? const <String>[])
        if (c != from && c != selfBase) c,
    ].take(3).toList();
  }

  /// The page's wires, each `t:service` followed by the newest observation
  /// held of the same station when that observation claims `serve:archive`
  /// (13.0.5): what an archiver offers and what keeps it going, in one
  /// answer, so a reader never asks each archiver for the second half.
  ///
  /// And how to call it: its key, and the Reticulum identity it stated
  /// (6.3.3). A device that had just started was given the names of twelve
  /// archives and could call one, the one it had in its configuration
  /// (measured 2026-12-29): the others announce rarely, and a hub does not
  /// pass announces on. Not over a radio bearer, where the asker could not
  /// use the address and every packet costs the street its air.
  List<String> _withArchiverObservations(
      XprsArchive archive, Iterable<Map<String, dynamic>> rows,
      {String bearer = 'lan'}) {
    final card = !(bearer.startsWith('ble') || bearer == 'lora');
    final out = <String>[];
    final seen = <String>{};
    for (final r in rows) {
      final w = r['wire'] as String;
      out.add(w);
      if (r['type'] != 'service') continue;
      final f = (r['from'] as String? ?? '').trim();
      if (f.isEmpty || !seen.add(f)) continue;
      if (card) {
        for (final iw in _cardOf(archive, f)) {
          if (!out.contains(iw)) out.add(iw);
        }
      }
      final obs = archive.query(from: f, types: const ['observation'], limit: 1);
      if (obs.isEmpty) continue;
      final ow = obs.first['wire'] as String;
      final op = XprsPacket.parse(ow);
      if (op != null && xprsIsArchiverObservation(op) && !out.contains(ow)) {
        out.add(ow);
      }
    }
    return out;
  }

  /// Every archive this one knows of, as it signed itself: its announcement,
  /// what keeps it going, its key and where to reach it. What another archive or
  /// a new device needs to look for them itself (13.0.5).
  List<String> archiveCards({int max = 60}) {
    final archive = XprsArchive.instance;
    if (!archive.ready) return const [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final r in archive.query(types: const ['service'], limit: max * 6)) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final f = (r['from'] as String? ?? '').trim();
      // One that has said nothing for three hours is not passed on as there.
      if (p == null || !xprsServices(p).contains('archive') || f.isEmpty) continue;
      if (now - (xprsParseTs(p['ts']) ?? 0) > kXprsArchiverStaleAfter.inMilliseconds) continue;
      if (!seen.add(f)) continue;
      rows.add(r);
      if (rows.length >= max) break;
    }
    return _withArchiverObservations(archive, rows);
  }

  /// The newest binding of [f]'s key and its newest statement of a Reticulum
  /// identity, as [f] signed them; empty for what is not held.
  static List<String> _cardOf(XprsArchive archive, String f) {
    String? key, address;
    for (final r in archive.query(from: f, types: const ['identity'], limit: 24)) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || !p.has('sig')) continue;
      final kind = (p['idtype'] ?? '').trim().toLowerCase();
      if (kind.isEmpty && p.has('k')) key ??= p.encode();
      if (kind == XprsIdType.reticulum) address ??= p.encode();
      if (key != null && address != null) break;
    }
    return [?key, ?address];
  }

  final Map<String, int> _keepAskAt = {};

  /// A torrent this device was asked to keep is here whole: the last word on
  /// that ask (11.2).
  void keptWhole(String keyHex, String selfBase) {
    final o = XprsKeepFor.instance.whole(keyHex);
    if (o != null) _airControl(selfBase, o.$1, o.$2, 200);
  }

  /// Put one wire of the answer on air.
  ///
  /// EVERY bearer, not Bluetooth. This called Ble5Bus directly, which made
  /// the archive role a Bluetooth feature by accident: a station that asked
  /// over the LAN, ESP-NOW or a LoRa link got its 202 and its records aired
  /// on a radio it was not listening to, and heard silence. Measured on the
  /// bench -- a LAN asker saw the phone's own catch-up questions arrive over
  /// UDP while every answer it sent went out on BLE alone.
  ///
  /// The publisher is the one place that knows what this device can transmit
  /// on, which is also what docs/architecture.md means by transports being
  /// core: a service decides WHAT to say, never which radio carries it.
  /// [verbatim] because a replayed record is the author's packet, not ours.
  Future<bool> _air(String key, String wire, Duration ttl, {String? to}) {
    // A replayed record is somebody else's packet: it leaves with this
    // station in `via:` (11.2.1), outside the signature and the identifier,
    // so a listener does not read its author as standing here. Unmarked,
    // a person's identity a few minutes old went out on the LAN broadcast
    // and every phone in the building listed them as Nearby. Our own
    // packets (the 202, a result) leave as they are.
    wire = XprsPublisher.instance.relayedBy(wire);
    final tx = txOverride;
    if (tx != null) {
      return tx(key, Uint8List.fromList(utf8.encode(wire)), ttl);
    }
    // The public hubs permit identity announces and messages and throttle
    // the rest, so a replayed RECORD (no d: of its own) would die on the
    // announce lane before reaching an internet asker. When the asker is
    // known and the network can name it, every page rides the directed
    // LXMF lane BESIDE the radio broadcast -- 12.0's path rule: the lane
    // with evidence of reaching the asker. Duplicates dedup on the
    // section 5 identifier.
    if (to != null && to.isNotEmpty) {
      final hex = RnsService.instance.lxmfDestForCallsign(to);
      if (hex.isNotEmpty) {
        unawaited(RnsService.instance
            .wappSendTo('xprs', hex, Uint8List.fromList(utf8.encode(wire))));
      }
    }
    return XprsPublisher.instance
        .publishWire(wire,
            slot: key,
            ttl: ttl,
            verbatim: true,
            // A page's records name nobody: the asker is who they are for.
            sessionTo: to)
        .then((r) => r.values.any((v) => v == 'sent'));
  }

  /// How often an unknown station that asks for our position is asked who
  /// owns it, and how long its asks are remembered.
  static const Duration policyAskEvery = Duration(hours: 1);
  final Map<String, int> _policyAskedAt = {};
  int posAnswered = 0, posNotOwned = 0;

  /// A position is a person's, so it goes only to a station this profile
  /// owns (11.9), on a request that station signed, and only what the phone
  /// is allowed to know: location off or not granted is silence, not an
  /// error. A station we do not know to be ours is asked `q:policy` once an
  /// hour instead; its answer, if it names us, lets its next ask through.
  void _onPosAsk(XprsPacket p, {required String selfBase}) {
    final from = _base(p['f'] ?? '');
    if (from.isEmpty || from == selfBase) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = xprsIdentifier(p);
    _answeredIds.removeWhere((_, t) => now - t > answeredWindow.inMilliseconds);
    if (_answeredIds.containsKey(id)) return;
    _answeredIds[id] = now;
    if (!p.has('sig') ||
        xprsVerify(p, XprsArchive.instance.keyResolver?.call(from)) !=
            XprsSigState.verified) {
      return;
    }
    if (!XprsOwnedStations.instance.isOwned(from)) {
      posNotOwned++;
      final last = _policyAskedAt[from] ?? 0;
      if (now - last < policyAskEvery.inMilliseconds) return;
      _policyAskedAt[from] = now;
      final ask = _signed(
          {'t': 'request', 'f': selfBase, 'd': from, 'ts': _ts(), 'q': 'policy'});
      if (ask != null) {
        unawaited(_air('xprs-pos:policy', ask.encode(),
            const Duration(seconds: 30), to: from));
      }
      LogService.instance.add('XPRS: $from asked our position; asking who owns it');
      return;
    }
    unawaited(_airPos(selfBase, from));
  }

  Future<void> _airPos(String self, String to) async {
    final fix = await CoreHost.locationFix();
    if (fix == null) return;
    // Decimals by what the fix supports (15.1): 4 is a normal fix, 5 only
    // when the phone claims better than five metres.
    final dec = fix.acc > 0 && fix.acc < 5 ? 5 : 4;
    final ans = _signed({
      't': 'observation', 'f': self, 'd': to,
      'pos': '${fix.lat.toStringAsFixed(dec)},${fix.lon.toStringAsFixed(dec)}',
      'acc': fix.acc > 0 ? '${fix.acc.round()}m' : null,
      'ts': _ts(), 's': 'pos',
    });
    if (ans == null) return;
    posAnswered++;
    // On the air for two and a half minutes: a phone advertises five
    // seconds of every minute (Ble5.kt) and rotates its frames through that
    // window, so thirty seconds is at most one window and a card that missed
    // it never hears the answer (measured, 2026-10-07).
    await _air('xprs-pos', ans.encode(), const Duration(seconds: 150), to: to);
  }

  /// Say who owns this device to [to], unasked: the signed `s:policy` an
  /// owner who was just added needs to hear (XprsDeviceAdmin.onOwnerAdded).
  void tellOwner(String to) {
    final dev = DeviceIdentity.instance;
    final key = dev.scalar;
    final wire = xprsPolicyReportWire(
        dev.callsign, _base(to), XprsDeviceAdmin.instance.policy(),
        point: XprsDeviceAdmin.instance.pointKeys());
    final parsed = wire == null ? null : XprsPacket.parse(wire);
    if (parsed == null || key == null) return;
    // Long enough to cross a phone's advert window (see _airPos).
    unawaited(_air('xprs-policy:$to', xprsSign(parsed, key).encode(),
        const Duration(seconds: 150), to: _base(to)));
  }

  /// The results already given to policy commands, by the command's
  /// identifier: a repeat (the courier airs the same bytes until it is
  /// answered) is answered again and acted on once (11.4).
  final Map<String, List<String>> _adminAnswers = {};

  void _keepAdminAnswer(String id, List<String> signed) {
    if (_adminAnswers.length >= 16) {
      _adminAnswers.remove(_adminAnswers.keys.first);
    }
    _adminAnswers[id] = signed;
  }

  void _airAdmin(String id, List<String> signed, String to) {
    for (var i = 0; i < signed.length; i++) {
      unawaited(_air(i == 0 ? 'xprs-admin:$id' : 'xprs-admin:$id:$i', signed[i],
          const Duration(seconds: 30),
          to: to));
    }
  }

  /// A policy `cmd:set`, or a command of the owner's station API
  /// (XprsStationApi), addressed to the device. True when it was one,
  /// whether or not it was answered.
  bool _onAdminCommand(XprsPacket p, {required String bearer, required String arrived}) {
    final api = XprsStationApi.handles(p);
    if (!api && !XprsDeviceAdmin.handles(p)) return false;
    final dev = DeviceIdentity.instance;
    final from = _base(p['f'] ?? '');
    final key = dev.scalar;
    if (from.isEmpty || from == dev.callsign || key == null) return true;
    final id = xprsIdentifier(p);
    final again = _adminAnswers[id];
    if (again != null) {
      _airAdmin(id, again, from);
      return true;
    }
    if (!_budgetAllows(from, DateTime.now().millisecondsSinceEpoch)) {
      return true;
    }
    final verified = p.has('sig') &&
        xprsVerify(p, XprsArchive.instance.keyResolver?.call(from)) ==
            XprsSigState.verified;
    if (api) {
      unawaited(_answerApi(p, id, from, key,
          verified: verified, bearer: bearer, arrived: arrived));
      return true;
    }
    final wire = XprsDeviceAdmin.instance
        .onCommand(p, verified: verified, bearer: arrived);
    if (wire == null) {
      LogService.instance.add('XPRS: policy command from $from on $bearer'
          '${arrived != bearer ? ' (arrived over $arrived)' : ''} '
          'dropped (${verified ? 'carried' : 'not verified'})');
      return true;
    }
    final parsed = XprsPacket.parse(wire);
    if (parsed == null) return true;
    final signed = xprsSign(parsed, key).encode();
    _keepAdminAnswer(id, [signed]);
    LogService.instance.add('XPRS: owner command ${p['cmd']} from $from on '
        '$bearer${arrived != bearer ? ' (arrived over $arrived)' : ''}: ${parsed['code']}');
    _airAdmin(id, [signed], from);
    return true;
  }

  /// The owner's station API: answered once the machine has been read (its
  /// addresses, its disk), every page signed, kept for a repeat, aired.
  Future<void> _answerApi(XprsPacket p, String id, String from, BigInt key,
      {required bool verified,
      required String bearer,
      required String arrived}) async {
    final wires = await XprsStationApi.instance
        .onCommand(p, verified: verified, bearer: arrived);
    final signed = [
      for (final w in wires)
        if (XprsPacket.parse(w) case final parsed?)
          xprsSign(parsed, key).encode(),
    ];
    final code = wires.isEmpty
        ? 'dropped'
        : XprsPacket.parse(wires.last)?['code'] ?? '?';
    LogService.instance.add('XPRS: owner command ${p['cmd']} from $from on '
        '$bearer${arrived != bearer ? ' (arrived over $arrived)' : ''}: $code'
        '${signed.length > 1 ? ' in ${signed.length} packets' : ''}');
    if (signed.isEmpty) return;
    _keepAdminAnswer(id, signed);
    _airAdmin(id, signed, from);
  }

  /// A check-in asked of the device's X3 (11.9.1): decided by the rule the
  /// Check-in wapp always applied (xprsCheckinDecide), answered as the X3,
  /// signed with its key. The same ask again gets the same certificate
  /// again, byte for byte, so it collapses at the asker. A station with no
  /// point open answers 404 at once, as to any command it does not take.
  void _onCheckinAsk(XprsPacket p, {required String bearer}) {
    final dev = DeviceIdentity.instance;
    final key = dev.scalar;
    final from = _base(p['f'] ?? '');
    if (key == null || from.isEmpty || from == dev.callsign) return;
    final point = XprsCheckinPoint.instance;
    final id = xprsIdentifier(p);
    final again = point.givenFor(id);
    if (again != null) {
      unawaited(_air('xprs-checkin:$id', again, const Duration(seconds: 30),
          to: from));
      return;
    }
    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    if (!_budgetAllows(from, nowMs)) return;
    final s = point.settings;
    final nowTs = xprsNowTs(nowMs);
    final senderKey = XprsArchive.instance.keyResolver?.call(from);
    final sig = !p.has('sig')
        ? 'unsigned'
        : senderKey == null
            ? 'unverified'
            : xprsVerify(p, senderKey).name;
    final ask = XprsCheckinAsk(
      id: id,
      from: from,
      scope: xprsScope(p).scope.name,
      sig: sig,
      bearer: bearer,
      via: xprsVia(p).join(','),
      inRange: xprsReachAdmits(xprsScopeReach(p), xprsBearerReach(bearer)),
      ts: (xprsParseTs(p['ts']) ?? 0) ~/ 1000,
    );
    final nowS = nowMs ~/ 1000;
    final day = XprsCheckinPoint.day(nowS, now.timeZoneOffset);
    var code = !s.open
        ? 404
        : xprsCheckinDecide(ask,
            inPersonOnly: s.inPerson,
            nowS: nowS,
            today: point.checkedIn(from, day));
    if (code == XprsCheckinCode.wait) {
      // The asker's key is on its way; its courier asks again within the
      // minute, by when it checks.
      unawaited(XprsPublisher.instance.askIdentity(from));
      return;
    }
    final at = XprsSharedPosition.instance.current();
    final pos = at == null ? '' : xprsPosStrip(at.pos);
    if (code == XprsCheckinCode.ok && pos.isEmpty) code = XprsCheckinCode.noPlace;
    final event = s.eventRuns(nowTs);
    final wire = xprsCheckinResultWire(dev.callsign, ask,
        nowTs: nowTs,
        code: code,
        badge: event && s.eventBadge.isNotEmpty ? s.eventBadge : s.badge,
        title: event ? s.eventTitle : '',
        pos: pos);
    final parsed = wire == null ? null : XprsPacket.parse(wire);
    if (parsed == null) return;
    final signed = xprsSign(parsed, key).encode();
    unawaited(_air('xprs-checkin:$id', signed, const Duration(seconds: 30),
        to: from));
    if (code != XprsCheckinCode.ok) {
      point.refused++;
      return;
    }
    point.remember(id, from, day, signed);
    LogService.instance.add('XPRS: check-in by $from on $bearer');
    if (s.welcome.isNotEmpty) {
      // The welcome, from the station to the visitor: a message like any
      // other, carried and receipted by the core.
      final m = XprsPacket.of({
        't': 'message', 'f': dev.callsign, 'd': from, 'ts': nowTs,
        'm': s.welcome,
      });
      unawaited(XprsPublisher.instance
          .publishWire(xprsSign(m, key).encode(), verbatim: true)
          .catchError((_) => <String, String>{}));
    }
  }

  /// A question to the device's X3, answered as the X3 and signed with its
  /// key. Metered and de-duplicated like any other directed ask.
  void _onDeviceAsk(XprsPacket p) {
    final from = _base(p['f'] ?? '');
    final dev = DeviceIdentity.instance;
    if (from.isEmpty || from == dev.callsign) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = xprsIdentifier(p);
    _answeredIds.removeWhere((_, t) => now - t > answeredWindow.inMilliseconds);
    if (_answeredIds.containsKey(id)) return;
    _answeredIds[id] = now;
    if (!_budgetAllows(from, now)) return;
    // Any other command to the device (the archive's are served by
    // [_onPacket]): nothing here answers it, so say so at once rather than
    // leave the asker waiting out its timeout.
    if (p.type == 'command') {
      final cmdId = xprsIdentifier(p);
      final key = dev.scalar;
      if (key == null) return;
      var r = XprsPacket.of({
        't': 'result', 'f': dev.callsign, 'd': from, 'ts': _ts(),
        'r': cmdId, 'code': '404',
        // The road back (11.4), as xprsBackRelay words it.
        'relay': xprsVia(p).reversed.join(','),
      });
      r = xprsSign(r, key);
      unawaited(_air('xprs-hist:c404', r.encode(),
          const Duration(seconds: 30), to: from));
      return;
    }
    final q = (p['q'] ?? '').split(',').map((w) => w.trim()).toSet();
    if (q.contains('identity')) {
      unawaited(XprsPublisher.instance.publishDeviceIdentity());
    }
    if (q.contains('policy')) {
      // The device is the archiver, so its policy says what it serves, the
      // same claim its observation carries (11.9: `serve:` is the station's
      // announcement made settable).
      // The same policy the device admin states in its results, with
      // `room:` and an open check-in point's `tag:` (11.9.1).
      final wire = xprsPolicyReportWire(
          dev.callsign, from, XprsDeviceAdmin.instance.policy(),
          point: XprsDeviceAdmin.instance.pointKeys());
      final parsed = wire == null ? null : XprsPacket.parse(wire);
      final key = dev.scalar;
      if (parsed == null || key == null) return;
      final ans = xprsSign(parsed, key);
      unawaited(_air('xprs-policy:$from', ans.encode(),
          const Duration(seconds: 30), to: from));
    }
  }

  /// A row a hosted room keeps from [asker] (10.10.1): its traffic, unless
  /// shared with them; and, in an untargeted answer (no `only:`), its
  /// identity, which is an invitation to mirror it. Any other group's identity
  /// (hostedRoom null: not a room here) is served like any group's traffic --
  /// it is how a station that never heard a group finds it by name (10.9,
  /// 12.9.4). Both answer paths, on the air and inline on a socket, ask this;
  /// each used to carry its own copy, and both copies stripped every group's
  /// name from every bulk answer of a station with a web API.
  bool _withheldRoomRow(Map<String, dynamic> r, String onlyBase, String asker) {
    final room = hostedRoom;
    if (room == null) return false;
    final toc = _base(r['to'] as String? ?? '');
    if (toc.startsWith('X5') && room(toc, asker) == false) return true;
    final fromc = _base(r['from'] as String? ?? '');
    return onlyBase.isEmpty &&
        fromc.startsWith('X5') &&
        r['type'] == 'identity' &&
        room(fromc, asker) == false;
  }

  XprsPacket? _signed(Map<String, String?> json) {
    final p = XprsPacket.of(json);
    if (!p.fits) return null;
    final d = _keyFor(p['f'] ?? '');
    if (d == null) return null;
    return xprsSign(p, d);
  }

  static String _ts() {
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
  }

  /// The person, with any device suffix removed: `X1ABCD-1` -> `X1ABCD`
  /// (spec section 3.1). One definition, shared, so the person/device
  /// split cannot drift between the archive, the ingest and the server.
  static String _base(String c) => NostrCrypto.bareCallsign(c);

  /// Who a 404 names in `m:try` for a callsign this station does not hold
  /// (12.9), in order: the callsign's own declared holders (13.12, "the
  /// recipient's word beats every observation"), then the archivers whose
  /// directories list it, then whoever gossip saw it at. Never this station
  /// or the asker, each once, at most [max].
  static List<String> tryFor(String asked,
      {required String selfBase, String asker = '', int max = 3}) {
    final a = _base(asked);
    if (a.isEmpty) return const [];
    final self = _base(selfBase), who = _base(asker);
    // A torrent's holders all hold the same bytes, so the asker gets the
    // best of them first (13.0.4, by each one's newest observation): an
    // archiver on a fixed line before a phone on a capped plan. Anybody
    // else's list keeps its own order (the recipient's word first).
    final torrent = a.startsWith('X6');
    final want = torrent ? max + 4 : max;
    final out = <String>[];
    final declared = XprsArchive.instance.holdersFor(a);
    for (final c in [
      ...declared,
      // Whose directory lists a torrent's name, or who heard it, does not
      // hold its files: named only when nobody declared that they do.
      if (!torrent || declared.isEmpty) ...[
        // Then the devices that follow it and host it (12.9.2).
        ...XprsHosting.instance.hostsOf(a, max: max + 2),
        ...XprsGossip.instance.keepersOf(a, max: max + 2),
        ...XprsGossip.instance.tryCandidates(a, selfBase: self, max: max + 2),
      ],
    ]) {
      final b = _base(c);
      if (b.isEmpty || b == self || b == who || b == a || out.contains(b)) {
        continue;
      }
      out.add(b);
      if (out.length >= want) break;
    }
    if (torrent && out.length > 1) {
      final rank = {for (final c in out) c: _conditionsRankOf(c)};
      final order = [...out];
      out.sort((x, y) {
        final r = rank[y]!.compareTo(rank[x]!);
        return r != 0 ? r : order.indexOf(x).compareTo(order.indexOf(y));
      });
    }
    return out.length > max ? out.sublist(0, max) : out;
  }

  /// [call]'s 13.0.4 rank from the newest observation this archive holds of
  /// it (xprsConditionsRank); 0 when it never said.
  static int _conditionsRankOf(String call) {
    final rows = XprsArchive.instance
        .query(from: call, types: const ['observation'], limit: 1);
    final p = rows.isEmpty ? null : XprsPacket.parse(rows.first['wire'] as String? ?? '');
    if (p == null) return 0;
    String? v(String k) {
      final x = p[k]?.trim();
      return x == null || x.isEmpty ? null : x;
    }

    return xprsConditionsRank(
        source: v('source'), backup: v('backup'), uplink: v('uplink'), plan: v('plan'));
  }

  /// Tests only: forget budgets, dedup and any running chain.
  void reset() {
    _answeredIds.clear();
    _open206.clear();
    _lateOwed.clear();
    lateServed = 0;
    _asksBy.clear();
    _asksNearBy.clear();
    _asksGlobal.clear();
    for (final r in [if (_radio != null) _radio!, ..._directed]) {
      _stop(r);
    }
    directedPathOverride = null;
    directedTxOverride = null;
    directedServed = 0;
    directedLost = 0;
    answered = 0;
    refused429 = 0;
    pages200 = pages206 = notFound = refusedBusy = refusedBudget = 0;
    refusedClosed = 0;
  }
}

/// One running replay: who it answers, which question, and its pacing timer.
class _Replay {
  _Replay(this.from, this.question);
  final String from;
  final String question;
  Timer? timer;
  bool stopped = false;
}

/// One page of an answer ([XprsHistoryServer._pageSteps]).
typedef _Page = ({
  List<Map<String, dynamic>> rows,
  String? until,
  int withheld,
  Map<String, List<Map<String, dynamic>>> keys
});

/// A question to the archive and, once it was read, its rows.
class _Read {
  _Read(this.ask);
  final XprsArchiveAsk ask;
  List<Map<String, dynamic>> rows = const [];

  void read() => rows = XprsArchive.instance.ask(ask);
  Future<void> readLater() async => rows = await XprsArchive.instance.askLater(ask);
}

/// The question which messages of a group were corrected.
class _ReadFixes extends _Read {
  _ReadFixes(this.group) : super(const XprsArchiveAsk());
  final String group;
  Map<String, Map<String, dynamic>> fixes = const {};

  @override
  void read() => fixes = XprsArchive.instance.correctionsIn(group);

  @override
  Future<void> readLater() async =>
      fixes = await XprsArchive.instance.correctionsInLater(group);
}

/// The question what came late ([XprsArchive.cameLate]).
class _ReadLate extends _Read {
  _ReadLate({
    required this.fromMs,
    required this.beforeMs,
    required this.types,
    required this.afterId,
    required this.writtenSinceMs,
    required this.limit,
  }) : super(const XprsArchiveAsk());

  final int fromMs, beforeMs, writtenSinceMs, limit;
  final List<String> types;
  final String afterId;
  List<({int at, String id, Map<String, dynamic> row})> late_ = const [];

  @override
  void read() => late_ = XprsArchive.instance.cameLate(
      fromMs: fromMs,
      beforeMs: beforeMs,
      types: types,
      afterId: afterId,
      writtenSinceMs: writtenSinceMs,
      limit: limit);

  @override
  Future<void> readLater() async =>
      late_ = await XprsArchive.instance.cameLateLater(
          fromMs: fromMs,
          beforeMs: beforeMs,
          types: types,
          afterId: afterId,
          writtenSinceMs: writtenSinceMs,
          limit: limit);
}
