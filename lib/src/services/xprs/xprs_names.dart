/*
 * xprs_names — Search's one question: who is there, by name?
 *
 * People, stations and groups, each known by a verified `t:identity`. The
 * table behind it is the archive's (XprsArchive.names), and what fills it is
 * not this device's ears alone: the identities its archivers hold arrive by
 * XprsCatchup's names pull (`cmd:history kind:identity`, XPRS.md 12.9.4: bulk
 * gossip is the history replay), so a group announced across the internet a
 * month ago is found by its name on a phone that never heard it.
 *
 * Asking is the caller's intent, deciding is the core's (core CLAUDE.md 3):
 * [find] with `ask` pokes the pull, which keeps its own floor, its one ask in
 * flight and every refusal; this file only bounds how often a screen can
 * poke it.
 */
library;

import 'package:reticulum/reticulum.dart';

import '../people/xprs_people.dart';
import '../reticulum/rns_service.dart';
import 'xprs_archive.dart';
import 'xprs_catchup.dart';
import 'xprs_group_act.dart' show xprsGroupNickShown;
import 'xprs_groups.dart';
import 'xprs_presence.dart';

class XprsNames {
  XprsNames._();

  /// A Search box asks on every keystroke; the archivers are asked at most
  /// this often for it (the pull's own floor still applies after that).
  static const Duration askEvery = Duration(minutes: 1);
  static int _askedAtMs = 0;

  /// Test seam.
  static int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;
  static void Function() poke = () => XprsCatchup.instance.askNames();

  /// What a callsign is, for Search's tabs: `group` (`X5`), `user` (`X1`), or
  /// `station` (anything else that can be talked to: a mast, a vehicle, a
  /// device, a bot, a licensed callsign). Null for what is none of these.
  static String? tabOf(String call) {
    if (call.startsWith('X5')) return 'group';
    final k = xprsKindOf(call);
    return switch (k) {
      XprsKind.user => 'user',
      XprsKind.station || XprsKind.device || XprsKind.bot => 'station',
      _ => null,
    };
  }

  /// Finders of other networks' chats, by network: rows shaped like ours
  /// for [query], at most [limit]. Set by a bridge when it starts.
  static final Map<String,
          List<Map<String, Object>> Function(String query, int limit)>
      foreign = {};

  /// Which conversation another network's address is a folder of (a
  /// Telegram group's topic: its group), by network; null for none. Set by a
  /// bridge when it starts.
  static final Map<String, String? Function(String call)> folderOf = {};

  /// The conversation [call] is a folder of, asked of every network's hook;
  /// '' for none.
  static String parentOf(String call) {
    for (final f in folderOf.values) {
      final up = f(call);
      if (up != null && up.isNotEmpty) return up;
    }
    return '';
  }

