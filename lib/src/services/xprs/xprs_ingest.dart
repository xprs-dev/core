/*
 * xprs_ingest — the one funnel every heard XPRS packet passes through.
 *
 * Display, archive and command handling used to be one call each at three
 * different receive sites, which is how they drift apart. Now a receive site
 * calls [heard] and this file decides who gets the packet:
 *
 *   monitor — unchanged, with its own bearer allowlist (internet never enters
 *             the live view, and a custody session is not a sighting)
 *   archive — the persistent spool (xprs_archive.dart), when the owner has it
 *             on, which is the default
 *   history — a `t:command cmd:history d:us` is an ask, not traffic (the
 *             responder registers itself in [onCommand])
 *
 * The Reticulum lane is different on purpose ([reticulum]): radio traffic is
 * bounded by radio range, internet traffic is not, so a packet arriving over
 * a hub is archived ONLY when its author declared this station as a mailbox
 * (`t:mailbox hold:` — docs/XPRS.md section 13.12) or the packet is mail to a
 * station that did. Without that rule a well-connected hub would spool the
 * whole mesh's chatter and fill its disk with strangers (section 12.3: a
 * station pushes to the archivers its operator CHOSE).
 */
import 'package:xprs_core/src/platform/diag_laps.dart';
import '../people/xprs_persons.dart';
import '../../profile/device_identity.dart';
import 'xprs_triplicate_io.dart';
import 'xprs_self.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';

import 'package:reticulum/reticulum.dart';
import '../log_service.dart';
import '../preferences_service.dart';
import 'xprs_archive.dart';
import 'xprs_attachment_copy.dart';
import 'xprs_archiver_push.dart';
import 'xprs_file_index.dart';
import 'xprs_archive_policy.dart';
import 'xprs_archiver_access.dart';
import 'xprs_directory.dart' show XprsDirectoryConsumer;
import 'xprs_mesh_policy.dart';
import 'xprs_climate.dart';
import 'xprs_groups.dart';
import 'xprs_gossip.dart';
import 'xprs_monitor.dart';
import 'xprs_id.dart';
import 'xprs_knock.dart';
import 'xprs_outbox.dart';
import 'xprs_owned_stations.dart';
import 'xprs_own_devices.dart';
import 'xprs_bots.dart';
import 'xprs_packet.dart';
import 'xprs_open_group_mods.dart';
import 'xprs_public_moderators.dart';
import 'xprs_presence.dart';
import '../media/media_fetch.dart';
import '../media/media_ref_index.dart';
import 'xprs_file_acl.dart';
import 'xprs_inline_file.dart';
import 'xprs_sig.dart';
import 'xprs_profiles.dart';
import '../people/xprs_people.dart';
import 'xprs_mailbox.dart';
import 'xprs_vocab.dart';
import '../background_service.dart';

class XprsIngest {
  XprsIngest._();

  /// Set by XprsHistoryServer so a heard command reaches the responder
  /// without this file importing it (and without the responder having to
  /// listen on three radios itself).
  static void Function(
    XprsPacket p, {
    required String selfBase,
    required String bearer,
    String? arrived,
  })?
  onCommand;

  /// Every heard `t:result`, for whoever asked the question it answers --
  /// the catch-up poller advances its watermark on these (12.10.1).
  static void Function(XprsPacket p)? onResult;

  /// More listeners for every heard `t:result` and every packet through the
  /// door, beside [onResult] and [onHeardAny]: a service that starts on its
  /// own (XprsCollectionFollows) adds itself here instead of wrapping a hook
  /// that the mesh assigns again when it starts. Added once; must stay cheap.
  static final Set<void Function(XprsPacket p)> resultListeners = {};
  static final Set<void Function(XprsPacket p)> heardListeners = {};

  /// A packet came through the door: [onHeardAny] and [heardListeners].
  static void dispatchHeard(XprsPacket p) {
    onHeardAny?.call(p);
    for (final l in heardListeners) {
      l(p);
    }
  }

  /// A `t:result` was heard: [onResult] and [resultListeners].
  static void dispatchResult(XprsPacket p) {
    onResult?.call(p);
    for (final l in resultListeners) {
      l(p);
    }
  }

  /// A callsign's key was just bound from its verified `t:identity`: whoever
  /// held something that needed it (a sealed message from them) opens it.
  static void Function(String callsign)? onKeyLearned;

  /// Set by RnsService, which owns the callsign→key map, so a `t:identity`
  /// heard on any bearer lands in the same place a key learned from an
  /// announce does. Same reasoning as [XprsArchive.keyResolver]: this file
  /// stays free of the node.
  static void Function(String callsign, String pubkeyHex)? get onIdentity =>
      _onIdentity;
  static set onIdentity(void Function(String callsign, String pubkeyHex)? f) {
    // A new receiver has been told nothing yet.
    _onIdentity = f;
    _bound.clear();
  }

  static void Function(String callsign, String pubkeyHex)? _onIdentity;

  /// A station heard DIRECTLY (no `via:`), on a bearer a radio person would
  /// recognise. Set by MeshService to the release-on-hearing trigger of
  /// section 12.8.1 -- the receiver throttles and checks for held mail; this
  /// funnel only reports the fact.
  ///
  /// `viaApi` says the hearing came through the station's HTTP API (a
  /// browser on the web chat page, bearer `lan`): the receiver reports the
  /// hearing to its archivers like any other, and re-airs nothing, because
  /// a browser is delivered to through the page and hears no LAN datagram.
  static void Function(String callsign, String bearer, {bool viaApi})?
      onDirectHeard;

  /// A `t:message` for a THIRD party, off the Reticulum lane -- somebody is
  /// handing this station mail to hold (12.7) or to move along (12.8.1).
  /// Set by MeshService to the custody park + forwarder.
  static void Function(String wire, String target)? onCarry;

  /// A message for another network arrived, on whatever lane: the gateway
  /// that writes it out takes it when its `relay:` names this station, and
  /// returns true (XPRS.md 9.11.5). It checks the signature itself, and
  /// takes a mail once however many copies come. Set by a host that runs one.
  static bool Function(XprsPacket p)? onGatewayOut;

  /// A verified `t:receipt … s:ack` heard on any bearer. Set by MeshService to
  /// the custody release.
  ///
  /// Every carrier holding the named message discards its copy — that is what
  /// drains a chain of custodians instead of delivering the same message five
  /// times (§12.8.1). It fires for a receipt addressed to ANYONE, not only to
  /// us: overhearing somebody else's acknowledgement is precisely how a
  /// third-party copy gets released, and §13.3 says so — "a station that
  /// overhears a receipt for a message it is carrying discards its copy, which
  /// is why a receipt is worth repeating even after the sender has seen it".
  static void Function(XprsPacket p)? onReceipt;

  /// A `t:message` addressed to us, on any bearer. Set by MeshService to the
  /// courier's delivery entry point, which verifies, unseals and hands it to
  /// the ordinary inbox. Injected the same way as [onIdentity] so this file
  /// stays free of the mesh.
  static void Function(XprsPacket p, String bearer)? onDeliver;

  /// Every packet that came through the door, on either lane, after our own
  /// echo is dropped: how XprsCatchup counts the page it asked for (a replay
  /// is the original packets, whoever wrote them and whether or not this
  /// station keeps them). Must stay cheap: it runs per packet.
  static void Function(XprsPacket p)? onHeardAny;

  /// Packets refused off the Reticulum lane for want of a declaration —
  /// the observable that says the admission rule is alive.
  static int refusedRns = 0;
  static int _lastRefuseLogMs = 0;

  /// The person, with any device suffix removed: `X1ABCD-1` -> `X1ABCD`
  /// (spec section 3.1). One definition, shared, so the person/device
  /// split cannot drift between the archive, the ingest and the server.
  /// Compose and air the `t:pong` for a heard `t:ping`.
  ///
  /// [bearer] is the lane it arrived on, and the answer prefers it: §12.0's
  /// freshest possible evidence of a working path back is the packet that just
  /// came over it. The publisher falls back to the fan-out when that bearer
  /// cannot carry the reply.
  static void _answerPing(XprsPacket p,
      {required String self, required String bearer}) {
    final from = (p['f'] ?? '').trim().toUpperCase();
    if (from.isEmpty || _base(from) == self) return;
    final n = DateTime.now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    var pong = XprsPacket.of({
      't': 'pong',
      'f': self,
      'd': from,
      'ts': '${n.year}-${two(n.month)}-${two(n.day)}_'
          '${two(n.hour)}:${two(n.minute)}:${two(n.second)}',
      'r': xprsIdentifier(p),
    });
    final d = xprsProfileScalar();
    if (d != null) pong = xprsSign(pong, d);
    if (!pong.fits) return;
    pongsSent++;
    onAnswerPing?.call(pong.encode(), bearer);
  }

  /// Air a composed `t:pong`. Wired by the owner to the publisher, so the
  /// funnel does not reach into a transport itself.
  static void Function(String wire, String bearer)? onAnswerPing;

  /// Reachability tests answered, for the diagnostics.
  static int pongsSent = 0;

  static String _base(String c) => NostrCrypto.bareCallsign(c);

