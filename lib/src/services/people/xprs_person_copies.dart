/*
 * XprsPersonCopies -- what a person says at THIS station goes to the archives
 * that person chose (XPRS.md 12.3, 12.8.3, 9.12).
 *
 * An `X1` is an identity: it signs, and it names in its `t:mailbox hold:` the
 * archives (`X3`) that keep its words and its mail. The sending is done by a
 * station. When the person writes on their own device, that device hands the
 * copies over (XprsPublisher.depositArchivers, XprsMailbox). Somebody who is
 * logged in on this station, in the terminal or on its page, has no device in
 * the loop, so this station owes the copies: it aired their words and kept
 * them itself, and the archives they had chosen never heard of it
 * (2026-12-26).
 *
 *   to everybody, or to a group      every archive the author declared
 *   to one person, to an address     the same, and the first archive the
 *                                    recipient declared that takes it
 *
 * Every archive, not one: a station on the internet has the reach, and the
 * person must find what they did wherever they look next. Never what its scope
 * keeps off the internet (9.11). A copy whose archive is away waits on disk
 * and goes when a way to it is there ([flush], called by what brings one).
 */
import 'dart:async';
import 'dart:convert';

import '../../platform/key_value_store.dart';
import '../log_service.dart';
import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart';
import '../xprs/xprs_primary.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_vocab.dart';
import '../../profile/device_identity.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

class XprsPersonCopies {
  XprsPersonCopies({
    Future<bool> Function(String archive, String wire)? hand,
    List<String> Function(String call)? holdersOf,
    Future<void> Function(String call)? askWhere,
    bool Function(String call)? isHere,
    KeyValueStore? Function()? store,
    int Function()? nowMs,
  })  : hand = hand ?? _hand,
        holdersOf = holdersOf ?? ((c) => XprsArchive.instance.holdersFor(c)),
        askWhere = askWhere ??
            ((c) => XprsFetch.instance.requestMailbox(c,
                reason: 'to leave a copy', first: const [kXprsPrimaryCallsign])),
        isHere = isHere ?? _thisStation,
        store = store ?? (() => PreferencesService.instanceSync?.store),
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final XprsPersonCopies instance = XprsPersonCopies();

  /// One wire to one archive: true when a lane took it.
  final Future<bool> Function(String archive, String wire) hand;

  /// The archives a callsign declared, best first.
  final List<String> Function(String call) holdersOf;

  /// Ask the archives where [call] keeps their mail; done when they answered.
  final Future<void> Function(String call) askWhere;
  final bool Function(String call) isHere;
  final KeyValueStore? Function() store;
  final int Function() nowMs;

  static const String _key = 'people.copies.waiting';

  /// Copies kept for archives that are away: the oldest go first, and none is
  /// kept longer than this.
  static const int waitingMax = 1000;
  static const Duration waitingMaxAge = Duration(days: 14);

  int handed = 0, kept = 0;

  /// A route to an archive can be gone for a moment, and somebody waits for it:
  /// it is asked for, and the copy handed over when the answer is here.
  static Future<bool> _hand(String a, String w) async {
    if (await XprsPublisher.instance.handTo(a, w)) return true;
    await RnsService.instance.reachStation(a).timeout(const Duration(seconds: 15),
        onTimeout: () => null);
    return XprsPublisher.instance.handTo(a, w);
  }

  static bool _thisStation(String c) {
    final b = _base(c);
    return b == _base(XprsArchive.instance.archiverName) ||
        (DeviceIdentity.instance.ready && DeviceIdentity.instance.isDevice(b));
  }

  static String _base(String c) => c.contains('@')
      ? c.trim()
      : NostrCrypto.bareCallsign(c).trim().toUpperCase();

  /// The archives [call] declared, without this one.
  List<String> archivesOf(String call) => {
        for (final h in holdersOf(call))
          if (_base(h) case final c when c.isNotEmpty && !isHere(c)) c
      }.toList();

