/// Publishing an XPRS packet on every bearer this device has.
///
/// The one place that answers "which transports, right now" — a wapp hands the
/// core CONTENT (`hal_xprs_status`) and this service decides where it travels
/// (docs/architecture.md rule 1: transports are core; a wapp never chooses a
/// radio). Today that is BLE5 extended advertising and a Reticulum broadcast;
/// LoRa holds a visible slot that activates the day the radio exists.
///
/// `scope:` (docs/XPRS.md section 13.11) gates reach: a `local` packet stays
/// on the short-range bearers, a country scope is not gatewayed by a node
/// that cannot place itself, and the default — global — goes everywhere
/// active, which is xprs's stated behaviour.
///
/// Long content splits into section 6.6 parts (at most nine, split only at
/// spaces, same `ts:` throughout) and the signature covers the REASSEMBLED
/// packet, riding the last part (sections 9.1.1 and 25.5). No profile key →
/// transmit unsigned, which the spec permits and the log states.
library;

import 'xprs_group_act.dart' show xprsGroupName;
import 'xprs_group_deposit.dart';
import 'xprs_hub_ask.dart';
import '../bridges/xprs_networks.dart';
import '../people/xprs_people.dart';
import '../../profile/iwi_profile.dart';
import 'xprs_archivers_known.dart';
import 'xprs_self.dart';
import 'dart:async';
import 'dart:convert';

import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import '../mesh/mesh_custody.dart';
import '../mesh/mesh_service.dart';
import '../mesh/xblob_service.dart';
import '../mesh/mesh_store.dart';
import '../mesh/mesh_transfer_scheduler.dart';
import '../../connections/lora/lora_connection.dart';
import '../../profile/profile_service.dart';
import '../../profile/device_identity.dart';
import '../log_service.dart';
import '../media/media_fetch.dart';
import '../preferences_service.dart';
import '../power_state.dart';
import '../radio/radio_service.dart';
import '../reticulum/rns_service.dart';
import 'xprs_line.dart';
import 'xprs_tcp.dart';
import 'xprs_ingest.dart';
import 'xprs_lan.dart';
import 'xprs_airtime.dart';
import 'xprs_file_lift.dart';
import 'xprs_send.dart';
import 'xprs_archive.dart';
import 'xprs_callsign.dart';
import 'xprs_body.dart';
import 'xprs_id.dart';
import 'xprs_monitor.dart';
import 'xprs_same_station.dart';
import 'xprs_knock.dart';
import 'xprs_mailbox.dart';
import 'xprs_archiver_push.dart';
import 'xprs_packet.dart';
import 'xprs_parts.dart';
import 'xprs_canonical.dart';
import 'xprs_triplicate_io.dart';
import 'xprs_primary.dart';
import 'xprs_qos.dart';
import 'xprs_sealed_command.dart';
import 'xprs_sig.dart';
import 'xprs_catchup.dart';
import 'xprs_fetch.dart';
import 'xprs_gossip.dart';
import 'xprs_group_index.dart' show XprsGroupRanking, xprsIsOpenGroupName;
import 'xprs_groups.dart';
import 'xprs_presence.dart' show XprsKind, xprsKindOf, xprsNetworkOf;
import 'xprs_bots.dart';
import '../terminal/terminal_keys.dart';
import '../receive/packet_gateway.dart';
import 'xprs_vocab.dart';
import 'package:meta/meta.dart';
import 'package:xprs_core/src/platform/core_host.dart';

/// One way bytes can leave this device.
///
/// Deliberately tiny: the publisher asks two questions — are you on, and did
/// you take it — and applies the scope rules itself so every future bearer
/// (LoRa, a KISS TNC, WiFi Aware) inherits them by construction.
/// What a bearer did with one wire.
///
/// `sent` and `refused` are not the only two answers, and pretending they were
/// made the per-lane report untrustworthy. Measured on the bench: a directed
/// wire reported `reticulum: refused` and arrived at the far station over
/// Reticulum a moment later — because that bearer hands the packet to two lanes
/// and could only report one of them. A report that says "refused" about a
/// packet that arrived is worse than no report, since the whole point of it is
/// to answer "where did this actually go".
enum XprsSendResult {
  /// On the air, or acknowledged by the medium.
  sent,

  /// Handed to a lane that stores and forwards, whose answer comes later. Not
  /// a failure and not yet a delivery — the honest third answer.
  queued,

  /// The medium said no to this frame.
  refused,
}

/// The line lane (XPRS.md 13.4, 13.0.2): a DIRECTED wire to a station on an
/// open text socket — an archiver this station dialled, or a peer that
/// dialled it — goes down that socket, one packet per line. Nothing
/// undirected belongs here: a socket has one station on the other end, and
/// the fan-out asks every bearer, so an undirected wire is simply not ours.
class _LineBearer extends XprsBearer {
  @override
  String get name => 'line';
  @override
  String get archiveBearer => 'rns'; // the internet lane, as the spool names it
  @override
  bool get shortRange => false;
  @override
  Future<bool> get active async =>
      XprsLineLane.instance.anyConnected || XprsLinePeers.instance.any;
  @override
  Future<XprsSendResult> send(String wire,
      {required int part,
      String slot = 'status',
      Duration? ttl,
      bool datagram = false,
      bool verbatim = false}) async {
    final p = XprsPacket.parse(wire);
    final dest = p?['d']?.trim().toUpperCase() ?? '';
    if (dest.isEmpty) {
      // An undirected wire is for everybody and a socket is for one station
      // — except the two that make the socket WORK. The archiver puts a
      // station on its socket only once a signed line verifies against a
      // key it holds (XprsTcp), and a phone that met it only through this
      // socket had given it no key: `t:identity` is the key and `t:mailbox`
      // the declaration that admits our mail (12.9.5). Both go to every
      // archiver we dialled; `queued`, not `sent`, so the radios air them
      // too (a `sent` ends the fan-out).
      final type = p?.type ?? '';
      if (type != 'identity' && type != 'mailbox') {
        return XprsSendResult.refused;
      }
      var n = 0;
      for (final c in XprsLineLane.instance.clients) {
        if (c.connected && c.send(wire)) n++;
      }
      return n > 0 ? XprsSendResult.queued : XprsSendResult.refused;
    }
    if (XprsLineLane.instance.sendTo(dest, wire) ||
        XprsLinePeers.instance.sendTo(dest, wire)) {
      return XprsSendResult.sent;
    }
    // The answer to an ask an archive passed down its socket goes back up it
    // (XprsKnock): a phone on battery has no other way to a stranger.
    final by = XprsKnock.instance.backBy(p);
    if (by != null && XprsLineLane.instance.sendTo(by, wire)) {
      return XprsSendResult.sent;
    }
    return XprsSendResult.refused;
  }
}

abstract class XprsBearer {
  String get name;

  /// What the spool calls this bearer. Usually the same word; the two that
  /// differ do so because the archive names a medium (`ble`) where the
  /// publisher names a radio generation (`ble5`).
  String get archiveBearer => name;

  /// Whether this is a local-class bearer (XPRS.md 9.11: local names the
  /// short-range bearers, not a distance). The full class, local, regional
  /// or global, is [xprsBearerReach] of [name].
  bool get shortRange;

  Future<bool> get active;

  /// Transmit one wire. [part] distinguishes the parts of a split packet so
  /// an advert-style bearer can rotate them under distinct keys.
  ///
  /// [slot] names WHAT is being aired ('status', 'ask:X3WWAJ', 'identity').
  /// An advert-style bearer keys its rotation entry by it, and re-registering
  /// a key REPLACES that entry's payload — so everything sharing one slot
  /// clobbered everything else. A catch-up sweep asking N stations back to
  /// back put only the LAST ask on air, and a status the user had just
  /// published went with it.
  /// [ttl] is how long an advert-style bearer should keep the frame on air.
  /// Only such a bearer has any use for it -- a datagram is sent once and is
  /// gone -- so it is optional and each bearer falls back to its own default.
  /// It exists because a replayed history page is twelve frames paced 1.5 s
  /// apart: at the advertiser's 120 s default they would all still be on air
  /// long after the page ended, holding twelve rotation slots against
  /// everything else this station has to say.
  ///
  /// [datagram] asks for one packet and no bookkeeping: no link, no retry, no
  /// custody, no chat copy. For a wire that is one of many and is verified as
  /// a whole at the far end (a chunk of a small file, section 7.7.6), where
  /// the receiver reports what it lacks and the sender re-sends that. A bearer
  /// with only one way to send ignores it.
  ///
  /// [verbatim] says this station did not write the wire: a replay of
  /// somebody else's packet (a history page, 11.2.1). It never becomes our
  /// correspondence, so no bearer may hand it to the courier or to a deposit.
  Future<XprsSendResult> send(String wire,
      {required int part,
      String slot = 'status',
      Duration? ttl,
      bool datagram = false,
      bool verbatim = false});
}

class _Ble5Bearer implements XprsBearer {
  @override
  String get name => 'ble5';
  @override
  String get archiveBearer => 'ble';
  @override
  bool get shortRange => true;
  @override
  // Both halves matter: the controller must do extended advertising at all, and
  // the radio must be on this second. supported() alone is a capability probe
  // cached for the life of the process, so it kept reporting this bearer active
  // with Bluetooth switched off — every ask composed, signed and dropped.
  Future<bool> get active async =>
      await CoreHost.radio.supported() && await CoreHost.radio.adapterOn();
  @override
  Future<XprsSendResult> send(String wire,
          {required int part,
          String slot = 'status',
          Duration? ttl,
          bool datagram = false,
          bool verbatim = false}) async =>
      await CoreHost.radio.advertiseFrame(
        'xprs-$slot:$part',
        Ble5Subtype.xprs,
        Uint8List.fromList(utf8.encode(wire)),
        // Long enough to span a receiver's duty-cycled scan burst — the same
        // rationale hal_ble_advertise documents for its 120 s. A caller that
        // knows better (a paced replay) says so.
        ttl: ttl ?? const Duration(seconds: 120),
        // TRAFFIC, not presence. Everything on this path is a packet with
        // somewhere to be: a message, a receipt, a relayed copy. The advert
        // bus keeps a guaranteed share for the presence class (PRESENCE_EVERY
        // in Ble5.kt), and that share exists for THIS station's own beacon —
        // "I am here, and here is where to write to me". Lumping relayed
        // traffic in with it meant the beacon competed with every packet the
        // station forwarded for one slot in four, and lost.
        prio: true,
      )
          ? XprsSendResult.sent
          : XprsSendResult.refused;
}

/// A radio on USB (services/radio): what the operator says in the Regional room,
/// on a frequency, in the language of whoever is answered. Licensed spectrum, so
/// the rule of 6.4.1 in the fan-out stands before it.
class _RadioBearer implements XprsBearer {
  _RadioBearer(this.name);
  @override
  final String name;
  @override
  String get archiveBearer => name;
  @override
  bool get shortRange => false;
  @override
  Future<bool> get active async => RadioService.instance.canSend(name);
  @override
  Future<XprsSendResult> send(String wire,
          {required int part,
          String slot = 'status',
          Duration? ttl,
          bool datagram = false,
          bool verbatim = false}) async =>
      // Somebody else's packet is not the operator's to say (6.4.1).
      !verbatim && RadioService.instance.send(name, wire)
          ? XprsSendResult.queued
          : XprsSendResult.refused;
}

class _ReticulumBearer implements XprsBearer {
  @override
  String get name => 'reticulum';
  @override
  String get archiveBearer => 'rns';
  @override
  bool get shortRange => false;
  @override
  Future<bool> get active async => RnsService.instance.isUp;
  @override
  Future<XprsSendResult> send(String wire,
      {required int part,
      String slot = 'status',
      Duration? ttl,
      bool datagram = false,
      bool verbatim = false}) async {
    // A wire addressed to one station rides the LXMF lane when the network
    // can name that station. The distinction is not cosmetic: wappBroadcast
    // is an ANNOUNCE, and the public community hubs do not cross-forward
    // announces between their own clients -- measured on the bench, every
    // announce between two hub-connected instances arrived by the RNS LAN
    // interface and none by the hub. Links are what the hubs actually
    // forward, LXMF rides links, and it adds store-and-forward for a peer
    // that is away. So a cmd:history, its t:result, and any other d: wire
    // take the addressed lane, which is also section 12.0's path rule --
    // the most reliable path that reaches the asker. Undirected publications
    // keep the broadcast: whoever is in announce reach hears them.
    //
    // A GROUP is the exception, and it is why this branch is split. `d:` on a
    // closed group is the group (26.1), not somebody with a mailbox: sending
    // it down the addressed lane made a group post an ordinary LXMF chat
    // message to one peer, which the receiver filed as private correspondence
    // from whoever sent it. Measured on the bench -- three group posts sitting
    // in the 1:1 thread with their author.
    //
    // It goes to the MEMBERS instead, one addressed datagram each, and only on
    // the wapp lane (field 0xB0) which `_routeWappLxmf` diverts away from the
    // inbox -- so it cannot become correspondence however it arrives. Not
    // wappBroadcast: an announce is what the hubs do NOT cross-forward, per
    // the paragraph above, so broadcasting would cost groups the one Reticulum
    // lane that actually works between networks.
    final bytes = Uint8List.fromList(utf8.encode(wire));
    final p = XprsPacket.parse(wire);
    final dest = p?['d']?.trim().toUpperCase() ?? '';
    // A directed wire that reached this bearer was not taken by a socket or
    // a radio: on a phone on battery that means the hub, which a session
    // brings up for a while (RnsSession; a no-op for a station).
    //
    // Only MAIL is worth a hub. The first version asked for one on every
    // directed wire, and the catch-up asks every known archiver at least
    // every ten minutes, the hears report runs every five: the "hub on
    // request" was a hub always on, with a reconnect every ten minutes on
    // top (docs/performance.md 8.23). A message opens a session;
    // everything else rides a hub that is up anyway, a path the
    // local bearers hold, or waits — a catch-up ask is asked again on its
    // cadence, a deposit goes with the next session, and what is in a
    // pocket is not lost by not being asked for right now.
    //
    // And only OUR mail (2026-12-25). The sweep hands over other people's
    // held mail every minute, a hub teaches paths to everybody, a path makes
    // held mail look deliverable: a phone in a pocket kept its hub open for
    // ever with twenty strangers' letters (performance.md 8.54). Theirs
    // rides a hub that is up anyway, or waits for the charger.
    if (dest.isNotEmpty && p != null && !PowerState.instance.worksForOthers) {
      if (XprsPublisher.worthHub(p)) {
        // A receipt opens none, and a message to somebody near waits for
        // their confirmation first (XprsHubAsk).
        if (await XprsHubAsk.instance.own(p, wire, dest,
            open: RnsService.instance.connectedHubs.isNotEmpty ||
                RnsService.instance.reachableByCallsign(dest))) {
          return XprsSendResult.queued;
        }
      } else if (RnsService.instance.connectedHubs.isEmpty &&
          !RnsService.instance.reachableByCallsign(dest)) {
        return XprsSendResult.refused;
      }
    }
    // A group's own announcement (10.1) is undirected, so on this lane it is
    // an announce, and the hubs do not cross-forward those (above). Who needs
    // a group's name and picture is its members, and for a folder (10.2) the
    // members of the groups above it, whose tree shows it: they get it
    // addressed, the way a group post reaches them. The announce still goes
    // out below for whoever is in reach of it.
    if (dest.isEmpty && p != null && p.type == 'identity') {
      final g = (p['f'] ?? '').trim().toUpperCase();
      if (g.startsWith('X5')) {
        final tree = XprsGroups.instance.parents();
        unawaited(_sendToMembers(g, bytes, also: [
          for (var up = tree[g]; up != null; up = tree[up]) up,
        ]));
      }
    }
    if (dest.isNotEmpty && !xprsAddressesStation(dest)) {
      // A new act: the record is due at the archivers again, so one that
      // misses this packet is brought up to date on a later turn.
      if (p != null && p.type == 'moderate') {
        XprsGroupDeposit.instance.changed(dest);
      }
      return await _sendToMembers(dest, bytes,
          named: XprsPublisher.namedInAct(p));
    }
    // A station with no LXMF (an ESP32) is addressed on its xprs/wapp
    // destination, the one lane it reads (RnsService.wireToStation). With no
    // path yet the path is asked for and the broadcast below still goes.
    if (dest.isNotEmpty &&
        RnsService.instance.isWappStation(dest) &&
        await RnsService.instance.wireToStation(dest, bytes)) {
      return XprsSendResult.queued;
    }
    if (dest.isNotEmpty) {
      final hex = RnsService.instance.lxmfDestForCallsign(dest);
      if (hex.isNotEmpty && datagram) {
        // One packet, no bookkeeping (see XprsBearer.send). `queued` because
        // nothing acknowledges it; the receiver's map says what got there.
        return await RnsService.instance.sendDatagramTo(hex, bytes)
            ? XprsSendResult.queued
            : XprsSendResult.refused;
      }
      if (hex.isNotEmpty) {
        final lxmf = RnsService.instance
            .sendLxmf(
                destHex: hex, title: 'xprs', content: wire, arm: !verbatim)
            .catchError((_) => false);
        // With no hub in between the LXMF copy alone is enough: it is sent
        // again until the recipient proves it (LxmfRouter.onProved). The
        // second copy cost each end a key exchange and a signature for every
        // packet on the home network (performance.md 8.62).
        if (RnsService.instance.lxmfPathIsLocal(hex)) {
          return await lxmf ? XprsSendResult.sent : XprsSendResult.queued;
        }
        unawaited(lxmf);
        // Over a hub, both: belt and braces, because these two lanes fail
        // differently. The wapp datagram is cheap and usually right; LXMF
        // rides a LINK, and links are what the public hubs actually forward
        // between their own clients (12.12.1). Measured on the bench: two phones on different networks
        // exchanged LXMF happily while the datagram lane stayed silent, so a
        // cmd:history ask sent only on the datagram was never answered. Both
        // copies carry the same section 5 identifier and collapse on arrival.
        // `wappSendTo` true means delivered on a link. False does NOT mean
        // nothing went: the LXMF copy above is still in flight, and on the
        // bench it is the one that arrives when the datagram lane is silent.
        // So the answer is `queued` — handed to a store-and-forward lane whose
        // outcome is not known yet — rather than `refused`, which said a
        // packet had not gone while it was arriving.
        return await RnsService.instance.wappSendTo('xprs', hex, bytes)
            ? XprsSendResult.sent
            : XprsSendResult.queued;
      }
      // Addressed to a station this node cannot name: no announce from it
      // has ever been heard, so there is no destination to send to. It used
      // to fall through to the announce below and answer `sent`, which the
      // publisher took as done — the wire was filed as carried by `rns` and
      // reached nobody, since the hubs do not cross-forward announces
      // (above). `refused` is the truth, and it is what lets the fan-out,
      // the custody and the archiver deposit keep carrying it.
      return XprsSendResult.refused;
    }
    return await RnsService.instance.wappBroadcast('xprs', bytes)
        ? XprsSendResult.sent
        : XprsSendResult.refused;
  }

