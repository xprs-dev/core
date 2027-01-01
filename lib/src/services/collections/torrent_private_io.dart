/*
 * Several people in a private torrent (app docs/plan-torrents-together.md, step 6).
 *
 * No archive knows a private torrent, so nobody keeps its changes for the others.
 * Its people meet at the doors (collection_door_io.dart) of the device with the key
 * and of its moderators: over a link, signed, and only who is on the list of its
 * members is answered. At a door a member hears who has which role and what was
 * changed, gives what they changed themselves, and reads the list and the files when
 * the owner sleeps. Nothing of it is ever said on an open lane.
 *
 * The list of members is in the signed list (`xprs_members`), written by the key: a
 * moderator lets in exactly those the owner let in. Somebody let into one folder is
 * answered by the owner alone, and hears of no changes: they could name files of
 * other folders.
 */
part of 'collection_shelf_io.dart';

extension XprsPrivateTeam on XprsCollectionShelf {
  /// Is [x6] a private torrent, of this device or followed here?
  bool _isSecret(String x6) => _privateFollow(x6) || _priv(_ownPathOf(x6) ?? '');

  String? _listOfSecret(String x6) =>
      _ownPathOf(x6) ??
      XprsCollectionFollows.instance.follows.where((f) => f.id == x6 && f.private && f.prefix.isEmpty).firstOrNull?.keepPath;

  /// Writes who is a member of own private torrent [zx] into its signed list, when it
  /// has people who change it: before that nobody but this device needs to know.
  Future<void> _signMembers(String zx) async {
    final x6 = _seen[File(zx).absolute.path]?.id ?? '';
    final key = keyOf(x6);
    if (key.isEmpty || !_priv(zx) || _jobs.containsKey(File(zx).absolute.path)) return;
    final team = TorrentLog.instance.people(x6);
    if (team.isEmpty) return;
    final rows = {
      // The owner knocks at doors as well, for what others added.
      for (final me in [XprsCollectionShelf._call(self()), XprsCollectionShelf._call(DeviceIdentity.instance.callsign)]) if (me.isNotEmpty) me: '',
      for (final who in (_members[zx] ?? const <String, int>{}).keys)
        for (final m in who.startsWith('X5')
            ? XprsGroups.instance.rosterOf(who).roles.keys.where((m) => XprsCollectionShelf._inGroup(who, m))
            : [who])
          m: _scopes[zx]?[who] ?? '',
    };
    final had = {
      for (final r in await CollectionBookPool.instance.use(zx, (b) => b.ask('SELECT who, under FROM xprs_members'))) '${r[0]}': '${r[1]}'
    };
    if (had.length == rows.length && rows.entries.every((e) => had[e.key] == e.value)) return;
    await CollectionBookPool.instance.use(
        zx,
        (b) => b.edit<bool>(key, (db, _) async {
              await db.execute('CREATE TABLE IF NOT EXISTS xprs_members (who TEXT PRIMARY KEY, under TEXT)');
              await db.execute('DELETE FROM xprs_members');
              for (final e in rows.entries) {
                await db.execute('INSERT INTO xprs_members (who, under) VALUES (?, ?)', [e.key, e.value]);
              }
              return true;
            }));
  }

  /// What [who] may see of private torrent [x6], by the roster here or by the signed
  /// list: '' all of it, a folder, null nothing.
  Future<String?> _mayEnter(String x6, String who) async {
    final w = XprsCollectionShelf._call(who);
    final own = _ownPathOf(x6);
    if (own != null) return _priv(own) ? _scopeOf(own, w) : null;
    final list = _listOfSecret(x6);
    if (list == null || !await File(list).exists()) return null;
    return CollectionBookPool.instance.use(list, (b) async {
      final r = (await b.ask('SELECT under FROM xprs_members WHERE who = ? LIMIT 1', [w])).firstOrNull;
      if (r != null) return '${r[0]}';
      // Who changes it is in it.
      final now = DateTime.now().millisecondsSinceEpoch;
      return (await TorrentFold.people(b)).any((p) => p.who == w && (p.until ?? now + 1) > now) ? '' : null;
    });
  }

  /// [_mayEnter] for who adds files and has no roster: somebody it does not name is
  /// looked up in the newest list first.
  Future<String?> _mayEnterNow(String x6, String who) async {
    final in_ = await _mayEnter(x6, who);
    final t = DateTime.now().millisecondsSinceEpoch;
    if (in_ != null || _ownPathOf(x6) != null || t - (_rosterMs[x6] ?? 0) < 60000) return in_;
    _rosterMs[x6] = t;
    final f = XprsCollectionFollows.instance.follows.where((f) => f.id == x6 && f.private && f.prefix.isEmpty).firstOrNull;
    if (f == null) return null;
    await XprsCollectionFollows.instance.freshList(f.key).timeout(const Duration(seconds: 15), onTimeout: () {});
    return _mayEnter(x6, who);
  }