  /// [wires] (one packet, or the parts of one), signed by a person and taken
  /// at this station's visitor door. Done when every copy was handed over or
  /// is waiting.
  Future<void> said(List<String> wires) async {
    final first = wires.isEmpty ? null : XprsPacket.parse(wires.first);
    if (first == null) return;
    final from = _base(first['f'] ?? '');
    if (xprsKindOf(from) != XprsKind.user && holdersOf(from).isEmpty) return;
    // Over Reticulum, the internet: only what its scope lets onto it (9.11).
    if (!xprsReachAdmits(xprsScopeReach(first), XprsReach.global)) return;

    if (holdersOf(from).isEmpty) await askWhere(from);
    final mine = archivesOf(from);
    for (final a in mine) {
      await _leave(a, wires);
    }
    // Who they are, and where their mail goes, is looked up at hub1 (6.4.2).
    if ((first.type == 'identity' || first.type == 'mailbox') &&
        !isHere(kXprsPrimaryCallsign) &&
        !mine.contains(kXprsPrimaryCallsign)) {
      await _leave(kXprsPrimaryCallsign, wires);
    }
    // An address is its gateway's, which the packet names in `relay:`.
    final to = _base(first['d'] ?? '');
    if (to.contains('@')) {
      final gateway = _base((first['relay'] ?? '').split(',').first);
      if (gateway.isNotEmpty && !isHere(gateway) && !mine.contains(gateway)) {
        await _leave(gateway, wires);
      }
      return;
    }
    if (to.isEmpty || !xprsAddressesStation(to)) return;
    if (holdersOf(to).isEmpty) await askWhere(to);
    final theirs = archivesOf(to);
    // One of the recipient's is enough: it hands it to the others (12.9.9).
    if (theirs.isEmpty || holdersOf(to).any(isHere) || theirs.any(mine.contains)) return;
    for (final a in theirs) {
      if (await _all(a, wires)) return;
    }
    _keep(theirs.first, wires);
  }

  Future<void> _leave(String a, List<String> wires) async {
    if (!await _all(a, wires)) _keep(a, wires);
  }

  Future<bool> _all(String a, List<String> wires) async {
    for (final w in wires) {
      try {
        if (!await hand(a, w)) return false;
      } catch (e) {
        LogService.instance.add('copies: $a: ${e.runtimeType}');
        return false;
      }
    }
    handed += wires.length;
    return true;
  }

  // ---- copies that wait ----

  List<List<Object?>>? _waiting;

  List<List<Object?>> get _w {
    final have = _waiting;
    if (have != null) return have;
    final out = <List<Object?>>[];
    try {
      for (final e in jsonDecode(store()?.getString(_key) ?? '[]') as List) {
        if (e is List && e.length == 3) out.add(e.cast<Object?>());
      }
    } catch (_) {}
    return _waiting = out;
  }

  int get waiting => _w.length;

  void _keep(String a, List<String> wires) {
    for (final w in wires) {
      final id = xprsIdentifier(XprsPacket.parse(w)!);
      // The parts of one message share what an identifier is made of less
      // often than not, so the wire itself decides.
      if (_w.any((e) => e[0] == a && e[1] == w)) continue;
      _w.add([a, w, nowMs()]);
      kept++;
      LogService.instance.add('copies: $id waits for $a');
    }
    while (_w.length > waitingMax) {
      _w.removeAt(0);
    }
    _save();
  }

  void _save() {
    final kv = store();
    if (kv == null) return;
    unawaited(_w.isEmpty ? kv.remove(_key) : kv.setString(_key, jsonEncode(_w)));
  }

  Future<void>? _flushing;

  /// A way to an archive may be there: what waits is handed over. Called by
  /// the events that bring one (a socket, an uplink) and by the minute sweep;
  /// nothing is done when nothing waits.
  Future<void> flush() {
    if (_w.isEmpty) return Future.value();
    return _flushing ??= _flush().whenComplete(() {
      _flushing = null;
    });
  }

  Future<void> _flush() async {
    final away = <String>{};
    var n = 0;
    for (final e in List.of(_w)) {
      final a = '${e[0]}';
      final old = nowMs() - ((e[2] as num?)?.toInt() ?? 0) > waitingMaxAge.inMilliseconds;
      if (!old) {
        if (away.contains(a)) continue;
        if (!await _all(a, ['${e[1]}'])) {
          away.add(a);
          continue;
        }
        n++;
      }
      _w.remove(e);
    }
    _save();
    if (n > 0) LogService.instance.add('copies: $n left with the archives of their people');
  }
}
