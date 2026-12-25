/*
 * xprs_bridge — what this station does with a packet meant for somebody else.
 *
 * The firmware has had this since it had bearers, in `bridge_out`
 * (firmware/common/xprs_app/xprs_app.c). It knows which medium a packet
 * arrived on, offers it to every OTHER medium, and repeats it on the one it
 * came from:
 *
 *     if (from != FROM_LAN  && igate)  xprslan_offer(...);
 *     if (from != FROM_BLE  && bridge) xprsble_offer(...);
 *     ...
 *     if (from == FROM_BLE  && digi_ble_on) xprsble_digipeat(...);
 *
 * The phone had half of one of those. `XprsDigipeater.heard` took no bearer at
 * all, so the only thing it could do was air on a single hardcoded lane
 * (`if (b.name != 'ble5') continue;`) — meaning a packet heard on the LAN was
 * repeated onto Bluetooth and never back onto the LAN, and a packet heard on
 * Bluetooth never reached the LAN. An unlabelled gateway in one direction and
 * a wall in the other. This file is the missing half.
 *
 * ── Two different jobs, deliberately not one ─────────────────────────────
 *
 * DIGIPEAT (§13.1) puts a packet back on the medium it came from, for stations
 * past the sender's reach but inside ours. It is jittered and cancellable
 * (§13.2.1) because everyone in earshot heard the same packet at the same
 * moment. That is [XprsDigipeater]'s.
 *
 * BRIDGE carries it to a medium it has not been on. No jitter and no cancel:
 * nobody else on THIS side heard it, so there is nothing to collide with and
 * nothing to stand down for. That is this file's.
 *
 * ── What stops it being a flood ──────────────────────────────────────────
 *
 * The same four rules the digipeater rests on, checked in the same routine
 * ([relayable] — MeshService._relayable): the §13.1 hop budget, §13.2's loop
 * check, §13.2.2's named-relay list, and the `via:` append that makes this
 * station visible as a hop. A bridge is a relay and pays a relay's price.
 *
 * Plus two the bridge alone needs:
 *
 *   §13.11.1  a `local` packet never leaves the short-range bearers. BLE and
 *             the LAN are both short-range, so local traffic crosses between
 *             them; it never reaches Reticulum.
 *   §13.11.3  a packet off the internet is not blindly repeated onto a radio.
 *             That one is enforced by not calling this at all from the
 *             Reticulum lane — see PacketGateway.receiveInternet.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../log_service.dart';
import '../preferences_service.dart';
import '../power_state.dart';
import '../reticulum/rns_service.dart';
import 'xprs_callsign.dart';
import 'xprs_id.dart';
import 'xprs_mailbox.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

/// What a packet is, for the bridge: who would miss it on the other side.
enum XprsBridgeKind {
  /// Something a person said or a sensor reported: a message, a post, a
  /// like, a receipt, an event, an alert, a file's description, an
  /// observation, a position. Always crosses: many stations have Bluetooth
  /// and LoRa and no LAN at all, and this is what they are there to carry.
  said,

  /// A station announcing itself: its key, what it serves, where to leave
  /// mail for it. The other side needs it now and then, not every time it
  /// is said.
  beacon,

  /// Two stations talking: asks, answers, requests, file pieces, pings.
  /// Worth crossing only toward the one station it is for.
  machine,
}

/// Sort [p] for the bridge (XPRS.md 9; the APRS iGate's rule, 2026-12-10).
XprsBridgeKind xprsBridgeKind(XprsPacket p) {
  switch (p.type) {
    case 'identity':
    case 'service':
    case 'mailbox':
      return XprsBridgeKind.beacon;
    case 'command':
    case 'result':
    case 'request':
    case 'ping':
    case 'pong':
    case 'challenge':
    case 'response':
      return XprsBridgeKind.machine;
  }
  if (!XprsMailbox.worthCarrying(p)) return XprsBridgeKind.machine;
  return XprsBridgeKind.said;
}

/// Where a packet may be carried, from where it was heard.
class XprsBridgePolicy {
  const XprsBridgePolicy({
    this.bridge = true,
    this.archivers = true,
  });

  /// Carry between the short-range bearers — Bluetooth and the LAN.
  ///
  /// On by default on a phone, and the reason is not politeness: a phone is
  /// already listening on both to know who is around, so the packet is in
  /// memory either way and the only cost is the airing. A room where one
  /// person's phone is on the WiFi and another's is not is otherwise two
  /// meshes that cannot see each other.
  final bool bridge;

  /// Hand what is not `local` to the archivers this operator chose (§12.3).
  ///
  /// Directed, over Reticulum, to a station the operator named — not a
  /// broadcast, and not a gateway for the whole internet. A `local` packet is
  /// never offered: §13.11.1 says it does not leave the bearers in range, and
  /// an archiver is not in range of anything.
  final bool archivers;
}

class XprsBridge {
  XprsBridge._();
  static final XprsBridge instance = XprsBridge._();

  /// The §13.1/§13.2 decision plus the `via:` append. The same routine the
  /// digipeater and the §12.8.1 custody release use: one rule, one place.
  String? Function(String wire)? relayable;

  /// Put [wire] on [bearer]. Returns false when that lane refused it.
  Future<bool> Function(String wire, String bearer)? air;

  /// The short-range bearers this device can actually transmit on, in the
  /// vocabulary [XprsMonitor] uses. LoRa is not here because no phone has the
  /// radio; Reticulum is not here because it is not short-range.
  static const List<String> shortRange = ['ble', 'lan'];

  XprsBridgePolicy policy = const XprsBridgePolicy();

  static int bridged = 0;
  static int toArchivers = 0;

  /// §13 said no: the hop budget is spent, we are already in `via:`, or the
  /// sender named its relays and we are not one.
  static int refusedByRule = 0;

  /// The target lane would not take it — on a phone with WiFi off, every
  /// BLE→LAN attempt lands here. Counted apart from [refusedByRule] because
  /// they are different faults: one is the specification working, the other is
  /// a radio that is not there. The bench had 5 of these and no way to tell
  /// which, which is why they are two numbers.
  static int laneUnavailable = 0;

  static int skippedLocal = 0;

  /// Station-to-station talk not for anybody heard on the other side.
  static int notForThere = 0;

  /// Already heard on the lane it would go to (9.2: one copy per lane).
  static int heardThere = 0;

  /// A beacon carried to that lane less than [beaconEvery] ago.
  static int beaconTooSoon = 0;

  /// An old packet replayed (a history answer), not live traffic.
  static int stale = 0;

  /// Addressed to a station that already heard it where it came from.
  static int recipientHadIt = 0;

  /// Heard on a bearer wider than its scope (XPRS.md 9.11): not carried on.
  static int outOfRange = 0;

  /// Identifiers already carried, per target lane, so a packet heard twice is
  /// bridged once. Bounded — a busy room must not turn this into a leak.
  final Map<String, int> _sent = {};
  static const int maxSent = 1024;

  /// How long "already carried" lasts.
  ///
  /// It used to last FOREVER, and the bench showed what that costs: the
  /// stations repeat an identical beacon, so after the first copy every later
  /// one was suppressed silently and the LAN side never heard that station
  /// again. The digipeater has always had a window ([XprsDigipeater.seenMs]);
  /// this is the same idea and the same figure. A beacon repeating every
  /// second is still bridged once a minute, not once ever.
  static const int seenMs = 60000;

  /// Copies suppressed because this lane already carried that packet. Counted,
  /// because a bridge that is working and a bridge that is silently deduping
  /// everything looked identical from outside — which is exactly how long it
  /// took to notice.
  static int alreadyCarried = 0;

  Map<String, dynamic> get json => {
        'bridged': bridged,
        'toArchivers': toArchivers,
        'alreadyCarried': alreadyCarried,
        'refusedByRule': refusedByRule,
        'laneUnavailable': laneUnavailable,
        'skippedLocal': skippedLocal,
        'notForThere': notForThere,
        'heardThere': heardThere,
        'beaconTooSoon': beaconTooSoon,
        'stale': stale,
        'recipientHadIt': recipientHadIt,
        'outOfRange': outOfRange,
        'offered': offered,
        'waiting': waiting,
        'policy': {'bridge': policy.bridge, 'archivers': policy.archivers},
      };

  /// A packet arrived on [bearer]. Carry it to the lanes it has not been on.
  ///
  /// Repeating it on [bearer] itself is NOT done here — that is §13.1's
  /// digipeat, with its own jitter and cancel, and it runs alongside this.
  void heard(XprsPacket p, String wire, String bearer) {
    final relay = relayable;
    final send = air;
    if (relay == null || send == null || bearer.isEmpty) return;

    final id = xprsIdentifier(p);
    if (id.isEmpty) return;
    _sweep();
    final from = _lane(bearer);
    // 9.2: a packet already on a lane is not put there again, whoever put
    // it there. Measured (2026-12-10): two thirds of what the Hotwav carried
    // Bluetooth -> LAN had been on the LAN first, round through a board's
    // bridge and back.
    _remember('$from|$id');

    // XPRS.md 9.11: a scope binds at both ends of a hop. A packet heard on a
    // bearer wider than its scope -- scope:local off Reticulum -- has left
    // its range and goes no further from here; nor does one whose scope word
    // nobody here knows. Local and regional may cross between the local
    // lanes below, and only global reaches the archivers over the internet.
    final reach = xprsScopeReach(p);
    if (!xprsReachAdmits(reach, xprsBearerReach(_lane(bearer)))) {
      outOfRange++;
      return;
    }
    final local = !xprsReachAdmits(reach, XprsReach.global);

    // The §13 decision, once, for every lane this packet might take. A wire
    // that may not be relayed at all is not bridged either.
    final out = relay(wire);
    if (out == null) {
      refusedByRule++;
      return;
    }

    final kind = xprsBridgeKind(p);
    if (policy.bridge) {
      for (final target in shortRange) {
        if (target == from) continue; // digipeat's job, not ours
        final key = '$target|$id';
        if (_sent.containsKey(key)) {
          if (_carried.contains(key)) {
            alreadyCarried++;
          } else {
            heardThere++;
          }
          continue;
        }
        if (!worthBridging(p, kind, from, target)) continue;
        _remember(key);
        _carried.add(key);
        unawaited(_carry(out, target, id, bearer, p.type));
      }
    }
    // Station-to-station talk is the two stations' business, not an
    // archive's.
    if (kind == XprsBridgeKind.machine) return;

    if (local) {
      skippedLocal++;
      return;
    }
    if (policy.archivers) unawaited(_toArchivers(out, id, _lane(bearer)));
  }

  /// Keys of [_sent] that we carried, as opposed to heard on that lane.
  final Set<String> _carried = {};

  /// When a station's beacon of a type was last carried to a lane.
  final Map<String, int> _beaconAt = {};
  static const int maxBeacons = 512;

  /// How often a station's beacon of one type crosses to a lane. Toward
  /// Bluetooth, the shared radio, as rarely as a stranger's key is needed;
  /// toward the LAN, often enough that a Bluetooth-only board stays on the
  /// map. A beacon repeats on its own cadence; the bridge is not that cadence.
  static int beaconEvery(String target) =>
      target == 'ble' ? 30 * 60000 : 10 * 60000;

  /// A packet older than this is a replay (a history answer), not live.
  static const int staleMs = 10 * 60000;

  /// Whether [p], heard on [from], is worth carrying to [target]: the APRS
  /// iGate's rule (2026-12-10). Everything a person said and every sensor
  /// report crosses. Other addressed traffic does not cross toward an
  /// addressee heard here; station talk only toward one heard there.
  /// Station-to-station talk crosses for nobody else. A beacon crosses at
  /// most once per [beaconEvery]. An old replay does not cross.
  bool worthBridging(
      XprsPacket p, XprsBridgeKind kind, String from, String target) {
    // A person's words and a sensor's reading cross whoever heard them
    // already: Bluetooth may be the only way on to a board with LoRa and
    // no LAN (2026-12-10, the owner).
    if (kind == XprsBridgeKind.said) return true;
    final ts = xprsParseTs(p['ts']);
    if (ts != null && now() - ts > staleMs) {
      stale++;
      return false;
    }
    final d = p['d'];
    if (xprsAddressesStation(d)) {
      final to = xprsNormaliseCallsign(d!);
      final hears = hearsOn;
      final here = hears?.call(to, from) ?? false;
      if (here) {
        recipientHadIt++;
        return false;
      }
      final reach = reachesOn ?? hears;
      final there = reach?.call(to, target) ?? false;
      if (kind == XprsBridgeKind.machine && !there) {
        notForThere++;
        return false;
      }
      return true;
    }
    if (kind == XprsBridgeKind.machine) {
      notForThere++;
      return false;
    }
    if (kind == XprsBridgeKind.beacon) {
      final key = '$target|${p['f'] ?? ''}|${p.type}';
      final last = _beaconAt[key];
      final t = now();
      if (last != null && t - last < beaconEvery(target)) {
        beaconTooSoon++;
        return false;
      }
      if (_beaconAt.length >= maxBeacons) {
        _beaconAt.remove(_beaconAt.keys.first);
      }
      _beaconAt[key] = t;
    }
    return true;
  }

  /// The monitor's bearer vocabulary: `ble5` and `ble` are one lane.
  static String _lane(String bearer) {
    final b = bearer.trim().toLowerCase();
    return b == 'ble5' ? 'ble' : b;
  }

  Future<void> _carry(String wire, String target, String id, String from,
      String type) async {
    try {
      final ok = await air!(wire, target);
      if (ok) {
        bridged++;
        LogService.instance
            .add('XPRS: bridged $id t:$type ${_lane(from)} -> $target');
      } else {
        // The lane is off, down, or refused the frame. Not a §13 decision.
        laneUnavailable++;
      }
    } catch (e) {
      LogService.instance.add('XPRS: bridge to $target failed: $e');
    }
  }

  /// Hand a non-local packet to each archiver the operator named.
  ///
  /// Directed over Reticulum, the way [XprsForwarder] hands over held mail: a
  /// named station's LXMF destination, not a broadcast. An archiver we cannot
  /// name is skipped rather than shouted at.
  /// Is [call] heard directly on [lane] now? Set by the core (the monitor's
  /// table); null answers no.
  bool Function(String call, String lane)? hearsOn;

  /// Is [call] heard on [lane] now, first-hand or through relays (a station
  /// behind a Bluetooth-only board that carries LoRa)? Null falls back to
  /// [hearsOn].
  bool Function(String call, String lane)? reachesOn;

  /// Packets not offered to an archiver because it sits on the very network
  /// they arrived on, and heard them itself.
  static int archiverHeardIt = 0;

  /// Copies for the archives heard while this device was on battery, oldest
  /// first: identifier to (wire, lane). In memory and bounded: a restart
  /// forgets them, and then the archives have what others handed them.
  final Map<String, (String, String)> _waiting = {};
  static const int maxWaiting = 500;
  int get waiting => _waiting.length;

  /// Copies handed to the sender, whether or not it confirmed them
  /// ([toArchivers] counts the confirmed ones, which one unacknowledged
  /// packet never is).
  static int offered = 0;

  bool Function() worksForOthers = () => PowerState.instance.worksForOthers;
  bool _watchingPower = false;

  /// The charger is back: what waited goes to the archives, one per turn.
  Future<void> flushWaiting() async {
    while (_waiting.isNotEmpty && worksForOthers()) {
      final id = _waiting.keys.first;
      final (wire, lane) = _waiting.remove(id)!;
      await _toArchivers(wire, id, lane);
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _toArchivers(String wire, String id, String lane) async {
    // One encrypted message per archive per packet heard: on a phone on
    // battery that was ninety a minute with nobody using it
    // (performance.md 8.54). They wait for the charger.
    if (!worksForOthers()) {
      if (!_watchingPower) {
        _watchingPower = true;
        PowerState.instance.profile
            .addListener(() => unawaited(flushWaiting()));
      }
      if (_waiting.containsKey(id)) return;
      if (_waiting.length >= maxWaiting) _waiting.remove(_waiting.keys.first);
      _waiting[id] = (wire, lane);
      return;
    }
    final archivers =
        PreferencesService.instanceSync?.xprsNamedArchivers ?? const <String>[];
    if (archivers.isEmpty) return;
    final parsed = XprsPacket.parse(wire);
    if (parsed == null) return;
    final via = xprsVia(parsed).map((c) => c.trim().toUpperCase()).toSet();
    for (final sa in archivers) {
      final call = sa.trim().toUpperCase();
      if (call.isEmpty) continue;
      // It came through them already, so sending it back is a loop (§13.2).
      if (via.contains(call)) continue;
      // A LAN is one broadcast: an archiver heard on it has this packet
      // already. Offering it anyway cost a signed, encrypted message per
      // packet heard, around one a second on a busy bench (measured on the
      // phone, 2026-11-22; performance.md 8: count operations per packet).
      if (lane == 'lan' && (hearsOn?.call(call, 'lan') ?? false)) {
        archiverHeardIt++;
        continue;
      }
      final key = 'archiver:$call|$id';
      if (_sent.containsKey(key)) continue;
      final hex = RnsService.instance.lxmfDestForCallsign(call);
      if (hex.isEmpty) continue; // not addressable right now; not an error
      _remember(key);
      offered++;
      try {
        final ok = await RnsService.instance
            .wappSendTo('xprs', hex, Uint8List.fromList(utf8.encode(wire)));
        if (ok) {
          toArchivers++;
          LogService.instance.add('XPRS: $id offered to archiver $call (12.3)');
        }
      } catch (e) {
        LogService.instance.add('XPRS: archiver $call refused $id: $e');
      }
    }
  }

  void _remember(String key) {
    if (_sent.length >= maxSent) {
      final oldest = _sent.keys.first;
      _carried.remove(oldest);
      _sent.remove(oldest);
    }
    _sent[key] = now();
  }

  void _sweep() {
    final cutoff = now() - seenMs;
    _sent.removeWhere((k, t) {
      if (t >= cutoff) return false;
      _carried.remove(k);
      return true;
    });
  }

  /// Test seam: the window is the mechanism, so a test that cannot move the
  /// clock cannot test it.
  int Function() now = () => DateTime.now().millisecondsSinceEpoch;

  static void debugReset() {
    bridged = 0;
    toArchivers = 0;
    alreadyCarried = 0;
    refusedByRule = 0;
    laneUnavailable = 0;
    skippedLocal = 0;
    outOfRange = 0;
    notForThere = 0;
    heardThere = 0;
    beaconTooSoon = 0;
    stale = 0;
    recipientHadIt = 0;
    instance._sent.clear();
    instance._beaconAt.clear();
    instance.hearsOn = null;
    instance.reachesOn = null;
    instance.now = () => DateTime.now().millisecondsSinceEpoch;
    instance.policy = const XprsBridgePolicy();
  }
}
