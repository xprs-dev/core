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
 * How the words got here is said in the fields every gateway uses for it
 * (xprs_origin.dart): `link:vhf freq:144.800MHz znet:aprs`. A callsign of APRS
 * was issued by an authority and looks like that of a licensed person on XPRS,
 * so nothing else in the packet could tell the two apart.
 *
 * What people say goes to the room: messages and bulletins, each once however
 * often its sender repeats it. What a station says about itself (where it is,
 * its weather, its status line) is an observation, for the map and not for
 * the room: a busy frequency has hundreds of those an hour.
 *
 * And the other way ([answer]): a person here who answers somebody heard on
 * APRS is heard there in APRS. Only to a sender this radio heard itself: any
 * other is another gateway's to reach.
 *
 * Pure: a frame and the time in, packets out.
 */
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;

import '../xprs/xprs_id.dart' show xprsIdentifier;
import '../xprs/xprs_origin.dart' show xprsCarriedMessage;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import 'aprs.dart';
import 'ax25.dart';
import 'radio_languages.dart' show RadioFrame, RadioHeard, RadioTook, kXprsToCall;

class AprsGateway {
  AprsGateway(
      {required this.station,
      required this.isOurs,
      required this.origin,
      String Function()? operator,
      this.senderOf,
      this.messages = true,
      this.bulletins = false,
      this.positions = true})
      : operator = operator ?? (() => '');

  /// Who sent the message [id], when this radio heard it before the program last
  /// started: the archive remembers, this object does not.
  final String? Function(String id)? senderOf;

  /// The issued callsign this station transmits under. Words of somebody else go
  /// out inside a frame of its own, as APRS gateways carry them: the author
  /// within, the operator who transmits outside.
  final String Function() operator;

  /// The station that carries this in, for `via:`.
  final String Function() station;

  /// The fields that say how it reached this radio (XprsOrigin.fields).
  final Map<String, String> Function() origin;

  /// A callsign of somebody on this device, or of somebody who spoke on APRS
  /// through it: they are told of, and the sender is told that it arrived.
  final bool Function(String call) isOurs;

  /// What the owner lets in.
  bool messages, bulletins, positions;

  static const int saidAgainMs = 30 * 60 * 1000;
  static const int bulletinAgainMs = 12 * 60 * 60 * 1000;
  static const int reportEveryMs = 15 * 60 * 1000;
  static const int movedEveryMs = 2 * 60 * 1000;

