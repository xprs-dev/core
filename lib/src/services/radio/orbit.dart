/*
 * orbit -- where a satellite is, from the two lines that are published for each.
 *
 * SGP4 for orbits near the earth, as the element sets are made for (Hoots and
 * Roehrich, Spacetrack Report 3; Vallado and others, AIAA 2006-6753), then what
 * somebody at a place sees of it: how high, in which direction, how far, and how
 * fast it comes nearer, which is what shifts its frequency.
 *
 * Pure: numbers in, numbers out. test/radio/orbit_test.dart compares it with
 * the values published for the method.
 */
import 'dart:math' as math;

const double _re = 6378.135, _j2 = 0.001082616, _j3 = -0.00000253881, _j4 = -0.00000165597;
final double _xke = 60 / math.sqrt(_re * _re * _re / 398600.8);
const double _x2o3 = 2 / 3, _twoPi = 2 * math.pi, _deg = math.pi / 180;

/// The two lines of one satellite.
class Tle {
  Tle._(this.line1, this.line2, this.norad, this.epochMs, this._bstar, this._inc, this._node, this._ecc, this._argp,
      this._mean, this._rev);
  final String line1, line2;
  final int norad;

  /// When they were true, in milliseconds since 1970.
  final int epochMs;
  final double _bstar, _inc, _node, _ecc, _argp, _mean, _rev;

  /// Read, or null where a line is damaged (each ends with a check digit).
  static Tle? parse(String a, String b) {
    a = a.trimRight();
    b = b.trimRight();
    if (a.length < 69 || b.length < 69 || a[0] != '1' || b[0] != '2') return null;
    a = a.substring(0, 69);
    b = b.substring(0, 69);
    if (!_sound(a) || !_sound(b) || a.substring(2, 7) != b.substring(2, 7)) return null;
    double? n(String s, int from, int to) => double.tryParse(s.substring(from, to).replaceAll(' ', ''));
    // ` 28098-4` is 0.28098e-4.
    final m = RegExp(r'^\s*([+-]?)(\d+)([+-]\d)\s*$').firstMatch(a.substring(53, 61));
    final bstar = m == null ? null : double.tryParse('${m[1]}0.${m[2]}e${m[3]}');
    final year = int.tryParse(a.substring(18, 20).trim()), day = n(a, 20, 32), id = int.tryParse(a.substring(2, 7).trim());
    final v = [n(b, 8, 16), n(b, 17, 25), double.tryParse('0.${b.substring(26, 33).trim()}'), n(b, 34, 42), n(b, 43, 51), n(b, 52, 63)];
    if (bstar == null || year == null || day == null || id == null || v.contains(null)) return null;
    final at = DateTime.utc(year < 57 ? 2000 + year : 1900 + year).millisecondsSinceEpoch + ((day - 1) * 86400000).round();
    return Tle._(a, b, id, at, bstar, v[0]! * _deg, v[1]! * _deg, v[2]!, v[3]! * _deg, v[4]! * _deg, v[5]! * _twoPi / 1440);
  }

  static bool _sound(String l) {
    var sum = 0;
    for (var k = 0; k < 68; k++) {
      final c = l.codeUnitAt(k);
      sum += c >= 48 && c <= 57 ? c - 48 : c == 45 ? 1 : 0;
    }
    return sum % 10 == l.codeUnitAt(68) - 48;
  }
}

typedef Vec = ({double x, double y, double z});

