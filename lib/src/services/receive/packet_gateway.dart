/*
 * packet_gateway — the one door every received mesh packet comes through.
 *
 * A received frame used to be demuxed wherever it happened to land. The same
 * four-line XBLOB/MSP/parcel cascade was written out at four GATT call sites,
 * `XprsPacket.parse` was repeated at five more, and each copy decided on its
 * own what to do when the parse returned null. That is how the shortcuts got
 * in: nothing was refused, nothing errored, and each new lane only had to
 * forget one call to deliver nothing at all.
 *
 * docs/architecture.md already says a wapp "is not told which radio carried
 * the message" and names transport logic in a wapp as the first recurring
 * mistake. This file is the other half of that rule: the core decides what a
 * frame IS in exactly one place, and every transport becomes a byte source.
 *
 * ── What comes through here ──────────────────────────────────────────────
 * The mesh/message-bearing lanes, whatever carried them:
 *   XPRS text wires · legacy compact frames · MSP session frames ·
 *   XBLOB blocks · BLE parcels
 * over BLE5 advertising, GATT (both roles, both stacks), LAN, TCP and
 * Reticulum. An RNS-tagged GATT payload does NOT come through here -- it is
 * stripped and handed to the Reticulum interface before this point
 * (`ble_service_io`), because Reticulum owns its own framing. This header
 * claimed otherwise until an audit checked it. LoRa and ESPNow have no receive path on this device today --
 * both are bearer LABELS only (`kBearers`, `hal_lora_recv` is a stub) -- so a
 * packet of theirs arrives relayed by a station and enters as one of the
 * above. The bearer argument is ready for them the day a radio ships.
 *
 * ── What deliberately does NOT ───────────────────────────────────────────
 * Not every byte the app ingests is a packet. DHT records, I2P tunnel cells,
 * torrent pieces, HTTP media uploads, deep links, the NOSTR hero feed,
 * WiFi-Direct negotiation and the binary mesh beacon carry no message and
 * have their own paths. Routing them through here would build a god-object
 * and would not make one message more reliable. If you are about to add a
 * case for one of them, that is the signal it belongs somewhere else.
 *
 * ── The rule ─────────────────────────────────────────────────────────────
 * A transport hands over bytes and a label. It does not parse, it does not
 * decide, and it does not reach past this file to `XprsIngest`, `MeshCourier`
 * or the inbox. `tool/arch_guard.dart` (`one-receive-door`) fails the build
 * when it does, because a rule nobody checks is a rule that lasts one sprint.
 */
import '../people/xprs_people.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import '../mesh/mesh_custody.dart';
import '../mesh/mesh_service.dart';
import '../mesh/mesh_session.dart' show mspIsFrame;
import '../mesh/xblob_service.dart';
import '../xprs/xprs_gateway_dedup.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_gossip.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_ingest.dart';
import 'rx_cost.dart';
import 'wapp_delivery.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_sig.dart';

/// How the bytes reached us. Not the bearer — the shape of the arrival.
enum RxLane {
  /// A connectionless broadcast: BLE5 extended advertising, LAN UDP.
  advert,

  /// A connection: GATT (either role), TCP.
  session,

  /// A reassembled or routed payload handed up by a lower layer.
  datagram,
}

/// What the gateway made of a frame. Returned so a caller can act on the
/// decision without repeating it — the parcel lane is the one that must.
enum RxVerdict {
  /// Taken by the bulk file transfer session.
  blob,

  /// Taken by an MSP custody/session exchange.
  session,

  /// An XPRS packet; handed to the funnel.
  xprs,

  /// A legacy compact frame; handed to the custody tap.
  compact,

  /// None of the above on a connection — it belongs to the parcel
  /// reassembler, which is a codec and not a decision. The caller feeds its
  /// queue and the reassembled result comes back through [receive].
  parcel,

  /// Nothing here. Counted, not logged per frame.
  ignored,
}

class PacketGateway {
  PacketGateway._();
  static final PacketGateway instance = PacketGateway._();

