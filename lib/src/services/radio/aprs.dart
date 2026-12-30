/*
 * aprs -- what an APRS packet says, read into plain values.
 *
 * Read: messages and bulletins, status, positions in the plain, the
 * compressed and the Mic-E form (what most car radios send), objects and
 * items, and the weather that rides on a position. A packet carried in from
 * elsewhere is opened (`}`), and said to be so. Telemetry, queries and raw
 * GPS sentences are the network talking to itself: known, and left alone.
 *
 * The numbers are handed on in the units APRS uses, because XPRS writes a
 * unit beside every number (XPRS.md 15.9) and the receiver converts.
 */
import 'dart:math' as math;

import 'ax25.dart';

enum AprsKind { message, bulletin, ack, status, position, other }

class AprsPacket {
  AprsPacket(this.kind, this.from);

  final AprsKind kind;

  /// Who says it. For an object, still the station that announces it.
  String from;

  /// The name of an object or item.
  String object = '';

  /// A message: for whom, and its number (`{12`).
  String to = '';
  String number = '';
  String text = '';

  double? lat, lon;

  /// How many decimals of the position were really sent.
  int decimals = 4;
  double? altM, speedKt;
  int? course;

  /// The two characters of the symbol: table, then code.
  String symbol = '';

  /// Weather, in the keys and units of XPRS.md 15.3.
  final Map<String, String> weather = {};

  /// Brought onto the air from the internet by a gateway.
  bool thirdParty = false;

  static AprsPacket read(Ax25Frame f) => _read(f.from, f.to, f.text, 0);

  static AprsPacket _read(String from, String dest, String s, int depth) {
    AprsPacket other() => AprsPacket(AprsKind.other, from);
    if (s.isEmpty) return other();
    switch (s[0]) {
      case ':':
        return _message(from, s) ?? other();
      case '>':
        var t = s.substring(1);
        if (RegExp(r'^\d{6}z').hasMatch(t)) t = t.substring(7);
        t = _clean(t);
        return t.isEmpty ? other() : (AprsPacket(AprsKind.status, from)..text = t);
      case '!':
      case '=':
        return _position(from, s.substring(1)) ?? other();
      case '/':
      case '@':
        return s.length < 9 ? other() : _position(from, s.substring(8)) ?? other();
      case ';':
        // Name (9), alive or gone, time (7), position.
        if (s.length < 19 || s[10] != '*') return other();
        final p = _position(from, s.substring(18));
        return p == null ? other() : (p..object = _clean(s.substring(1, 10)));
      case ')':
        final end = s.indexOf('!');
        if (end < 4 || end > 10) return other();
        final p = _position(from, s.substring(end + 1));
        return p == null ? other() : (p..object = _clean(s.substring(1, end)));
      case '`':
      case "'":
        return _micE(from, dest, s) ?? other();
      case '}':
        final m = RegExp(r'^\}([A-Z0-9]{1,6}(?:-\d{1,2})?)>([^,:]+)[^:]*:', caseSensitive: true)
            .firstMatch(s);
        if (m == null || depth > 0) return other();
        return _read(m.group(1)!, m.group(2)!, s.substring(m.end), 1)..thirdParty = true;
    }
    return other();
  }

  static AprsPacket? _message(String from, String s) {
    if (s.length < 11 || s[10] != ':') return null;
    final to = s.substring(1, 10).trim();
    var body = s.substring(11);
    if (to.isEmpty) return null;
    // A station describing its own telemetry, written as a message to itself.
    if (RegExp(r'^(PARM|UNIT|EQNS|BITS)\.').hasMatch(body)) {
      return AprsPacket(AprsKind.other, from);
    }
    if (RegExp(r'^(ack|rej)[A-Za-z0-9]{1,5}(\}.*)?\s*$', caseSensitive: false).hasMatch(body)) {
      return AprsPacket(AprsKind.ack, from)..to = to;
    }
    var number = '';
    final m = RegExp(r'\{([A-Za-z0-9]{1,5})(\}[A-Za-z0-9]{0,5})?\s*$').firstMatch(body);
    if (m != null) {
      number = m.group(1)!;
      body = body.substring(0, m.start);
    }
    body = _clean(body);
    if (body.isEmpty || body.startsWith('?')) return AprsPacket(AprsKind.other, from);
    final all = RegExp(r'^(BLN|NWS|SKY|CWA|BOM)').hasMatch(to);
    return AprsPacket(all ? AprsKind.bulletin : AprsKind.message, from)
      ..to = to
      ..number = number
      ..text = body;
  }

  static final RegExp _plain = RegExp(
      r'^(\d{2})([0-7 ][0-9 ])\.([0-9 ])([0-9 ])([NSns])(.)(\d{3})([0-7 ][0-9 ])\.([0-9 ])([0-9 ])([EWew])(.)',
      dotAll: true);

