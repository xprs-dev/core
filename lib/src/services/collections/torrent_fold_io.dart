/*
 * Changes put into the list of a torrent (app docs/plan-torrents-together.md §4).
 *
 * The same code on every device: the one with the key of the torrent writes them
 * into the signed list, everybody else into a working copy of it
 * (torrent_changes_io.dart), so all of them come to the same torrent from the
 * same changes. Nothing here depends on the device, the clock or the order in
 * which changes arrived: they are given in the order they count.
 *
 * In the list itself:
 *   xprs_changes  what each change did, and the steps that take it back; also
 *                 what was found in the folder of the owner (noteFolder)
 *   xprs_by       who added a file (nothing: the owner)
 *   xprs_people   who has a role, with the key their changes are checked against
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:zx/zx.dart';

import 'collection_book_io.dart';
import 'torrent_change.dart';

/// Somebody with a role in a torrent, from [since] to [until] (ms; null: still).
typedef TorrentPerson = ({String who, TorrentRole role, String key, int since, int? until});

/// What a fold did that the device with the files has to know.
class TorrentFolded {
  final List<TorrentPast> past = [];

  /// Names that changed, `(from, to)`, and those taken out (to ''): a folder
  /// ends in '/'.
  final List<(String, String)> renamed = [];

  /// Files that were added: `(path, sha, size, who)`.
  final List<(String, String, int, String)> came = [];
}

class TorrentFold {
  TorrentFold._();

  /// A change with more files than this is not kept with the steps that take it
  /// back: they would be in the list of everybody for good.
  static const int undoMax = 2000;

  /// Rows one step on a folder reaches at most.
  static const int folderMax = 200000;

  static const String _changes = 'CREATE TABLE IF NOT EXISTS xprs_changes '
      '(id TEXT PRIMARY KEY, n INTEGER, ts INTEGER, info TEXT, undo TEXT)';
  static const String _by = 'CREATE TABLE IF NOT EXISTS xprs_by (path TEXT PRIMARY KEY, who TEXT)';
  static const String _people = 'CREATE TABLE IF NOT EXISTS xprs_people '
      '(who TEXT PRIMARY KEY, role TEXT, key TEXT, since INTEGER, until INTEGER)';

  // ── reading ──

  /// Which of [ids] are in the list already.
  static Future<Set<String>> among(XprsCollectionBook b, Iterable<String> ids) async => {
        for (final id in ids)
          if ((await b.ask('SELECT 1 FROM xprs_changes WHERE id = ? LIMIT 1', [id])).isNotEmpty) id
      };

  /// What happened to the torrent, the newest first.
  static Future<List<TorrentPast>> history(XprsCollectionBook b, {int limit = 100}) async => [
        for (final r in await b.ask(
            'SELECT info, undo IS NOT NULL FROM xprs_changes ORDER BY n DESC LIMIT ?', [limit]))
          ?_pastOf(r)
      ];

  static TorrentPast? _pastOf(List<Object?> r) {
    try {
      final j = jsonDecode('${r[0]}') as Map;
      int n(String k) => (j[k] as num?)?.toInt() ?? 0;
      String s(String k) => '${j[k] ?? ''}';
      return TorrentPast(
          id: s('id'), who: s('who'), ts: n('ts'), by: s('by'), why: s('why'), undoes: s('undoes'),
          added: n('added'), updated: n('updated'), folder: j['folder'] == true, removed: n('removed'), moved: n('moved'), described: n('described'),
          bytes: n('bytes'), skipped: n('skipped'),
          some: [for (final x in (j['some'] as List? ?? const [])) '$x'],
          canUndo: r[1] == 1 || r[1] == true);
    } catch (_) {
      return null;
    }
  }

  /// The change that takes back change [id] of this list; null when it cannot be.
  static Future<TorrentChange?> undoOf(XprsCollectionBook b, String id) async {
    final r = (await b.ask('SELECT undo FROM xprs_changes WHERE id = ? LIMIT 1', [id])).firstOrNull;
    return r == null || r[0] == null ? null : TorrentChange.decode('${r[0]}');
  }

  /// Who has, or had, a role.
  static Future<List<TorrentPerson>> people(XprsCollectionBook b) async => [
        for (final r in await b.ask('SELECT who, role, key, since, until FROM xprs_people ORDER BY who'))
          (
            who: '${r[0]}',
            role: TorrentRole.values.where((x) => x.name == r[1]).firstOrNull ?? TorrentRole.none,
            key: '${r[2] ?? ''}',
            since: (r[3] as num?)?.toInt() ?? 0,
            until: (r[4] as num?)?.toInt(),
          )
      ];

  /// Who added the file at [path]; '' the owner.
  static Future<String> addedBy(XprsCollectionBook b, String path) async =>
      '${(await b.ask('SELECT who FROM xprs_by WHERE path = ? LIMIT 1', [path])).firstOrNull?[0] ?? ''}';

  /// Everybody who added files that are in the torrent now.
  static Future<List<String>> adders(XprsCollectionBook b) async =>
      [for (final r in await b.ask('SELECT DISTINCT who FROM xprs_by LIMIT 200')) '${r[0]}'];

  // ── writing ──

  /// Writes into the history what one look at the folder of the owner did: the
  /// files it [wrote] and how many are [gone]. Called in the version that lists
  /// them, as often as that look lists some: one entry for each [id].
  ///
  /// It can be taken back while it only added files, and not the [first] ones
  /// of a torrent. An earlier content, or a file deleted from the folder, is
  /// not on this device any more.
  static Future<void> noteFolder(ZxDatabaseAsync db, String id, int ts,
      {List<CollectionWritten> wrote = const [], bool first = false, int gone = 0}) async {
    await db.execute(_changes);
    final row = (await db.execute('SELECT info, undo IS NOT NULL, undo, n FROM xprs_changes WHERE id = ? LIMIT 1', [id]))
        .rows.firstOrNull;
    final had = row == null ? null : _pastOf(row);
    final earlier = row?[2] == null ? null : TorrentChange.decode('${row![2]}');
    final back = gone > 0 || first || (row != null && earlier == null) || wrote.any((f) => f.was.isNotEmpty) ||
            wrote.length + (earlier?.steps.length ?? 0) > undoMax
        ? null
        : TorrentChange(
            [...?earlier?.steps, for (final f in wrote) TorrentStep.remove(f.path, was: f.shaHex)], undoes: id);
    final past = TorrentPast(
        id: id, who: '', ts: had?.ts ?? ts, folder: true,
        added: (had?.added ?? 0) + wrote.length,
        updated: (had?.updated ?? 0) + wrote.where((f) => f.was.isNotEmpty).length,
        removed: (had?.removed ?? 0) + gone,
        bytes: wrote.fold(had?.bytes ?? 0, (n, f) => n + f.size),
        canUndo: back != null);
    final n = row?[3] ??
        (((await db.execute('SELECT MAX(n) FROM xprs_changes')).rows.firstOrNull?[0] as num?)?.toInt() ?? 0) + 1;
    await db.execute('INSERT OR REPLACE INTO xprs_changes (id, n, ts, info, undo) VALUES (?, ?, ?, ?, ?)',
        [id, n, past.ts, jsonEncode(past.toJson()), back?.encode()]);
  }

  /// Puts [changes] into the list of [b] in this order, and [roles] as they are
  /// now, in one version signed by [signKey] ('': not signed, a working copy). One that is in it already is left
  /// out. Null when there was nothing to write.
  static Future<TorrentFolded?> fold(XprsCollectionBook b, List<TorrentChangeBy> changes,
      {required String signKey, List<TorrentPerson>? roles}) async {
    final inIt = await among(b, [for (final c in changes) c.id]);
    final todo = [for (final c in changes) if (!inIt.contains(c.id)) c];
    final had = roles == null ? null : await people(b);
    final write = roles != null && !_same(had!, roles);
    if (todo.isEmpty && !write) return null;
    // Files packed in the list (as it was done before 2027) are not rows of its
    // tables: renamed and taken out of the archive itself, after the rest.
    final packedOut = <String>[], packedTo = <(String, String)>[];
    final out = TorrentFolded();
    await b.edit<bool>(signKey, (db, g) async {
      await db.execute(_changes);
      await db.execute(_by);
      final f = _Fold(db, g, out, packedOut, packedTo);
      for (final c in todo) {
        await f.take(c);
      }
      await f.weigh();
      if (write) {
        await db.execute(_people);
        await db.execute('DELETE FROM xprs_people');
        for (final p in roles) {
          await db.execute('INSERT INTO xprs_people (who, role, key, since, until) VALUES (?, ?, ?, ?, ?)',
              [p.who, p.role.name, p.key, p.since, p.until]);
        }
      }
      return true;
    });
    for (final (from, to) in packedTo) {
      await b.rename(from, to, signKey: signKey);
    }
    if (packedOut.isNotEmpty) await b.remove(packedOut, signKey: signKey);
    return out;
  }

  static bool _same(List<TorrentPerson> a, List<TorrentPerson> b) =>
      a.length == b.length && a.toSet().containsAll(b);
}

/// A file as the list has it.
typedef _File = ({String path, String sha, int size, String list, int version, bool packed});

class _Fold {
  _Fold(this.db, this.g, this.out, this.packedOut, this.packedTo);
  final ZxDatabaseAsync db;
  final int g;
  final TorrentFolded out;
  final List<String> packedOut;
  final List<(String, String)> packedTo;
  final Map<String, ({int files, int bytes})> _grew = {};

  late TorrentChangeBy _c;

  /// Whose the files are that this change adds.
  String get _whose => _c.role.decides && _c.change.from.isNotEmpty ? _c.change.from : _c.role == TorrentRole.owner ? '' : _c.who;
  final List<TorrentStep> _undo = [];
  final Map<TorrentStepKind, int> _did = {};
  int _bytes = 0, _skipped = 0, _updated = 0;
  final List<String> _some = [];

  Future<List<List<Object?>>> _ask(String sql, List<Object?> p) async => (await db.execute(sql, p)).rows.toList();

  Future<void> take(TorrentChangeBy c) async {
    _c = c;
    _undo.clear();
    _did.clear();
    _some.clear();
    _bytes = _skipped = _updated = 0;
    for (final s in c.change.steps) {
      switch (s.kind) {
        case TorrentStepKind.add:
          await _add(s);
        case TorrentStepKind.remove:
          await _remove(s);
        case TorrentStepKind.move:
          await _move(s);
        case TorrentStepKind.describe:
          await _describe(s);
      }
    }
    for (final t in c.change.thumbs) {
      if (!out.came.any((f) => f.$2 == t.shaHex)) continue;
      await db.execute(
          'INSERT OR REPLACE INTO zx_media (sha256, kind, n, width, height, mime, data) '
          "VALUES (?, 'thumbnail', 0, ?, ?, 'image/jpeg', ?)",
          [_bytesOf(t.shaHex), t.width, t.height, t.jpg]);
    }
    final past = TorrentPast(
        id: c.id, who: c.who, ts: c.ts, by: c.by, why: c.change.why, undoes: c.change.undoes,
        added: _did[TorrentStepKind.add] ?? 0,
        updated: _updated,
        removed: _did[TorrentStepKind.remove] ?? 0,
        moved: _did[TorrentStepKind.move] ?? 0,
        described: _did[TorrentStepKind.describe] ?? 0,
        bytes: _bytes, skipped: _skipped, some: [..._some],
        canUndo: _undo.isNotEmpty && _undo.length <= TorrentFold.undoMax);
    final n = ((await _ask('SELECT MAX(n) FROM xprs_changes', const [])).firstOrNull?[0] as num?)?.toInt() ?? 0;
    await db.execute('INSERT OR REPLACE INTO xprs_changes (id, n, ts, info, undo) VALUES (?, ?, ?, ?, ?)', [
      c.id, n + 1, c.ts, jsonEncode(past.toJson()),
      past.canUndo ? TorrentChange(_undo.reversed.toList(), undoes: c.id).encode() : null,
    ]);
    out.past.add(past);
  }

  void _skip(String path, String why) {
    if (_skipped++ < 20) _some.add('$path: $why');
  }

  void _done(TorrentStepKind k, TorrentStep back) {
    _did[k] = (_did[k] ?? 0) + 1;
    if (_undo.length <= TorrentFold.undoMax) _undo.add(back);
  }

  static const String _cols = 'path, size, sha256, ph, version';
  _File _ofRow(List<Object?> r, {bool packed = false}) => (
        path: r[0] as String,
        size: (r[1] as num?)?.toInt() ?? 0,
        sha: _hexOf(r[2]),
        list: packed || r[3] == null ? '' : _hexOf(r[3]),
        version: packed ? 1 : (r[4] as num?)?.toInt() ?? 1,
        packed: packed,
      );

  /// A packed file moved or taken out in this version still is a row of zx's.
  bool _packedGone(String p) => packedOut.contains(p) || packedTo.any((m) => m.$1 == p);

  Future<_File?> _at(String path) async {
    final r = await _ask('SELECT $_cols FROM xprs_refs WHERE path = ? LIMIT 1', [path]);
    if (r.isNotEmpty) return _ofRow(r.first);
    final p = await _ask("SELECT path, size, sha256 FROM zx_files WHERE path = ? AND kind = 'file' LIMIT 1", [path]);
    return p.isEmpty || _packedGone(path) ? null : _ofRow(p.first, packed: true);
  }

  Future<List<_File>> _under(String folder) async {
    final range = [folder, '${folder.substring(0, folder.length - 1)}0'];
    return [
      for (final r in await _ask(
          'SELECT $_cols FROM xprs_refs WHERE path >= ? AND path < ? LIMIT ${TorrentFold.folderMax}', range))
        _ofRow(r),
      for (final r in await _ask(
          "SELECT path, size, sha256 FROM zx_files WHERE path >= ? AND path < ? AND kind = 'file'", range))
        if (!_packedGone(r[0] as String)) _ofRow(r, packed: true),
    ];
  }

  /// May the maker of this change touch what is at [path]?
  Future<bool> _mine(String path) async =>
      _c.role.decides ||
      (await _ask('SELECT who FROM xprs_by WHERE path = ? LIMIT 1', [path])).firstOrNull?[0] == _c.who;

  void _grow(String path, int files, int bytes) {
    if (files == 0 && bytes == 0) return;
    for (var d = _dirOf(path);; d = _dirOf(d.substring(0, d.length - 1))) {
      final w = _grew[d];
      _grew[d] = (files: (w?.files ?? 0) + files, bytes: (w?.bytes ?? 0) + bytes);
      if (d.isEmpty) return;
    }
  }

  Future<void> _put(String path, String sha, int size, String list, int version) async {
    await db.execute(
        'INSERT OR REPLACE INTO xprs_refs (path, size, sha256, since_generation, dir, version, ph) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [path, size, _bytesOf(sha), g, _dirOf(path), version, list.isEmpty ? null : _bytesOf(list)]);
    await db.execute('DELETE FROM xprs_gone WHERE path = ?', [path]);
  }

  Future<void> _drop(_File f) async {
    await db.execute('DELETE FROM xprs_refs WHERE path = ?', [f.path]);
    await db.execute('INSERT OR REPLACE INTO xprs_gone (path, generation, sha256, size) VALUES (?, ?, ?, ?)',
        [f.path, g, _bytesOf(f.sha), f.size]);
    await db.execute('DELETE FROM xprs_by WHERE path = ?', [f.path]);
  }

  Future<({String? title, String? description, List<String> tags})?> _meta(String sha) async {
    final r = (await _ask('SELECT title, description, tags FROM zx_meta WHERE sha256 = ? LIMIT 1', [_bytesOf(sha)])).firstOrNull;
    if (r == null) return null;
    var tags = const <String>[];
    try {
      tags = [for (final t in jsonDecode('${r[2] ?? '[]'}') as List) '$t'];
    } catch (_) {}
    return (title: r[0] as String?, description: r[1] as String?, tags: tags);
  }

  Future<void> _say(String path, String sha, int size, String? title, String? description, List<String> tags) async {
    String? full(String? s) => s == null || s.trim().isEmpty ? null : s.trim();
    await db.execute(
        'INSERT OR REPLACE INTO zx_meta (sha256, path, size, title, description, mime, tags) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [_bytesOf(sha), path, size, full(title), full(description), null, jsonEncode(tags)]);
  }

  Future<void> _add(TorrentStep s) async {
    final had = await _at(s.path);
    if (had?.sha == s.sha) return _skip(s.path, 'already in the torrent');
    if ((had?.sha ?? '') != s.was) {
      return _skip(s.path, had == null ? 'no longer in the torrent' : s.was.isEmpty ? 'a file with this name exists' : 'modified by a later change');
    }
    if (had != null && !await _mine(s.path)) return _skip(s.path, 'permission denied: added by another user');
    if (had != null && had.packed) return _skip(s.path, 'a file with this name exists');
    if (had == null && (await _under('${s.path}/')).isNotEmpty) return _skip(s.path, 'a folder with this name exists');
    await _put(s.path, s.sha, s.size, s.list, (had?.version ?? 0) + 1);
    if (_whose.isNotEmpty) await db.execute('INSERT OR REPLACE INTO xprs_by (path, who) VALUES (?, ?)', [s.path, _whose]);
    if (s.title != null || s.description != null || s.tags != null) {
      await _say(s.path, s.sha, s.size, s.title, s.description, s.tags ?? const []);
    }
    _grow(s.path, had == null ? 1 : 0, s.size - (had?.size ?? 0));
    _bytes += s.size;
    if (had != null) _updated++;
    out.came.add((s.path, s.sha, s.size, _whose));
    _done(
        s.kind,
        had == null
            ? TorrentStep.remove(s.path, was: s.sha)
            : TorrentStep.add(s.path, sha: had.sha, size: had.size, list: had.list, was: s.sha));
  }

  Future<void> _remove(TorrentStep s) async {
    final one = s.folder ? null : await _at(s.path);
    if (!s.folder && (one == null || one.sha != s.was)) {
      return _skip(s.path, one == null ? 'no longer in the torrent' : 'modified by a later change');
    }
    final some = one != null ? [one] : await _under(s.path);
    if (some.isEmpty) return _skip(s.path, 'no longer in the torrent');
    var all = true;
    for (final f in some) {
      if (!await _mine(f.path)) {
        all = false;
        _skip(f.path, 'permission denied: added by another user');
        continue;
      }
      final m = await _meta(f.sha);
      if (f.packed) {
        packedOut.add(f.path);
      } else {
        await _drop(f);
        _grow(f.path, -1, -f.size);
      }
      if ((await _ask('SELECT 1 FROM xprs_refs WHERE sha256 = ? LIMIT 1', [_bytesOf(f.sha)])).isEmpty) {
        await db.execute('DELETE FROM zx_meta WHERE sha256 = ?', [_bytesOf(f.sha)]);
      }
      if (!s.folder || !_c.role.decides) out.renamed.add((f.path, ''));
      _done(
          s.kind,
          TorrentStep.add(f.path,
              sha: f.sha, size: f.size, list: f.list, title: m?.title, description: m?.description, tags: m?.tags));
    }
    if (s.folder && all && _c.role.decides) out.renamed.add((s.path, ''));
  }

  Future<void> _move(TorrentStep s) async {
    final one = s.folder ? null : await _at(s.path);
    if (!s.folder && (one == null || one.sha != s.was)) {
      return _skip(s.path, one == null ? 'no longer in the torrent' : 'modified by a later change');
    }
    final some = one != null ? [one] : await _under(s.path);
    if (some.isEmpty) return _skip(s.path, 'no longer in the torrent');
    var all = true;
    for (final f in some) {
      final to = s.folder ? '${s.to}${f.path.substring(s.path.length)}' : s.to;
      final why = !await _mine(f.path)
          ? 'permission denied: added by another user'
          : await _at(to) != null
              ? 'a file named $to exists'
              : null;
      if (why != null) {
        all = false;
        _skip(f.path, why);
        continue;
      }
      final by = (await _ask('SELECT who FROM xprs_by WHERE path = ? LIMIT 1', [f.path])).firstOrNull?[0];
      if (f.packed) {
        packedTo.add((f.path, to));
      } else {
        await _put(to, f.sha, f.size, f.list, f.version);
        await _drop(f);
        _grow(f.path, -1, -f.size);
        _grow(to, 1, f.size);
      }
      if (by != null) await db.execute('INSERT OR REPLACE INTO xprs_by (path, who) VALUES (?, ?)', [to, by]);
      await db.execute('UPDATE zx_meta SET path = ? WHERE sha256 = ? AND path = ?', [to, _bytesOf(f.sha), f.path]);
      if (!s.folder) out.renamed.add((f.path, to));
      _done(s.kind, TorrentStep.move(to, f.path, was: f.sha));
    }
    if (!s.folder) return;
    // The whole folder, or each file that did move.
    if (all) {
      out.renamed.add((s.path, s.to));
    } else {
      for (final u in _undo) {
        if (u.kind == TorrentStepKind.move && u.to.startsWith(s.path)) out.renamed.add((u.to, u.path));
      }
    }
  }

  Future<void> _describe(TorrentStep s) async {
    final f = await _at(s.path);
    if (f == null || f.sha != s.was) {
      return _skip(s.path, f == null ? 'no longer in the torrent' : 'modified by a later change');
    }
    if (!await _mine(s.path)) return _skip(s.path, 'permission denied: added by another user');
    final m = await _meta(f.sha);
    await _say(s.path, f.sha, f.size, s.title ?? m?.title, s.description ?? m?.description, s.tags ?? m?.tags ?? const []);
    _done(
        s.kind,
        TorrentStep.describe(s.path,
            was: f.sha, title: m?.title ?? '', description: m?.description ?? '', tags: m?.tags ?? const []));
  }

  /// The folders: how many files and bytes each has now.
  Future<void> weigh() async {
    for (final MapEntry(key: d, value: n) in _grew.entries) {
      final parent = d.isEmpty ? null : _dirOf(d.substring(0, d.length - 1));
      await db.execute('INSERT OR IGNORE INTO xprs_dirs (dir, parent, name, files, bytes) VALUES (?, ?, ?, 0, 0)',
          [d, parent, d.isEmpty ? '' : d.substring(parent!.length, d.length - 1)]);
      await db.execute('UPDATE xprs_dirs SET files = files + ?, bytes = coalesce(bytes, 0) + ? WHERE dir = ?',
          [n.files, n.bytes, d]);
      if (d.isNotEmpty) await db.execute('DELETE FROM xprs_dirs WHERE dir = ? AND files <= 0', [d]);
    }
    _grew.clear();
  }

  static String _dirOf(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i + 1);
  }

  static String _hexOf(Object? v) => v is List
      ? [for (final b in v) (b as int).toRadixString(16).padLeft(2, '0')].join()
      : '${v ?? ''}'.toLowerCase();

  static Uint8List _bytesOf(String hex) => Uint8List.fromList(
      [for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}
