/*
 * XprsIndex -- who is behind an account, or a callsign (XPRS.md 6.3.3, "the
 * question the other way").
 *
 * hub1 is the canonical index of people: every `X1` leaves its key, its issued
 * callsigns and its accounts on other networks there, signed. It is not a
 * machine anything waits for: what it said is kept here (XprsPeople), and when
 * it is gone whoever stands in for it is asked (XprsCanonical).
 *
 *   own record   answers at once while it was heard within a day, from whoever
 *   the index    is asked when this station does not know, or knew long ago
 *   nobody there the kept answer goes on; what was never known stays unknown
 *
 * One account is one person, proven from both sides: they state the account,
 * and the account named them (XprsPeople.ownerOf, [name]). Anybody can state
 * anything, so what others state never takes an account from its owner, and
 * nothing is done on a statement alone.
 * It is the same question for every network: a kind of account and its value.
 */
import 'dart:async';

import '../xprs/xprs_callsign.dart' show xprsLooksIssued;
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_monitor.dart';
import '../xprs/xprs_publisher.dart';
import 'xprs_people.dart';

class XprsWho {
  const XprsWho({this.npub = '', this.call = '', this.issued = const [], this.claims = 0});
  static const nobody = XprsWho();

  /// Their key, and the `X1` it derives.
  final String npub, call;

  /// The callsigns an authority issued them and their key holds (6.4.2).
  /// Whether the authority did is theirs to answer for.
  final List<String> issued;

  /// How many keys say the account is theirs, when none is proven.
  final int claims;

  bool get known => npub.isNotEmpty;
}

class XprsIndex {
  XprsIndex({XprsPeople? people, this.askClaims, this.askKeys, int Function()? nowMs})
      : _people = people,
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static XprsIndex instance = XprsIndex();

  final XprsPeople? _people;
  XprsPeople get people => _people ?? XprsPeople.instance;

  /// Ask the archives; the defaults are [XprsFetch].
  Future<bool> Function(String idtype, String value)? askClaims;
  Future<bool> Function(String call)? askKeys;
  int Function() nowMs;

  /// An answer is good for this long.
  static const Duration freshFor = Duration(days: 1);

  /// Nobody answered: asked again after this, not at every message.
  static const Duration againAfter = Duration(minutes: 15);

  /// A message waits this long for the archives, not longer: when this station
  /// has no answer of its own, and when it has one that is old.
  static Duration patience = const Duration(seconds: 90);
  static Duration patienceKept = const Duration(seconds: 10);

  static const int _remember = 1024;
  final Map<String, int> _until = {};
  final Map<String, Future<void>> _asking = {};

  /// What this station knows now of [value], an account of kind [idtype].
  XprsWho known(String idtype, String value) {
    final owner = people.ownerOf(idtype, value);
    return owner != null
        ? _who(owner)
        : XprsWho(claims: people.holders(idtype, value, min: XprsIdEvidence.signed, people: true).length);
  }

  /// What this station knows now of [call], derived or issued.
  XprsWho knownCall(String call) {
    final npub = people.leaseHolder(XprsIdType.normalise(XprsIdType.callsign, call));
    return npub == null ? XprsWho.nobody : _who(npub);
  }

  XprsWho _who(String npub) {
    // Stated by them, and bound to their key by a packet of its own: a list
    // alone would let anybody name the callsign of somebody else.
    final issued = [
      for (final c in people.valuesOf(npub, XprsIdType.licence, min: XprsIdEvidence.signed))
        if (xprsLooksIssued(c) && people.leaseHolder(c) == npub) c,
    ];
    return XprsWho(
        npub: npub,
        call: (people.valuesOf(npub, XprsIdType.callsign).firstOrNull ?? '').toUpperCase(),
        issued: issued,
        claims: 1);
  }

  /// Did [npub] say within a day that it has [value], or anything of [type]?
  bool _heardLately(String npub, String type, [String? value]) =>
      people.of(npub, type: type, min: XprsIdEvidence.signed).any((e) =>
          (value == null || e.value == value) && nowMs() - e.lastMs < freshFor.inMilliseconds);

  /// Whose is [value]? Never waits longer than [patience].
  Future<XprsWho> whoIs(String idtype, String value) async {
    final v = XprsIdType.normalise(idtype, value);
    if (v.isEmpty) return XprsWho.nobody;
    bool settled() {
      final w = known(idtype, v);
      return w.known && _heardLately(w.npub, idtype, v) && _unbound(w).isEmpty;
    }

    if (settled()) return known(idtype, v);
    // The account says itself who it is, in the name it goes by there.
    if (!known(idtype, v).known) {
      for (final c in callsignsIn(nameThere(v))) {
        if (await name(idtype, v, c)) return whoIsCall(known(idtype, v).call);
      }
    }
    await _refresh('$idtype|$v', known(idtype, v).known, settled, () async {
      // The owner is known here: their own record says whether it still stands.
      final owner = people.ownerOf(idtype, v);
      return owner != null ? await _record(_who(owner)) : await (askClaims ?? _claims)(idtype, v);
    });
    return known(idtype, v);
  }