  /// A station saying who owns it (XPRS.md 11.9), on any lane. Verified, and
  /// only when the statement would change what [XprsOwnedStations] holds:
  /// every station answers `q:policy` to anybody, and a phone that verified
  /// each of those answers would pay a curve operation for other people's
  /// business (performance.md 8.15).
  static void _noteOwner(XprsPacket p, String from, String selfBase) {
    // An owned station saying whether it is carried (14.3): a set lookup.
    if (p.has('site')) {
      XprsOwnedStations.instance.noteSite(_base(from), p['site'] ?? '');
    }
    if (!XprsOwnedStations.isOwnerStatement(p)) return;
    final owner = p['owner'] ?? '';
    final st = _base(from);
    if (xprsKindOf(st) != XprsKind.station ||
        !XprsOwnedStations.instance.concerns(st, owner, selfBase)) {
      return;
    }
    if (!p.has('sig') ||
        xprsVerify(p, XprsArchive.instance.keyResolver?.call(st)) !=
            XprsSigState.verified) {
      return;
    }
    XprsOwnedStations.instance.learn(st, owner, selfBase);
    LogService.instance.add('XPRS: $st says its owners are $owner');
  }

  /// Is [d] addressed to this station, under any name it answers to?
  ///
  /// [self] is the name we AIR; [aliases] are the ones we no longer air but
  /// still answer to, which today means the callsign our key derives after an
  /// operator has set their licensed one (XPRS.md 6.4.1). We wear one name on
  /// the air and answer to both, so a 1:1 already addressed to the old one is
  /// not lost for the sake of tidiness.
  static bool _addressesUs(String? d, String self, Set<String> aliases) {
    final to = _base((d ?? '').trim()).toUpperCase();
    if (to.isEmpty) return false;
    return to == _base(self.trim()).toUpperCase() || aliases.contains(to);
  }

  /// The archive's name for how a packet arrived. A custody session and the
  /// overheard mesh both run over a BLE link — physically local, so they
  /// belong in the spool even though the monitor's sighting ring (rightly)
  /// refuses 'custody' as a bearer a person watches.
  static String _archiveBearer(String bearer) =>
      (bearer == 'mesh' || bearer == 'custody') ? 'ble' : bearer;

  /// Presence: true of a packet that says somebody is there and nothing else.
  ///
  /// These repeat forever by design -- that is what makes them presence -- so
  /// on a pocket device they are the whole storage cost and none of the value.
  /// They still reach XprsMonitor, which is what the graph, the Traffic screen
  /// and the station list read, so nothing on screen depends on spooling them.
  /// Chatter: traffic a station may reasonably decline to spool for strangers.
  ///
  /// **`identity` is deliberately NOT in this set.** It used to be, which meant
  /// a station that was not an always-on archiver and had not opted into keeping
  /// chatter stored no key bindings at all — and a key binding is not chatter,
  /// it is the thing that makes every other packet from that station checkable.
  /// Without it this station cannot verify a signature (§9.1 leaves it
  /// `unverified`), cannot seal a private message to them (§9.2), cannot trust
  /// a receipt from them (§13.7.1 — measured on the bench as fifteen
  /// unverifiable receipts on a phone holding zero identities), and has nothing
  /// for `rebindFromArchive` to replay at startup, so the half-hour hole of
  /// §18.1 reopens on every restart.
  ///
  /// §18.1 says why the announcement is repeated at all: "a receiver that has
  /// never heard the announcement cannot check a signature or issue a
  /// challenge". Discarding it is discarding the reason it was sent.
  ///
  /// It is also cheap, and bounded — see `XprsArchive._collapseIdentities`.
  /// A packet meant for anybody rather than for one station: a status, a
  /// reaction, or a message with no `d:`. What a public archiver keeps off the
  /// internet without needing a declaration (12.9).
  static bool _isPublication(XprsPacket p) =>
      p.type == 'status' ||
      p.type == 'reaction' ||
      (p.type == 'message' && (p['d'] ?? '').trim().isEmpty);

  /// Whether this packet is worth the write.
  ///
  /// The responder already answers a `cmd:history` from XprsArchive.kXprsTalk
  /// when the asker names no `kind:` -- so without this the archive was
  /// storing, pruning and paying for rows the station had already decided it
  /// would never serve.
  /// What this station keeps and for whom, as one immutable snapshot.
  ///
  /// Read here rather than from the preference store because this is the
  /// hottest path in the app (docs/performance.md 4.2): the old code asked
  /// PreferencesService up to four times per packet. Every writer calls
  /// [reloadPolicy]; nothing else may reach for a preference in this file.
  static XprsArchivePolicy policy = const XprsArchivePolicy();

  /// What this station keeps from afar and from whom (xprs_mesh_policy.dart),
  /// as one immutable snapshot the host replaces when the administrator's
  /// settings change. The default keeps everything, as before.
  static XprsMeshPolicy mesh = const XprsMeshPolicy(
      reachAlerts: XprsReach.global, reachPosts: XprsReach.global);
  static int meshDropped = 0;

  /// The verdict for the digipeater and the history server: may [p], heard
  /// on [bearer], go on from here?
  static bool meshAdmits(XprsPacket p, String bearer) =>
      xprsMeshAdmits(p,
          bearer: _archiveBearer(bearer),
          policy: mesh,
          self: XprsArchive.instance.selfCallsign,
          askedFor: askedFor?.call(p) ?? false) ==
      XprsMeshVerdict.keep;

  static void reloadPolicy() {
    final p = PreferencesService.instanceSync;
    if (p == null) return;
    policy = XprsArchivePolicy(
      public: p.xprsPublicArchiver,
      alwaysOn: p.xprsAlwaysOn,
      keepFollowed: p.xprsKeepFollowed,
      keepChatter: p.xprsKeepChatter,
      // The room catch-up and keeping the rooms are one decision: a device
      // that polls archivers for the rooms' conversation keeps the answer.
      followRooms: p.xprsCatchup,
      followedKinds: {...p.xprsFollowedKinds, ...kXprsCoreFollowedKinds},
    );
    // The archive caps a stranger's presence of a followed kind to its
    // newest (XprsArchive._capKindPresence).
    XprsArchive.instance.followedKinds = policy.followedKinds;
  }

  /// [wapp] starts (or stops) following packet type [kind]: its undirected
  /// publications are kept whoever sent them, heard here or replayed by an
  /// archiver, and the catch-up asks archivers for what is new of it
  /// (XprsCatchup). Per wapp; the archive reads the union. False for a word
  /// that is not a packet type.
  static bool followKind(String wapp, String kind, bool on) {
    final k = kind.trim().toLowerCase();
    final prefs = PreferencesService.instanceSync;
    if (prefs == null || wapp.isEmpty || !RegExp(r'^[a-z]{1,16}$').hasMatch(k)) {
      return false;
    }
    final all = prefs.xprsFollowedKindsByWapp;
    final mine = {...?all[wapp]};
    if (on ? !mine.add(k) : !mine.remove(k)) return true; // nothing changed
    if (mine.isEmpty) {
      all.remove(wapp);
    } else {
      all[wapp] = mine.toList()..sort();
    }
    prefs.xprsFollowedKindsByWapp = all;
    reloadPolicy();
    LogService.instance.add('XPRS: $wapp ${on ? 'follows' : 'no longer follows'} '
        't:$k (kept from anyone, asked of archivers)');
    return true;
  }

  /// An undirected packet of a type this station follows.
  static bool _followedKind(XprsPacket p) =>
      (policy.followedKinds.contains(p.type) &&
          (p['d'] ?? '').trim().isEmpty) ||
      xprsIsArchiverObservation(p);

  /// A room's talk heard within its scope (9.11.1): an undirected message, a
  /// status or a reaction whose `scope:` admits the bearer it arrived on. A
  /// status is "published, kept, and read later" by whoever was away (16):
  /// left out of here, a phone showed one only when its page was open at the
  /// moment it was heard, and lacked 33 of the 34 its archive had
  /// (TANK2, 2026-12-25). The same
  /// reach test the archive applies on read (XprsArchive._reachOf), so a row
  /// is kept exactly when a room would show it.
  static bool _isRoomTalk(XprsPacket p, String bearer) {
    if (p.type != 'reaction' && p.type != 'message' && p.type != 'status') {
      return false;
    }
    final d = (p['d'] ?? '').trim().toUpperCase();
    // An open group this station follows is a room too (7.3): anyone may
    // post to it, and what is said there is what the person joined for.
    if (d.isNotEmpty) return XprsArchive.instance.followedGroups.contains(d);
    return xprsReachAdmits(xprsScopeReach(p), xprsBearerReach(bearer));
  }

  /// A listed moderator's removal in the public rooms (10.10.3): the archive
  /// drops what it names, and the act itself is kept as the room's talk is,
  /// so the stations that ask this one for the room are handed it too.
  static bool _publicAct(XprsPacket p) {
    if (p.type != 'moderate' || !XprsPublicModerators.shaped(p)) return false;
    if (!XprsPublicModerators.instance
        .offer(p, outOfReach: XprsArchive.instance.publicOutOfReach)) {
      return false;
    }
    XprsArchive.instance.purgePublic(p['r']!.trim().toLowerCase());
    return true;
  }

  /// An act of an open group's record (10.10.4): a removal, an appointment,
  /// a dismissal. Kept with the group's talk when this station follows the
  /// group, so the stations that ask it for the group are handed the acts
  /// too. What the act changes is the record's to say (XprsOpenGroupMods).
  static bool _openGroupAct(XprsPacket p) {
    if (p.type != 'moderate') return false;
    final g = XprsOpenGroupMods.groupOf(p);
    if (g == null) return false;
    XprsOpenGroupMods.instance.offer(p);
    return XprsArchive.instance.followedGroups.contains(g);
  }