  /// One addressed datagram per member of [group] (26.8: a group's traffic
  /// travels by its members holding it, not by a directory) — and per person
  /// the act NAMES ([named]).
  ///
  /// A post goes to the people who actually belong: an `invited` callsign has
  /// been asked and has not answered (26.3.1), the group's own callsign is the
  /// admin in the roster and has no mailbox, and we do not post to ourselves.
  ///
  /// An ACT is different, and this used to get it wrong: a grant fanned out to
  /// the existing members only, so the one station that needed it — the person
  /// being invited, whose role is `invited` and therefore skipped above — never
  /// received their offer unless they happened to overhear the radio copy. On a
  /// shared LAN that looked like it worked; a phone on cellular could never be
  /// invited at all. 26.7: "Grants have to reach strangers for anyone to
  /// bootstrap." So the callsigns a `grant:`/`revoke:` names are addressed too.
  ///
  /// `refused` when nobody resolves, rather than a quiet success. The publish
  /// line then reads `reticulum:refused` and the radios still carry the post —
  /// a visible answer instead of a packet that went nowhere in silence.
  Future<XprsSendResult> _sendToMembers(String group, Uint8List bytes,
      {List<String> named = const [], List<String> also = const []}) async {
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final targets = <String>{};
    for (final g in [group, ...also]) {
      for (final e in XprsGroups.instance.rosterOf(g).roles.entries) {
        if (e.value == XprsRole.member ||
            e.value == XprsRole.mod ||
            e.value == XprsRole.admin) {
          targets.add(e.key);
        }
      }
      targets.remove(g);
    }
    targets.addAll(named);
    // And this station's archivers (10.9.2): the station that keeps a group
    // for everybody else is no member of it, so it was never addressed and
    // learned the record only by overhearing a radio copy.
    targets.addAll(XprsGroupDeposit.instance.targets());
    // The group's own address, which is its admin's (XprsGroupAct.ownLx, an
    // `lx:` on the group's identity): a station that holds no roster can
    // still reach whoever may answer a request to join (10.3). Skipped below
    // when nothing has named it.
    targets.add(group);
    targets.remove(me);
    // Somebody outside the group writing to it is asking to join (10.3):
    // passed on a few times a day per person and group, never a stream.
    final author = NostrCrypto.bareCallsign(_fromOf(bytes)).toUpperCase();
    // The group's own record (its identity) is no request.
    final asking =
        author.isNotEmpty && author != group && !_mayPostTo(group, author);
    if (asking && !_requestAllowed(group, author)) {
      LogService.instance.add(
          'XPRS: request to join $group from $author not passed on: over $requestsPerDay today');
      return XprsSendResult.refused;
    }
    // Left where it is read (9.12): a request with the archivers the
    // group's key holder and its moderators pull from, a grant with the
    // ones its invitee pulls from. The requester and the admin seldom share
    // an archiver, and a copy left only with the sender's own waited where
    // nobody on the other side ever asked (2026-12-14).
    // Where each one reads is looked up in what this station keeps
    // ([whereToLeave]); somebody it cannot place is asked of the archivers
    // below, and the copy follows the answer. And always where the thing
    // came from: the archivers the group was found through, and those that
    // brought the request being answered.
    // First, the group's chosen archivers (XPRS.md 10.1, `hold:`): they keep
    // its record and witness its acts (10.6.1), and every member reads the
    // group from them. A folder's acts go to its own.
    final holders = <String>{
      for (final h in XprsGroups.instance.holdOf(group))
        if (h != me && !DeviceIdentity.instance.isDevice(h)) h,
    };
    final unplaced = <String>[];
    // Each of these is several reads of the archive: one a turn once they
    // took 8 ms together (104 ms for one request, TANK2, 2027-01-01).
    final slice = Stopwatch()..start();
    Future<void> turn() async {
      if (slice.elapsedMilliseconds < 8) return;
      await Future<void>.delayed(Duration.zero);
      slice.reset();
    }

    void leaveFor(String c) {
      final declared = XprsArchive.instance.holdersFor(c);
      if (declared.isNotEmpty) {
        holders.addAll(declared.take(4));
      } else {
        // Not declared here: asked of the archivers (below), and left
        // meanwhile where it was last seen.
        unplaced.add(c);
        holders.addAll(whereToLeave(c).take(2));
      }
    }

    // Only for what this station says, as itself or as a group whose key it
    // holds: a copy of somebody else's act passed on (26.8) was left where
    // its author chose.
    final ours = author == me || XprsGroups.instance.administers(author);
    if (ours && asking) {
      leaveFor(group);
      await turn();
      holders.addAll(foundThrough(group).take(3));
      await turn();
      for (final e in [...XprsGroups.instance.rosterOf(group).roles.entries]) {
        if (e.value == XprsRole.mod || e.value == XprsRole.admin) {
          leaveFor(e.key);
          await turn();
        }
      }
    }
    for (final n in ours ? named : const <String>[]) {
      // An act naming this station (its own appointment) is read here.
      if (n == me || DeviceIdentity.instance.isDevice(n)) continue;
      leaveFor(n);
      await turn();
      holders.addAll(cameThrough(group, n).take(2));
      await turn();
    }
    bool notUs(String c) => c != me && !DeviceIdentity.instance.isDevice(c);
    holders.removeWhere((c) => !notUs(c));
    targets.addAll(holders);
    // And the requester's own declaration with the request, so the grant
    // that answers it can be left where the requester reads (above, for
    // [named]): the admin's station seldom heard it otherwise.
    final ownDecl = asking && author == me
        ? await xprsComposeAway(() =>
            XprsPublisher.instance.mailboxWires(XprsCatchup.instance.mailboxHoldCsv()))
        : const <String>[];
    await turn();
    // The people an act NAMES may never have heard the group announce itself:
    // a `t:identity` is undirected, so over Reticulum it is an announce, and
    // the hubs drop those between their own clients (see [send]). Without the
    // group's key the invitee cannot verify the grant and 26.8 says they must
    // not take anybody's word for it -- so the key travels WITH the act, as
    // one more addressed datagram. Members already hold it; the named ones
    // may not.
    //
    // And not only the key: the RECORD. A newcomer's roster holds the group
    // and themselves and nobody else, so their own acceptance -- and every
    // post after it -- has no member to be addressed to and never leaves a
    // phone on cellular. 26.8 is the bootstrap: "any member may rebroadcast
    // the grants it holds ... a newcomer verifies them against the group's
    // key and needs to trust the rebroadcaster not at all". So the identity
    // and the acts this station holds for the group travel with the offer.
    // Bounded: a roster is a few dozen acts, not a feed.
    final bundle = <Uint8List>[];
    if (named.isNotEmpty) {
      // The acts a fresh group just aired are still in the archive's pending
      // queue (it flushes every 20 s); a grant sent seconds after `create`
      // found nothing to bundle. Flush first -- a handful of rows, on an act a
      // person just tapped, not on any poll.
      await XprsArchive.instance.flushNow();
      // Every identity row the archive keeps for the group, not the newest
      // alone: it keeps the key binding and the decoration (a name and a
      // picture, 6.3.2) as separate rows, and the newest is the decoration,
      // which carries no key and verifies against nothing a newcomer holds.
      for (final r in await XprsArchive.instance
          .askLater(XprsArchiveAsk(types: const ['identity'], only: group, limit: 4))) {
        final w = r['wire'];
        if (w is String && w.isNotEmpty) bundle.add(Uint8List.fromList(utf8.encode(w)));
      }
      for (final r in await XprsArchive.instance
          .askLater(XprsArchiveAsk(types: const ['moderate'], only: group, limit: 64))) {
        final w = r['wire'];
        if (w is String && w.isNotEmpty) bundle.add(Uint8List.fromList(utf8.encode(w)));
      }
      // A folder (10.2): the parent's listing of it travels too, or a
      // newcomer who joined the parent before the folder existed is shown
      // the folder as a group of its own, outside the tree it belongs in.
      final up = XprsGroups.instance.parents()[group];
      if (up != null) {
        for (final r in await XprsArchive.instance
            .askLater(XprsArchiveAsk(types: const ['moderate'], only: up, limit: 64))) {
          final w = r['wire'];
          final a = w is String ? XprsPacket.parse(w) : null;
          if (a == null || (a['role'] ?? '') != 'sub') continue;
          if (!(a['grant'] ?? '').toUpperCase().split(',').contains(group)) {
            continue;
          }
          bundle.add(Uint8List.fromList(utf8.encode(w as String)));
        }
      }
    }
    final sends = <Future<bool>>[];
    final own = (RnsService.instance.lxmfDeliveryHex ?? '').toLowerCase();
    final sentTo = <String>{};
    final wire = utf8.decode(bytes, allowMalformed: true);
    for (final call in targets) {
      // The archivers it is left with go their own way, below.
      if (holders.contains(call) && !named.contains(call)) continue;
      final hex = RnsService.instance.lxmfDestForCallsign(call);
      if (hex.isEmpty) continue; // never observed; the radios still carry it
      // One copy per address: the group's address is its admin's, who may
      // also be on the roster; and never to this device itself.
      if (hex.toLowerCase() == own || !sentTo.add(hex.toLowerCase())) continue;
      void out(Uint8List b) =>
          sends.add(RnsService.instance.wappSendTo('xprs', hex, b));

      if (named.contains(call)) bundle.forEach(out);
      for (final d in ownDecl) {
        out(Uint8List.fromList(utf8.encode(d)));
      }
      out(bytes);
    }
    // Left with the archivers where the other side reads, on the lane a
    // group's record takes to an archiver (sockets, the station lane a
    // board has instead of LXMF, then the LXMF router), and not waited for:
    // the post's outcome is the people's lanes above. The record goes with
    // an act, so the archiver can verify it; the requester's declaration
    // with a request.
    final leftWith = <String>[];
    final leave = [
      if (named.isNotEmpty) ...bundle.map((b) => utf8.decode(b, allowMalformed: true)),
      ...ownDecl,
      wire,
    ];
    void leaveWith(String a) {
      if (named.contains(a) || leftWith.contains(a)) return;
      final hex = RnsService.instance.lxmfDestForCallsign(a).toLowerCase();
      if (hex.isNotEmpty && (hex == own || !sentTo.add(hex))) return;
      if (hex.isEmpty && !XprsPublisher.instance.canHandTo(a)) return;
      leftWith.add(a);
      for (final w in leave) {
        unawaited(XprsPublisher.instance.handToOrHold(a, w).catchError((_) => false));
      }
    }

    holders.forEach(leaveWith);
    if (leftWith.isNotEmpty) {
      LogService.instance.add(asking
          ? 'XPRS: request to join $group left with ${leftWith.join(",")} '
              '(where the group and its moderators read, 9.12)'
          : 'XPRS: $group act for ${named.join(",")} left with '
              '${leftWith.join(",")} (where they read, 9.12)');
    }
    // Nobody known to say where they read: the archivers are asked
    // (`kind:mailbox`, the ones the group came through first), and the copy
    // is left wherever the answer names. Once per request or act, never a
    // poll: XprsFetch keeps one fetch per callsign and an interval.
    for (final c in unplaced) {
      unawaited(XprsFetch.instance
          .requestMailbox(c, reason: 'to leave $group with', first: holders.toList())
          .then((_) {
        final before = leftWith.length;
        whereToLeave(c).where(notUs).take(4).forEach(leaveWith);
        if (leftWith.length > before) {
          LogService.instance.add('XPRS: $group, where $c reads: '
              '${leftWith.skip(before).join(",")} (asked, 9.12)');
        }
      }));
    }
    if (sends.isEmpty) {
      return sentTo.isEmpty && leftWith.isEmpty
          ? XprsSendResult.refused
          : XprsSendResult.queued;
    }
    final ok = await Future.wait(sends);
    return ok.any((v) => v) ? XprsSendResult.sent : XprsSendResult.queued;
  }

  /// Where [call] reads what is left for it, from what this station keeps:
  /// its own declaration first (9.12, L1), then the stations that heard it
  /// lately (12.9.4, L3), then the archivers whose directories list it
  /// (12.9). Empty when nothing places it; [XprsFetch.requestMailbox] asks.
  /// Only a declaration names anything else; the rest must be stations
  /// (`X3`): a person's phone that heard somebody is no place to leave
  /// their mail.
  static List<String> whereToLeave(String call) => <String>{
        ...XprsArchive.instance.holdersFor(call).take(3),
        for (final c in [
          for (final s in XprsGossip.instance.whereIs(call, max: 4))
            if (s.live) s.gateway,
          ...XprsGossip.instance.keepersOf(call, max: 2),
        ])
          if (_isStation(c)) c.trim().toUpperCase(),
      }.toList();

  static bool _isStation(String c) =>
      xprsKindOf(c.trim().toUpperCase()) == XprsKind.station;

  /// The archivers [group] reached this station through: the `via:` of its
  /// record as kept here, and the holders the federation names for it
  /// (12.9.7, 12.9). A request goes back there even when the group declared
  /// nothing, or what it declared is out of reach.
  static List<String> foundThrough(String group) => <String>{
        for (final r in XprsArchive.instance.query(
            from: group,
            types: const ['identity', 'mailbox', 'moderate'],
            limit: 12))
          ...xprsVia(XprsPacket.parse('${r['wire']}') ?? XprsPacket.of({}))
              .map((c) => c.trim().toUpperCase()),
        ...XprsGroupRanking.instance.othersHolding(group),
        ...XprsGossip.instance.keepersOf(group, max: 2),
      }.where((c) => c != group && _isStation(c)).toList();

  /// The archivers [author]'s words to [group] came through (`via:`): an
  /// answer goes back the way the request came.
  static List<String> cameThrough(String group, String author) => <String>{
        for (final r in XprsArchive.instance
            .query(from: author, types: const ['message'], limit: 12))
          if (XprsPacket.parse('${r['wire']}') case final p?
              when (p['d'] ?? '').trim().toUpperCase() == group)
            ...xprsVia(p).map((c) => c.trim().toUpperCase()),
      }.where((c) => c != author && _isStation(c)).toList();

  /// Requests to join passed on per person and group a day (10.3).
  static const int requestsPerDay = 3;
  final Map<String, int> _requests = {};
  int _requestsDay = -1;

  bool _requestAllowed(String group, String author) {
    final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
    if (day != _requestsDay) {
      _requestsDay = day;
      _requests.clear();
    }
    final k = '$group|$author';
    final n = _requests[k] ?? 0;
    if (n >= requestsPerDay) return false;
    _requests[k] = n + 1;
    return true;
  }

  /// A member, a moderator or the admin by the roster this station holds; a
  /// roster it cannot verify, or does not hold, fails open as 26.7 says.
  static bool _mayPostTo(String group, String author) =>
      XprsGroups.instance.mayPost(group, author);

  static String _fromOf(Uint8List bytes) {
    final p = XprsPacket.parse(utf8.decode(bytes, allowMalformed: true));
    return p?['f'] ?? '';
  }
}

class _LanBearer implements XprsBearer {
  @override
  String get name => 'lan';
  @override
  String get archiveBearer => 'lan';
  // The wire in the building is short-range in the sense section 13.11.1
  // means: a `scope:local` packet on it reaches the machines here and stops.
  @override
  bool get shortRange => true;
  @override
  Future<bool> get active async => XprsLan.instance.up;
  @override
  Future<XprsSendResult> send(String wire,
          {required int part,
          String slot = 'status',
          Duration? ttl,
          bool datagram = false,
          bool verbatim = false}) async =>
      // The socket accepted it. A UDP broadcast is never acknowledged, so this
      // is the most any LAN send can honestly claim.
      XprsLan.instance.send(wire)
          ? XprsSendResult.sent
          : XprsSendResult.refused;
}

class _LoraBearer implements XprsBearer {
  // The slot the user asked to see: when a LoRa radio ships, its connection
  // reports available and statuses start riding it with no publisher change.
  final LoraConnection _lora = LoraConnection();
  @override
  String get name => 'lora';
  @override
  String get archiveBearer => 'lora';
  /// LoRa is regional (XPRS.md 9.11.1), not local: a Local-room packet
  /// stays off it. It carries the Regional room.
  @override
  bool get shortRange => false;
  @override
  Future<bool> get active async =>
      _lora.status == LoraStatus.available;
  @override
  Future<XprsSendResult> send(String wire,
          {required int part,
          String slot = 'status',
          Duration? ttl,
          bool datagram = false,
          bool verbatim = false}) async =>
      XprsSendResult.refused;
}

