/*
 * Where the files of a torrent are kept on this device: in the folder they came
 * from or were downloaded to, or in ZX archives (torrent_vault_io.dart); and the
 * whole torrent as one file (app docs/plan-torrents-together.md §6).
 *
 * Packing runs in the background while everything goes on: a file is read from
 * the archive once it is there, and from its folder until then. Originals are
 * never deleted here; a file that was downloaded only to be packed is, after the
 * archive gave it back with the right hash.
 */
part of 'collection_shelf_io.dart';

extension XprsTorrentKeep on XprsCollectionShelf {
  TorrentVault get _vault => TorrentVault.instance;

  /// Are the files of torrent [x6] kept in ZX archives?
  bool inZx(String x6) => _inZx.contains(x6);

  void _saveInZx() => CollectionState.at(dir).put('inZx', _inZx.toList());

  /// Where the archives of torrent [x6] lie.
  String _vaultFolder(String x6) =>
      '${downloads.rootOf(x6)}/${torrentSafeName(_nameOf(x6))}';

  /// Keeps the files of torrent [id] in ZX archives ([zx]), or in folders again.
  /// Answers at once; how far it is, its work says ([jobs]).
  Future<Map<String, Object?>> keepFiles(String id, {required bool zx}) async {
    final x6 = id.toUpperCase();
    if (pathOf(x6) == null) throw StateError('the torrent is not available on this device');
    if (_packs.containsKey(x6)) throw StateError('another operation is in progress for this torrent');
    if (zx == inZx(x6)) return {'zx': zx};
    if (zx) {
      final need = (await _toPack(x6)).fold<int>(0, (n, f) => n + f.size);
      await _roomFor(need, _vaultFolder(x6));
      _inZx.add(x6);
      _saveInZx();
      unawaited(_pack(x6));
      return {'zx': true, 'bytes': need};
    }
    unawaited(_unpack(x6));
    return {'zx': false};
  }

  static Future<void> _roomFor(int need, String at) async {
    final room = await TorrentVault.roomAt(at);
    if (room == null || room > need + (64 << 20)) return;
    final more = ((need + (64 << 20) - room) / 1e9 * 10).ceil() / 10;
    throw StateError('insufficient disk space: $more GB more required');
  }

  /// What of torrent [x6] is on this device as files and in no archive yet.
  Future<List<VaultFile>> _toPack(String x6) async {
    final out = <VaultFile>[];
    for (final d in downloads.of(x6)) {
      if (d.state == TorrentState.done && !d.door && !_vault.has(d.shaHex)) {
        out.add((disk: d.file, sha: d.shaHex, size: d.size, path: d.renamed ?? d.path));
      }
    }
    final own = _ownPathOf(x6);
    if (own == null) return out;
    final zx = File(own).absolute.path;
    final db = _index ??= openStoreDb('$dir/${XprsCollectionShelf.indexFile}', pageSize: 4096);
    for (var last = '';;) {
      final page = db.select('SELECT path, disk, size, sha FROM files WHERE zx = ? AND path > ? ORDER BY path LIMIT 1000', [zx, last]);
      if (page.isEmpty) break;
      last = '${page.last['path']}';
      for (final r in page) {
        final sha = [for (final x in r['sha'] as List) (x as int).toRadixString(16).padLeft(2, '0')].join();
        final path = collectionRenamed(_renamed[zx] ?? const {}, '${r['path']}');
        if (path.isEmpty || _vault.has(sha)) continue;
        out.add((disk: '${r['disk']}', sha: sha, size: (r['size'] as num).toInt(), path: path));
      }
      await Future<void>.delayed(Duration.zero);
    }
    return out;
  }