  /// Whose traffic this is: ours, somebody we follow, or a stranger.
  ///
  /// One set lookup. The followed set is base callsigns, rebuilt by
  /// RnsService when the follow list changes — never derived per packet, which
  /// would mean a bech32 encode in the receive funnel.
  static Tier _tierOf(String fromBase, bool forUs) {
    if (forUs) return Tier.self;
    return XprsArchive.instance.followed.contains(fromBase)
        ? Tier.followed
        : Tier.stranger;
  }

  /// Is this a row the station ASKED an archiver for (XprsFetch)? A
  /// stranger's public words are dropped on a pocket phone (12: silence is
  /// not consent), and a fetched conversation is the one case where the
  /// operator did consent: they opened it. Such a row is shelved as followed.
  /// One predicate call per packet, and it is a map check unless a fetch is
  /// open (performance.md 4.2).
  static bool Function(XprsPacket p)? askedFor;

  /// Group acts this station, as one of a group's chosen archivers, would
  /// not record (XPRS.md 10.6.1).
  static int witnessRefused = 0;

  /// A group act of our own, coming back: the roster takes it like anyone
  /// else's (`offer` verifies it and knows one it has). An echo it already
  /// holds; but a member whose copy was lost (a reinstall, a new device of
  /// theirs) gets its own acceptance back only this way, from the group's
  /// archive. Dropped as an echo, Embaixada asked its member to join again
  /// (2026-12-22).
  static void _ownAct(XprsPacket p, String carrier) {
    if (p.type == 'moderate') XprsGroups.instance.offer(p, carrier: carrier);
  }

  static Tier _shelfFor(String fromBase, bool forUs, XprsPacket p,
      {bool served = false}) {
    final t = _tierOf(fromBase, forUs);
    if (t == Tier.stranger && (askedFor?.call(p) ?? false)) {
      return Tier.followed;
    }
    // Mail of a visitor this station serves through its page (12.7: the
    // station is their mailbox): held protected, never evicted as a
    // stranger's, because the page is the only lane that delivers it.
    if (t == Tier.stranger && served) return Tier.followed;
    return t;
  }

  /// Is this directed packet a served visitor's mail -- to or from a
  /// callsign this station is the mailbox of (XprsArchive.servesVisitor)?
  /// Two set lookups, and only for a packet that carries `d:`.
  static bool _servedMail(XprsPacket p, String fromBase) {
    final to = _base(p['d'] ?? '');
    if (to.isEmpty) return false;
    final a = XprsArchive.instance;
    return a.servesVisitor(to) || a.servesVisitor(fromBase);
  }

  /// Followed by callsign rather than by key (a device): one set lookup, the
  /// set pushed by RnsService like [XprsArchive.followed].
  static bool _followedStation(String fromBase) =>
      XprsArchive.instance.followedStations.contains(fromBase);