/// The motion of one satellite.
class Orbit {
  Orbit(this.tle) {
    final ecc = tle._ecc, inc = tle._inc, argp = tle._argp, mo = tle._mean, bstar = tle._bstar;
    final e2 = 1 - ecc * ecc, rte = math.sqrt(e2);
    _cosi = math.cos(inc);
    _sini = math.sin(inc);
    final c2 = _cosi * _cosi, c4 = c2 * c2;
    final d1 = 0.75 * _j2 * (3 * c2 - 1) / (rte * e2);
    final ak = math.pow(_xke / tle._rev, _x2o3).toDouble();
    var del = d1 / (ak * ak);
    final adel = ak * (1 - del * del - del * (1 / 3 + 134 * del * del / 81));
    del = d1 / (adel * adel);
    _no = tle._rev / (1 + del);
    final ao = math.pow(_xke / _no, _x2o3).toDouble(), po = ao * e2;
    final con42 = 1 - 5 * c2;
    _con41 = -con42 - 2 * c2;
    final rp = ao * (1 - ecc);
    _simple = rp < 220 / _re + 1;
    var s4 = 78 / _re + 1;
    var qz = math.pow((120 - 78) / _re, 4).toDouble();
    final perigee = (rp - 1) * _re;
    if (perigee < 156) {
      s4 = perigee < 98 ? 20 : perigee - 78;
      qz = math.pow((120 - s4) / _re, 4).toDouble();
      s4 = s4 / _re + 1;
    }
    final pinv = 1 / (po * po), tsi = 1 / (ao - s4);
    _eta = ao * ecc * tsi;
    final eta2 = _eta * _eta, eeta = ecc * _eta, psi = (1 - eta2).abs();
    final coef = qz * math.pow(tsi, 4), coef1 = coef / math.pow(psi, 3.5);
    final cc2 = coef1 *
        _no *
        (ao * (1 + 1.5 * eta2 + eeta * (4 + eta2)) + 0.375 * _j2 * tsi / psi * _con41 * (8 + 3 * eta2 * (8 + eta2)));
    _cc1 = bstar * cc2;
    const j3oj2 = _j3 / _j2;
    final cc3 = ecc > 1e-4 ? -2 * coef * tsi * j3oj2 * _no * _sini / ecc : 0.0;
    _x1mth2 = 1 - c2;
    _cc4 = 2 *
        _no *
        coef1 *
        ao *
        e2 *
        (_eta * (2 + 0.5 * eta2) +
            ecc * (0.5 + 2 * eta2) -
            _j2 *
                tsi /
                (ao * psi) *
                (-3 * _con41 * (1 - 2 * eeta + eta2 * (1.5 - 0.5 * eeta)) +
                    0.75 * _x1mth2 * (2 * eta2 - eeta * (1 + eta2)) * math.cos(2 * argp)));
    _cc5 = 2 * coef1 * ao * e2 * (1 + 2.75 * (eta2 + eeta) + eeta * eta2);
    final t1 = 1.5 * _j2 * pinv * _no, t2 = 0.5 * t1 * _j2 * pinv, t3 = -0.46875 * _j4 * pinv * pinv * _no;
    _mdot = _no + 0.5 * t1 * rte * _con41 + 0.0625 * t2 * rte * (13 - 78 * c2 + 137 * c4);
    _argpdot = -0.5 * t1 * con42 + 0.0625 * t2 * (7 - 114 * c2 + 395 * c4) + t3 * (3 - 36 * c2 + 49 * c4);
    final xhdot = -t1 * _cosi;
    _nodedot = xhdot + (0.5 * t2 * (4 - 19 * c2) + 2 * t3 * (3 - 7 * c2)) * _cosi;
    _omgcof = bstar * cc3 * math.cos(argp);
    _xmcof = ecc > 1e-4 ? -_x2o3 * coef * bstar / eeta : 0;
    _nodecf = 3.5 * e2 * xhdot * _cc1;
    _t2cof = 1.5 * _cc1;
    _xlcof = -0.25 * j3oj2 * _sini * (3 + 5 * _cosi) / (1 + _cosi);
    _aycof = -0.5 * j3oj2 * _sini;
    _delmo = math.pow(1 + _eta * math.cos(mo), 3).toDouble();
    _sinmo = math.sin(mo);
    _x7thm1 = 7 * c2 - 1;
    if (_simple) return;
    final cc1sq = _cc1 * _cc1;
    _d2 = 4 * ao * tsi * cc1sq;
    final t = _d2 * tsi * _cc1 / 3;
    _d3 = (17 * ao + s4) * t;
    _d4 = 0.5 * t * ao * tsi * (221 * ao + 31 * s4) * _cc1;
    _t3cof = _d2 + 2 * cc1sq;
    _t4cof = 0.25 * (3 * _d3 + _cc1 * (12 * _d2 + 10 * cc1sq));
    _t5cof = 0.2 * (3 * _d4 + 12 * _cc1 * _d3 + 6 * _d2 * _d2 + 15 * cc1sq * (2 * _d2 + cc1sq));
  }

  final Tle tle;
  late final bool _simple;
  late final double _cosi, _sini, _no, _con41, _eta, _cc1, _x1mth2, _cc4, _cc5, _mdot, _argpdot, _nodedot;
  late final double _omgcof, _xmcof, _nodecf, _t2cof, _xlcof, _aycof, _delmo, _sinmo, _x7thm1;
  double _d2 = 0, _d3 = 0, _d4 = 0, _t3cof = 0, _t4cof = 0, _t5cof = 0;

  /// Slower orbits need another method (the moon and the sun pull at them).
  bool get near => _twoPi / _no < 225;

