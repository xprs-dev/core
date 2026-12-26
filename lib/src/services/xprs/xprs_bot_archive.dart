/*
 * A bot is one archive: `bots/bot_<CALLSIGN>.zx` in the profile, beside
 * every other bot of it. Everything about the bot is in there, so the file
 * is the bot, to keep, synchronise or share:
 *
 *   - KV `xprs_bot` (the host's, out of the script's SQL):
 *       identity  its key and gate (XprsBots: callsign, npub, nsec, nick,
 *                 about, runner, on, allow, talk, reach, perHour)
 *       draft     the source in its owner's editor
 *       source    the source it was last built from
 *       module    the WASM module built from it
 *       uses      what that module uses (read from it at build)
 *       approved  what its owner said yes to
 *       usage     what the runner counted, with its log
 *       heard     the identifiers of the messages it was handed, so that a
 *                 copy that comes after a restart is not answered again
 *       who       its owner's choice of who it answers (the Bots wapp's)
 *   - KV `files`: every file the script writes (hal_file_*, its kv.json),
 *     as one entry per path (ArchiveProfileStorage)
 *   - every table the script made (hal_db_*: its engine runs SQL here)
 *
 * The script's SQL may not name `xprs_bot` ([touchesHost]): zx SQL sees
 * every KV store as a table, and the bot's private key is in it.
 *
 * One handle per archive, shared by the core (identity) and the host (the
 * runner): [of] opens it once and keeps it until [close] or [closeAll].
 */
import 'dart:convert';
import 'dart:typed_data';

import '../../platform/fs.dart';
import '../../profile/profile_service.dart';
import '../../profile/profile_storage.dart';
import '../../profile/profile_storage_archive.dart';
import '../../storage/store_db.dart' show openStoreDb, ZxSqlDb, ZxKvStore;
import '../log_service.dart';

class XprsBotArchive {
  XprsBotArchive._(this.callsign, this.path, this.db);

  /// The host's part of a bot's archive.
  static const hostKv = 'xprs_bot';

  /// The files the script writes.
  static const filesKv = 'files';

  /// The folder of the profile that holds every bot.
  static const folder = 'bots';

  /// The keys a wapp may write through hal_bots "set" (the rest are the
  /// host's).
  static const ownerKeys = {'draft', 'who'};

  /// The keys a wapp may read through hal_bots "get".
  static const readableKeys = {'draft', 'source', 'who'};

  /// What one bot's archive keeps decoded in memory: a bot is small, and a
  /// device may hold many.
  static const _pageCacheBytes = 256 << 10;

  /// Where the bots are: the active profile, or a folder in tests.
  static ProfileStorage? Function() root =
      () => ProfileService.instance.activeProfileStorage();

  static final Map<String, XprsBotArchive> _open = {};

  final String callsign;
  final String path;
  final ZxSqlDb db;
  final Map<String, String> _written = {};

  /// `bot_X2ABCD.zx`.
  static String fileNameOf(String call) => 'bot_${call.trim().toUpperCase()}.zx';

  static String? _pathOf(String call) {
    final r = root();
    if (r == null) return null;
    final p = r.getAbsolutePath('$folder/${fileNameOf(call)}');
    return p.isEmpty ? null : p;
  }

  /// [call]'s archive, opened (and created) once. Null without a profile.
  static XprsBotArchive? of(String call) {
    final c = call.trim().toUpperCase();
    final p = _pathOf(c);
    if (p == null) return null;
    final open = _open[p];
    if (open != null) return open;
    try {
      final slash = p.lastIndexOf('/');
      if (slash > 0) fs.directory(p.substring(0, slash)).createSync(recursive: true);
      final a = XprsBotArchive._(c, p, openStoreDb(p, pageCacheBytes: _pageCacheBytes));
      _open[p] = a;
      return a;
    } catch (e) {
      LogService.instance.add('bots: ${fileNameOf(c)} does not open: $e');
      return null;
    }
  }

  /// The callsigns whose archive is in the profile.
  static Future<List<String>> calls() async {
    final r = root();
    if (r == null || !await r.directoryExists(folder)) return const [];
    final out = <String>[];
    for (final e in await r.listDirectory(folder)) {
      final m = RegExp(r'^bot_(X2[A-Z0-9]+)\.zx$').firstMatch(e.name);
      if (!e.isDirectory && m != null) out.add(m.group(1)!);
    }
    return out..sort();
  }