  /// A packet heard over the air or over a local link. The complete receive
  /// surface calls this: BLE 0x41, BLE 0x58, and the courier's session lane.
  ///
  /// [viaApi]: the packet was handed in by the station's HTTP API (the web
  /// chat page), on bearer `lan`. An INTERNAL flag, never on the wire: the
  /// visitor is heard like anybody (monitor, gossip, `hears:`), and is
  /// delivered to through the page rather than by a re-air. [localLink]
  /// then says whether the browser is on the station's own network, which
  /// is what makes the hearing radio truth for the durable gossip layer
  /// (12.9.4): a visitor from across the internet writes the live layer only.
  static void heard(
    XprsPacket p, {
    required String bearer,
    required String selfCallsign,
    Set<String> selfAliases = const {},
    int rssi = 0,
    bool viaApi = false,
    bool? localLink,
    String peer = '',
  }) {
    DiagLaps.begin();
    final firstHand = XprsMonitor.instance.offer(
      p,
      bearer: bearer,
      selfCallsign: selfCallsign,
      rssi: rssi,
      viaApi: viaApi,
      localLink: localLink,
      peer: peer,
    );

    // Exact-callsign skip, NOT base: our own echo is noise, but another of
    // our devices (X1SELF-2, section 3.1) is a station whose traffic — and
    // whose cmd:history asks — are as real as anyone's.
    final self = selfCallsign.trim().toUpperCase();
    final from = (p['f'] ?? '').trim().toUpperCase();
    // Before the echo check: a history page carries our OWN old messages too
    // (the asker's mail both ways), and a page of nothing but those must
    // still count as a page.
    DiagLaps.lap('monitor');
    dispatchHeard(p);
    if (from.isEmpty) return;
    if (from == self) {
      _ownAct(p, _base(peer));
      // Our echo, or what another device of ours said (XprsOwnDevices).
      XprsOwnDevices.instance
          .heard(p, bearer: bearer, answerOn: _archiveBearer(bearer));
      return;
    }

    DiagLaps.lap('heardListeners');
    // Somebody on another mesh, written by the gateway that carried them
    // (3.2): a record with no key, until a person says the node is theirs
    // (6.3.3).
    final net = xprsNetworkOf(from);
    if (net != null) {
      // Once a node per ten minutes, not once a packet: a busy Meshtastic
      // channel is many packets from few nodes (performance.md 8.13).
      final nowF = DateTime.now().millisecondsSinceEpoch;
      final last = _foreignNoted[from];
      if (last == null || nowF - last >= 10 * 60 * 1000) {
        if (last == null && _foreignNoted.length >= 256) {
          _foreignNoted.remove(_foreignNoted.keys.first);
        }
        _foreignNoted[from] = nowF;
        final via = (p['via'] ?? '').split(',').last.trim();
        XprsPeople.instance.note(
            XprsPeople.unclaimed(net, from), net, from,
            evidence: XprsIdEvidence.relayed, via: via);
      }
    }

    // A small binary chunked into t:file packets (§7.7.6) is reassembled here
    // and, when whole and verified, handed to the media store. Safe for every
    // packet: a non-file or non-chunk is ignored. A chunk is nobody's history:
    // it ends here, in the assembler, and is not filed.
    DiagLaps.lap('foreign');
    XprsInlineAsm.instance.feed(p);
    if (xprsIsInlineChunk(p)) return;

    // Mail for another network that names this station as its gateway. This
    // was asked on the internet lane only: a phone in the same building,
    // heard over the LAN before its route to us was up, waited for its next
    // start with a mail this station had in hand (2026-12-23).
    if (onGatewayOut != null &&
        p.type == 'message' &&
        xprsKindOf(p['d'] ?? '') == XprsKind.foreign) {
      try {
        onGatewayOut!(p);
      } catch (e) {
        LogService.instance.add('XPRS: gateway out failed: $e');
      }
    }

    DiagLaps.lap('inline+gatewayOut');
    // A mailbox declaration heard on the street counts exactly like one that
    // arrived over a hub: the author is saying where their mail may rest.
    if (p.type == 'mailbox') XprsArchive.instance.recordMailboxDecl(p);

    // The temperature around us (15.3). Here and not on the Reticulum lane:
    // this door is the radio and the local links, which is what "around us"
    // means. Two lookups for an observation that carries no reading.
    if (p.type == 'observation') XprsClimate.instance.heard(p, from: from);

    // ── Gossip feeds (12.9.4) + the 12.8.1 release trigger ──────────────
    // Cheap checks first (performance.md 4.2): everything below is a map
    // lookup or an indexed upsert; the one curve operation is gated on a
    // hears: list actually being present AND the signer's key being known.
    final gb = _archiveBearer(bearer);
    // Our own radio is its own witness, and only a packet that reached us
    // first-hand is evidence of that. A copy that came through somebody else
    // -- relayed, or replayed from an archive, marked or (older builds) not
    // -- says nothing about whether WE can hear its author, so the gossip's
    // direct sighting takes the monitor's first-hand verdict: no `via:`, a
    // fresh `ts:`, and on the LAN the author's own address.
    DiagLaps.lap('mailbox+climate');
    if (firstHand) {
      XprsGossip.instance.noteDirect(from, self,
          bearer: gb, shortRange: viaApi ? localLink : null);
    }
    // The 12.8.1 release trigger keeps its own gate, `via:` alone: a
    // recipient whose clock is off by more than ten minutes, or whose LAN
    // address has not beaconed yet, must still get the mail held for it
    // (docs/store-and-forward.md 5.5). A stale replay that sets it off only
    // costs a throttled re-air.
    if (!p.has('via')) {
      try {
        onDirectHeard?.call(from, gb, viaApi: viaApi);
      } catch (e) {
        LogService.instance.add('XPRS: direct-heard hook failed: $e');
      }
    }

    DiagLaps.lap('directHeard');
    // Another archiver's directory announcement (12.9): a `t:service` with
    // `file:<ref>.xdir` from an archiver this station leans on. Two string
    // checks when it is not one.
    if (p.type == 'service') XprsDirectoryConsumer.instance.offer(p);

    // `hears:` is NOT behind that gate, and putting it there was the reason a
    // station could never see more than one hop of its own mesh.
    //
    // 12.9.4 admits "a verified observation whose `link:` names a short-range
    // bearer" -- it says nothing about how the packet reached the reader,
    // because it does not need to. The claim is the OBSERVER's, the signature
    // is what makes it theirs, and a relay cannot alter either: section 9.1
    // computes `sig:` with `via:` removed, so a relayed observation carries
    // exactly the assertion its author signed.
    //
    // Measured on the bench before this changed: the desktop knew
    // "X3GSLC hears X1VCVM" -- the T-Deck publishes that straight onto the
    // LAN -- but never "X1VCVM hears X3GSLC", because the phone is
    // Bluetooth-only and its own observation could only ever arrive relayed.
    // One direction of an asymmetric pair (10.6.5), thrown away at the door,
    // and with it every route TOWARD the phone.
    //
    // Every wall of 12.9.4 stands: the per-signer quota below, verified-only,
    // and L2 still written only when `link:` names a short-range bearer.
    if (p.type == 'observation' &&
        p.has('hears') &&
        XprsGossip.instance.wouldAcceptHears(from)) {
      final hears = (p['hears'] ?? '')
          .split(',')
          .map((c) => c.trim().toUpperCase())
          .where((c) => c.isNotEmpty)
          .toList();
      if (hears.isNotEmpty) {
        // The verify is the expensive step (a curve op, on this isolate)
        // and wouldAcceptHears above has already said the quota will admit
        // the claim — so it runs at most once per signer per quota window,
        // not once per beacon (performance.md 4.2).
        final verified =
            p.has('sig') &&
            xprsVerify(p, XprsArchive.instance.keyResolver?.call(from)) ==
                XprsSigState.verified;
        XprsGossip.instance.noteHears(
          from,
          hears,
          link: p['link'] ?? gb,
          verified: verified,
        );
      }
    }

    // `t:identity` (section 9.3) is a station publishing the key its callsign
    // signs with, and it is the only way to LEARN that binding off the air.
    // Without it every signature from a station we have never met stays
    // `unverified` — not because it is bad, but because nothing here could
    // check it.
    //
    // A station asking to be claimed carries its key too (XPRS.md 11.9), and
    // it may be the first thing a freshly flashed station ever says: binding
    // it here is what lets that very packet read as verified to whoever is
    // about to claim the station, and lets the next result from it verify.
    // So does a station's first answer under a key it has just made (11.10),
    // which a phone that missed the rest must be able to believe on its own.
    // Both only when the callsign derives from the key they bring: anything
    // else is a key offered for somebody else's name.
    if (p.type == 'identity') {
      _bindIdentity(from, p);
      // A group's founding or its admin's identity (XPRS.md 10.1).
      if (from.startsWith('X5')) {
        XprsGroups.instance.offerIdentity(p, carrier: peer);
      }
      // The decoration (6.3.2): a name, a picture, a line. Checked against the
      // key just bound or already held; the bytes are fetched on a budget.
      XprsProfiles.instance.offer(from, p);
    } else if (((p.type == 'request' && p['q'] == 'owner') ||
            p.type == 'result') &&
        p.has('k') &&
        _derivesFrom(from, p['k']!)) {
      _bindIdentity(from, p);
      // Whoever claims this station seals its WiFi password to that key
      // (11.10), and hal_encrypt runs where the wapp runs, on the UI
      // isolate. The shared secret is a pure-Dart curve multiplication:
      // work it out on a worker now, once per key, so the seal is a cache
      // hit when the owner gets to it (docs/performance.md 8.1).
      if (p.type == 'request') _primeSeal(p['k']!);
    }

    // An act of authority in a closed group (section 26.3). One packet type
    // carries every one of them, and XprsGroups replays the record.
    //
    // It goes HERE, in the funnel, for the reason everything else does: this
    // is the one place every bearer reaches, so a group's roster is the same
    // whether the act arrived over BLE, LAN, or a custody session. Cheap --
    // the act is stored and the replay is redone only when one arrives, never
    // per message (docs/performance.md 8.7).
    DiagLaps.lap('hears+identity');
    _noteOwner(p, from, _base(selfCallsign));
    // Addressed to a bot this install runs (XPRS.md 3.3): gated and handed
    // to it. One prefix test for anything else.
    final forBot = XprsBots.instance.offer(p, bearer: _archiveBearer(bearer));
    // And to whoever is logged in on the terminal of this station, when it is
    // theirs to read. Nothing at all while nobody is.
    XprsPersons.instance.offer(p, bearer: _archiveBearer(bearer));

    DiagLaps.lap('owner+bots+persons');
    if (p.type == 'moderate') {
      // One of the group's chosen archivers records only what extends its
      // chain (XPRS.md 10.6.1); anything else is not kept, nor served.
      if (XprsGroups.instance.refusesAsWitness(p)) {
        witnessRefused++;
        return;
      }
      XprsGroups.instance.offer(p, carrier: peer);
    }
    final publicAct = _publicAct(p) || _openGroupAct(p);
    // 12.9.8: what an always-on archiver takes first-hand, the others get.
    XprsArchiverPush.instance.offer(p, bearer: bearer);
    triplicateOffer(p); // 12.9.9: the other archives of its people
    if (p.type == 'file') XprsFileIndex.instance.offer(p);

    DiagLaps.lap('push+triplicate+fileindex');
    // The preference governs the ARCHIVER — other people's traffic. A packet
    // addressed to us is our own mail and is kept either way.
    final forUs =
        _addressesUs(p['d'], selfCallsign, selfAliases) ||
            // A group act is addressed to the GROUP, so the test above says no
            // to every one of them and, with the archiver off, the record of a
            // group we belong to was dropped as somebody else's chatter. 26.4
            // replays a roster from those packets and nothing else: keep none
            // and the station forgets every group it is in on restart.
            XprsGroups.instance.concernsUs(p, _base(selfCallsign));
    // The administrator's reach for this kind, and the mesh of record
    // (xprs_mesh_policy.dart): a record from further than the station keeps,
    // or from a stranger's station in named mode, is read and goes no further.
    final meshVerdict = xprsMeshAdmits(p,
        bearer: _archiveBearer(bearer),
        policy: mesh,
        self: _base(selfCallsign),
        askedFor: askedFor?.call(p) ?? false);
    if (meshVerdict == XprsMeshVerdict.drop) meshDropped++;
    // A served visitor's mail (12.7): to or from a callsign this station is
    // the mailbox of. Shelved protected below, whatever the stranger quota.
    final served = !forUs &&
        (_servedMail(p, _base(from)) ||
            XprsArchiverAccess.instance
                .protects(_base(from), _base(p['d'] ?? '')));
    final shelf = meshVerdict == XprsMeshVerdict.drop
        ? null
        : xprsAdmitTier(
      tier: _shelfFor(_base(from), forUs, p, served: served),
      type: p.type,
      publication: _isPublication(p),
      declared: served, // otherwise the declaration rule is the internet lane's
      internet: false,
      policy: policy,
      addressedToUs: forUs,
      followedStation: _followedStation(_base(from)),
      room: _isRoomTalk(p, _archiveBearer(bearer)) || publicAct,
      followedKind: _followedKind(p),
      admitted: XprsArchiverAccess.instance
          .admitsTraffic(_base(from), _base(p['d'] ?? '')),
    );
    if (shelf != null) {
      // `admit` only QUEUES. Whoever needs to know a row exists listens to
      // `XprsArchive.onStored`, which fires from the flush for rows the
      // transaction actually wrote — a forged packet is dropped there, and a
      // watermark advanced here would have stepped straight over it.
      XprsArchive.instance
          .admit(p, bearer: _archiveBearer(bearer), rssi: rssi, tier: shelf);
    }
    DiagLaps.lap('admit');
    // A message referencing a file binds that file's audience (§11.2): if we
    // come to hold the picture, we serve it to exactly the people the message
    // reached. A `t:file r:` describing a preview's original binds the same.
    // OUTSIDE the archive gate above: an unbound hash is public by default,
    // so a closed-group post this station chose not to archive would have
    // left its picture open to anyone once fetched. Binding is one indexed
    // write and is about audience, not about keeping the words.
    if (_describesFile(p)) {
      _noteFile(p, selfCallsign);
      // AND FETCH IT, HERE, IF THE BEARER ALLOWS.
      //
      // The reference travels as a field now (§7.7.7), so nothing in the text
      // triggers a fetch any more — and every trigger there ever was lived in
      // a widget or a wapp bridge, which meant a picture arrived only if
      // somebody happened to be looking at that conversation. Wanting it is
      // the core's, at the one door every bearer reaches; WHETHER to fetch is
      // MediaFetch.decide's, which is where the rule about a shared radio is
      // written down. `want` is idempotent per hash and returns at once for a
      // file already held, so a message heard twice costs one lookup.
      if (forUs) _fetchOnSight(p);
    }

    DiagLaps.lap('file');
    // ANSWER A REACHABILITY TEST, ON WHATEVER BEARER IT ARRIVED ON.
    //
    // §7's `t:ping` / `t:pong` is a core type and the core already answered it
    // — inside xprs_tcp.dart, on the TCP socket, and nowhere else. So a ping
    // heard over BLE, LAN or Reticulum went unanswered, and the chat wapp grew
    // a `?PING`/`?PONG` dialect of its own, in the compact frame, with its own
    // TTL forwarding, to ask the question the core would not answer. Answering
    // here — in the one funnel every bearer reaches — is what makes that
    // dialect redundant rather than merely unwanted.
    //
    // `r:` names the ping's §5 identifier, so the asker can tell its answers
    // apart without a nonce of anybody's invention. Signed, like anything else
    // that speaks as this station.
    if (p.type == 'ping') {
      final to = _base(p['d'] ?? '');
      final self = _base(selfCallsign);
      // Undirected is a question to the room; directed to somebody else is
      // not ours to answer. Directed to a name we no longer air but still
      // answer to IS ours, and the pong goes out under the name we do air.
      if (self.isNotEmpty &&
          (to.isEmpty || _addressesUs(p['d'], selfCallsign, selfAliases))) {
        _answerPing(p, self: self, bearer: _archiveBearer(bearer));
      }
      return;
    }

    // And DELIVER it. Knowing a message is ours and only filing it is what
    // made a station's history replay invisible: the archive took it and
    // nothing else ever looked. This is the bearer-agnostic place for that —
    // every surface reaches this funnel, so BLE 0x58, BLE 0x41, LAN UDP and
    // TCP are all covered by one call instead of a tap per transport.
    //
    // Cheap checks first: this runs for every inbound packet, and the
    // verification behind it is a curve operation (docs/performance.md 4.2).
    //
    // `forUs` is NOT the question here. It answers "do we keep this", and it
    // says yes to a closed group's traffic on purpose (concernsUs, above) so a
    // group we belong to has a record. Reusing it as the DELIVERY gate made
    // "keep it" and "show it to a person" one decision, and every group post
    // arrived as private correspondence from whoever sent it -- the courier
    // below keys the thread on the SENDER, because by then `d:` is gone.
    // `xprsRendersToPerson` asks the whole question: a message, addressed to a
    // person.
    if (forUs && onDeliver != null && xprsRendersToPerson(p)) {
      // Which of our names this person wrote to: the reply goes back under
      // it (XprsSelf), however the active callsign changes meanwhile.
      XprsSelf.instance.noteInbound(from, p['d']);
      try {
        onDeliver!(p, _archiveBearer(bearer));
      } catch (e) {
        LogService.instance.add('XPRS: delivery failed: $e');
      }
    }

    DiagLaps.lap('deliver');
    // …and CARRY it when it is somebody else's mail.
    //
    // This is the other half of what the funnel owes, and it was missing on
    // every bearer but one. `onCarry` was called from `XprsIngest.reticulum`
    // and nowhere else, so a station carried mail that arrived over the
    // internet and carried nothing at all that arrived over a radio — while
    // `mesh_service` asserted the opposite in a comment, pointing at a BLE tap
    // that is wired to subtype 0x41 only. XPRS airs on 0x58, so third-party
    // mail heard on the XPRS lane was neither parked nor forwarded, and
    // nothing anywhere said so: custody is invisible when it does not happen,
    // because nothing is refused.
    //
    // Only a 1:1 to a station is custody material — a group is an address
    // several stations read (6.3) and is aired, not couriered.
    //
    // ANY mail, by the rule the Reticulum lane and the mailbox already apply
    // (12.8.3 step 2): the receipt that ends a sleeping sender's retry ladder,
    // the `t:file` describing a picture, a group act. This lane carried only
    // `t:message`, so a receipt heard on Bluetooth from a station whose sender
    // is three networks away was dropped by the one station placed to carry
    // it. `worthKeeping` is the mailbox's own carve-out: no command but the
    // two asks still worth asking late (11.4), no live transfer negotiation.
    if (!forUs &&
        !forBot &&
        onCarry != null &&
        xprsIsMail(p) &&
        XprsMailbox.worthKeeping(p)) {
      final target = (p['d'] ?? '').trim();
      if (xprsAddressesStation(target)) {
        try {
          onCarry!(p.encode(), target.toUpperCase());
        } catch (e) {
          LogService.instance.add('XPRS: carry failed: $e');
        }
      }
    }

    DiagLaps.lap('carry');
    try {
      onCommand?.call(
        p,
        selfBase: _base(selfCallsign),
        bearer: _archiveBearer(bearer),
      );
    } catch (e) {
      LogService.instance.add('XPRS: command handling failed: $e');
    }

    if (p.type == 'result') {
      try {
        dispatchResult(p);
      } catch (e) {
        LogService.instance.add('XPRS: result handling failed: $e');
      }
    }

    // A station saying it KEEPS a message of ours (12.7.1): a signed
    // observation, `s:held r:<id>`, addressed to the author. Believed only
    // when it verifies and comes from a station; recorded for the Info page
    // of that message and told to whoever draws it.
    if (p.type == 'observation' && (p['s'] ?? '') == 'held') {
      try {
        noteHeld(p);
      } catch (e) {
        LogService.instance.add('XPRS: held notice handling failed: $e');
      }
    }

    // A receipt releases held mail — ours and other people's. Deliberately not
    // gated on `forUs`: §13.3 has a carrier discard its copy on OVERHEARING the
    // acknowledgement, which is the only way a chain of custodians drains.
    if (p.type == 'receipt') {
      try {
        onReceipt?.call(p);
      } catch (e) {
        LogService.instance.add('XPRS: receipt handling failed: $e');
      }
    }
  }

