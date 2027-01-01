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
 * Only signed packets to an `X6` this device answers for are kept: `t:file`
 * (something sent) and `t:moderate` (a role, a decision). No file is kept.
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
    db.execute('CREATE TABLE IF NOT EXISTS roles (x6 TEXT, who TEXT, ts TEXT, role TEXT, PRIMARY KEY (x6, who))');
    _made = true;
    return _db = db;
  }

  /// Keeps [p] when it is for the log of a torrent this device answers for.
  /// Called for every packet heard: nothing but string checks for all others.
  bool keep(XprsPacket p) {
    final d = p['d'];
    if (d == null || d.length < 3 || (d[0] != 'X' && d[0] != 'x') || d[1] != '6') return false;
    final type = p.type;
    if (type != 'file' && type != 'moderate') return false;
    // The pieces of a small file and its map are a transfer, not something sent.
    if (!p.has('sig') || p.has('off') || p.has('have') || p.has('x')) return false;
    final x6 = _bare(d), who = _bare(p['f'] ?? '');
    if (who.isEmpty || _path == null) return false;
    try {
      if (!answersFor(x6)) return false;
      final db = _open(make: true)!;
      final id = xprsIdentifier(p);
      if (db.select('SELECT 1 AS one FROM log WHERE x6 = ? AND id = ? LIMIT 1', [x6, id]).firstOrNull != null) return false;
      final t = now();
      if (type == 'file') {
        if (who == x6 || (p['file'] ?? '').isEmpty || decided(x6, id)) return false;
        final today = db.select(
            'SELECT COUNT(*) AS n FROM log WHERE x6 = ? AND type = ? AND who = ? AND at > ? LIMIT 1',
            [x6, type, who, t - 86400000]).first['n'] as num;
        if (today >= perDay) return false;
      }
      // A curve operation, so after everything that costs nothing. An act of
      // the torrent itself has to check; somebody whose key is not here yet is
      // kept, and whoever reads it checks.
      final key = keyOf(x6 == who ? x6 : who) ?? (who == x6 ? _ownKey(x6) : null);
      if (key == null ? who == x6 : xprsVerify(p, key) != XprsSigState.verified) return false;
      db.transaction(() {
        db.execute('INSERT INTO log (x6, id, at, type, who, about, wire) VALUES (?, ?, ?, ?, ?, ?, ?)',
            [x6, id, t, type, who, p['r'] ?? '', p.encode()]);
        if (type == 'moderate' && who == x6) _role(db, x6, p);
        _bound(db, x6, type, t);
      });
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

  void _role(ZxSqlDb db, String x6, XprsPacket p) {
    final ts = p['ts'] ?? '';
    void put(String who, String role) {
      if (who.isEmpty) return;
      final had = db.select('SELECT ts FROM roles WHERE x6 = ? AND who = ? LIMIT 1', [x6, who]).firstOrNull;
      if (had != null && ts.compareTo(had['ts'] as String) < 0) return;
      db.execute('INSERT OR REPLACE INTO roles (x6, who, ts, role) VALUES (?, ?, ?, ?)', [x6, who, ts, role]);
    }

    for (final w in (p['grant'] ?? '').split(',')) {
      put(_bare(w), p['role'] ?? 'member');
    }
    for (final w in (p['revoke'] ?? '').split(',')) {
      put(_bare(w), '');
    }
  }

  void _bound(ZxSqlDb db, String x6, String type, int t) {
    final most = type == 'file' ? waitingMax : actsMax;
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
    final r = _open()?.select('SELECT role FROM roles WHERE x6 = ? AND who = ? LIMIT 1', [c, a]).firstOrNull;
    return r != null && r['role'] == 'mod';
  }

  /// What the signed question [ask] of [from] about torrent [x6] is told of the
  /// log: the decisions since `since:`, then what waits. Empty for anybody it
  /// is not for.
  List<String> answer(XprsPacket ask, String from, String x6) {
    try {
      final c = _bare(x6);
      final db = _open();
      if (db == null) return const [];
      final all = tells(c, from);
      // Somebody who sent something hears what became of it, and no more.
      final own = all
          ? const <Map<String, Object?>>[]
          : db.select('SELECT id FROM log WHERE x6 = ? AND type = ? AND who = ? ORDER BY at DESC LIMIT ?',
              [c, 'file', _bare(from), answerMax]);
      if (!all && own.isEmpty) return const [];
      final key = keyOf(_bare(from));
      if (key == null || xprsVerify(ask, key) != XprsSigState.verified) return const [];
      if (!all) {
        return [
          for (final o in own)
            for (final r in db.select(
                'SELECT wire FROM log WHERE x6 = ? AND about = ? AND who = ? LIMIT 1', [c, o['id'], c]))
              r['wire'] as String
        ];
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
          'SELECT id, who, wire FROM log WHERE x6 = ? AND type = ? AND at >= ? ORDER BY at LIMIT ?',
          [c, 'file', since, waitingMax])) {
        if (waiting.length >= answerMax) break;
        if (_bare(from) != r['who'] && !decided(c, r['id'] as String)) waiting.add(wire(r));
      }
      return [...acts.reversed, ...waiting];
    } catch (e) {
      LogService.instance.add('torrents: the log of $x6 was not read: $e');
      return const [];
    }
  }
}
