/*
 * XprsTriplicate -- the archives a person named each have a copy, and that is
 * checked (XPRS.md 12.9.9; app/docs/plan-three-archives.md 4).
 *
 * A person's words and mail live on their device and at three archives. A sender
 * reaches one of them. Two things make the others have it too:
 *
 *   handed on   what one of them takes is offered to the others a moment later:
 *               first the identifiers, then only the records the other lacks, so
 *               a post that its author left with all three costs a few bytes
 *   compared    once a day, and when one is back, two of them compare per person
 *               and week how many records each holds and one hash over their
 *               identifiers. Where that differs they exchange the identifiers,
 *               and each takes the originals it lacks
 *
 * Only between archives the newest signed declaration of the person names
 * ([sharedWith]): how much two people write to each other is nobody else's
 * business. Every record is an original, checked on its author's key as it is
 * filed. Presence, receipts, notices of e-mail and what its scope keeps off the
 * internet are not part of it.
 *
 * It goes over a direct link (the station interface, `/api/xprs/copies`). An
 * archive no link reaches gets what is new by packet, as before.
 *
 * No clock of its own: a one-shot a moment after something came, and the minute
 * sweep, which visits one partner that is due and nobody when none is.
 */
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../log_service.dart';

/// What the copies are made of and where new ones go. A station gives the
/// archive ([XprsArchiveTriplicate]), a test a map.
abstract interface class XprsTriplicateStore {
  /// The people (and torrents) whose newest declaration names both this
  /// station and [holder].
  Set<String> sharedWith(String holder);

  /// What [sharedWith] and [partners] answer from has been read.
  Future<void> ready() async {}

  /// The other archives of the people this station keeps, the ones shared with
  /// most first.
  List<String> partners();

  /// The other archives of [person], this station left out.
  List<String> holdersOf(String person);

  /// The identifiers of what is held of [person], with when each was said.
  Future<List<(String id, int atMs)>> held(String person, {required int sinceMs, required int untilMs});

  /// The records [ids], as they were signed; only those about [person].
  List<String> wires(String person, List<String> ids);

  /// Which of [ids] are not held.
  List<String> lacking(List<String> ids);

  /// File [wires] of [person]; how many were new.
  Future<int> take(String person, List<String> wires);
}

/// One call to `/api/xprs/copies` at [partner] as this archive; null when it
/// was not reached or does not know the question.
typedef XprsTriplicateCall = Future<Map<String, dynamic>?> Function(
    String partner, Map<String, String> query, Map<String, Object?>? body);

class XprsTriplicate {
  XprsTriplicate(this.store, this.call,
      {this.byPacket, int Function()? nowMs, this.log = _log})
      : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// This station's, once it has an archive.
  static XprsTriplicate? instance;

  final XprsTriplicateStore store;
  final XprsTriplicateCall call;

  /// Hands one record to an archive no link reaches.
  final Future<bool> Function(String partner, String wire)? byPacket;
  final int Function() nowMs;

  /// Does this device work for others now? On battery what came waits for the
  /// charger; its author left it with the other archives too.
  bool Function() works = () => true;
  final void Function(String line) log;
  static void _log(String s) => LogService.instance.add(s);

  /// How long after something came it is offered, so that a burst goes at once.
  static Duration handAfter = const Duration(seconds: 15);

  /// Two archives compare this often, and one not reached is tried again
  /// after this long.
  static Duration compareEvery = const Duration(hours: 24);
  static Duration tryAgain = const Duration(minutes: 20);

  /// A comparison looks this many weeks back; the first one with an archive
  /// as far as the longest.
  static const int weeks = 8, weeksFirst = 60;

  static const int _idsMax = 500, _wiresMax = 100, _waitingMax = 2000, _peopleMax = 400;

  // ── weeks ──────────────────────────────────────────────────────────────

  static const int _day = 86400000;

  /// The week [ms] is in, counted from the Monday before 1970, UTC.
  static int weekOf(int ms) => (ms ~/ _day + 3) ~/ 7;
  static int weekStart(int week) => (week * 7 - 3) * _day;

  /// One line for the records of a week: how many, and one hash over their
  /// identifiers, sorted, one per line.
  static List<Object> digest(Iterable<String> ids) {
    final l = ids.toList()..sort();
    return [l.length, sha256.convert(utf8.encode(l.join('\n'))).toString().substring(0, 32)];
  }