  /// How many stations said they keep a message of ours (for the status).
  static int heldNotices = 0;

  /// Take a station's word that it keeps message `r:` of ours. Returns
  /// whether it was recorded.
  static bool noteHeld(XprsPacket p) {
    final id = (p['r'] ?? '').trim().toLowerCase();
    final st = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    final to = NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase();
    if (id.length != 6 || st.isEmpty || !xprsAddressesStation(st)) return false;
    if (!XprsSelf.instance.isMine(to)) return false;
    if (!p.has('sig') ||
        xprsVerify(p, XprsArchive.instance.keyResolver?.call(st)) !=
            XprsSigState.verified) {
      return false;
    }
    if (!XprsOutbox.instance.noteKept(id, st, XprsOutbox.keptHeld)) return false;
    heldNotices++;
    LogService.instance.add('XPRS: $st keeps $id for its reader (12.7.1)');
    return true;
  }

  /// Identity packets verified in the current minute, and when that started.
  /// Verification is a curve operation and this runs on the receive path, so a
  /// station cannot be made to spend the afternoon checking invented callsigns.
  static int _idChecks = 0;
  static int _idWindowMs = 0;
  static const int _idChecksPerMinute = 20;

  /// Record a `k:npub…` against the callsign that signed for it.
  ///
  /// **Verified against the key it carries**, which is the whole point: a
  /// station saying "this is my key" must prove it holds that key, and it can,
  /// because the packet is signed with it. An unsigned or badly signed identity
  /// binds nothing.
  ///
  /// That still does not prove the CALLSIGN is theirs — nothing on an open
  /// bearer can — so the binding is [first-wins]: a later packet naming the
  /// same callsign with a different key is ignored. Overwriting would let
  /// anyone re-point a callsign by shouting last, and since the archive DROPS
  /// packets whose signature fails against the key it holds, that is enough to
  /// make a station's genuine traffic look forged and be thrown away.
  /// Re-bind every `t:identity` the archive already holds.
  ///
  /// The key bindings live in memory, and a `t:identity` is re-announced only
  /// every thirty minutes (18.1). So a station that restarts has no key for
  /// anybody until the next round of announcements -- and could not seal a
  /// private message (9.2), verify a signature, or check a nickname for up to
  /// half an hour, having heard and STORED the very packet that says so.
  ///
  /// The stored packets are signed, so replaying them through the same binding
  /// path costs nothing in trust: [_bindIdentity] verifies each one against the
  /// key it carries exactly as it did when the packet arrived off the air, and
  /// first-wins still applies. No airtime is spent.
  static int rebindFromArchive({int limit = 200}) {
    var n = 0;
    try {
      for (final r in _identityRowsOldestFirst(limit)) {
        if (_rebindRow(r)) n++;
      }
    } catch (e) {
      LogService.instance.add('XPRS: could not re-bind identities — $e');
    }
    if (n > 0) {
      LogService.instance.add(
        'XPRS: re-bound $n stored identity announcement(s)',
      );
    }
    return n;
  }

  /// The same replay, a slice at a time. Each re-bind checks a signature in
  /// Dart (about 50 ms on the C61), and 78 of them in one go froze the whole
  /// app for nearly four seconds at every launch, a touch in that window
  /// raising "XPRS isn't responding". The work is the same; between items the
  /// event loop gets the isolate back, so the UI answers while it runs
  /// (architecture.md 2: nothing heavy on the UI isolate).
  ///
  /// Each batch's signatures are checked on the crypto worker first
  /// ([xprsWarmVerdict]), so the re-bind's own check is a lookup: sliced
  /// alone, the checks still kept the main isolate 45 to 55% busy for four
  /// seconds of every start on TANK2, the seconds the launcher appears in
  /// (2026-12-13, performance.md 8.41).
  static Future<int> rebindFromArchiveSliced(
      {int limit = 200, int sliceMs = 10, int batch = 64}) async {
    var n = 0;
    try {
      final slice = Stopwatch()..start();
      final rows = _identityRowsOldestFirst(limit);
      for (var i = 0; i < rows.length; i += batch) {
        final part = rows.skip(i).take(batch).toList();
        await Future.wait([for (final r in part) ?_warmRow(r)]);
        for (final r in part) {
          if (_rebindRow(r)) n++;
          if (slice.elapsedMilliseconds >= sliceMs) {
            await Future<void>.delayed(Duration.zero);
            slice.reset();
          }
        }
      }
    } catch (e) {
      LogService.instance.add('XPRS: could not re-bind identities — $e');
    }
    if (n > 0) {
      LogService.instance.add(
        'XPRS: re-bound $n stored identity announcement(s)',
      );
    }
    return n;
  }

