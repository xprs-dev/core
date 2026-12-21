/*
 * xprs_callsign_free — is a callsign already held by another key? Asked of
 * hub1, the primary directory (XPRS.md 6.4.2), when a key is made.
 *
 * A callsign stays with its key for a year after it was last heard, and hub1
 * keeps the record every archive takes the holders from. A four-character
 * derived callsign is shared by about one key in a million, so a phone that
 * picks one at random checks it here while it is still a preview and makes
 * another if it is taken. Offline, or with hub1 out of reach, the answer is
 * "unknown": the key is kept, and the first connection says whether its
 * callsign is contested (XprsPeople.leaseHolder).
 *
 * One HTTPS GET of the station API every station serves (spec/API-HTTP.md,
 * `history`), no new word, nothing on a clock.
 */
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import 'xprs_packet.dart';
import 'xprs_primary.dart';

/// Whether [callsign] is free for [npub].
enum XprsCallsignVerdict {
  /// Nobody else holds it (or [npub] does).
  free,

  /// Another key holds it: make another, or pick another.
  taken,

  /// hub1 did not answer: keep the key, it is checked on first connection.
  unknown,
}

class XprsCallsignFree {
  XprsCallsignFree._();

  /// The GET, injectable for tests. Returns the body, or null when there is
  /// no answer.
  static Future<String?> Function(Uri url)? fetch;

  static int asked = 0, taken = 0, unanswered = 0;

  /// The address of hub1 identity rows for [callsign].
  static Uri urlFor(String callsign) => Uri.https(kXprsPrimaryHost,
      '/api/xprs/history', {
        'kind': 'identity',
        'call': NostrCrypto.bareCallsign(callsign),
        'limit': '8',
      });

  /// Ask hub1 whether [callsign] is held by a key other than [npub].
  static Future<XprsCallsignVerdict> check(String callsign, String npub,
      {Duration timeout = const Duration(seconds: 8)}) async {
    final call = NostrCrypto.bareCallsign(callsign);
    if (call.isEmpty || npub.isEmpty) return XprsCallsignVerdict.unknown;
    asked++;
    String? body;
    try {
      body = await (fetch ?? _get)(urlFor(call)).timeout(timeout);
    } catch (_) {
      body = null;
    }
    final v = body == null
        ? XprsCallsignVerdict.unknown
        : verdictOf(body, call, npub);
    if (v == XprsCallsignVerdict.taken) taken++;
    if (v == XprsCallsignVerdict.unknown) unanswered++;
    LogService.instance.add('XPRS: callsign $call is ${v.name} at '
        '$kXprsPrimaryHost (6.4.2)');
    return v;
  }

  /// The verdict read from a `history` answer: a verified key binding under
  /// [call] with a `k:` other than [npub] means taken. hub1 serves only the
  /// key that holds a callsign, so one such row is enough.
  static XprsCallsignVerdict verdictOf(String body, String call, String npub) {
    Object? j;
    try {
      j = jsonDecode(body);
    } catch (_) {
      return XprsCallsignVerdict.unknown;
    }
    if (j is! Map || j['ok'] != true) return XprsCallsignVerdict.unknown;
    final rows = j['rows'];
    if (rows is! List) return XprsCallsignVerdict.unknown;
    for (final r in rows) {
      if (r is! Map || r['sig'] != 'verified') continue;
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || p.type != 'identity') continue;
      if (NostrCrypto.bareCallsign(p['f'] ?? '') != call) continue;
      final k = p['k'];
      if (k == null || k.isEmpty) continue;
      return k == npub ? XprsCallsignVerdict.free : XprsCallsignVerdict.taken;
    }
    return XprsCallsignVerdict.free;
  }

  static Future<String?> _get(Uri url) async {
    final r = await http.get(url);
    return r.statusCode == 200 ? r.body : null;
  }

  static void debugReset() {
    fetch = null;
    asked = taken = unanswered = 0;
  }
}