  /// Whether [call] has an archive, without creating one.
  static bool exists(String call) {
    final p = _pathOf(call);
    return p != null && (_open.containsKey(p) || fs.file(p).existsSync());
  }

  /// The bot is gone: its archive is closed and deleted, whole.
  static Future<void> delete(String call) async {
    final p = _pathOf(call);
    if (p == null) return;
    _open.remove(p)?._dispose();
    for (final f in [p, '$p.zx-lock']) {
      try {
        if (await fs.file(f).exists()) await fs.file(f).delete();
      } catch (_) {}
    }
  }

  /// Close every open archive (a profile switch, tests).
  static void closeAll() {
    for (final a in _open.values) {
      a._dispose();
    }
    _open.clear();
  }

  void close() {
    _open.remove(path);
    _dispose();
  }

  void _dispose() {
    try {
      db.dispose();
    } catch (_) {}
  }

  ZxKvStore get _host => db.kv(hostKv);

  static Uint8List _k(String key) => Uint8List.fromList(utf8.encode(key));

  String? text(String key) {
    final v = _host.get(_k(key));
    return v == null ? null : utf8.decode(v, allowMalformed: true);
  }

  Uint8List? bytes(String key) => _host.get(_k(key));

  void putText(String key, String value) {
    if (_written[key] == value) return;
    _host.put(_k(key), Uint8List.fromList(utf8.encode(value)));
    _written[key] = value;
  }

  Map<String, dynamic>? json(String key) {
    final t = text(key);
    if (t == null) return null;
    try {
      final v = jsonDecode(t);
      return v is Map ? v.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  /// Written only when it changed: a commit is a generation of the file.
  void putJson(String key, Object value) => putText(key, jsonEncode(value));

  /// A build: the source, its module and what it uses, in one commit.
  void putBuild(String source, Uint8List module, List<String> uses) {
    _host.batch((b) {
      b.put(_k('source'), Uint8List.fromList(utf8.encode(source)));
      b.put(_k('draft'), Uint8List.fromList(utf8.encode(source)));
      b.put(_k('module'), module);
      b.put(_k('uses'), Uint8List.fromList(utf8.encode(jsonEncode(uses))));
    });
    _written
      ..['source'] = source
      ..['draft'] = source
      ..remove('uses');
  }

  void remove(String key) {
    _host.delete(_k(key));
    _written.remove(key);
  }

  bool get hasModule => _host.get(_k('module')) != null;

  /// What the module uses, as read from it when it was built.
  List<String> get uses {
    try {
      final v = jsonDecode(text('uses') ?? '[]');
      return v is List ? [for (final u in v) '$u'] : const [];
    } catch (_) {
      return const [];
    }
  }

  /// The files the script writes, inside this archive.
  ProfileStorage get files =>
      ArchiveProfileStorage(db.kv(filesKv), fileNameOf(callsign));

  /// The tables of another database at [path] (a script's own, from before
  /// a bot was one archive) copied into this one, a page of rows at a time.
  void takeTablesOf(String path) {
    const page = 500;
    final old = openStoreDb(path);
    try {
      final tables = old.select(
          "SELECT name, sql FROM zx_schema WHERE type = 'table' LIMIT 1000");
      for (final t in tables) {
        final name = '${t['name']}';
        if (touchesHost(name)) continue;
        try {
          db.execute('${t['sql']}');
        } catch (_) {
          continue; // there already
        }
        for (var at = 0;; at += page) {
          final rows = old.select('SELECT * FROM "$name" LIMIT $page OFFSET $at');
          if (rows.isEmpty) break;
          final marks = List.filled(rows.columnNames.length, '?').join(', ');
          db.execute('BEGIN');
          for (final r in rows.rows) {
            db.execute('INSERT INTO "$name" VALUES ($marks)', r);
          }
          db.execute('COMMIT');
          if (rows.length < page) break;
        }
      }
    } finally {
      old.dispose();
    }
  }

  /// Whether [sql] names the host's part (refused to a script).
  static bool touchesHost(String sql) => sql.toLowerCase().contains(hostKv);
}
