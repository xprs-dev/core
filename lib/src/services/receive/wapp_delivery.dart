/*
 * wapp_delivery — the core hands a wapp the packets it asked for.
 *
 * A wapp owns no transport: it does not open a socket, read a radio or drain
 * a shared inbox. It names the PACKET TYPES it cares about and is handed
 * those, with the provenance the specification already puts on the wire.
 *
 * ── Topics are packet types (XPRS.md §4.2) ───────────────────────────────
 * One topic per `t:` value -- `xprs.message`, `xprs.observation`,
 * `xprs.status`, `xprs.poll`, `xprs.receipt`, and so on for all thirty. The
 * format already sorts traffic by kind, so inventing coarse buckets on top of
 * it ("message / group / status") threw that away and made every wapp filter
 * again on the far side of the bus. A feed wapp wants `t:status`; a poll wapp
 * wants `t:poll` and `t:reaction`; chat wants `t:message` and `t:receipt`.
 * None of them should have to see the others to find out.
 *
 * An unknown type is published under its own name and simply has no
 * subscriber, which matches §4.2: "An unknown type is ignored. It is never an
 * error." A wapp written for a type this build has never heard of works the
 * day a peer starts sending it, with no host change.
 *
 * ── Provenance travels with the packet ───────────────────────────────────
 * The row carries the packet's own fields plus how it reached us: the bearer,
 * the signal where there was one, and the `via:` chain §13 puts on the wire.
 * A wapp needs this -- "who sent it, how far away, by what route, and can I
 * answer on the same path" are content questions, and §10.6 makes `link:` a
 * first-class reading. What a wapp still does not get is a transport
 * DECISION: which radio to answer on, whether to relay, what to hold. Those
 * stay in the core (docs/architecture.md §1), and none of them is a field.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../bridges/xprs_networks.dart';
import '../events/wapp_event_broker.dart';
import '../log_service.dart';
import '../xprs/xprs_key_handover.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_names.dart';
import 'package:reticulum/reticulum.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_group_read.dart';
import '../people/xprs_people.dart';
import '../xprs/xprs_groups.dart';
import '../../profile/profile_service.dart';
import '../xprs/xprs_gateway_dedup.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_parts.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart';

/// The topic a packet of type [t] is published on. One per §4.2 type.
String rxTopicFor(String t) => 'xprs.${t.trim().toLowerCase()}';

/// Every type §4.2 defines, for a wapp that wants the list rather than a
/// literal, and for the subscription UI.
const List<String> kXprsTypes = [
  'message', 'observation', 'receipt', 'reaction', 'request', 'identity',
  'track', 'sos', 'info', 'blog', 'poll', 'file', 'report', 'place',
  'status', 'passage', 'event', 'offer', 'need', 'channel', 'mailbox',
  'service', 'command', 'result', 'moderate', 'challenge', 'response',
  'warning', 'ping', 'pong',
];

/// What became of a message at the wapp door.
///
/// The door is the ONE moment a decoded 1:1 can reach a person: the archive
/// keeps the parts as they were heard, sealed, and the joined plaintext is
/// never written anywhere. A caller that cannot tell these apart marks a
/// message delivered and acknowledges it to the sender when nobody was
/// listening, and the words are then gone for good (2026-09-16, a phone whose
/// chat engine was still loading while its spool drained).
enum XprsDelivery {
  /// At least one engine had asked for this topic and was handed the row.
  delivered,

  /// Nobody was subscribed. Not a refusal: the same message delivered later,
  /// from any lane, is exactly what the reader is owed.
  noSubscriber,

  /// An XPRS wire, or a group post from somebody who may not post there.
  /// Refused on purpose; a later copy would be refused again.
  refused;

  bool get ok => this == XprsDelivery.delivered;
}

class WappDelivery {
  WappDelivery._();
  static final WappDelivery instance = WappDelivery._();

  static int published = 0;
  static int noSubscriber = 0;

  /// Bodies refused because they are an XPRS wire, not a person's words. The
  /// rule that PROTOCOL NEVER REACHES A PERSON lives here, on the one door
  /// every wapp reads a message from, so both the radio lane (MeshCourier)
  /// and the LXMF lane (_admitToInbox) are held to it once.
  static int refusedProtocol = 0;

  /// §5 identifiers of messages fetched as a conversation's history: said
  /// earlier, brought in now because somebody opened the conversation (a
  /// bridge reading its network's history). Delivered with `history: true`,
  /// so a wapp files them where they were said without ringing or counting
  /// them as unread. Bounded, oldest first out.
  final Set<String> _history = {};

  /// Mark [id] as history before it enters the receive door.
  void asHistory(String id) => _mark(_history, id);

  /// Whether [id] was marked as history and not delivered yet. A message
  /// fetched again as history was asked for again (the conversation was
  /// dropped and is being refilled), so the courier lets it through even
  /// when it was delivered once: the wapp keeps one copy per identifier.
  bool isHistory(String id) => _history.contains(id);

  /// §5 identifiers of messages this person wrote themselves, elsewhere, to
  /// the conversation they arrive from (a bridge carrying what its account
  /// sent from another app of that network). Delivered with `own: true`, so
  /// a wapp files them as the person's own words, without a ring.
  final Set<String> _own = {};

  /// Mark [id] as the person's own before it enters the receive door.
  void asOwn(String id) => _mark(_own, id);

  /// What a message stands in for: a bridge saying again something it
  /// translated before, better (a picture it now holds where the words said
  /// "[photo]"). Delivered with `replaces: <old identifier>`, so a wapp puts
  /// it in the old one's place instead of beside it. Set by the core only,
  /// never read off the air. Bounded, oldest first out.
  final Map<String, String> _replacing = {};

  /// Mark [id] as replacing [old] before it enters the receive door.
  void asReplacing(String id, String old) {
    if (id.isEmpty || old.isEmpty || id == old) return;
    _replacing[id] = old;
    while (_replacing.length > 512) {
      _replacing.remove(_replacing.keys.first);
    }
  }

  static void _mark(Set<String> marks, String id) {
    if (id.isEmpty) return;
    marks.add(id);
    while (marks.length > 512) {
      marks.remove(marks.first);
    }
  }

  /// Test seam: what was published, without standing up an engine.
  static void Function(String topic, Map<String, dynamic> row)? onPublish;

  /// §6.6: the parts of a split message, held until the set is whole.
  ///
  /// A long message is aired as up to nine packets that each carry `n:i/total`
  /// and the full envelope. Every part is a `t:message`, so every part used to
  /// be published to the wapps as a message of its own: one thing somebody
  /// said arrived as four rows reading `n:3/4 …`, and the chat wapp — correctly
  /// — dropped every packet carrying `n:`, so a long post in the Local room was
  /// rendered NOWHERE, live or from the archive.
  ///
  /// [MeshCourier] has joined the DIRECTED path for a while, because a 1:1
  /// reaches it through custody. Nothing joined the undirected one, which is
  /// the path a broadcast takes. This is that caller, and it sits here because
  /// this is the single door every wapp-facing packet passes through:
  /// reassembly is the core's, and a wapp is handed a message, never a part.
  final XprsPartTable _parts = XprsPartTable();

  /// Sets still short, and messages this door has rejoined.
  static int partsHeld = 0;
  static int partsJoined = 0;

  /// Rejoin [p] when it is a part, or return it unchanged when it is not.
  ///
  /// Null means the set is still short — and §6.6 is explicit that a partial
  /// message is never displayed, so the caller publishes nothing at all.
  XprsPacket? _whole(XprsPacket p, {required String bearer, required int rssi}) {
    if (!p.has('n')) return p;
    // A SEALED part is not ours to open. §9.2 seals to one recipient and the
    // courier holds the key handling; offering null keeps the set short, which
    // is the right answer here — a sealed set completes on the courier's path
    // and reaches wapps as a finished message, never as packets.
    final clear = p.has('x') ? null : (p['m'] ?? '');
    final done = _parts.offer(p, clear: clear);
    if (done == null) {
      partsHeld++;
      return null;
    }
    partsJoined++;
    // §9.1.1: a split plain message is signed ONCE, on the last part, over the
    // packet the parts reassemble into. Re-attach it so the verdict below is
    // computed against the thing the signature actually covers.
    final whole = done.sig == null
        ? done.packet
        : done.packet.with_('sig', done.sig!);
    LogService.instance.add(
        'Delivery: rejoined ${p['n']} from ${whole['f'] ?? '?'} '
        '(${(whole['m'] ?? '').length}B, ${_parts.pending} set(s) still short)');
    return whole;
  }

  /// Keep the message the parts made ([whole]).
  void _keepJoined(XprsPacket whole, {required String bearer, required int rssi}) {
    // The archive heard the parts and stored them as it heard them. Store the
    // message they make as well, so a reader coming back later — the chat
    // wapp refilling a room, `/api/xprs/history` — finds the message rather
    // than nine fragments it is obliged to skip. Where the parts were not
    // kept, what they make is not either.
    try {
      if (XprsArchive.instance.keepsPartsOf(whole)) {
        XprsArchive.instance.admit(whole, bearer: bearer, rssi: rssi);
      }
    } catch (_) {
      // Archiving is best-effort; a message that arrived still arrives.
    }
  }

  /// Sealed posts to a closed group this station opened with a reading key.
  static int groupOpened = 0;

  /// Parts of sealed group posts, opened one by one (each part is sealed on
  /// its own, §6.6) and joined as text. Kept apart from [_parts], whose joined
  /// packets are archived: these carry the opened words and must not be.
  final XprsPartTable _groupParts = XprsPartTable();

  /// A sealed post to [group]: its words when a reading key opens it, handed
  /// on in the decoded shape (`content`, `title:#X5...`), as a sealed 1:1 is.
  /// Null when this station cannot open it, so the packet goes the ordinary
  /// way (a wapp sees a sealed row it cannot read, and says nothing).
  int? _groupSealed(XprsPacket p, String group, String bearer) {
    final from = NostrCrypto.bareCallsign(p['f'] ?? '');
    final senderPub = XprsArchive.instance.keyResolver?.call(from);
    if (from.isEmpty || senderPub == null) return null;
    final clear = XprsGroupRead.instance.open(p, senderPub);
    if (clear == null) return null;
    if (!groupAuthorMayPost(group, from, tsMs: xprsParseTs(p['ts']))) {
      refusedGroupAuthor++;
      return 0;
    }
    var whole = p;
    var text = clear;
    if (p.has('n')) {
      final done = _groupParts.offer(p, clear: clear);
      if (done == null) {
        partsHeld++;
        return 0;
      }
      partsJoined++;
      whole = done.packet;
      text = done.text;
    }
    groupOpened++;
    // The unseal is the proof of authorship (§9.2): it only opens against the
    // sender's announced key.
    deliverMessage(
      from: from,
      call: from,
      content: text,
      title: '#$group',
      bearer: bearer,
      ts: xprsParseTs(p['ts']),
      id: xprsIdentifier(whole),
      sig: XprsSigState.verified.name,
      sealed: true,
      file: p['file'] ?? '',
      size: p['size'] ?? '',
      name: p['name'] ?? '',
      edit: p['edit'] ?? '',
      r: p['r'] ?? '',
      tag: p['tag'] ?? '',
    );
    return 1;
  }

  /// The XPRS callsign of somebody of another network ([foreign], a `TG…`
  /// or `MT…` callsign): the person proven to be behind it (6.3.3), null when
  /// none is. A statement alone is anybody's to make.
  /// Who a packet carried in from another network is (9.11.5), the same
  /// for a live packet and one read back from the archive:
  /// `person`, somebody of another network who is also an XPRS person, proven
  /// from both sides (6.3.3; one way only: shown as that person, still
  /// carried, still unsigned); and `carried`,
  /// the network a gateway carried it from, which vouched for its author,
  /// so XPRS signatures do not apply (empty for anything said on XPRS).
  static Map<String, Object> carriedFields(XprsPacket p) {
    final o = XprsOrigin.of(p);
    return {
      if (!p.has('sig')) 'person': personOf(p['f'] ?? '') ?? '',
      'carried': o.network,
      if (o.isForeign) 'carriedName': o.name,
      if (o.isForeign && !o.vouches) 'carriedOpen': true,
      if (o.link.isNotEmpty) 'carriedLink': o.link,
      if (o.freq.isNotEmpty) 'carriedFreq': o.freq,
      if (o.simulated) 'carriedSim': true,
    };
  }

  /// Addresses on other networks that are this person's own: the accounts
  /// this device is logged in to (a bridge adds its own). What such an
  /// address wrote is the person's own words, whoever carried it here.
  static final Set<String> ownForeign = {};

  /// Whether [foreign] is this person on another network: an account of
  /// this device, or an address this station's own callsign states (6.3.3),
  /// however many other callsigns state it too (a person's other devices).
  static bool isOwnForeign(String foreign) {
    final c = foreign.trim().toUpperCase();
    if (c.isEmpty) return false;
    if (ownForeign.contains(c)) return true;
    final self = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final net = xprsNetworkOf(c);
    if (net == null || self.isEmpty) return false;
    final people = XprsPeople.instance;
    final mine = (ProfileService.instance.activeProfile?.npub ?? '').trim();
    for (final h
        in people.holders(net, c, min: XprsIdEvidence.signed, people: true)) {
      if (mine.isNotEmpty && h == mine) return true;
      for (final v in people.valuesOf(h, XprsIdType.callsign)) {
        if (v.trim().toUpperCase() == self) return true;
      }
    }
    return false;
  }

  static String? personOf(String foreign) {
    final c = foreign.trim().toUpperCase();
    final net = xprsNetworkOf(c);
    if (net == null) return null;
    final people = XprsPeople.instance;
    final owner = people.ownerOf(net, c);
    if (owner == null) return null;
    final calls = people.valuesOf(owner, XprsIdType.callsign);
    return calls.isEmpty ? null : calls.first.trim().toUpperCase();
  }

  /// Closed-group posts from a proven non-member, stopped at this door.
  static int refusedGroupAuthor = 0;

  /// Signed packets addressed to us whose signer's key we did not hold.
  static int unknownSigner = 0;

  /// Somebody signed a packet TO this station and we hold no key to check it
  /// with: go and ask for the binding (18.1) rather than wait for the next
  /// periodic announcement. A wapp can only answer such a packet with "I
  /// cannot tell who you are"; asked now, the sender's next copy (a command
  /// is re-aired, 11.4) arrives checkable. Wired by the core
  /// (mesh_service, `XprsPublisher.askIdentity`, which throttles per
  /// callsign); null does nothing.
  static void Function(String call)? onUnknownSigner;

  /// Section 26.7 at the RECEIVE point: "membership decides what a client
  /// shows", and this is the one door every wapp is shown anything through —
  /// so it is decided once, here, for every bearer, and no wapp has to know
  /// what a roster is. A message to a closed group (`X5…`, 26.1) whose author
  /// is not on the verified roster is not handed on. Fails OPEN like
  /// [XprsGroups.mayPost]: an unverifiable roster hides nothing. Safety types
  /// (`sos`/`warning`/`info`) never come through this test — it only ever sees
  /// `t:message`.
  static bool groupAuthorMayPost(String dest, String author,
      {int? tsMs, String gateway = '', bool ownSession = false, String network = ''}) {
    final g = dest.trim().toUpperCase();
    if (!g.startsWith('X5')) return true;
    final a = author.trim().toUpperCase();
    if (a.isEmpty) return true;
    // Another network's words, carried in by a gateway (9.11.5): they stand
    // when the group says it is that network's group too (6.3.3, 10.1) and
    // the gateway that carried them may post here. The author is nobody on
    // the roster; the gateway answers for the crossing.
    final net = xprsNetworkOf(a);
    if (net != null) {
      // Or through this person's own session there ([ownSession]): the
      // other network signed it to us, and the group states that group.
      if (ownSession) return XprsPeople.instance.valuesOf(g, net).isNotEmpty;
      final gw = gateway.trim().toUpperCase();
      if (gw.isEmpty ||
          XprsPeople.instance.valuesOf(g, net).isEmpty) {
        return false;
      }
      return groupAuthorMayPost(g, gw, tsMs: tsMs);
    }
    // Somebody of a network that is not the group's ([network], as the packet
    // says it) answers a member who wrote to them: the gateway that carried the
    // question brings the answer, and answers for it in the group.
    if (network.isNotEmpty) {
      return gateway.trim().isNotEmpty && groupAuthorMayPost(g, gateway, tsMs: tsMs);
    }
    final haveKey = XprsGroups.instance.keyResolver?.call(g) != null;
    if (!XprsGroups.instance.mayPostNow(g, a, haveKey: haveKey) &&
        tsMs == null) {
      return false;
    }
    // 10.4: authority is judged at the moment of the act. A post is the
    // member's if they were one when they wrote it -- so a request to join,
    // replayed after its author was let in, stays a request, and what a
    // member wrote before being removed stays theirs.
    // 10.4.2: and the group took posts then, or they held authority in it.
    if (tsMs != null && XprsGroups.instance.rosterOf(g, haveKey: haveKey).verified) {
      return XprsGroups.instance.postStands(g, a, tsMs);
    }
    return XprsGroups.instance.mayPostNow(g, a, haveKey: haveKey);
  }

  /// Whether this station may accept somebody into closed group [dest]: it
  /// is its admin, or is a moderator there now (10.3).
  static bool mayAcceptFor(String dest) {
    final g = dest.trim().toUpperCase();
    if (!g.startsWith('X5')) return false;
    if (XprsGroups.instance.administers(g)) return true;
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    return me.isNotEmpty &&
        XprsGroups.instance.rosterOf(g).roles[me] == XprsRole.mod;
  }

  /// Publish a heard packet to whoever subscribed to its type.
  ///
  /// [bearer] is the word a radio person would use (`ble`, `lan`, `rns`);
  /// [rssi] is 0 where the bearer has no signal to report, as a TCP byte does
  /// not. [forUs] says whether `d:` names this station -- the wapp would
  /// otherwise have to know our callsign to work it out.
  int deliverPacket(
    XprsPacket pIn, {
    required String bearer,
    required bool forUs,
    int rssi = 0,
    String freq = '',
  }) {
    // A closed group's post sealed to its reading key (xprs_group_read):
    // opened here, before anything else sees it, and handed on as words.
    if (pIn.type == 'message' && pIn.has('x')) {
      final g = (pIn['d'] ?? '').trim().toUpperCase();
      if (g.startsWith('X5')) {
        final done = _groupSealed(pIn, g, bearer);
        if (done != null) return done;
      }
    }
    // §6.6: a part is not a message. Held until the set is whole, and a set
    // that is still short publishes nothing.
    final p = _whole(pIn, bearer: bearer, rssi: rssi);
    if (p == null) return 0;
    final joined = !identical(p, pIn);
    if (joined && p.type == 'message') {
      // Held whole and verified already (it came in one piece on another
      // bearer): these parts are a copy of it, maybe a damaged one, and
      // nothing joined from them is a second message (xprsOneCopyEach).
      return _unlessHeld(p, () {
        _keepJoined(p, bearer: bearer, rssi: rssi);
        return _deliverWhole(p,
            bearer: bearer, forUs: forUs, rssi: rssi, freq: freq, looked: true);
      });
    }
    if (joined) _keepJoined(p, bearer: bearer, rssi: rssi);
    return _deliverWhole(p, bearer: bearer, forUs: forUs, rssi: rssi, freq: freq);
  }

  /// [go], unless a verified copy of the post [p] is held. The archive is
  /// asked on its reading thread where there is one: on the thread that draws
  /// this lookup, after a commit, was part of a stop of 107 ms (performance.md
  /// 8.69). 0 while the answer is awaited, as for a signature being checked.
  int _unlessHeld(XprsPacket p, int Function() go) {
    bool known() => _posts[_postOf(p)]?.verified ?? false;
    final archive = XprsArchive.instance;
    final from = p['f'] ?? '', ts = p['ts'] ?? '';
    if (!known() && archive.readsOffThread) {
      unawaited(archive
          .holdsVerifiedPostLater(from, ts)
          .catchError((Object _) => false)
          .then((held) {
        // Or it came while we asked.
        if (held || known()) {
          damagedCopies++;
        } else {
          go();
        }
      }).catchError((Object e) {
        LogService.instance.add('Delivery: handing on a message threw: $e');
      }));
      return 0;
    }
    if (known() || archive.holdsVerifiedPost(from, ts)) {
      damagedCopies++;
      return 0;
    }
    return go();
  }

  /// A whole packet, to whoever subscribed. [looked]: the archive was asked
  /// already whether it holds a verified copy.
  int _deliverWhole(XprsPacket p,
      {required String bearer,
      required bool forUs,
      required int rssi,
      required String freq,
      bool looked = false}) {
    // A Telegram launch asking for the person's key is the core's
    // (XprsKeyHandover, on the courier's path): no wapp is handed it.
    if (XprsKeyHandover.isAsk(p)) return 0;
    // A non-member's message to a closed group is not shown to its members
    // (26.7) -- but to its admin and moderators it is somebody ASKING TO JOIN
    // (10.3), and is handed on marked as a request.
    var request = false;
    if ((p.type == 'message' || p.type == 'reaction') &&
        !groupAuthorMayPost(
            p['d'] ?? '', NostrCrypto.bareCallsign(p['f'] ?? ''),
            tsMs: xprsParseTs(p['ts']),
            gateway: (p['via'] ?? '').split(',').first,
            ownSession: xprsNetworkRules(bearer).offAir && !p.has('sig'),
            network: XprsOrigin.of(p).network)) {
      if (p.type == 'message' && mayAcceptFor(p['d'] ?? '')) {
        request = true;
      } else {
        refusedGroupAuthor++;
        return 0;
      }
    } else if (p.type == 'message' &&
        (p['d'] ?? '').trim().toUpperCase().startsWith('X5')) {
      XprsGroupRead.instance.noteSeen(p['d']!,
          sealed: p.has('x'), tsMs: xprsParseTs(p['ts']));
    }
    // §9.1's verdict, computed here rather than left to the wapp. The archive
    // has always computed exactly this for its own rows; a wapp handed a packet
    // and no verdict has to verify it itself, and chat did — with a signature
    // scheme of its own invention, layered inside `m:`.
    // Only for a packet somebody will read: the verdict is a curve operation
    // on this isolate, and most of what a busy station hears is on topics no
    // wapp subscribed to. The archive keeps its own verdict for its rows.
    final topic = rxTopicFor(p.type);
    if (!WappEventBroker.instance.hasSubscriber(topic)) {
      published++;
      noSubscriber++;
      return 0;
    }
    final key = p.has('sig')
        ? XprsArchive.instance.keyResolver
            ?.call(NostrCrypto.bareCallsign(p['f'] ?? ''))
        : null;
    // The curve on the crypto worker, not here: a new packet's check was
    // tens of ms of pure Dart on the isolate that draws, for every packet a
    // wapp subscribed to (a busy LAN is several a second). Delivered once
    // the verdict is known; a shed check is done here as before.
    if (verifyOffThread && key != null && !xprsVerdictKnown(p, key)) {
      offThread++;
      unawaited(xprsWarmVerdict(p, key).whenComplete(
          () => _deliverChecked(p, topic, key, bearer: bearer, forUs: forUs, rssi: rssi, freq: freq, request: request, looked: looked)));
      return 0;
    }
    return _deliverChecked(p, topic, key, bearer: bearer, forUs: forUs, rssi: rssi, freq: freq, request: request, looked: looked);
  }

  /// Check signatures on the crypto worker before delivering (the app and
  /// the server set it once the worker can run; tests deliver at once).
  static bool verifyOffThread = false;

  /// Packets whose signature was checked off this isolate before delivery.
  static int offThread = 0;

  /// Copies left out because a verified copy of the same post is held.
  static int damagedCopies = 0;

  /// Plain messages handed to the wapps, by author and second (one post,
  /// 6.6 and 7.6): the identifier, and whether it was verified. The archive
  /// answers for what it has written; this for what arrived since, and for
  /// which damaged copy a signed one has to replace. Bounded, oldest first
  /// out.
  final Map<String, ({String id, bool verified})> _posts = {};

  static String _postOf(XprsPacket p) =>
      '${NostrCrypto.bareCallsign(p['f'] ?? '')}|${p['ts'] ?? ''}';

  /// Note that [p] goes to the wapps now. The identifier of the unproven copy
  /// it takes the place of, when one went before it.
  String? _handed(XprsPacket p, String id, bool verified) {
    final key = _postOf(p);
    final before = _posts[key];
    if (before != null && before.verified) return null;
    _posts[key] = (id: id, verified: verified);
    while (_posts.length > 512) {
      _posts.remove(_posts.keys.first);
    }
    return verified && before != null && before.id != id ? before.id : null;
  }

  int _deliverChecked(XprsPacket p, String topic, Uint8List? key,
      {required String bearer,
      required bool forUs,
      required int rssi,
      required String freq,
      required bool request,
      bool looked = false}) {
    final sig = p.has('sig') ? xprsVerify(p, key).name : XprsSigState.unsigned.name;
    // A plain message that does not verify, from an author whose verified
    // message at the same second is held: a damaged copy of that one (a
    // Bluetooth hop that sent an earlier copy's tail, parts of two copies
    // joined). Never a second message in a room (xprsOneCopyEach).
    final plain = p.type == 'message' &&
        !p.has('n') && !p.has('edit') && !p.has('remove') && !p.has('x');
    final verified = sig == XprsSigState.verified.name;
    if (plain && !verified && !looked) {
      return _unlessHeld(p, () => _deliverChecked(p, topic, key,
          bearer: bearer, forUs: forUs, rssi: rssi, freq: freq, request: request, looked: true));
    }
    if (plain && !verified && (_posts[_postOf(p)]?.verified ?? false)) {
      damagedCopies++; // it came while the signature was checked
      return 0;
    }
    if (forUs && sig == XprsSigState.unverified.name) {
      unknownSigner++;
      final who = NostrCrypto.bareCallsign(p['f'] ?? '');
      if (who.isNotEmpty) onUnknownSigner?.call(who);
    }
    final row =
        packetRow(p, sig: sig, bearer: bearer, forUs: forUs, rssi: rssi, freq: freq, request: request);
    if (p.type != 'message') return _publish(topic, row);
    // What the core knows of this message beyond its packet, as the opened
    // shape says it (deliverMessage): fetched as history, the person's own
    // words from elsewhere, the copy it takes the place of. A group's plain
    // post arrives in THIS shape, and without them a bridge's replay of a
    // group an X5 states rang as news and the person's own words came in
    // as somebody else's (2026-12-24).
    final id = '${row['id']}';
    final history = _history.contains(id);
    final own = _own.contains(id);
    // A gateway's copy of a message this device translated itself from the
    // person's own account takes that one's place (XprsGatewayDedup).
    // And the signed copy of a post takes the place of a damaged one that was
    // handed over before it.
    final replaces = _replacing[id] ??
        (plain ? _handed(p, id, verified) : null) ??
        (xprsNetworkOf(p['f'] ?? '') == bearer
            ? null
            : XprsGatewayDedup.instance.replacesOf(p));
    if (history || own || replaces != null) {
      // The packet stays last (see packetRow).
      final packet = row.remove('packet');
      if (history) row['history'] = true;
      if (own) row['own'] = true;
      if (replaces != null) row['replaces'] = replaces;
      row['packet'] = packet;
    }
    final engines = _publish(topic, row);
    if (engines > 0) {
      _history.remove(id);
      _own.remove(id);
      _replacing.remove(id);
    }
    return engines;
  }

  /// The row a wapp is handed for [p] (`xprs.<type>`), the same whoever it is
  /// for: the wapps of this device, or a person logged in on its terminal.
  static Map<String, dynamic> packetRow(XprsPacket p,
      {required String sig,
      required String bearer,
      required bool forUs,
      int rssi = 0,
      String freq = '',
      bool request = false}) {
    return <String, dynamic>{
      // Section 5: derived from the packet, never transmitted, so a copy
      // heard twice over two bearers is recognised once. A wapp needs it to
      // dedup and to name the packet in a reply or a receipt.
      'id': xprsIdentifier(p),
      'type': p.type,
      'from': p['f'] ?? '',
      ...carriedFields(p),
      // The person's own account on another network wrote it (carried in
      // by a gateway, or read back from the archive): their own words.
      if (!p.has('sig') && isOwnForeign(p['f'] ?? '')) 'own': true,
      'to': p['d'] ?? '',
      'ts': p['ts'] ?? '',
      'forUs': forUs,
      if (request) 'request': true,
      'sealed': p.has('x'),
      // §9.2.1: an `xr:` field means part of the content is redacted (bars in
      // the text). The one honest marker — set here regardless of which bearer
      // (BLE, LoRa, LAN, Reticulum) carried the packet — so a wapp renders the
      // message tappable and asks the core to open it. Never a guess from bars.
      'obfuscated': p.has('xr'),
      // XPRS.md 9.11's verdict, NORMALISED: 'global' | 'regional' | 'local'
      // | 'country' | 'unknown'.
      //
      // A wapp can read `scope:` out of `packet` and three of them will get it
      // wrong the same way, because an ABSENT field, an empty one and the word
      // `global` are one answer and only the third looks like it. The core
      // already owns that reading -- `xprsScope` is the function the
      // publisher's own reach gate calls -- so it states the verdict here, for
      // the same reason it states `forUs`, `sealed` and `sig` rather than
      // leaving each wapp to re-derive them. The country codes stay in
      // `packet` for whoever needs the letters.
      'scope': xprsScope(p).scope.name,
      // And whether it came from inside that scope: false for a packet heard
      // on a bearer wider than its scope (scope:local off Reticulum) or with a
      // scope word nobody here knows. Decided here, once, at the receive
      // point; a wapp files such a packet in no scoped room (9.11.1).
      'inRange': xprsReachAdmits(xprsScopeReach(p), xprsBearerReach(bearer)),
      // How it got here. `via:` is the §13 relay chain and is already on the
      // wire; `bearer` and `rssi` are what this station observed.
      'bearer': bearer,
      'rssi': rssi,
      if (freq.isNotEmpty) 'freq': freq,
      'via': p['via'] ?? '',
      'link': p['link'] ?? '',
      'sig': sig,
      // The packet, parsed by the core, in its JSON form (XPRS.md 4.10):
      // every field by key, `m` the words alone (sig: and via: are their own
      // keys). A wapp reads `t:poll`'s options or `f:` here and never touches
      // the wire text: one codec, in the core (2026-12-08), so a change of
      // the format is one change.
      // LAST, after the row's own keys: its fields share names with them
      // (`sig` the packet's signature vs the row's verdict, `ts`, `via`,
      // `scope`), and a wapp reading the row's keys must meet those first.
      'packet': p.toJson(),
    };
  }

  /// Publish a message that arrived already decoded rather than as a packet
  /// (the LXMF lane). It is a `t:message` in everything but framing.
  /// [id] is the §5 identifier of the packet the text came out of, empty when
  /// it did not come out of one (a foreign LXMF message has no packet). It is
  /// what §13.7 puts in a receipt's `r:`, so a wapp reporting "a person read
  /// this" has something to name.
  XprsDelivery deliverMessage({
    String from = '',
    required String content,
    String title = '',
    String bearer = 'rns',
    Object? ts,
    String id = '',
    String call = '',
    String sig = '',
    String file = '',
    String size = '',
    String name = '',
    bool obfuscated = false,
    bool sealed = false,
    String edit = '',
    String remove = '',
    String r = '',
    String tag = '',
    String gateway = '',
  }) {
    // An XPRS wire is protocol, not correspondence: a `t:...`/`x:...` body
    // that leaked this far is a bug upstream, and it must never surface as a
    // chat bubble. Refused here, once, for every lane.
    if (xprsLooksLikeWire(content)) {
      refusedProtocol++;
      return XprsDelivery.refused;
    }
    if (title.startsWith('#') &&
        !groupAuthorMayPost(title.substring(1), call)) {
      refusedGroupAuthor++;
      return XprsDelivery.refused;
    }
    // Read, not taken: a message nobody was listening for is offered again
    // (MeshCourier._retryUndelivered) and must still be history, still theirs.
    final history = id.isNotEmpty && _history.contains(id);
    final parent = call.isEmpty ? '' : XprsNames.parentOf(call);
    final own = id.isNotEmpty && _own.contains(id);
    final replaces = id.isEmpty ? null : _replacing[id];
    final engines = _publish(rxTopicFor('message'), {
        'id': id,
        'type': 'message',
        'from': from,
        // The sender's CALLSIGN where we know it. `from` is a Reticulum
        // delivery destination, which is what addresses a reply but is not
        // what a person is called — a wapp given only the hex had to keep its
        // own hex-to-name table and ask the host to fill it in.
        'call': call,
        // §9.1's verdict, computed by the core and reported rather than
        // discarded: verified | unverified | forged | unsigned. A wapp with
        // no answer here invents a signature scheme of its own; chat did.
        'sig': sig,
        'to': title.startsWith('#') ? title : '',
        'content': content,
        'title': title,
        'ts': ts,
        'forUs': !title.startsWith('#'),
        'bearer': bearer,
        'rssi': 0,
        // XPRS.md 7.7.7: the reference to an attached file travels as its own
        // field, not inside the caption, so it survives a sealed 1:1 where the
        // caption does not. The packet shape hands the wapp every field
        // verbatim; this decoded shape has to name them, or the 1:1 path would
        // be the one place a picture could arrive and not be rendered.
        'file': file,
        'size': size,
        'name': name,
        // §6.2.1: part of this is behind a passphrase. It is stated on the
        // packet-shaped row above from `xr:`, and it has to be stated here too
        // or the SAME message is tappable in the Local room and dead in a 1:1
        // -- the reader sees bars, taps, and nothing can ever open them. The
        // caller reads it off the packet; a message with no packet behind it
        // (a foreign LXMF one) has no `xr:` and defaults to false.
        'obfuscated': obfuscated,
        // §9.2: whether this body travelled sealed. The packet-shaped row says
        // it from `x:`; this decoded shape comes AFTER the core opened it, so
        // the core has to say it here or the wapp can only conclude "clear
        // text" and draw every incoming 1:1 with an open lock.
        'sealed': sealed,
        // XPRS.md 7.8: the §5 identifier of the packet this one CORRECTS
        // (`edit:`, the original, never an earlier edit), or the one it
        // WITHDRAWS (`r:` with `remove:message`; then `content` is empty and
        // the wapp is being told to destroy the text it holds). Empty for an
        // ordinary message. The core has verified the signature and says so in
        // `sig`; whether the sender is the ORIGINAL's author is the wapp's to
        // judge, because the original is in its store and not in the core's.
        'edit': edit,
        'remove': remove,
        // 7.4: the §5 identifier this message answers, from `r:`, which a
        // sealed message carries in its envelope like a plain one (6.2).
        // Empty for a withdrawal, whose `r:` is in [remove].
        'r': remove.isEmpty ? r.trim().toLowerCase() : '',
        // 4.5: the labels its sender chose, by which a wapp knows its own.
        'tag': tag,
        if (history) 'history': true,
        if (own) 'own': true,
        if (replaces != null) 'replaces': replaces,
        // The conversation this one is a folder of (a Telegram topic's
        // group): the wapp files it under that one, as XPRS.md 10.2's
        // folders are.
        if (parent.isNotEmpty) 'in': parent,
        // The network the writer is on (XPRS.md 3.2), so a wapp files mail
        // from an e-mail address apart from chat, and the gateway that
        // carried it in (its `via:`, which vouches for it).
        if (xprsNetworkOf(call) case final net?) 'network': net,
        if (gateway.isNotEmpty) 'gateway': gateway,
      });
    if (engines == 0) return XprsDelivery.noSubscriber;
    _history.remove(id);
    _own.remove(id);
    _replacing.remove(id);
    return XprsDelivery.delivered;
  }

  /// The fate of a message THIS station sent: delivered, read.
  ///
  /// Its own topic, because it is not a packet somebody heard -- it is an
  /// answer about one of ours. A wapp subscribes to draw the tick it used to
  /// assert on its own.
  ///
  /// [newId] is set when a message that waited for its recipient's key
  /// (XprsKeyWait) finally went: [id] is the held id the wapp keyed the
  /// bubble on, and [newId] the §5 identifier it is known by from now on.
  int deliverStatus({
    required String id,
    required String peer,
    required String state,
    String newId = '',
  }) =>
      _publish('xprs.status.tx', {
        'id': id,
        'peer': peer,
        'state': state,
        if (newId.isNotEmpty) 'newId': newId,
        if (newId.isNotEmpty) 'sealed': true,
      });

  int _publish(String topic, Map<String, dynamic> row) {
    final n = WappEventBroker.instance.publish('core', topic, jsonEncode(row));
    published++;
    if (n == 0) {
      noSubscriber++;
      if (noSubscriber <= 3 || noSubscriber % 100 == 0) {
        LogService.instance
            .add('Delivery: $topic reached no subscriber ($noSubscriber)');
      }
    }
    try {
      onPublish?.call(topic, row);
    } catch (_) {}
    return n;
  }

  static void debugReset() {
    refusedProtocol = 0;
    refusedGroupAuthor = 0;
    unknownSigner = 0;
    onUnknownSigner = null;
    published = 0;
    noSubscriber = 0;
    partsHeld = 0;
    partsJoined = 0;
    onPublish = null;
    instance._parts.clear();
  }
}