  /// Packs what is not packed yet of torrent [x6]: after work on it ended, a file
  /// came, the charger is back, at a start.
  Future<void> _pack(String x6) async {
    if (!inZx(x6) || _packs.containsKey(x6) || !_started) return;
    final own = _ownPathOf(x6);
    if (own != null && _jobs.containsKey(File(own).absolute.path)) return; // after it
    final job = _packs[x6] = CollectionJob(id: x6, kind: 'pack', name: _nameOf(x6))
      ..state = 'running'
      ..phase = 'packing';
    try {
      final all = await _toPack(x6);
      final todo = <VaultFile>[];
      for (final f in all) {
        // One that changed or is gone since it was read is read again first.
        final st = await File(f.disk).stat();
        if (st.type == FileSystemEntityType.file && st.size == f.size) todo.add(f);
      }
      job
        ..files = todo.length
        ..bytes = todo.fold(0, (n, f) => n + f.size);
      if (todo.isEmpty) return;
      await _roomFor(job.bytes, _vaultFolder(x6));
      await CoreHost.keepAlive.hold('collections-pack');
      _told(x6, job, force: true);
      _listChanged();
      var read = 0;
      await _vault.pack(x6, _vaultFolder(x6), torrentSafeName(_nameOf(x6)), todo, each: (n) {
        job.bytesDone = n;
        job.done = todo.length * n ~/ (job.bytes == 0 ? 1 : job.bytes);
        _told(x6, job);
        if (!PowerState.instance.isPowered && n - read >= XprsCollectionShelf.batteryBytes) {
          read = n;
          job.waits = 'charger';
          return false;
        }
        return !job.cancelled && _started;
      });
      await _packedDownloads(x6);
      job.state = job.waits.isNotEmpty ? 'queued' : job.cancelled ? 'cancelled' : 'done';
    } catch (e) {
      job
        ..state = 'failed'
        ..error = e is StateError ? e.message : '$e';
      LogService.instance.add('collections: $x6 not packed: $e');
    } finally {
      _packs.remove(x6);
      await CoreHost.keepAlive.release('collections-pack');
      if (job.files > 0 && _started) {
        _told(x6, job, force: true);
        _listChanged();
      }
    }
  }

  /// A download that is packed is not kept twice: it goes once the archive gave it
  /// back whole.
  Future<void> _packedDownloads(String x6) async {
    var found = false;
    for (final d in downloads.of(x6).toList()) {
      if (d.x6 != x6 || d.also.isNotEmpty || d.state != TorrentState.done || !_vault.has(d.shaHex)) continue;
      if (!await _vault.sound(d.shaHex)) {
        LogService.instance.add('collections: ${d.path} of $x6 is not whole in its archive: kept as a file');
        await _vault.drop([d.shaHex]);
        continue;
      }
      (_hereAnyway[x6] ??= {}).add(d.shaHex);
      found = true;
      await downloads.remove(d.shaHex, deleteFile: true);
    }
    if (found) _foundAnyway();
  }