  static AprsPacket? _position(String from, String s) {
    final p = AprsPacket(AprsKind.position, from);
    final m = _plain.firstMatch(s);
    String rest;
    if (m != null) {
      // Digits left out on purpose: the middle of what they may have been.
      final min = '${m.group(2)}${m.group(3)}${m.group(4)}';
      final hidden = min.split('').where((c) => c == ' ').length;
      double minutes(String a, String b, String c) {
        final d = '$a$b$c'.padRight(4);
        var v = 0.0, w = 10.0;
        for (var k = 0; k < 4; k++, w /= 10) {
          v += (d[k] == ' ' ? 0 : int.parse(d[k])) * w;
        }
        const half = [0.0, 0.05, 0.5, 5.0, 30.0];
        return v + half[hidden.clamp(0, 4)];
      }

      var lat = int.parse(m.group(1)!) + minutes(m.group(2)!, m.group(3)!, m.group(4)!) / 60;
      var lon = int.parse(m.group(7)!) + minutes(m.group(8)!, m.group(9)!, m.group(10)!) / 60;
      if (m.group(5)!.toUpperCase() == 'S') lat = -lat;
      if (m.group(11)!.toUpperCase() == 'W') lon = -lon;
      p
        ..lat = lat
        ..lon = lon
        ..decimals = const [4, 3, 2, 1, 0][hidden.clamp(0, 4)]
        ..symbol = '${m.group(6)}${m.group(12)}';
      rest = s.substring(m.end);
    } else {
      // Compressed: thirteen characters, base 91.
      if (s.length < 13) return null;
      for (var k = 1; k < 9; k++) {
        final c = s.codeUnitAt(k);
        if (c < 33 || c > 123) return null;
      }
      if (!RegExp(r'^[/\\A-Za-j]').hasMatch(s)) return null;
      int b91(int at) {
        var v = 0;
        for (var k = 0; k < 4; k++) {
          v = v * 91 + s.codeUnitAt(at + k) - 33;
        }
        return v;
      }

      p
        ..lat = 90 - b91(1) / 380926
        ..lon = -180 + b91(5) / 190463
        ..symbol = '${s[0]}${s[9]}';
      final c = s.codeUnitAt(10) - 33, sp = s.codeUnitAt(11) - 33, t = s.codeUnitAt(12) - 33;
      if (s[10] != ' ' && c >= 0 && sp >= 0 && t >= 0) {
        if (t & 0x18 == 0x10) {
          p.altM = math.pow(1.002, c * 91 + sp) * 0.3048;
        } else if (c < 90) {
          p
            ..course = c * 4
            ..speedKt = math.pow(1.08, sp) - 1.0;
        }
      }
      rest = s.substring(13);
    }
    if (p.lat!.abs() > 90 || p.lon!.abs() > 180) return null;
    _extras(p, rest);
    return p;
  }

  static void _extras(AprsPacket p, String rest) {
    final wx = p.symbol.endsWith('_');
    final cs = RegExp(r'^(\d{3}|\.{3}| {3})/(\d{3}|\.{3}| {3})').firstMatch(rest);
    if (cs != null) {
      final a = int.tryParse(cs.group(1)!), b = int.tryParse(cs.group(2)!);
      if (wx) {
        if (a != null) p.weather['wdir'] = '${a % 360}deg';
        if (b != null) p.weather['wind'] = '${b}mph';
      } else {
        // 000 means not known, north is 360.
        if (a != null && a >= 1 && a <= 360) p.course = a % 360;
        if (b != null) p.speedKt = b.toDouble();
      }
      rest = rest.substring(7);
    }
    if (wx) {
      final field = RegExp(r'^(?:([gcs])(\d{3}|\.{3})|(t)(-\d{2}|\d{3}|\.{3})|([rpP])(\d{3}|\.{3})|(h)(\d{2}|\.{2})|(b)(\d{5}|\.{5})|([lL])(\d{3}|\.{3}))');
      for (var m = field.firstMatch(rest); m != null; m = field.firstMatch(rest)) {
        String? k, v;
        for (var g = 1; g < 12; g += 2) {
          if (m.group(g) != null) {
            k = m.group(g);
            v = m.group(g + 1);
          }
        }
        final n = int.tryParse(v ?? '');
        if (n != null) {
          switch (k) {
            case 'g':
              p.weather['gust'] = '${n}mph';
            case 'c':
              p.weather['wdir'] = '${n % 360}deg';
            case 's':
              p.weather['wind'] = '${n}mph';
            case 't':
              p.weather['temp'] = '${n}F';
            case 'r':
              p.weather['rain1'] = '${(n * 0.254).toStringAsFixed(1)}mm';
            case 'p':
              p.weather['rain24'] = '${(n * 0.254).toStringAsFixed(1)}mm';
            case 'h':
              p.weather['hum'] = '${n == 0 ? 100 : n}%';
            case 'b':
              p.weather['press'] = '${(n / 10).toStringAsFixed(1)}hPa';
          }
        }
        rest = rest.substring(m.end);
      }
    }
    final alt = RegExp(r'/A=(-\d{5}|\d{6})').firstMatch(rest);
    if (alt != null) {
      p.altM = int.parse(alt.group(1)!) * 0.3048;
      rest = rest.replaceRange(alt.start, alt.end, ' ');
    }
    // Radio data (power, height, gain) and the telemetry some trackers hide
    // in the comment are not words.
    rest = rest
        .replaceFirst(RegExp(r'^(PHG\d{4}|RNG\d{4}|DFS\d{4})/?'), '')
        .replaceAll(RegExp(r'\|[!-{]{4,14}\|'), '')
        .replaceAll(RegExp(r'![\x21-\x7b][\x20-\x7b]{2}!'), '');
    p.text = _clean(rest);
  }

