/*
 * XprsRouter -- words from one network into another, one way for all of them
 * (XPRS.md 9.11.5; app/docs/plan-bridges.md).
 *
 * A network takes part by describing itself ([XprsNetworkRules]) and by saying
 * words when it is told to ([XprsNetwork.say]). It knows nothing of the others,
 * and nothing here knows one of them by name: what is asked of the rules is
 * asked of every network. XPRS is a network like the rest.
 *
 * What is decided, in this order, and always with the reason in words:
 *   1. is it a crossing at all: another network, readable, not too old;
 *   2. does the network say who wrote it (nobody else's word counts);
 *   3. who is that: the person behind the account ([XprsIndex]);
 *   4. may they speak there: an issued callsign where the law asks for one
 *      (6.4.1), and what the owner of the station allows
 *      ([XprsNetwork.refuses]);
 *   5. is there room: length, and how much is said in an hour.
 *
 * Whoever crossed can be answered: the way back is remembered for a day.
 */
import 'dart:async';

import '../log_service.dart';
import '../people/xprs_index.dart';
import '../xprs/xprs_callsign.dart' show xprsIsSelfGenerated;
import '../xprs/xprs_origin.dart' show xprsNetworkName;

/// What a network is like, as far as others have to know.
class XprsNetworkRules {
  const XprsNetworkRules(this.id,
      {this.licensed = false,
      this.provesWriter = false,
      this.longest = 0,
      this.hourly = 0,
      this.hourlyEach = 0,
      this.maxAge = const Duration(minutes: 30)});

  /// The word of `znet:`, and of `idtype:` where people state accounts of it.
  final String id;
  String get name => id == kXprsNetwork ? 'XPRS' : xprsNetworkName(id);

  /// Heard on spectrum where only an issued callsign may speak, and in clear.
  final bool licensed;

  /// It knows who writes on it, by a signature or by an account.
  final bool provesWriter;

  /// The longest message in characters; 0 for no limit worth naming.
  final int longest;

  /// Messages this station says there in an hour, in all and for one writer; 0
  /// for no limit.
  final int hourly, hourlyEach;

  /// Older words are not news there.
  final Duration maxAge;
}

const String kXprsNetwork = 'xprs';

/// Words as they were said on a network.
class XprsWords {
  const XprsWords(
      {required this.network,
      required this.account,
      required this.text,
      required this.id,
      required this.atMs,
      this.to = '',
      this.proven = false,
      this.sealed = false,
      this.link = '',
      this.hz = 0});

  final String network;

  /// Who wrote them, as that network names people.
  final String account;
  final String text;

  /// What that network calls this message, the same for everybody who heard it.
  final String id;
  final int atMs;

  /// Whom they are for on the network they go to; empty for everybody.
  final String to;

  /// THIS message is known to be of [account]: its signature was checked, or
  /// it came through the account itself. A name somebody could type is not it.
  final bool proven;
  final bool sealed;

  /// Where they were heard, on a radio.
  final String link;
  final int hz;
}

/// Words on their way into a network.
class XprsCrossing {
  const XprsCrossing(this.words, {required this.as, required this.to, required this.who});
  final XprsWords words;

  /// The name they are said under there, and whom to.
  final String as, to;
  final XprsWho who;
}

abstract class XprsNetwork {
  XprsNetworkRules get rules;

  /// Why the owner of this station does not carry words of [who], under the
  /// callsign [as], to [to] there; '' when it is allowed and can be done now.
  String refuses(XprsWho who, String as, String to) => '';

  /// Say it. False when it could not go after all.
  bool say(XprsCrossing c);
}

class XprsRouter {
  XprsRouter({XprsIndex? index, int Function()? nowMs})
      : _index = index,
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static XprsRouter instance = XprsRouter();

  final XprsIndex? _index;
  XprsIndex get index => _index ?? XprsIndex.instance;
  int Function() nowMs;

  final Map<String, XprsNetwork> _networks = {};
  void join(XprsNetwork n) => _networks[n.rules.id] = n;
  void leave(String id) => _networks.remove(id);
  XprsNetwork? operator [](String id) => _networks[id];

  /// What crossed, not to say it twice: `network|id` into network.
  final Map<String, int> _done = {};
  final Map<String, List<int>> _said = {};

  /// Name on a network, to where its writer is.
  final Map<String, ({String network, String account, int ms})> _back = {};
  static const Duration backFor = Duration(days: 1);
  static const int _remember = 1024;
  int crossed = 0, refused = 0;

  /// Take [w] into [into]. '' when it was said there, else why not, in words
  /// a person can act on.
  Future<String> cross(XprsWords w, {required String into}) async {
    final why = await _cross(w, into);
    if (why.isEmpty) {
      crossed++;
    } else {
      refused++;
      LogService.instance.add('router: ${w.network} into $into: $why');
    }
    return why;
  }