  /// The files of torrent [x6] out of their archives, each where it belongs; then
  /// the archives go.
  /// Answers what went wrong, '' when all of them are out. [leaving]: the torrent is
  /// removed next, its files are not counted as its downloads again.
  Future<String> _unpack(String x6, {bool leaving = false}) async {
    final job = _packs[x6] = CollectionJob(id: x6, kind: 'unpack', name: _nameOf(x6))
      ..state = 'running'
      ..phase = 'unpacking';
    try {
      final own = _ownPathOf(x6);
      final zx = own == null ? '' : File(own).absolute.path;
      final held = <({String sha, String path, int size})>[];
      for (var after = '';;) {
        final p = _vault.page(x6, after: after);
        if (p.isEmpty) break;
        held.addAll(p);
        after = p.last.sha;
      }
      // Where each goes: an own file to its folder, when it is not there any more; a
      // downloaded one to the folder of the torrent under the name it has now.
      final out = <(String sha, String to, int size, CollectionEntry? e)>[];
      for (final h in held) {
        final at = await CollectionBookPool.instance.use(_localPath(x6), (b) => b.pathOfSha(XprsCollectionShelf._hexBytes(h.sha)));
        if (at == null) continue; // an earlier content: it goes with the archives
        if (own != null && await CollectionBookPool.instance.use(zx, (b) => TorrentFold.addedBy(b, at)) == '') {
          final to = diskOf(zx, at);
          if (to == null || await _isFile(to, h.sha, h.size)) continue;
          // Another content lies there (an earlier version was brought back): the one of
          // the torrent goes beside it.
          out.add((h.sha, await File(to).exists() ? await _besideOf(to) : to, h.size, null));
          continue;
        }
        final e = (await CollectionBookPool.instance.use(_localPath(x6), (b) => b.describe(at)))?.file;
        final to = [_vaultFolder(x6), for (final s in at.split('/')) if (s.isNotEmpty) torrentSafeName(s)].join('/');
        out.add((h.sha, to, h.size, e));
      }
      job
        ..files = out.length
        ..bytes = out.fold(0, (n, f) => n + f.$3);
      await _roomFor(job.bytes, _vaultFolder(x6));
      await CoreHost.keepAlive.hold('collections-pack');
      _told(x6, job, force: true);
      _listChanged();
      for (final (sha, to, size, e) in out) {
        if (job.cancelled || !_started) {
          job.state = 'cancelled';
          return 'cancelled';
        }
        if (!await File(to).exists() && !await _vault.saveTo(sha, to)) throw StateError('extraction failed: $to');
        if (e != null && !leaving) await _download(x6, e);
        job
          ..done += 1
          ..bytesDone += size;
        _told(x6, job);
      }
      _inZx.remove(x6);
      _saveInZx();
      _hereAnyway[x6]?.removeWhere((h) => _vault.where(h)?.x6 == x6);
      await _vault.forget(x6, files: true);
      job.state = 'done';
      return '';
    } catch (e) {
      job
        ..state = 'failed'
        ..error = e is StateError ? e.message : '$e';
      LogService.instance.add('collections: $x6 not unpacked: $e');
      return job.error ?? 'extraction failed';
    } finally {
      _packs.remove(x6);
      await CoreHost.keepAlive.release('collections-pack');
      if (_started) {
        _told(x6, job, force: true);
        _listChanged();
      }
    }
  }

  static Future<bool> _isFile(String path, String sha, int size) async {
    final f = File(path);
    if (!await f.exists() || await f.length() != size) return false;
    return '${await sha256.bind(f.openRead()).first}' == sha.toLowerCase();
  }

  /// A name beside [path] nothing has: `name (2).ext`.
  static Future<String> _besideOf(String path) async {
    final slash = path.lastIndexOf('/'), dot = path.lastIndexOf('.');
    final cut = dot > slash + 1 ? dot : path.length;
    for (var n = 2;; n++) {
      final p = '${path.substring(0, cut)} ($n)${path.substring(cut)}';
      if (!await File(p).exists()) return p;
    }
  }

  /// How torrent [id] is kept here: `{zx, archives: [{file, files, bytes, size}],
  /// twice, only, only_bytes}`; `only`: files of it that lie nowhere but in an
  /// archive, `twice`: bytes that lie in its folder and in an archive, free once
  /// the person deletes the originals.
  Future<Map<String, Object?>> keptHow(String id) async {
    final x6 = id.toUpperCase(), own = _ownPathOf(x6);
    var twice = 0, only = 0, onlyBytes = 0;
    if (inZx(x6)) {
      final zx = own == null ? '' : File(own).absolute.path;
      for (var after = '', n = 0; n < 40; n++) {
        final page = _vault.page(x6, after: after);
        if (page.isEmpty) break;
        after = page.last.sha;
        for (final f in page) {
          final d = own == null ? null : _byRefIn(f.sha, (z, _) => z == zx);
          if (d != null && await File(d.disk).exists()) {
            twice += f.size;
          } else if (await CollectionBookPool.instance.use(_localPath(x6), (b) => b.pathOfSha(XprsCollectionShelf._hexBytes(f.sha))) != null) {
            only++;
            onlyBytes += f.size;
          }
        }
      }
    }
    return {
      'zx': inZx(x6),
      'archives': [
        for (final a in _vault.archives(x6))
          {
            'file': a.zx, 'files': a.files, 'bytes': a.bytes,
            'size': await File(a.zx).exists() ? await File(a.zx).length() : 0,
          }
      ],
      if (twice > 0) 'twice': twice,
      if (only > 0) ...{'only': only, 'only_bytes': onlyBytes},
    };
  }

