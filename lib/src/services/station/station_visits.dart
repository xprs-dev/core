/*
 * Visits to stations by callsign: the one door a screen (through the HAL)
 * uses to browse what a station offers. Opens the Reticulum link, makes the
 * station prove it is the callsign asked for, and keeps the visit (its link,
 * its session) while it is used; an unused one is closed after a few minutes.
 *
 * Which path the link takes is the transport's business. Nothing here, and
 * nothing above it, names a bearer.
 */
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../log_service.dart';
import '../mesh/mesh_service.dart';
import '../../profile/profile_service.dart';
import '../receive/wapp_delivery.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show XprsKind, xprsKindOf;
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import 'station_api.dart';
import 'station_host.dart';

class StationVisits {
  StationVisits._();
  static final StationVisits instance = StationVisits._();

  /// An unused visit is closed after this long.
  static const Duration idle = Duration(minutes: 5);

  final Map<String, StationVisit> _open = {};
  final Map<String, Future<StationVisit?>> _opening = {};
  final Map<String, String> _fault = {};
  Timer? _sweep;

  /// Visits opened, refused by a proof that did not hold, not reached, and
  /// left because their link stopped answering.
  int opened = 0, refused = 0, unreached = 0, stale = 0;

  /// Why the last [to] for [call] gave nothing: `unknown` (never announced
  /// its API), `unreached`, or the proof's fault. Empty when it worked.
  String faultOf(String call) => _fault[_bare(call)] ?? '';

  static String _bare(String c) => c.toUpperCase().split('-').first;

  /// The active profile as a visitor, or null when it holds no key.
  /// The profile as a visitor: its callsign, identity and signature.
  StationVisitor? visitor() {
    final call = (ProfileService.instance.activeProfile?.wireCallsign ?? '').trim();
    final d = xprsProfileScalar();
    if (call.isEmpty || d == null) return null;
    return StationVisitor(
      call: call,
      identityWire: XprsPublisher.instance.ownIdentityWire,
      sign: (w) {
        final p = XprsPacket.parse(w);
        return p == null ? null : xprsSign(p, d).encode();
      },
      signAway: (w) async {
        final p = XprsPacket.parse(w);
        return p == null ? null : (await xprsSignAway(p, d)).encode();
      },
    );
  }