  /// Counters, because the receive path was unobservable and that is how
  /// three rounds of fixes needed a screenshot to evaluate. One line a
  /// minute from the caller's own telemetry beats a line per frame
  /// (docs/performance.md 8.10).
  static int blobs = 0;
  static int sessions = 0;
  static int xprsFrames = 0;
  static int compactFrames = 0;
  static int parcels = 0;
  static int ignored = 0;

  /// A message of another network that a second gateway translated under
  /// another §5 identifier (XPRS.md 9.11.5), dropped at the door: the
  /// archive, the courier, the repeater and the wapps all see one copy.
  static int translatedTwice = 0;

  /// On the LAN, the same datagram again from the same sender within
  /// [echoMs], dropped before the funnel. The LAN bearer sends every
  /// packet to the broadcast address, each subnet's broadcast and every
  /// known peer (WiFi drops broadcast), so each listener hears it two to
  /// five times; every copy ran the whole receive path, and on a busy LAN
  /// that alone kept a phone's main thread (where Android runs Dart) busy
  /// enough to stop answering (the Hotwav, 2026-12-08: 7709 datagrams in four
  /// minutes, 497 different). Short, so a command said again because its
  /// answer was lost is still heard and answered again.
  ///
  /// A signed packet is known again by its signature, whatever its `via:`
  /// says (the owner, 2026-12-08): every relayed copy carries the author's
  /// signature unchanged, and differs only in the one field nobody signs.
  /// Those copies are kept off the funnel for [repeatMs],
  /// but are still shown to [onRepeat]: hearing somebody else relay it is
  /// what makes a waiting repeater stand down (13.2.1), and without it
  /// every phone would relay what it no longer hears relayed.
  static int echoes = 0;
  static const int echoMs = 2000;
  static const int repeatMs = 10000;
  static final Map<int, int> _echo = {};

  /// A signed packet heard again on [bearer] within [repeatMs], kept off the
  /// funnel (see [echoes]). MeshService hands it to the digipeater.
  static void Function(XprsPacket p, String bearer, String wire)? onRepeat;

  /// Packets that arrive while the mesh is being wired ([hold]), in order.
  static List<void Function()>? _waiting;
  static bool _handing = false;
  static Timer? _holdEnds;
  static const int _waitingMax = 2000;

  /// Keep what arrives until [release]: the mesh opens its stores one in each
  /// turn of the thread that draws, and a packet between two of them would meet
  /// an archive that is not there. A start that fails lets go by itself.
  static void hold() {
    _waiting ??= [];
    _holdEnds?.cancel();
    _holdEnds = Timer(const Duration(seconds: 30), () => unawaited(release()));
  }

