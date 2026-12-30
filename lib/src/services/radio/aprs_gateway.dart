/*
 * aprs_gateway -- APRS off the air, as XPRS packets (radio_languages.dart).
 *
 * APRS is another network. XPRS.md 9.11.5 says how its words come in, and every
 * rule here is one of that section:
 *   unsigned, because nobody here can speak for the sender;
 *   `via:` names this station, the first the packet passed;
 *   `scope:regional`, one valley's air, never the internet;
 *   dated to the minute with an identifier made of the words themselves
 *   (`zmid:`), so two stations that hear one sender write one packet;
 *   what the internet brought onto the air is not taken: it says nothing about
 *   who is within reach of it;
 *   a position at most every fifteen minutes, sooner when somebody moved.
 *
 * `tag:aprs` says where it came from. A callsign of an APRS sender looks like
 * that of a licensed person on XPRS, so without a mark nobody could tell the
 * two apart, and a word put into the message would travel into every reply.
 *
 * What people say goes to the room: messages and bulletins, each once however
 * often its sender repeats it. What a station says about itself (where it is,
 * its weather, its status line) is an observation, for the map and not for
 * the room: a busy frequency has hundreds of those an hour.
 *
 * Pure: a frame and the time in, packets out.
 */
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' as hash;

import '../xprs/xprs_packet.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import 'aprs.dart';
import 'ax25.dart';
import 'radio_languages.dart' show RadioHeard, RadioTook;

class AprsGateway {
  AprsGateway({required this.station, required this.isOurs, this.messages = true, this.positions = true});

  /// The station that carries this in, for `via:`.
  final String Function() station;

  /// A callsign of somebody on this device: what is for them is addressed.
  final bool Function(String call) isOurs;

  /// What the owner lets in.
  bool messages, positions;

  static const int saidAgainMs = 30 * 60 * 1000;
  static const int bulletinAgainMs = 12 * 60 * 60 * 1000;
  static const int reportEveryMs = 15 * 60 * 1000;
  static const int movedEveryMs = 2 * 60 * 1000;

  /// Sender and words, to when they were taken.
  final Map<String, int> _said = {};
  final Map<String, ({int ms, double lat, double lon})> _where = {};

  static String identifier(Ax25Frame f) => hash.sha256
      .convert([...utf8.encode('${f.from}:'), ...f.info])
      .toString()
      .substring(0, 16);

  RadioHeard take(Ax25Frame f, int nowMs) {
    final raw = '$f', through = f.direct ? '' : f.heardFrom;
    final a = AprsPacket.read(f);
    RadioHeard no(RadioTook why, String words) => RadioHeard(why, a.from, words, const [], raw: raw, through: through);
    switch (a.kind) {
      case AprsKind.message:
      case AprsKind.bulletin:
        final mine = a.kind == AprsKind.message && isOurs(a.to);
        final words = a.kind == AprsKind.message && !mine ? '@${a.to} ${a.text}' : a.text;
        if (a.thirdParty || !messages) return no(RadioTook.notForUs, words);
        final key = '${a.from}>${a.to}:${a.text}';
        final had = _said[key];
        final again = a.kind == AprsKind.bulletin ? bulletinAgainMs : saidAgainMs;
        if (had != null && nowMs - had < again) return no(RadioTook.repeated, words);
        _said[key] = nowMs;
        if (_said.length > 512) _said.remove(_said.keys.first);
        return RadioHeard(RadioTook.said, a.from, words, [
          XprsPacket.of({
            't': 'message',
            'f': a.from,
            if (mine) 'd': a.to.toUpperCase(),
            ..._common(f, nowMs),
            'm': words,
            'via': station(),
          }),
        ], raw: raw, through: through);
      case AprsKind.position:
      case AprsKind.status:
        final words = _sum(a);
        // An object is a thing somewhere else than its sender: written as an
        // observation it would put the sender there.
        if (a.thirdParty || a.object.isNotEmpty || !positions) {
          return no(RadioTook.notForUs, words);
        }
        final status = a.kind == AprsKind.status;
        final key = status ? '${a.from}>' : a.from;
        final had = _where[key];
        final lat = a.lat ?? 0, lon = a.lon ?? 0;
        if (had != null) {
          final age = nowMs - had.ms;
          final moved = !status && _metres(had.lat, had.lon, lat, lon) > 100;
          if (age < (moved ? movedEveryMs : reportEveryMs)) return no(RadioTook.tooSoon, words);
        }
        _where[key] = (ms: nowMs, lat: lat, lon: lon);
        if (_where.length > 1024) _where.remove(_where.keys.first);
        return RadioHeard(RadioTook.reported, a.from, words, [_report(f, a, nowMs)],
            raw: raw, through: through);
      case AprsKind.ack:
        return no(RadioTook.notForUs, 'received a message of ${a.to}');
      case AprsKind.other:
        return no(RadioTook.notForUs, 'technical data');
    }
  }

  Map<String, String> _common(Ax25Frame f, int nowMs) {
    final minute = nowMs - nowMs % 60000;
    return {
      'ts': xprsNowTs(minute),
      'scope': 'regional',
      'tag': 'aprs',
      'zmid': identifier(f),
    };
  }

  XprsPacket _report(Ax25Frame f, AprsPacket a, int nowMs) {
    final riding = aprsRiding(a.symbol);
    final has = a.lat != null;
    final common = _common(f, nowMs);
    Map<String, String> fields(String words) => {
          't': 'observation',
          'f': a.from,
          'ts': common['ts']!,
          'scope': common['scope']!,
          if (has) 'pos': '${a.lat!.toStringAsFixed(a.decimals)},${a.lon!.toStringAsFixed(a.decimals)}',
          if (has && a.decimals < 4) 'acc': const ['100km', '20km', '2km', '200m'][a.decimals],
          if (a.altM != null && a.altM! > -500 && a.altM! < 50000) 'alt': '${a.altM!.round()}m',
          if ((a.speedKt ?? 0) >= 1) 'spd': '${a.speedKt!.round()}kt',
          if (a.course != null && (a.speedKt ?? 0) >= 1) 'dir': '${a.course}deg',
          ...a.weather,
          if (riding.isNotEmpty) 'type': riding,
          'tag': common['tag']!,
          'zmid': common['zmid']!,
          if (words.isNotEmpty) 'm': words,
          'via': station(),
        };
    var words = a.text;
    var p = XprsPacket.of(fields(words));
    // The comment gives way first: the numbers are what this packet is for.
    while (!p.fits && words.isNotEmpty) {
      final r = words.runes.toList();
      words = String.fromCharCodes(r.take(math.max(0, r.length - 8))).trimRight();
      p = XprsPacket.of(fields(words));
    }
    return p;
  }

  static String _sum(AprsPacket a) {
    if (a.kind == AprsKind.status) return a.text;
    return [
      if (a.object.isNotEmpty) a.object,
      if (a.lat != null) '${a.lat!.toStringAsFixed(3)}, ${a.lon!.toStringAsFixed(3)}',
      if ((a.speedKt ?? 0) >= 1) '${(a.speedKt! * 1.852).round()} km/h',
      if (a.weather['temp'] != null)
        '${((int.parse(a.weather['temp']!.replaceAll('F', '')) - 32) / 1.8).toStringAsFixed(1)} °C',
      if (a.text.isNotEmpty) a.text,
    ].join(' · ');
  }

  static double _metres(double a, double b, double c, double d) {
    final x = (d - b) * math.cos((a + c) / 2 * math.pi / 180), y = c - a;
    return math.sqrt(x * x + y * y) * 111320;
  }
}