  static AprsPacket? _micE(String from, String dest, String s) {
    final d = dest.split('-').first;
    if (d.length != 6 || s.length < 9) return null;
    var digits = '';
    var hidden = 0;
    bool high(int k) => d.codeUnitAt(k) >= 0x50; // P..Z
    for (final c in d.codeUnits) {
      if (c >= 0x30 && c <= 0x39) {
        digits += String.fromCharCode(c);
      } else if (c >= 0x41 && c <= 0x4a) {
        digits += String.fromCharCode(c - 17);
      } else if (c >= 0x50 && c <= 0x59) {
        digits += String.fromCharCode(c - 32);
      } else if (c == 0x4b || c == 0x4c || c == 0x5a) {
        digits += '0';
        hidden++;
      } else {
        return null;
      }
    }
    var lat = int.parse(digits.substring(0, 2)) +
        (int.parse(digits.substring(2, 4)) + int.parse(digits.substring(4, 6)) / 100) / 60;
    if (!high(3)) lat = -lat;
    var deg = s.codeUnitAt(1) - 28 + (high(4) ? 100 : 0);
    if (deg >= 180 && deg <= 189) {
      deg -= 80;
    } else if (deg >= 190 && deg <= 199) {
      deg -= 190;
    }
    var min = s.codeUnitAt(2) - 28;
    if (min >= 60) min -= 60;
    final hun = s.codeUnitAt(3) - 28;
    if (deg < 0 || deg > 180 || min < 0 || hun < 0 || hun > 99) return null;
    var lon = deg + (min + hun / 100) / 60;
    if (high(5)) lon = -lon;
    final sp = s.codeUnitAt(4) - 28, dc = s.codeUnitAt(5) - 28, se = s.codeUnitAt(6) - 28;
    var speed = sp * 10 + dc ~/ 10;
    var course = dc % 10 * 100 + se;
    if (speed >= 800) speed -= 800;
    if (course >= 400) course -= 400;
    if (lat.abs() > 90) return null;
    final p = AprsPacket(AprsKind.position, from)
      ..lat = lat
      ..lon = lon
      ..decimals = const [4, 3, 2, 1, 0][hidden.clamp(0, 4)]
      ..symbol = '${s[8]}${s[7]}';
    if (speed >= 0 && speed < 800) p.speedKt = speed.toDouble();
    if (course >= 1 && course <= 360) p.course = course % 360;
    var rest = s.substring(9);
    // The first and last characters some radios use to say what they are.
    rest = rest.replaceFirst(RegExp(r"^[ >\]`']"), '');
    final alt = RegExp(r'^([!-{]{3})\}').firstMatch(rest);
    if (alt != null) {
      var v = 0;
      for (final c in alt.group(1)!.codeUnits) {
        v = v * 91 + c - 33;
      }
      p.altM = v - 10000.0;
      rest = rest.substring(4);
    }
    final kept = p.altM;
    _extras(p, rest.replaceFirst(RegExp(r'(_[ "#$%()0-9]|\|[34]|=|\^v|:[248]|~v|\*v)$'), ''));
    p.altM ??= kept;
    return p;
  }

  /// Words without control characters and without empty space around them.
  static String _clean(String s) => s
      .replaceAll(RegExp(r'[\x00-\x1f\x7f�]+'), ' ')
      .replaceAll(RegExp(r' {2,}'), ' ')
      .trim();
}

/// What a symbol says somebody is riding on, in the words of XPRS.md 21.2,
/// or '' when that list has none for it.
String aprsRiding(String symbol) {
  if (symbol.length != 2) return '';
  final alt = symbol[0] != '/';
  switch (symbol[1]) {
    case '_':
      return 'wx';
    case '>':
      return 'car';
    case '-':
      return 'home';
    case '#':
      return 'digi';
    case 'k':
    case 'u':
      return 'truck';
  }
  if (alt) return symbol[1] == 's' ? 'ship' : '';
  return const {
        '[': 'foot',
        'b': 'bike',
        '<': 'motorcycle',
        'U': 'bus',
        'j': 'car',
        'v': 'car',
        'R': 'car',
        'a': 'emergency',
        'f': 'emergency',
        '=': 'train',
        'Y': 'sailboat',
        's': 'boat',
        'C': 'kayak',
        "'": 'airplane',
        '^': 'airplane',
        'X': 'helicopter',
        'g': 'glider',
        'O': 'balloon',
        'e': 'horse',
        ';': 'portable',
        'n': 'node',
      }[symbol[1]] ??
      '';
}
