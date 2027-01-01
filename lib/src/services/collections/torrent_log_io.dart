/*
 * What was sent to a torrent and what was decided about it (XPRS.md 10.11,
 * app docs/plan-torrents-together.md), on the devices that answer for it: the
 * one with its key and the archives it names (`t:mailbox hold:`, 9.12).
 *
 * The device with the key may be asleep when somebody sends a file. The packet
 * then lay at an archive that nobody asked for it. Here it is kept until it is
 * decided, and handed to the devices of the torrent and to its moderators with
 * the answer to the question they ask anyway (`cmd:history only:<X6>`).
 * Nobody else is told what waits.
 *
 * A change to the torrent (torrent_change.dart: a `t:file` with
 * `tag:collection`) by somebody with a role counts at once, so everybody who
 * asks is told of it, with the acts that say who has a role. So whoever follows
 * the torrent sees it while its owner sleeps, and keeps the same log here for
 * the torrents they follow (torrent_changes_io.dart reads it).
 *
 * Only signed packets to an `X6` this device answers for or follows are kept:
 * `t:file` (something sent) and `t:moderate` (a role, a decision). No file is
 * kept.
 * Bounded per torrent and per person. One small store, rows by key; the
 * main isolate is its one writer and a row is written per packet kept.
 */
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../profile/device_identity.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_group_keys.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart';
import 'torrent_change.dart' show TorrentRole;

/// A change as its announcement says it, and what is known of it.
typedef TorrentSaid = ({String id, String who, int ts, String ref, int size, String words, String about, String by});

class TorrentLog {
  TorrentLog._();
  static final TorrentLog instance = TorrentLog._();
  static TorrentLog debugFresh() => TorrentLog._();

  /// Waiting for a decision at most, per torrent; the oldest goes.
  static const int waitingMax = 200;

  /// Taken from one person for one torrent in a day (10.3).
  static const int perDay = 3;

  /// Acts kept per torrent, and how long anything is kept.
  static const int actsMax = 2000;
  static const Duration keptFor = Duration(days: 60);

  /// Lines in one answer, and how far before `since:` it looks: what reached
  /// another archive late has an older time than the last question.
  static const int answerMax = 40;
  static const Duration overlap = Duration(days: 1);

  ZxSqlDb? _db;
  String? _path;
  bool _made = false;

  /// Does this device answer for torrent [x6]? Its key is here, or the torrent
  /// names this device.
  bool Function(String x6) answersFor = (x6) =>
      XprsGroupKeys.instance.scalarFor(x6) != null || _isMine(XprsArchive.instance.holdersFor(x6));

  /// Does this device follow torrent [x6], so that it reads its changes? It
  /// answers nobody about it.
  bool Function(String x6) reads = (_) => false;

  /// Is torrent [x6] private? Then only what came through a door is kept, and told
  /// only there (torrent_private_io.dart).
  bool Function(String x6) secret = (_) => false;

  /// Something was kept for torrent x6: a role, a decision, a change.
  final Set<void Function(String x6, XprsPacket p)> kept = {};

  /// The devices torrent [x6] names.
  List<String> Function(String x6) devicesOf = (x6) => XprsArchive.instance.holdersFor(x6);

  /// A callsign's key as this device knows it.
  Uint8List? Function(String call) keyOf = (c) => XprsArchive.instance.keyResolver?.call(c);

  int Function() now = () => DateTime.now().millisecondsSinceEpoch;

  static bool _isMine(List<String> calls) {
    final mine = {DeviceIdentity.instance.callsign.toUpperCase(), XprsArchive.instance.archiverName.toUpperCase()}
      ..remove('');
    return calls.any((c) => mine.contains(_bare(c)));
  }

  static String _bare(String c) => c.split('-').first.trim().toUpperCase();

  Future<void> start(String path) async {
    if (_path != null) return;
    _path = path;
    await Directory(File(path).parent.path).create(recursive: true);
    _made = await File(path).exists();
    XprsIngest.heardListeners.add(keep);
    XprsHistoryServer.instance.collectionLog = answer;
  }