  Future<String> _cross(XprsWords w, String into) async {
    final from = _networks[w.network]?.rules, net = _networks[into];
    if (net == null || from == null) return 'This station has no way there';
    final to = net.rules;
    if (from.id == to.id) return 'It is there already';
    if (w.sealed) return 'A private message does not leave the network it was sealed on';
    if (w.text.trim().isEmpty) return 'There are no words in it';
    if (nowMs() - w.atMs > to.maxAge.inMilliseconds) return 'It is too old';
    if (!w.proven || !from.provesWriter) return '${from.name} does not prove who wrote it';
    final key = '${w.network}|${w.id}|$into';
    if (_done.containsKey(key)) return 'It was said there already';
    _note(_done, key, nowMs());
    var keep = false;
    try {
      final who = from.id == kXprsNetwork
          ? await index.whoIsCall(w.account)
          : await index.whoIs(from.id, w.account);
      final why = _may(w, net, who);
      if (why.isNotEmpty) return why;
      final as = _name(w, to, who);
      final no = net.refuses(who, as, w.to);
      if (no.isNotEmpty) return no;
      if (!_room(to, who.npub.isEmpty ? w.account : who.npub)) {
        return 'Enough was said on ${to.name} for this hour';
      }
      if (!net.say(XprsCrossing(w, as: as, to: w.to, who: who))) return 'It could not be sent';
      keep = true;
      _note(_back, '$into|${_bare(as)}', (network: w.network, account: w.account, ms: nowMs()));
      return '';
    } finally {
      // What was refused may be tried again: a licence can be added.
      if (!keep) _done.remove(key);
    }
  }

  /// The writer of [w], a proven account, says it is [call] on XPRS: the other
  /// half of the link, whatever anybody else claims. True when [call] states the
  /// account too.
  Future<bool> introduce(XprsWords w, String call) async =>
      w.proven &&
      w.network != kXprsNetwork &&
      (_networks[w.network]?.rules.provesWriter ?? false) &&
      await index.name(w.network, w.account, call);

  String _may(XprsWords w, XprsNetwork net, XprsWho who) {
    final to = net.rules;
    if (to.longest > 0 && w.text.runes.length > to.longest) {
      return '${to.name} takes ${to.longest} characters at most';
    }
    if (!to.licensed) return '';
    if (!who.known) {
      return who.claims > 0
          ? 'This account has not said yet which XPRS profile it belongs to'
          : 'This account is not linked to an XPRS profile';
    }
    if (_name(w, to, who).isEmpty) return 'That profile has no licensed callsign';
    return '';
  }

  /// The name they speak under: where a licence is needed the issued callsign,
  /// the one they wrote under when it was one; elsewhere their own name.
  static String _name(XprsWords w, XprsNetworkRules to, XprsWho who) {
    if (!to.licensed) return w.account;
    final own = _bare(w.account);
    if (!xprsIsSelfGenerated(own) && who.issued.contains(own)) return own;
    return who.issued.firstOrNull ?? '';
  }

  /// Somebody on [w]'s network answers [w.to], a name from elsewhere that was
  /// heard there through this station: it goes back where they are. False when
  /// nobody of that name crossed, or when they are on XPRS, where the answer is
  /// in the room already.
  bool answer(XprsWords w) {
    final b = _wayBack(w.network, w.to);
    final net = b == null ? null : _networks[b.network];
    if (b == null || net == null || b.network == kXprsNetwork) return false;
    // Not onto another licensed band under a name nobody proved.
    if (net.rules.licensed || !_room(net.rules, w.account)) return false;
    final ok = net.say(XprsCrossing(w, as: w.account, to: b.account, who: XprsWho.nobody));
    if (ok) crossed++;
    return ok;
  }

  /// Did somebody speak on [network] as [name] through this station lately?
  bool expects(String network, String name) => _wayBack(network, name) != null;

  ({String network, String account, int ms})? _wayBack(String network, String name) {
    final b = _back['$network|${_bare(name)}'];
    return b == null || nowMs() - b.ms > backFor.inMilliseconds ? null : b;
  }

  bool _room(XprsNetworkRules to, String writer) {
    bool free(String key, int most) {
      final l = _said[key];
      if (most <= 0 || l == null) return true;
      l.removeWhere((t) => nowMs() - t >= 3600000);
      return l.length < most;
    }

    final all = to.id, one = '${to.id}|$writer';
    if (!free(all, to.hourly) || !free(one, to.hourlyEach)) return false;
    for (final k in [all, one]) {
      final l = _said.remove(k) ?? [];
      _note(_said, k, l..add(nowMs()));
    }
    return true;
  }

  static void _note<T>(Map<String, T> m, String k, T v) {
    m.remove(k);
    m[k] = v;
    if (m.length > _remember) m.remove(m.keys.first);
  }

  /// Without the number of a device (`CT1ABC-7`).
  static final RegExp _device = RegExp(r'-\d{1,2}$');
  static String _bare(String c) => c.trim().toUpperCase().replaceFirst(_device, '');
}
