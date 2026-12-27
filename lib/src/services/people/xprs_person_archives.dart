/*
 * XprsPersonArchives -- the archives of somebody logged in on this station
 * (XPRS.md 9.12, 12.7, 12.9.9): which they are, and what they hold for that
 * person.
 *
 * A station is not where a person keeps their mail unless they said so. It
 * looks up what they declared (`t:mailbox hold:`), and visits those stations
 * as the person: the station's own link, and the person's proof in the
 * session, as a browser on the page gives it. Not an ask signed as the `X1`:
 * its answer is addressed to the `X1`, whose address is the phone.
 *
 * Beside the declared ones, the e-mail gateway of the person's address: mail
 * from outside is kept there and nowhere else (architecture.md 4, "E-mail is
 * asked for").
 *
 * Nothing read here is written to disk.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../bridges/email/xprs_email_bridge.dart';
import '../log_service.dart';
import '../station/station_api.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_primary.dart';
import 'xprs_person_copies.dart';

class XprsPersonArchives {
  XprsPersonArchives(
    this.call,
    this.visitor, {
    XprsPersonCopies? copies,
    Future<StationVisit?> Function(String archive, StationVisitor who)? visit,
    Future<void> Function(String call)? ask,
    this.mailGateway = _none,
  })  : copies = copies ?? XprsPersonCopies.instance,
        _visit = visit ?? StationVisits.instance.toAs,
        _ask = ask ?? _askAll;

  static String _none() => '';

  /// Their declaration, and who they are: name, picture, what they say about
  /// themselves. hub1 first, which holds the record of every account (6.4.2).
  static Future<void> _askAll(String c) async {
    await Future.wait([
        XprsFetch.instance.requestMailbox(c,
            reason: 'login', first: const [kXprsPrimaryCallsign]),
        XprsFetch.instance.requestKeys(c,
            reason: 'login', first: const [kXprsPrimaryCallsign]),
      ]);
  }

  final String call;
  final StationVisitor visitor;
  final XprsPersonCopies copies;

  /// The archive that takes the e-mail of this person; '' for none.
  final String Function() mailGateway;
  final Future<StationVisit?> Function(String archive, StationVisitor who) _visit;
  final Future<void> Function(String call) _ask;

  /// A visit to [station] as this person.
  Future<StationVisit?> visit(String station) => _visit(station, visitor);

  /// How long the look-up may hold up what waits for it.
  static Duration patience = const Duration(seconds: 20);

  Future<void>? _known;

  /// Where they keep things is asked once a login; done when the archives
  /// answered, or after [patience].
  Future<void> known() =>
      _known ??= _ask(call).timeout(patience, onTimeout: () {}).catchError((Object e) {
        LogService.instance.add('terminal: archives of $call: ${e.runtimeType}');
      });

  /// Every archive to read from, this station apart.
  List<String> get all {
    final g = mailGateway().trim().toUpperCase();
    return {
      ...copies.archivesOf(call),
      if (g.isNotEmpty && !copies.isHere(g)) g,
    }.toList();
  }

  /// The first archive they declared that is an e-mail gateway: their address is
  /// there, and their mail goes out through it.
  ({String domain, String gateway, String key, bool sends})? get emailGateway =>
      _gateways[copies.archivesOf(call).where(_gateways.containsKey).firstOrNull];
  final Map<String, ({String domain, String gateway, String key, bool sends})> _gateways = {};

  /// Whether they declared any archive, this station included.
  bool get declared => copies.holdersOf(call).isNotEmpty;

  /// What the archives hold that was said to this person or by them, oldest
  /// first, one archive at a time as each answers. [sinceMs]: only newer.
  Future<void> read(
      void Function(String archive, List<Map<String, dynamic>> rows) take,
      {int? sinceMs,
      int limit = 200}) async {
    await known();
    await Future.wait([for (final a in all) _readOne(a, take, sinceMs, limit)]);
  }

  static String? _stamp(int? ms) => ms == null ? null : '${ms ~/ 1000}';

  Future<void> _readOne(
      String a,
      void Function(String archive, List<Map<String, dynamic>> rows) take,
      int? sinceMs,
      int limit) async {
    try {
      final v = await _visit(a, visitor);
      final s = await v?.session();
      if (v == null || s == null) {
        LogService.instance.add('terminal: $a did not let $call in');
        return;
      }
      if (XprsEmailBridge.gatewayIn(a, await v.services()) case final g?) _gateways[a] = g;
      final q = {'call': call, 'limit': '$limit', 'since': ?_stamp(sinceMs), 'session': s};
      final r = await v.call('GET', '/api/xprs/mail', {...q, 'both': '1'});
      if (r == null || !r.ok) return;
      final rows = _rows(r);
      // An archive of an earlier version gives what was sent to them only.
      if (r.json['both'] != true) {
        final own = await v.call('GET', '/api/xprs/history', {...q, 'kind': 'message'});
        if (own != null && own.ok) rows.addAll(_rows(own));
      }
      rows.sort((x, y) => ((x['ts'] as num?) ?? 0).compareTo((y['ts'] as num?) ?? 0));
      take(a, rows);
    } catch (e) {
      LogService.instance.add('terminal: reading $a for $call: ${e.runtimeType}');
    }
  }

  static List<Map<String, dynamic>> _rows(StationReply r) => [
        for (final x in (r.json['rows'] as List? ?? const []))
          if (x is Map<String, dynamic>) x
      ];

  /// The file [ref] (`<sha>.<ext>`) as [from], and then the other archives,
  /// give it to this person, a part at a time. False when nobody did, or when
  /// it is larger than [max].
  Future<bool> file(String ref, Future<void> Function(Uint8List part, int offset) put,
      {String from = '', required int max}) async {
    await known();
    for (final a in {if (from.isNotEmpty && !copies.isHere(from)) from.toUpperCase(), ...all}) {
      var over = false;
      try {
        final v = await _visit(a, visitor);
        if (v == null) continue;
        final st = await v.fileParts(ref, (part, offset, size) async {
          if (size > max || offset + part.length > max) {
            over = true;
            throw const FormatException('too large');
          }
          await put(part, offset);
        });
        if (st == 200) return true;
      } catch (_) {
        if (over) return false;
      }
    }
    return false;
  }

  /// For a log line or a test.
  @override
  String toString() => jsonEncode({'call': call, 'archives': all});
}
