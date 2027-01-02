/*
 * XprsCanonical -- who is asked for callsigns when hub1 is gone (XPRS.md
 * 6.4.2, app/docs/plan-three-archives.md 6).
 *
 * hub1 (X3N5K5) is the canonical index of callsigns. It is not a machine the
 * network needs: what it said is carried by every archive that read it, and it
 * names three archives with its own signed declaration, as every person does.
 * When it is gone the oldest of them stands in, until it is heard again.
 *
 *   oldest        the one hub1's own keys file says it heard first. Everybody
 *                 who holds that file gets the same order, and nobody can say
 *                 it of themselves.
 *   gone          its announcement is older than three hours HERE, and two of
 *                 the three archives, asked, have none newer either. One
 *                 station that cannot reach hub1 decides nothing by itself:
 *                 the fault may be its own connection. With one of the three
 *                 in reach its answer is enough, with none nothing changes.
 *   the chain     after the three, the archives they named themselves.
 *
 * Nothing runs on a clock of its own: the minute sweep calls [reconsider],
 * which is a few map lookups while hub1 is heard, and asks at most once in
 * [askEvery] while it is not.
 */
library;

import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import 'xprs_primary.dart';

class XprsCanonical {
  XprsCanonical({
    this.announcedMs,
    this.holdersOf,
    this.firstHeardMs,
    this.askAnnounced,
    String Function()? self,
    int Function()? nowMs,
    String? primary,
  })  : _primary = primary,
        self = self ?? (() => ''),
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static XprsCanonical instance = XprsCanonical();

  final String? _primary;

  /// The canonical index itself.
  String get primary => _primary ?? xprsPrimaryCallsign;

  /// When the newest announcement (`t:service`) held of a station was made,
  /// or null. Of hub1 only one signed by its key counts.
  int? Function(String call)? announcedMs;

  /// Completes once [announcedMs] can say it of hub1 without reading; null when
  /// it can. Who can wait does: reading it and checking its signature held a
  /// phone for 115 ms (TANK2, app performance.md 8.69).
  Future<void>? Function()? knowing;

  /// The archives a station named in its newest declaration.
  List<String> Function(String call)? holdersOf;

  /// When hub1 first heard a callsign, as its keys file says.
  int? Function(String call)? firstHeardMs;

  /// Ask [archive] for the newest announcement it holds of [call]: when that
  /// was made, 0 when it holds none, null when it was not reached.
  Future<int?> Function(String archive, String call)? askAnnounced;

  /// Ask who the archives of [call] are, [first] before others: no declaration
  /// of it is here (a new station, or one whose archive was emptied), or an old
  /// one. Completes when somebody answered or nobody did.
  Future<void> Function(String call, List<String> first)? askNamed;

  /// hub1 may name others: its declaration is asked for again this often. A
  /// station with last week's list chose another stand-in than everybody else
  /// (bench, 2026-12-29).
  static Duration learnEvery = const Duration(hours: 24);

  /// hub1 is back and this station stood in for it: what it recorded since
  /// [sinceMs], when hub1 was last heard, is handed to it.
  Future<void> Function(int sinceMs)? handBack;
  int _goneMs = 0;

  String Function() self;
  int Function() nowMs;

  /// An announcement older than this is stale (13.0.5).
  static Duration stale = const Duration(hours: 3);

  /// While hub1 is silent the others are asked this often.
  static Duration askEvery = const Duration(minutes: 10);

  /// The three, and then as many again of theirs.
  static const int chainMax = 12;

  String? _standIn;
  int _askedAt = 0, _askedNamedAt = 0;
  bool _asking = false;
  int asked = 0, turns = 0;

  /// When hub1 was last known to be there, by what others answered.
  int _toldMs = 0;

  static String _b(String c) => NostrCrypto.bareCallsign(c).trim().toUpperCase();

  bool _fresh(int? at) => at != null && nowMs() - at < stale.inMilliseconds;

  /// Is hub1 there, as far as this station knows without asking?
  bool get primaryHeard =>
      _b(self()) == _b(primary) || _fresh(announcedMs?.call(primary)) || _fresh(_toldMs);

  /// Who stands in for hub1 now; null while hub1 is there or nobody can.
  String? get standIn => primaryHeard ? null : _standIn;

  /// This station stands in for hub1.
  bool get isStandIn {
    final s = standIn;
    return s != null && s == _b(self());
  }

  /// Whom to ask who holds a callsign, and to leave an account's record with:
  /// hub1, and behind it whoever stands in while it is gone. hub1 stays in the
  /// list: it is the first to be asked again when it is back.
  List<String> get archives {
    final s = standIn;
    return s == null || s == _b(self()) ? [primary] : [s, primary];
  }

