/*
 * XprsKnock -- a request reaches a device that is asleep
 * (app docs/plan-wake-a-holder.md).
 *
 * A phone on battery holds no hub, so nobody can open a link to it. What it
 * does hold is one idle socket to its archives (xprs_line_io.dart), and data
 * on that socket wakes it. So whoever wants a file asks for it with an
 * ordinary signed `cmd:file`, and leaves the ask with the archives of the
 * holder as well. Three stations, three parts, all here:
 *
 *   the asker    [ask]: the ask, to the holder and to its archives, and what
 *                the holder answers;
 *   the archive  [pass]: an ask for a station on its socket goes down that
 *                socket at once, whoever asks, within limits; the answer goes
 *                back to the asker. It never carries a byte of the file;
 *   the holder   [backBy]: the answer leaves on the socket the ask came by,
 *                because a phone on battery has no other way to a stranger.
 *
 * Nothing is kept on disk: an ask is worth something for minutes.
 */
import 'dart:async';

import 'package:meta/meta.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../profile/device_identity.dart';
import '../log_service.dart';
import 'xprs_archive.dart';
import 'xprs_fetch.dart';
import 'xprs_id.dart';
import 'xprs_ingest.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_self.dart';
import 'xprs_sig.dart';
import 'xprs_tcp.dart' show XprsLinePeers;
import 'xprs_vocab.dart';

/// What a holder said to a knock. gives: it comes up and the links may be
/// opened. asking: its owner is asked, and a [gives] or [refuses] may follow.
/// silent: nothing came back in time.
enum KnockAnswer { gives, asking, refuses, busy, hasNot, silent }

class XprsKnock {
  XprsKnock._();
  static final XprsKnock instance = XprsKnock._();
  @visibleForTesting
  static XprsKnock debugFresh() => XprsKnock._();

  static String _bare(String? c) =>
      NostrCrypto.bareCallsign(c ?? '').trim().toUpperCase();

  // Seams for a test, each the core's own.
  int Function() nowMs = _clock;
  static int _clock() => DateTime.now().millisecondsSinceEpoch;
  bool Function(String call) isMine = _mine;
  static bool _mine(String c) =>
      XprsSelf.instance.isMine(c) || DeviceIdentity.instance.isDevice(c);
  bool Function(String call) onSocket = XprsLinePeers.instance.isConnected;
  bool Function(String call, String wire) downSocket = XprsLinePeers.instance.sendTo;
  List<String> Function(String call) archivesOf = XprsArchive.instance.holdersFor;
  Future<bool> Function(String call, String wire) hand =
      (c, w) => XprsPublisher.instance.handToOrHold(c, w);
  String Function(String wire) relayed =
      (w) => XprsPublisher.instance.relayedBy(w);
  bool Function(XprsPacket p) forged = _forged;
  static bool _forged(XprsPacket p) =>
      xprsVerify(p, XprsArchive.instance.keyResolver?.call(_bare(p['f']))) ==
      XprsSigState.forged;

  /// The signed key binding of [call] as this station holds it, so the holder
  /// can check who asks.
  String? Function(String call) bindingOf = _binding;
  static String? _binding(String call) {
    final a = XprsArchive.instance;
    if (!a.ready) return null;
    final r = a.query(from: call, types: const ['identity'], limit: 4);
    for (final x in r) {
      final w = x['wire'] as String? ?? '';
      if (XprsPacket.parse(w)?.has('k') ?? false) return w;
    }
    return null;
  }

  // ── The archive in the middle ───────────────────────────────────────────

  /// An ask older than this is worth nobody's radio.
  static const Duration fresh = Duration(minutes: 15);

  /// One person may knock at one device this often an hour, all of them
  /// together this often. A knock is one per torrent, not per file.
  static int perAsker = 20, perHolder = 60;

  /// Asks kept for a device whose socket is down just now, each and in all.
  static const int keptEach = 8, keptMost = 256;

  static const int _remembered = 1024;

  /// Asks passed on or kept, by identifier: who asked whom, and when.
  final Map<String, ({String asker, String holder, int at})> _passed = {};
  final Map<String, List<({String id, String asker, String wire, int at})>> _kept = {};
  final Map<String, List<int>> _knocks = {};
  int _keptCount = 0;

  int passed = 0, kept = 0, limited = 0, answersBack = 0;

  Map<String, Object?> get json => {
        'passed': passed,
        'kept': kept,
        'waiting': _keptCount,
        'limited': limited,
        'answersBack': answersBack,
        'asked': _asks.length,
      };