/// What one fan-out did: the per-bearer verdicts, and the first bearer that
/// actually carried the packet (the label the archive files it under).
class _Air {
  const _Air(this.report, this.carriedBy);
  final Map<String, String> report;
  final String? carriedBy;
  bool get anySent => report.values.any((v) => v == 'sent');
}

class XprsPublisher {
  XprsPublisher._();
  static final XprsPublisher instance = XprsPublisher._();

  /// Posts to a closed group this station is proven NOT to belong to, refused
  /// before any bearer saw them.
  static int refusedNotMember = 0;

  /// May THIS station air [p]? False only for a `t:message` to a closed group
  /// (`X5…`, 26.1) whose verified roster does not list us as member, mod or
  /// admin. Fails OPEN like [XprsGroups.mayPost]: a roster we cannot verify
  /// refuses nothing. Everything else is true. Read-only, synchronous, so the
  /// HAL can answer a wapp at once with the same rule [publishWire] enforces.
  bool mayAir(XprsPacket p) {
    // A reaction to a group's post is the same class as a post to it (6.5 is
    // "counted once per callsign", and a stranger's callsign is not counted).
    if (p.type != 'message' && p.type != 'reaction') return true;
    final g = (p['d'] ?? '').trim().toUpperCase();
    if (!g.startsWith('X5')) return true;
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    if (me.isEmpty) return true;
    // Membership is the AUTHOR's. A packet somebody else wrote and this
    // station only carries (a relay, a held copy, a replay) was judged where
    // it was written and is judged again where it lands (26.7); refusing it
    // here only re-tried the refusal on every pass -- a non-member server
    // relaying a request to join refused it once a minute.
    final author = (p['f'] ?? '').trim().toUpperCase();
    final a = author.split('-').first;
    if (a.isNotEmpty && a != me.split('-').first) return true;
    // A member of it, and not while it is closed to new posts (10.4.2).
    return XprsGroups.instance.mayPostNow(g, me,
        haveKey: XprsGroups.instance.keyResolver?.call(g) != null);
  }

  /// The people a `t:moderate` act NAMES: its `grant:` and `revoke:` lists.
  /// Empty for anything else. The Reticulum bearer addresses these on top of
  /// the members, because an invitee is not a member yet and would otherwise
  /// never receive their own offer (26.3.1, 26.7).
  @visibleForTesting
  static List<String> namedInAct(XprsPacket? p) {
    if (p == null || p.type != 'moderate') return const [];
    return [
      for (final f in const ['grant', 'revoke'])
        for (final c in (p[f] ?? '').split(','))
          if (c.trim().isNotEmpty) c.trim().toUpperCase(),
    ];
  }

  /// Replaceable for tests; order is presentation only (every active bearer
  /// is used).
  List<XprsBearer> bearers = [
    _LineBearer(),
    _Ble5Bearer(),
    _LanBearer(),
    _ReticulumBearer(),
    _LoraBearer(),
    _RadioBearer('vhf'),
    _RadioBearer('uhf'),
  ];

  int published = 0;

  /// Bearers switched off by the operator or by a test, by [XprsBearer.name].
  ///
  /// **In memory only, and deliberately so.** This is an instrument: it exists
  /// so a lane can be taken away while the station keeps running, and the
  /// station's reaction observed — the fallback in [_fanOut], the custody park,
  /// the retry ladder. A disabled bearer reports `disabled`, which is a third
  /// thing from `inactive` (the radio is off) and `refused` (the radio said
  /// no), because those three mean different things to whoever reads the
  /// report. It resets on restart so a forgotten switch cannot silently
  /// half-mute a station for ever.
  final Set<String> _disabled = <String>{};

  Set<String> get disabledBearers => Set.unmodifiable(_disabled);

  bool isBearerEnabled(String name) => !_disabled.contains(name.toLowerCase());

  /// Will a GATT/MSP session carry this to [dest] instead of the air?
  ///
  /// Two questions, and both must be yes. *Will the peer take it* is the
  /// peer's own declaration from its last MSP HELLO, on the very lane that
  /// would carry it — not a guess from a device class, and it lets a board
  /// exclude itself, which every ESP32 does today. *Did the queue accept it*
  /// matters because the store IS the session's outbox: `_drainCustody` pulls
  /// from it, so a wire that is not in the store is a wire the session will
  /// never send.
  ///
  /// Returns false on any doubt, and false means "air it as before". A wrong
  /// suppression is silence until the 120 s sweep re-airs it; an unnecessary
  /// broadcast is one advert. The asymmetry decides the default.
  /// A directed wire whose destination is the station on the other end of
  /// the live client GATT link goes over that link. Fire-and-forget: the
  /// link's own pacing carries it, and the broadcast lane remains the
  /// fallback the moment the link is gone.
  bool _gattLinkTakes(String dest, List<String> wires) {
    if (GattPeer.callsign.isEmpty || GattPeer.callsign != dest) return false;
    final send = MeshSessionManager.instance.hooks.clientSend;
    if (send == null) return false;
    for (final w in wires) {
      unawaited(send(Uint8List.fromList(utf8.encode(w))));
    }
    return true;
  }

  bool _sessionTakes(String dest,
      {MeshUrgency urg = MeshUrgency.normal}) {
    final ask = MeshSessionManager.instance.hooks.canTakeCustody;
    if (ask == null || !ask(dest)) return false;
    final store = MeshStore.instance;
    if (!store.ready) return false;
    final self = MeshService.instance.tableCallsign.trim();
    if (self.isEmpty) return false;
    var took = false;
    for (final w in _sessionPending) {
      if (store.offer(
          target: dest,
          sender: self,
          wire: Uint8List.fromList(utf8.encode(w)),
          urg: urg,
          ours: true)) {
        took = true;
      }
    }
    if (!took) return false;
    MeshTransferScheduler.instance.pokeFor(dest);
    LogService.instance.add(
        'XPRS: $dest is next to us — ${_sessionPending.length} wire(s) handed '
        'to the session');
    return true;
  }

  /// [_sessionTakes] for the station [dest] is, under whichever of its names
  /// the session runs (xprs_same_station.dart): the C61's session with TANK2
  /// is "X1U3K8", and an ask to X3CAYV, the same phone, found no session.
  bool _sessionTakesStation(String dest,
      {MeshUrgency urg = MeshUrgency.normal}) {
    if (_sessionTakes(dest, urg: urg)) return true;
    for (final o in xprsSiblingsInEarshot(dest)) {
      if (_sessionTakes(o, urg: urg)) return true;
    }
    return false;
  }

  /// The wires the current fan-out is placing, so [_sessionTakes] can queue
  /// every part rather than only the one a bearer happens to be looking at.
  List<String> _sessionPending = const [];

  /// Returns true when the name matched a bearer this station actually has.
  bool setBearerEnabled(String name, bool enabled) {
    final n = name.toLowerCase().trim();
    if (!bearers.any((b) => b.name == n)) return false;
    if (enabled) {
      _disabled.remove(n);
    } else {
      _disabled.add(n);
    }
    LogService.instance
        .add('XPRS: bearer $n ${enabled ? "enabled" : "DISABLED"} by request');
    return true;
  }

  /// Put [wires] on the air and say what each bearer did with them.
  ///
  /// **The one fan-out.** There used to be four copies of this loop — one per
  /// public method — and they had drifted: two applied the scope gate and two
  /// did not, only one supported `ttl`, only one split into section 6.6 parts,
  /// and they disagreed three ways about when to file our own copy. Every cell
  /// that differed was a decision made once, in one method, that the other
  /// three never learned. Notably `publishMailboxDecl` and `publishStatus` both
  /// fell through to the advert slot `status`, so a mailbox declaration evicted
  /// the discovery beacon from the air.
  ///
  /// [prefer] names the bearer to try first (section 12.0's path choice). When
  /// it carries the packet the others are not used; when it does not, every
  /// bearer is tried after all, because a preference that can become silence is
  /// not a preference — 12.0's own words are "if the arrival bearer cannot carry
  /// the answer it does not give up".
  Future<_Air> _fanOut(
    List<String> wires, {
    required String slot,
    Duration? ttl,
    String? prefer,
    bool urgent = false,
    Set<String>? onlyBearers,
    bool datagram = false,
    /// A wire this station did not write (a replay). It is aired and nothing
    /// else: not carried, not deposited, not filed as ours.
    bool verbatim = false,
    /// A station the wire is FOR though it names nobody (a page of a history
    /// answer: the originals carry no `d:` of ours). Handed to a live session
    /// with it as well as aired; see [publishWire].
    String? sessionTo,
  }) async {
    final report = <String, String>{};
    String? carriedBy;

    // A packet's own scope decides which bearers may carry it at all
    // (XPRS.md 9.11: each bearer has a class, and a scope admits its own and
    // the narrower ones). Read from the first wire; every part of a split
    // message repeats the envelope.
    final p0 = XprsPacket.parse(wires.first);
    final reach = p0 == null ? XprsReach.global : xprsScopeReach(p0);
    final country = p0 != null && xprsScope(p0).scope == XprsScope.country;
    _sessionPending = wires;

    // Who this is for, if it is for one station. Read once: every part of a
    // split repeats the envelope.
    final dest = (p0?['d'] ?? '').trim().toUpperCase();

    Future<bool> tryOne(XprsBearer b) async {
      if (_disabled.contains(b.name)) {
        report[b.name] = 'disabled';
        return false;
      }
      // A caller that knows the peer is reachable on one lane only (a station
      // present solely over the internet) restricts the fan-out to it, so a
      // packet is not also spent on the shared advert channel it can never be
      // heard on. The choice of lane stays HERE, in the one send path — the
      // caller names a lane, it does not touch a bearer itself.
      if (onlyBearers != null && !onlyBearers.contains(b.name)) {
        report[b.name] = 'skipped';
        return false;
      }
      // XPRS.md 6.4.1: "a packet whose `f:` is X1, X2, X3, X4 or X5 must never
      // be originated onto a licensed frequency", and a station bridging
      // licence-free traffic onto licensed spectrum "must drop packets from
      // self-generated callsigns rather than relay them". It is the one rule
      // in that document that is not ours to relax: it comes from national
      // regulation and the operator, not the sender, answers for it.
      //
      // **This refuses nothing today, and saying so is the point.** No bearer
      // registered below reaches licensed spectrum: Ble5 and LAN are ISM,
      // Reticulum is the internet, and the LoRa bearer's send is already
      // `refused`. reticulum-dart ships no KISS, no serial and no AX.25, and
      // rns_iface_kind calls `radio`/`aprs`/`kiss` "forward-looking" receive
      // labels. The firmware enforces the rule where it can actually bite,
      // at the SA818 transmit gate (`xprs_is_self_generated`).
      //
      // It lives here, in the one function every outbound frame passes,
      // because the day a KISS interface lands the rule is already on the
      // door rather than being remembered. `verbatim` is exempt: a history
      // replay re-airs the AUTHOR's packet, and whether THAT may go onto a
      // licensed frequency is the relay rule above, decided by the gateway
      // that owns the licence.
      if (!verbatim &&
          kXprsLicensedBearers.contains(b.name) &&
          xprsIsSelfGenerated(p0?['f'] ?? '')) {
        report[b.name] = 'unlicensed';
        return false;
      }
      // A 1:1 to a phone in the room takes the session, not the street.
      //
      // The advert window is five seconds a minute shared by every registered
      // frame, so airing a packet meant for one station spends the whole
      // room's airtime on two stations' business — a history replay is a dozen
      // adverts, and past about ten XPRS devices in range that is what makes
      // the channel unusable for everyone.
      //
      // This is the check the custody tap could never make: that tap lives in
      // BleService.enqueueAdvert, and this bearer calls Ble5Bus.advertiseFrame
      // directly, so a `cmd:history` went out as a broadcast however wide the
      // tap's gate was opened. Measured on the bench: both phones reported
      // ble5:sent and a third station witnessed both asks.
      //
      // Only this bearer, so a peer reachable another way still is: the other
      // lanes are untouched and "no better bearer" holds by itself. And only
      // when the peer has DECLARED it will take the handover — every ESP32
      // today says no, so boards need no special-casing.
      if (b.name == 'ble5' && dest.isNotEmpty && _gattLinkTakes(dest, wires)) {
        // A live 1:1 link to the destination station: the wire goes over the
        // connection, private and immediate, not onto the shared advert
        // channels (firmware docs/ble5-gatt.md). Stations do not speak MSP
        // custody, so this is their session lane.
        report[b.name] = 'gatt-1:1';
        return false;
      }
      if (b.name == 'ble5' &&
          dest.isNotEmpty &&
          _sessionTakesStation(dest,
              urg: p0 != null && xprsIsMail(p0)
                  ? MeshUrgency.normal
                  : MeshUrgency.urgent)) {
        // Aired as well, mail or not. Mail (2026-11-27): the airings let a
        // station nearby keep a copy for a peer that has just walked away
        // (MeshCustodyDelegate.onAirFrame). An ask or its answer: it is
        // first in the session's queue (urgent), but a session that keeps
        // closing before it drains carried nothing -- TANK2's 202/200 to the
        // C61 sat behind 500 rows of carried mail while the C61 waited
        // (2026-12-01) -- so the advert goes too.
      } else if (b.name == 'ble5' &&
          dest.isEmpty &&
          sessionTo != null &&
          sessionTo.isNotEmpty) {
        _sessionTakesStation(sessionTo, urg: MeshUrgency.urgent);
      }
      final bearerReach = xprsBearerReach(b.name);
      if (!xprsReachAdmits(reach, bearerReach) ||
          (country && bearerReach == XprsReach.global)) {
        // Local stays on the local bearers, regional adds LoRa and never the
        // internet (9.11), and a node that cannot place itself does not
        // gateway a country scope (9.11.3) -- all land here.
        report[b.name] = 'scope';
        return false;
      }
      if (!await b.active) {
        report[b.name] = 'inactive';
        return false;
      }
      // §31.1: this bearer may still owe silence for what it last transmitted,
      // and a retry costs exactly what the first airing did. Deferred, never
      // dropped — the caller keeps its own cadence and comes back.
      if (!urgent && XprsAirtime.instance.owedBy(b.name) > 0) {
        report[b.name] = 'deferred';
        xprsLogDeferral(slot, b.name, XprsAirtime.instance.owedBy(b.name));
        return false;
      }
      // spec QoS.md on a METERED lane (a LoRa or VHF radio): our own traffic
      // spends the whole budget but the sos slice, and our own beacons obey
      // the lane's repeat interval. Not on the advert bearer: there a send
      // registers a frame in a rotation that the bearer airs on its own
      // cadence, so a send is not a transmission, and the unmetered lanes
      // have nothing to meter.
      final gate = XprsQos.of(b.name);
      XprsQosDecision? q;
      if (gate != null && gate.profile.metered && p0 != null && !verbatim) {
        final c = XprsQos.contextFor(null, own: true);
        q = gate.admit(p0, c);
        final why = !q.admitted
            ? q.shed
            : gate.mayAir(q.cls, '', wires.fold(0, (n, w) => n + w.length), c.nowMs);
        if (why != XprsQosShed.none) {
          if (q.admitted) gate.countShed(q.cls, why);
          report[b.name] = 'qos:${why.name}';
          return false;
        }
      }
      // Worst answer across the parts wins: a message whose third part was
      // refused did not go, whatever the first two did.
      var worst = XprsSendResult.sent;
      for (var i = 0; i < wires.length; i++) {
        final r = await b.send(wires[i],
            part: i + 1,
            slot: slot,
            ttl: ttl,
            datagram: datagram,
            verbatim: verbatim);
        if (r.index > worst.index) worst = r;
      }
      report[b.name] = worst.name;
      // `queued` still names the lane the packet is travelling on, so the
      // archive files it there — but it does NOT satisfy a path preference,
      // because we do not yet know it arrived and the point of choosing one
      // path is that it works.
      if (worst != XprsSendResult.refused) {
        carriedBy ??= b.archiveBearer;
        XprsAirtime.instance.charge([b.name], packets: wires.length);
        if (gate != null && q != null && p0 != null) {
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final w in wires) {
            gate.aired(XprsPacket.parse(w) ?? p0, q.cls, w.length, now);
          }
        }
      }
      return worst == XprsSendResult.sent;
    }