  /// The stand-ins in their order: hub1's three by age, then the ones those
  /// named, each once.
  List<String> chain() {
    final out = <String>[];
    void add(Iterable<String> calls) {
      final l = {
        for (final c in calls)
          if (_b(c) case final b when b.startsWith('X3') && b != _b(primary)) b
      }.toList();
      int age(String c) => firstHeardMs?.call(c) ?? (1 << 62);
      l.sort((x, y) => age(x) != age(y) ? age(x).compareTo(age(y)) : x.compareTo(y));
      for (final c in l) {
        if (out.length < chainMax && !out.contains(c)) out.add(c);
      }
    }

    add(holdersOf?.call(primary) ?? const []);
    for (final c in List.of(out)) {
      add(holdersOf?.call(c) ?? const []);
    }
    return out;
  }

  /// The archives hub1 named itself: the ones whose word on its absence counts.
  List<String> _named() => {
        for (final c in holdersOf?.call(primary) ?? const <String>[])
          if (_b(c) case final b when b.startsWith('X3') && b != _b(primary)) b
      }.toList();

  /// The minute sweep. Cheap while hub1 is heard.
  Future<void> reconsider() async {
    // Learned while hub1 is there: once it is gone, only its archives can say
    // who they are, and this station does not know whom that would be.
    if (_b(self()) != _b(primary)) {
      final at = nowMs();
      final due = _named().isEmpty ? askEvery : learnEvery;
      if (_askedNamedAt == 0 || at - _askedNamedAt >= due.inMilliseconds) {
        _askedNamedAt = at;
        unawaited(_learnAll());
      }
    }
    if (primaryHeard) {
      if (_standIn != null) {
        LogService.instance.add('canonical: $primary is heard again, $_standIn steps back (6.4.2)');
        final was = _standIn;
        _standIn = null;
        turns++;
        if (was == _b(self())) {
          unawaited(handBack?.call(_goneMs).catchError((Object e) {
            LogService.instance.add('canonical: not handed back to $primary: $e');
          }));
        }
      }
      return;
    }
    final now = nowMs();
    if (_asking || now - _askedAt < askEvery.inMilliseconds) return;
    _asking = true;
    _askedAt = now;
    try {
      await _decide();
    } finally {
      _asking = false;
    }
  }

  Future<void> _learn(String call, List<String> first) async {
    try {
      await askNamed?.call(call, first).timeout(const Duration(seconds: 40));
    } catch (_) {
      // what is held goes on
    }
  }

  /// hub1's three, and the ones each of them named: the order goes on with
  /// those when all three are gone, so everybody has to have them.
  Future<void> _learnAll() async {
    await _learn(primary, [primary]);
    for (final c in _named()) {
      if (c != _b(self())) await _learn(c, [c, primary]);
    }
  }

  Future<void> _decide() async {
    final me = _b(self());
    // Its archives hold the newest declaration it made.
    if (_standIn == null) await _learn(primary, _named().where((c) => c != me).toList());
    final named = _named();
    if (named.isEmpty) return; // hub1 named nobody: nobody can stand in
    Future<Map<String, int>> asking(Iterable<String> l) async {
      final out = <String, int>{};
      await Future.wait([
        for (final a in l)
          (a == me ? Future<int?>.value(announcedMs?.call(primary) ?? 0) : _ask(a))
              .then((at) {
            if (at != null) out[a] = at;
          })
      ]);
      return out;
    }

    var answers = await asking(named);
    // None of the three is there either: the ones they named, in their place.
    if (answers.isEmpty) {
      answers = await asking(chain().where((c) => !named.contains(c)).take(6));
    }
    final said = answers.values;
    // Nobody in reach: nothing is known, and nothing changes.
    if (said.isEmpty) return;
    final newest = said.reduce((a, b) => a > b ? a : b);
    if (_fresh(newest)) {
      _toldMs = newest; // somebody hears it: the silence is ours
      return;
    }
    // There is whoever just answered, and whoever was heard lately: a station
    // announces itself hourly, and one that answers is there whatever its last
    // announcement says.
    final there = {me, ...answers.keys};
    String? next;
    for (final c in chain()) {
      if (there.contains(c) || _fresh(announcedMs?.call(c))) {
        next = c;
        break;
      }
    }
    if (next == null || next == _standIn) return;
    LogService.instance.add('canonical: $primary not heard for ${stale.inHours} hours, '
        '${said.length} of its ${named.length} archives say so too: $next stands in (6.4.2)');
    _standIn = next;
    turns++;
    if (next == me) _goneMs = announcedMs?.call(primary) ?? nowMs() - stale.inMilliseconds;
  }

  Future<int?> _ask(String a) async {
    asked++;
    try {
      return await askAnnounced?.call(a, primary);
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> get json => {
        'primary': primary,
        'heard': primaryHeard,
        'standIn': ?standIn,
        'chain': chain(),
        'asked': asked,
        'turns': turns,
      };
}