  /// Oldest first, so first-wins reproduces the order the packets actually
  /// arrived in rather than inverting it.
  static List<Map<String, dynamic>> _identityRowsOldestFirst(int limit) =>
      XprsArchive.instance
          .query(types: const ['identity'], limit: limit)
          .reversed
          .toList();

  /// The signature check [_rebindRow] would make, started on the crypto
  /// worker; null when there is none to make (not an identity, bound
  /// already, its verdict known).
  static Future<void>? _warmRow(Map<String, dynamic> r) {
    final wire = r['wire'];
    if (wire is! String) return null;
    final p = XprsPacket.parse(wire);
    if (p == null || p.type != 'identity') return null;
    final from = p['f'], npub = p['k'];
    if (from == null || npub == null || !npub.startsWith('npub1')) return null;
    if (_bound.contains('$from|$npub')) return null;
    try {
      final hex = NostrCrypto.decodeNpub(npub);
      if (hex.length != 64) return null;
      final pub = Uint8List.fromList(HEX.decode(hex));
      if (xprsVerdictKnown(p, pub)) return null;
      return xprsWarmVerdict(p, pub);
    } catch (_) {
      return null;
    }
  }

  static bool _rebindRow(Map<String, dynamic> r) {
    final wire = r['wire'];
    if (wire is! String) return false;
    final p = XprsPacket.parse(wire);
    if (p == null || p.type != 'identity') return false;
    final from = p['f'];
    if (from == null || from.isEmpty) return false;
    // The rate limiter below guards the AIR, where identities arrive from
    // strangers; this replay is our own disk and is bounded by `limit`.
    _idChecks = 0;
    _idWindowMs = DateTime.now().millisecondsSinceEpoch;
    _bindIdentity(from, p);
    return true;
  }

  // A station asking to be claimed says so every 30 s or so, with the same
  // callsign and key each time: the derivation (a bech32 decode and a hash)
  // is asked once per pair and remembered, the answer "no" included
  // (docs/performance.md 3.2 and 4.2).
  static final Map<String, bool> _derived = {};

  static bool _derivesFrom(String callsign, String npub) {
    final key = '$callsign|$npub';
    final known = _derived[key];
    if (known != null) return known;
    bool ok;
    try {
      ok = npub.startsWith('npub1') &&
          NostrCrypto.callsignMatchesKey(callsign, NostrCrypto.decodeNpub(npub));
    } catch (_) {
      ok = false;
    }
    if (_derived.length >= 64) _derived.remove(_derived.keys.first);
    _derived[key] = ok;
    return ok;
  }

  static final Set<String> _sealPrimed = {};

