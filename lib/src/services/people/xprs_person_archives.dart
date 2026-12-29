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
 * What is read is filed in the archive of this station, sealed as it came
 * ([keep]), so the next login reads it here and asks only for what is new.
 * Files stay where they are.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto, Tier;

import '../bridges/email/xprs_email_bridge.dart';
import '../log_service.dart';
import '../station/station_api.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_canonical.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import 'xprs_notices.dart';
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
            reason: 'login', first: XprsCanonical.instance.archives),
        XprsFetch.instance.requestKeys(c,
            reason: 'login', first: XprsCanonical.instance.archives),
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
  /// first, one archive at a time as each answers: a page of the newest, filed
  /// here and handed to [take]. [sinceMs]: only newer; else what came since the
  /// last whole reading of that archive, and at the first one everything, the
  /// older pages filed only. [talk]: the newest public words and likes there.
  Future<void> read(
      void Function(String archive, List<Map<String, dynamic>> rows) take,
      {int? sinceMs,
      void Function(List<XprsPacket> packets)? talk,
      int limit = 200}) async {
    await known();
    await Future.wait([for (final a in all) _readOne(a, take, sinceMs, limit, talk)]);
  }

  /// Pages of older mail copied in one login, and how far a reading goes back
  /// before the last one: a message may reach an archive days after it was said.
  static const int pagesMax = 100;
  static const Duration back = Duration(days: 7);

  /// Files [rows] in the archive of this station: signed, theirs, and not here
  /// yet. The archive checks each signature as it writes. Returns the packets, and
  /// how many of them were new here.
  static (List<XprsPacket>, int) keep(Iterable<Map<String, dynamic>> rows,
      {String? of, bool Function(XprsPacket p)? only, Tier tier = Tier.followed}) {
    final a = XprsArchive.instance, out = <XprsPacket>[];
    var fresh = 0;
    for (final r in rows) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || !_kept.contains(p.type) || only?.call(p) == false) continue;
      final from = p['f'] ?? '';
      if (of != null &&
          NostrCrypto.bareCallsign(from).toUpperCase() != of &&
          NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase() != of) {
        continue;
      }
      // One part of several carries no signature of its own, and another
      // network signs nothing.
      if (!p.has('sig') && !p.has('n') && xprsNetworkOf(from) == null) continue;
      out.add(p);
      final id = xprsIdentifier(p);
      final here = a.wireById(id) != null || a.pendingWire(id) != null;
      if (!here) fresh++;
      if (!here || p.has('n')) a.admit(p, bearer: 'internet', tier: tier);
    }
    return (out, fresh);
  }

  static const Set<String> _kept = {'message', 'reaction', 'status', 'blog', 'file'};

  static String? _stamp(int? ms) => ms == null ? null : '${ms ~/ 1000}';

  Future<void> _readOne(
      String a,
      void Function(String archive, List<Map<String, dynamic>> rows) take,
      int? sinceMs,
      int limit,
      void Function(List<XprsPacket> packets)? talk) async {
    try {
      final marks = XprsNotices.instance;
      final came = DateTime.now().millisecondsSinceEpoch;
      final last = sinceMs == null ? marks.readAt(call, a) : null;
      final since = sinceMs ?? (last == null ? null : last - back.inMilliseconds);
      final v = await _visit(a, visitor);
      final s = await v?.session();
      if (v == null || s == null) {
        LogService.instance.add('terminal: $a did not let $call in');
        return;
      }
      if (XprsEmailBridge.gatewayIn(a, await v.services()) case final g?) _gateways[a] = g;
      final q = {'call': call, 'limit': '$limit', 'since': ?_stamp(since), 'session': s};
      final r = await v.call('GET', '/api/xprs/mail', {...q, 'both': '1'});
      if (r == null || !r.ok) return;
      final rows = _rows(r);
      final full = rows.length >= limit;
      // An archive of an earlier version gives what was sent to them only.
      if (r.json['both'] != true) {
        final own = await v.call('GET', '/api/xprs/history', {...q, 'kind': 'message'});
        if (own != null && own.ok) rows.addAll(_rows(own));
      }
      rows.sort((x, y) => ((x['ts'] as num?) ?? 0).compareTo((y['ts'] as num?) ?? 0));
      final fresh = keep(rows, of: call).$2;
      take(a, rows);
      if (sinceMs != null) return;
      if (talk != null) {
        final t = await v.call('GET', '/api/xprs/history',
            {'kind': 'message,status,reaction', 'limit': '$limit', 'since': ?_stamp(since)});
        if (t != null && t.ok) {
          // Said to everybody everywhere; what was for one place stays there.
          talk(keep(_rows(t).reversed,
              only: (p) => !p.has('d') && !p.has('scope'), tier: Tier.stranger).$1);
        }
      }
      // A page with nothing new, after a first whole reading: the rest is here.
      var more = full && r.json['both'] == true && (last == null || fresh > 0);
      var until = rows.isEmpty ? 0 : (rows.first['ts'] as num?)?.toInt() ?? 0;
      for (var i = 0; more && until > 0 && i < pagesMax; i++) {
        final o = await v.call('GET', '/api/xprs/mail', {...q, 'both': '1', 'until': '$until'});
        if (o == null || !o.ok) return; // not whole: read again at the next login
        final l = _rows(o);
        final fresh = keep(l, of: call).$2;
        await XprsArchive.instance.flushNow();
        final first = l.fold<int>(until, (n, x) => (x['ts'] as num? ?? until) < n ? (x['ts'] as num).toInt() : n);
        more = l.length >= limit && first < until && (last == null || fresh > 0);
        until = first;
      }
      marks.setReadAt(call, a, came);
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
