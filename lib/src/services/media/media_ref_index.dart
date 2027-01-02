/*
 * media_ref_index — what the conversation said about a file, by hash.
 *
 * A `file:` reference names bytes and nothing else. What lets a receiver
 * decide whether to fetch, what to call the thing, and which original a
 * preview stands for, was said in the packets around it: the `size:` and
 * `name:` on the message (XPRS.md 7.7.1, 7.7.7), and the companion
 * `t:file r:<message id>` describing the full-resolution original of a
 * preview. Those packets go by; the reference is rendered again a week later.
 * So the core keeps the few words that matter, keyed on the hash.
 *
 * A profile store (encrypted with the profile) like [XprsFileAcl]: what was shared with this
 * profile is this profile's business. Every read is a primary-key lookup, so
 * it is safe on the caller's isolate (docs/architecture.md §2).
 */

import 'dart:async';

import '../../storage/store_db.dart';
import 'package:reticulum/reticulum.dart';
import '../xprs/xprs_inline_file.dart';
import '../xprs/xprs_packet.dart';

/// A file a message says it carries, before and after it is described.
class MediaAttachment {
  const MediaAttachment({
    required this.msg,
    required this.size,
    required this.name,
    required this.from,
    required this.file,
  });

  /// The message's identifier (section 5).
  final String msg;
  final int? size;
  final String? name;
  final String from;

  /// The file, once a `t:file r:<msg>` named it; null until then.
  final MediaRef? file;
}

/// What is known about one referenced file.
class MediaRefInfo {
  const MediaRefInfo({
    required this.sha,
    required this.size,
    required this.name,
    required this.ext,
    required this.from,
    required this.msg,
    required this.role,
  });

  /// 43-char base64url sha.
  final String sha;
  final int? size;
  final String? name;
  final String ext;

  /// The callsign that shared it.
  final String from;

  /// §5 identifier of the message that carried it (`carried`) or that a
  /// `t:file r:` description named (`original`).
  final String msg;

  /// `carried` — the message's own `file:`; `original` — named by a
  /// companion `t:file r:` as the full-resolution file behind a preview.
  final String role;
}

class MediaRefIndex {
  MediaRefIndex._();
  static final MediaRefIndex instance = MediaRefIndex._();

  ZxSqlDb? _db;
  bool get ready => _db != null;

  /// Told when a `t:file r:` named the original behind the preview a message
  /// carries, with the preview's hash: a bubble already drawing the preview
  /// learns there is an original to show instead (wired to
  /// [MediaFetch.noteDescribed]). Nothing is said when the message is not
  /// held yet; whoever draws it later reads [originalOf].
  void Function(String carriedSha)? onOriginal;

  void init(String path) {
    close();
    final db = openStoreDb(path);
    db.execute('''
      CREATE TABLE IF NOT EXISTS media_refs(
        sha   TEXT PRIMARY KEY,
        size  INTEGER,
        name  TEXT,
        ext   TEXT NOT NULL,
        fromc TEXT NOT NULL,
        msg   TEXT NOT NULL,
        role  TEXT NOT NULL,
        ts    INTEGER NOT NULL
      )''');
    db.execute(
        'CREATE INDEX IF NOT EXISTS media_refs_msg ON media_refs(msg, role)');
    // A message that says it carries a file (`size:`, `name:`) without
    // naming it yet: what its sender could not describe when it was said
    // (a file another network still holds). Its `t:file r:` describes it
    // once somebody has it (7.7.7).
    db.execute('CREATE TABLE IF NOT EXISTS media_undescribed('
        'msg TEXT PRIMARY KEY, size INTEGER, name TEXT, fromc TEXT NOT NULL, '
        'ts INTEGER NOT NULL)');
    _db = db;
  }

  /// What was said of files and is not on disk yet, by hash, and the last thing
  /// written of each: written together half a second after the first. Each was
  /// a commit of its own inside the taking in of a packet, and most said again
  /// what stood there (TANK2, 2027-01-02, app performance.md 8.69).
  final Map<String, List<Object?>> _waiting = {};
  final Map<String, String> _said = {};
  static const int _saidMax = 1024;
  Timer? _write;