  static void _primeSeal(String npub) {
    if (_sealPrimed.contains(npub)) return;
    final d = xprsProfileScalar();
    if (d == null) return;
    final Uint8List pub;
    try {
      pub = Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(npub)));
    } catch (_) {
      return;
    }
    if (pub.length != 32) return;
    if (_sealPrimed.length >= 64) _sealPrimed.remove(_sealPrimed.first);
    _sealPrimed.add(npub);
    if (XprsCrypto.hasShared(d, pub)) return;
    unawaited(BackgroundService.runOffThread(
            () async => XprsCrypto.ecdhShared(d, pub))
        .then((key) {
      if (key != null) XprsCrypto.primeShared(d, pub, key);
    }).catchError((Object _) {}));
  }

  // Pairs already verified and handed on. A station repeats the same
  // binding for as long as it runs (an unowned one every 30 s, 11.9), and the
  // check is a curve operation on this isolate: the second time it is a set
  // lookup (docs/performance.md 8.12, cache the read that does not change).
  static final Set<String> _bound = {};

  /// When each node of another mesh was last filed in the people record.
  static final Map<String, int> _foreignNoted = {};

  /// Claims to an issued callsign refused because another key holds it.
  static int impostorClaims = 0;
  static int _lastImpostorLogMs = 0;

  /// A signed `lx:` on an identity says where to write to its author; a
  /// group's says where its admin is (XprsGroupAct.ownLx). Set by RnsService,
  /// which keeps those pairings.
  static void Function(XprsPacket p)? onSignedLx;

  static void _bindIdentity(String callsign, XprsPacket p) {
    try {
      _bindIdentityKey(callsign, p);
    } finally {
      // After the key is bound, so the signature can be checked; and on
      // every identity, not only the first, so a new address is learned.
      if (p.has('lx')) onSignedLx?.call(p);
    }
  }

  static void _bindIdentityKey(String callsign, XprsPacket p) {
    // A group has no key (XPRS.md 10.1): its identity names the founder's or
    // an admin's, which is never the group's own.
    if (callsign.startsWith('X5')) return;
    final hook = onIdentity;
    final npub = p['k'];
    if (hook == null || npub == null || !npub.startsWith('npub1')) return;
    final pair = '$callsign|$npub';
    if (_bound.contains(pair)) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _idWindowMs > 60000) {
      _idWindowMs = now;
      _idChecks = 0;
    }
    if (++_idChecks > _idChecksPerMinute) return;

    try {
      final hex = NostrCrypto.decodeNpub(npub);
      if (hex.length != 64) return;
      final pub = Uint8List.fromList(HEX.decode(hex));
      if (xprsVerify(p, pub) != XprsSigState.verified) {
        LogService.instance.add(
          'XPRS: identity from $callsign does not sign for its own key',
        );
        return;
      }
      // Every callsign with a key is held by lease (6.4.2): the key hub1
      // names, or the first this station heard claim it, holds it for a
      // year after it was last heard. Another key claiming it meanwhile is
      // an impostor: not bound, and its packets under that callsign do not
      // verify (the archive drops them as forged).
      if (XprsPeople.instance.claimCallsign(npub, callsign) ==
          XprsClaim.refused) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastImpostorLogMs > 60000) {
          _lastImpostorLogMs = now;
          LogService.instance.add('XPRS: $callsign is held by another key; '
              'a second key claiming it is not believed (6.4.2)');
        }
        impostorClaims++;
        return;
      }
      hook(callsign, hex);
      // The person, and this callsign as one of theirs: derived when the
      // key's own arithmetic gives it (3), signed when it is an issued one
      // the key bound (6.4.2). What was learned of the callsign before its
      // key was known becomes the person's.
      XprsPeople.instance.claim(
          npub, XprsPeople.callType(callsign), callsign,
          evidence: NostrCrypto.callsignMatchesKey(callsign, hex)
              ? XprsIdEvidence.derived
              : XprsIdEvidence.signed);
      // A decoration that arrived before this key could not be checked then.
      XprsProfiles.instance.keyLearned(callsign);
      // And a group act it signed before we held its key (26.3.1: a member's
      // acceptance is signed by the member).
      XprsGroups.instance.keyLearned(callsign);
      // And a sealed message from them that arrived before their key.
      onKeyLearned?.call(callsign);
      if (_bound.length >= 256) _bound.remove(_bound.first);
      _bound.add(pair);
    } catch (_) {
      // A malformed npub is a malformed field, and section 4 says skip it.
    }
  }

  /// One of OUR wires, at the moment it was put on a bearer — or attempted and
  /// carried by none, in which case [bearer] is `none`. Archived with `own=1`
  /// so a `cmd:history` asked of the author can replay the author, which is
  /// the whole reason a station keeps its own log (section 12.5).
  ///
  /// **This is the single recorder for outbound traffic, and it is not
  /// optional.** It ignores the public-archiver switch on purpose: that
  /// preference governs whether this station indexes OTHER people's traffic,
  /// where the storage cost and the choice actually live. Switching the
  /// archiver off must not stop a station keeping its own log.
  ///
  /// Every transmit primitive calls this. A new bearer that does not is a
  /// bearer whose traffic silently leaves no trace.
  static void own(String wire, {required String bearer}) {
    final p = XprsPacket.parse(wire);
    if (p == null) return;
    // Our own log stays complete for everything a `cmd:history` asked of US
    // could replay -- section 12.5, and the reason this ignores the archiver
    // preference. Our own PRESENCE is the exception: nobody has ever asked a
    // phone to replay its own beacons, and on the bench they were 139 of the
    // newest 200 rows in this device's archive.
    // Remember a 1:1 we sent, so a `t:receipt r:<id>` naming it has something
    // to advance. Keyed on the §5 identifier, so the copy that went out over
    // Reticulum and the copy that went out over BLE are one row.
    if (p.type == 'message' && xprsAddressesStation(p['d'] ?? '')) {
      XprsOutbox.instance
          .noteSent(xprsIdentifier(p), (p['d'] ?? '').trim().toUpperCase());
    }
    // Whom we named as our archives counts here as at any other station: this
    // device is one of them, and keeps in step with the others (12.9.9).
    if (p.type == 'mailbox') XprsArchive.instance.recordMailboxDecl(p);
    // Our own, always — except our own beacons, which are chatter whoever
    // sent them and were 139 of the newest 200 rows on the bench.
    final shelf = xprsAdmitTier(
      tier: Tier.self,
      type: p.type,
      publication: _isPublication(p),
      declared: false,
      internet: false,
      policy: policy,
    );
    if (shelf == null) return;
    XprsArchive.instance
        .admit(p, bearer: _archiveBearer(bearer), own: true, tier: shelf);
    // Our own message binds the audience of any file it carries, so we serve
    // our own shared pictures to the same people we sent them to (§11.2).
    if (_describesFile(p)) {
      XprsFileAcl.instance
          .bindFromMessage(p, selfCallsign: XprsArchive.instance.selfCallsign);
      MediaRefIndex.instance.note(p, msgId: xprsIdentifier(p));
    }
  }

  /// Ask the core for the bytes a heard packet referenced, on sight.
  ///
  /// Only for a message addressed to us or to a group we are in: an archiver
  /// indexing the world's traffic must not fetch the world's files. The lane
  /// (and whether there is one at all) is [MediaFetch.decide]'s answer, from
  /// the size the sender announced and what actually reaches the sender.
  static void _fetchOnSight(XprsPacket p) {
    if (p.type != 'message') return;
    final field = (p['file'] ?? '').trim();
    final ref = MediaRef.parse(field.isEmpty ? '' : 'file:$field') ??
        // An older sender left the token in the caption.
        (MediaRef.findAll(p['m'] ?? '').isEmpty
            ? null
            : MediaRef.findAll(p['m'] ?? '').first);
    if (ref == null) return;
    final from = (p['f'] ?? '').trim().toUpperCase();
    // An e-mail: its writer is an address, which holds no files here, and
    // whether it is fetched unasked is the mail reader's (XprsEmailReader).
    if (xprsIsEmailDest(p['f'] ?? '')) return;
    unawaited(MediaFetch.instance
        .want(ref, from: from.isEmpty ? null : from)
        .catchError((_) => false));
  }

  /// A packet that says something about a file's audience or description: a
  /// message (its `file:` field, or a token in its caption), or a `t:file`
  /// carrying `r:` — the companion that names a preview's original. A chunk
  /// of the packet lane is neither.
  /// A packet that describes a file binds its audience (11.2) and says its
  /// size, name and original (7.7.1, 7.7.7). The same on every lane.
  static void _noteFile(XprsPacket p, String selfCallsign) {
    XprsFileAcl.instance.bindFromMessage(p, selfCallsign: selfCallsign);
    MediaRefIndex.instance.note(p, msgId: xprsIdentifier(p));
    // One of the sender's archivers copies a public attachment from the
    // others (archiver.md, "Attachments of public messages"): the message,
    // a status picture, or a preview's original (`t:file r:`).
    XprsAttachmentCopy.instance.onMessage(p);
  }

  static bool _describesFile(XprsPacket p) =>
      p.type == 'message' ||
      // A status with a picture (7.7.7, section 27): public by having no `d:`,
      // and its size is what a screen showing it decides with.
      (p.type == 'status' && p.has('file')) ||
      (p.type == 'file' && p.has('r') && !xprsIsInlineChunk(p));

  /// An XPRS datagram off the Reticulum 'xprs' tag. Never shown as a sighting
  /// (the monitor's no-internet invariant is structural, and this lane does
  /// not call it), and archived only under the declaration rule above.
  ///
  /// [bearer] is where the datagram actually travelled, which the Reticulum
  /// node knows from the interface it arrived on: a phone on the same LAN, a
  /// board over Bluetooth or LoRa, or `rns` when it genuinely came off a hub.
  /// It is the ARCHIVE label only -- what a person is shown about a message.
  /// Every policy below still asks the Reticulum lane's questions (declaration
  /// gate, `link:`-decides gossip, the command lane's reply route), because
  /// this lane's rules are about how the packet was HANDED OVER, not about
  /// which radio carried it.
  static void reticulum(
    String from,
    Uint8List payload, {
    String bearer = 'rns',
  }) {
    final p = XprsPacket.parse(utf8.decode(payload, allowMalformed: true));
    if (p == null) return;
    final self = _base(
      XprsArchive.instance.selfCallsign.isEmpty
          ? ''
          : XprsArchive.instance.selfCallsign,
    );
    final fromC = _base(p['f'] ?? '');
    dispatchHeard(p); // before the echo check, as on the radio lane
    if (fromC.isEmpty) return;
    XprsKnock.instance.arrived(p, from); // an ask for a station on our socket
    if (self.isNotEmpty && fromC == self) {
      _ownAct(p, from);
      // Our echo, or another device of ours depositing (XprsOwnDevices).
      XprsOwnDevices.instance.heard(p, bearer: bearer, answerOn: 'rns');
      return;
    }
    // A station reached us over Reticulum: on the list, under that name and
    // no other (the air is [heard]'s, and stays so).
    // Only when it came from that station, now: a packet somebody else
    // relayed (`via:`) or replayed from an archive (an old `ts:`) says what
    // its author does, not that its author is in reach.
    final sentTs = xprsParseTs(p['ts']);
    // And only when it spoke to us or is its own beacon: a station on an
    // older build relays other people's packets unmarked, so a publication
    // or somebody else's mail arriving here says nothing of where its
    // author is. (Whether a wire to it can leave is the transport's to
    // say, by the route it holds: RnsService.reachableByCallsign.)
    final saidTo = _base(p['d'] ?? '');
    final firstHand = (p['via'] ?? '').trim().isEmpty &&
        sentTs != null &&
        (DateTime.now().millisecondsSinceEpoch - sentTs).abs() <=
            10 * 60 * 1000 &&
        (p.type == 'observation' ||
            (saidTo.isNotEmpty &&
                (saidTo == self || DeviceIdentity.instance.isDevice(saidTo))));
    XprsMonitor.instance.noteRemote(fromC, saying: p, present: firstHand);
    // Inline-file chunks cross the internet the same way (§7.7.6, §12.12.1's
    // directed lane): reassemble and store when whole, and file none of them.
    XprsInlineAsm.instance.feed(p);
    if (xprsIsInlineChunk(p)) return;
    // What a message says of a file, on this lane as on the air: its
    // audience and its size and name (both lanes are one funnel).
    if (_describesFile(p)) _noteFile(p, self);

    // The hub lane serves too (docs/XPRS.md 12.0: the archiver role does not
    // change with the bearer). Commands and results route to the same hooks
    // every radio feeds -- until they did, a cmd:history that crossed the
    // internet was at best archived and never answered, and the server's
    // "refuse rns" counter guarded a path nothing reached. The DECLARATION
    // gate below is deliberately untouched: it governs what this station
    // spools off the internet, not what it will say.
    if (self.isNotEmpty) {
      // A `t:request` (`q:mail`, `q:pos`, `q:identity`) is a question for
      // this station as much as a `t:command` is; the handler sorts them.
      if (p.type == 'command' || p.type == 'request') {
        try {
          // [bearer] stays the Reticulum lane (the answer goes back the way
          // the command came); [arrived] is where it really travelled, for
          // the one rule that is about distance: an unowned station is
          // claimed only by somebody next to it (XprsDeviceAdmin). A phone
          // on the server's own WiFi reaches it over Reticulum's LAN
          // interface, and its claim was dropped as if from another town.
          onCommand?.call(p, selfBase: self, bearer: 'rns', arrived: bearer);
        } catch (e) {
          LogService.instance.add('XPRS: rns command handling failed: $e');
        }
      } else if (p.type == 'result') {
        try {
          dispatchResult(p);
        } catch (e) {
          LogService.instance.add('XPRS: rns result handling failed: $e');
        }
      }
    }

    // `t:identity` binds callsign to key (9.3), and it is a publication a
    // gateway passes verbatim (12.1). Without this the internet lane could
    // never verify anything: a mailbox declaration arriving over the hubs
    // was refused for want of a key that had also arrived over the hubs --
    // two strangers meeting on the internet could not bootstrap at all.
    if (p.type == 'identity') {
      _bindIdentity(fromC, p);
      if (fromC.startsWith('X5')) {
        XprsGroups.instance.offerIdentity(p, carrier: from);
      }
      XprsProfiles.instance.offer(fromC, p);
    }

    // An archiver's directory announcement reaches us over the hubs too
    // (12.9: the announcement is one of the four things that cross).
    if (p.type == 'service') XprsDirectoryConsumer.instance.offer(p);

    // A GROUP ACT OFF THE INTERNET LANE. The radio lane feeds every
    // `t:moderate` to the roster ("it goes HERE, in the funnel, the one place
    // every bearer reaches"); this lane archived it and never did, so a grant
    // that arrived ONLY over Reticulum -- the only lane a phone on cellular
    // has -- left the live roster untouched and the invitee was never offered
    // anything until a restart replayed the archive. Same call, same place:
    // `offer` verifies the signature itself (26.8: a newcomer trusts the
    // carrier for nothing), so it needs no declaration from anyone.
    _noteOwner(p, fromC, self);
    final forBot = XprsBots.instance.offer(p, bearer: 'rns');
    XprsPersons.instance.offer(p, bearer: 'rns');

    if (p.type == 'moderate') {
      if (XprsGroups.instance.refusesAsWitness(p)) {
        witnessRefused++;
        return;
      }
      XprsGroups.instance.offer(p, carrier: from);
    }
    final publicAct = _publicAct(p) || _openGroupAct(p);
    XprsArchiverPush.instance.offer(p, bearer: 'rns');
    triplicateOffer(p); // 12.9.9: the other archives of its people
    if (p.type == 'file') XprsFileIndex.instance.offer(p);

    // A RECEIPT OFF THE INTERNET LANE. This branch did not exist, so a
    // `t:receipt` arriving over Reticulum released nothing and was not even
    // counted -- and Reticulum is exactly the lane a receipt takes for a
    // message that was delivered over it. The custody a receipt is supposed
    // to end therefore stayed parked whenever the two stations were talking
    // over the internet rather than over a radio.
    //
    // Same hook the radio lane uses, and ungated on "addressed to us" for the
    // same reason: §13.3 has a carrier discard its copy on OVERHEARING an
    // acknowledgement, which is how a chain of custodians drains instead of
    // delivering the same message five times.
    if (p.type == 'receipt') {
      try {
        onReceipt?.call(p);
      } catch (e) {
        LogService.instance.add('XPRS: receipt handling failed (rns): $e');
      }
      // A RECEIPT IS ALSO MAIL. It releases whatever we were holding, and then
      // it still has to reach the sender — who is, in the case an archiver
      // exists for at all, the station that went to sleep. Returning here left
      // the sender's own copy retrying for ever and their screen showing a
      // message that never got its tick, because the one packet that would
      // have settled it was dropped by the station best placed to hold it.
      final relayTo = _base(p['d'] ?? '');
      if (relayTo.isNotEmpty && relayTo != self && xprsIsMail(p)) {
        try {
          onCarry?.call(p.encode(), relayTo);
        } catch (e) {
          LogService.instance.add('XPRS: receipt carry failed (rns): $e');
        }
      }
      return;
    }

    // Gossip off the internet lane (12.9.4): a replayed observation arriving
    // over the hubs is exactly the "asker verifies and caches into its own
    // L3" step — the answer to an always-on archiver ask lands HERE, not on any
    // radio, and without this feed the ask was paid for and the answer
    // discarded. noteHears' walls hold unchanged: an unverified claim feeds
    // nothing, and L2 stays radio-truth-only because the packet's own
    // `link:` decides — this lane's fallback is 'rns', which is not a
    // short-range bearer, so an internet arrival with no radio claim can
    // never write the durable layer.
    if (p.type == 'observation' &&
        p.has('hears') &&
        XprsGossip.instance.wouldAcceptHears(fromC)) {
      final hears = (p['hears'] ?? '')
          .split(',')
          .map((c) => c.trim().toUpperCase())
          .where((c) => c.isNotEmpty)
          .toList();
      if (hears.isNotEmpty) {
        // Quota peek first, verify second — same order as the radio lane,
        // same reason (performance.md 4.2).
        final verified =
            p.has('sig') &&
            xprsVerify(p, XprsArchive.instance.keyResolver?.call(fromC)) ==
                XprsSigState.verified;
        XprsGossip.instance.noteHears(
          fromC,
          hears,
          link: p['link'] ?? 'rns',
          verified: verified,
        );
      }
    }

    if (p.type == 'mailbox') {
      // Acting on it requires a verified signature (13.12); recordMailboxDecl
      // enforces that. A declaration naming us is itself worth keeping.
      if (XprsArchive.instance.recordMailboxDecl(p)) {
        final shelf = xprsAdmitTier(
          tier: _tierOf(_base(p['f'] ?? ''), false),
          type: p.type,
          publication: true, // a declaration is said to everybody
          declared: true,
          internet: true,
          policy: policy,
          admitted: XprsArchiverAccess.instance.admits(p['f'] ?? ''),
        );
        if (shelf != null) {
          XprsArchive.instance.admit(p, bearer: bearer, tier: shelf);
        }
      }
      return;
    }
    final toC = _base(p['d'] ?? '');

    // Addressed to us: our own mail, kept with no declaration from anyone and
    // regardless of the archiver preference. The declaration rule below exists
    // to stop this station spooling the whole Reticulum lane on other
    // people's behalf; it was never meant to refuse our own post.
    //
    // A closed group we belong to counts as ours for exactly the same reason,
    // and by the same test the air lane uses. Without this a group post that
    // arrived ONLY over Reticulum fell past here to the declaration rule and,
    // with the archiver preference off, was dropped -- so the room would have
    // gone quiet for anybody not also in LAN or BLE range. It survived on the
    // bench only because the LAN copy arrived too.
    if (XprsArchive.instance.addressesUs(p['d']) ||
        XprsGroups.instance.concernsUs(p, self)) {
      XprsArchive.instance.admit(p, bearer: bearer);
      // AND DELIVER IT. This lane archived a message addressed to us and
      // stopped, because `onDeliver` was wired on the radio lane and had no
      // counterpart here at all -- so a 1:1 that arrived over Reticulum was
      // filed in the spool and never reached a person, with no log line and
      // no counter to say so. The bearer a message came in on is not
      // supposed to decide whether it is shown; that is the whole point of
      // one funnel, and this branch was the proof it was not one.
      //
      // Same gate as the radio lane, deliberately: `xprsRendersToPerson`
      // asks the whole question -- a message, addressed to a person -- so a
      // group post that `concernsUs` keeps is still archived and NOT
      // delivered as private correspondence.
      if (onDeliver != null && xprsRendersToPerson(p)) {
        try {
          onDeliver!(p, bearer);
        } catch (e) {
          LogService.instance.add('XPRS: delivery failed (rns): $e');
        }
      }
      return;
    }

    // Mail for another network that names this station in `relay:`: this
    // station is its gateway (XPRS.md 9.11.5, an e-mail address), and writes
    // it out instead of carrying it. The gateway says whether it took it.
    if (onGatewayOut != null &&
        p.type == 'message' &&
        xprsKindOf(p['d'] ?? '') == XprsKind.foreign) {
      try {
        if (onGatewayOut!(p)) return;
      } catch (e) {
        LogService.instance.add('XPRS: gateway out failed: $e');
      }
    }

    // Mail for a third party: the custody question, not the archive one.
    // The park-or-not decision (budgets, quotas, 31.3) belongs to the
    // receiver; this lane only reports that mail arrived seeking a holder.
    //
    // A group is not mail: it has no mailbox to carry toward, and
    // `docs/store-and-forward.md` is explicit that groups are never carried.
    // ANY mail, not only a chat message. The core carries packets on a
    // person's behalf and does not read them (docs/architecture.md 3): the
    // description of a shared picture, the ask for its bytes, a group act and
    // — above all — the RECEIPT that tells a sleeping sender their message
    // arrived are every bit as lost as a `t:message` when nobody holds them.
    // An e-mail notice is not carried: it is kept here, where the devices of
    // the person ask for it (architecture.md 4, "E-mail is asked for"),
    // protected, because this gateway is the only place it is.
    if (xprsOnlyForWhoAsks(p)) {
      if (bearer == 'email') {
        XprsArchive.instance.admit(p, bearer: bearer, tier: Tier.followed);
        return;
      }
    } else if (xprsIsMail(p) && toC != self && !forBot) {
      try {
        onCarry?.call(p.encode(), toC);
      } catch (e) {
        LogService.instance.add('XPRS: rns carry hook failed: $e');
      }
    }

    // THE ADMISSION RULE, the same one the radio lanes use
    // (xprs_archive_policy.dart). What is particular to the internet is the
    // DECLARATION: a hub replays the world at us, and a station does not spool
    // the world on other people's behalf. So a stranger's mail is kept only
    // when one end of it declared this station its mailbox (13.12), while a
    // publication — a status (27), the reaction that judges it (6.5), or a
    // `t:message` with no `d:`, which is the broadcast chat every station is
    // meant to read — is kept because it was written for everybody.
    //
    // Presence off this lane is the always-on archiver's stock in trade
    // (12.9.4): a `cmd:history kind:observation` replay may only re-air
    // original packets, so a station that discarded them answers every such
    // ask with a 404 by construction.
    final shelf = xprsAdmitTier(
      // A served visitor's mail is shelved protected here as on the radio
      // lane (12.7): the page is the only lane that delivers it.
      tier: _shelfFor(fromC, false, p,
          served: _servedMail(p, fromC) ||
              XprsArchiverAccess.instance.protects(fromC, toC)),
      type: p.type,
      publication: _isPublication(p),
      declared: XprsArchive.instance.hasActiveDecl(fromC) ||
          (toC.isNotEmpty && XprsArchive.instance.hasActiveDecl(toC)),
      internet: true,
      policy: policy,
      followedStation: _followedStation(fromC),
      room: _isRoomTalk(p, 'rns') || publicAct,
      followedKind: _followedKind(p),
      admitted: XprsArchiverAccess.instance.admitsTraffic(fromC, toC),
    );
    if (shelf == null) {
      // A receipt, a ping or a result was never going to be written down by
      // anybody (`kXprsNeverArchived`), so counting it as traffic this station
      // REFUSED reads as a policy problem when it is nothing of the sort --
      // the phone's log said "nothing here keeps X16JK8's traffic" about a
      // read receipt, on a station that was keeping everything else it sent.
      if (kXprsNeverArchived.contains(p.type)) return;
      refusedRns++;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastRefuseLogMs > 60000) {
        _lastRefuseLogMs = now;
        LogService.instance.add(
          'XPRS archive: rns refused (nothing here keeps $fromC\'s traffic — '
          '$refusedRns refused so far)',
        );
      }
      return;
    }
    // Same rule as the radio lanes: the watermark moves from
    // `XprsArchive.onStored`, once the row exists.
    XprsArchive.instance.admit(p, bearer: bearer, tier: shelf);
  }
}
