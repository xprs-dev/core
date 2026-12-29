/*
 * XprsHosting -- following is hosting (XPRS.md 12.9.2, 16.2;
 * app/docs/plan-three-archives.md 9).
 *
 * Whoever follows a callsign keeps what it publishes and serves it to others,
 * and the archives of that callsign list the device as one of the places to
 * get it. The three archives are the promise that something is found; the
 * followers are what keeps it alive when they are gone.
 *
 *   the device   serves what it keeps of the callsigns it follows, and tells
 *                their archives so: a directory (12.9) with a line per callsign,
 *                named by a signed `t:service serve:files`. Said again once a
 *                day, and a moment after a follow changed
 *   the archive  reads that directory and notes the device for the callsigns it
 *                answers for, no others. A line not said again for a week is
 *                gone, one that a newer directory leaves out at once. Another
 *                archive for everybody says it over a direct link instead: its
 *                `t:service` is its card, and a second one would hide it
 *
 * Followed privately, a callsign is kept for the owner of the device alone: it
 * is served to nobody, listed nowhere, and that it is so stays on the device.
 *
 * Nothing here decides over mail: what is addressed to somebody is not
 * published. Collections (`X6`) say who holds them by their own record.
 */
library;

import 'dart:async';
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import 'xprs_directory.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

class XprsHosting {
  XprsHosting({int Function()? nowMs})
      : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  static XprsHosting instance = XprsHosting();

  int Function() nowMs;

  // ── what this device hosts ─────────────────────────────────────────────

  /// The callsigns followed here: people, stations, devices, bots, groups.
  Iterable<String> Function()? followed;

  /// The ones followed privately, kept between starts by the host.
  Set<String> _private = {};
  void Function(Set<String> calls)? savePrivate;

  /// May this device give others what it keeps now (its owner's switch, and
  /// not over mobile data)?
  bool Function()? gives;

  static String base(String c) => NostrCrypto.bareCallsign(c).trim().toUpperCase();

  void setPrivates(Iterable<String> calls) =>
      _private = {for (final c in calls) if (base(c) case final b when b.isNotEmpty) b};

  bool isPrivate(String call) => _private.isNotEmpty && _private.contains(base(call));
  Set<String> get privates => Set.unmodifiable(_private);

  /// Follow [call] privately, or like everything else. Takes effect at once
  /// here, and at its archives with the directory that follows.
  void setPrivate(String call, bool on) {
    final b = base(call);
    if (b.isEmpty || (on ? !_private.add(b) : !_private.remove(b))) return;
    savePrivate?.call(_private);
    changed();
  }

  /// What this device hosts for others.
  Set<String> get calls => {
        for (final c in followed?.call() ?? const <String>[])
          if (base(c) case final b when b.isNotEmpty && !_private.contains(b)) b
      };

  /// Is [call] served from here, to anybody who asks for it by name?
  bool hosts(String call) {
    final b = base(call);
    if (b.isEmpty || _private.contains(b) || !(gives?.call() ?? false)) return false;
    return (followed?.call() ?? const <String>[]).any((c) => base(c) == b);
  }

  /// Is [call] kept for the owner alone? Then no answer names it.
  bool hides(String call) => _private.isNotEmpty && isPrivate(call);

  // ── telling its archives ───────────────────────────────────────────────

  /// Said again this often while it holds, and this long after a change, so
  /// that following ten people is one directory.
  static Duration sayEvery = const Duration(hours: 24);
  static Duration sayAfter = const Duration(minutes: 1);
  static Duration againAfter = const Duration(minutes: 30);

  /// Callsigns listed, and archives told, at most.
  static const int linesMax = 2000, archivesMax = 24;

  /// When a callsign was last heard, for its line.
  int? Function(String call)? lastHeard;

  /// The archives a callsign declared.
  List<String> Function(String call)? archivesOf;

  /// Ask where [call] keeps its things: no declaration of it is here yet.
  void Function(String call)? askArchives;

  /// Asked once for each, and the directory said again when they had time to
  /// answer.
  final Set<String> _asked = {};
  static Duration afterAsking = const Duration(minutes: 10);

  /// Files the directory [bytes] so that others can fetch it, and returns its
  /// `file:` value.
  String? Function(List<int> bytes, String shaHex)? file;

  /// The signed `t:service` of this device with [fields], or null.
  String? Function(Map<String, String> fields)? sign;

