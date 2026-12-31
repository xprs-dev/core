/*
 * XprsRouter -- words from one network into another, one way for all of them
 * (XPRS.md 9.11.5; app/docs/plan-bridges.md).
 *
 * A network takes part by describing itself ([XprsNetworkRules]) and by saying
 * words when it is told to ([XprsNetwork.say]). It knows nothing of the others,
 * and nothing here knows one of them by name: what is asked of the rules is
 * asked of every network. XPRS is a network like the rest.
 *
 * Nothing is copied from room to room. Words cross when they name or answer
 * somebody of another network who was heard here ([XprsNetwork.addressed]);
 * [overheard] is where every packet of the receive door is looked at for that.
 *
 * What is decided, in this order, and always with the reason in words:
 *   1. is it a crossing at all: another network, readable, not too old;
 *   2. where only licensed people may speak: is it proven who wrote it, who is
 *      the person behind the account ([XprsIndex]), have they an issued
 *      callsign (6.4.1);
 *   3. what the owner of the station allows ([XprsNetwork.refuses]);
 *   4. is there room: length, and how much is said in an hour.
 *
 * Whoever crossed can be answered: the way back is remembered for a day.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import '../../profile/device_identity.dart';
import '../people/xprs_index.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_callsign.dart' show xprsIsSelfGenerated;
import '../xprs/xprs_id.dart';
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import '../xprs/xprs_self.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsParseTs;
import 'xprs_account.dart';
import 'xprs_networks.dart';

export 'xprs_networks.dart';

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
      this.simulated = false,
      this.room = '',
      this.gateway = '',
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

  /// Heard on a simulated radio: never into anything real.
  final bool simulated;

  /// The XPRS group they were carried into, and the bot of this station that
  /// carried them: an answer goes there.
  final String room, gateway;

  /// Where they were heard, on a radio.
  final String link;
  final int hz;
}

/// Words on their way into a network.
class XprsCrossing {
  const XprsCrossing(this.words, {required this.as, required this.to, required this.who, this.answers = ''});
  final XprsWords words;

  /// The name they are said under there, and whom to.
  final String as, to;
  final XprsWho who;

  /// The message of that room they answer, if any.
  final String answers;
}

abstract class XprsNetwork {
  XprsNetworkRules get rules;

  /// Can anything be said there now, by the person here ([own]) or by others?
  /// Asked first, for every message: it has to be cheap.
  bool open({required bool own}) => false;

  /// Whom, of those heard here, [words] are for, and the words without the name;
  /// null when nobody.
  ({String to, String text})? addressed(String words, {String replyTo = ''}) => null;

  /// What was said there is only a trial.
  bool get simulated => false;

  /// Why the owner of this station does not carry words of [who], under the
  /// callsign [as], to [to] there; '' when it is allowed and can be done now.
  String refuses(XprsWho who, String as, String to) => '';

  /// Say it. False when it could not go after all.
  bool say(XprsCrossing c);

  /// Tell [to] there something of this station itself: why their answer did not
  /// arrive. A network where that is not worth its air leaves it.
  void tell(String to, String text) {}
}

/// Where a writer is who was heard elsewhere under another name.
typedef _Back = ({String network, String account, String room, String gateway, String id, int ms});

class XprsRouter {
  XprsRouter({XprsIndex? index, int Function()? nowMs})
      : _index = index,
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static XprsRouter instance = XprsRouter();

  final XprsIndex? _index;
  XprsIndex get index => _index ?? XprsIndex.instance;
  int Function() nowMs;

  /// This station, as it signs.
  String Function() station = () => DeviceIdentity.instance.callsign;

  /// Say [c] in the group its words came from, through the bot that brought
  /// them ([XprsBots.answer]). Wired by the core.
  bool Function(XprsCrossing c, String room, String gateway) sayInRoom = (_, _, _) => false;

  /// Is a packet of who it says it is? The core's check, on the crypto worker.
  Future<bool> Function(XprsPacket p) verified = (p) async {
    final key = XprsArchive.instance.keyResolver?.call(NostrCrypto.bareCallsign(p['f'] ?? ''));
    if (key == null) return false;
    await xprsWarmVerdict(p, key);
    return xprsVerify(p, key) == XprsSigState.verified;
  };

  final Map<String, XprsAccount> _accounts = {};

  /// The accounts the person of this device has on other networks.
  Iterable<XprsAccount> get accounts => _accounts.values;
  void joinAccount(XprsAccount a) => _accounts[a.network] = a;
  void leaveAccount(String network) => _accounts.remove(network);

  /// The account that reaches [address], or null.
  XprsAccount? accountOf(String address) {
    if (_accounts.isEmpty) return null;
    final net = xprsNetworkOf(address);
    return net == null ? null : _accounts[net];
  }

  final Map<String, XprsNetwork> _networks = {};
  void join(XprsNetwork n) => _networks[n.rules.id] = n;
  void leave(String id) => _networks.remove(id);
  XprsNetwork? operator [](String id) => _networks[id];

  /// What a network that takes part says of itself, else what the list says.
  XprsNetworkRules rulesOf(String id) => _networks[id]?.rules ?? xprsNetworkRules(id);

  /// What crossed, not to say it twice: `network|id` into network.
  final Map<String, int> _done = {};
  final Map<String, List<int>> _said = {};

  /// Name on a network, to where its writer is.
  final Map<String, _Back> _back = {};
  static const Duration backFor = Duration(days: 1);
  final Map<String, int> _told = {};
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
    final from = rulesOf(w.network), net = _networks[into];
    if (net == null) return 'This station has no way there';
    final to = net.rules;
    if (from.id == to.id) return 'It is there already';
    if (w.sealed || from.private) return 'A private message does not leave the network it was sealed on';
    if (w.text.trim().isEmpty) return 'There are no words in it';
    if (nowMs() - w.atMs > to.maxAge.inMilliseconds) return 'It is too old';
    if (to.licensed && (!w.proven || !from.provesWriter)) return '${from.name} does not prove who wrote it';
    if (w.simulated && to.id != kXprsNetwork && !net.simulated) return 'It was heard on a simulated radio';
    final key = '${w.network}|${w.id}|$into';
    if (_done.containsKey(key)) return 'It was said there already';
    _note(_done, key, nowMs());
    var keep = false;
    try {
      // Asked only where it decides something.
      final who = !to.licensed
          ? XprsWho.nobody
          : from.id == kXprsNetwork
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
      _note(_back, _key(to, to.namesAuthor ? as : station(), w.to),
          (network: w.network, account: w.account, room: w.room, gateway: w.gateway, id: w.id, ms: nowMs()));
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
      rulesOf(w.network).provesWriter &&
      await index.name(w.network, w.account, call);

  String _may(XprsWords w, XprsNetwork net, XprsWho who) {
    final to = net.rules;
    if (to.longest > 0 && w.text.runes.length > to.longest) {
      return '${to.name} takes ${to.longest} characters at most';
    }
    if (!to.licensed) return '';
    if (!who.known) {
      return who.claims > 0
          ? 'Put your X1 callsign in your name here, or send it to ${station()}'
          : 'Add ${w.account} to your XPRS profile, and your X1 callsign to your name here';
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
    final b = _wayBack(w.network, w.to, w.account);
    if (b == null || b.network == kXprsNetwork) return false;
    final net = _networks[b.network], to = rulesOf(b.network);
    // On licensed spectrum they speak as the person they are, like anybody who
    // writes there first: account, `X1`, issued callsign.
    if (to.licensed) {
      unawaited(_toLicensed(w, b, to));
      return true;
    }
    final why = w.simulated && b.room.isEmpty && !(net?.simulated ?? false)
            ? 'it was heard on a simulated radio'
            : b.room.isEmpty && net == null
                ? 'this station has no way there'
                : !_room(to, w.account)
                    ? 'enough was said there for this hour'
                    : '';
    var ok = false;
    if (why.isEmpty) {
      final c = XprsCrossing(w, as: w.account, to: b.account, who: XprsWho.nobody, answers: b.id);
      ok = b.room.isEmpty ? net!.say(c) : sayInRoom(c, b.room, b.gateway);
    }
    if (ok) {
      crossed++;
      // And back again: a conversation is more than one answer.
      if (b.room.isEmpty) {
        _note(_back, _key(to, to.namesAuthor ? w.account : station(), b.account),
            (network: w.network, account: w.account, room: '', gateway: '', id: w.id, ms: nowMs()));
      }
    } else {
      LogService.instance.add('router: an answer from ${w.network} to ${b.network} is not said: '
          '${why.isEmpty ? 'it could not be sent' : why}');
      _sayWhy(w, b.account, to, why.isEmpty ? 'It could not be sent' : why);
    }
    return ok;
  }

  Future<void> _toLicensed(XprsWords w, _Back b, XprsNetworkRules to) async {
    final v = XprsWords(
        network: w.network, account: w.account, to: b.account, text: w.text, id: w.id, atMs: w.atMs,
        proven: _knownThere(w.network), simulated: w.simulated, link: w.link, hz: w.hz);
    final why = await cross(v, into: to.id);
    if (why.isNotEmpty) _sayWhy(v, b.account, to, why);
  }

  /// They are waiting for somebody who will not read it: told why, once a day.
  void _sayWhy(XprsWords w, String to, XprsNetworkRules net, String why) {
    final k = '${w.network}|${w.account}|$to|$why', last = _told[k];
    if (last != null && nowMs() - last < backFor.inMilliseconds) return;
    _note(_told, k, nowMs());
    _networks[w.network]?.tell(w.account, 'Not sent to $to on ${net.name}. $why.');
  }

  /// Do boards bring words of [network] in from its own channel, with the account
  /// that wrote them?
  bool _knownThere(String network) => rulesOf(network).readsRoom && rulesOf(network).provesWriter;

  /// Somebody there sent this station a callsign and nothing else: who they are.
  Future<void> _introduced(XprsWords w, String call) async {
    final linked = await index.name(w.network, w.account, call);
    _networks[w.network]?.tell(w.account, linked
        ? 'Linked: here you are $call.'
        : '$call has not named ${w.account} yet. Add it in XPRS: Bridges, ${rulesOf(w.network).name}, My other nodes.');
  }

  /// Is [p] an answer to somebody this station spoke for? Then it is not mail for
  /// the people of this device.
  bool isAnswer(XprsPacket p) {
    if (_back.isEmpty || (p['d'] ?? '').trim().toUpperCase() != station()) return false;
    final o = XprsOrigin.of(p);
    return o.isForeign && _wayBack(o.network, station(), (p['f'] ?? '').trim().toUpperCase()) != null;
  }

  /// A packet came through the receive door, or the person here said it ([own]).
  /// Words that name or answer somebody of another network who was heard here are
  /// said to them there, as far as the rules and the owner allow. [gateway] is
  /// the bot of this station that carried them in, which knows who wrote them.
  ///
  /// Cheap for everything else: this runs for every packet.
  void overheard(XprsPacket p, {bool own = false, String gateway = ''}) {
    if (p.type != 'message' || _networks.length < 2 || p.has('n') || p.has('x')) return;
    if (p.has('edit') || p.has('remove')) return;
    final to = (p['d'] ?? '').trim().toUpperCase();
    final origin = XprsOrigin.of(p);
    final from = (p['f'] ?? '').trim().toUpperCase();
    if (from.isEmpty) return;
    if (to.isNotEmpty && gateway.isEmpty) {
      // Somebody there answers this station, which spoke for somebody else.
      if (!origin.isForeign || to != station()) return;
      final w = _wordsOf(p, origin, from), only = w.text.trim().toUpperCase();
      if (_knownThere(w.network) && XprsIndex.callsignsIn(only).firstOrNull == only) {
        unawaited(_introduced(w, only));
      } else {
        answer(w);
      }
      return;
    }
    if (gateway.isEmpty && (p['scope'] ?? '') != 'regional') return;
    if (!origin.isForeign) {
      if (own ? !xprsIsSelfGenerated(from) : !p.has('sig')) return;
      if (XprsSelf.instance.isMine(from) != own) return;
    }
    final said = origin.isForeign ? origin.network : kXprsNetwork;
    for (final n in _networks.values) {
      if (n.rules.id == said || n.rules.id == kXprsNetwork || !n.open(own: own)) continue;
      if (n.rules.readsRoom && !origin.isForeign) continue;
      final w = _wordsOf(p, origin, from, gateway: gateway);
      if (nowMs() - w.atMs > n.rules.maxAge.inMilliseconds) continue;
      final a = n.addressed(w.text, replyTo: p['r'] ?? '');
      if (a == null) continue;
      unawaited(_carry(p, w, n.rules, a, own));
      return;
    }
  }

  XprsWords _wordsOf(XprsPacket p, XprsOrigin o, String from,
          {String gateway = '', String? to, String? text, bool proven = false}) =>
      XprsWords(
          network: o.isForeign ? o.network : kXprsNetwork,
          account: from,
          to: to ?? (p['d'] ?? '').trim().toUpperCase(),
          text: text ?? p['m'] ?? '',
          id: xprsIdentifier(p),
          atMs: xprsParseTs(p['ts']) ?? 0,
          proven: proven,
          simulated: o.simulated,
          room: gateway.isEmpty ? '' : (p['d'] ?? '').trim().toUpperCase(),
          gateway: gateway,
          link: o.link,
          hz: ((double.tryParse(o.freq.replaceAll('MHz', '')) ?? 0) * 1e6).round());

  Future<void> _carry(XprsPacket p, XprsWords w, XprsNetworkRules into, ({String to, String text}) a, bool own) async {
    try {
      // On XPRS the signature says who it is; elsewhere the account does, and
      // whose it is, is asked of the index.
      final proven = into.licensed &&
          (own || w.gateway.isNotEmpty || (w.network == kXprsNetwork ? await verified(p) : _knownThere(w.network)));
      final v = _wordsOf(p, XprsOrigin.of(p), w.account, gateway: w.gateway, to: a.to, text: a.text, proven: proven);
      final why = await cross(v, into: into.id);
      if (why.isNotEmpty) _sayWhy(v, a.to, into, why);
    } catch (e) {
      LogService.instance.add('router: not carried: $e');
    }
  }

  /// Did somebody speak on [network] as [name] through this station lately?
  bool expects(String network, String name) => _wayBack(network, name, '') != null;

  /// Where everybody has a name of their own, the name says who is answered;
  /// where this station speaks for all, whom it spoke to does.
  static String _key(XprsNetworkRules net, String as, String to) =>
      net.namesAuthor ? '${net.id}|${_bare(as)}' : '${net.id}|${_bare(as)}|${_bare(to)}';

  _Back? _wayBack(String network, String name, String from) {
    final b = _back[_key(rulesOf(network), name, from)];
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
