/*
 * satellites -- which satellites a radio can follow, and where their orbits come
 * from.
 *
 * An orbit is two published lines, good for a week or two. They are read over
 * the internet from whoever publishes them, one after the other, at most once a
 * day and only while a radio here follows something; what was read is kept, so a
 * station that loses the internet goes on for [goodFor].
 */
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../profile/storage_paths.dart' show xprsRootStorage;
import '../log_service.dart';
import 'orbit.dart';

class Satellite {
  const Satellite(this.id, this.name, this.about, this.norad, this.hz);
  final String id, name, about;

  /// Its number in the catalogue all orbits are published under.
  final int norad;

  /// Where it speaks, the usual one first.
  final List<int> hz;
}

/// Another one is a line here.
const List<Satellite> kSatellites = [
  Satellite('iss', 'Space station', 'Repeats messages of radio amateurs', 25544, [145825000, 437825000]),
];

class SatelliteOrbits {
  SatelliteOrbits({this.fetch = _http, this.keeps = true, int Function()? nowMs})
      : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static SatelliteOrbits instance = SatelliteOrbits();

  final Future<String> Function(Uri u) fetch;

  /// Kept on this device; a test keeps nothing.
  final bool keeps;
  int Function() nowMs;

  /// Read again after this; not trusted after that.
  static const Duration freshFor = Duration(days: 1), goodFor = Duration(days: 21);
  static const Duration againAfter = Duration(hours: 2);
  static const String _file = 'station/orbits.json';

  /// Who publishes them. The first that answers is enough.
  static List<Uri> sources(int norad) => [
        Uri.parse('https://celestrak.org/NORAD/elements/gp.php?CATNR=$norad&FORMAT=TLE'),
        Uri.parse('https://www.amsat.org/tle/current/nasabare.txt'),
      ];

  final Map<int, Orbit> _orbits = {};
  final Map<int, int> _tried = {}, _read = {};
  bool _loaded = false;

  static Future<String> _http(Uri u) async {
    final r = await http.get(u).timeout(const Duration(seconds: 30));
    if (r.statusCode != 200) throw StateError('${u.host} answers ${r.statusCode}');
    if (r.bodyBytes.length > 2 << 20) throw StateError('${u.host} sends too much');
    return utf8.decode(r.bodyBytes, allowMalformed: true);
  }

  /// The orbit of [norad] while it is good, or null.
  Orbit? of(int norad) {
    final o = _orbits[norad];
    return o == null || age(norad) > goodFor ? null : o;
  }

  /// How old its lines are.
  Duration age(int norad) =>
      Duration(milliseconds: (nowMs() - (_orbits[norad]?.tle.epochMs ?? 0)).abs());

  /// The lines of [norad] in what somebody published.
  static Tle? find(String text, int norad) {
    final lines = const LineSplitter().convert(text);
    for (var k = 0; k + 1 < lines.length; k++) {
      if (!lines[k].startsWith('1 ')) continue;
      final t = Tle.parse(lines[k], lines[k + 1]);
      if (t != null && t.norad == norad) return t;
    }
    return null;
  }

  Future<void> _load() async {
    if (_loaded || !keeps) return;
    _loaded = true;
    try {
      final j = await xprsRootStorage().readJson(_file);
      for (final e in (j ?? const {}).entries) {
        final l = '${e.value}'.split('\n');
        final t = l.length == 2 ? Tle.parse(l[0], l[1]) : null;
        if (t != null) _take(t);
      }
    } catch (_) {
      // Read anew.
    }
  }

  bool _take(Tle t) {
    final had = _orbits[t.norad];
    if (had != null && had.tle.epochMs >= t.epochMs) return false;
    final o = Orbit(t);
    if (!o.near) return false;
    _orbits[t.norad] = o;
    return true;
  }

  /// See that the orbit of [norad] is here and fresh. True when it changed.
  Future<bool> refresh(int norad) async {
    final before = _orbits[norad];
    await _load();
    final now = nowMs();
    final due = of(norad) == null
        ? now - (_tried[norad] ?? 0) >= againAfter.inMilliseconds
        : now - (_read[norad] ?? 0) >= freshFor.inMilliseconds && now - (_tried[norad] ?? 0) >= againAfter.inMilliseconds;
    if (!due) return !identical(before, _orbits[norad]);
    _tried[norad] = now;
    for (final u in sources(norad)) {
      try {
        final t = find(await fetch(u), norad);
        if (t == null) continue;
        _read[norad] = now;
        if (_take(t) && keeps) {
          await xprsRootStorage().writeString(
              _file, jsonEncode({for (final o in _orbits.values) '${o.tle.norad}': '${o.tle.line1}\n${o.tle.line2}'}));
        }
        break;
      } catch (e) {
        LogService.instance.add('radio: no orbit from ${u.host}: $e');
      }
    }
    return !identical(before, _orbits[norad]);
  }

  /// The internet is back: ask at once.
  void uplink() => _tried.clear();

  /// For tests.
  void debugTake(Tle t) {
    _loaded = true;
    _take(t);
    _read[t.norad] = _tried[t.norad] = nowMs();
  }
}