  /// Place (km) and speed (km/s) [t] minutes after the epoch, against the stars.
  (Vec, Vec) at(double t) {
    final xmdf = tle._mean + _mdot * t, argpdf = tle._argp + _argpdot * t, t2 = t * t;
    var node = tle._node + _nodedot * t + _nodecf * t2;
    var mm = xmdf, argp = argpdf;
    var ta = 1 - _cc1 * t, te = tle._bstar * _cc4 * t, tl = _t2cof * t2;
    if (!_simple) {
      final x = _omgcof * t + _xmcof * (math.pow(1 + _eta * math.cos(xmdf), 3) - _delmo);
      mm = xmdf + x;
      argp = argpdf - x;
      final t3 = t2 * t, t4 = t3 * t;
      ta -= _d2 * t2 + _d3 * t3 + _d4 * t4;
      te += tle._bstar * _cc5 * (math.sin(mm) - _sinmo);
      tl += _t3cof * t3 + t4 * (_t4cof + t * _t5cof);
    }
    final am = math.pow(_xke / _no, _x2o3) * ta * ta, nm = _xke / math.pow(am, 1.5);
    final em = math.max(tle._ecc - te, 1e-6);
    mm += _no * tl;
    final xlm = (mm + argp + node) % _twoPi;
    node %= _twoPi;
    argp %= _twoPi;
    mm = (xlm - argp - node) % _twoPi;

    final axnl = em * math.cos(argp);
    var x = 1 / (am * (1 - em * em));
    final aynl = em * math.sin(argp) + x * _aycof;
    final u = (mm + argp + x * _xlcof * axnl) % _twoPi;
    var e = u, se = 0.0, ce = 0.0;
    for (var k = 0; k < 10; k++) {
      se = math.sin(e);
      ce = math.cos(e);
      final d = ((u - aynl * ce + axnl * se - e) / (1 - ce * axnl - se * aynl)).clamp(-0.95, 0.95);
      e += d;
      if (d.abs() < 1e-12) break;
    }
    final ecose = axnl * ce + aynl * se, esine = axnl * se - aynl * ce, el2 = axnl * axnl + aynl * aynl;
    final pl = am * (1 - el2), rl = am * (1 - ecose);
    final rdotl = math.sqrt(am) * esine / rl, rvdotl = math.sqrt(pl) / rl, betal = math.sqrt(1 - el2);
    x = esine / (1 + betal);
    final sinu = am / rl * (se - aynl - axnl * x), cosu = am / rl * (ce - axnl + aynl * x);
    final sin2 = 2 * cosu * sinu, cos2 = 1 - 2 * sinu * sinu;
    final t1 = 0.5 * _j2 / pl, tt = t1 / pl;
    final r = rl * (1 - 1.5 * tt * betal * _con41) + 0.5 * t1 * _x1mth2 * cos2;
    final su = math.atan2(sinu, cosu) - 0.25 * tt * _x7thm1 * sin2;
    final n = node + 1.5 * tt * _cosi * sin2, inc = tle._inc + 1.5 * tt * _cosi * _sini * cos2;
    final mv = rdotl - nm * t1 * _x1mth2 * sin2 / _xke;
    final rv = rvdotl + nm * t1 * (_x1mth2 * cos2 + 1.5 * _con41) / _xke;
    final ss = math.sin(su), cs = math.cos(su), sn = math.sin(n), cn = math.cos(n), si = math.sin(inc), ci = math.cos(inc);
    final ux = -sn * ci * ss + cn * cs, uy = cn * ci * ss + sn * cs, uz = si * ss;
    final vx = -sn * ci * cs - cn * ss, vy = cn * ci * cs - sn * ss, vz = si * cs;
    final kms = _re * _xke / 60;
    return (
      (x: r * ux * _re, y: r * uy * _re, z: r * uz * _re),
      (x: (mv * ux + rv * vx) * kms, y: (mv * uy + rv * vy) * kms, z: (mv * uz + rv * vz) * kms),
    );
  }

