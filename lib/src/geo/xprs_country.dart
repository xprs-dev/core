/*
 * xprs_country — which country a place is in, on the device.
 *
 * XPRS.md 9.11.2 names countries by ISO 3166-1 alpha-2 code and expects a
 * station to know its own from its position; the Archiver page groups the
 * archivers by the country their announced `pos:` falls in. Neither needs
 * the network: the outlines of every country are in the core
 * (country_shapes.g.dart, Natural Earth 1:50m, public domain, built by
 * tool/country_shapes.py), read once, the first time a country is asked.
 *
 * A point is in a country when it is inside one of its outer rings and in
 * none of its holes (ray casting, after a bounding-box test). The outlines
 * are simplified to about a kilometre, so a station on the coast can fall
 * just outside its own: a point in no country takes the nearest one within
 * [coastKm]. Out at sea it is in none (null).
 *
 * Pure and synchronous; the first call decodes about 170 KB (tens of
 * milliseconds), every later one is a few bounding-box tests. Callers keep
 * the answer per place (XprsKnownArchiver does), not per frame.
 */
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../services/xprs/xprs_shared_position.dart' show xprsParseLatLon;
import 'country_shapes.g.dart';

/// A country: its code and its name in the app's languages.
class XprsCountry {
  const XprsCountry(this.code, this.names);
  final String code;

  /// en, pt, es, fr, de.
  final List<String> names;

  static const List<String> langs = ['en', 'pt', 'es', 'fr', 'de'];

  /// The name in [lang] (a language code), English when not among [langs].
  String name([String lang = 'en']) {
    final i = langs.indexOf(lang.toLowerCase().split(RegExp('[-_]')).first);
    return names[i < 0 ? 0 : i];
  }
}

class _Ring {
  _Ring(this.hole, this.lat, this.lon);
  final bool hole;
  final Int16List lat, lon;
}

class _Shape {
  _Shape(this.country, this.minLat, this.minLon, this.maxLat, this.maxLon,
      this.rings);
  final XprsCountry country;
  final int minLat, minLon, maxLat, maxLon;
  final List<_Ring> rings;
}

/// How far off its coast a place still counts as in a country.
const double coastKm = 25;

List<_Shape>? _shapes;
Map<String, XprsCountry>? _byCode;

List<_Shape> _load() {
  final have = _shapes;
  if (have != null) return have;
  final b = base64Decode(kCountryShapesB64);
  final bd = ByteData.sublistView(b);
  var o = 0;
  int u8() => b[o++];
  int u16() {
    final v = bd.getUint16(o, Endian.little);
    o += 2;
    return v;
  }

  int i16() {
    final v = bd.getInt16(o, Endian.little);
    o += 2;
    return v;
  }

  int varint() {
    var v = 0, s = 0;
    while (true) {
      final x = b[o++];
      v |= (x & 0x7f) << s;
      if (x & 0x80 == 0) return (v >> 1) ^ -(v & 1);
      s += 7;
    }
  }

  final out = <_Shape>[];
  final n = u16();
  for (var c = 0; c < n; c++) {
    final code = String.fromCharCodes([u8(), u8()]);
    final names = <String>[];
    for (var l = 0; l < 5; l++) {
      final len = u8();
      names.add(utf8.decode(b.sublist(o, o + len)));
      o += len;
    }
    final minLat = i16(), minLon = i16(), maxLat = i16(), maxLon = i16();
    final rings = <_Ring>[];
    final nr = u16();
    for (var r = 0; r < nr; r++) {
      final hole = u8() == 1;
      final np = u16();
      final la = Int16List(np), lo = Int16List(np);
      la[0] = i16();
      lo[0] = i16();
      for (var i = 1; i < np; i++) {
        la[i] = la[i - 1] + varint();
        lo[i] = lo[i - 1] + varint();
      }
      rings.add(_Ring(hole, la, lo));
    }
    out.add(_Shape(XprsCountry(code, names), minLat, minLon, maxLat, maxLon,
        rings));
  }
  _byCode = {for (final s in out) s.country.code: s.country};
  return _shapes = out;
}