  /// This device is an archive for everybody, and says it over a link:
  /// true when [archive] took the list.
  bool Function()? isArchive;
  Future<bool> Function(String archive, List<String> calls)? tell;

  /// Leaves [wire] with [archive].
  Future<bool> Function(String archive, String wire)? leave;

  int _saidAt = 0;
  String _said = '', _saidKey = '';
  Timer? _soon, _again;
  int told = 0;

  void changed() {
    _soon ??= Timer(sayAfter, () {
      _soon = null;
      unawaited(announce());
    });
  }

  /// The declaration of [call] arrived: if it is followed here, its archives
  /// are to know.
  void declared(String call) {
    if (hosts(call)) changed();
  }

  /// Called by the minute sweep.
  void sweep() {
    if (nowMs() - _saidAt >= sayEvery.inMilliseconds && (calls.isNotEmpty || _said.isNotEmpty)) {
      unawaited(announce());
    }
  }

  /// Tells the archives of everything followed what is hosted here. With
  /// nothing left to host, the archives told before hear that too.
  final Set<String> _tellAgain = {};

  Future<void> announce() async {
    if (!(gives?.call() ?? false)) return;
    final mine = calls.toList()..sort();
    if (mine.isEmpty && _said.isEmpty) return;
    final now = nowMs();
    final text = XprsDirectory.compose([
      for (final c in mine.take(linesMax)) XprsDirectoryEntry(c, lastHeard?.call(c) ?? now),
    ]);
    final to = <String>{..._tellAgain};
    for (final c in mine) {
      if (to.length >= archivesMax) break;
      for (final a in archivesOf?.call(c) ?? const <String>[]) {
        if (base(a) case final b when b.startsWith('X3') && to.length < archivesMax) to.add(b);
      }
    }
    var asking = false;
    for (final c in mine.take(200)) {
      if ((archivesOf?.call(c) ?? const []).isEmpty && !c.startsWith('X5') && _asked.add(c)) {
        askArchives?.call(c);
        asking = true;
      }
    }
    if (asking) {
      _again ??= Timer(afterAsking, () {
        _again = null;
        unawaited(announce());
      });
    }
    if (to.isEmpty) return;
    // The same callsigns at the same archives, said today: enough.
    final key = '${mine.join(',')}|${(to.toList()..sort()).join(',')}';
    if (key == _saidKey && now - _saidAt < sayEvery.inMilliseconds) return;
    final asArchive = isArchive?.call() ?? false;
    String? wire;
    if (!asArchive) {
      final ref = file?.call(utf8.encode(text), XprsDirectory.shaOf(text));
      wire = ref == null ? null : sign?.call({'serve': 'files', 'file': ref});
      if (wire == null) return;
    }
    _saidAt = now;
    _saidKey = key;
    _said = mine.isEmpty ? '' : text;
    _tellAgain
      ..clear()
      ..addAll(to);
    var n = 0;
    for (final a in to) {
      final ok = wire == null ? tell?.call(a, mine.take(linesMax).toList()) : leave?.call(a, wire);
      if (await ok ?? false) n++;
    }
    if (n < to.length) {
      // Not everybody was reached: again in a while, not tomorrow.
      _saidKey = '';
      _saidAt = now - sayEvery.inMilliseconds + againAfter.inMilliseconds;
    }
    told += n;
    LogService.instance.add('hosting: ${mine.length} callsign(s) hosted here, '
        'said to $n of ${to.length} archive(s) (12.9.2)');
  }

  // ── who hosts what, at an archive ──────────────────────────────────────

  /// A line counts this long after it was said last.
  static Duration keptFor = const Duration(days: 7);
  static const int hostsPerCall = 32, callsMax = 5000;

  /// Does this archive answer for [call]?
  bool Function(String call)? answersFor;

  /// The text of the directory [shaHex], from [host].
  Future<String?> Function(String host, String shaHex)? fetch;

  /// Is [p] signed by the key of its author? Null: that key is not known yet,
  /// and [keyLearned] says when it is.
  bool? Function(XprsPacket p)? verified;

  /// Keeps [export] between starts.
  void Function(String line)? save;

  final Map<String, XprsPacket> _forKey = {};

  /// The key of [call] was learned: what it said is looked at now.
  void keyLearned(String call) {
    final p = _forKey.remove(base(call));
    if (p != null) heard(p);
  }

