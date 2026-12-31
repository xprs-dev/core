/*
 * XprsGiving -- does this device give what it shares, now
 * (app docs/plan-wake-a-holder.md, section 4)?
 *
 *   on power, on Wi-Fi or a cable        always, no question
 *   any other way of being connected     as its owner set it: always, never,
 *                                        or ask me
 *
 * "Ask me" is one question for one person and one torrent. A yes holds until
 * that download is over (nothing given and nothing asked for a day), over
 * interruptions and restarts; a no holds for a day. While nobody answers,
 * nothing is given; on power and Wi-Fi it is given without the answer.
 *
 * And while a transfer is on its way this device does not go to sleep over it
 * and keeps a hub.
 *
 * The host shows [asks] and says what the owner answered; what a torrent is
 * called and which files are of it, the collections say ([about]).
 */
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:reticulum/reticulum.dart' show NetKind, NostrCrypto;

import '../../platform/core_host.dart';
import '../log_service.dart';
import '../power_state.dart';
import '../preferences_service.dart';
import 'capacity_governor.dart';

enum GiveRule { always, never, ask }

/// How this device is powered and connected, where its owner has a say.
enum GiveWhen { batteryWifi, batteryCellular, powerCellular }

/// One question for the owner.
class GiveAsk {
  GiveAsk(this.who, this.what, this.name, this.bytes, this.when);

  /// The callsign that asked, the torrent (or the hash of a loose file), what
  /// it is called and how large it is (0: not known).
  final String who, what, name;
  final int bytes;
  final GiveWhen when;
  final List<void Function(bool yes)> _tell = [];
  String get key => XprsGiving.keyOf(who, what);
}

class XprsGiving {
  XprsGiving._();
  static final XprsGiving instance = XprsGiving._();
  @visibleForTesting
  static XprsGiving debugFresh() => XprsGiving._();

  static String _bare(String c) => NostrCrypto.bareCallsign(c).trim().toUpperCase();
  static String keyOf(String who, String what) => '${_bare(who)}|$what';

  static const Map<GiveWhen, GiveRule> starts = {
    GiveWhen.batteryWifi: GiveRule.always,
    GiveWhen.batteryCellular: GiveRule.ask,
    GiveWhen.powerCellular: GiveRule.ask,
  };

  static const Duration grantIdle = Duration(days: 1), refusedFor = Duration(days: 1);

  /// How long after the last byte, and after a yes nobody came for, this device
  /// stays awake for a transfer.
  static Duration awakeAfter = const Duration(minutes: 2);
  static const int asksMost = 16;

  /// A file of no torrent up to this size is given without a question, for
  /// [looseFor]; the device is awake for it [awakeShort] and not longer.
  static const int looseMost = 1 << 20;
  static const Duration looseFor = Duration(minutes: 10);
  static Duration awakeShort = const Duration(seconds: 20);
  final Map<String, int> _loose = {};

  // Seams for a test.
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;
  bool Function() powered = () => PowerState.instance.isPowered;
  NetKind Function() net = () => CapacityGovernor.instance.netKind.value;
  PreferencesService? Function() prefs = () => PreferencesService.instanceSync;
  void Function(bool on) awake = (on) => on
      ? PowerState.instance.holdActive('giving')
      : PowerState.instance.releaseActive('giving');

  /// What the file with this hash belongs to; null for a loose one.
  ({String what, String name, int bytes})? Function(String shaHex)? about;

  /// Where the owner has a say; null: on power and not on mobile data.
  static GiveWhen? whenOf(NetKind net, bool powered) => net == NetKind.cellular
      ? (powered ? GiveWhen.powerCellular : GiveWhen.batteryCellular)
      : (powered ? null : GiveWhen.batteryWifi);

  GiveRule ruleOf(GiveWhen? w) {
    if (w == null) return GiveRule.always;
    final said = prefs()?.fileGive(w.name) ?? '';
    for (final r in GiveRule.values) {
      if (r.name == said) return r;
    }
    return starts[w]!;
  }

  GiveRule get rule => ruleOf(whenOf(net(), powered()));

  void setRule(GiveWhen w, GiveRule r) {
    prefs()?.setFileGive(w.name, r.name);
    changed();
    unawaited(CapacityGovernor.instance.evaluate());
  }

  // ── What was answered ───────────────────────────────────────────────────

  Map<String, int>? _yes, _no; // key -> when last of use; until when

  /// Whoever came while the rule was "always". The owner said nothing about
  /// them: on mobile data they are asked about like anybody.
  final Map<String, int> _always = {};

  void _used(Map<String, int> m, String key) {
    final now = m[key] = nowMs();
    if (identical(m, _always)) {
      if (m.length > 256) m.remove(m.keys.first);
    } else if (now - _savedMs > 600000) {
      _save();
    }
  }