  /// Whose doors lead into private torrent [x6], the owner first, without this device.
  Future<List<String>> _doorsOf(String x6) async {
    final me = {XprsCollectionShelf._call(self()), XprsCollectionShelf._call(DeviceIdentity.instance.callsign)};
    final now = DateTime.now().millisecondsSinceEpoch;
    return {
      for (final f in XprsCollectionFollows.instance.follows)
        if (f.id == x6 && f.private) ...[XprsCollectionShelf._call(f.holder), for (final a in f.alt) XprsCollectionShelf._call(a)],
      for (final p in await TorrentChanges.instance.people(x6))
        if (p.role == TorrentRole.moderator && (p.until ?? now + 1) > now) p.who,
    }.where((c) => c.isNotEmpty && !me.contains(c)).toList();
  }

  /// Says wires to the doors of private torrent [x6], with the content of a change:
  /// whoever has a door keeps them for the others.
  Future<bool> _giveAtDoors(String x6, List<String> wires, {String sha = ''}) async {
    final f = sha.isEmpty ? null : await TorrentChanges.instance.bytesOf(sha);
    final to = await _doorsOf(x6);
    final said = await Future.wait([
      for (final d in to) atDoorOf(d, {'cmd': 'put', 'only': x6}, [wires, ?f]).then((r) => r?['s'] == 200).catchError((Object _) => false)
    ]);
    return said.contains(true);
  }

  /// Meets the others of private torrent [x6]: hears what they did, and gives what was
  /// done here and nobody has yet. False: nobody was at a door.
  Future<bool> _meet(String x6) async {
    final doors = await _doorsOf(x6);
    var met = doors.isEmpty;
    final mine = TorrentLog.instance.mineFor(x6, {XprsCollectionShelf._call(self())});
    await Future.wait([
      for (final d in doors)
        () async {
          final r = await atDoorOf(d, {'cmd': 'history', 'only': x6, 'kind': 'moderate'}, const []);
          if (r == null || r['s'] != 200) return;
          met = true;
          final heard = [for (final w in (r['w'] as List? ?? const [])) if (w is String) w];
          for (final w in heard) {
            final p = XprsPacket.parse(w);
            if (p != null) TorrentLog.instance.keep(p, atDoor: true);
          }
          final there = heard.toSet();
          for (final m in mine) {
            if (there.contains(m)) continue;
            final p = XprsPacket.parse(m);
            final f = p?.type == 'file' ? await TorrentChanges.instance.bytesOf(TorrentChanges.shaOf(p!['file'] ?? '')) : null;
            await atDoorOf(d, {'cmd': 'put', 'only': x6}, [[m], ?f]);
          }
        }()
            .catchError((Object e) => LogService.instance.add('collections: $d not met for $x6: $e'))
    ]);
    // The list as it is there now: what the owner took in, and who is in it.
    for (final f in XprsCollectionFollows.instance.follows) {
      if (f.id == x6 && f.private && f.prefix.isEmpty) await XprsCollectionFollows.instance.freshList(f.key);
    }
    await TorrentChanges.instance.settled(x6, const Duration(seconds: 4));
    return met;
  }

  /// Tries the doors of [x6] until somebody is there: again after a minute, two,
  /// four and eight. Then the next sign that somebody can be reached does it
  /// ([_meetAll]).
  Future<void> _meetSoon(String x6, [int tries = 0]) async {
    _meeting.remove(x6)?.cancel();
    if (await _meet(x6).catchError((Object _) => false) || tries > 3 || _meeting.containsKey(x6)) return;
    _meeting[x6] = Timer(Duration(minutes: 1 << tries), () => unawaited(_meetSoon(x6, tries + 1)));
  }

  /// Private torrents several people work on: the owner and who changes them look at
  /// each others doors when somebody may be reached again.
  void _meetAll({required bool soon}) {
    final t = DateTime.now().millisecondsSinceEpoch;
    for (final r in list()) {
      if (!r.private || r.id.isEmpty || TorrentLog.instance.people(r.id).isEmpty) continue;
      final open = TorrentLog.instance.mineFor(r.id, {XprsCollectionShelf._call(self())}).isNotEmpty;
      final every = open ? const Duration(minutes: 1) : soon ? XprsCollectionShelf.askLogSoon : XprsCollectionShelf.askLogEvery;
      if (t - (_freshMs[r.id] ?? 0) < every.inMilliseconds) continue;
      _freshMs[r.id] = t;
      unawaited(_meetSoon(r.id));
    }
  }