  void stop() {
    XprsIngest.heardListeners.remove(keep);
    if (XprsHistoryServer.instance.collectionLog == answer) XprsHistoryServer.instance.collectionLog = null;
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
    _ofRef = null;
    _path = null;
  }

  /// Opened with the first packet there is to keep: most devices answer for no
  /// torrent anybody sends something to.
  ZxSqlDb? _open({bool make = false}) {
    final open = _db;
    if (open != null) return open;
    final p = _path;
    if (p == null || (!make && !_made)) return null;
    final db = openStoreDb(p, pageSize: 4096);
    db.execute('CREATE TABLE IF NOT EXISTS log (x6 TEXT, id TEXT, at INTEGER, type TEXT, '
        'who TEXT, about TEXT, wire TEXT, PRIMARY KEY (x6, id))');
    db.execute('CREATE INDEX IF NOT EXISTS log_at ON log (x6, type, at)');
    db.execute('CREATE INDEX IF NOT EXISTS log_about ON log (x6, about)');
    db.execute('CREATE INDEX IF NOT EXISTS log_who ON log (x6, who, at)');
    db.execute('CREATE INDEX IF NOT EXISTS log_type ON log (type)');
    // `key`: whom the callsign means, as the grant says it; `since` and `until`
    // in ms; `wire`: the act, for whoever asks.
    db.execute('CREATE TABLE IF NOT EXISTS people (x6 TEXT, who TEXT, role TEXT, key TEXT, '
        'since INTEGER, until INTEGER, at INTEGER, wire TEXT, PRIMARY KEY (x6, who))');
    try {
      // The roles as they were kept before changes (core 1a32060).
      for (final r in db.select('SELECT x6, who, ts, role FROM roles LIMIT 100000')) {
        if (r['role'] == '') continue;
        final t = xprsParseTs('${r['ts']}') ?? 0;
        db.execute('INSERT OR IGNORE INTO people (x6, who, role, key, since, until, at, wire) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            [r['x6'], r['who'], r['role'] == 'mod' ? 'mod' : 'member', '', t, null, t, '']);
      }
      db.execute('DROP TABLE roles');
    } catch (_) {/* there were none */}
    _made = true;
    return _db = db;
  }

  /// Keeps [p] when it is for the log of a torrent this device answers for.
  /// Called for every packet heard: nothing but string checks for all others.
  /// [atDoor]: it came through the door of a private torrent, or was made here.
  bool keep(XprsPacket p, {bool atDoor = false}) {
    final d = p['d'];
    if (d == null || d.length < 3 || (d[0] != 'X' && d[0] != 'x') || d[1] != '6') return false;
    final type = p.type;
    if (type != 'file' && type != 'moderate') return false;
    // The pieces of a small file and its map are a transfer, not something sent.
    if (!p.has('sig') || p.has('off') || p.has('have') || p.has('x')) return false;
    final x6 = _bare(d), who = _bare(p['f'] ?? '');
    if (who.isEmpty || _path == null) return false;
    try {
      if (secret(x6) ? !atDoor : !answersFor(x6) && !reads(x6)) return false;
      final db = _open(make: true)!;
      final id = xprsIdentifier(p);
      if (db.select('SELECT 1 AS one FROM log WHERE x6 = ? AND id = ? LIMIT 1', [x6, id]).firstOrNull != null) return false;
      final t = now();
      final change = type == 'file' && isChange(p);
      final role = type == 'file' ? roleAt(x6, who, xprsParseTs(p['ts']) ?? 0) : TorrentRole.none;
      // Dated before they lost their role and heard of long after: not from
      // somebody who has the torrent's word any more.
      if (change && role != TorrentRole.none && _late(db, x6, who, t)) return false;
      if (type == 'file' && role == TorrentRole.none) {
        if (who == x6 || (p['file'] ?? '').isEmpty || decided(x6, id)) return false;
        if (!takesFiles(x6) || stopped(x6, who)) return false;
        final today = db.select(
            "SELECT COUNT(*) AS n FROM log WHERE x6 = ? AND type IN ('file', 'change') AND who = ? AND at > ? LIMIT 1",
            [x6, who, t - 86400000]).first['n'] as num;
        if (today >= perDay) return false;
      }
      // A curve operation, so after everything that costs nothing. An act of
      // the torrent itself has to check; somebody whose key is not here yet is
      // kept, and whoever reads it checks.
      final key = keyFor(x6, who);
      if (key == null ? who == x6 || role != TorrentRole.none : xprsVerify(p, key) != XprsSigState.verified) return false;
      db.transaction(() {
        db.execute('INSERT INTO log (x6, id, at, type, who, about, wire) VALUES (?, ?, ?, ?, ?, ?, ?)',
            [x6, id, t, change ? 'change' : type, who, p['r'] ?? '', p.encode()]);
        if (type == 'moderate') _role(db, x6, who, p);
        _bound(db, x6, change ? 'change' : type, t);
      });
      if (change) _ofRef?[_plain(p['file'] ?? '')] = x6;
      for (final f in kept.toList()) {
        f(x6, p);
      }
      return true;
    } catch (e) {
      LogService.instance.add('torrents: not kept for $x6: $e');
      return false;
    }
  }

  static Uint8List? _ownKey(String x6) {
    final npub = XprsGroupKeys.instance.npubFor(x6);
    if (npub == null || npub.isEmpty) return null;
    final h = NostrCrypto.decodeNpub(npub);
    return Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
  }

  /// A change to the torrent (torrent_change.dart), not a file sent to it.
  static bool isChange(XprsPacket p) =>
      (p['tag'] ?? '').split(',').contains('collection') && (p['file'] ?? '').endsWith('.zx');

  /// The key [who] is checked against in torrent [x6]: the one their role was
  /// given to, before the one this device knows the callsign by. Four characters
  /// of a key are soon found again.
  Uint8List? keyFor(String x6, String who) {
    if (who == x6) return keyOf(x6) ?? _ownKey(x6);
    final k = _open()?.select('SELECT key FROM people WHERE x6 = ? AND who = ? LIMIT 1', [x6, who]).firstOrNull?['key'];
    return k is String && k.length == 64 ? _bytes(k) : keyOf(who);
  }

  static Uint8List _bytes(String h) =>
      Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

  /// What [who] may do in torrent [x6] at [ts] (ms), by the acts heard.
  TorrentRole roleAt(String x6, String who, int ts) {
    final r = _open()?.select('SELECT role, since, until FROM people WHERE x6 = ? AND who = ? LIMIT 1', [x6, who]).firstOrNull;
    if (r == null || ts < (r['since'] as num) || (r['until'] != null && ts >= (r['until'] as num))) return TorrentRole.none;
    return r['role'] == 'mod' ? TorrentRole.moderator : TorrentRole.contributor;
  }

  /// In the place of a callsign: whether the torrent takes files from anybody.
  static const String _rule = '*';

  /// Does torrent [x6] take files from somebody without a role? Until it says
  /// `state:closed` (10.4.2).
  bool takesFiles(String x6) =>
      _open()?.select('SELECT role FROM people WHERE x6 = ? AND who = ? LIMIT 1', [_bare(x6), _rule]).firstOrNull?['role'] != 'closed';

  /// Is nothing taken from [who] any more? A moderator took a role from them
  /// that they did not have.
  bool stopped(String x6, String who) =>
      _open()?.select('SELECT role FROM people WHERE x6 = ? AND who = ? LIMIT 1', [_bare(x6), _bare(who)]).firstOrNull?['role'] == 'none';

  /// The acts that say how things stand in torrent [x6], kept here after [since]
  /// (ms): who has a role, whether it takes files.
  List<({String wire, int at})> standing(String x6, int since) => [
        for (final r in _open()?.select(
                "SELECT wire, at FROM people WHERE x6 = ? AND wire != '' AND at > ? ORDER BY at LIMIT 200", [_bare(x6), since]) ??
            const <Map<String, Object?>>[])
          (wire: '${r['wire']}', at: (r['at'] as num).toInt())
      ];

  /// Those nothing is taken from.
  List<String> stoppedIn(String x6) => [
        for (final r in _open()?.select('SELECT who FROM people WHERE x6 = ? AND role = ? ORDER BY who LIMIT 1000', [_bare(x6), 'none']) ??
            const <Map<String, Object?>>[])
          '${r['who']}'
      ];

  static const Duration lateFor = Duration(hours: 6);
  bool _late(ZxSqlDb db, String x6, String who, int t) {
    final until = db.select('SELECT at, until FROM people WHERE x6 = ? AND who = ? LIMIT 1', [x6, who]).firstOrNull;
    return until != null && until['until'] != null && answersFor(x6) && t - (until['at'] as num) > lateFor.inMilliseconds;
  }

  /// The roles of torrent [x6] the acts heard gave and took.
  List<({String who, TorrentRole role, String key, int since, int? until})> people(String x6) => [
        for (final r in _open()?.select(
                "SELECT who, role, key, since, until FROM people WHERE x6 = ? AND role IN ('mod', 'member') ORDER BY who LIMIT 1000", [_bare(x6)]) ??
            const <Map<String, Object?>>[])
          (
            who: '${r['who']}',
            role: r['role'] == 'mod' ? TorrentRole.moderator : TorrentRole.contributor,
            key: '${r['key'] ?? ''}',
            since: (r['since'] as num).toInt(),
            until: (r['until'] as num?)?.toInt(),
          )
      ];

  /// A role given or taken by [by]: the torrent itself, or a moderator, who
  /// names contributors and no moderator (10.3). Signed, as [keep] checked.
  void _role(ZxSqlDb db, String x6, String by, XprsPacket p) {
    final ts = xprsParseTs(p['ts']) ?? 0;
    final torrent = by == x6;
    final state = p['state'];
    if (torrent && (state == 'open' || state == 'closed')) {
      final was = db.select('SELECT since FROM people WHERE x6 = ? AND who = ? LIMIT 1', [x6, _rule]).firstOrNull;
      if (was == null || ts >= (was['since'] as num)) {
        db.execute('INSERT OR REPLACE INTO people (x6, who, role, key, since, until, at, wire) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            [x6, _rule, state, '', ts, null, now(), p.encode()]);
      }
    }
    if (!p.has('grant') && !p.has('revoke')) return;
    if (!torrent && roleAt(x6, by, ts) != TorrentRole.moderator) return;
    Map<String, Object?>? had(String who) =>
        db.select('SELECT role, since, until, at, key FROM people WHERE x6 = ? AND who = ? LIMIT 1', [x6, who]).firstOrNull;
    // The newest word about somebody counts, whatever came first.
    bool older(Map<String, Object?>? h) => h != null && ts < ((h['until'] ?? h['since']) as num);
    final granted = [for (final w in (p['grant'] ?? '').split(',')) if (_bare(w).isNotEmpty) _bare(w)];
    for (final w in granted) {
      final h = had(w);
      if (w == x6 || older(h) || (!torrent && (p.has('role') || (h?['role'] == 'mod' && h?['until'] == null)))) continue;
      var key = granted.length == 1 ? _hexKey(p['k']) : '';
      if (key.isEmpty) key = '${h?['key'] ?? ''}';
      db.execute('INSERT OR REPLACE INTO people (x6, who, role, key, since, until, at, wire) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [x6, w, p['role'] == 'mod' ? 'mod' : 'member', key, ts, null, now(), p.encode()]);
    }
    for (final w in (p['revoke'] ?? '').split(',').map(_bare)) {
      final h = had(w);
      if (h == null && w.isNotEmpty && w != x6) {
        db.execute('INSERT INTO people (x6, who, role, key, since, until, at, wire) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            [x6, w, 'none', '', ts, ts, now(), p.encode()]);
      }
      if (h == null || ts < (h['since'] as num) || (!torrent && h['role'] == 'mod')) continue;
      db.execute('UPDATE people SET until = ?, at = ?, wire = ? WHERE x6 = ? AND who = ?',
          [xprsParseTs(p['since']) ?? ts, now(), p.encode(), x6, w]);
    }
  }

  static String _hexKey(String? k) {
    try {
      final h = k == null ? '' : k.startsWith('npub') ? NostrCrypto.decodeNpub(k) : k;
      return h.length == 64 ? h.toLowerCase() : '';
    } catch (_) {
      return '';
    }
  }

  void _bound(ZxSqlDb db, String x6, String type, int t) {
    final most = type == 'moderate' ? actsMax : waitingMax;
    final n = (db.select('SELECT COUNT(*) AS n FROM log WHERE x6 = ? AND type = ? LIMIT 1', [x6, type]).first['n'] as num).toInt();
    if (n > most) {
      db.execute(
          'DELETE FROM log WHERE x6 = ? AND id IN '
          '(SELECT id FROM log WHERE x6 = ? AND type = ? ORDER BY at LIMIT ?)',
          [x6, x6, type, n - most]);
    }
    db.execute('DELETE FROM log WHERE x6 = ? AND type = ? AND at < ?', [x6, type, t - keptFor.inMilliseconds]);
  }

  /// Did torrent [x6] say what became of [id]?
  bool decided(String x6, String id) {
    final db = _open();
    if (db == null) return false;
    final c = _bare(x6);
    return db.select('SELECT 1 AS one FROM log WHERE x6 = ? AND about = ? AND who = ? LIMIT 1', [c, id, c]).firstOrNull != null;
  }

  /// May [asker] hear what waits? A device the torrent names, or a moderator.
  bool tells(String x6, String asker) {
    final a = _bare(asker), c = _bare(x6);
    if (a.isEmpty) return false;
    if (devicesOf(c).any((d) => _bare(d) == a)) return true;
    final r = _open()?.select('SELECT role, until FROM people WHERE x6 = ? AND who = ? LIMIT 1', [c, a]).firstOrNull;
    return r != null && r['role'] == 'mod' && r['until'] == null;
  }

  /// What the signed question [ask] of [from] about torrent [x6] is told of the
  /// log: the decisions since `since:`, then what waits. Empty for anybody it
  /// is not for.
  /// [atDoor]: who asks was let in, and proven, at the door of a private torrent.
  List<String> answer(XprsPacket ask, String from, String x6, {bool atDoor = false}) {
    try {
      final c = _bare(x6);
      if (secret(c) != atDoor) return const [];
      final db = _open();
      if (db == null || !atDoor && !answersFor(c)) return const [];
      final told = _countingFor(db, c, _bare(from), xprsParseTs(ask['since']));
      final all = tells(c, from);
      // Somebody who sent something hears what became of it, and no more.
      final own = all
          ? const <Map<String, Object?>>[]
          : db.select('SELECT id FROM log WHERE x6 = ? AND type = ? AND who = ? ORDER BY at DESC LIMIT ?',
              [c, 'file', _bare(from), answerMax]) +
              db.select('SELECT id FROM log WHERE x6 = ? AND type = ? AND who = ? ORDER BY at DESC LIMIT ?',
                  [c, 'change', _bare(from), answerMax]);
      final open = [...told.roles, ...told.changes];
      if (!all && own.isEmpty) return open;
      final key = keyFor(c, _bare(from));
      if (!atDoor && (key == null || xprsVerify(ask, key) != XprsSigState.verified)) return open;
      if (!all) {
        return [
          ...open,
          for (final o in own)
            for (final d in _decisions(db, c, '${o['id']}')) d.wire
        ].toSet().toList();
      }
      final since = (xprsParseTs(ask['since']) ?? 0) - overlap.inMilliseconds;
      String wire(Map<String, Object?> r) => r['wire'] as String;
      final acts = [
        for (final r in db.select(
            'SELECT wire FROM log WHERE x6 = ? AND type = ? AND at >= ? ORDER BY at DESC LIMIT ?',
            [c, 'moderate', since, answerMax]))
          wire(r)
      ];
      final waiting = <String>[];
      for (final r in db.select(
          "SELECT id, who, wire FROM log WHERE x6 = ? AND type IN ('file', 'change') AND at >= ? ORDER BY at LIMIT ?",
          [c, since, waitingMax])) {
        if (waiting.length >= answerMax) break;
        if (_bare(from) != r['who'] && !decided(c, r['id'] as String)) waiting.add(wire(r));
      }
      return {...told.roles, ...acts.reversed, ...told.changes, ...waiting}.toList();
    } catch (e) {
      LogService.instance.add('torrents: the log of $x6 was not read: $e');
      return const [];
    }
  }

  // ── Changes ──

  /// The changes announced to torrent [x6] that count: their maker had a role
  /// when they made it, or the torrent or a moderator accepted it. In the order
  /// they count. Whether one is in the list already, the list says.
  List<TorrentSaid> counting(String x6) {
    final db = _open();
    return db == null ? const [] : [for (final r in _counting(db, _bare(x6))) r.$1];
  }

  /// Those of somebody without a role that nobody decided yet.
  List<TorrentSaid> waitingChanges(String x6) {
    final db = _open();
    final c = _bare(x6);
    return db == null
        ? []
        : [
            for (final s in _said(db, c))
              if (roleAt(c, s.$1.who, s.$1.ts) == TorrentRole.none && _decision(db, c, s.$1.id) == null) s.$1
          ]
      ..sort((a, b) => a.ts.compareTo(b.ts));
  }

  /// Who decided on [id] and how: an act of the torrent or of somebody who was
  /// its moderator then. The first one counts.
  ({String by, bool yes})? _decision(ZxSqlDb db, String x6, String id) {
    for (final d in _decisions(db, x6, id)) {
      return (by: d.by, yes: d.packet['add'] == 'file');
    }
    return null;
  }

  /// A moderator who takes a part of what was sent makes a change of their own
  /// that names it: the rest is refused with it.
  Iterable<({String by, XprsPacket packet, String wire})> _decisions(ZxSqlDb db, String x6, String id) sync* {
    for (final r in db.select('SELECT who, wire FROM log WHERE x6 = ? AND about = ? ORDER BY at LIMIT 50', [x6, id])) {
      final p = XprsPacket.parse('${r['wire']}');
      if (p == null || !(p['add'] == 'file' || p['hide'] == 'message' || (p.type == 'file' && isChange(p)))) continue;
      final who = '${r['who']}';
      if (who == x6 || roleAt(x6, who, xprsParseTs(p['ts']) ?? 0) == TorrentRole.moderator) {
        yield (by: who, packet: p, wire: '${r['wire']}');
      }
    }
  }

  /// What became of [id], which somebody sent to torrent [x6]: waiting,
  /// accepted, part (some of it) or refused, by whom and with which words.
  ({String state, String by, String words}) fateOf(String x6, String id) {
    final db = _open();
    if (db != null) {
      for (final d in _decisions(db, _bare(x6), id)) {
        return (
          state: d.packet.type == 'file' ? 'part' : d.packet['add'] == 'file' ? 'accepted' : 'refused',
          by: d.by, words: d.packet['m'] ?? '',
        );
      }
    }
    return (state: 'waiting', by: '', words: '');
  }

  Iterable<(TorrentSaid, String wire, int at)> _said(ZxSqlDb db, String x6) sync* {
    for (final r in db.select(
        'SELECT id, at, who, about, wire FROM log WHERE x6 = ? AND type = ? ORDER BY at LIMIT ?', [x6, 'change', waitingMax])) {
      final p = XprsPacket.parse('${r['wire']}');
      if (p == null) continue;
      yield (
        (
          id: '${r['id']}', who: '${r['who']}', ts: xprsParseTs(p['ts']) ?? 0, ref: p['file'] ?? '',
          size: int.tryParse(p['size'] ?? '') ?? 0, words: p['m'] ?? '', about: '${r['about']}', by: '',
        ),
        '${r['wire']}',
        (r['at'] as num).toInt(),
      );
    }
  }

  List<(TorrentSaid, String wire, int at, bool accepted)> _counting(ZxSqlDb db, String x6) {
    final soon = now() + const Duration(minutes: 10).inMilliseconds;
    final out = <(TorrentSaid, String, int, bool)>[];
    for (final (s, wire, at) in _said(db, x6)) {
      if (s.ts > soon) continue; // dated ahead: not yet
      if (roleAt(x6, s.who, s.ts) != TorrentRole.none) {
        out.add((s, wire, at, false));
      } else if (_decision(db, x6, s.id) case final d? when d.yes) {
        out.add((
          (id: s.id, who: s.who, ts: s.ts, ref: s.ref, size: s.size, words: s.words, about: s.about, by: d.by),
          wire, at, true,
        ));
      }
    }
    return out..sort((a, b) => a.$1.ts != b.$1.ts ? a.$1.ts.compareTo(b.$1.ts) : a.$1.id.compareTo(b.$1.id));
  }

  /// What everybody may hear of torrent [x6]: who has a role, then the changes
  /// that count and are not in its list yet (the torrent says so of each,
  /// `add:file`), and who accepted one.
  ({List<String> roles, List<String> changes}) _countingFor(ZxSqlDb db, String x6, String from, int? sinceMs) {
    final since = (sinceMs ?? 0) - overlap.inMilliseconds;
    final changes = <String>[], acts = <String>{};
    for (final (s, wire, at, accepted) in _counting(db, x6)) {
      if (at < since || s.who == from) continue;
      if (decided(x6, s.id)) continue; // in the list, or refused by the torrent
      if (accepted) {
        for (final r in db.select('SELECT who, wire FROM log WHERE x6 = ? AND about = ? ORDER BY at LIMIT 5', [x6, s.id])) {
          if (r['who'] == s.by) acts.add('${r['wire']}');
        }
      }
      changes.add(wire);
    }
    final roles = [
      for (final r in db.select('SELECT wire, at FROM people WHERE x6 = ? AND length(wire) > 0 ORDER BY since LIMIT 100', [x6]))
        if (changes.isNotEmpty || sinceMs == null || (r['at'] as num) >= since) '${r['wire']}',
    ];
    return (roles: roles, changes: [...acts, ...changes.take(answerMax * 2)]);
  }

  /// What [who] did in torrent [x6] and it did not take in yet: changes, decisions.
  List<String> mineFor(String x6, Set<String> who) => [
        for (final w in who)
          for (final r in _open()?.select(
                  'SELECT id, wire FROM log WHERE x6 = ? AND who = ? ORDER BY at DESC LIMIT 100', [_bare(x6), _bare(w)]) ??
              const <Map<String, Object?>>[])
            if (!decided(x6, '${r['id']}')) '${r['wire']}'
      ];

  /// The torrent whose change has the content [ref] (or this hash); ''.
  String ofChange(String ref) {
    final known = _ofRef ??= {
      for (final r in _open()?.select('SELECT x6, wire FROM log WHERE type = ? LIMIT 20000', ['change']) ?? const <Map<String, Object?>>[])
        if (XprsPacket.parse('${r['wire']}')?['file'] case final f?) _plain(f): '${r['x6']}'
    };
    return known[_plain(ref)] ?? '';
  }

  Map<String, String>? _ofRef;
  static String _plain(String ref) => (ref.startsWith('file:') ? ref.substring(5) : ref).split('.').first;

  /// The wires about change [id] that somebody who has nothing else needs to
  /// take it: for the devices of the torrent.
  String? wireOf(String x6, String id) =>
      _open()?.select('SELECT wire FROM log WHERE x6 = ? AND id = ? LIMIT 1', [_bare(x6), id]).firstOrNull?['wire'] as String?;
}