  /// Rows for [query] (a callsign or a name, any part, any case; empty lists
  /// the most recently announced), of [kind] (`group`, `user`, `station`, or
  /// empty for all), newest first, without [self]. Each row is
  /// `{call, nick, kind, ts}`, `ts` in epoch seconds: when that callsign last
  /// announced itself, as the archive holds it.
  static List<Map<String, Object>> find({
    String query = '',
    String kind = '',
    int limit = 60,
    String self = '',
    bool ask = false,
  }) {
    if (ask) {
      final now = nowMs();
      if (now - _askedAtMs >= askEvery.inMilliseconds) {
        _askedAtMs = now;
        poke();
      }
    }
    final n = limit.clamp(1, 200);
    final me = self.trim().toUpperCase().split('-').first;
    final out0 = <Map<String, Object>>[];
    // A person's key, typed or pasted, IS that person: their callsign is
    // arithmetic on it (3), so nothing has to have been heard. What lets
    // somebody write to a person no station here has met (12.7.1): the key
    // is learned from the query itself, and the row is theirs to tap.
    // A station's key names the station (its X3), for Backup's "add an
    // archiver" as for a person's.
    if (kind == 'station') {
      final st = _stationOfKey(query);
      if (st != null) {
        return st == me
            ? const []
            : [
                {'call': st, 'nick': '', 'kind': 'station', 'ts': nowMs() ~/ 1000},
              ];
      }
    }
    final byKey = _personOfKey(query);
    if (byKey != null) {
      if (byKey == me || (kind.isNotEmpty && kind != 'user')) return const [];
      return [
        {'call': byKey, 'nick': '', 'kind': 'user', 'ts': nowMs() ~/ 1000},
      ];
    }
    // Chats of an account on another network this device holds
    // (bridges/telegram), when the query names them.
    for (final f in foreign.values) {
      for (final r in f(query, n)) {
        if (out0.length >= n) break;
        if (kind.isNotEmpty && r['kind'] != kind) continue;
        out0.add(r);
      }
    }
    // A prefix narrows in the store; a station has none (X2, X3, X4, a
    // licence), so its page is read wider and narrowed here.
    final prefix = switch (kind) { 'group' => 'X5', 'user' => 'X1', _ => null };
    final rows = XprsArchive.instance.names(
        query: query, prefix: prefix, limit: prefix == null ? n * 3 : n + 1);
    final out = <Map<String, Object>>[...out0];
    for (final r in rows) {
      if (r.call == me) continue;
      final tab = tabOf(r.call);
      if (tab == null || (kind.isNotEmpty && tab != kind)) continue;
      out.add({
        'call': r.call,
        'nick': tab == 'group' ? xprsGroupNickShown(r.nick) : r.nick,
        'kind': tab,
        'ts': r.tsMs ~/ 1000,
      });
      if (out.length >= n) break;
    }
    // Groups by their name: a group has no key, so its identity never
    // verifies on its own and is not in the archive's name index. Its name
    // is what its chain of admins gave it (XprsGroups.nickOf, 10.1).
    final q = XprsArchive.nameKey(query);
    if (q.length >= 2 && (kind.isEmpty || kind == 'group')) {
      final listed = {for (final r in out) r['call']};
      for (final g in XprsGroups.instance.known) {
        if (out.length >= n) break;
        if (listed.contains(g) || !g.startsWith('X5')) continue;
        final nick = XprsGroups.instance.nickOf(g);
        if (!XprsArchive.nameKey('$g $nick').contains(q)) continue;
        out.add({
          'call': g,
          'nick': xprsGroupNickShown(nick),
          'kind': 'group',
          'ts': 0,
        });
      }
    }
    return out;
  }

  /// Where a key typed into Search is remembered for its callsign.
  static void Function(String call, String keyHex) learnKey =
      (call, hex) => RnsService.instance.recordCallsignPubkey(call, hex);

  /// The callsign of the person whose `npub1...` [query] is, with the key
  /// remembered for it; null when [query] is not a key.
  static String? _personOfKey(String query) {
    final q = query.trim().toLowerCase();
    if (!q.startsWith('npub1') || q.length < 60 || q.length > 70) return null;
    // A search box asks again on every keystroke and every refresh: the
    // decode, the callsign arithmetic and the remembering are done once
    // for a key, not once per ask (performance.md 8.13).
    if (q == _lastKey) return _lastCall;
    try {
      final hex = NostrCrypto.decodeNpub(q);
      if (hex.length != 64) return null;
      final call = 'X1${NostrCrypto.deriveCallsign(hex)}';
      learnKey(call, hex);
      _lastKey = q;
      _lastCall = call;
      return call;
    } catch (_) {
      return null;
    }
  }

  /// The station a key names: the `X3` (or `X2`/`X4`) already bound to it
  /// (XprsPeople, a station that took a callsign of its choice), else the
  /// one its key derives (XPRS.md 3).
  static String? _stationOfKey(String query) {
    final q = query.trim().toLowerCase();
    if (!q.startsWith('npub1') || q.length < 60 || q.length > 70) return null;
    try {
      final hex = NostrCrypto.decodeNpub(q);
      if (hex.length != 64) return null;
      final known = XprsPeople.instance
          .valuesOf(q, XprsIdType.callsign)
          .map((c) => c.trim().toUpperCase())
          .where((c) => c.startsWith('X3') || c.startsWith('X2') || c.startsWith('X4'));
      final call = known.isNotEmpty
          ? known.first
          : NostrKeyGenerator.deriveStationCallsign(q);
      learnKey(call, hex);
      return call;
    } catch (_) {
      return null;
    }
  }

  static String _lastKey = '';
  static String? _lastCall;

  static void debugReset() {
    _lastKey = '';
    _lastCall = null;
    _askedAtMs = 0;
    nowMs = () => DateTime.now().millisecondsSinceEpoch;
    poke = () => XprsCatchup.instance.askNames();
    learnKey =
        (call, hex) => RnsService.instance.recordCallsignPubkey(call, hex);
  }
}