  /// [p] arrived at this station from [label]. True when it was an ask for
  /// somebody else, or the answer to one, and went on from here.
  bool arrived(XprsPacket p, String label) {
    if (p.type == 'command') {
      if (!isAsk(p) || !p.has('sig')) return false;
      final to = _bare(p['d']);
      if (to.isEmpty) return false;
      if (isMine(to)) {
        _cameBy(p, label);
        return false;
      }
      return _pass(p, to);
    }
    if (p.type == 'result') return _passBack(p);
    return false;
  }

  /// What wakes a device: an ask for a file, or for the list of a torrent.
  static bool isAsk(XprsPacket p) =>
      p['cmd'] == 'file' ||
      (p['cmd'] == 'history' && (p['only'] ?? '').startsWith('X6'));

  bool _allowed(String key, int most, int now) {
    final l = _knocks.putIfAbsent(key, () => [])
      ..removeWhere((t) => now - t > 3600000);
    if (l.length >= most) return false;
    l.add(now);
    while (_knocks.length > _remembered) {
      _knocks.remove(_knocks.keys.first);
    }
    return true;
  }

  bool _pass(XprsPacket p, String to) {
    final now = nowMs();
    final ts = xprsParseTs(p['ts']);
    if (ts == null || (now - ts).abs() > fresh.inMilliseconds) return false;
    final from = _bare(p['f']);
    if (from.isEmpty || from == to) return false;
    final id = xprsIdentifier(p);
    if (_passed.containsKey(id)) return true;
    final here = onSocket(to);
    // Not here now: kept for it only when it named this station as its archive.
    if (!here && !archivesOf(to).any((a) => isMine(_bare(a)))) return false;
    if (forged(p)) return false;
    if (!_allowed('$from>$to', perAsker, now) || !_allowed(to, perHolder, now)) {
      limited++;
      return true;
    }
    _passed[id] = (asker: from, holder: to, at: now);
    while (_passed.length > _remembered) {
      _passed.remove(_passed.keys.first);
    }
    final wire = p.encode();
    if (here && _down(from, to, wire)) return true;
    final l = _kept.putIfAbsent(to, () => []);
    l.add((id: id, asker: from, wire: wire, at: now));
    _keptCount++;
    kept++;
    if (l.length > keptEach) {
      l.removeAt(0);
      _keptCount--;
    }
    while (_keptCount > keptMost) {
      _keptCount -= _kept.remove(_kept.keys.first)?.length ?? 0;
    }
    return true;
  }

  bool _down(String asker, String to, String wire) {
    // Who asks comes first: a phone asleep has no other way to its key.
    final who = bindingOf(asker);
    if (who != null) downSocket(to, relayed(who));
    if (!downSocket(to, relayed(wire))) return false;
    passed++;
    LogService.instance.add('XPRS: a request of $asker passed on to $to');
    return true;
  }

  /// [call] is on a socket with this station now: what was kept for it goes.
  void onPeer(String call) {
    final l = _kept.remove(_bare(call));
    if (l == null) return;
    _keptCount -= l.length;
    final now = nowMs();
    for (final k in l) {
      if (now - k.at <= fresh.inMilliseconds) _down(k.asker, _bare(call), k.wire);
    }
  }

  bool _passBack(XprsPacket p) {
    final a = _passed[p['r'] ?? ''];
    if (a == null || _bare(p['f']) != a.holder || _bare(p['d']) != a.asker) return false;
    answersBack++;
    unawaited(hand(a.asker, relayed(p.encode())).then((ok) {
      if (!ok) {
        LogService.instance.add('XPRS: the answer of ${a.holder} did not reach ${a.asker}');
      }
    }, onError: (_) {}));
    return true;
  }

  // ── The holder ──────────────────────────────────────────────────────────

  /// Asks that came down the socket to an archive, by identifier: the archive.
  final Map<String, String> _back = {};

  void _cameBy(XprsPacket p, String label) {
    if (!label.startsWith('line:') || (p['via'] ?? '').isEmpty) return;
    _back[xprsIdentifier(p)] = label.substring(5);
    while (_back.length > 256) {
      _back.remove(_back.keys.first);
    }
  }

  /// The archive whose socket the ask came by that [p] answers, or null.
  String? backBy(XprsPacket? p) =>
      p == null || p.type != 'result' ? null : _back[p['r'] ?? ''];

  // ── The asker ───────────────────────────────────────────────────────────

  /// How long the first answer may take: the socket is there or it is not.
  static Duration within = const Duration(seconds: 25);

  /// At how many archives of a holder one ask is left.
  static const int archivesMost = 3;

  final Map<String, ({String holder, void Function(KnockAnswer) said, int at})> _asks = {};
  bool _listening = false;

