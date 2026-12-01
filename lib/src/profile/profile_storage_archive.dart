/*
 * A file tree kept inside one zx store: the KV store [ZxKvStore] holds one
 * entry per file (key: the relative path, value: its bytes). Directories
 * are implied by the paths. What a thing writes as files stays inside its
 * own archive (a bot: XprsBotArchive), so the archive is the whole of it.
 *
 * Small files only: each file is one value, read and written whole.
 */
import 'dart:convert';
import 'dart:typed_data';

import '../storage/store_db.dart' show ZxKvEntry, ZxKvStore;
import 'profile_storage.dart';

class ArchiveProfileStorage extends ProfileStorage {
  ArchiveProfileStorage(this._kv, this._label);

  final ZxKvStore _kv;

  /// What it is a part of, for logs ("bot_X2ABCD.zx").
  final String _label;

  static String _norm(String p) {
    var s = p.replaceAll('\\', '/');
    while (s.startsWith('/')) {
      s = s.substring(1);
    }
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static Uint8List _k(String p) => Uint8List.fromList(utf8.encode(_norm(p)));

  @override
  String get basePath => _label;

  @override
  bool get isEncrypted => true;

  @override
  String getAbsolutePath(String relativePath) {
    final p = _norm(relativePath);
    return p.isEmpty ? _label : '$_label/$p';
  }

  // ── files ───────────────────────────────────────────────────────────

  @override
  Uint8List? readBytesSync(String relativePath) => _kv.get(_k(relativePath));

  @override
  void writeBytesSync(String relativePath, Uint8List bytes) =>
      _kv.put(_k(relativePath), Uint8List.fromList(bytes));

  @override
  void writeStringSync(String relativePath, String content) =>
      writeBytesSync(relativePath, Uint8List.fromList(utf8.encode(content)));

  @override
  bool existsSync(String relativePath) => _kv.get(_k(relativePath)) != null;

  @override
  Future<Uint8List?> readBytes(String relativePath) async =>
      readBytesSync(relativePath);

  @override
  Future<String?> readString(String relativePath) async {
    final b = readBytesSync(relativePath);
    if (b == null) return null;
    try {
      return utf8.decode(b);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeBytes(String relativePath, Uint8List bytes) async =>
      writeBytesSync(relativePath, bytes);

  @override
  Future<void> writeString(String relativePath, String content) async =>
      writeStringSync(relativePath, content);

  @override
  Future<void> appendString(String relativePath, String content) async {
    final old = readBytesSync(relativePath) ?? Uint8List(0);
    final add = utf8.encode(content);
    writeBytesSync(relativePath,
        Uint8List(old.length + add.length)..setRange(0, old.length, old)
          ..setRange(old.length, old.length + add.length, add));
  }

  @override
  Future<bool> exists(String relativePath) async => existsSync(relativePath);

  @override
  Future<void> delete(String relativePath) async {
    _kv.delete(_k(relativePath));
  }

  // Nothing is copied in or out whole: what is in the archive is written
  // through it, a value at a time.
  @override
  Future<void> copyFromExternal(String externalPath, String relativePath) async =>
      throw UnsupportedError('copyFromExternal: not into $_label');

  @override
  Future<void> copyToExternal(String relativePath, String externalPath) async =>
      throw UnsupportedError('copyToExternal: not out of $_label');

  // ── directories (implied by the paths) ──────────────────────────────

  /// The entries under [dir] (every file, at any depth).
  List<ZxKvEntry> _under(String dir) {
    final p = _norm(dir);
    return _kv.scan(prefix: p.isEmpty ? null : _k('$p/')).toList();
  }

  @override
  Future<List<StorageEntry>> listDirectory(String relativePath,
      {bool recursive = false}) async {
    final p = _norm(relativePath);
    final base = p.isEmpty ? '' : '$p/';
    final out = <StorageEntry>[];
    final dirs = <String>{};
    for (final e in _under(p)) {
      final path = e.keyString;
      final tail = path.substring(base.length);
      final slash = tail.indexOf('/');
      if (!recursive && slash >= 0) {
        final d = tail.substring(0, slash);
        if (dirs.add(d)) {
          out.add(StorageEntry(name: d, path: '$base$d', isDirectory: true));
        }
        continue;
      }
      out.add(StorageEntry(
          name: tail.split('/').last,
          path: path,
          isDirectory: false,
          size: e.value.length));
    }
    return out;
  }

  @override
  Future<void> createDirectory(String relativePath) async {}

  @override
  Future<bool> directoryExists(String relativePath) async =>
      _norm(relativePath).isEmpty || _under(relativePath).isNotEmpty;

  @override
  Future<void> deleteDirectory(String relativePath,
      {bool recursive = false}) async {
    final keys = [for (final e in _under(relativePath)) e.keyString];
    if (keys.isEmpty) return;
    _kv.batch((b) {
      for (final k in keys) {
        b.deleteString(k);
      }
    });
  }
}
