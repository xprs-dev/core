/*
 * TelegramArchive: everything the Telegram bridge brought in, in one zx
 * file, a private collection (core/docs/plan-collections.md §2e) of its own.
 *
 * - One file holds the conversations and their files: the chats, the
 *   people, every message as a row, and every photo or file ONCE, keyed by
 *   its SHA-256. A message names its file by hash; a post forwarded to ten
 *   groups is ten rows and one file (Telegram's own file id is remembered
 *   too, so a forward is not even fetched twice).
 * - Files are stored in 256 KiB pieces (MediaArchive.partSize) of a
 *   numbered blob, written once as they arrive (a file of any size is never
 *   whole in memory); `media` names each blob by its SHA-256 when it is
 *   whole. The same bytes come twice: the second blob is dropped.
 * - It is a collection by format: the descriptor entry, the catalog
 *   (`xprs_refs`: a path per file, by reference to its hash) and `zx_meta`
 *   (name, caption, chat, topic, author), signed by the collection's own key
 *   at every commit, encrypted with the profile like every store.
 * - One writer, on a worker of its own (`tg-archive`, the core's
 *   StoreWorker): it hashes, cuts and writes what this isolate hands it,
 *   one part at a time;
 *   messages are gathered and written in one commit per burst. Its time
 *   is counted (`drainCost`, performance.md 8.1).
 * - Read on this isolate, read-only, for the screens: it is a MediaHolder,
 *   so a chat bubble shows a Telegram picture from here with no copy in the
 *   media store.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart'
    show MediaArchive, MediaHolder, MediaMeta;
import 'package:zx/zx.dart';
import 'package:zx/zxdb.dart';

import '../../../storage/store_db.dart'
    show storeBlockCacheBytes, storeRunMemoryBytes, storeTxnMemoryBytes;
import '../../../storage/store_worker.dart';
import '../../../util/digest_sink.dart';
import '../../log_service.dart';

/// One message as the archive keeps it.
class TelegramArchivedMessage {
  const TelegramArchivedMessage({
    required this.chat,
    required this.id,
    required this.date,
    this.topic,
    this.author = '',
    this.authorName = '',
    this.text = '',
    this.replyTo,
    this.out = false,
    this.fileSha = '',
    this.wire = '',
    this.mid = '',
  });

  /// `u<id>`, `c<id>` or `ch<id>`.
  final String chat;
  final int id;
  final DateTime date;
  final int? topic;
  final String author;
  final String authorName;
  final String text;
  final int? replyTo;
  final bool out;

  /// The SHA-256 (base64url) of the file it carries, '' for none.
  final String fileSha;

  /// Its identifier in XPRS (section 5): how a request names it.
  final String mid;

  /// The packet it was said as, to say it again the same.
  final String wire;
}

/// What [TelegramArchive.clear] did: the bytes freed, the files deleted,
/// and the conversations (chat, topic) whose messages went.
class TelegramCleared {
  const TelegramCleared(this.freed, this.files, this.talk);
  final int freed;
  final int files;
  final List<(String, int?)> talk;
}

class TelegramArchive implements MediaHolder {
  TelegramArchive._(this.path, this._secret, this._signer);

  /// Where it lives.
  final String path;
  final String? _secret;
  final Uint8List _signer;

  ZxSqlDb? _reader;
  bool _unreadable = false;

  /// The collection's name, and its descriptor entry (the collection
  /// book's, collection_book_io.dart).
  static const name = 'Telegram';
  static const _descriptor = '.collection.json';

  static const _schema = [
    // Files, once each, by hash; their bytes in 256 KiB pieces of a blob,
    // written once as they arrive (the hash is known only at the end).
    'CREATE TABLE IF NOT EXISTS media (sha256 TEXT PRIMARY KEY, blob INTEGER, '
        'sha1 TEXT, ext TEXT, mime TEXT, name TEXT, size INTEGER, '
        'first_seen INTEGER)',
    'CREATE TABLE IF NOT EXISTS media_part (blob INTEGER, n INTEGER, '
        'data BLOB, PRIMARY KEY (blob, n))',
    // Telegram's id of a photo or document, to its hash.
    'CREATE TABLE IF NOT EXISTS tg_file_ids (tg TEXT PRIMARY KEY, sha256 TEXT)',
    'CREATE TABLE IF NOT EXISTS tg_messages (chat TEXT, id INTEGER, '
        'topic INTEGER, date INTEGER, author TEXT, author_name TEXT, '
        'text TEXT, reply_to INTEGER, out INTEGER, sha256 TEXT, '
        'PRIMARY KEY (chat, id))',
    'CREATE INDEX IF NOT EXISTS tg_messages_file ON tg_messages (sha256)',
    'CREATE INDEX IF NOT EXISTS tg_messages_at ON tg_messages (chat, topic, date)',
    'CREATE TABLE IF NOT EXISTS tg_chats (chat TEXT PRIMARY KEY, kind TEXT, '
        'title TEXT)',
    'CREATE TABLE IF NOT EXISTS tg_people (person TEXT PRIMARY KEY, name TEXT)',
    // The collection's catalog (XprsCollectionBook's): files by reference.
    'CREATE TABLE IF NOT EXISTS xprs_refs (path TEXT PRIMARY KEY, '
        'size INTEGER, sha256 BLOB, since_generation INTEGER, dir TEXT)',
    'CREATE INDEX IF NOT EXISTS xprs_refs_sha ON xprs_refs (sha256)',
    'CREATE INDEX IF NOT EXISTS xprs_refs_dir ON xprs_refs (dir, path)',
  ];

  /// Opens the archive at [path], making it when it is not there yet.
  /// [secret]: the profile's store secret for this path (null: a plain
  /// profile). [signKey]: the collection's own secret key (hex or nsec).
  static Future<TelegramArchive> open(String path,
      {String? secret, required String signKey}) async {
    final a = TelegramArchive._(path, secret, parseSecretKey(signKey));
    if (!await File(path).exists()) {
      await File(path).parent.create(recursive: true);
      await a._describe();
    }
    final w = await startStoreWorker(path, secret, _makeWriter,
        name: 'tg-archive');
    final opened = w == null ? null : await w.call('open', hexOf(a._signer));
    if (opened is! List || opened.first != true) {
      w?.close();
      throw StateError('the Telegram archive would not open');
    }
    a._w = w;
    await a._readSizes();
    return a;
  }

  /// A new archive, made a collection: the descriptor entry the collection
  /// book writes, signed by the collection's key.
  Future<void> _describe() async {
    final tmp = await Directory.systemTemp.createTemp('xprs_tg_');
    try {
      final d = File('${tmp.path}/collection.json');
      await d.writeAsString(jsonEncode({
        'format': 'xprs-collection/1',
        'name': name,
        'description': 'Telegram, as this device received it',
      }));
      final z = await ZxArchive.create(
          path, [ZxSource(d.path, storedAs: _descriptor)],
          // The password is a random 256-bit key already: no stretching.
          // zx's default (scrypt N=2^15, 32 MiB) is written into the file
          // and paid by every open on every isolate (about 270 ms on a
          // desktop, the first read on the isolate that draws included).
          options: ZxOptions(
              signKey: hexOf(_signer),
              password: _secret,
              switches: const {'kdf': '10'}));
      await z.close();
    } catch (e) {
      // A collection without its descriptor still keeps everything.
      LogService.instance.add('Telegram archive: no descriptor ($e)');
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  /// A new secret key for the collection (hex).
  static String newKey() => hexOf(generateSecretKey());

  static String hexOf(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  /// The reader for this isolate: read only, never a commit, never a
  /// compaction (the history is signed).
  ZxSqlDb? _read() {
    if (_reader != null) return _reader;
    // Not readable: not tried again on every lookup, only once the writer
    // has written again.
    if (_unreadable) return null;
    try {
      // Small caches: it answers keyed lookups and reads a picture's pieces
      // once, on the screens' isolate.
      return _reader = ZxSqlDb.open(path,
          password: _secret,
          readOnly: true,
          create: false,
          scryptLog2N: 1,
          pageCacheBytes: 1 << 20,
          blockCacheBytes: 1 << 20);
    } catch (e) {
      LogService.instance.add('Telegram archive: not readable ($e)');
      _unreadable = true;
      return null;
    }
  }

  // ── reading ─────────────────────────────────────────────────────────────

  /// The chat and Telegram id of the message XPRS knows as [mid] (section
  /// 5), or null.
  (String, int)? messageOf(String mid) {
    final db = _read();
    if (db == null || mid.isEmpty) return null;
    try {
      final r = db.select(
          'SELECT chat, id FROM tg_messages WHERE mid = ? LIMIT 1', [mid]);
      return r.isEmpty ? null : (r.first['chat'] as String, r.first['id'] as int);
    } catch (_) {
      return null; // written before identifiers were kept
    }
  }

  /// The packet Telegram message [id] of [chat] was said as, or null.
  String? wireOf(String chat, int id) {
    for (final m in _pending) {
      if (m.chat == chat && m.id == id && m.wire.isNotEmpty) return m.wire;
    }
    final db = _read();
    if (db == null) return null;
    try {
      final r = db.select(
          'SELECT wire FROM tg_messages WHERE chat = ? AND id = ? LIMIT 1',
          [chat, id]);
      final w = r.isEmpty ? null : r.first['wire'] as String?;
      return w == null || w.isEmpty ? null : w;
    } catch (_) {
      return null; // written before packets were kept
    }
  }

  /// The packets [chat] was said as, newest first, at most [max], with each
  /// message's id and whether it was our own. [topic]: in a group split into
  /// topics, that topic's (1, the General one, includes messages with none);
  /// null for a chat without topics. Read on the archive's worker, after
  /// every write queued before it: never on the isolate that draws.
  Future<List<(int, String, bool)>> saidOf(String chat, int? topic,
      {int max = 50}) async {
    try {
      final rows = await _call('said', [chat, topic, max]) as List;
      return [
        for (final r in rows.cast<List>())
          (r[0] as int, r[1] as String, r[2] as bool)
      ];
    } catch (_) {
      return const []; // closed, or written before packets were kept
    }
  }

  /// What [chat] said as the archive keeps it, newest first, at most [max],
  /// for a page to read: `(author name, text, ms, our own, topic)`. [topic]
  /// as in [saidOf]; null reads the whole chat. On the worker too.
  Future<List<(String, String, int, bool, int?)>> keptOf(String chat,
      int? topic, {int max = 30}) async {
    try {
      final rows = await _call('kept', [chat, topic, max]) as List;
      return [
        for (final r in rows.cast<List>())
          (r[0] as String, r[1] as String, r[2] as int, r[3] as bool,
              r[4] as int?)
      ];
    } catch (_) {
      return const [];
    }
  }

  /// `AND ...` for [topic] (see [saidOf]) and its parameters.
  static (String, List<Object?>) _topicWhere(int? topic) => topic == null
      ? ('', const [])
      : topic == 1
          ? (' AND (topic IS NULL OR topic = 1)', const [])
          : (' AND topic = ?', [topic]);

  /// The token (`file:<sha256>.<ext>`) of the file Telegram knows as [tg]
  /// (`photo.<id>` / `document.<id>`), when it is kept already.
  String? tokenOfTelegram(String tg) {
    final db = _read();
    if (db == null) return null;
    final r = db.select(
        'SELECT m.sha256 AS s, m.ext AS e FROM tg_file_ids t '
        'JOIN media m ON m.sha256 = t.sha256 WHERE t.tg = ? LIMIT 1',
        [tg]);
    if (r.isEmpty) return null;
    return 'file:${r.first['s']}.${r.first['e']}';
  }

  /// How many files it keeps, and their bytes (counted once, then again
  /// only after a file was kept).
  (int, int) fileCount() => _count ??= _countNow();
  (int, int)? _count;

  (int, int) _countNow() {
    final db = _read();
    if (db == null) return (0, 0);
    final r = db.select(
        'SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS b FROM media LIMIT 1');
    return r.isEmpty ? (0, 0) : (r.first['n'] as int, r.first['b'] as int);
  }

  /// How many messages name the file [sha] (base64url SHA-256).
  int messagesWith(String sha) {
    final db = _read();
    if (db == null) return 0;
    final r = db.select(
        'SELECT COUNT(*) AS n FROM tg_messages WHERE sha256 = ?', [sha]);
    return r.isEmpty ? 0 : r.first['n'] as int;
  }

  /// The messages of [chat] kept here, newest first, at most [max].
  List<Map<String, Object?>> messagesOf(String chat, {int max = 50}) {
    final db = _read();
    if (db == null) return const [];
    return [
      for (final r in db.select(
          'SELECT * FROM tg_messages WHERE chat = ? ORDER BY id DESC LIMIT ?',
          [chat, max]))
        {for (final c in r.keys) c: r[c]}
    ];
  }

  /// The size of every file it keeps, by hash, read on the worker. Each file
  /// a peer asks this device for is asked here too, nearly always for nothing:
  /// the first such ask opened the archive on the thread that draws (114 ms,
  /// TANK2, app performance.md 8.69). Null: not read, or too many to hold.
  Map<String, int>? _sizes;
  static const _sizesMax = 100000;

  Future<void> _readSizes() async {
    try {
      final m = await _call('sizes', _sizesMax + 1) as Map;
      _sizes = m.length > _sizesMax ? null : m.cast<String, int>();
    } catch (_) {
      _sizes = null; // asked of the file, as before
    }
  }

  @override
  int? sizeOf(String key) {
    final sizes = _sizes;
    if (sizes != null) return sizes[key];
    final db = _read();
    if (db == null) return null;
    final r = db.select('SELECT size FROM media WHERE sha256 = ? LIMIT 1', [key]);
    return r.isEmpty ? null : r.first['size'] as int;
  }

  @override
  MediaMeta? metaOf(String key) {
    if (_sizes?.containsKey(key) == false) return null;
    final db = _read();
    if (db == null) return null;
    final r = db.select(
        'SELECT sha1, ext, name, size, first_seen FROM media '
        'WHERE sha256 = ? LIMIT 1',
        [key]);
    if (r.isEmpty) return null;
    final row = r.first;
    final seen = (row['first_seen'] as int?) ?? 0;
    final name = row['name'] as String?;
    return MediaMeta(
        sha256: key,
        sha1: row['sha1'] as String?,
        ext: (row['ext'] as String?) ?? '',
        name: (name == null || name.isEmpty) ? null : name,
        size: row['size'] as int,
        firstSeenMs: seen,
        lastSeenMs: seen,
        hasScreenshot: false);
  }

  @override
  Uint8List? readRange(String key, int offset, int length) {
    if (_sizes?.containsKey(key) == false) return null;
    final db = _read();
    if (db == null || offset < 0 || length <= 0) return null;
    final row = db.select('SELECT size, blob FROM media WHERE sha256 = ? LIMIT 1', [key]);
    if (row.isEmpty) return null;
    final size = row.first['size'] as int, blob = row.first['blob'] as int;
    if (offset >= size) return null;
    const part = MediaArchive.partSize;
    final end = (offset + length).clamp(0, size);
    final out = BytesBuilder(copy: false);
    for (final r in db.select(
        'SELECT n, data FROM media_part WHERE blob = ? AND n >= ? AND n <= ? '
        'ORDER BY n',
        [blob, offset ~/ part, (end - 1) ~/ part])) {
      final base = (r['n'] as int) * part;
      final data = r['data'] as Uint8List;
      final from = (offset - base).clamp(0, data.length);
      final to = (end - base).clamp(0, data.length);
      if (to > from) out.add(Uint8List.sublistView(data, from, to));
    }
    return out.takeBytes();
  }

  // ── writing: one worker isolate ─────────────────────────────────────────

  StoreWorker? _w;

  /// Per-minute counters (performance.md 8.1): files and bytes kept, and the
  /// worker's own time, drained into the host's `perf:` line.
  static int keptFiles = 0, keptBytes = 0, _workerUs = 0;
  static Map<String, int> drainCost() {
    final m = {'files': keptFiles, 'bytes': keptBytes, 'workerMs': _workerUs ~/ 1000};
    keptFiles = keptBytes = _workerUs = 0;
    return m;
  }

  /// One operation on the worker: its answer, or a StateError when it
  /// failed or the worker is gone. Answers come as `[result, micros]`.
  Future<Object?> _call(String op, [Object? arg]) async {
    final w = _w;
    if (w == null || !w.alive) throw StateError('the Telegram archive is closed');
    final r = await w.call(op, arg);
    if (r is! List || r.length != 2) throw StateError('$op failed');
    _workerUs += r[1] as int;
    return r[0];
  }

  Future<void> _tail = Future<void>.value();

  /// Runs [op] after every write queued before it (one file at a time).
  Future<T> _serial<T>(Future<T> Function() op) {
    final run = _tail.then((_) => op());
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Keeps one file: [source] hands its bytes over piece by piece (it
  /// returns false when the file could not be had whole). Stored once by its
  /// SHA-256 whatever else already named it; [tg] remembered for it. Answers
  /// the token, or null when nothing was kept.
  ///
  /// The bytes go to the worker one part at a time, the next only once the
  /// last is written: the worker hashes, cuts and writes; this isolate only
  /// passes them on.
  ///
  /// [path] is where the collection lists it (chat/topic/date-name), and
  /// [tags] what the collection says of it.
  Future<String?> keep({
    required String tg,
    required String ext,
    required String name,
    required String mime,
    required String path,
    String caption = '',
    List<String> tags = const [],
    required Future<bool> Function(Future<bool> Function(Uint8List part) onPart)
        source,
  }) =>
      _serial(() async {
        final had = tokenOfTelegram(tg);
        if (had != null) return had;
        try {
          await _call('begin');
        } catch (e) {
          LogService.instance.add('Telegram archive: a file not kept ($e)');
          return null;
        }
        var whole = false;
        try {
          whole = await source((b) async {
            await _call('part', b);
            return true;
          });
        } catch (e) {
          LogService.instance.add('Telegram archive: a file failed ($e)');
        }
        if (!whole) {
          LogService.instance.add('Telegram archive: a file came short, not kept');
        }
        Object? r;
        try {
          r = await _call('end', [
            whole, tg, ext, name, mime, path, caption, jsonEncode(tags),
          ]);
        } catch (e) {
          LogService.instance.add('Telegram archive: a file not kept ($e)');
        }
        if (r is! List) return null;
        _count = null;
        _unreadable = false;
        keptFiles++;
        keptBytes += r[1] as int;
        final token = r[0] as String;
        // Here now: whoever waits for it (a bubble) is told, as when bytes
        // land in the media store.
        final dot = token.lastIndexOf('.');
        _sizes?[token.substring(5, dot)] = r[1] as int;
        MediaArchive.holderPut(
            token.substring(5, dot), r[1] as int, token.substring(dot + 1));
        return token;
      });

  final List<TelegramArchivedMessage> _pending = [];
  final Map<String, (String, String)> _chats = {};
  final Map<String, String> _people = {};
  Timer? _flushSoon;

  /// Keeps a message; written with the others of its burst, in one commit
  /// two seconds after the first (or at once past 200).
  void noteMessage(TelegramArchivedMessage m) {
    _pending.add(m);
    if (_pending.length >= 200) {
      unawaited(flush());
    } else {
      _flushSoon ??= Timer(const Duration(seconds: 2), () => unawaited(flush()));
    }
  }

  /// Keeps a chat's name and kind (written with the next messages).
  void noteChat(String chat, String kind, String title) =>
      _chats[chat] = (kind, title);

  /// Keeps a person's name (written with the next messages).
  void notePerson(String person, String name) => _people[person] = name;

  /// Writes what was noted, in one commit.
  Future<void> flush() {
    _flushSoon?.cancel();
    _flushSoon = null;
    if (_pending.isEmpty && _chats.isEmpty && _people.isEmpty) {
      return Future.value();
    }
    final msgs = [
      for (final m in _pending)
        [
          m.chat, m.id, m.topic, m.date.millisecondsSinceEpoch, m.author,
          m.authorName, m.text, m.replyTo, m.out ? 1 : 0, m.fileSha, m.wire, m.mid,
        ]
    ];
    _pending.clear();
    final chats = [for (final e in _chats.entries) [e.key, e.value.$1, e.value.$2]];
    _chats.clear();
    final people = [for (final e in _people.entries) [e.key, e.value]];
    _people.clear();
    return _serial(() async {
      try {
        await _call('rows', [chats, people, msgs]);
        _unreadable = false;
      } catch (e) {
        LogService.instance.add('Telegram archive: messages not kept ($e)');
      }
    });
  }

  /// What it holds: `file_bytes` (the archive on disk), `messages`,
  /// `chats`, `files` and `files_bytes`, and of those the files longer than
  /// [bigBytes] (`big_files`, `big_bytes`). Counted on the worker.
  ///
  /// Not queued behind the files being written: it only reads.
  Future<Map<String, int>> storage({required int bigBytes}) async {
    try {
      final r = await _call('stats', bigBytes);
      return {for (final e in (r as Map).entries) '${e.key}': e.value as int};
    } catch (e) {
      LogService.instance.add('Telegram archive: not counted ($e)');
      return const {};
    }
  }

  /// Deletes what was asked, on the worker, and compacts the archive so the
  /// space is free: every file ([files]), or the files longer than
  /// [filesOver]; every message ([messages]); everything, chat and people
  /// names too ([everything]); the messages of every group ([groups]). A
  /// message keeps its words when its file goes. Answers the bytes freed and
  /// the conversations ([TelegramCleared.talk]) whose messages went.
  Future<TelegramCleared> clear(
      {int? filesOver,
      bool files = false,
      bool messages = false,
      bool everything = false,
      bool groups = false}) async {
    await flush();
    return _serial(() async {
      Object? r;
      try {
        r = await _call('clear', [
          filesOver ?? -1, files || everything, messages || everything,
          everything, groups,
        ]);
      } catch (e) {
        LogService.instance.add('Telegram archive: not cleared ($e)');
      }
      // Rewritten by the compaction: read again from the new file.
      _reader?.dispose();
      _reader = null;
      _unreadable = false;
      _count = null;
      await _readSizes();
      if (r is! List) return const TelegramCleared(0, 0, []);
      return TelegramCleared(r[0] as int, r[1] as int, [
        for (final t in r[2] as List) ((t as List)[0] as String, t[1] as int?)
      ]);
    });
  }

  /// Writes what is pending and closes.
  Future<void> close() async {
    await flush();
    await _tail;
    _w?.close();
    _w = null;
    _reader?.dispose();
    _reader = null;
  }

  static String _dirOf(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i + 1);
  }

  static String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');
}

/// Pieces written per commit while a file streams in (8 MiB).
const _piecesPerCommit = 32;

StoreWorkerTarget? _makeWriter(String path, String? secret) =>
    _ArchiveWriter(path, secret);

/// The writer, in the `tg-archive` worker: one file streaming in at a time
/// (hashed and cut into pieces here), and the message rows. Every answer is
/// `[result, micros]`; a failure answers null (StoreWorker logs it).
class _ArchiveWriter implements StoreWorkerTarget {
  _ArchiveWriter(this.path, this.secret);
  final String path;
  final String? secret;
  ZxSqlDb? _db;

  var _blob = 0, _size = 0, _n = 0, _inTxn = 0;
  DigestSink? _s256, _s1;
  Sink<List<int>>? _h256, _h1;
  var _carry = BytesBuilder(copy: false);

  @override
  Object? handle(String op, Object? arg) {
    final sw = Stopwatch()..start();
    final r = _run(op, arg);
    return [r, sw.elapsedMicroseconds];
  }

  Object? _run(String op, Object? arg) {
    if (op == 'open') {
      final db = ZxSqlDb.open(path,
          password: secret,
          create: true,
          systemTables: true,
          scryptLog2N: 1,
          // 'fast', and the small limits every store here has: zx's default,
          // 'max', codes every picture and video again with its strongest
          // compressor at each compaction, 2 s of CPU a megabyte on a
          // desktop and nothing gained (performance.md 8.47).
          options: ZxDbStoreOptions(
              signer: parseSecretKey(arg as String),
              scryptLog2N: 1,
              compression: 'fast',
              pageCacheBytes: 4 << 20,
              blockCacheBytes: storeBlockCacheBytes,
              txnMemoryBytes: storeTxnMemoryBytes,
              lsmMemBytes: storeRunMemoryBytes,
              threads: 1,
              memoryLimit: 32 << 20));
      for (final q in TelegramArchive._schema) {
        db.execute(q);
      }
      // The packet each message was said as (added after the first build).
      // The packet each message was said as and its identifier (added after
      // the first build).
      for (final c in ['wire', 'mid']) {
        try {
          db.select('SELECT $c FROM tg_messages LIMIT 0');
        } catch (_) {
          db.execute('ALTER TABLE tg_messages ADD COLUMN $c TEXT');
        }
      }
      db.execute('CREATE INDEX IF NOT EXISTS tg_messages_mid ON tg_messages (mid)');
      // The first look, here on the worker: an archive made with zx's
      // costly default key (before 2026-12-20) is compacted to the cheap
      // one at once, re-sealed by its admin key, so the reader on the
      // isolate that draws stops paying a quarter of a second per open.
      db.maybeCompact();
      _db = db;
      return true;
    }
    final db = _db!;
    switch (op) {
      case 'begin':
        if (_inTxn > 0) _abandon(db);
        final top = db.select('SELECT MAX(blob) AS b FROM media_part LIMIT 1');
        _blob = ((top.isEmpty ? null : top.first['b']) as int? ?? 0) + 1;
        _size = _n = _inTxn = 0;
        _carry = BytesBuilder(copy: false);
        _s256 = DigestSink();
        _s1 = DigestSink();
        _h256 = crypto.sha256.startChunkedConversion(_s256!);
        _h1 = crypto.sha1.startChunkedConversion(_s1!);
        return true;
      case 'part':
        final b = arg as Uint8List;
        _h256!.add(b);
        _h1!.add(b);
        _size += b.length;
        _carry.add(b);
        const part = MediaArchive.partSize;
        if (_carry.length >= part) {
          final all = _carry.takeBytes();
          var at = 0;
          for (; at + part <= all.length; at += part) {
            _piece(db, Uint8List.sublistView(all, at, at + part));
          }
          _carry = BytesBuilder(copy: false)..add(Uint8List.sublistView(all, at));
        }
        return true;
      case 'end':
        final a = arg as List<Object?>;
        final whole = a[0] as bool;
        final tg = a[1] as String, ext = a[2] as String, name = a[3] as String;
        final mime = a[4] as String, at = a[5] as String;
        final caption = a[6] as String, tags = a[7] as String;
        if (whole && _carry.isNotEmpty) _piece(db, _carry.takeBytes());
        _h256!.close();
        _h1!.close();
        if (!whole || _size == 0) {
          _abandon(db);
          return false;
        }
        if (_inTxn > 0) db.execute('COMMIT');
        _inTxn = 0;
        final sha = TelegramArchive._b64u(_s256!.value!.bytes);
        final shaBytes = Uint8List.fromList(_s256!.value!.bytes);
        db.transaction(() {
          final there =
              db.select('SELECT 1 FROM media WHERE sha256 = ? LIMIT 1', [sha]);
          if (there.isNotEmpty) {
            // The same bytes under another Telegram id: kept once.
            db.execute('DELETE FROM media_part WHERE blob = ?', [_blob]);
          } else {
            db.execute(
                'INSERT INTO media (sha256, blob, sha1, ext, mime, name, size, '
                'first_seen) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                [
                  sha, _blob, TelegramArchive._b64u(_s1!.value!.bytes), ext,
                  mime, name, _size, DateTime.now().millisecondsSinceEpoch,
                ]);
            db.execute(
                'INSERT OR REPLACE INTO zx_meta '
                '(sha256, path, size, title, description, mime, tags) '
                'VALUES (?, ?, ?, ?, ?, ?, ?)',
                [shaBytes, at, _size, name, caption, mime, tags]);
          }
          db.execute('INSERT OR REPLACE INTO tg_file_ids (tg, sha256) VALUES (?, ?)',
              [tg, sha]);
          db.execute(
              'INSERT OR IGNORE INTO xprs_refs (path, size, sha256, dir) '
              'VALUES (?, ?, ?, ?)',
              [at, _size, shaBytes, TelegramArchive._dirOf(at)]);
        });
        return ['file:$sha.$ext', _size];
      case 'said':
        final a = arg as List<Object?>;
        final (where, params) = TelegramArchive._topicWhere(a[1] as int?);
        return [
          for (final r in db.select(
              'SELECT id, wire, out FROM tg_messages WHERE chat = ?$where '
              "AND wire IS NOT NULL AND wire <> '' ORDER BY date DESC LIMIT ?",
              [a[0], ...params, a[2]]))
            [r['id'] as int, r['wire'] as String, (r['out'] as int? ?? 0) == 1]
        ];
      case 'kept':
        final a = arg as List<Object?>;
        final (where, params) = TelegramArchive._topicWhere(a[1] as int?);
        return [
          for (final r in db.select(
              'SELECT author_name, text, date, out, topic FROM tg_messages '
              'WHERE chat = ?$where ORDER BY date DESC LIMIT ?',
              [a[0], ...params, a[2]]))
            [
              r['author_name'] as String? ?? '',
              r['text'] as String? ?? '',
              r['date'] as int? ?? 0,
              (r['out'] as int? ?? 0) == 1,
              r['topic'] as int?,
            ]
        ];
      case 'sizes':
        return {
          for (final r in db.select(
              'SELECT sha256, size FROM media LIMIT ?', [arg as int]))
            r['sha256'] as String: r['size'] as int
        };
      case 'stats':
        final big = arg as int;
        int one(String q, [List<Object?> p = const []]) {
          final r = db.select(q, p);
          return r.isEmpty ? 0 : (r.first.values.first as int? ?? 0);
        }
        return {
          'file_bytes': db.stats().fileBytes,
          'messages': one('SELECT COUNT(*) AS n FROM tg_messages LIMIT 1'),
          'chats': one('SELECT COUNT(*) AS n FROM tg_chats LIMIT 1'),
          'files': one('SELECT COUNT(*) AS n FROM media LIMIT 1'),
          'files_bytes':
              one('SELECT COALESCE(SUM(size), 0) AS b FROM media LIMIT 1'),
          'big_files': one(
              'SELECT COUNT(*) AS n FROM media WHERE size > ? LIMIT 1', [big]),
          'big_bytes': one(
              'SELECT COALESCE(SUM(size), 0) AS b FROM media WHERE size > ? '
              'LIMIT 1',
              [big]),
        };
      case 'clear':
        final a = arg as List<Object?>;
        final over = a[0] as int;
        final allFiles = a[1] as bool, msgs = a[2] as bool;
        final all = a[3] as bool, groups = a[4] as bool;
        final before = db.stats().fileBytes;
        var gone = 0;
        final talk = <List<Object?>>[];
        // A page of files at a time: what is deleted leaves the next page.
        while (allFiles || over >= 0) {
          final rows = db.select(
              'SELECT sha256, blob FROM media WHERE size > ? LIMIT 200',
              [allFiles ? -1 : over]);
          if (rows.isEmpty) break;
          for (final r in rows) {
            final sha = r['sha256'] as String;
            final key = base64Url.decode(base64Url.normalize(sha));
            // One file per commit: its pieces can be many megabytes.
            db.transaction(() {
              db.execute('DELETE FROM media_part WHERE blob = ?', [r['blob']]);
              db.execute('DELETE FROM media WHERE sha256 = ?', [sha]);
              db.execute('DELETE FROM tg_file_ids WHERE sha256 = ?', [sha]);
              db.execute('DELETE FROM zx_meta WHERE sha256 = ?', [key]);
              db.execute('DELETE FROM xprs_refs WHERE sha256 = ?', [key]);
              // The message stays, without its file.
              db.execute("UPDATE tg_messages SET sha256 = '' WHERE sha256 = ?",
                  [sha]);
            });
            gone++;
          }
        }
        // The conversations a clear touches: a few hundred at most (one per
        // chat and topic), bounded all the same.
        const talkMax = 5000;
        if (groups && !msgs) {
          // A group's chat is `c<id>` or `ch<id>`; a person's `u<id>`.
          for (final r in db.select(
              'SELECT DISTINCT chat, topic FROM tg_messages '
              "WHERE chat LIKE 'c%' LIMIT ?",
              [talkMax])) {
            talk.add([r['chat'], r['topic']]);
          }
          db.execute("DELETE FROM tg_messages WHERE chat LIKE 'c%'");
        }
        if (msgs) {
          for (final r in db.select(
              'SELECT DISTINCT chat, topic FROM tg_messages LIMIT ?',
              [talkMax])) {
            talk.add([r['chat'], r['topic']]);
          }
          db.execute('DELETE FROM tg_messages');
        }
        if (all) {
          db.execute('DELETE FROM tg_chats');
          db.execute('DELETE FROM tg_people');
        }
        // The space back: the store rewritten without what was deleted
        // (and sealed again with the collection's key).
        db.maybeCompact(force: true);
        final freed = before - db.stats().fileBytes;
        return [freed < 0 ? 0 : freed, gone, talk];
      case 'rows':
        final a = arg as List<Object?>;
        db.transaction(() {
          for (final c in a[0] as List) {
            db.execute(
                'INSERT OR REPLACE INTO tg_chats (chat, kind, title) VALUES (?, ?, ?)',
                c as List<Object?>);
          }
          for (final p in a[1] as List) {
            db.execute('INSERT OR REPLACE INTO tg_people (person, name) VALUES (?, ?)',
                p as List<Object?>);
          }
          for (final m in a[2] as List) {
            db.execute(
                'INSERT OR REPLACE INTO tg_messages (chat, id, topic, date, author, '
                'author_name, text, reply_to, out, sha256, wire, mid) '
                'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                m as List<Object?>);
          }
        });
        return true;
    }
    throw StateError('unknown $op');
  }

  void _piece(ZxSqlDb db, Uint8List b) {
    if (_inTxn == 0) db.execute('BEGIN');
    db.execute('INSERT OR REPLACE INTO media_part (blob, n, data) VALUES (?, ?, ?)',
        [_blob, _n++, b]);
    if (++_inTxn >= _piecesPerCommit) {
      db.execute('COMMIT');
      _inTxn = 0;
    }
  }

  void _abandon(ZxSqlDb db) {
    if (_inTxn > 0) db.execute('ROLLBACK');
    _inTxn = 0;
    db.execute('DELETE FROM media_part WHERE blob = ?', [_blob]);
  }

  @override
  void close() {
    final db = _db;
    if (db == null) return;
    if (_inTxn > 0) _abandon(db);
    db.dispose();
    _db = null;
  }
}