  Future<Map<String, List<Object>>> _weeksOf(String person, int fromWeek) async {
    final by = <int, List<String>>{};
    for (final (id, at) in await store.held(person,
        sinceMs: weekStart(fromWeek), untilMs: nowMs() + _day)) {
      (by[weekOf(at)] ??= []).add(id);
    }
    // Four hundred people are four hundred turns, not one.
    await Future<void>.delayed(Duration.zero);
    return {for (final e in by.entries) '${e.key}': digest(e.value)};
  }

  // ── answering ──────────────────────────────────────────────────────────

  int answered = 0, given = 0, taken = 0, offered = 0;

  /// What a torrent's list is here (its reference and length), and what to do
  /// when a partner has a longer one (XprsCollectionIndexer).
  Map<String, Object?> Function(Set<String> x6s)? lists;
  void Function(String x6, String ref, int bytes, String partner)? longerList;

  /// The answer to [who], an archive that proved its key; null refuses.
  Future<Map<String, Object?>?> answer(
      String who, Map<String, String> query, Map<String, dynamic>? body) async {
    await store.ready();
    final shared = store.sharedWith(_b(who));
    if (shared.isEmpty) return null;
    answered++;
    if (body == null) {
      final person = _b(query['call'] ?? '');
      if (person.isEmpty) {
        final now = weekOf(nowMs());
        final n = (int.tryParse(query['weeks'] ?? '') ?? weeks).clamp(1, weeksFirst);
        return {
          'ok': true,
          'people': {
            for (final p in _people(shared)) p: await _weeksOf(p, now - n + 1),
          },
          'lists': ?lists?.call({for (final p in shared) if (p.startsWith('X6')) p}),
        };
      }
      if (!shared.contains(person)) return null;
      final w = int.tryParse(query['week'] ?? '');
      if (w == null) return null;
      return {
        'ok': true,
        'ids': [
          for (final (id, _) in await store.held(person, sinceMs: weekStart(w), untilMs: weekStart(w + 1))) id
        ],
      };
    }
    final person = _b('${body['call'] ?? ''}');
    if (person.isEmpty || !shared.contains(person)) return null;
    List<String> strings(Object? l, int max) =>
        l is List ? [for (final x in l.take(max)) if (x is String) x] : const [];
    final want = strings(body['want'], _wiresMax);
    final have = strings(body['have'], _idsMax);
    final wires = strings(body['wires'], _wiresMax);
    final out = <String, Object?>{'ok': true};
    if (want.isNotEmpty) {
      final l = store.wires(person, want);
      given += l.length;
      out['wires'] = l;
    }
    if (have.isNotEmpty) out['want'] = store.lacking(have);
    if (wires.isNotEmpty) {
      final n = await store.take(person, wires);
      taken += n;
      out['took'] = n;
    }
    return out;
  }

  static Iterable<String> _people(Set<String> shared) =>
      shared.where((p) => !p.startsWith('X6')).take(_peopleMax);

  // ── handing on ─────────────────────────────────────────────────────────

  /// partner -> person -> identifiers it may lack.
  final Map<String, Map<String, Set<String>>> _waiting = {};
  final Map<String, ({int next, int fails})> _away = {};
  Timer? _soon;
  bool _busy = false;

  int get waiting => _waiting.values.fold(0, (n, m) => n + m.values.fold(0, (k, s) => k + s.length));

  /// Record [id], said by or to one of [people], was filed here. [knownBy]: the
  /// stations it came through or from, which have it.
  void fresh(String id, Iterable<String> people, {Iterable<String> knownBy = const []}) {
    final had = {for (final c in knownBy) _b(c)};
    var any = false;
    for (final person in people) {
      final p = _b(person);
      final others = store.holdersOf(p);
      // One of them handed it on already, and hands it to the rest.
      if (others.any(had.contains)) continue;
      for (final a in others) {
        final m = _waiting[a] ??= {};
        if (m.values.fold<int>(0, (n, s) => n + s.length) >= _waitingMax) continue;
        any |= (m[p] ??= {}).add(id);
      }
    }
    if (any && works()) _soon ??= Timer(handAfter, () => unawaited(flush()));
  }