bool _inRing(_Ring r, double y, double x) {
  var inside = false;
  final n = r.lat.length;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    final yi = r.lat[i].toDouble(), xi = r.lon[i].toDouble();
    final yj = r.lat[j].toDouble(), xj = r.lon[j].toDouble();
    if ((yi > y) != (yj > y) &&
        x < (xj - xi) * (y - yi) / (yj - yi) + xi) {
      inside = !inside;
    }
  }
  return inside;
}

bool _inShape(_Shape s, double y, double x) {
  if (y < s.minLat || y > s.maxLat || x < s.minLon || x > s.maxLon) {
    return false;
  }
  var inOuter = false;
  for (final r in s.rings) {
    if (!_inRing(r, y, x)) continue;
    if (r.hole) return false;
    inOuter = true;
  }
  return inOuter;
}

/// Distance in km from (y, x) (hundredths of a degree) to [s]'s edge, on a
/// local flat approximation: good to a few percent at the [coastKm] scale.
double _edgeKm(_Shape s, double y, double x) {
  final k = math.cos(y / 100 * math.pi / 180);
  var best = double.infinity;
  for (final r in s.rings) {
    final n = r.lat.length;
    for (var i = 0; i + 1 < n; i++) {
      final ay = r.lat[i].toDouble(), ax = r.lon[i] * k;
      final by = r.lat[i + 1].toDouble(), bx = r.lon[i + 1] * k;
      final px = x * k;
      final dy = by - ay, dx = bx - ax;
      final len = dx * dx + dy * dy;
      var t = len == 0 ? 0.0 : ((px - ax) * dx + (y - ay) * dy) / len;
      t = t.clamp(0.0, 1.0);
      final ey = ay + t * dy - y, ex = ax + t * dx - px;
      final d = math.sqrt(ey * ey + ex * ex);
      if (d < best) best = d;
    }
  }
  return best * 1.11132; // hundredths of a degree of latitude, in km
}

/// The country at [lat], [lon], or null at sea (or for no place at all).
XprsCountry? xprsCountryAt(double lat, double lon) {
  if (lat.isNaN || lon.isNaN || lat.abs() > 90 || lon.abs() > 180) {
    return null;
  }
  final shapes = _load();
  final y = lat * 100, x = lon * 100;
  for (final s in shapes) {
    if (_inShape(s, y, x)) return s.country;
  }
  // Just off a simplified coast: the nearest country within coastKm.
  final pad = coastKm / 1.11132 * 1.5 / math.max(0.2, math.cos(lat * math.pi / 180));
  XprsCountry? best;
  var bestKm = coastKm;
  for (final s in shapes) {
    if (y < s.minLat - pad || y > s.maxLat + pad) continue;
    if (x < s.minLon - pad || x > s.maxLon + pad) continue;
    final d = _edgeKm(s, y, x);
    if (d <= bestKm) {
      bestKm = d;
      best = s.country;
    }
  }
  return best;
}

/// The country of a `pos:` value (`lat,lon`, bars dropped), or null.
/// Remembered per value: a list redrawn asks the same places again.
XprsCountry? xprsCountryOfPos(String? pos) {
  if (pos == null || pos.isEmpty) return null;
  if (_memo.containsKey(pos)) return _memo[pos];
  final at = xprsParseLatLon(pos);
  final c = at == null ? null : xprsCountryAt(at.lat, at.lon);
  if (_memo.length >= 4096) _memo.remove(_memo.keys.first);
  return _memo[pos] = c;
}

final Map<String, XprsCountry?> _memo = {};

/// The country with ISO code [code], or null.
XprsCountry? xprsCountryOfCode(String code) {
  _load();
  return _byCode![code.trim().toUpperCase()];
}