  /// What is in the archives of torrent [id] and not in the torrent any more, taken
  /// out, and the archives written again: `{files, freed}`.
  Future<Map<String, Object?>> freeRoom(String id) async {
    final x6 = id.toUpperCase();
    final gone = <String>[];
    for (var after = '';;) {
      final page = _vault.page(x6, after: after);
      if (page.isEmpty) break;
      after = page.last.sha;
      await CollectionBookPool.instance.use(_localPath(x6), (b) async {
        for (final f in page) {
          if (await b.pathOfSha(XprsCollectionShelf._hexBytes(f.sha)) == null) gone.add(f.sha);
        }
      });
    }
    await _vault.drop(gone);
    return {'files': gone.length, 'freed': await _vault.tidy(x6)};
  }

  /// Earlier contents of the file [path] of torrent [id] that are kept here, the
  /// newest first: `{rows: [{sha, size, when}]}`.
  Future<Map<String, Object?>> contentsOf(String id, String path) async {
    final now = await _shaAt(id, path);
    return {
      'rows': [
        for (final c in _vault.contentsOf(id.toUpperCase(), path))
          if (c.sha != now) {'sha': c.sha, 'size': c.size, 'when': XprsTorrentTeam._when(c.at)}
      ]
    };
  }

  /// The file [path] of torrent [id] gets its earlier content [sha] back.
  Future<Map<String, Object?>> bringBack(String id, String path, String sha) async {
    final w = _vault.where(sha);
    if (w == null) throw StateError('this version is no longer available');
    return changeTorrent(
        id, TorrentChange([TorrentStep.add(path, sha: sha, size: w.size, was: await _shaAt(id, path))]));
  }

  // ── As one file ──

  /// Saves torrent [id] as the one file [to] (a folder: under its name there), with
  /// what of it is here: `{file, files, missing}`.
  Future<Map<String, Object?>> saveAsOne(String id, String to) async {
    final x6 = id.toUpperCase();
    final list = pathOf(x6) ?? (throw StateError('the torrent is not available on this device'));
    if (_packs.containsKey(x6)) throw StateError('another operation is in progress for this torrent');
    final at = await FileSystemEntity.isDirectory(to)
        ? '${to.replaceAll(RegExp(r'/+$'), '')}/${torrentSafeName(_nameOf(x6))}.zx'
        : to.toLowerCase().endsWith('.zx') ? to : '$to.zx';
    if (await File(at).exists()) throw StateError('file already exists: $at');
    final own = _ownPathOf(x6), zx = own == null ? '' : File(own).absolute.path;
    final files = <VaultFile>[];
    var missing = 0;
    // The signed list goes with it, so its files and no others.
    await CollectionBookPool.instance.use(list, (b) async {
      for (var after = '';;) {
        final page = await b.filesUnder('', after: after);
        if (page.isEmpty) break;
        after = page.last.path;
        for (final e in page) {
          final mine = own == null ? null : _byRefIn(e.shaHex, (z, _) => z == zx);
          final d = downloads.byHash(e.shaHex);
          final disk = mine != null && await File(mine.disk).exists()
              ? mine.disk
              : d != null && d.state == TorrentState.done && await File(d.file).exists() ? d.file : '';
          if (disk.isEmpty && !_vault.has(e.shaHex)) {
            if (e.byRef) missing++; // one packed in the list goes with the list
            continue;
          }
          files.add((disk: disk, sha: e.shaHex, size: e.size, path: e.path));
        }
      }
    });
    final bytes = files.fold<int>(0, (n, f) => n + f.size);
    await _roomFor(bytes, File(at).parent.path);
    final job = _packs[x6] = CollectionJob(id: x6, kind: 'save', name: _nameOf(x6))
      ..state = 'running'
      ..phase = 'saving'
      ..files = files.length
      ..bytes = bytes;
    await CoreHost.keepAlive.hold('collections-pack');
    _listChanged();
    try {
      final n = await _vault.save(at, list, files, each: (b) {
        job
          ..bytesDone = b
          ..done = bytes == 0 ? 0 : files.length * b ~/ bytes;
        _told(x6, job);
        return !job.cancelled;
      });
      job.state = 'done';
      return {'file': at, 'files': n, 'missing': missing, 'bytes': await File(at).length()};
    } catch (_) {
      job.state = 'failed';
      rethrow;
    } finally {
      _packs.remove(x6);
      await CoreHost.keepAlive.release('collections-pack');
      _told(x6, job, force: true);
      _listChanged();
    }
  }

