/*
 * xprs_distance — how far somebody is from this station, from what they said
 * of themselves.
 *
 * One rule for every screen that shows a distance: a chat bubble, a person's
 * page, the list of stations. It reads the position a callsign last stated
 * (`pos:`/`acc:` on its observation or announcement, XPRS.md 15.1, as the
 * monitor keeps it; a Meshtastic node's arrives the same way through a gateway,
 * 9.11.5) and where this station is, and answers in metres with how sure the
 * figure is. Nothing is sent anywhere: the fix behind this station's own
 * beacon serves, because the answer stays on this screen.
 *
 * A position with hidden digits is measured from the middle of its square
 * (15.1), and the size of that square, or the stated `acc:`, is the error
 * the answer carries: a screen says "about 40 km" rather than a precision
 * the sender never gave.
 */
library;

import 'dart:math' as math;

import 'xprs_monitor.dart';
import 'xprs_shared_position.dart';

/// Metres between two positions; a sphere is plenty for "how far".
int xprsMetres(({double lat, double lon}) a, ({double lat, double lon}) b) {
  const r = 6371000.0, k = math.pi / 180;
  final dLat = (b.lat - a.lat) * k, dLon = (b.lon - a.lon) * k;
  final h = math.pow(math.sin(dLat / 2), 2) +
      math.cos(a.lat * k) *
          math.cos(b.lat * k) *
          math.pow(math.sin(dLon / 2), 2);
  return (2 * r * math.asin(math.sqrt(h))).round();
}

/// A distance as XPRS writes it (15.9: `m`, `km`, `ft`, `mi`, `nmi`; bare
/// is metres), in whole metres, or null when it is not one. `acc:8.5km` is
/// a Meshtastic node's position blurred to its sender's grid.
int? xprsMetresOf(String? v) {
  final m = RegExp(r'^\s*(\d+(?:\.\d+)?)\s*(m|km|ft|mi|nmi)?\s*$')
      .firstMatch(v ?? '');
  if (m == null) return null;
  final n = double.parse(m.group(1)!);
  final per = switch (m.group(2)) {
    'km' => 1000.0,
    'ft' => 0.3048,
    'mi' => 1609.344,
    'nmi' => 1852.0,
    _ => 1.0,
  };
  return (n * per).round();
}

/// How far [metres] is, written for a person: "350 m", "4.2 km", "38 km",
/// "1,240 km". Prefixed with "~" when [errM] is a real part of it, so a
/// town-sized position never reads as a measured one.
String xprsDistanceText(int metres, {int errM = 0}) {
  final about = errM > 0 && errM * 5 > metres ? '~' : '';
  String km(int m) {
    if (m < 1000) return '${math.max(50, (m / 50).round() * 50)} m';
    if (m < 10000) return '${(m / 1000).toStringAsFixed(1)} km';
    final k = (m / 1000).round();
    final s = k.toString();
    final b = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
      b.write(s[i]);
    }
    return '$b km';
  }

  return '$about${km(metres)}';
}

/// The error the digits of a plain `pos:` claim (15.1: two decimals are a
/// town, 1.1 km; four a fix, 11 m): half the last digit, in metres, from the
/// coarser of the two halves.
int xprsPosDigitsErrM(String pos) {
  final parts = xprsPosStrip(pos).split(',');
  if (parts.length != 2) return 0;
  var fewest = 99;
  for (final p in parts) {
    final v = p.trim();
    final dot = v.indexOf('.');
    final d = dot < 0 ? 0 : v.length - dot - 1;
    if (d < fewest) fewest = d;
  }
  return (math.pow(10, -fewest) / 2 * 111320).round();
}

class XprsDistance {
  XprsDistance._();

  /// Where this station is: its own fix, else what its beacon says.
  static ({double lat, double lon})? Function() here = () {
    final sp = XprsSharedPosition.instance;
    final own = sp.own();
    if (own != null) return own;
    final at = sp.current();
    final c = at == null ? null : xprsPosCell(at.pos);
    return c == null ? null : (lat: c.lat, lon: c.lon);
  };

  /// What [call] last said of itself (the monitor's row, the owner's reading
  /// of hidden digits included: this is the owner's own screen).
  static Map<String, dynamic>? Function(String call) heard =
      (c) => XprsMonitor.instance.stationJson(c, forOwner: true);

  /// How far [call] is, and how wrong that may be, in metres; null when
  /// either end has no position.
  static ({int metres, int errM})? to(String call) {
    if (call.isEmpty) return null;
    final me = here();
    if (me == null) return null;
    final row = heard(call);
    final pos = row?['pos']?.toString() ?? '';
    final c = pos.isEmpty ? null : xprsPosCell(pos);
    if (c == null) return null;
    final acc = (row?['acc'] as num?)?.toInt() ?? 0;
    return (
      metres: xprsMetres(me, (lat: c.lat, lon: c.lon)),
      errM: math.max(math.max(acc, c.halfM), xprsPosDigitsErrM(pos)),
    );
  }

  /// [to] as a person reads it, or null.
  static String? textTo(String call) {
    final d = to(call);
    return d == null ? null : xprsDistanceText(d.metres, errM: d.errM);
  }
}