  /// Who may have something now, by [keyOf]: when it was last of use.
  Map<String, int> get _now {
    _load();
    return rule == GiveRule.always ? {..._always, ..._yes!} : rule == GiveRule.ask ? _yes! : const {};
  }
  int _savedMs = 0;

  void _load() {
    if (_yes != null) return;
    _yes = {};
    _no = {};
    try {
      final j = jsonDecode(prefs()?.fileGiveAnswers ?? '');
      if (j is Map) {
        (j['yes'] as Map?)?.forEach((k, v) => _yes!['$k'] = (v as num).toInt());
        (j['no'] as Map?)?.forEach((k, v) => _no!['$k'] = (v as num).toInt());
      }
    } catch (_) {/* none kept */}
  }

  void _save() {
    _savedMs = nowMs();
    prefs()?.fileGiveAnswers = jsonEncode({'yes': _yes, 'no': _no});
  }

  bool _granted(String key) {
    _load();
    final at = _yes![key];
    if (at == null) return false;
    if (nowMs() - at <= grantIdle.inMilliseconds) return true;
    _yes!.remove(key);
    return false;
  }

  bool _refused(String key) {
    _load();
    final until = _no![key];
    if (until == null) return false;
    if (nowMs() < until) return true;
    _no!.remove(key);
    return false;
  }

  // ── Asking ──────────────────────────────────────────────────────────────

  final Map<String, GiveAsk> _asks = {};
  final StreamController<List<GiveAsk>> _changes = StreamController.broadcast();
  bool _watching = false;

  List<GiveAsk> get asks => List.unmodifiable(_asks.values);

  /// The questions changed: a new one, an answered one, one that is not a
  /// question any more.
  Stream<List<GiveAsk>> get changes => _changes.stream;

  /// Somebody far away, [who], asks for the file [shaHex]. True: it is given;
  /// false: not; null: the owner is asked, and [later] hears the answer. [late]:
  /// it was asked a while ago and came only now, so it is no question any more.
  /// [of]: the torrent itself is asked for, whose name this is.
  bool? wants(String who, String shaHex,
      {required String name,
      required int bytes,
      String? of,
      bool late = false,
      void Function(bool yes)? later}) {
    final a = of == null ? about?.call(shaHex) : (what: of, name: name, bytes: bytes);
    final what = a?.what ?? shaHex.toLowerCase();
    final key = keyOf(who, what);
    final when = whenOf(net(), powered());
    // What stations hand each other (a directory, a list of keys) and the
    // picture of a message are no download: nobody is asked about them.
    if (when != null && a == null && bytes <= looseMost) {
      _loose[what] = nowMs();
      if (_loose.length > 256) _loose.remove(_loose.keys.first);
      coming(short: true);
      return true;
    }
    final r = ruleOf(when);
    if (r == GiveRule.always || (r == GiveRule.ask && _granted(key))) {
      if (when != null) {
        // The last ones were told yes and nobody came for a byte.
        if (tired) return false;
        _vain++;
        _vainMs = nowMs();
      }
      if (when != null) _used(r == GiveRule.always ? _always : _yes!, key);
      coming(now: true);
      return true;
    }
    if (r == GiveRule.never || _refused(key) || late) return false;
    final had = _asks[key];
    if (had == null) {
      if (_asks.length >= asksMost) return false;
      _asks[key] = GiveAsk(_bare(who), what, a?.name ?? name, a?.bytes ?? bytes, when!);
      LogService.instance.add('giving: the owner is asked about ${a?.name ?? name} for ${_bare(who)}');
      _watch();
      _changes.add(asks);
    }
    if (later != null) {
      final t = _asks[key]!._tell;
      if (t.length < 8) t.add(later);
    }
    return null;
  }

  /// The owner answered the question [key] ([GiveAsk.key]).
  void answer(String key, {required bool yes}) {
    final a = _asks.remove(key);
    if (a == null) return;
    _load();
    if (yes) {
      _no!.remove(key);
      _yes![key] = nowMs();
      coming(now: true);
    } else {
      _yes!.remove(key);
      _no![key] = nowMs() + refusedFor.inMilliseconds;
    }
    _save();
    _tell(a, yes);
    _changes.add(asks);
  }

  void _tell(GiveAsk a, bool yes) {
    LogService.instance.add('giving: ${a.name} to ${a.who}: ${yes ? 'yes' : 'no'}');
    for (final t in a._tell) {
      t(yes);
    }
  }