  /// Opens a torrent that was saved as the one file [from], without any network: the
  /// signed list is checked as one that came from somebody, the files against it.
  /// They are read from where the file lies. Answers `{id, name, files, wrong}`.
  Future<Map<String, Object?>> openOne(String from) async {
    final tmp = '$dir/.one-${DateTime.now().microsecondsSinceEpoch}.zx';
    try {
      final entries = await TorrentVault.listOf(from, tmp);
      if (entries == null) throw StateError('${from.split('/').last} is not an exported torrent');
      final x6 = await XprsCollectionFollows.instance.adopt(tmp, own: (x) => _ownPathOf(x) != null);
      final path = pathOf(x6) ?? XprsCollectionFollows.instance.catalogPath?.call(x6) ?? '';
      await _look(path);
      var files = 0;
      final wrong = <String>[];
      for (var after = '';;) {
        final page = await CollectionBookPool.instance.use(path, (b) => b.filesUnder('', after: after));
        if (page.isEmpty) break;
        after = page.last.path;
        final r = await _vault.adopt(x6, from, entries, [for (final e in page) (sha: e.shaHex, size: e.size, path: e.path)]);
        files += r.files;
        wrong.addAll(r.wrong);
        for (final e in page) {
          if (_vault.has(e.shaHex)) (_hereAnyway[x6] ??= {}).add(e.shaHex);
        }
      }
      _inZx.add(x6);
      _saveInZx();
      _foundAnyway();
      return {'id': x6, 'name': _nameOf(x6), 'files': files, if (wrong.isNotEmpty) 'wrong': wrong.take(20).toList()};
    } finally {
      for (final f in [File(tmp), File('$tmp.tail')]) {
        if (await f.exists()) await f.delete();
      }
    }
  }

  /// Torrent [x6] is not wanted here any more: its archives stay as files, unless
  /// their person says that the files go too ([TorrentVault.forget]).
  /// Before torrent [id] is removed here: what its ZX archives hold is written to its
  /// folder ([delete] false), or goes with them. In an archive a file is called by its
  /// hash, so archives of a torrent that is gone are of no use to anybody. Throws when
  /// a file could not be written: then nothing is removed.
  Future<void> leaveArchives(String id, {required bool delete}) async {
    final x6 = id.toUpperCase();
    if (!inZx(x6)) return;
    if (_packs.containsKey(x6)) throw StateError('another operation is in progress for this torrent');
    if (delete) {
      await _vault.forget(x6, files: true);
      return;
    }
    final why = await _unpack(x6, leaving: true);
    if (why.isNotEmpty) throw StateError(why);
  }

  Future<void> _letGoOfFiles(String x6) async {
    _packs[x6]?.cancelled = true;
    if (_inZx.remove(x6)) _saveInZx();
    await _vault.forget(x6);
    await TorrentChanges.instance.forget(x6);
  }

  /// The file with hash [shaHex] out of its archive, where another program can open
  /// it; null when it is in none.
  Future<String?> _outOfVault(String shaHex, String name) async {
    if (!_vault.has(shaHex)) return null;
    await _pruneOpened();
    final to = '$dir/.opened/${shaHex.substring(0, 16)}/${torrentSafeName(name)}';
    if (await File(to).exists() && await File(to).length() == _vault.where(shaHex)!.size) return to;
    return await _vault.saveTo(shaHex, to) ? to : null;
  }
}