  /// What somebody at [place] sees of it at [ms].
  Look look(Place place, int ms) {
    final (p, v) = at((ms - tle.epochMs) / 60000);
    // The turn of the earth since the stars were in line (IAU 1982).
    final jd = ms / 86400000 + 2440587.5 - 2451545.0, c = jd / 36525;
    final g = ((67310.54841 + (876600 * 3600 + 8640184.812866) * c + 0.093104 * c * c - 6.2e-6 * c * c * c) % 86400) /
        86400 *
        _twoPi;
    const spin = 7.29211514670698e-5;
    final cg = math.cos(g), sg = math.sin(g);
    final x = cg * p.x + sg * p.y, y = -sg * p.x + cg * p.y;
    final vx = cg * v.x + sg * v.y + spin * y, vy = -sg * v.x + cg * v.y - spin * x;
    final dx = x - place._x, dy = y - place._y, dz = p.z - place._z;
    final far = math.sqrt(dx * dx + dy * dy + dz * dz);
    final slat = math.sin(place._la), clat = math.cos(place._la), slon = math.sin(place._lo), clon = math.cos(place._lo);
    final east = -slon * dx + clon * dy;
    final north = -slat * clon * dx - slat * slon * dy + clat * dz;
    final up = clat * clon * dx + clat * slon * dy + slat * dz;
    return Look(math.asin(up / far) / _deg, (math.atan2(east, north) / _deg + 360) % 360, far,
        (dx * vx + dy * vy + dz * v.z) / far);
  }

  /// The passes over [place] that begin within [hours] of [from] and rise to
  /// [least] degrees; one that is going on counts.
  List<Pass> passes(Place place, int from, {double hours = 48, double least = 10}) {
    double up(int ms) => look(place, ms).up;
    int edge(int below, int above) {
      while ((above - below).abs() > 500) {
        final m = (below + above) ~/ 2;
        up(m) > 0 ? above = m : below = m;
      }
      return above;
    }

    final out = <Pass>[];
    const step = 60000;
    final until = from + (hours * 3600000).round();
    var t = from;
    // Going on: back to where it rose.
    while (up(t) > 0 && from - t < 30 * step) {
      t -= step;
    }
    var was = up(t);
    while (t < until) {
      final next = t + step, now = up(next);
      if (was <= 0 && now > 0) {
        final start = edge(t, next);
        var a = next;
        while (up(a) > 0 && a - start < 3600000) {
          a += step;
        }
        final end = edge(a, a - step);
        // The highest: the height rises once and falls once.
        var lo = start, hi = end;
        while (hi - lo > 1000) {
          final m1 = lo + (hi - lo) ~/ 3, m2 = hi - (hi - lo) ~/ 3;
          up(m1) < up(m2) ? lo = m1 : hi = m2;
        }
        final top = look(place, lo);
        if (top.up >= least && end > from) {
          out.add(Pass(start, end, top.up, look(place, start).towards, top.towards, look(place, end).towards));
        }
        t = a;
        was = up(t);
        continue;
      }
      t = next;
      was = now;
    }
    return out;
  }
}

/// How something in the sky is seen: degrees above the horizon, degrees from
/// north by east, kilometres away, and km/s it moves away.
class Look {
  const Look(this.up, this.towards, this.km, this.away);
  final double up, towards, km, away;

  /// How far off [hz] it is heard.
  int shift(int hz) => (-away / 299792.458 * hz).round();
}

class Pass {
  const Pass(this.start, this.end, this.top, this.from, this.at, this.to);

  /// Above the horizon, in milliseconds since 1970.
  final int start, end;

  /// Its highest, in degrees, and the directions it rises, is highest and sets.
  final double top, from, at, to;
}

/// A place on the ground.
class Place {
  Place(this.lat, this.lon, [double metres = 0])
      : _la = lat * _deg,
        _lo = lon * _deg {
    const a = 6378.137, f = 1 / 298.257223563, e2 = f * (2 - f);
    final s = math.sin(_la), n = a / math.sqrt(1 - e2 * s * s), h = metres / 1000;
    _x = (n + h) * math.cos(_la) * math.cos(_lo);
    _y = (n + h) * math.cos(_la) * math.sin(_lo);
    _z = (n * (1 - e2) + h) * s;
  }
  final double lat, lon, _la, _lo;
  late final double _x, _y, _z;

  /// `50.1,8.7`, or null.
  static Place? parse(String s) {
    final p = s.split(',');
    if (p.length != 2) return null;
    final la = double.tryParse(p[0].trim()), lo = double.tryParse(p[1].trim());
    return la == null || lo == null || !la.isFinite || !lo.isFinite || la.abs() > 90 || lo.abs() > 180 ? null : Place(la, lo);
  }

  @override
  String toString() => '$lat,$lon';
}

/// Eight directions, as people say them.
String windOf(double degrees) =>
    const ['north', 'north-east', 'east', 'south-east', 'south', 'south-west', 'west', 'north-west'][(degrees / 45).round() % 8];