  final Map<String, Map<String, int>> _hosts = {};
  final Map<String, int> _readAt = {};
  final Set<String> _reading = {};
  int listed = 0;

  static bool isHosting(XprsPacket p) {
    if (p.type != 'service' ||
        !(p['file'] ?? '').trim().endsWith('.${XprsDirectory.ext}') ||
        XprsDirectory.shaOfRef(p['file']) == null) {
      return false;
    }
    final s = (p['serve'] ?? '').split(',').map((x) => x.trim());
    return s.contains('files') && !s.contains('archive');
  }

  /// A `t:service` heard on any lane.
  void heard(XprsPacket p) {
    if (!isHosting(p) || answersFor == null || fetch == null) return;
    final host = base(p['f'] ?? '');
    final at = xprsParseTs(p['ts']) ?? 0;
    final sha = XprsDirectory.shaOfRef(p['file']);
    final now = nowMs();
    if (!host.startsWith('X3') || sha == null || at <= (_readAt[host] ?? 0)) return;
    if (at > now + 600000 || now - at > keptFor.inMilliseconds) return;
    final ok = verified?.call(p);
    if (ok == null) {
      if (_forKey.length >= 64) _forKey.remove(_forKey.keys.first);
      _forKey[host] = p;
    }
    if (ok != true || !_reading.add(host)) return;
    unawaited(() async {
      try {
        final text = await fetch!(host, sha);
        if (text == null || XprsDirectory.shaOf(text) != sha) return;
        listing(host, XprsDirectory.parse(text) ?? const [], at);
      } catch (e) {
        LogService.instance.add('hosting: the directory of $host was not read: ${e.runtimeType}');
      } finally {
        _reading.remove(host);
      }
    }());
  }

  /// [host], whose key the link proved, says that it hosts [calls] and nothing
  /// else. How many of them this archive answers for.
  int toldBy(String host, Iterable<String> calls) {
    final h = base(host);
    if (!h.startsWith('X3') || answersFor == null) return 0;
    listing(h, [for (final c in calls.take(linesMax)) XprsDirectoryEntry(base(c), 0)], nowMs());
    return _hosts.values.where((m) => m.containsKey(h)).length;
  }

  /// [host] says at [atMs] that it hosts [entries], and nothing else.
  void listing(String host, List<XprsDirectoryEntry> entries, int atMs) {
    final h = base(host);
    _readAt.remove(h);
    if (_readAt.length >= callsMax) _readAt.remove(_readAt.keys.first);
    _readAt[h] = atMs;
    final now = {for (final e in entries.take(linesMax)) base(e.call)};
    for (final e in _hosts.entries.toList()) {
      if (now.contains(e.key)) continue;
      e.value.remove(h);
      if (e.value.isEmpty) _hosts.remove(e.key);
    }
    var n = 0;
    for (final c in now) {
      if (c.isEmpty || c == h || !(answersFor?.call(c) ?? false)) continue;
      if (!_hosts.containsKey(c) && _hosts.length >= callsMax) continue;
      final m = _hosts[c] ??= {};
      m.remove(h);
      if (m.length >= hostsPerCall) m.remove(m.keys.first);
      m[h] = atMs;
      n++;
    }
    listed += n;
    save?.call(export());
  }

  /// The devices that host [call], the one heard last first.
  List<String> hostsOf(String call, {int max = 8}) {
    final m = _hosts[base(call)];
    if (m == null) return const [];
    final cut = nowMs() - keptFor.inMilliseconds;
    m.removeWhere((_, at) => at < cut);
    final l = m.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return [for (final e in l.take(max)) e.key];
  }

  String export() => jsonEncode({'hosts': _hosts, 'read': _readAt});

  void import(String json) {
    try {
      final j = jsonDecode(json) as Map;
      (j['hosts'] as Map).forEach((c, m) => _hosts['$c'] = {
            for (final e in (m as Map).entries) '${e.key}': e.value as int
          });
      (j['read'] as Map).forEach((h, at) => _readAt['$h'] = at as int);
    } catch (_) {
      // nothing kept: the devices say it again within a day
    }
  }

  void debugReset() {
    _soon?.cancel();
    _again?.cancel();
    _soon = _again = null;
  }

  Map<String, Object?> get json => {
        'hosted': calls.length,
        'private': _private.length,
        'told': told,
        'listedFor': _hosts.length,
        'listed': listed,
      };
}