    // A station on an open text socket (XPRS.md 13.0.2) is reached there
    // first: the archiver we dialled, or a peer that dialled us. It is the
    // cheapest lane there is and the one the archiver delivers on, so a
    // caller's preference for a radio does not override it.
    final want = dest.isNotEmpty &&
            (XprsLineLane.instance.connectedTo(dest) ||
                XprsLinePeers.instance.isConnected(dest) ||
                XprsKnock.instance.backBy(p0) != null)
        ? 'line'
        : prefer;
    var done = false;
    var preferTried = false;
    if (want != null) {
      final pick = bearers.where((b) => b.name == want);
      if (pick.isNotEmpty) {
        preferTried = true;
        done = await tryOne(pick.first);
      }
    }
    for (final b in bearers) {
      // Tried already, whatever it answered. A `queued` answer (a datagram, an
      // LXMF handed to store-and-forward) is not `sent`, and used to send the
      // packet a second time on the same bearer: every chunk of a file went
      // out twice, 542 datagrams for 271 chunks.
      if (preferTried && b.name == want) continue;
      if (done) {
        report[b.name] = 'unused';
        continue;
      }
      await tryOne(b);
    }
    return _Air(report, carriedBy);
  }
  int refused = 0;

  /// Statuses (and other publications) this station handed to its archivers,
  /// and the ones it could not. A deposit that never happens looks exactly
  /// like one that did from inside this file — the send is fire-and-forget —
  /// so the two are counted, and /api/xprs/archiver reports them. Counters,
  /// not a line per packet (performance.md 8.10).
  int deposited = 0, depositNoDest = 0, depositedLine = 0;
  int _depositLogMs = 0;

  /// Deposits a phone on battery could not place: no socket to an archiver
  /// and no hub. Flushed by the next line coming up (MeshService._onLineUp)
  /// or the next session (RnsSession). Bounded; the oldest goes first.
  final List<(String, String)> _deferred = [];
  static const int deferredMax = 64;
  int get deferredDeposits => _deferred.length;

  void _defer(String what, String wire) {
    if (_deferred.any((e) => e.$2 == wire)) return;
    _deferred.add((what, wire));
    if (_deferred.length > deferredMax) _deferred.removeAt(0);
  }

  /// Copies for an archive that does not answer, by its address; they go when
  /// it does. Bounded, the oldest first: what falls out is found by the daily
  /// comparison of the archives (12.9.9). In memory only, for the same reason.
  final Map<String, List<String>> _awayCopies = {};
  static const int awayCopiesMax = 200;
  StreamSubscription<String>? _backSub;

  int get awayCopies => _awayCopies.values.fold(0, (n, l) => n + l.length);

  void _keepForAway(String destHex, String wire) {
    _backSub ??= RnsService.instance.lxmfBack.listen((d) => unawaited(_giveAwayCopies(d)));
    final l = _awayCopies[destHex.toLowerCase()] ??= [];
    if (l.contains(wire)) return;
    l.add(wire);
    if (l.length > awayCopiesMax) l.removeAt(0);
  }

  Future<void> _giveAwayCopies(String destHex) async {
    final l = _awayCopies.remove(destHex);
    if (l == null) return;
    // One after the other; the rest waits again when it is gone again.
    for (var i = 0; i < l.length; i++) {
      if (!RnsService.instance.lxmfAnswers(destHex)) {
        for (final w in l.skip(i)) {
          _keepForAway(destHex, w);
        }
        return;
      }
      deposited++;
      await RnsService.instance
          .sendLxmf(destHex: destHex, title: 'xprs', content: l[i])
          .catchError((_) => false);
    }
  }

  /// A socket or a hub arrived: place what was waiting. Whatever still has
  /// nowhere to go is kept again by [depositArchivers] itself.
  void flushDeferredDeposits() {
    if (_deferred.isEmpty) return;
    final batch = List.of(_deferred);
    _deferred.clear();
    for (final (what, wire) in batch) {
      depositArchivers([wire], what: what);
    }
    LogService.instance.add(
        'XPRS: ${batch.length} deferred deposit(s) placed, '
        '${_deferred.length} still waiting');
  }

  /// How one copy reaches one archiver. Null is the real thing (resolve the
  /// archiver's LXMF destination and send); a test injects it to see WHAT is
  /// deposited and to whom, which is otherwise invisible behind a singleton —
  /// the same reason the mail loop's sends are injected
  /// (`test/xprs_mail_relay_sim_test.dart`).
  void Function(String archiver, String wire)? depositTo;

  /// How the BYTES behind a publication's `file:` reach one archiver: true
  /// when the archiver took them. Wired by the core at start-up to the
  /// Reticulum file deposit (`RnsService.depositFileToCallsign`, reading the
  /// media store); null places nothing, which is the headless default. A test
  /// injects it, as it does [depositTo].
  Future<bool> Function(String archiver, String fileValue)? depositFileTo;

  /// Files placed with an archiver (12.9.2), and the files already placed or
  /// on their way, so a publication aired again (an event revised, a badge
  /// announced twice) does not send the same bytes again.
  int filesDeposited = 0;

  /// The largest file [_placeFile] hands an archiver unasked. A badge, an
  /// icon, a photograph's preview; a film is found by asking its holders.
  static const int archiverFileMax = 256 * 1024;
  final Set<String> _filesPlaced = <String>{};
  static const int filesPlacedMax = 512;

  /// XPRS.md 12.9.2, "the archiver is the seeder": the archive keeps the
  /// publication that names a file, and the file store beside it keeps the
  /// bytes it points to. A station's own publication that references a file
  /// it holds hands those bytes to ONE of the archivers the publication went
  /// to: the first in the operator's order that takes them, those reachable
  /// now first. The others copy it from that archiver (XprsAttachmentCopy),
  /// so a phone uploads a file once, not once per archiver (archiver.md,
  /// "Attachments of public messages"). The archiver stores the bytes and
  /// advertises itself as a holder, so the file is found by its hash while
  /// this station sleeps. No wapp is told, as for the packet itself.
  void _placeFile(List<String> archivers, String fileValue) {
    final put = depositFileTo;
    if (put == null || fileValue.isEmpty) return;
    if (_filesPlaced.contains(fileValue)) return;
    if (_filesPlaced.length >= filesPlacedMax) {
      _filesPlaced.remove(_filesPlaced.first);
    }
    _filesPlaced.add(fileValue);
    unawaited(() async {
      try {
        await xprsWarmMetered(archivers);
      } catch (_) {/* looked up below, as before */}
      final order = xprsUploadOrder(archivers,
          isDevice: DeviceIdentity.instance.isDevice,
          reachable: canHandTo,
          metered: xprsArchiverMetered);
      for (final call in order) {
        try {
          if (await put(call, fileValue)) {
            filesDeposited++;
            return;
          }
        } catch (_) {
          // the next archiver in the order
        }
      }
      _filesPlaced.remove(fileValue); // the next airing tries again
    }());
  }

  /// Hand [wire] to the station [call], directed, on the first lane that
  /// can carry it: the socket this station dialled (13.0.2), its LXMF
  /// address, or the station lane (a server or an ESP32 is often known only
  /// by its `xprs/wapp` destination and has no LXMF address under its
  /// callsign). False when this station has no way to address [call] now.
  ///
  /// One ladder for everything one archiver hands another: a forwarded
  /// letter (12.8.1), a publication handed on (12.9.8). The forwarder had
  /// the LXMF rung alone, so mail for a person at another SERVER fell back
  /// to a broadcast the internet does not carry, and stayed where it was.
  /// [wire] as this station passes it on when it is somebody else's: with
  /// this station's name in `via:` (outside the signature, 4.9). Our own
  /// packets, and ones that already name us, are returned as they are. On a
  /// text socket the other end takes a signed line for its AUTHOR being on
  /// the socket (13.0.2) unless it is marked as relayed.
  String relayedBy(String wire) {
    final p = XprsPacket.parse(wire);
    final me = NostrCrypto.bareCallsign(XprsArchive.instance.selfCallsign)
        .toUpperCase();
    if (p == null || me.isEmpty) return wire;
    final from = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    if (from.isEmpty || from == me || DeviceIdentity.instance.isDevice(from)) {
      return wire;
    }
    if (xprsVia(p).any((c) => c.trim().toUpperCase() == me)) return wire;
    final carried = xprsAppendVia(p, me);
    return carried.fits ? carried.encode() : wire;
  }

  Future<bool> handTo(String call, String wire) async {
    // A text socket first (13.0.2), whichever end opened it: the one this
    // station dialled, or the one the other station dialled into this one.
    // An archiver that others dial was reaching them only by a Reticulum
    // route it often did not hold, with their sockets open the whole time.
    // Somebody else's packet leaves marked as relayed, on every lane: the
    // station that takes it must not conclude its author is here. Marked on
    // the sockets alone, a visitor's words deposited over Reticulum still
    // put her "in reach" of the archiver they were left with, which then
    // kept her mail to deliver itself.
    wire = relayedBy(wire);
    if (XprsLinePeers.instance.sendTo(call, wire) ||
        XprsLineLane.instance.sendTo(call, wire)) {
      return true;
    }
    final bytes = Uint8List.fromList(utf8.encode(wire));
    final rns = RnsService.instance;
    // A lane with a route NOW. An LXMF address with no path took the wire,
    // said yes and kept it "for relay": to the caller it had left, and the
    // station never saw it (measured with the live station: most of what
    // was handed on went to addresses nothing had a route to).
    if (rns.isWappStation(call) && await rns.wireToStation(call, bytes)) {
      return true;
    }
    final hex = rns.lxmfDestForCallsign(call);
    if (hex.isNotEmpty && rns.hasPathTo(hex)) {
      return rns.wappSendTo('xprs', hex, bytes);
    }
    return false;
  }

  /// [handTo], and when no lane has a route now, leave the wire with the
  /// LXMF router, which asks for the path and sends when it comes. For a
  /// station known to be alive (it handed this one something a moment
  /// ago): routes between two archivers behind a hub come and go, and a
  /// copy skipped for want of one waited for the ten-minute catch-up.
  Future<bool> handToOrHold(String call, String wire) async {
    if (await handTo(call, wire)) return true;
    final hex = RnsService.instance.lxmfDestForCallsign(call);
    if (hex.isEmpty) return false;
    return RnsService.instance
        .wappSendTo('xprs', hex, Uint8List.fromList(utf8.encode(wire)));
  }

  /// Is [p] worth opening an internet hub for on a phone on battery? What
  /// this person says to somebody, and the receipt they owe; nothing carried
  /// for others. While it is fresh: a letter nobody has confirmed is said
  /// again each time its reader is heard, for days, and its copy is with the
  /// archives by then ([hubWhileFresh]; a clock ahead counts as fresh).
  static bool worthHub(XprsPacket p, {int? nowMs}) {
    if (p.type != 'message' && p.type != 'receipt') return false;
    if (!XprsSelf.instance.isMine(p['f'] ?? '')) return false;
    final ts = xprsParseTs(p['ts']);
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return ts == null || now - ts < hubWhileFresh.inMilliseconds;
  }

  static const Duration hubWhileFresh = Duration(minutes: 15);

  /// Would [handTo] find a lane for [call] now? Table lookups only.
  bool canHandTo(String call) {
    final rns = RnsService.instance;
    return XprsLinePeers.instance.isConnected(call) ||
        XprsLineLane.instance.connectedTo(call) ||
        rns.stationInReach(call) ||
        rns.reachableByCallsign(call);
  }

  /// Hand a COPY of our own publication to the archivers this operator chose
  /// (XPRS.md 12: "a station keeps its own publications and hands a COPY to
  /// the archivers its operator chose", 34.3, 12.3/12.4).
  ///
  /// THE CORE DOES THIS, for every publication type, and no wapp is involved
  /// or told: a wapp hands the core words, and where copies of those words are
  /// kept is a transport-and-custody decision (docs/architecture.md 1). The
  /// wapp cannot know which archivers this station named, and must not.
  ///
  /// Returns how many copies left (or were kept for the next session):
  /// none when no archiver's destination is known yet.
  ///
  /// One addressed copy per archiver, over LXMF — the lane the community hubs
  /// actually carry between their clients (12.12.1), where a broadcast
  /// announce is not cross-forwarded. Only for wires meant for everybody: mail
  /// has a `d:` and its own custody path (12.7).
  int depositArchivers(List<String> wires, {required String what}) {
    var handed = 0;
    final chosen =
        PreferencesService.instanceSync?.xprsArchivers ?? const <String>[];
    for (final wIn in wires) {
      final p = XprsPacket.parse(wIn);
      if (p == null) continue;
      // The account's record (its key, the identities it states, its
      // decoration, its preferred archives) goes to hub1 as well, the
      // primary directory every station looks a callsign up in (6.4.2).
      // So does a torrent's: its X6 is a callsign as any other, found in the
      // same directory (10.11), and its key is here.
      final f = p['f'] ?? '';
      final record = (p.type == 'identity' || p.type == 'mailbox') &&
          (XprsSelf.instance.isMine(f) ||
              (what == 'collection' && f.toUpperCase().startsWith('X6')));
      final archivers = [
        ...chosen,
        if (record && !xprsIsPrimary(XprsArchive.instance.archiverName))
          for (final a in XprsCanonical.instance.archives)
            if (!chosen.any((c) => NostrCrypto.bareCallsign(c).toUpperCase() == a)) a,
      ];
      if (archivers.isEmpty) continue;
      final d = (p['d'] ?? '').trim();
      if (d.isNotEmpty) {
        // An open group's post reaches these archivers with the group's
        // members (_sendToMembers); the file of our own goes to one of
        // them, as a Global post's does. Mail and closed groups: nothing.
        if (xprsIsOpenGroupName(d) && XprsSelf.instance.isMine(p['f'] ?? '')) {
          _placeFile(archivers, p['file'] ?? '');
        }
        continue;
      }
      // The deposit travels over Reticulum, the internet: only what its scope
      // lets onto the internet goes (XPRS.md 9.11). A Local- or Regional-room
      // message stays on the air it was said on.
      if (!xprsReachAdmits(xprsScopeReach(p), XprsReach.global)) continue;
      // Only the files of our own publications. A visitor's packet this
      // station deposits carries its reference, not its bytes: a phone
      // that re-sent every file it had fetched sent n5 its own directory
      // back every ten minutes (archiver.md).
      if (XprsSelf.instance.isMine(p['f'] ?? '')) {
        _placeFile(archivers, p['file'] ?? '');
      }
      // A visitor's packet this station deposits is relayed, and says so.
      final w = relayedBy(wIn);
      for (final call in archivers) {
        // This device's own X3 keeps it already: it is this archive.
        if (DeviceIdentity.instance.isDevice(call)) continue;
        final send = depositTo;
        if (send != null) {
          deposited++;
          handed++;
          send(call, w);
          continue;
        }
        // The socket first (XPRS.md 13.0.2): the archiver we dialled takes
        // the copy directly, and on a phone on battery this is the only way
        // a deposit leaves at all. The deposit used to go straight to LXMF,
        // which on that phone meant a path request on the radio, a failed
        // delivery and a retry ladder, every five minutes.
        if (XprsLineLane.instance.sendTo(call, w)) {
          deposited++;
          handed++;
          depositedLine++;
          continue;
        }
        // No socket and no hub: kept for the next socket or session rather
        // than asked of a Reticulum that has no path to give. Presence is
        // not kept — an observation an hour late is a lie (12.1).
        if (RnsService.instance.connectedHubs.isEmpty &&
            PowerState.instance.profile.value == PowerProfile.normal) {
          if (what != 'observation') {
            _defer(what, w);
            handed++;
          }
          continue;
        }
        final hex = RnsService.instance.lxmfDestForCallsign(call);
        // A station archiver (a server, an ESP32) is often known only on the
        // station lane: its xprs/wapp destination, bound from its announce
        // or its `lx:`, with no LXMF address under its callsign. That lane
        // carries a wire to it in one packet, so the deposit goes there.
        if (hex.isEmpty && RnsService.instance.isWappStation(call)) {
          deposited++;
          handed++;
          unawaited(RnsService.instance
              .wireToStation(call, Uint8List.fromList(utf8.encode(w)))
              .catchError((_) => false));
          continue;
        }
        if (hex.isEmpty) {
          // The archiver is named but this station has never learned where it
          // is. Worth saying — quietly, and at most once a minute — because
          // everything else about the deposit looks healthy from here.
          depositNoDest++;
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - _depositLogMs > 60000) {
            _depositLogMs = now;
            LogService.instance.add(
                'XPRS: $what not deposited — no destination known for $call '
                '($depositNoDest so far)');
          }
          continue;
        }
        // It does not answer (LxmfAway): kept, not sent into the hole again.
        if (!RnsService.instance.lxmfAnswers(hex)) {
          if (what != 'observation') {
            _keepForAway(hex, w);
            handed++;
          }
          continue;
        }
        deposited++;
          handed++;
        unawaited(RnsService.instance
            .sendLxmf(destHex: hex, title: 'xprs', content: w)
            .catchError((_) => false));
      }
    }

    return handed;
  }

  /// A `t:status` (section 27), BUILT: signed, split if it must be, and named.
  ///
  /// Composing is synchronous and airing is not, and the difference is what a
  /// screen lives on. A person who posts should see their words at once; what
  /// happens next — bearers, retries, the archivers this station deposits with
  /// — is the core's business and takes as long as it takes. So the caller
  /// gets the section 5 identifier the moment the packet EXISTS, shows its own
  /// row keyed on it, and the copy that comes back off the air (or out of the
  /// spool at the next flush) collapses onto the same id.
  ///
  /// This is the seam `XprsSend` already draws for messages ("Returns as soon
  /// as the packet exists. Airing it is the publisher's"); a status had none,
  /// so the Social feed could only show a post once the archive's 20-second
  /// flush timer had run.
  ///
  /// `wires` is empty when there is nothing to publish (no profile callsign,
  /// empty text); `id` is then empty too.
  ///
  /// [withdraw]: take one of this station's statuses back (XPRS.md 7.8.2),
  /// `r:<id> remove:status` with no words.
  ({List<String> wires, String id}) composeStatus(String text,
      {String? mood, String? scope, String? replyTo, String? editOf, String? withdraw}) {
    final gone = (withdraw ?? '').trim().toLowerCase();
    final body = gone.isEmpty ? text.trim() : '';
    final call =
        (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
    if ((body.isEmpty && gone.isEmpty) || call.isEmpty) {
      refused++;
      LogService.instance.add(
          'XPRS: status not published — ${body.isEmpty ? "empty" : "no profile callsign yet"}');
      return (wires: const [], id: '');
    }

    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';

    final built = _statusFor(call.toUpperCase(), ts, body,
        mood: mood, scope: scope, replyTo: gone.isEmpty ? replyTo : gone,
        editOf: editOf, withdraw: gone.isNotEmpty);
    if (built.wires.isEmpty) {
      refused++;
      return (wires: const [], id: '');
    }
    final lift = built.lift;
    if (lift.hasPreview) {
      XprsSend.airFileCompanion(call.toUpperCase(), '', built.id, lift);
    }
    if (lift.found) {
      XprsSend.onFileShared?.call(lift.file!, '', original: lift.original);
    }
    return (wires: built.wires, id: built.id);
  }

  /// [composeStatus] for somebody else, [call], who signs with [key]: a person
  /// logged in on this station. A picture stays the token it is (the station
  /// holds the file); nothing is handed on here.
  ({List<String> wires, String id}) composeStatusAs(String call, BigInt key, String text,
      {String replyTo = '', String editOf = '', String withdraw = ''}) {
    final body = withdraw.isEmpty ? text.trim() : '';
    if (body.isEmpty && withdraw.isEmpty) return (wires: const [], id: '');
    final b = _statusFor(call.toUpperCase(), xprsNowTs(), body,
        replyTo: withdraw.isEmpty ? replyTo : withdraw,
        editOf: editOf,
        withdraw: withdraw.isNotEmpty,
        signingKey: key);
    return (wires: b.wires, id: b.id);
  }

  /// The wires of one status, built and signed, and the file it carries.
  ///
  /// A picture is a field beside the words, never caption text (XPRS.md
  /// 7.7.7), and one too large for the packet lane travels as its preview
  /// with a companion `t:file` naming the original. The same lift, companion
  /// and hand-off every other sender uses (XprsSend): three shared functions,
  /// so a status cannot drift from a message.
  ({List<String> wires, String id, XprsFileLift lift}) _statusFor(
      String call, String ts, String body,
      {String? mood,
      String? scope,
      String? replyTo,
      String? editOf,
      bool withdraw = false,
      BigInt? signingKey}) {
    final lift = xprsLiftFile(body);
    var head = _statusHead(call, ts, lift,
        mood: mood, scope: scope, replyTo: replyTo, editOf: editOf);
    if (withdraw) head = head.with_('remove', 'status');
    final built =
        _compose(head, lift.text, signingKey: signingKey);
    if (built.wires.isEmpty || built.whole == null) {
      return (wires: const [], id: '', lift: lift);
    }
    return (wires: built.wires, id: xprsIdentifier(built.whole!), lift: lift);
  }

  /// The fields of a status before its words, the file lifted out of them.
  XprsPacket _statusHead(String call, String ts, XprsFileLift lift,
      {String? mood, String? scope, String? replyTo, String? editOf}) {
    // A reply names its parent (section 16, the same `r:` a reaction uses).
    final parent = (replyTo ?? '').trim().toLowerCase();
    // A correction names the ORIGINAL it corrects, never an earlier edit
    // (XPRS.md 7.8.1); its twelve bytes count against the limit like any field.
    final original = (editOf ?? '').trim().toLowerCase();
    return XprsPacket.of({
      't': 'status',
      'f': call,
      'ts': ts,
      'file': lift.found ? lift.file : null,
      'size': lift.found ? lift.size?.toString() : null,
      'mood': mood?.trim().toLowerCase(),
      'scope': scope?.trim(),
      'r': parent,
      'edit': RegExp(r'^[0-9a-f]{6}$').hasMatch(original) ? original : null,
    });
  }

  /// Bytes left in ONE packet for a status of [text] (its `file:` token
  /// included) from this profile; below zero it would need parts. What a
  /// feed that keeps a post to one packet counts down from: a picture takes
  /// its real share (`file:` and `size:` as aired), not a guess. Built the
  /// way [composeStatus] builds it, with a signature of the real length in
  /// place of signing (no crypto per keystroke). [nostrSigned]: the post is
  /// signed in the second form (6.1.3) by a NOSTR signer, as a browser
  /// extension on a web page does; that signature is 20 bytes longer.
  int statusRoom(String text,
      {String? replyTo, String? editOf, String? callsign, bool nostrSigned = false}) {
    final call = (callsign ??
            ProfileService.instance.activeProfile?.wireCallsign ??
            'X1AAAA')
        .trim()
        .toUpperCase();
    final body = text.trim();
    final lift = xprsLiftFile(body);
    final head = _statusHead(call.isEmpty ? 'X1AAAA' : call, '2026-01-01_00:00:00', lift,
        replyTo: replyTo, editOf: editOf);
    final words = lift.text;
    final p = words.isEmpty ? head : head.with_('m', words);
    final sig = nostrSigned ? _nostrSigChars : _sigChars;
    // What is left for words: with none yet, the ` m:` the first one brings
    // is already counted, so the count drops by one per letter from the start.
    return XprsPacket.maxBytes -
        p.with_('sig', 'x' * sig).byteLength -
        (words.isEmpty ? 3 : 0);
  }

  /// A signature's length on the wire (what [_compose] reserves too).
  static const int _sigChars = 60;

  /// A 6.1.3 signature (BIP-340, 64 bytes) in base85: what a browser
  /// extension's NOSTR signer puts in `sig:`.
  static const int _nostrSigChars = 80;

  /// Test seam: the wires [composeStatus] would air for [text] from [call].
  @visibleForTesting
  List<String> debugStatusWires(String call, String text,
          {String ts = '2026-10-06_12:00:00',
          BigInt? signingKey,
          String? editOf,
          String? replyTo,
          String? withdraw}) =>
      _statusFor(call, ts, withdraw == null ? text.trim() : '',
              signingKey: signingKey,
              editOf: editOf,
              replyTo: withdraw ?? replyTo,
              withdraw: withdraw != null)
          .wires;

  /// Publish a `t:status` (section 27). Returns per-bearer outcomes:
  /// 'sent' | 'refused' | 'inactive' | 'scope' — empty map when nothing
  /// could be published at all (no profile, empty text).
  Future<Map<String, String>> publishStatus(String text,
      {String? mood, String? scope, String? replyTo}) async {
    final wires = composeStatus(text, mood: mood, scope: scope, replyTo: replyTo).wires;
    if (wires.isEmpty) return const {};

    return airStatus(wires);
  }

  /// Air an already-composed status and file it locally. Split out so a caller
  /// that needs the identifier first ([composeStatus]) airs the very same
  /// wires rather than building a second packet with a second timestamp.
  Future<Map<String, String>> airStatus(List<String> wires) async {
    final air = await _fanOut(wires, slot: 'status');
    final report = air.report;
    final carriedBy = air.carriedBy;

    // Push to the always-on archivers this operator CHOSE (12.3, 12.4).
    //
    // A public wire goes out as a broadcast announce, and the community hubs
    // do not cross-forward those between their own clients -- so a station
    // whose neighbours are all on the far side of the internet published into
    // silence. An always-on archiver is the one place that holds everything
    // everybody said (12.9.4), which is what makes Global chat global: every
    // other station pulls it from there. Pushing is one addressed copy per
    // configured archiver, on the lane the hubs do carry (12.12.1), and only for
    // wires meant for everybody -- mail has a d: and its own custody path.
    depositArchivers(wires, what: 'status');

    // Our own publication enters our own spool whether or not a radio took
    // it. A cmd:history asked of the author must be able to replay the author
    // (section 12.5), and the words exist either way: this used to be gated on
    // `carriedBy != null`, so a status composed with no bearer active was
    // never stored, never shown, and reported no error. The bearer records
    // what actually carried it, or `none` when nothing did — an honest row
    // rather than an absent one.
    //
    // Written once per wire AFTER the send loop, deliberately: the ON CONFLICT
    // clause in the archive does not update `bearer` and does increment
    // `heard`, so recording first and amending later would leave the bearer
    // empty and count one packet as heard twice.
    for (final w in wires) {
      XprsIngest.own(w, bearer: carriedBy ?? 'none');
    }

    published++;
    LogService.instance.add('XPRS: status (${wires.length} part'
        '${wires.length == 1 ? "" : "s"}) — ${report.entries.map((e) => "${e.key}:${e.value}").join(", ")}');
    return report;
  }

  /// Publish this station's `t:mailbox hold:` declaration (section 13.12):
  /// the stations mail for us should be left with, in preference order.
  /// MUST be signed -- a forged declaration steals mail, so with no signing
  /// key nothing is aired and the log says why. Returns per-bearer outcomes.
  Future<Map<String, String>> publishMailboxDecl(String holdCsv) async {
    final call =
        (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
    final hold = holdCsv
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .join(',');
    if (call.isEmpty || hold.isEmpty) return const {};

    final wires = await xprsComposeAway(() => mailboxWires(hold));
    if (wires.isEmpty) {
      if (xprsProfileScalar() == null) {
        LogService.instance.add(
            'XPRS: mailbox declaration NOT aired — no signing key, and an '
            'unsigned one must be ignored (13.12)');
      }
      return const {};
    }

    // Its OWN slot. This used to fall through to the bearer-side default,
    // `status`, and a slot is a rotation key on BLE5 — one frame per slot — so
    // a mailbox declaration evicted the discovery beacon from the air.
    final air = await _fanOut(wires, slot: 'mailbox');
    final report = air.report;
    // Filed here whether a bearer took it or not: a server has none that
    // counts, so the declaration of hub1 stood in no archive and no other
    // archive could learn who stands in for it (6.4.2; found 2026-12-29).
    for (final w in wires) {
      XprsIngest.own(w, bearer: air.carriedBy ?? 'none');
    }
    // And a copy addressed to every archive it names: the declaration is
    // their admission ticket (13.12) and what tells each one who else holds
    // the same person (12.9.9). Aired alone it reached the hub and whoever
    // gossiped it on; an archive behind another hub learned it was chosen
    // hours later, and held nothing for that person until then (measured:
    // a desktop's second archive, 2026-12-19).
    if (XprsCanonical.instance.knowing?.call() case final f?) await f;
    final handed = depositArchivers(wires, what: 'mailbox');
    if (handed > 0) report['archives'] = '$handed';
    LogService.instance.add('XPRS: mailbox hold:$hold — '
        '${report.entries.map((e) => "${e.key}:${e.value}").join(", ")}');
    return report;
  }

  /// Announce the key this callsign signs with (section 9.3).
  ///
  /// Until this existed no station could check a single signature of ours, so
  /// every packet we sent read `unverified` and every station metered us as a
  /// stranger — two history replays an hour instead of six (section 31.2).
  ///
  /// MUST be self-signed. The signature proves we hold the private half, which
  /// is not circular (section 9.3): without one, anybody can rebroadcast our
  /// callsign with our real key and whatever else they like attached. Both
  /// station firmwares drop an identity whose signature does not verify
  /// against the `k:` it carries, so an unsigned one binds nothing anywhere
  /// and is not aired.
  ///
  /// Deliberately carries NO `scope:`, so it is global and rides every active
  /// bearer. A key binding is not a local fact.
  ///
  /// `nick:` is deliberately omitted: the binding is repeated often and kept
  /// small (XPRS.md 6.3.2); the name travels in the decoration.
  Future<Map<String, String>> publishIdentity() async {
    final profile = ProfileService.instance.activeProfile;
    // wireCallsign, NOT callsign: this is the binding of section 6.4.2, and
    // the name it declares has to be the one our packets actually carry in
    // `f:`. Reading the derived name here aired `t:identity f:X16JK8` from a
    // station whose every other packet said CT1ABC, so no peer could check a
    // single signature of ours and the licensed callsign was bound to
    // nothing.
    //
    // And EVERY issued callsign the operator holds, not only the active one:
    // a conversation may keep another (XprsSelf), and a peer can check its
    // signatures only against a binding it has heard. One packet per name,
    // each in its own rotation slot -- one shared slot would leave only the
    // last of them on the air.
    final active = (profile?.wireCallsign ?? '').trim().toUpperCase();
    final npub = (profile?.npub ?? '').trim();
    if (active.isEmpty || !npub.startsWith('npub1')) return const {};
    final names = <String>[
      active,
      for (final c in profile!.heldLicences)
        if (c != active) c,
    ];
    final report = <String, String>{};
    for (final call in names) {
      // Claimed here as well as with the statements: this station never
      // hears its own binding, and a move to a longer label (6.4.2) must
      // give up the short one at once, not at the next statement.
      XprsPeople.instance.claimCallsign(npub, call);
      report.addAll(await _publishIdentityAs(call, npub,
          slot: call == active ? 'identity' : 'identity:$call'));
    }
    // The device's own X3 rides the same cadence: its observation and its
    // policy answer are signed with its key, and a peer checks them only
    // against a binding it has heard.
    await publishDeviceIdentity();
    return report;
  }

  /// The key binding of this device's X3 (DeviceIdentity), aired and kept.
  /// Nothing when the device is the profile itself (a headless station).
  Future<Map<String, String>> publishDeviceIdentity() async {
    final dev = DeviceIdentity.instance;
    final active = NostrCrypto.bareCallsign(
            ProfileService.instance.activeProfile?.wireCallsign ?? '')
        .toUpperCase();
    if (!dev.ready) return const {};
    final report = <String, String>{};
    final wire = dev.callsign == active
        ? null
        : (await xprsComposeAway(() => [deviceIdentityWire()])).firstOrNull;
    if (wire != null) {
      final air = await _fanOut([wire], slot: 'identity:device');
      XprsIngest.own(wire, bearer: air.carriedBy ?? 'none');
      report.addAll(air.report);
    }
    // Which Reticulum identity this device answers on, said by its X3. Rare
    // like the other statements: when it changed, else once a day.
    // Signed only when it is to be aired: it was signed at every airing
    // and thrown away (0.8% of TANK2's main isolate, 2026-12-09).
    final h = RnsService.instance.identityHex ?? '';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final due = h != _retStated || nowMs - _retStatedAt > 24 * 3600 * 1000;
    // Noted before it is signed: a second airing meanwhile does not say it too.
    final was = _retStated, wasAt = _retStatedAt;
    if (due) {
      _retStated = h;
      _retStatedAt = nowMs;
    }
    final ret = due ? (await xprsComposeAway(() => [deviceReticulumWire()])).firstOrNull : null;
    if (due && ret == null) {
      _retStated = was;
      _retStatedAt = wasAt;
    }
    if (ret != null) {
      final air = await _fanOut([ret], slot: 'identity:reticulum');
      XprsIngest.own(ret, bearer: air.carriedBy ?? 'none');
      report.addAll(air.report);
    }
    return report;
  }

  String _retStated = '';
  int _retStatedAt = 0;

  /// This device's Reticulum identity, stated and signed by its X3 (6.3.3,
  /// `idtype:reticulum`): how a station that never heard the device's
  /// announce (a client of another hub) learns which identity to ask a path
  /// for (RnsService.reachIdentity). Null before both are up.
  String? deviceReticulumWire({String? ts}) {
    final dev = DeviceIdentity.instance;
    final h = RnsService.instance.identityHex;
    if (!dev.ready || h == null || h.isEmpty) return null;
    return composeIdentityStatement(
        call: dev.callsign,
        idtype: XprsIdType.reticulum,
        values: [h],
        ts: ts ?? xprsNowTs(),
        signingKey: dev.scalar);
  }

  /// [publishDeviceIdentity]'s wire without airing it, for a deposit.
  ///
  /// It carries the device's place ([place]): the `X3` is where the phone is,
  /// and it is the device that keeps others' messages (the archiver), so a
  /// map finds the archiver where its owner shares the phone's place, the
  /// same square and only while they do (XprsSharedPosition).
  String? deviceIdentityWire() {
    final dev = DeviceIdentity.instance;
    if (!dev.ready) return null;
    return identityWire(dev.callsign, dev.npub,
        key: dev.scalar, place: _place, placeAcc: _placeAcc);
  }

  /// Leave this station's signed key binding with its archivers (12.12.1:
  /// an identity announcement is one of the two lanes a shared transport is
  /// sure to carry, and the deposit is the addressed form of it). Without it
  /// an archiver that never shared a radio with us holds our `hears:` claim
  /// as a signature it cannot check, which 12.9.4 says feeds nothing.
  /// [depositIdentity] at most every half hour (29.1's cadence), whoever
  /// asks: the identity airing's tick, which every device runs, and the
  /// hears report, which only a device with a radio heard sends. Riding the
  /// report alone, a desktop with no radio never deposited, and its archiver
  /// kept the Reticulum identity it had before its profile existed: every
  /// visit asked a path to a dead key (bench 2026-12-09).
  void depositIdentityDue({int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (now - _identityDepositMs < 1800000) return;
    _identityDepositMs = now;
    unawaited(depositIdentity());
  }

  int _identityDepositMs = 0;

  Future<void> depositIdentity() async {
    final wires = (await xprsComposeAway(
            () => [ownIdentityWire(), deviceIdentityWire(), deviceReticulumWire()]))
        .toSet()
        .toList();
    if (wires.isEmpty) return;
    if (XprsCanonical.instance.knowing?.call() case final f?) await f;
    depositArchivers(wires, what: 'identity');
  }

  /// The signed key binding of section 9.3 for [call], as one wire, or null
  /// with no signing key or a packet that does not fit. The ONE builder:
  /// the airing, the deposit and the line-up handshake all send this.
  ///
  /// [place] is a place as [setPlace] keeps it (`pos` with its `acc:`),
  /// `''` for "none any more" (`pos:-`), or null to leave it out.
  String? identityWire(String call, String npub,
      {String? ts, BigInt? key, String? place, int placeAcc = 0}) {
    var p = XprsPacket.of({
      't': 'identity',
      'f': call.toUpperCase(),
      'ts': ts ?? xprsNowTs(),
      'k': npub,
      ..._placeFields(place, placeAcc),
    });
    final d = key ?? xprsProfileScalar();
    if (d == null) return null;
    p = xprsSign(p, d);
    return p.fits ? p.encode() : null;
  }

  /// The signed key binding of [call], this person or this device; null when it
  /// is neither.
  String? bindingWireOf(String call) => DeviceIdentity.instance.isDevice(call)
      ? deviceIdentityWire()
      : XprsSelf.instance.isMine(call)
          ? ownIdentityWire()
          : null;

  /// [identityWire] for the active profile's own wire callsign, or null
  /// (no profile, no npub, no key).
  String? ownIdentityWire() {
    final profile = ProfileService.instance.activeProfile;
    final call = (profile?.wireCallsign ?? '').trim();
    final npub = (profile?.npub ?? '').trim();
    if (call.isEmpty || !npub.startsWith('npub1')) return null;
    return identityWire(call, npub);
  }

  /// The signed `t:mailbox hold:` declaration (13.12) naming [holdCsv], as
  /// one wire or as many as the list needs; none with no callsign, an empty
  /// list or no signing key.
  ///
  /// This device's X3 says the same of itself, signed with its own key: whoever
  /// wants something of the device leaves the ask with those archives
  /// (XprsKnock). Its own name is not in its list.
  List<String> mailboxWires(String holdCsv) {
    final call =
        (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
    final hold = holdCsv
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toList();
    final d = xprsProfileScalar();
    if (call.isEmpty || hold.isEmpty || d == null) return const [];
    final ts = xprsNowTs(), since = xprsMailboxSince();
    List<String> of(String me, List<String> hold, BigInt key) => [
          for (final l in XprsMailbox.pieces(hold, self: me, since: since))
            xprsSign(
                XprsPacket.of({
                  't': 'mailbox', 'f': me, 'ts': ts, ...xprsArchiveFields(l.join(',')), 'since': since,
                }),
                key).encode()
        ];
    final me = call.toUpperCase(), dev = DeviceIdentity.instance;
    final key = dev.ready && !dev.isDevice(me) ? dev.scalar : null;
    return [
      ...of(me, hold, d),
      if (key != null)
        ...of(dev.callsign, [for (final h in hold) if (!dev.isDevice(h)) h], key),
    ];
  }

  Future<Map<String, String>> _publishIdentityAs(String call, String npub,
      {required String slot}) async {
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';

    final wire = (await xprsComposeAway(() => [identityWire(call, npub, ts: ts)])).firstOrNull;
    if (wire == null) {
      if (xprsProfileScalar() == null) {
        LogService.instance.add(
            'XPRS: identity NOT aired — no signing key (locked profile?), and '
            'an unsigned identity binds nothing (9.3)');
      }
      return const {};
    }

    final air = await _fanOut([wire], slot: slot);
    final report = air.report;
    final carriedBy = air.carriedBy;
    // 'none' rather than skipping: a period where the identity reached nobody
    // is a fact worth having in the spool.
    XprsIngest.own(wire, bearer: carriedBy ?? 'none');
    LogService.instance.add('XPRS: identity $call k:${npub.substring(0, 12)}… '
        '— ${report.entries.map((e) => "${e.key}:${e.value}").join(", ")}');
    return report;
  }

  /// The most a decoration packet may take: the format's packet, 250 bytes
  /// on every transport (XPRS.md section 4, one BLE5 extended advertisement).
  static const int decorationFrameMax = XprsPacket.maxBytes;

  /// The web address where this station serves the web chat to visitors
  /// (6.3.2 `url:`), set by the host (the server's public-name service).
  /// Null: this station never named one, so the field is not stated at all.
  /// Empty: it had one and has none now, stated as `url:-`.
  String? get publicUrl => _publicUrl;
  String? _publicUrl;

  /// The host found (or lost: null) the address visitors reach it at. A
  /// change goes on the air at once as a decoration.
  void setPublicUrl(String? url) {
    final u = url?.trim() ?? '';
    final next = u.isNotEmpty ? u : (_publicUrl == null ? null : '');
    if (next == _publicUrl) return;
    _publicUrl = next;
    unawaited(publishDecoration());
  }

  /// Where the station says it is, as its decoration carries it (6.3.2
  /// `pos:` and `acc:`, 15.1): the administrator's choice from the page
  /// (the web chat's `pos` and `acc` settings). Null: never named, the field
  /// is not stated. Empty: it had one and has none now, stated as `pos:-`.
  /// Its `acc:` is [placeAcc] (0: not stated).
  String? get place => _place;
  String? _place;
  int get placeAcc => _placeAcc;
  int _placeAcc = 0;

  /// The administrator set (or cleared: [pos] empty) the station's place. A
  /// change goes on the air at once as a decoration.
  void setPlace(String pos, int acc) {
    final p = pos.trim();
    final next = p.isNotEmpty ? p : (_place == null ? null : '');
    final nextAcc = p.isNotEmpty && acc > 0 ? acc : 0;
    if (next == _place && nextAcc == _placeAcc) return;
    _place = next;
    _placeAcc = nextAcc;
    unawaited(publishDecoration());
    // The device's own binding carries it too (the archiver on a phone).
    unawaited(publishDeviceIdentity());
  }

  /// The fields a place states (6.3.2 `pos:` and `acc:`, 15.1): none for
  /// null, `pos:-` for '' (none any more), else `pos:` with `acc:` when
  /// [acc] is above zero.
  static Map<String, String?> _placeFields(String? place, int acc) => {
        if (place != null) 'pos': place.isEmpty ? '-' : place,
        if (place != null && place.isNotEmpty && acc > 0) 'acc': '$acc',
      };

  /// The decoration of section 6.3.2, COMPOSED: `nick:`, `file:`, `url:` and
  /// `m:`, signed, as one packet when all fit [decorationFrameMax] and split
  /// when they do not: nick and picture first (with the address when it still
  /// fits), the address alone if not, the description alone.
  ///
  /// Every field is always stated, with `-` for "none": the section keeps,
  /// per field, the value from the newest announcement that CARRIED it, so a
  /// field left out means "unchanged" and only `-` can take a picture back.
  ///
  /// [url] is the web chat's address, `''` for "none any more" (`url:-`), or
  /// null to leave the field out (a station that never served one).
  /// [fileToken] is `file:<sha>.<ext>`, or empty for no picture. Pure: the
  /// caller supplies the time and the key, so a test has no profile to fake.
  /// Empty when there is nothing that can be signed, because an unsigned
  /// decoration is a claim by nobody (6.3.1) and binds nothing anywhere.
  static List<String> composeDecoration({
    required String call,
    required String nick,
    required String fileToken,
    required String about,
    required String ts,
    required BigInt? signingKey,
    String? url,
    String? place,
    int placeAcc = 0,
    String? key,
    bool groupName = false,
  }) {
    final c = call.trim().toUpperCase();
    if (c.isEmpty || signingKey == null) return const [];
    // A group's name is a `name`, a person's a `nick` (XPRS.md 4.3, 10.1).
    var n = groupName ? xprsGroupName(nick) : xprsNickValue(nick);
    final ref = fileToken.startsWith('file:') ? fileToken.substring(5) : '';
    final f = ref.isEmpty ? '-' : ref;
    final m = about.replaceAll(RegExp(r'\s+'), ' ').trim();
    String? signed(Map<String, String?> head, {String? body}) =>
        xprsSign(XprsPacket.of({...head, 'm': body}), signingKey).encode();

    int bytes(String w) => utf8.encode(w).length;
    // A group's identity names the admin's key that signs it (XPRS.md 10.1).
    final env = <String, String?>{'t': 'identity', 'f': c, 'ts': ts, 'k': key};
    // The address and the place travel together: with the name and the
    // picture when they fit, else in a packet of their own.
    final u = <String, String?>{
      'url': url == null
          ? null
          : (url.isEmpty ? '-' : url.replaceAll(RegExp(r'\s'), '')),
      ..._placeFields(place, placeAcc),
    }..removeWhere((_, v) => v == null || v.isEmpty);
    // A group's name is what its folder is called, so it is never shortened
    // for its picture: what does not fit beside it goes in a packet of its
    // own (6.3.2: an identity carries any subset of the fields).
    var apart = false;
    Map<String, String?> named() => {
          ...env,
          'nick': n.isEmpty ? '-' : n,
          'file': apart ? null : f,
        };
    // The whole decoration in one packet, when the smallest controller takes it.
    final whole = signed({...named(), ...u}, body: m.isEmpty ? '-' : m);
    if (whole != null && bytes(whole) <= decorationFrameMax) return [whole];
    // Otherwise the picture and the name, shortening the name until it fits.
    String? pic;
    if (groupName && ref.isNotEmpty) {
      final both = signed(named());
      if (both != null && bytes(both) > decorationFrameMax) {
        apart = true;
        pic = signed({...env, 'file': f});
      }
    }
    String? a;
    while (true) {
      a = signed(named());
      if (a == null) return const [];
      if (bytes(a) <= decorationFrameMax) break;
      if (n.isEmpty) return const [];
      final r = n.runes.toList();
      n = r.length > 1 ? String.fromCharCodes(r.sublist(0, r.length - 1)) : '';
    }
    // The address with them if it still fits, else in a packet of its own.
    String? alone;
    if (u.isNotEmpty) {
      final withUrl = signed({...named(), ...u});
      if (withUrl != null && bytes(withUrl) <= decorationFrameMax) {
        a = withUrl;
      } else {
        alone = signed({...env, ...u});
        if (alone != null && bytes(alone) > XprsPacket.maxBytes) alone = null;
      }
    }
    // And the description on its own, trimmed to the format's 250 bytes.
    var body = m.isEmpty ? '-' : m;
    String? b;
    while (true) {
      b = signed(env, body: body);
      if (b == null) return [a, ?pic, ?alone];
      if (bytes(b) <= XprsPacket.maxBytes) break;
      final cut = utf8.decode(utf8.encode(body).sublist(0, utf8.encode(body).length - 4),
          allowMalformed: true);
      body = cut.replaceAll('�', '').trimRight();
      if (body.isEmpty) return [a, ?pic, ?alone];
    }
    return [a, ?pic, ?alone, b];
  }

  /// One identity statement (6.3.3): the identities of ONE kind, signed, to
  /// go as far as [scope]. [values] empty withdraws the kind (`data:-`). A
  /// set that does not fit a packet is cut to its first ones: the newest
  /// packet of a kind replaces the kind, so there is no second packet to
  /// continue in. Pure. Null when there is nothing that can be signed, or
  /// the kind or a value is not something a field can carry.
  static String? composeIdentityStatement({
    required String call,
    required String idtype,
    required List<String> values,
    required String ts,
    required BigInt? signingKey,
    String scope = '',
    String? key,
  }) {
    final c = call.trim().toUpperCase();
    final type = idtype.trim().toLowerCase();
    if (c.isEmpty || signingKey == null) return null;
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(type)) return null;
    final set = <String>[];
    for (final raw in values) {
      // A field's value has no spaces, and a comma separates the set.
      final v = raw.trim();
      if (v.isEmpty || v == '-' || v.contains(RegExp(r'[\s,]'))) continue;
      if (!set.contains(v)) set.add(v);
    }
    final sc = scope.trim();
    while (true) {
      final p = xprsSign(
          XprsPacket.of({
            't': 'identity',
            'f': c,
            'ts': ts,
            // A group's statement names its admin's key (10.1).
            'k': key,
            'scope': sc.isEmpty || sc.toLowerCase() == 'global' ? null : sc,
            'idtype': type,
            'data': set.isEmpty ? '-' : set.join(','),
          }),
          signingKey);
      final w = p.encode();
      if (utf8.encode(w).length <= XprsPacket.maxBytes) return w;
      if (set.length <= 1) return null;
      set.removeLast();
    }
  }

  /// Per `idtype:`, the identities of that kind this device holds for the
  /// person (the Telegram account it is logged in to), wired by whoever
  /// holds them. Stated with the profile's own (6.3.3).
  static final Map<String, List<String>? Function()> ownIdentities = {};

  /// Said again with the daily decoration, wired by whoever holds it: an
  /// archive may have dropped its copy (XprsLogin).
  static final Set<Future<void> Function()> withDecoration = {};

  /// What this station last stated per kind, so an unchanged set is aired
  /// with the daily decoration and not on every profile save.
  final Map<String, String> _statedLast = {};

  /// State this person's other identities (6.3.3), one packet per kind: the
  /// issued callsigns they hold, and what they entered on their profile,
  /// each as far as they chose. A kind they removed is withdrawn once.
  /// Rare, like the decoration it goes out with.
  Future<int> publishIdentities() async {
    final profile = ProfileService.instance.activeProfile;
    final key = xprsProfileScalar();
    if (profile == null || key == null) return 0;
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
    // This station never hears its own identity packet: it claims its own
    // callsign and issued callsigns here, as it does everybody else's on
    // hearing theirs. A refusal means another key holds the callsign
    // (XprsPeople.heldByAnother says so to the screen, and
    // XprsSelf.longerLabel names the way out).
    for (final c in [profile.wireCallsign, ...profile.heldLicences]) {
      XprsPeople.instance.claimCallsign(profile.npub, c);
    }
    final sets = <StatedIdentities>[
      if (profile.heldLicences.isNotEmpty)
        StatedIdentities(XprsIdType.licence, profile.heldLicences),
      for (final i in profile.identities)
        if (i.type != XprsIdType.licence) i,
    ];
    // The accounts this device proves by holding them (a Telegram session):
    // stated like the profile's, and withdrawn when the account is gone.
    for (final e in ownIdentities.entries) {
      if (sets.any((s) => s.type == e.key)) continue;
      final v = e.value();
      if (v != null && v.isNotEmpty) sets.add(StatedIdentities(e.key, v));
    }
    // And this device being logged in to it is the account saying so.
    for (final e in ownIdentities.entries) {
      for (final v in e.value() ?? const <String>[]) {
        XprsPeople.instance.named(e.key, v, profile.npub);
      }
    }
    // On this device its owner's word about their own nodes is enough; elsewhere
    // the node says it itself (XprsIndex.whoIs).
    for (final i in profile.identities) {
      if (!xprsNetworkRules(i.type).readsRoom) continue;
      for (final v in i.values) {
        XprsPeople.instance.named(i.type, v, profile.npub);
      }
    }
    // A kind stated before and no longer on the profile is withdrawn.
    for (final was in _statedLast.keys.toList()) {
      if (!sets.any((s) => s.type == was)) {
        sets.add(StatedIdentities(was, const []));
      }
    }
    var aired = 0;
    for (final s0 in sets) {
      // Every account a person links is public (6.3.3, the directory,
      // 2026-12-21): it goes to hub1 and to anybody who looks the callsign
      // up. Only a board's radio address, which a machine fills in and which
      // helps nobody out of range of it, stays as near as its kind says.
      final s = s0.type == XprsIdType.ble || s0.type == XprsIdType.wlan
          ? s0
          : StatedIdentities(s0.type, s0.values, scope: 'global');
      final before = _statedLast[s.type];
      final wire = (await xprsComposeAway(() => [
            composeIdentityStatement(
                call: profile.wireCallsign,
                idtype: s.type,
                values: s.values,
                ts: ts,
                signingKey: key,
                scope: s.scope)
          ]))
          .firstOrNull;
      if (wire == null) continue;
      await publishWire(wire, slot: 'identity:${s.type}');
      aired++;
      if (s.values.isEmpty) {
        _statedLast.remove(s.type);
      } else {
        _statedLast[s.type] = '${s.scope}|${s.values.join(',')}';
      }
      // A list of issued callsigns is worth nothing without the binding of
      // each (6.4.2): with a new one on it they are said again, also when
      // the person goes on speaking as their X1.
      if (s.type == XprsIdType.licence && s.values.isNotEmpty && before != _statedLast[s.type]) {
        await publishIdentity();
      }
      // Our own record says the same as everybody else's will.
      XprsPeople.instance.stated(profile.npub, s.type,
          s.values.isEmpty ? '-' : s.values.join(','),
          tsMs: now.millisecondsSinceEpoch, scope: s.scope);
    }
    return aired;
  }

  /// Put this station's decoration on the air (6.3.2): the nickname, the
  /// picture and the description from the active profile, under the name the
  /// station transmits with. Rare by design ("the decoration is larger and
  /// changes once a year"): on a change, and once a day, never on every key
  /// beacon. Deposited with the archivers like any publication, so a follower
  /// who was away recovers it from them (`kind:identity`).
  Future<Map<String, String>> publishDecoration() async {
    final profile = ProfileService.instance.activeProfile;
    if (profile == null) return const {};
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
    final wires = await xprsComposeAway(() => composeDecoration(
          call: profile.wireCallsign,
          nick: profile.nickname,
          fileToken: profile.avatar.startsWith('file:') ? profile.avatar : '',
          about: profile.description,
          ts: ts,
          signingKey: xprsProfileScalar(),
          url: _publicUrl,
          place: _place,
          placeAcc: _placeAcc,
        ));
    if (wires.isEmpty) return const {};
    final air = await _fanOut(wires, slot: 'decoration');
    for (final w in wires) {
      XprsIngest.own(w, bearer: air.carriedBy ?? 'none');
    }
    if (XprsCanonical.instance.knowing?.call() case final f?) await f;
    depositArchivers(wires, what: 'decoration');
    // The other identities travel on the same rare schedule (6.3.3), and so
    // does what else a person keeps published.
    unawaited(publishIdentities());
    for (final f in withDecoration) {
      unawaited(f());
    }
    // Said when something carried it: a station with no bearer up retries on
    // the next tick, and that is not news every five seconds (perf. 8.10).
    if (air.report.values.any((v) => v == 'sent')) {
      LogService.instance.add('XPRS: decoration ${wires.length} packet(s) '
        '${[for (final w in wires) utf8.encode(w).length].join('+')} B: '
        '${air.report.entries.map((e) => "${e.key}:${e.value}").join(", ")}');
    }
    return air.report;
  }

  /// Publish one caller-composed wire (spec/API-HTTP.md send semantics):
  /// validate section 4 syntax, sign it when it speaks as this station and
  /// carries no sig, apply the scope rules, air on every active bearer and
  /// spool our own copy. The caller owns the content.
  ///
  /// [slot] keeps concurrent publishes in separate advert rotation entries.
  /// It defaults to the packet's own type and destination, so two asks to two
  /// stations no longer overwrite each other and neither touches the status
  /// slot. Pass one explicitly only to group wires deliberately.
  /// Put one caller-composed wire on every bearer that will take it.
  ///
  /// [verbatim] is for a wire this station did not write: a history replay
  /// re-airs the AUTHOR's packet, byte for byte, with the author's own
  /// signature (25.2.1, 12.2). Two things that are right for our own words
  /// are wrong for someone else's, and both are skipped:
  ///   - signing. The wire's identifier is derived from its bytes, so adding
  ///     a signature to a stored record renames it, and the asker's `until:`
  ///     continuation would then be paging a record nobody else has.
  ///   - filing it as ours. It is already in the spool as something we HEARD;
  ///     re-entering it through [XprsIngest.own] would claim authorship of
  ///     another station's packet.
  /// The exact wire the last [publishWire] put on the bearers -- signed
  /// when signing applied. For a caller that needs the same bytes for
  /// custody (a parked copy must match what the air carries, or the
  /// receipt's identifier will not).
  String? lastWire;

  /// Wires to a Telegram chat kept off the air (see [publishWire]).
  int foreignHeld = 0;

  /// [publishWire] for a question this device asks by itself (what is new, a
  /// directory, a key): signed on the crypto worker first. The answer to one ask
  /// brings the next, in the same turn of the thread that draws, and the two
  /// signatures held it for up to 187 ms (TANK2, 2026-12-28).
  Future<Map<String, String>> publishAsk(String wireIn, {String? slot}) {
    final w = signedAsk(wireIn);
    // Nothing to sign: it leaves in this turn, as [publishWire] does.
    return w is String
        ? publishWire(w, slot: slot)
        : w.then((s) => publishWire(s, slot: slot));
  }

  /// [wireIn] signed on the crypto worker as this device or this person, for an
  /// ask that goes several ways and has to be the same packet on each. At once
  /// when there is nothing to sign it with.
  FutureOr<String> signedAsk(String wireIn) {
    final p = XprsPacket.parse(wireIn);
    if (p == null || p.has('sig') || !xprsSignsByDefault(p)) return wireIn;
    final from = (p['f'] ?? '').toUpperCase();
    final d = XprsSelf.instance.isMine(from)
        ? xprsProfileScalar()
        : DeviceIdentity.instance.ready && DeviceIdentity.instance.isDevice(from)
            ? DeviceIdentity.instance.scalar
            : null;
    return d == null ? wireIn : xprsSignAway(p, d).then((q) => q.encode());
  }

  Future<Map<String, String>> publishWire(String wireIn,
      {String? slot,
      Duration? ttl,
      bool verbatim = false,
      /// A non-member's message to a closed group ASKING TO JOIN (10.3:
      /// "asking to join is an ordinary message to the group"). It passes the
      /// membership door; members' screens do not show it, the group's admin
      /// and moderators see it as a request.
      bool joinRequest = false,
      /// Restrict this send to the named bearers (by [XprsBearer.name]), for a
      /// peer reachable on one lane only. Null fans out as usual. The lane
      /// choice stays in the publisher; a caller only names it.
      Set<String>? onlyBearers,
      /// Force the section 12.0 path choice instead of deriving it from
      /// evidence.
      ///
      /// The caller that has better evidence than the monitor does: §12.8.1
      /// releases held mail "on the bearer X was heard on, which is the
      /// freshest possible evidence of a working path". A packet that just
      /// arrived from a station beats anything a beacon can say about it.
      ///
      /// Falls back to the fan-out like any other preference when the named
      /// bearer does not carry it.
      String? prefer,
      /// One packet, no bookkeeping, not filed as ours (see
      /// [XprsBearer.send]): a chunk of a small file is reproducible from the
      /// file, and three hundred of them are not history.
      bool datagram = false,
      /// Skip the section 12.0 path choice and air on every bearer. For a
      /// copy sent again because the first went unanswered: the silence is
      /// evidence against the path that was chosen (XprsCommandCourier).
      bool spread = false,
      /// The station an undirected wire is meant for: a record on a page of
      /// a history answer. With a live session to it, the wire is handed over
      /// there too (urgent, ahead of carried mail) as well as aired: the
      /// C61 heard TANK2's adverts too rarely to catch a replayed page
      /// (2026-12-01). The receiver takes an undirected wire handed over a
      /// session as heard (MeshCustodyDelegate.msgReceived).
      String? sessionTo}) async {
    var p = XprsPacket.parse(wireIn.trim());
    if (!datagram) {
      LogService.instance.add('XPRS: publishWire <- '
          '${p != null && xprsIsSealedCommand(p) ? 'a sealed command to ${p['d']}' : wireIn}');
    }
    if (p == null) {
      LogService.instance.add('XPRS: publishWire rejected (parse)');
      return const {};
    }
    // A chat reached over an account (XprsAccount) never goes on the air: a
    // receipt, a read mark or a reaction for one stops here.
    if (xprsNetworkRules(xprsNetworkOf(p['d'] ?? '') ?? kXprsNetwork).offAir) {
      foreignHeld++;
      return const {};
    }
    // A wapp that put a `file:` token in its own wire's `m:` gets the same
    // lift XprsSend does (§7.7): the reference becomes a field and the caption
    // stays words. A wire this station did not write (`verbatim`) and a
    // datagram chunk are left exactly as they are.
    if (!verbatim && !datagram) p = xprsLiftFileOnPacket(p);
    // WHO MAY POST IN A CLOSED GROUP IS DECIDED HERE, ONCE. 26.7 says
    // membership decides display; the sending side of that is this station
    // not airing a post to a group it does not belong to. It used to be the
    // chat wapp's check, which meant every other caller -- the HTTP API, any
    // other wapp -- aired freely. One door, every caller, and the wapp only
    // shows the answer.
    if (!joinRequest && !mayAir(p)) {
      refusedNotMember++;
      LogService.instance.add(
          'XPRS: publishWire refused (not a member of ${p['d']})');
      return const {};
    }
    // TOO LONG IS NOT THE SAME AS MALFORMED. §6.6 is the format's own answer
    // to a message that outgrows one packet, and the splitter that implements
    // it has been here all along with exactly one caller (`publishStatus`).
    // Everything else — every `hal_xprs_send` from every wapp — was refused on
    // the same line as a wire that did not parse, so a wapp with 300 bytes to
    // say had no way to say it and no way to find out why. A wapp then keeps
    // its own long-message transport, which is precisely the lane this work
    // is closing.
    final author = (p['f'] ?? '').toUpperCase();
    final selfSigned = !verbatim &&
        !datagram &&
        xprsSignsByDefault(p) &&
        !p.has('sig') &&
        XprsSelf.instance.isMine(author) &&
        xprsProfileScalar() != null;
    // Somebody else's, joined here from its parts: it leaves in parts again,
    // under its author's signature. Refused until 2026-12-23, so a long
    // message was carried on no lane of single packets, and Telegram's long
    // ones reached a group only when a member asked for its history.
    if (verbatim && !datagram && !p.fits) {
      final parts = xprsPartsOf(p);
      var report = const <String, String>{};
      for (var i = 0; i < parts.length; i++) {
        final r = await publishWire(parts[i],
            slot: '${slot ?? '${p.type}:${xprsIdentifier(p)}'}:${i + 1}',
            ttl: ttl,
            verbatim: true,
            joinRequest: joinRequest,
            onlyBearers: onlyBearers,
            prefer: prefer,
            spread: spread,
            sessionTo: sessionTo);
        if (i == 0 || !r.values.any((v) => v == 'sent')) report = r;
      }
      if (parts.isNotEmpty) return report;
    }
    if (needsParts(p, willSign: selfSigned)) {
      final parts = _splitOversize(p, verbatim: verbatim);
      if (parts.isEmpty) {
        LogService.instance.add('XPRS: publishWire rejected (cannot split)');
        return const {};
      }
      lastWire = parts.last;
      LogService.instance.add(
          'XPRS: ${p.type} split into ${parts.length} part(s) — §6.6');
      final air = await _fanOut(parts,
          slot: slot ?? '${p.type}:${xprsIdentifier(p)}', ttl: ttl,
          onlyBearers: onlyBearers);
      // Ours, as a status's parts are: filed whatever carried them (or
      // nothing did) and handed to the archivers. A long post through
      // hal_xprs_send was aired and kept nowhere, so the person's own page
      // never had it (Homepage, 2026-12-11).
      if (XprsSelf.instance.isMine(author)) {
        for (final w in parts) {
          XprsIngest.own(w, bearer: air.carriedBy ?? 'none');
        }
        depositArchivers(parts, what: p.type);
      }
      published++;
      return air.report;
    }
    final call =
        (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
    final from = (p['f'] ?? '').toUpperCase();
    // A datagram is not signed. Section 7.7.6 says so of a chunk ("there is no
    // per-chunk signature ... the integrity is the whole-file hash"), and the
    // arithmetic agrees: a chunk is cut to fill 250 bytes exactly, and sixty
    // characters of signature on top of that put it past the one-packet
    // ceiling, so every chunk was refused. The transport still authenticates
    // the sender (the LXMF envelope is signed by the identity); the file
    // authenticates itself.
    if (!verbatim &&
        !datagram &&
        xprsSignsByDefault(p) &&
        call.isNotEmpty &&
        // Any of our names, not only the active one: a conversation keeps the
        // issued callsign it began under (XprsSelf), and a 1:1 from a name
        // that is not the active one went out unsigned and failed at the peer.
        XprsSelf.instance.isMine(from) &&
        !p.has('sig')) {
      final d = xprsProfileScalar();
      if (d != null) p = xprsSign(p, d);
    } else if (!verbatim &&
        !datagram &&
        xprsSignsByDefault(p) &&
        DeviceIdentity.instance.ready &&
        DeviceIdentity.instance.isDevice(from)) {
      // The device's X3 is the archiver (docs/architecture.md, "The device
      // and its people"): its answers -- a `t:result` from the file server,
      // an `s:mail` count -- are signed with the device key, in this one
      // place, as the person's are above.
      final d = DeviceIdentity.instance.scalar;
      if (d != null) p = xprsSign(p, d);
    } else if (!verbatim && !datagram && xprsSignsByDefault(p)) {
      // A bot this install runs (XPRS.md 3.3) signs with its own key: the
      // third signer, beside the person and the device. The fourth is a
      // person logged in from a terminal, while their key is open here
      // (TerminalKeys, app/docs/plan-ssh.md).
      final d = XprsBots.instance.scalarFor(from) ??
          TerminalKeys.instance.scalarFor(from) ??
          // A radio on USB of this machine, an X4 (11.7.1).
          RadioService.instance.scalarFor(from);
      if (d != null) p = xprsSign(p, d);
    }
    final wire = p.encode();
    lastWire = wire;
    // A bot and the people on the phone that runs it: there is no air
    // between them, as there is none between a phone and its own X3
    // (XprsCommandCourier.toSelf). What a person here writes to a bot here
    // is handed to it, and what the bot says to them enters the receive
    // door as if heard on the LAN. Both are also filed as ours.
    if (!verbatim && !datagram) {
      final to = NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase();
      //
      // Handed over in a later turn, never inside this call: the sender is
      // often a wapp's engine in the middle of a host call (hal_xprs_message,
      // hal_bot_say), and the hand-over wakes the other engine at once.
      // Running one engine's module inside another's call blocked the app's
      // main thread for good (seen on the desktop: Test in the Bots wapp).
      final packet = p;
      if (to.isNotEmpty && XprsBots.instance.runs(to)) {
        if (XprsSelf.instance.isMine(from)) XprsIngest.own(wire, bearer: 'lan');
        Timer.run(() => XprsBots.instance.offer(packet, bearer: 'lan'));
        published++;
        return const {'self': 'sent'};
      }
      if (to.isNotEmpty &&
          XprsSelf.instance.isMine(to) &&
          XprsBots.instance.runs(from)) {
        final bytes = Uint8List.fromList(utf8.encode(wire));
        Timer.run(() => PacketGateway.instance
            .receive(bytes, bearer: 'lan', lane: RxLane.datagram));
        published++;
        return const {'self': 'sent'};
      }
    }
    // EVERY directed packet this station originates gets a copy left with an
    // archiver if nothing acknowledges it (12.7). Armed here because this is
    // the one place all of them pass — a chat message, a file description, a
    // group act, a receipt — and because the core moves packets on a person's
    // behalf without reading them: the chat wapp neither knows nor needs to
    // know that any of this happens (docs/architecture.md 3). The arm itself
    // is a guarded no-op for anything that is not ours and directed.
    // Never for a replay: a deposit is made by the SENDER of a message (12.3),
    // not manufactured by whoever re-aired it.
    if (!datagram && !verbatim) XprsMailbox.instance.armDeposit(wire);
    // `<type>` alone would still collide across destinations, which is exactly
    // the catch-up sweep's case: N asks, one slot, one survivor.
    //
    // And `<type>:<dest>` still collides across RECORDS to one destination.
    // Registering a slot REPLACES the frame in it, so a run of acts addressed
    // to the same group left at most the last one on air: three grants to
    // `X5A3F2` all keyed `moderate:X5A3F2`, two of them overwritten before the
    // rotation ever reached them. That is fine for a packet that supersedes
    // its predecessor -- a beacon, a status -- and wrong for one that is a
    // distinct record. A roster act is a record: losing one loses a member.
    //
    // So a record keys on its own section 5 identifier. Bounded by the TTL
    // rather than by the slot name, which is the correct bound: it holds a
    // rotation slot for as long as it is worth airing and no longer.
    final dest = (p['d'] ?? '').toUpperCase();
    const perRecord = {'moderate'};
    final useSlot = slot ??
        (perRecord.contains(p.type)
            ? '${p.type}:${xprsIdentifier(p)}'
            : dest.isEmpty
                ? p.type
                : '${p.type}:$dest');

    // Section 12.0: "The one place a bearer legitimately decides anything is
    // choosing among several paths to the SAME station." When this packet names
    // a station we have recent per-peer evidence for, take the best of those
    // paths instead of every path -- and when we have no such evidence, fan out,
    // which is that same section's own fallback ("Where a station cannot tell
    // which path reaches the asker ... it answers on every bearer it can
    // transmit on").
    final chosen = spread ? null : (prefer ?? _preferredBearer(p, dest));

    // §31.2: "it may never hold back the control packets, because a code:404 or
    // code:429 that does not arrive is indistinguishable from a station that is
    // simply not there." A receipt is the same case — it is what releases every
    // carrier holding the message, so a deferred one leaves a chain of stations
    // holding mail that has already arrived. And §13.1 gives sos and warning
    // nine relays precisely because they are worth spending a shared channel on.
    const never = {'result', 'receipt', 'sos', 'warning'};
    final air = await _fanOut([wire],
        slot: useSlot,
        verbatim: verbatim,
        ttl: ttl,
        prefer: chosen,
        urgent: never.contains(p.type),
        onlyBearers: onlyBearers,
        datagram: datagram,
        sessionTo: sessionTo);
    final report = air.report;
    final carriedBy = air.carriedBy;

    final took = carriedBy;
    // File it as ours when we WROTE it -- which is not the same question as
    // whether we signed it with the profile key.
    //
    // `verbatim` means "do not sign, do not claim authorship", and for a
    // history replay both halves are right. For a group act both halves are
    // wrong in the second: the packet is signed by a key THIS STATION HOLDS
    // (section 26.1 -- the key belongs to the group, and the admin is whoever
    // holds it), so it is our own record and nobody else will keep it for us.
    // Bench: neither phone held a single `moderate` row, including the one
    // that composed them, so there was nothing to serve and propagation was
    // dead at the source.
    //
    // The same is true of the OTHER half of a group's record. 26.3.1's
    // acceptance and departure are signed by the PERSON, so `f:` is our own
    // callsign rather than a group we hold a key for — and asking only the
    // group-key question threw them away. Bench: the phone accepted an
    // invitation, both screens agreed, and after a restart it was back to
    // `invited` while the admin still had it as a member, because the one
    // station that had to keep that consent was the one that gave it.
    // A bot here is a signer of ours too (3.3): its group acts, and the
    // identity of a group it administers (renames, folders), were aired and
    // kept nowhere, so after a start the group had its founding name again
    // (n5, 2026-12-22).
    final ours = !verbatim ||
        XprsGroups.instance.administers(from) ||
        XprsBots.instance.isOurs(from) ||
        (from.startsWith('X5') && XprsBots.instance.ownsKey(p['k'] ?? '')) ||
        from ==
            NostrCrypto.bareCallsign(XprsArchive.instance.selfCallsign)
                .toUpperCase();
    // Filed whatever carried it, or nothing did, as a split post's parts
    // are: a group rename aired while no bearer was up was otherwise lost.
    if (ours && !datagram) XprsIngest.own(wire, bearer: took ?? 'none');
    // And the same copy to our archivers that a status gets. A status has its
    // own fan-out and was the only publication being deposited, which made the
    // rule an accident of which function aired it rather than what XPRS.md 12
    // says: a station "keeps its own publications and hands a COPY to the
    // archivers its operator chose". A reaction on somebody's post and a Local
    // room message are publications too; directed mail is not (it has a `d:`
    // and its own custody path, armed above), and depositArchivers skips it.
    if (ours && !datagram) depositArchivers([wire], what: p.type);
    // 12.9.8: an always-on archiver's own publications reach the other
    // archivers as a visitor's do (its record of a file it holds, its
    // person's removal in the public rooms).
    if (ours && !datagram) {
      final own = XprsPacket.parse(wire);
      if (own != null) XprsArchiverPush.instance.offer(own, bearer: 'own');
      if (own != null) triplicateOffer(own);
    }
    // A wire we wrote that references a file we hold says so to the network,
    // as every other send path does (XprsSend.onFileShared): the hash is
    // advertised, so any holder can be asked for it later. Advertised only:
    // the bytes are not pushed at the packet's destination from here, which
    // is a conversation's decision and not a caller-composed wire's.
    if (ours && !datagram && !verbatim) {
      final f = p['file'] ?? '';
      final ref = f.isEmpty ? null : MediaRef.parse('file:$f');
      if (ref != null &&
          (MediaFetch.instance.archive?.call()?.has(ref.sha256) ?? false)) {
        XprsSend.onFileShared?.call(f, '');
      }
    }
    published++;
    // One line per caller-composed wire: which bearers took it. A wire that
    // silently reached nobody is the failure mode that costs a day.
    LogService.instance.add(
        'XPRS: ${p.type} wire — ${report.entries.map((e) => '${e.key}:${e.value}').join(', ')}');
    return report;
  }

  /// Take [slot]'s frame off the advert rotation before its TTL runs out:
  /// the packet in it has been answered, and every further copy only makes
  /// the station answer again. The other bearers send once and hold nothing.
  Future<void> withdraw(String slot) async {
    try {
      await CoreHost.radio.removeFrame('xprs-$slot:1');
    } catch (_) {}
  }

  /// §6.6 parts for a caller-composed wire that outgrew one packet.
  ///
  /// `m:` is greedy and last in the grammar, so the head is every other field
  /// in order and the body is what `m:` holds. That is the same shape [_wires]
  /// already splits for a status, signature placement (§9.1.1) included, so it
  /// does the work — this only takes the packet apart into the two arguments
  /// it wants.
  ///
  /// Empty when there is nothing to split (a packet with no `m:` is over the
  /// limit on its envelope alone, which is not a §6.6 case), and empty for a
  /// `verbatim` wire: re-splitting somebody else's packet would recompose it
  /// under our own signature and give it a new §5 identity, which is not a
  /// relay. A relayed oversize packet was already split by its author.
  /// Whether [p] goes as section 6.6 parts: it does not fit, or it fits only
  /// without the signature about to be added ([willSign]). Checked unsigned
  /// alone, a packet a few bytes under the limit went out whole with its
  /// `sig:` and every lane refused it (a home text, 2026-12-11).
  static bool needsParts(XprsPacket p, {required bool willSign}) =>
      !p.fits || (willSign && !p.with_('sig', 'x' * _sigChars).fits);

  List<String> _splitOversize(XprsPacket p, {required bool verbatim}) {
    if (verbatim) return const [];
    final body = p['m'];
    if (body == null || body.isEmpty) return const [];
    return _wires(p.without({'m', 'sig', 'n'}), body);
  }

  /// Test seam: the exact wire [publishIdentity] would air, with [signingKey]
  /// standing in for the profile key (a unit test has no profile).
  String? debugIdentityWire(
      {required String call, required String npub, required BigInt signingKey, String? ts}) {
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = ts ??
        '${now.year}-${two(now.month)}-${two(now.day)}_'
            '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
    final p = XprsPacket.of({'t': 'identity', 'f': call, 'ts': stamp, 'k': npub});
    final signed = xprsSign(p, signingKey);
    return signed.fits ? signed.encode() : null;
  }


  /// Bearers this station can reach a peer over, best first.
  ///
  /// Section 12.0 ranks by "the highest usable bandwidth among those it has
  /// recent evidence are working", with the tie-break stated outright:
  /// "Reliability outranks raw speed -- a fast path that has not carried
  /// anything lately is a guess, and a slower one that answered a minute ago is
  /// knowledge." Hence evidence gates the list and bandwidth only orders what
  /// survives.
  ///
  /// A LAN is one operator's own switch: no hop budget, no shared duty cycle,
  /// no stranger's transport in the middle. BLE5 next -- in the room, but five
  /// seconds of transmit a minute (docs/ble5.md section 1). Reticulum last for
  /// a peer we can hear directly: it is the internet path, and eighteen hops
  /// through community hubs to reach a phone on the same desk is the case this
  /// ranking exists to stop.
  static const List<String> _byBandwidth = ['lan', 'ble5', 'reticulum'];

  /// How recent a declared `link:` has to be to count. Three beacon periods, so
  /// one missed beacon does not demote a peer that is simply having a bad
  /// minute. Reticulum's evidence is not aged here -- it is a live route held by
  /// the transport (`RnsService.reachableByCallsign`), fresh by construction.
  static const int _evidenceMs = 3 * 60 * 1000;

  /// The single bearer to use for [p], or null to fan out.
  ///
  /// Section 12.0 pins ONE bearer only on "recent evidence [it is] working" and
  /// otherwise "answers on every bearer it can". The evidence is not all the
  /// same strength, and this is the whole of the fix: a bearer whose route we
  /// have PROVEN is never suppressed by one a peer merely CLAIMS.
  String? _preferredBearer(XprsPacket p, String dest) {
    // Only a DIRECTED packet has one station to choose a path to. A broadcast
    // has no "same station" to rank paths for, and section 12.0's rule does not
    // reach it.
    if (dest.isEmpty) return null;
    // A group is several stations behind one name, so the paths are not to the
    // same place and fanning out is the only correct answer.
    //
    // The test used to be a local regex accepting `X[1345]`, with a comment
    // saying groups were excluded -- but `X5` IS the closed-group prefix
    // (26.1), so a group was ranked as though it were one station and could
    // collapse to a single bearer.
    if (!xprsAddressesStation(dest)) return null;

    // PROVEN, local: a live GATT link or an accepted custody session reaches
    // THIS station right now -- not a claim in a beacon. It is the fastest
    // short-range lane and it is proven, so it wins outright. Section 12.0 at
    // its strongest: "a slower one that answered a minute ago is knowledge".
    if (_bleSessionProven(dest)) return 'ble5';

    // PROVEN, internet: a live Reticulum route is the ONLY per-peer evidence
    // the internet lane has. Reticulum carries no `link:` word (section 10.6.1
    // lists radios a station stands on; the internet is not one), so a peer
    // never declares itself "on reticulum" and this is the transport's own
    // path table speaking, not a claim.
    final netProven = RnsService.instance.reachableByCallsign(dest);

    // CLAIMED, local: the peer's own `link:` (section 10.6.1), ble/lan/lora.
    // The best evidence a local mesh ever has -- but a claim, not proof. Without
    // `via:` (section 37, unimplemented) a beacon heard RELAYED over the
    // internet is byte-identical to one heard on the air, so a phone on a
    // different network still advertises `link:ble` straight into our ear.
    final now = DateTime.now().millisecondsSinceEpoch;
    final st = XprsMonitor.instance.stationOf(dest);
    final declared = <String>{
      if (st != null) ...st.declaredBearersFresh(now, _evidenceMs),
    };
    // HEARD, local, under any of the station's names: a device is its
    // person's X1 and its own X3, one install (xprs_same_station.dart). The
    // C61 heard TANK2 as X1U3K8 on Bluetooth and X3CAYV only relayed, pinned
    // an ask to X3CAYV to Reticulum, and the Regional answer could not come
    // back on it (2026-12-01).
    final lane = xprsLocalLaneOfStation(dest, nowMs: now);

    // The decision itself is pure, and lives in [choosePreferredBearer] so it
    // can be tested without the RNS transport, the GATT peer and the monitor.
    // Everything above is just gathering the three signals it weighs.
    final chosen = choosePreferredBearer(
      bleSessionProven: false, // already returned 'ble5' above when proven
      netProven: netProven,
      declaredLocal: declared,
    );
    // Heard on the air beside us, under this name or the station's other:
    // never pinned to a lane that is not local, fanned out instead, so the
    // short-range copy goes too (12.0: answer on every path when unsure).
    if (lane != null &&
        (chosen == null || xprsBearerReach(chosen) != XprsReach.local)) {
      return null;
    }
    return chosen;
  }

  /// The section 12.0 path decision, pure. Given the evidence for one station:
  ///
  ///   [bleSessionProven]  a live GATT link or custody session reaches it now
  ///   [netProven]         the transport holds a live Reticulum route to it
  ///   [declaredLocal]     the local `link:` bearers it has freshly CLAIMED
  ///                       (publisher names: `lan`/`ble5`/`lora`)
  ///
  /// Returns the single bearer to pin, or null to fan out. The one rule that
  /// matters: a lane whose route is PROVEN is never suppressed by one that is
  /// merely CLAIMED. A proven local session wins outright (fastest and proven);
  /// otherwise a local claim standing beside a proven internet route is the
  /// "guess vs knowledge" case (section 12.0) and we fan out so BOTH get a copy
  /// -- deduplicated on the section 5 identifier -- rather than pinning the
  /// guess and stranding the receipt on a radio the peer cannot hear. With no
  /// internet route to confuse it, the declared link is the best a local mesh
  /// has and is used, ranked by bandwidth.
  @visibleForTesting
  static String? choosePreferredBearer({
    required bool bleSessionProven,
    required bool netProven,
    required Set<String> declaredLocal,
  }) {
    if (bleSessionProven) return 'ble5';
    if (declaredLocal.isNotEmpty && netProven) return null;
    for (final want in _byBandwidth) {
      if (declaredLocal.contains(want)) return want;
    }
    if (netProven) return 'reticulum';
    return null;
  }

  /// The lanes that currently have a path to [callsign] — for a caller that
  /// wants to send only where the peer can actually be reached, rather than
  /// spend every bearer (a many-packet transfer to a peer present on one lane
  /// only). The path choice stays HERE, in the one send path (§12.0); a caller
  /// names WHOM, this answers WHERE. Empty means no known path — the caller
  /// then fans out best-effort. As new bearers gain per-peer paths (a BLE
  /// session, a LAN peer, LoRa) they appear here automatically.
  Set<String> reachableLanes(String callsign) {
    final c = callsign.trim().toUpperCase();
    final out = <String>{};
    if (c.isEmpty) return out;
    if (_bleSessionProven(c)) out.add('ble5');
    if (RnsService.instance.lxmfDestForCallsign(c).isNotEmpty) {
      out.add('reticulum');
    }
    return out;
  }

  /// A LOCAL path we have PROVEN reaches [dest] this moment: a live GATT link,
  /// or a custody session that will take its mail. Pure -- it only ASKS the
  /// session layer whether it could take custody; handing wires over is
  /// `_sessionTakes`'s job, not this predicate's.
  bool _bleSessionProven(String dest) {
    if (dest.isNotEmpty && GattPeer.callsign == dest) return true;
    final ask = MeshSessionManager.instance.hooks.canTakeCustody;
    return ask != null && ask(dest);
  }

  /// Ask [call] for its key binding, section 18.1: "`q:identity` (section 7)
  /// asks for one directly rather than waiting for the next period."
  ///
  /// Without this, a station that has never heard a peer's `t:identity` -- or
  /// has restarted and holds nothing for a peer it has never archived -- waits
  /// up to thirty minutes before it can seal a private message to them (9.2) or
  /// verify anything they sign. One directed packet buys that back.
  ///
  /// Throttled per callsign, because the answer takes a moment to arrive and a
  /// composer retrying a send would otherwise ask on every keystroke.
  /// The ask climbs the shared ladder like every other repeated transmission
  /// (§31.1: a retry is not a new packet). This used to be a private map and a
  /// 60-second constant — the twelfth such timer in the codebase, each correct
  /// alone and none aware of the others.
  static const List<int> _identityLadderS = [60, 300, 1800];

  Future<void> askIdentity(String call) async {
    final c = call.trim().toUpperCase();
    if (c.isEmpty) return;
    final key = 'qidentity:$c';
    // Reachable enough to be worth asking: we have heard this station at all.
    // §13.7.2 — asking into a room the peer walked out of teaches nothing.
    final reachable = XprsMonitor.instance.stations[c] != null;
    if (!XprsRetryLedger.instance
        .may(key, reachable: reachable, ladderS: _identityLadderS)) {
      return;
    }
    XprsRetryLedger.instance.spend(key);
    final self = XprsArchive.instance.selfCallsign.trim();
    if (self.isEmpty) return;
    final t = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${t.year}-${two(t.month)}-${two(t.day)}_'
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    // Section 7: a question is `t:request` carrying `q:`.
    final wire = XprsPacket.of(
        {'t': 'request', 'f': self, 'd': c, 'ts': ts, 'q': 'identity'}).encode();
    LogService.instance.add('XPRS: asking $c for its identity (18.1)');
    // A group's acts waiting for their authors ask for seventeen of these in
    // one turn: signed here they held the thread 420 ms (TANK2, 2027-01-01).
    await publishAsk(wire, slot: 'qidentity:$c');
  }

  /// Test seam: exactly the wires [publishStatus] would air for [head] and
  /// [body], with [signingKey] standing in for the profile key (a unit test
  /// has no profile).
  List<String> debugWires(String head, String body, {BigInt? signingKey}) {
    final h = XprsPacket.parse(head);
    return h == null ? const [] : _wires(h, body, signingKey: signingKey);
  }

  /// Test seam: the same wires AND the packet they rejoin to, which is what
  /// section 5 names and therefore what [composeStatus] hands a caller.
  ({List<String> wires, XprsPacket? whole}) debugCompose(
      String head, String body, {BigInt? signingKey}) {
    final h = XprsPacket.parse(head);
    return h == null
        ? (wires: const <String>[], whole: null)
        : _compose(h, body, signingKey: signingKey);
  }

  /// The wires to air: one signed packet when it fits, else section 6.6
  /// parts with the reassembled packet's signature on the last (9.1.1).
  List<String> _wires(XprsPacket head, String body, {BigInt? signingKey}) =>
      _compose(head, body, signingKey: signingKey).wires;

  /// The wires to air AND the packet they rejoin to.
  ///
  /// The rejoined packet is what section 5 names: a receiver puts the parts
  /// back together before deriving an identifier (`wapp_delivery._whole`), so
  /// a sender that wants to know what its own packet will be CALLED has to
  /// name the same thing. Returned here rather than re-derived by the caller,
  /// because two places computing one identifier is how they come to disagree.
  ({List<String> wires, XprsPacket? whole}) _compose(
      XprsPacket head, String body,
      {BigInt? signingKey}) {
    final d = signingKey ?? xprsProfileScalar();

    // `m:` set even when empty: the probe below measures the ` m:` it costs.
    XprsPacket make(String m) => head.with_('m', m);

    // The unsplit packet, signed, when it fits. A picture with no words is a
    // packet with no `m:` at all, not an empty one (7.7.7).
    final whole = body.isEmpty ? head : make(body);
    final signedWhole = d != null ? xprsSign(whole, d) : whole;
    if (signedWhole.fits) {
      return (wires: [signedWhole.encode()], whole: signedWhole);
    }

    // Split at spaces only (6.6). Every part reserves room for `n:i/9` AND
    // the signature, so whichever part ends up last still fits after the
    // sig is attached — a uniform budget beats a two-pass fit.
    final probe = make('').with_('n', '9/9').with_('sig', 'x' * _sigChars);
    final capacity = XprsPacket.maxBytes - probe.byteLength;
    if (capacity <= 0) return (wires: const [], whole: null);

    final chunks = xprsChunkAtSpaces(body, capacity);

    if (chunks.length > 9) {
      // Nine parts is the format's ceiling (6.6); content past it is a
      // document, and a status is not one. Cut and say so.
      LogService.instance.add(
          'XPRS: status longer than nine parts — cut at part 9');
      chunks.removeRange(9, chunks.length);
    }

    // The signature covers the REASSEMBLED packet: joined m:, no n:.
    final joined = make(chunks.join(' '));
    final signedJoined = d != null ? xprsSign(joined, d) : joined;
    final sig = d != null ? signedJoined['sig'] : null;

    final n = chunks.length;
    final out = <String>[];
    for (var i = 0; i < n; i++) {
      var part = make(chunks[i]).with_('n', '${i + 1}/$n');
      if (i == n - 1 && sig != null) part = part.with_('sig', sig);
      out.add(part.encode());
    }
    return (wires: out, whole: signedJoined);
  }
}

/// Whether the publisher signs [p] for its author on the way out (9.1: a
/// station signs by default). Not when it is signed already, and never a part
/// of a split message (6.6): 9.1.1 signs a split message ONCE, over the packet
/// the parts reassemble into, and the splitter puts that signature on the
/// last part. Signing the others separately gave every part a signature over
/// itself, which no receiver can verify (the archive files them unverified).
bool xprsSignsByDefault(XprsPacket p) => !p.has('sig') && !p.has('n');

/// `since:` on this person's mailbox declaration (9.12.1): when they chose
/// their archivers, here or on another of their devices, or null when they
/// never did. Their other devices keep the newest choice (XprsOwnDevices).
String? xprsMailboxSince() {
  final at = PreferencesService.instanceSync?.xprsArchiversAt ?? 0;
  return at <= 0 ? null : xprsNowTs(at * 1000);
}

/// The order in which a station offers the file of its publication to its
/// [archivers] (one of them takes it, XprsPublisher._placeFile): reachable
/// now and on a good link first, then reachable on a metered link, then
/// the rest, each group in the operator's order. This device's own archive
/// is not one of them.
List<String> xprsUploadOrder(List<String> archivers,
    {required bool Function(String call) isDevice,
    required bool Function(String call) reachable,
    required bool Function(String call) metered}) {
  final ranked = <(int, int, String)>[];
  for (var i = 0; i < archivers.length; i++) {
    final c = archivers[i];
    if (c.trim().isEmpty || isDevice(c)) continue;
    ranked.add(((reachable(c) ? 0 : 2) + (metered(c) ? 1 : 0), i, c));
  }
  ranked.sort((a, b) {
    final r = a.$1.compareTo(b.$1);
    return r != 0 ? r : a.$2.compareTo(b.$2);
  });
  return [for (final e in ranked) e.$3];
}