  // Seams for a test.
  Future<String> Function(String wire) sign =
      (w) async => XprsPublisher.instance.signedAsk(w);
  Future<void> Function(String wire) direct =
      (w) => XprsPublisher.instance.publishWire(w);
  String? Function(String self) ownBinding =
      (c) => XprsPublisher.instance.bindingWireOf(c);
  Future<void> Function(String holder, String namedBy) learnArchives = _learn;
  static Future<void> _learn(String holder, String namedBy) =>
      XprsFetch.instance.requestMailbox(holder,
          reason: 'a request for it', first: [if (namedBy.isNotEmpty) namedBy]);

  /// Asks [holder] for the file [ref], or for the list of torrent [x6], as
  /// [self], over every way that leads to it. The first answer completes; what is said after an [KnockAnswer.asking]
  /// is told to [later].
  Future<KnockAnswer> ask(String holder,
      {required String self,
      String ref = '',
      String x6 = '',
      String namedBy = '',
      void Function(KnockAnswer a)? later}) async {
    if (!_listening) {
      _listening = true;
      XprsIngest.resultListeners.add(answered);
    }
    final to = _bare(holder), me = _bare(self);
    if (to.isEmpty || me.isEmpty || to == me) return KnockAnswer.silent;
    final p = XprsPacket.of({
      't': 'command', 'f': me, 'd': to, 'ts': xprsNowTs(),
      'cmd': x6.isEmpty ? 'file' : 'history',
      'only': x6.isEmpty ? null : x6,
      'file': ref.isEmpty ? null : ref,
    });
    final id = xprsIdentifier(p);
    final first = Completer<KnockAnswer>();
    final now = nowMs();
    _asks.removeWhere((_, a) => now - a.at > 3600000);
    _asks[id] = (
      holder: to,
      at: now,
      said: (a) {
        if (a != KnockAnswer.asking) _asks.remove(id);
        first.isCompleted ? later?.call(a) : first.complete(a);
      }
    );
    final wire = await sign(p.encode());
    await direct(wire);
    unawaited(leave(to, wire, namedBy: namedBy, stop: () => first.isCompleted));
    final a = await first.future.timeout(within, onTimeout: () => KnockAnswer.silent);
    if (a == KnockAnswer.silent && !first.isCompleted) first.complete(a); // later is told
    LogService.instance.add('XPRS: asked $to for ${x6.isEmpty ? ref.substring(0, ref.length.clamp(0, 8)) : x6}: ${a.name}');
    return a;
  }

  /// [archivesOf], where nobody waits for it on this thread: looked up here for
  /// each ask, with a binding signed for each archive, it held the thread that
  /// draws for 100 ms (TANK2, app performance.md 8.69).
  Future<List<String>> _archivesLater(String call) async =>
      archivesOf == XprsArchive.instance.holdersFor
          ? await XprsArchive.instance.holdersForLater(call)
          : archivesOf(call);

  /// Leaves the signed ask [wire] for [holder] with its archives: those it
  /// declared, and the one that named it. How many took it.
  Future<int> leave(String holder, String wire,
      {String namedBy = '', bool Function()? stop}) async {
    final to = _bare(holder);
    final p = XprsPacket.parse(wire);
    if (p == null || to.isEmpty) return 0;
    final given = <String>{};
    List<String>? binding; // signed once for all of them, on the crypto thread
    var n = 0;
    Future<void> give(Iterable<String> archives) async {
      for (final x in archives) {
        final a = _bare(x);
        if (a.isEmpty || a == to || given.length >= archivesMost || !given.add(a)) continue;
        if (stop?.call() ?? false) return;
        // This station is the archive itself.
        if (isMine(a)) {
          if (_pass(p, to)) n++;
          continue;
        }
        binding ??= await xprsComposeAway(() => [ownBinding(_bare(p['f']))]);
        for (final who in binding!) {
          await hand(a, who);
        }
        if (await hand(a, wire)) n++;
      }
    }

    final named = await _archivesLater(to);
    await give([...named, namedBy]);
    if (named.isEmpty && !(stop?.call() ?? false)) {
      await learnArchives(to, namedBy);
      await give(await _archivesLater(to));
    }
    return n;
  }

  /// A `t:result` was heard.
  void answered(XprsPacket p) {
    final a = _asks[p['r'] ?? ''];
    if (a == null || _bare(p['f']) != a.holder || forged(p)) return;
    final said = answerOf(p);
    if (said != null) a.said(said);
  }

  /// What a holder says while its owner is asked: the code for "later" of
  /// XPRS.md 11.1, with these words for whoever reads it.
  static const String askingWords = 'asking the owner';

  static KnockAnswer? answerOf(XprsPacket p) => switch (p['code']) {
        '200' || '202' => KnockAnswer.gives,
        '403' => KnockAnswer.refuses,
        '404' => KnockAnswer.hasNot,
        '429' => p['m'] == askingWords ? KnockAnswer.asking : KnockAnswer.busy,
        _ => null,
      };
}