  /// Write what waits. A read that could miss it calls this first.
  void flush() {
    _write?.cancel();
    _write = null;
    final db = _db;
    if (db == null || _waiting.isEmpty) return;
    final rows = _waiting.values.toList();
    _waiting.clear();
    try {
      db.transaction(() {
        for (final r in rows) {
          db.execute(
              'INSERT INTO media_refs(sha,size,name,ext,fromc,msg,role,ts) '
              'VALUES(?,?,?,?,?,?,?,?) '
              'ON CONFLICT(sha) DO UPDATE SET '
              'size=COALESCE(excluded.size,size), name=COALESCE(excluded.name,name), '
              'msg=excluded.msg, role=excluded.role, ts=excluded.ts',
              r);
        }
      });
    } catch (_) {
      _said.clear(); // said again, it is written again
      return;
    }
    final tell = onOriginal;
    if (tell == null) return;
    for (final r in rows) {
      if (r[6] != 'original') continue;
      try {
        final c = db.select(
            'SELECT sha FROM media_refs '
            "WHERE msg=? AND role='carried' AND sha<>? LIMIT 1",
            [r[5], r[0]]);
        if (c.isNotEmpty) tell(c.first['sha'] as String);
      } catch (_) {}
    }
  }

  void close() {
    flush();
    _said.clear();
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }

  /// Remember what a packet said about a file. A `t:message` with `file:`
  /// records the file it carries; a `t:file` with `r:` (and no chunk bytes)
  /// records the original it describes for that message. Anything else is
  /// ignored, so this is safe to call for every admitted packet.
  void note(XprsPacket p, {required String msgId}) {
    final db = _db;
    if (db == null) return;
    final fileVal = p['file'];
    if (fileVal == null || fileVal.isEmpty) {
      _noteUndescribed(db, p, msgId);
      return;
    }
    final ref = MediaRef.parse('file:$fileVal');
    if (ref == null) return;
    String role;
    String msg;
    // A status carries a picture exactly as a message does (XPRS.md 7.7.7,
    // section 27): its size is what a screen decides with, and its companion
    // `t:file r:` names the original the same way.
    if (p.type == 'message' || p.type == 'status') {
      role = 'carried';
      msg = msgId;
    } else if (p.type == 'file' && p.has('r') && !xprsIsInlineChunk(p)) {
      role = 'original';
      msg = (p['r'] ?? '').trim().toLowerCase();
      if (msg.isEmpty) return;
    } else {
      return;
    }
    final size = _bytes(p['size']);
    final name = p['name']?.trim();
    final what = '$size|$name|$msg|$role';
    if (_said.remove(ref.sha256) case final was?) {
      _said[ref.sha256] = what;
      if (was == what) return;
    } else {
      if (_said.length >= _saidMax) _said.remove(_said.keys.first);
      _said[ref.sha256] = what;
    }
    // One said twice before the write: the later words, and what only the
    // earlier had.
    final before = _waiting[ref.sha256];
    _waiting[ref.sha256] = [
      ref.sha256,
      size ?? before?.elementAt(1),
      (name == null || name.isEmpty) ? before?.elementAt(2) : name,
      ref.ext,
      (p['f'] ?? '').trim().toUpperCase(),
      msg,
      role,
      DateTime.now().millisecondsSinceEpoch,
    ];
    _write ??= Timer(const Duration(milliseconds: 500), flush);
  }

  void _noteUndescribed(ZxSqlDb db, XprsPacket p, String msgId) {
    if (p.type != 'message' || msgId.isEmpty) return;
    final size = _bytes(p['size']);
    if (size == null) return;
    try {
      db.execute(
          'INSERT OR REPLACE INTO media_undescribed(msg,size,name,fromc,ts) '
          'VALUES(?,?,?,?,?)',
          [
            msgId,
            size,
            p['name']?.trim(),
            (p['f'] ?? '').trim().toUpperCase(),
            DateTime.now().millisecondsSinceEpoch,
          ]);
    } catch (_) {}
  }