  /// Hand on what waited, each in a turn of its own and in its order; what
  /// arrives meanwhile goes behind it.
  static Future<void> release() async {
    _holdEnds?.cancel();
    _holdEnds = null;
    final q = _waiting;
    if (q == null || _handing) return;
    _handing = true;
    try {
      // From the front without moving the rest: [q] grows while this runs.
      for (var i = 0; i < q.length; i++) {
        _through = true;
        try {
          q[i]();
        } catch (e) {
          LogService.instance.add('Gateway: a packet that waited threw: $e');
        } finally {
          _through = false;
        }
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      _waiting = null;
      _handing = false;
    }
  }

  /// What waits for a signature, by callsign: an identity whose key is being
  /// checked on the crypto thread, and whatever else that callsign said since.
  /// Checked here it held the thread that draws for 20 to 50 ms each, and a
  /// start hears dozens (TANK2, app performance.md 8.69). The rest waits behind
  /// it, because a message or a command is only believed with the key.
  ///
  /// A receipt and the word of a station that it keeps a message (12.7.1) wait
  /// the same way: both are believed by their signature alone, and nobody
  /// checked it before the funnel did (110 ms for one, same place). So do a
  /// decoration, which names no key, whom a station hears ([XprsGossip]) and
  /// what is asked of this station.
  static final Map<String, List<(XprsPacket, void Function())>> _behind = {};
  static const int _behindMax = 200;
  static String _freed = '';

  static bool _afterKey(XprsPacket p, void Function() again) {
    if (!WappDelivery.verifyOffThread) return false;
    final from = (p['f'] ?? '').toUpperCase();
    if (from.isEmpty || from == _freed) return false;
    final q = _behind[from];
    if (q != null) {
      if (q.length >= _behindMax) return false;
      q.add((p, again));
      return true;
    }
    if (!_onItsWord(p) || xprsVerdictKnown(p, _keyOf(p, from))) return false;
    unawaited(_handOn(from, _behind[from] = [(p, again)]));
    return true;
  }

  static bool _onItsWord(XprsPacket p) =>
      p.type == 'identity' ||
      p.type == 'receipt' ||
      (p.type == 'observation' &&
          (p['s'] == 'held' ||
              (p.has('hears') &&
                  XprsGossip.instance.wouldAcceptHears(
                      (p['f'] ?? '').trim().toUpperCase())))) ||
      ((p.type == 'command' || p.type == 'request') && _askedOfUs(p));

  static bool _askedOfUs(XprsPacket p) {
    final to = NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase();
    final a = XprsArchive.instance;
    return to.isNotEmpty &&
        (to == a.archiverName.toUpperCase() ||
            to == NostrCrypto.bareCallsign(a.selfCallsign).toUpperCase());
  }

  /// The key [p] is checked with: the one an identity names, else the one this
  /// station knows its author by. Null: nothing to check ahead.
  static Uint8List? _keyOf(XprsPacket p, String from) => p.type == 'identity' && p.has('k')
      ? _keyNamed(p)
      : XprsArchive.instance.keyResolver?.call(from);

  static Uint8List? _keyNamed(XprsPacket p) {
    final k = p['k'] ?? '';
    if (!k.startsWith('npub1')) return null;
    try {
      final hex = NostrCrypto.decodeNpub(k);
      return hex.length == 64 ? Uint8List.fromList(HEX.decode(hex)) : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _handOn(
      String from, List<(XprsPacket, void Function())> q) async {
    try {
      // What arrives meanwhile goes behind: [q] grows while this runs.
      for (var i = 0; i < q.length; i++) {
        final (p, again) = q[i];
        if (_onItsWord(p)) {
          try {
            await xprsWarmVerdict(p, _keyOf(p, from));
          } catch (_) {/* checked where it is needed, as before */}
        } else {
          await Future<void>.delayed(Duration.zero);
        }
        if (!identical(_behind[from], q)) return; // reset meanwhile
        final through = _through;
        _through = true;
        _freed = from;
        try {
          again();
        } catch (e) {
          LogService.instance.add('Gateway: a packet behind a key threw: $e');
        } finally {
          _through = through;
          _freed = '';
        }
      }
    } finally {
      if (identical(_behind[from], q)) _behind.remove(from);
    }
  }

  /// The packet being taken in is one that waited.
  static bool _through = false;

  static bool _keep(void Function() again) {
    final q = _waiting;
    if (q == null || _through || q.length >= _waitingMax) return false;
    q.add(again);
    return true;
  }

  /// Set by tests to observe every arrival without standing up a radio.
  /// One slot, like the funnel's own hooks.
  static void Function(String bearer, RxLane lane, RxVerdict verdict)? onFrame;

  /// A parsed XPRS packet, after the funnel has seen it.
  ///
  /// Set by MeshService for §13.1 repeating and beacon handling. That is the
  /// "what do we do with it next" half of receiving -- bridging and
  /// re-broadcasting are core decisions, and they belong on this side of the
  /// door rather than inside whichever radio happened to hear the packet.
  static void Function(
          XprsPacket p, String bearer, String peer, int rssi, String wire)?
      onXprsPacket;

  /// A packet heard here, for a gateway onto a network that is not XPRS
  /// (XPRS.md 9.11.3): the MQTT uplink republishes what the stations around
  /// this one said. Fired for what came over a bearer of our own, never for
  /// what came off the internet (`receiveInternet`), which travels already.
  static void Function(XprsPacket p, String bearer, String wire)? onHeardForGateway;

  static void debugReset() {
    _holdEnds?.cancel();
    _holdEnds = null;
    _waiting = null;
    _handing = _through = false;
    _behind.clear();
    _freed = '';
    blobs = sessions = xprsFrames = compactFrames = parcels = ignored = 0;
    translatedTwice = 0;
    echoes = 0;
    _echo.clear();
    onRepeat = null;
    XprsGatewayDedup.instance.debugReset();
    onFrame = null;
    onXprsPacket = null;
    onHeardForGateway = null;
  }

  /// Take a received frame from any bearer.
  ///
  /// [bearer] is a word from `kBearers` (`ble`, `lan`, `rns`, …) — what a
  /// radio person would call it, and what the monitor and archive file it
  /// under. [serverSide] matters only on a GATT session, where the same
  /// bytes mean different things to the two roles.
  ///
  /// [viaApi] marks a wire handed in by the station's HTTP API (the web chat
  /// page): heard on bearer `lan`, delivered through the page, and never a
  /// station a held packet can be re-aired to (XprsIngest.heard). An
  /// internal flag, never a word on the wire. [localLink] says whether that
  /// visitor is on the station's own network, which is what decides whether
  /// the hearing is radio truth for the gossip's durable layer (12.9.4).
  /// FNV-1a over [bytes] and [salt]: microseconds, where the copy it saves
  /// costs a signature check and the whole funnel.
  static bool _seenAgain(List<int> bytes, String salt, int windowMs) {
    var h = 0x811c9dc5;
    for (final b in bytes) {
      h = ((h ^ b) * 0x01000193) & 0xffffffff;
    }
    for (final c in salt.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    h = (h << 8) ^ bytes.length;
    final now = DateTime.now().millisecondsSinceEpoch;
    final had = _echo[h];
    // From the first hearing, not the latest: a packet aired again and again
    // is still taken in once per window.
    final again = had != null && now - had <= windowMs;
    if (!again) _echo[h] = now;
    if (_echo.length > 512) {
      _echo.removeWhere((_, ms) => now - ms > repeatMs);
      while (_echo.length > 512) {
        _echo.remove(_echo.keys.first);
      }
    }
    return again;
  }

  RxVerdict receive(
    Uint8List bytes, {
    required String bearer,
    required RxLane lane,
    String peer = '',
    int rssi = 0,
    bool serverSide = false,
    bool viaApi = false,
    bool? localLink,
    /// The frequency it was heard on, from a radio that has one (`144.800MHz`).
    String freq = '',
  }) {
    if (bytes.isEmpty) {
      ignored++;
      return _done(bearer, lane, RxVerdict.ignored);
    }

    // Order matters and is the order the four GATT call sites already used:
    // the binary lanes identify themselves by magic and are cheap to test,
    // so they are asked first and a text parse is never attempted on them.
    if (XblobService.instance.onFrame(bytes, serverSide: serverSide)) {
      blobs++;
      return _done(bearer, lane, RxVerdict.blob);
    }
    final cost = RxCost.instance;
    var at = cost.now;
    if (mspIsFrame(bytes)) {
      final taken =
          MeshSessionManager.instance.onFrame(bytes, serverSide: serverSide);
      at = cost.lap('session', at, () => '$bearer ${bytes.length}B');
      if (taken) {
        sessions++;
        return _done(bearer, lane, RxVerdict.session);
      }
    }

    // Text from here down. `allowMalformed` because a frame off the air is
    // not a promise of valid UTF-8, and a decode throw would take the whole
    // receive path down with it.
    final packetSized = bytes.length <= XprsPacket.maxReadBytes;
    final text = packetSized ? utf8.decode(bytes, allowMalformed: true) : '';
    final p = packetSized ? XprsPacket.parse(text) : null;
    if (p != null) {
      void again() => receive(bytes,
          bearer: bearer,
          lane: lane,
          peer: peer,
          rssi: rssi,
          serverSide: serverSide,
          viaApi: viaApi,
          localLink: localLink,
          freq: freq);
      if (_keep(again) || _afterKey(p, again)) return RxVerdict.xprs;
    }
    // The LAN only: the storm was measured there, and Bluetooth's advert
    // rotation and custody hand-overs depend on hearing a frame again.
    if (p != null && peer.isNotEmpty && bearer == 'lan') {
      final sig = p['sig'];
      final again = sig != null && sig.isNotEmpty
          // Direct and relayed counted apart: the author's own copy says it
          // is in range, which a relay's copy heard first must not hide.
          ? _seenAgain(utf8.encode('$bearer|$sig|${p.has('via')}'), '', repeatMs)
          : _seenAgain(bytes, '$bearer|$peer', echoMs);
      if (again) {
        echoes++;
        if (sig != null && sig.isNotEmpty) {
          try {
            onRepeat?.call(p, bearer, text);
          } catch (e) {
            LogService.instance.add('Gateway: repeat handler threw: $e');
          }
        }
        return _done(bearer, lane, RxVerdict.ignored);
      }
    }
    if (p != null && XprsGatewayDedup.instance.duplicate(p)) {
      translatedTwice++;
      return _done(bearer, lane, RxVerdict.ignored);
    }
    if (p != null) {
      at = cost.lap('parse', at);
      String what() => 't:${p['t'] ?? ''} f:${p['f'] ?? ''} $bearer';
      xprsFrames++;
      // The hardware address this packet came from is its sender's own when
      // nobody relayed it (no via:) and it came over a radio that has one.
      if (peer.isNotEmpty && !p.has('via') && bearer.startsWith('ble')) {
        final from = p['f'] ?? '';
        if (from.isNotEmpty) {
          XprsPeople.instance.noteAddress(from, XprsIdType.ble, peer);
        }
      }
      XprsIngest.heard(
        p,
        bearer: bearer,
        selfCallsign: MeshService.instance.tableCallsign,
        selfAliases: MeshService.instance.tableAliases,
        rssi: rssi,
        viaApi: viaApi,
        localLink: localLink,
        peer: peer,
      );
      at = cost.lap('heard', at, what);
      try {
        onXprsPacket?.call(p, bearer, peer, rssi, text);
      } catch (e) {
        LogService.instance.add('Gateway: post-funnel handler threw: $e');
      }
      try {
        onHeardForGateway?.call(p, bearer, text);
      } catch (e) {
        LogService.instance.add('Gateway: gateway handler threw: $e');
      }
      at = cost.lap('post', at, what);
      // Hand it to whichever wapps asked for this TYPE (§4.2). One topic per
      // `t:` value, so a feed wapp takes `t:status`, a poll wapp takes
      // `t:poll`, and neither has to see the other's traffic to find its own.
      try {
        // `forUs` is XprsArchive's answer, not a comparison written here.
        // This used to test the WHOLE string against our callsign, so a 1:1
        // to another of our own devices (X1SELF-2, XPRS.md 3.1) read as
        // somebody else's, and a 1:1 to the callsign we aired before setting
        // a licensed one would have too.
        WappDelivery.instance.deliverPacket(
          p,
          bearer: bearer,
          rssi: rssi,
          freq: freq,
          forUs: XprsArchive.instance.addressesUs(p['d']),
        );
      } catch (e) {
        LogService.instance.add('Gateway: wapp delivery threw: $e');
      }
      cost.lap('wapps', at, what);
      return _done(bearer, lane, RxVerdict.xprs);
    }

    // A connection's leftovers belong to the parcel reassembler; a
    // broadcast's leftovers are the legacy compact frame, which only the
    // custody tap understands (overheard `?ACK`s purge, our own 1:1s feed
    // the have-bloom, other people's get parked — docs/mesh.md §6).
    if (lane == RxLane.session) {
      parcels++;
      return _done(bearer, lane, RxVerdict.parcel);
    }

    if (MeshFrameShape.looksCompact(bytes)) {
      compactFrames++;
      MeshCustodyDelegate.onAirFrame(bytes, outbound: false);
      return _done(bearer, lane, RxVerdict.compact);
    }

    ignored++;
    return _done(bearer, lane, RxVerdict.ignored);
  }

  /// The internet lane, which is a different rule and not a different door.
  ///
  /// Reticulum traffic is not bounded by radio range, so it is admission-gated
  /// (§13.12/§12.3) and never becomes a sighting — [XprsIngest.reticulum]
  /// owns that policy. It gets its own entry because the payload arrives as a
  /// wire with a source label rather than as bytes off a radio, not because
  /// the lane is allowed to route itself.
  void receiveInternet(String from, Uint8List payload,
      {String bearer = 'rns'}) {
    if (payload.isEmpty) return;
    void again() => receiveInternet(from, payload, bearer: bearer);
    if (_keep(again)) return;
    final cost = RxCost.instance;
    var at = cost.now;
    final p = XprsPacket.parse(utf8.decode(payload, allowMalformed: true));
    if (p != null && _afterKey(p, again)) return;
    // The bearer is the author's own network: this device read the person's
    // account there and translated the message itself.
    if (p != null &&
        XprsGatewayDedup.instance.duplicate(p,
            local: xprsNetworkOf(p['f'] ?? '') == bearer)) {
      translatedTwice++;
      _done(bearer, RxLane.datagram, RxVerdict.ignored);
      return;
    }
    xprsFrames++;
    String what() => 't:${p?['t'] ?? ''} f:${p?['f'] ?? ''} $bearer';
    XprsIngest.reticulum(from, payload, bearer: bearer);
    at = cost.lap('netHeard', at, what);
    // Where to write to the sender, from its own signed word (lx:).
    if (p != null) RnsService.instance.noteSignedLx(p);

    // AND HAND IT TO THE WAPPS. Reticulum is how two of our stations talk
    // over the internet -- `_ReticulumBearer` puts an XPRS wire in an LXMF
    // message and the router feeds it to the funnel -- so for XPRS it is a
    // link like BLE or LAN and a packet that arrives on it is delivered the
    // same way.
    //
    // It was not. `receive` published every heard packet on its `xprs.<type>`
    // topic and this path published nothing, so a wapp subscribed to
    // `xprs.message` got everything from BLE and LAN and silently missed
    // every message that came over the internet. That was mine, introduced
    // when the bus was wired.
    //
    // Still NOT fired here: `onXprsPacket`, which drives §13.1 repeating.
    // Handing a packet to a wapp and repeating it onto a radio are different
    // questions, and only the first one applies to a packet off the internet
    // (§13.11.3).
    if (p != null) {
      try {
        WappDelivery.instance.deliverPacket(
          p,
          bearer: bearer,
          forUs: XprsArchive.instance.addressesUs(p['d']),
        );
      } catch (e) {
        LogService.instance.add('Gateway: wapp delivery threw (rns): $e');
      }
      cost.lap('netWapps', at, what);
    }
    _done(bearer, RxLane.datagram, RxVerdict.xprs);
  }

  RxVerdict _done(String bearer, RxLane lane, RxVerdict v) {
    try {
      onFrame?.call(bearer, lane, v);
    } catch (e) {
      LogService.instance.add('Gateway: observer threw: $e');
    }
    return v;
  }
}

/// The one test that says whether bytes are the legacy compact frame.
///
/// Extracted so the gateway does not guess. `MeshFrame.parse` states the rule:
/// a compact frame always contains two `\x1F` separators and an XPRS packet
/// contains none. Previously the answer was "whatever `XprsPacket.parse`
/// rejected", which swept malformed and unknown frames into the custody tap
/// as though they were compact.
class MeshFrameShape {
  static const int _sep = 0x1F;

  static bool looksCompact(Uint8List bytes) {
    var seps = 0;
    for (final b in bytes) {
      if (b == _sep && ++seps >= 2) return true;
    }
    return false;
  }
}