  /// What an account calls itself on its own network, or ''.
  String Function(String account) nameThere = (a) => XprsMonitor.instance.foreignNickOf(a) ?? '';

  /// The callsigns in a name people go by: `Max X1WATT`, `CT1ABC-boat`.
  static List<String> callsignsIn(String name) => [
        for (final m in _words.allMatches(name.toUpperCase()))
          if (m[0]!.length >= 4 && (_x1.hasMatch(m[0]!) || xprsLooksIssued(m[0]!))) m[0]!,
      ].take(2).toList();
  static final RegExp _words = RegExp(r'[A-Z0-9]+'), _x1 = RegExp(r'^X1[A-Z0-9]{4,}$');

  /// The account [value] of kind [idtype], speaking on its own network, says it
  /// is [call]. True when [call] states the account as well: the link is proven,
  /// and stays so whatever anybody else states. The caller knows it was the
  /// account ([XprsPeople.named]).
  Future<bool> name(String idtype, String value, String call) async {
    final v = XprsIdType.normalise(idtype, value), c = XprsIdType.normalise(XprsIdType.callsign, call);
    if (v.isEmpty || c.isEmpty) return false;
    bool settled() => people
        .holders(idtype, v, min: XprsIdEvidence.signed, people: true)
        .contains(people.leaseHolder(c));
    // Their own record is asked, never who else claims it: a crowd of false
    // claims cannot stand in front of the true one.
    if (!settled()) {
      await _refresh('named|$idtype|$v|$c', false, settled, () => (askKeys ?? _keys)(c));
    }
    final npub = people.leaseHolder(c);
    if (npub == null || !settled()) return false;
    people.named(idtype, v, npub);
    return true;
  }

  /// Who is [call], with what else they go by.
  Future<XprsWho> whoIsCall(String call) async {
    final c = XprsIdType.normalise(XprsIdType.callsign, call);
    if (c.isEmpty) return XprsWho.nobody;
    bool settled() {
      final w = knownCall(c);
      return w.issued.isNotEmpty && _heardLately(w.npub, XprsIdType.licence) && _unbound(w).isEmpty;
    }

    if (settled()) return knownCall(c);
    await _refresh('|$c', knownCall(c).issued.isNotEmpty, settled, () async {
      final got = await (askKeys ?? _keys)(c);
      final w = knownCall(c);
      return w.known && w.call != c ? await _record(w) || got : await _bindings(w) || got;
    });
    return knownCall(c);
  }

  Future<bool> _record(XprsWho w) async {
    final got = w.call.isNotEmpty && await (askKeys ?? _keys)(w.call);
    return await _bindings(w) || got;
  }

  /// Issued callsigns they list whose own binding never came by here.
  Future<bool> _bindings(XprsWho w) async {
    var got = false;
    for (final c in _unbound(w)) {
      got = await (askKeys ?? _keys)(c) || got;
    }
    return got;
  }

  List<String> _unbound(XprsWho w) => people
      .valuesOf(w.npub, XprsIdType.licence, min: XprsIdEvidence.signed)
      .where((c) => xprsLooksIssued(c) && people.leaseHolder(c) == null)
      .take(3)
      .toList();

  /// Ask, once for everybody who waits, and go on as soon as it is [settled]:
  /// the person themselves may answer long before a far archive does.
  Future<void> _refresh(String key, bool kept, bool Function() settled, Future<bool> Function() ask) {
    final now = nowMs();
    if (now < (_until[key] ?? 0)) return Future.value();
    final asking = _asking[key] ??= () async {
      var got = false;
      try {
        got = await ask();
      } catch (_) {
        // Not reached: the kept answer stands.
      } finally {
        _asking.remove(key);
      }
      _until.remove(key);
      _until[key] = nowMs() + (got ? freshFor : againAfter).inMilliseconds;
      if (_until.length > _remember) _until.remove(_until.keys.first);
    }();
    final early = Completer<void>();
    void look() {
      if (!early.isCompleted && settled()) early.complete();
    }

    people.watchers.add(look);
    return Future.any([asking, early.future])
        .timeout(kept ? patienceKept : patience, onTimeout: () {})
        .whenComplete(() => people.watchers.remove(look));
  }

  static Future<bool> _claims(String idtype, String value) =>
      XprsFetch.instance.requestClaims(idtype, value, reason: 'who wrote this');
  static Future<bool> _keys(String call) {
    // Whoever is in the room says it themselves (section 8).
    unawaited(XprsPublisher.instance.askIdentity(call));
    return XprsFetch.instance.requestKeys(call, reason: 'who wrote this');
  }

  void debugReset() {
    _until.clear();
    _asking.clear();
  }
}
