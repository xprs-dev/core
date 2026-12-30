/*
 * XprsHubAsk -- when a phone on battery opens an internet hub for a packet of
 * its own, and when it does not (performance.md 8.23, 8.56).
 *
 * An open hub costs a phone more than everything else it does with the
 * screen off, and it stays open for minutes after the packet it was opened
 * for. So:
 *
 *   - a receipt never opens one. It is left with an archive of this person
 *     over a socket that is open anyway (XprsMailbox.depositCopies), which
 *     hands it on; with no such socket it takes the kept retry queue of the
 *     LXMF lane, which sends it on the next connection;
 *   - a message to somebody NEAR (heard on Bluetooth or the LAN) goes there
 *     first. Only when nothing they confirm comes back in [nearbyWait] is a
 *     hub opened: "heard a moment ago" is also when somebody walks away;
 *   - a message to anybody else opens one at once, as before.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../platform/core_host.dart';
import 'xprs_id.dart';
import 'xprs_mailbox.dart';
import 'xprs_packet.dart';
import 'xprs_same_station.dart';
import 'xprs_vocab.dart' show xprsAddressesStation;

class XprsHubAsk {
  XprsHubAsk._();
  static final XprsHubAsk instance = XprsHubAsk._();

  /// How long somebody near gets to confirm before the internet is tried.
  static const Duration nearbyWait = Duration(seconds: 30);

  /// How long a message holds the hub it opened.
  static const Duration hold = Duration(minutes: 5);

  /// Is [call] heard on a short-range lane now, under any name of its
  /// station? Table lookups only.
  bool Function(String call) near = _near;
  static bool _near(String c) => xprsLocalLaneOfStation(c) != null;

  /// Leave a copy with an archive of this person; how many took it.
  Future<int> Function(String wire) leaveCopy = _leave;
  static Future<int> _leave(String w) => XprsMailbox.instance.depositCopies(w);

  int Function() nowMs = _clock;
  static int _clock() => DateTime.now().millisecondsSinceEpoch;

  int opened = 0, openedLate = 0, confirmedNear = 0;
  int receiptsLeft = 0, receiptsKept = 0;

  Map<String, Object?> get json => {
        'opened': opened,
        'openedLate': openedLate,
        'confirmedNear': confirmedNear,
        'receiptsLeft': receiptsLeft,
        'receiptsKept': receiptsKept,
        'waiting': _due.length,
      };

  /// Somebody near we wrote to, and when the internet is tried for them.
  final Map<String, int> _due = {};
  Timer? _timer;
  bool _ticking = false;

  /// Receipts being left with an archive now: an archive that did not take
  /// one falls back to the ordinary fan-out, which comes back here.
  final Set<String> _leaving = {};

  static String _base(String c) =>
      NostrCrypto.bareCallsign(c).trim().toUpperCase();

  /// [p], of ours and worth the internet (XprsPublisher.worthHub), reached
  /// the internet lane on battery. [open]: a hub or a route to [dest] is up
  /// anyway. True when the packet is taken care of and needs no lane now.
  Future<bool> own(XprsPacket p, String wire, String dest,
      {required bool open}) async {
    if (p.type == 'receipt') {
      if (open) return false;
      final id = xprsIdentifier(p);
      if (!_leaving.add(id)) return false;
      try {
        if (await leaveCopy(wire) > 0) {
          receiptsLeft++;
          return true;
        }
      } finally {
        _leaving.remove(id);
      }
      receiptsKept++;
      return false;
    }
    if (xprsAddressesStation(dest) && near(dest)) {
      _due.putIfAbsent(
          _base(dest), () => nowMs() + nearbyWait.inMilliseconds);
      _arm();
      return false;
    }
    opened++;
    unawaited(CoreHost.requestHub('directed:$dest', hold));
    return false;
  }

  /// A verified receipt from [call]: it hears us on the lane we used.
  void confirmed(String call) {
    if (_due.remove(_base(call)) == null) return;
    confirmedNear++;
    if (_due.isEmpty) _disarm();
  }

  /// One shot at the earliest deadline. A timer alone sleeps with a phone in
  /// a pocket (performance.md 8.2), so the native tick looks too, only while
  /// somebody is waited for.
  void _arm() {
    if (!_ticking) {
      _ticking = true;
      CoreHost.keepAlive.addTickListener(due);
    }
    _timer?.cancel();
    final next = _due.values.reduce((a, b) => a < b ? a : b);
    _timer = Timer(
        Duration(milliseconds: (next - nowMs()).clamp(0, 1 << 30)), due);
  }

  void _disarm() {
    _timer?.cancel();
    _timer = null;
    if (_ticking) {
      _ticking = false;
      CoreHost.keepAlive.removeTickListener(due);
    }
  }

  /// Whoever did not confirm in time is tried over the internet.
  void due() {
    final now = nowMs();
    final late = [
      for (final e in _due.entries)
        if (e.value <= now) e.key,
    ];
    if (late.isEmpty) return;
    for (final c in late) {
      _due.remove(c);
      openedLate++;
      unawaited(CoreHost.requestHub('directed:$c', hold));
    }
    if (_due.isEmpty) {
      _disarm();
    } else {
      _arm();
    }
  }

  void debugReset() {
    _due.clear();
    _leaving.clear();
    _disarm();
    near = _near;
    leaveCopy = _leave;
    nowMs = _clock;
    opened = openedLate = confirmedNear = receiptsLeft = receiptsKept = 0;
  }
}