  /// Offers what waits to everybody in reach.
  Future<void> flush() async {
    _soon?.cancel();
    _soon = null;
    if (_busy) return;
    _busy = true;
    try {
      for (final a in _waiting.keys.toList()) {
        if ((_away[a]?.next ?? 0) > nowMs()) continue;
        await _hand(a);
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _hand(String partner) async {
    final m = _waiting.remove(partner);
    if (m == null) return;
    for (final person in m.keys.toList()) {
      final ids = m[person]!.toList();
      for (var i = 0; i < ids.length; i += _idsMax) {
        final part = ids.sublist(i, i + _idsMax > ids.length ? ids.length : i + _idsMax);
        final r = await _ask(partner, const {}, {'call': person, 'have': part});
        if (r == null) {
          // Not reached. What waits is kept, and goes by packet when a link
          // failed twice: an archive behind several hubs still gets those.
          final left = _waiting[partner] ??= {};
          for (final e in m.entries) {
            (left[e.key] ??= {}).addAll(e.value);
          }
          if ((_away[partner]?.fails ?? 0) >= 2) await _packets(partner);
          return;
        }
        offered += part.length;
        final want = [for (final x in (r['want'] as List? ?? const [])) if (x is String) x];
        if (!await _send(partner, person, want)) return;
      }
      m.remove(person);
    }
  }

  Future<bool> _send(String partner, String person, List<String> ids) async {
    for (var i = 0; i < ids.length; i += _wiresMax) {
      final w = store.wires(person, ids.sublist(i, i + _wiresMax > ids.length ? ids.length : i + _wiresMax));
      if (w.isEmpty) continue;
      if (await _ask(partner, const {}, {'call': person, 'wires': w}) == null) return false;
      given += w.length;
    }
    return true;
  }

  Future<void> _packets(String partner) async {
    final send = byPacket, m = _waiting[partner];
    if (send == null || m == null) return;
    var n = 0;
    for (final person in m.keys.toList()) {
      for (final w in store.wires(person, m[person]!.take(50).toList())) {
        if (n >= 50) return;
        if (!await send(partner, w)) return;
        n++;
      }
      m.remove(person);
    }
    if (m.isEmpty) _waiting.remove(partner);
  }

  Future<Map<String, dynamic>?> _ask(
      String partner, Map<String, String> query, Map<String, Object?>? body) async {
    Map<String, dynamic>? r;
    try {
      r = await call(partner, query, body);
    } catch (_) {
      r = null;
    }
    if (r == null) {
      final f = (_away[partner]?.fails ?? 0) + 1;
      _away[partner] = (next: nowMs() + tryAgain.inMilliseconds, fails: f);
    } else {
      _away.remove(partner);
    }
    return r;
  }

  // ── comparing ──────────────────────────────────────────────────────────

  /// person -> partner -> what the last comparison found.
  final Map<String, Map<String, ({int at, int missing})>> _found = {};
  final Map<String, int> _comparedAt = {};

  /// Partners that answered since this start.
  final Set<String> reachedOnce = {};
  int compared = 0, repaired = 0;

  /// A partner is in reach again, or for the first time.
  void reached(String partner) {
    final a = _b(partner);
    if (!_away.containsKey(a)) return;
    _away.remove(a);
    _comparedAt.remove(a);
    if (_waiting.containsKey(a)) _soon ??= Timer(handAfter, () => unawaited(flush()));
  }

  /// The minute sweep: what waits is offered, and one partner compared with.
  Future<void> sweep() async {
    if (_busy) return;
    final now = nowMs();
    if (_waiting.keys.any((a) => (_away[a]?.next ?? 0) <= now)) await flush();
    await store.ready();
    for (final a in store.partners()) {
      if ((_away[a]?.next ?? 0) > now) continue;
      final at = _comparedAt[a];
      if (at != null && now - at < compareEvery.inMilliseconds) continue;
      if (_busy) return;
      _busy = true;
      try {
        await compare(a);
      } finally {
        _busy = false;
      }
      return;
    }
  }

  /// Compares every person shared with [partner] and repairs both sides. False
  /// when it was not reached to the end.
  Future<bool> compare(String partner) async {
    final a = _b(partner);
    final shared = store.sharedWith(a);
    if (shared.isEmpty) return true;
    final n = _comparedAt.containsKey(a) ? weeks : weeksFirst;
    final r = await _ask(a, {'weeks': '$n'}, null);
    if (r == null || r['people'] is! Map) return false;
    reachedOnce.add(a);
    final now = nowMs();
    final from = weekOf(now) - n + 1;
    var here = 0, there = 0;
    final theirs = r['people'] as Map;
    for (final person in _people(shared).toList()) {
      final mine = await _weeksOf(person, from);
      final them = theirs[person] is Map ? theirs[person] as Map : const {};
      var missing = 0;
      for (final w in {...mine.keys, ...them.keys.map((k) => '$k')}) {
        if ('${mine[w]}' == '${them[w]}') continue;
        final d = await _repair(a, person, int.parse(w));
        if (d == null) return false;
        here += d.$1;
        there += d.$2;
        missing += d.$3;
      }
      (_found[person] ??= {})[a] = (at: now, missing: missing);
    }
    final ls = r['lists'];
    if (ls is Map) {
      final own = lists?.call({for (final p in shared) if (p.startsWith('X6')) p}) ?? const {};
      for (final e in ls.entries) {
        final v = e.value;
        if (v is! List || v.length != 2 || v[0] is! String || v[1] is! int) continue;
        final mine = own[e.key];
        final len = mine is List && mine.length == 2 && mine[1] is int ? mine[1] as int : 0;
        if (shared.contains('${e.key}') && (v[1] as int) > len) {
          longerList?.call('${e.key}', v[0] as String, v[1] as int, a);
        }
      }
    }
    _comparedAt[a] = now;
    compared++;
    repaired += here + there;
    if (here + there > 0) {
      log('copies: compared with $a: $here record(s) taken from it, $there given to it (12.9.9)');
    }
    return true;
  }

  /// One week of one person: (taken here, given there, still missing there).
  Future<(int, int, int)?> _repair(String partner, String person, int week) async {
    final r = await _ask(partner, {'call': person, 'week': '$week'}, null);
    if (r == null) return null;
    final theirs = {for (final x in (r['ids'] as List? ?? const [])) if (x is String) x};
    final mine = {
      for (final (id, _) in await store.held(person, sinceMs: weekStart(week), untilMs: weekStart(week + 1))) id
    };
    var got = 0;
    final want = theirs.difference(mine).toList();
    for (var i = 0; i < want.length; i += _wiresMax) {
      final g = await _ask(partner, const {}, {
        'call': person,
        'want': want.sublist(i, i + _wiresMax > want.length ? want.length : i + _wiresMax),
      });
      if (g == null) return null;
      got += await store.take(person, [for (final x in (g['wires'] as List? ?? const [])) if (x is String) x]);
    }
    final lacks = mine.difference(theirs).toList();
    if (!await _send(partner, person, lacks)) return null;
    // What it would not take (its owner's limits, a key it does not know) is
    // still missing: said, not hidden.
    final after = lacks.isEmpty ? null : await _ask(partner, const {}, {'call': person, 'have': lacks});
    final still = after == null ? 0 : (after['want'] as List? ?? const []).length;
    return (got, lacks.length - still, still);
  }

  /// Where [person]'s copies are, for their own screen: each archive they
  /// named, when it was compared last and how much it lacked then. An archive
  /// never compared with has no time.
  List<({String archive, int? atMs, int missing, bool away})> of(String person) {
    final p = _b(person);
    return [
      for (final a in store.holdersOf(p))
        (
          archive: a,
          atMs: _found[p]?[a]?.at,
          missing: (_found[p]?[a]?.missing ?? 0) + (_waiting[a]?[p]?.length ?? 0),
          away: _away.containsKey(a),
        )
    ];
  }

  /// What is worth keeping between starts.
  String export() => jsonEncode({
        'at': _comparedAt,
        'found': {
          for (final e in _found.entries)
            e.key: {for (final f in e.value.entries) f.key: [f.value.at, f.value.missing]}
        },
      });

  void import(String json) {
    try {
      final j = jsonDecode(json) as Map;
      (j['at'] as Map).forEach((k, v) => _comparedAt['$k'] = v as int);
      (j['found'] as Map).forEach((p, m) => (m as Map).forEach(
          (a, v) => (_found['$p'] ??= {})['$a'] = (at: (v as List)[0] as int, missing: v[1] as int)));
    } catch (_) {
      // nothing kept, or by another version: compared anew
    }
  }

  static String _b(String c) => c.split('-').first.trim().toUpperCase();

  Map<String, Object?> get json => {
        'waiting': waiting,
        'offered': offered,
        'given': given,
        'taken': taken,
        'answered': answered,
        'compared': compared,
        'repaired': repaired,
        'away': _away.keys.toList(),
      };
}