  /// What a door here answers about the changes of a private torrent: null when the
  /// question is another one.
  Future<CollectionDoorAnswer?> _teamAtDoor(String from, XprsPacket ask, int offset, int length, List<Object?> given) async {
    final cmd = ask['cmd'], x6 = XprsCollectionShelf._call(ask['only'] ?? '');
    if (cmd == 'file') {
      // The content of a change, and for a moderator's door the list and its files.
      final sha = xprsFileSha(ask['file'] ?? '');
      if (sha == null) return null;
      final of = TorrentLog.instance.ofChange(ask['file'] ?? '');
      if (of.isNotEmpty) {
        if (!_isSecret(of) || await _mayEnter(of, from) != '') return CollectionDoor.no(404);
        return _ranged(await TorrentChanges.instance.bytesOf(sha), offset, length);
      }
      if (_addedHere(sha) case final a?) {
        if (await _mayEnterNow(_draftOf(a.zx), from) != '') return CollectionDoor.no(404);
        final b = await XprsServedCollection.readDisk(a.disk, a.size, a.mtime, offset, length);
        return b == null ? CollectionDoor.no(404) : (status: 206, lines: const <String>[], bytes: b, size: a.size);
      }
      for (final f in XprsCollectionFollows.instance.follows) {
        if (!f.private || f.prefix.isNotEmpty || f.keepPath == null || !(await roleIn(f.id)).decides) continue;
        final list = f.admin == sha || xprsFileSha(f.archive ?? '') == sha;
        final d = list ? null : downloads.byHash(sha);
        final inVault = !list && TorrentVault.instance.where(sha)?.x6 == f.id;
        if (!list && !(d?.x6 == f.id && d?.state == TorrentState.done) && !inVault) continue;
        if (await _mayEnter(f.id, from) != '') return CollectionDoor.no(404);
        final at = list ? f.keepPath! : d?.file;
        if (at == null) {
          final w = TorrentVault.instance.where(sha)!;
          final b = await TorrentVault.instance.bytes(sha, offset, length);
          return b == null ? CollectionDoor.no(404) : (status: 206, lines: const <String>[], bytes: b, size: w.size);
        }
        final st = await File(at).stat();
        final b = await XprsServedCollection.readDisk(at, st.size, st.modified.millisecondsSinceEpoch, offset, length);
        return b == null ? CollectionDoor.no(404) : (status: 206, lines: const <String>[], bytes: b, size: st.size);
      }
      return null;
    }
    if (x6.isEmpty || !_isSecret(x6)) return null;
    final own = _ownPathOf(x6) != null;
    if (!own && !(await roleIn(x6)).decides) return CollectionDoor.no(404);
    final under = await _mayEnter(x6, from);
    if (cmd == 'put') {
      if (under != '') return CollectionDoor.no(404);
      final wires = given.isNotEmpty && given[0] is List ? [for (final w in (given[0] as List).take(40)) if (w is String) w] : const <String>[];
      if (given.length > 1 && given[1] is Uint8List) await TorrentChanges.instance.take(given[1] as Uint8List);
      for (final w in wires) {
        final p = XprsPacket.parse(w);
        if (p != null && XprsCollectionShelf._call(p['d'] ?? '') == x6) TorrentLog.instance.keep(p, atDoor: true);
      }
      return (status: 200, lines: const <String>[], bytes: null, size: 0);
    }
    if (cmd != 'history') return null;
    if (ask['kind'] == 'moderate') {
      if (under != '') return CollectionDoor.no(404);
      // Who was let in while the list was being written is in it by now.
      if (_ownPathOf(x6) case final zx?) unawaited(_signMembers(zx).catchError((Object _) {}));
      return (status: 200, lines: TorrentLog.instance.answer(ask, from, x6, atDoor: true), bytes: null, size: 0);
    }
    if (own) return null; // as before
    // The list itself, from a moderator while the owner is away.
    final f = XprsCollectionFollows.instance.follows.where((f) => f.id == x6 && f.private).firstOrNull;
    if (under != '' || f == null || f.archive == null) return CollectionDoor.no(404);
    return (
      status: 200,
      lines: [?f.identity, XprsServedCollection.archiveLine(f.archive!, f.name).encode()],
      bytes: null, size: 0,
    );
  }

  /// The files this person added to private torrent [x6] and gives from here to who is
  /// in it.
  ({String zx, String path, String disk, int size, int mtime})? _addedHere(String shaHex) =>
      _byRefIn(shaHex, (zx, _) => _isDraft(zx) && _isSecret(_draftOf(zx)));

  static CollectionDoorAnswer _ranged(Uint8List? all, int offset, int length) {
    if (all == null) return CollectionDoor.no(404);
    final to = min(all.length, offset + length);
    return (status: 206, lines: const <String>[], bytes: offset >= to ? Uint8List(0) : Uint8List.sublistView(all, offset, to), size: all.length);
  }
}
