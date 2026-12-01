/*
 * One station under two names (XPRS.md 12): a device answers as its person's
 * `X1` and as its own `X3`, and both names carry the install's one LXMF
 * address (`lx:`), so a hearer keeps the address under both. What one name
 * proves about a path -- heard directly over Bluetooth a minute ago -- is
 * true of the other.
 *
 * Measured on the bench (2026-12-01): the C61 heard TANK2 as X1U3K8 on
 * Bluetooth and as X3CAYV only relayed, so an ask to X3CAYV went out on
 * Reticulum alone; TANK2 answered on that lane, where a Regional record may
 * not go (9.11), and said 404 for a window that held the message the C61
 * was missing.
 */
import '../reticulum/rns_service.dart';
import 'xprs_monitor.dart';

/// The station key of [call]: its LXMF address, or null when unknown.
/// Replaced in a test.
String? Function(String call) xprsStationKeyOf = (c) {
  try {
    final hex = RnsService.instance.lxmfDestForCallsign(c);
    return hex.isEmpty ? null : hex;
  } catch (_) {
    return null; // no Reticulum on this host yet: no address, no sibling
  }
};

/// The other names of [call]'s station among those heard DIRECTLY right
/// now: few (the stations in earshot), so the address of each is looked up
/// without a table of its own.
List<String> xprsSiblingsInEarshot(String call, {int? nowMs}) {
  final c = call.trim().toUpperCase();
  final key = xprsStationKeyOf(c);
  if (key == null) return const [];
  return [
    for (final o in XprsMonitor.instance.directlyHeard(nowMs: nowMs))
      if (o != c && xprsStationKeyOf(o) == key) o
  ];
}

/// The short-range lane [call] is reachable on right now, by any of its
/// station's names: [XprsMonitor.localLaneOf] for it, else for a sibling.
String? xprsLocalLaneOfStation(String call, {int? nowMs}) {
  final m = XprsMonitor.instance;
  final own = m.localLaneOf(call, nowMs: nowMs);
  if (own != null) return own;
  for (final o in xprsSiblingsInEarshot(call, nowMs: nowMs)) {
    final lane = m.localLaneOf(o, nowMs: nowMs);
    if (lane != null) return lane;
  }
  return null;
}