  /// Power, the network or the setting changed: a question that is none any
  /// more is answered by the rule.
  void changed() {
    final r = rule;
    if (r == GiveRule.ask || _asks.isEmpty) return;
    final all = _asks.values.toList();
    _asks.clear();
    if (r == GiveRule.always) coming(now: true);
    for (final a in all) {
      _tell(a, r == GiveRule.always);
    }
    _changes.add(asks);
  }

  void _watch() {
    if (_watching) return;
    _watching = true;
    PowerState.instance.powered.addListener(changed);
    CapacityGovernor.instance.netKind.addListener(changed);
  }

  // ── What leaves ─────────────────────────────────────────────────────────

  /// Bytes given beside the files of a torrent somebody was let have: the piece
  /// lists, which only the torrent's catalog can name. Bounded.
  static const int besideMost = 32 << 20;
  int _beside = 0;

  /// May [bytes] of the file [shaHex] leave over a link? Null: what the limits
  /// of the device say. A link does not say who opened it, so what one person
  /// was let have is open to whoever knows the hash while that lasts.
  bool? mayLeave(String shaHex, int bytes) {
    final when = whenOf(net(), powered());
    if (when == null) return null;
    final now = nowMs();
    final asked = _loose[shaHex.toLowerCase()];
    if (asked != null && now - asked <= looseFor.inMilliseconds) return true;
    final may = _now;
    if (may.isEmpty) return null;
    bool live(int at) => now - at <= grantIdle.inMilliseconds;
    final what = about?.call(shaHex)?.what ?? shaHex.toLowerCase();
    if (may.entries.any((e) => live(e.value) && e.key.endsWith('|$what'))) return true;
    if (what.length == 64 && may.values.any(live) && _beside + bytes <= besideMost) {
      _beside += bytes;
      return true;
    }
    return null;
  }

  /// How many were told yes in a row without a byte leaving. Each of them keeps
  /// the device awake for a while, so asking and not coming would keep it awake
  /// for ever: after [vainMost] it rests for [vainRest].
  static const int vainMost = 6;
  static const Duration vainRest = Duration(minutes: 30);
  int _vain = 0, _vainMs = 0;
  bool get tired =>
      _vain >= vainMost && nowMs() - _vainMs < vainRest.inMilliseconds;

  /// Bytes of [shaHex] left.
  void left(String shaHex) {
    _vain = 0;
    if (whenOf(net(), powered()) == null) return;
    if (_loose.containsKey(shaHex.toLowerCase())) return;
    coming();
    _load();
    // Of use still, written down now and then.
    final what = about?.call(shaHex)?.what ?? shaHex.toLowerCase();
    for (final m in [_yes!, _always]) {
      for (final k in m.keys.toList()) {
        if (k.endsWith('|$what')) _used(m, k);
      }
    }
  }

  Timer? _quiet;
  int _untilMs = 0, _hubMs = 0;

  bool get isAwake => _quiet != null;

  /// Links to this device are answered for that long (Reticulum's file node
  /// answers nobody it does not expect while on battery).
  void Function(Duration within)? onComing;

  /// A transfer is about to begin or goes on. One deadline, moved along by what
  /// happens (performance.md 8.31), and a hub for as long. [short]: one small
  /// file, over in a moment. [now]: somebody was just told to come, so the hub
  /// is asked for whatever was asked before: it may have gone since.
  void coming({bool short = false, bool now = false}) {
    if (whenOf(net(), powered()) == null) return;
    final at = nowMs(), stay = short ? awakeShort : awakeAfter;
    _untilMs = max(_untilMs, at + stay.inMilliseconds);
    if (short) {
      unawaited(CoreHost.requestHub('giving a small file', const Duration(minutes: 1)));
      onComing?.call(const Duration(minutes: 1));
    } else if (now || at - _hubMs > 300000) {
      _hubMs = at;
      unawaited(CoreHost.requestHub('giving', const Duration(minutes: 15)));
      onComing?.call(const Duration(minutes: 15));
    }
    if (_quiet != null) return;
    awake(true);
    _quiet = Timer(stay, _look);
  }

  void _look() {
    final left = _untilMs - nowMs();
    if (left > 0) {
      _quiet = Timer(Duration(milliseconds: left), _look);
      return;
    }
    _quiet = null;
    _hubMs = 0;
    awake(false);
  }

  Map<String, Object?> get json {
    _load();
    return {
      'now': rule.name,
      for (final w in GiveWhen.values) w.name: ruleOf(w).name,
      'awake': isAwake,
      'let': _yes!.keys.toList(),
      'refused': _no!.keys.toList(),
      'asks': [
        for (final a in asks)
          {'key': a.key, 'who': a.who, 'what': a.what, 'name': a.name, 'bytes': a.bytes, 'when': a.when.name}
      ],
    };
  }

  @visibleForTesting
  void debugStop() {
    _quiet?.cancel();
    _quiet = null;
  }
}