  /// The visit to [call], opening and proving it when there is none.
  Future<StationVisit?> to(String call) {
    final c = _bare(call);
    // Our own callsign is this node: its API answers here, with no link.
    if (c == _bare(MeshService.instance.tableCallsign)) {
      return Future.value(StationHost.instance.own());
    }
    final have = _open[c];
    if (have != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - (_answeredMs[c] ?? 0) < _checkAfter.inMilliseconds) return Future.value(have);
      return _checking[c] ??= _stillThere(c, have).whenComplete(() {
        _checking.remove(c);
      });
    }
    // A block, not an arrow: whenComplete waits for a future its callback
    // returns, and `remove` returns this very future, which then never ends.
    return _opening[c] ??= _visit(c).whenComplete(() {
      _opening.remove(c);
    });
  }

  /// A link that was quiet this long is asked to prove itself before it is used.
  /// The far end closes one that is idle, and nothing says so here: the first
  /// question on it waited 25 seconds for nothing, and only the one after it got
  /// a fresh link, so every other look at the copies of a torrent found nobody
  /// (desktop and phone over public hubs, 2026-12-29).
  static const Duration _checkAfter = Duration(seconds: 20);
  static const Duration _checkFor = Duration(seconds: 8);
  final Map<String, int> _answeredMs = {};
  final Map<String, Future<Object?> Function(String nonce)> _prove = {};
  final Map<String, Future<StationVisit?>> _checking = {};

  Future<StationVisit?> _stillThere(String c, StationVisit have) async {
    final ask = _prove[c];
    final answer = ask == null
        ? null
        : await ask(_nonce()).timeout(_checkFor, onTimeout: () => null).catchError((_) => null);
    if (answer != null) {
      _answeredMs[c] = DateTime.now().millisecondsSinceEpoch;
      return have;
    }
    if (identical(_open[c], have)) {
      stale++;
      LogService.instance.add('visit: $c: its link is gone, opening another');
      leave(c);
    }
    return to(c);
  }

  /// The visit to [call] made for [who], somebody logged in on this station:
  /// the link is the station's, proven once, and the session on it is theirs.
  /// What they may read there is decided by who they are, not by who we are.
  Future<StationVisit?> toAs(String call, StationVisitor who) async =>
      (await to(call))?.as(who);

  /// How many addresses of one callsign a visit tries when the device at
  /// each proves to be another station.
  static const int otherTries = 3;

  /// How a visit to a station whose address is known ended: what the choice of
  /// archives is made from (XprsArchiverChoice.noteVisit).
  void Function(String call, bool answered)? onVisited;

  Future<StationVisit?> _visit(String c) async {
    // A callsign's address comes from an announce that names it, and that
    // is a claim: the device there may prove to be another station (seen on
    // the phone, 2026-11-22: X3SQS6 "could not be verified" on every tap,
    // the same wrong address asked each time). That address is struck off
    // and the next one the callsign is known by is tried.
    for (var i = 0; ; i++) {
      final (v, other) = await _visitOnce(c);
      if (v != null || !other || i + 1 >= otherTries) {
        if (v != null || _fault[c] != 'unknown') onVisited?.call(c, v != null);
        return v;
      }
    }
  }

  Future<(StationVisit?, bool)> _visitOnce(String c) async {
    final rns = RnsService.instance;
    var link = rns.stationRequests(c);
    if (link == null) {
      // Its address may be known without its key: said in a signed statement
      // (6.3.3), while its next announce is many minutes off. The path to it
      // is asked for, and the answer brings the key (seen 2026-12-23: after a
      // restart a server could visit nobody until they announced again).
      await rns.reachStation(c);
      link = rns.stationRequests(c);
    }
    if (link == null) {
      _fault[c] = 'unknown';
      return (null, false);
    }
    final t0 = DateTime.now().millisecondsSinceEpoch;
    var up = await link.open(timeout: const Duration(seconds: 20));
    if (!up) {
      // The first try asked for the path; just after a start the answer is
      // often a few seconds behind it (measured: no link, then proven on the
      // next tap). Once more on a fresh link, before the person is told.
      // And on another way when there is one: the path that brought nothing is
      // forgotten and asked for again. It used to be tried a second time, for
      // hours, through a hub that carries no links (2026-12-29).
      rns.stationPathFailed(c);
      rns.dropStationRequests(c, failed: true);
      link = rns.stationRequests(c);
      up = link != null && await link.open(timeout: const Duration(seconds: 20));
    }
    if (link == null || !up) {
      unreached++;
      _fault[c] = 'unreached';
      LogService.instance.add('visit: $c: no link');
      rns.dropStationRequests(c);
      return (null, false);
    }
    final nonce = _nonce();
    final proof = await link.request('/xprs/prove', nonce,
        timeout: const Duration(seconds: 20));
    if (WappDelivery.verifyOffThread) await stationProofWarm(proof);
    final fault = proof == null
        ? 'unreached'
        : stationProofFault(proof, c, nonce, _hex(link.linkId));
    if (fault != null) {
      proof == null ? unreached++ : refused++;
      _fault[c] = fault;
      LogService.instance.add(proof == null ? 'visit: $c: link up, no proof' : 'visit: $c refused: $fault');
      // A person's install answers as its device's X3, on the same
      // Reticulum identity as the person (architecture.md, "The X3 is the
      // archiver"): that proves nothing against the person's record, and
      // striking it there made the station drop the person's messages as
      // from an unknown source (bench 2026-12-10). Only a station is
      // contradicted by a proof naming another callsign.
      if (fault.startsWith(stationProofOther) && xprsKindOf(c) == XprsKind.station) {
        rns.stationIsNot(c, link.peer);
        return (null, true);
      } else {
        rns.dropStationRequests(c);
      }
      return (null, false);
    }
    opened++;
    _fault.remove(c);
    LogService.instance.add(
        'visit: $c proven in ${DateTime.now().millisecondsSinceEpoch - t0} ms');
    // A link the far end lost says nothing: no close comes, it stays
    // "active", and every call on it waits out its time and gets nothing
    // (2026-12-06: a borrowed map found, every tile read a 504, for good).
    // A call that got no answer is the news: this visit is left, and the
    // next call opens and proves a fresh link.
    late final StationVisit v;
    final carry = stationLinkCarrier(link, timeout: const Duration(seconds: 25));
    final watched = stationCarrierWatched((method, path, query, body, {headers = const {}}) async {
      final r = await carry(method, path, query, body, headers: headers);
      if (r != null) _answeredMs[c] = DateTime.now().millisecondsSinceEpoch;
      return r;
    }, () {
      if (!identical(_open[c], v)) return;
      stale++;
      LogService.instance.add('visit: $c: no answer on its link; a new one next time');
      leave(c);
    });
    v = StationVisit(c, watched, visitor: visitor())
      ..lastUsedMs = DateTime.now().millisecondsSinceEpoch;
    _open[c] = v;
    final proven = link;
    _answeredMs[c] = DateTime.now().millisecondsSinceEpoch;
    _prove[c] = (nonce) => proven.request('/xprs/prove', nonce, timeout: _checkFor);
    _sweep ??= Timer(idle, _closeIdle);
    return (v, false);
  }

  void _closeIdle() {
    _sweep = null;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final c in _open.keys.toList()) {
      if (now - _open[c]!.lastUsedMs >= idle.inMilliseconds) leave(c);
    }
    if (_open.isNotEmpty) _sweep = Timer(idle, _closeIdle);
  }

  /// Close the visit to [call] (its link and its session with it).
  void leave(String call) {
    final c = _bare(call);
    _prove.remove(c);
    _answeredMs.remove(c);
    if (_open.remove(c) != null) RnsService.instance.dropStationRequests(c);
  }

  static final Random _rng = Random.secure();
  static String _nonce() {
    const a = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    return String.fromCharCodes(
        [for (var i = 0; i < 20; i++) a.codeUnitAt(_rng.nextInt(a.length))]);
  }

  static String _hex(Uint8List? b) =>
      b == null ? '' : b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