  /// The file message [msgId] says it carries without naming it: its size
  /// and name, and the file itself once a `t:file r:` described it (7.7.7).
  /// Null when the message said no such thing.
  MediaAttachment? attachmentOf(String msgId) {
    final db = _db;
    if (db == null || msgId.isEmpty) return null;
    flush();
    try {
      final r = db.select(
          'SELECT size,name,fromc FROM media_undescribed WHERE msg=? LIMIT 1',
          [msgId]);
      if (r.isEmpty) return null;
      final o = db.select(
          'SELECT sha,ext FROM media_refs '
          "WHERE msg=? AND role='original' LIMIT 1",
          [msgId]);
      return MediaAttachment(
          msg: msgId,
          size: r.first['size'] as int?,
          name: r.first['name'] as String?,
          from: r.first['fromc'] as String,
          file: o.isEmpty
              ? null
              : MediaRef.parse('file:${o.first['sha']}.${o.first['ext']}'));
    } catch (_) {
      return null;
    }
  }

  /// The messages from callsigns starting with [fromPrefix] that carry a
  /// file without naming it, newest first, at most [max]: each with the
  /// file once it was described.
  List<MediaAttachment> undescribed({String fromPrefix = '', int max = 500}) {
    final db = _db;
    if (db == null) return const [];
    flush();
    try {
      return [
        for (final r in db.select(
            'SELECT u.msg AS msg, u.size AS size, u.name AS name, '
            'u.fromc AS fromc, o.sha AS sha, o.ext AS ext '
            'FROM media_undescribed u LEFT JOIN media_refs o '
            "ON o.msg = u.msg AND o.role = 'original' "
            'WHERE u.fromc LIKE ? ORDER BY u.ts DESC LIMIT ?',
            ['$fromPrefix%', max]))
          MediaAttachment(
              msg: r['msg'] as String,
              size: r['size'] as int?,
              name: r['name'] as String?,
              from: r['fromc'] as String,
              file: r['sha'] == null
                  ? null
                  : MediaRef.parse('file:${r['sha']}.${r['ext']}'))
      ];
    } catch (_) {
      return const [];
    }
  }

  /// What is known about [sha] (43-char base64url or 64-hex). Null when the
  /// hash was never described — an old message with only a `sz:` hint, say.
  MediaRefInfo? describe(String sha) {
    final db = _db;
    if (db == null) return null;
    final key = sha.length == 64 ? MediaRef.hexToB64u(sha) : sha;
    if (key == null) return null;
    if (_waiting.containsKey(key)) flush();
    try {
      final rows = db.select(
          'SELECT sha,size,name,ext,fromc,msg,role FROM media_refs '
          'WHERE sha=? LIMIT 1',
          [key]);
      if (rows.isEmpty) return null;
      return _row(rows.first);
    } catch (_) {
      return null;
    }
  }

  /// The full-resolution original a preview stands for: the `original` the
  /// same message's `t:file r:` named. Null when the message carried the file
  /// itself.
  MediaRefInfo? originalOf(String previewSha) {
    final db = _db;
    if (db == null) return null;
    flush();
    final carried = describe(previewSha);
    if (carried == null || carried.role != 'carried' || carried.msg.isEmpty) {
      return null;
    }
    try {
      final rows = db.select(
          'SELECT sha,size,name,ext,fromc,msg,role FROM media_refs '
          "WHERE msg=? AND role='original' AND sha<>? LIMIT 1",
          [carried.msg, carried.sha]);
      if (rows.isEmpty) return null;
      return _row(rows.first);
    } catch (_) {
      return null;
    }
  }

  static MediaRefInfo _row(ZxRow r) => MediaRefInfo(
        sha: r['sha'] as String,
        size: r['size'] as int?,
        name: r['name'] as String?,
        ext: r['ext'] as String,
        from: r['fromc'] as String,
        msg: r['msg'] as String,
        role: r['role'] as String,
      );

  /// `size:` is a quantity with a unit (§15.9); on the wire for files it is
  /// bytes, with `kB`/`MB` tolerated. Null when absent or unreadable.
  static int? _bytes(String? v) {
    if (v == null || v.isEmpty) return null;
    final m = RegExp(r'^(\d+)\s*([kKmMgG]?)[bB]?$').firstMatch(v.trim());
    if (m == null) return null;
    final n = int.tryParse(m.group(1)!);
    if (n == null) return null;
    switch (m.group(2)!.toLowerCase()) {
      case 'k':
        return n * 1000;
      case 'm':
        return n * 1000 * 1000;
      case 'g':
        return n * 1000 * 1000 * 1000;
      default:
        return n;
    }
  }
}