  /// The messages taken in, by their XPRS identifier, to their sender: whom an
  /// answer goes to. And the senders themselves, for one who is written to by
  /// name.
  final Map<String, String> _fromOf = {};
  final Set<String> _senders = {};
  int _number = 0;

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
        // Named and not addressed: everybody on the frequency hears it, so it
        // is a word in the room, and the person named is told as anywhere.
        final words = a.kind == AprsKind.message ? '@${a.to} ${a.text}' : a.text;
        final owed = mine && a.number.isNotEmpty ? _frame(a.to, ':${a.from.padRight(9)}:ack${a.number}') : null;
        // Said to nobody in particular, again and again: not talk.
        if (a.kind == AprsKind.bulletin ? !bulletins : !messages) return no(RadioTook.off, words);
        // Another gateway carried it: only what is for somebody here.
        if (a.thirdParty && !mine) return no(RadioTook.notForUs, words);
        _senders.add(a.from);
        if (_senders.length > 256) _senders.remove(_senders.first);
        final key = '${a.from}>${a.to}:${a.text}';
        final had = _said[key];
        final again = a.kind == AprsKind.bulletin ? bulletinAgainMs : saidAgainMs;
        if (had != null && nowMs - had < again) {
          // Said again because our answer was lost: it is owed again.
          return RadioHeard(RadioTook.repeated, a.from, words, const [],
              raw: raw, through: through, answer: owed);
        }
        _said[key] = nowMs;
        if (_said.length > 512) _said.remove(_said.keys.first);
        final p = xprsCarriedMessage(
            from: a.from,
            words: words,
            id: identifier(f),
            atMs: nowMs,
            station: station(),
            origin: origin());
        _fromOf[xprsIdentifier(p)] = a.from;
        if (_fromOf.length > 512) _fromOf.remove(_fromOf.keys.first);
        return RadioHeard(RadioTook.said, a.from, words, [p],
            raw: raw, through: through, answer: owed, to: mine ? a.to : '', text: a.text, id: identifier(f));
      case AprsKind.position:
      case AprsKind.status:
        final words = _sum(a);
        // An object is a thing somewhere else than its sender: written as an
        // observation it would put the sender there.
        if (!positions) return no(RadioTook.off, words);
        if (a.thirdParty || a.object.isNotEmpty) {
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
        return no(RadioTook.notForUs, _plain(f.text));
    }
  }

  /// Text somebody sent without saying what it is, as it reads; what only
  /// machines read, said to be that.
  static String _plain(String s) {
    final t = s.trim();
    final words = RegExp(r'^[A-Za-z0-9][\x20-\x7e]{3,}$').hasMatch(t) &&
        RegExp(r'[A-Za-z]{2,} [A-Za-z]{2,}').hasMatch(t);
    return !words ? 'technical data' : t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }

  /// [p], a message of the operator here, as an APRS message: when it answers
  /// one that came in here, or begins with the name of somebody heard here.
  /// None for everything else, which is not APRS's to say.
  List<RadioFrame> answer(XprsPacket p) {
    final a = addressed(p['m'] ?? '', replyTo: p['r'] ?? '');
    return a == null || p.type != 'message' ? const [] : say(p['f'] ?? '', a.to, a.text);
  }

  /// Whom on APRS [words] are for, and the words without the name; null when it
  /// is nobody heard here.
  ({String to, String text})? addressed(String words, {String replyTo = ''}) {
    var text = words.replaceAll(RegExp(r'\s+'), ' ').trim();
    final parent = replyTo.trim();
    var to = _fromOf[parent] ?? '';
    if (to.isEmpty && parent.isNotEmpty) {
      to = senderOf?.call(parent) ?? '';
      if (to.isNotEmpty) _senders.add(to);
    }
    final named = RegExp(r'^@([A-Z0-9]{3,6}(?:-\d{1,2})?)\s+', caseSensitive: false).firstMatch(text);
    if (named != null) {
      final who = named.group(1)!.toUpperCase();
      if (to.isEmpty && _senders.contains(who)) to = who;
      if (who == to) text = text.substring(named.end);
    }
    return to.isEmpty || text.isEmpty ? null : (to: to, text: text);
  }

  bool heard(String call) => _senders.contains(call.trim().toUpperCase());

  /// [text] of [from] to [to], in as many messages as it takes.
  List<RadioFrame> say(String from, String to, String text) {
    // Three characters an APRS message never holds, and 67 are all it takes:
    // more goes in several, cut between words.
    text = text.replaceAll(RegExp(r'[{|~]'), '-');
    final out = <RadioFrame>[];
    while (text.isNotEmpty && out.length < 5) {
      var part = text;
      if (part.length > 67) {
        final at = part.substring(0, 68).lastIndexOf(' ');
        part = part.substring(0, at > 30 ? at : 67);
      }
      text = text.substring(part.length).trimLeft();
      _number = _number % 999 + 1;
      out.add(_frame(from, ':${to.padRight(9)}:$part{$_number', words: '@$to $part'));
    }
    return out;
  }

  RadioFrame _frame(String from, String info, {String words = ''}) {
    final author = from.toUpperCase(), op = operator().toUpperCase();
    final own = op.isEmpty || author.split('-').first == op.split('-').first;
    final f = Ax25Frame(own ? author : op, kXprsToCall, const ['WIDE1-1'],
        Uint8List.fromList(utf8.encode(own ? info : '}$author>$kXprsToCall,TCPIP,$op*:$info')));
    return RadioFrame(f.encode(), words.isEmpty ? 'received your message' : words, '$f');
  }

  Map<String, String> _common(Ax25Frame f, int nowMs) {
    final minute = nowMs - nowMs % 60000;
    return {
      'ts': xprsNowTs(minute),
      'scope': 'regional',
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
          ...origin(),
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
