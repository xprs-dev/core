/*
 * A torrent several people build, as the shelf does it for the person here
 * (app docs/plan-torrents-together.md §2 to §5): add, remove, move and describe
 * with a role, send for approval without one, accept and refuse, who has which
 * role, what happened and taking it back.
 *
 * Whoever owns the torrent writes its list at once. Everybody else says a change
 * (torrent_changes_io.dart); whether it counts is decided by every device for
 * itself from the signed roles, never by who shows it.
 */
part of 'collection_shelf_io.dart';

extension XprsTorrentTeam on XprsCollectionShelf {
  TorrentChanges get _changes => TorrentChanges.instance;

  void _startTeam() {
    final others = _changes.listOf;
    _changes
      ..listOf = ((x6) {
        final own = _ownPathOf(x6);
        if (own == null) return others(x6);
        return keyOf(x6).isEmpty ? null : (path: own, key: keyOf(x6));
      })
      ..busy = ((p) => _jobs.containsKey(File(p).absolute.path))
      ..act = ((x6, act, {to = ''}) => _actAsCollection(x6, act, to: to))
      ..folded = _folded
      ..changed = ((x6) => unawaited(_teamChanged(x6)));
    TorrentLog.instance.kept.add(_heardOfTeam);
    final secret = TorrentLog.instance.secret;
    TorrentLog.instance.secret = (x6) => secret(x6) || _priv(_ownPathOf(x6) ?? '');
    _stopTeam = () {
      TorrentLog.instance.kept.remove(_heardOfTeam);
      TorrentLog.instance.secret = secret;
      _changes
        ..listOf = others
        ..busy = ((_) => false)
        ..act = null
        ..folded = null
        ..changed = null;
    };
    for (final r in list()) {
      if (r.id.isNotEmpty) unawaited(_changes.settle(r.id));
    }
  }

  // ── What changed ──

  Future<void> _teamChanged(String x6) async {
    final p = pathOf(x6);
    if (p != null) await _look(p);
    publish(XprsCollectionShelf.changedTopic, jsonEncode({'team': x6}));
    _listChanged();
    final f = XprsCollectionFollows.instance.follows.where((f) => f.id == x6 && f.prefix.isEmpty).firstOrNull;
    if (f == null || p == null) return;
    await _namesOf(x6);
    if (f.keepFiles && !_tooLarge(f)) await _downloadUnder(x6, '', PieceOrder.any, hosted: f.keptFor.isNotEmpty);
  }

  /// Own torrent [x6] has changes of others in its list: its folders on this
  /// device are looked at with the new names from now on, and what was added is
  /// fetched, so that it does not hang on one device.
  Future<void> _folded(String x6, TorrentFolded f) async {
    final own = _ownPathOf(x6);
    if (own == null) return;
    final zx = File(own).absolute.path;
    if (f.renamed.isNotEmpty || (_renamed[zx]?.isNotEmpty ?? false)) {
      final m = _renamed[zx] ??= {};
      for (final (from, to) in f.renamed) {
        collectionRename(m, from, to);
      }
      for (final c in f.came) {
        collectionCameBack(m, c.$1);
      }
      CollectionState.at(dir).put('renamed', _renamed);
    }
    await _look(zx);
    if (_priv(own)) unawaited(_signMembers(own).catchError((Object _) {}));
    if (f.came.any((c) => c.$4.isNotEmpty)) unawaited(_fetchAdded(x6));
  }

  /// Fetches what others added to own torrent [x6] and is not here yet, on Wi-Fi
  /// or a cable.
  Future<void> _fetchAdded(String x6) async {
    try {
      final k = await netNow();
      if (k != NetKind.wifi && k != NetKind.ethernet) return;
      var after = '';
      for (;;) {
        final (page, by) = await CollectionBookPool.instance.use(_localPath(x6), (b) async {
          final rows = await b.ask('SELECT path, who FROM xprs_by WHERE path > ? ORDER BY path LIMIT 200', [after]);
          return ([for (final r in rows) ?(await b.describe('${r[0]}'))?.file], rows);
        });
        if (by.isEmpty) return;
        after = '${by.last[0]}';
        for (final e in page) {
          if (downloads.byHash(e.shaHex) != null || _byRef(e.shaHex) != null) continue;
          await _download(x6, e);
        }
      }
    } catch (e) {
      LogService.instance.add('collections: what was added to $x6 is not fetched yet: $e');
    }
  }

  void _heardOfTeam(String x6, XprsPacket p) {
    var moved = false;
    // Who changes something as a moderator has said yes to being one.
    if (p.type == 'file' && _offers[x6]?.remove((p['f'] ?? '').split('-').first.toUpperCase()) != null) {
      unawaited(_saveModerators());
      moved = true;
    }
    for (final s in _sent) {
      if (s['x6'] != x6 || s['change'] != true) continue;
      final f = TorrentLog.instance.fateOf(x6, '${s['sub']}');
      if (f.state == s['state']) continue;
      s['state'] = f.state;
      if (f.words.isNotEmpty) s['why'] = f.words;
      moved = true;
      publish(XprsCollectionShelf.changedTopic, jsonEncode({'sent': s['sub'], 'id': x6, 'name': s['name'], 'state': f.state}));
    }
    if (moved) _saveSent();
    if (moved || p.type == 'file') _listChanged();
  }

  // ── Asked when somebody looks ──

  /// Whom to ask about torrent [x6]: the devices it names, and for one of
  /// somebody else whoever its follow knows.
  Set<String> _askFor(String x6) => {
        ...archivesOf(x6),
        for (final f in XprsCollectionFollows.instance.follows)
          if (f.id == x6 && !f.private) ...[f.holder, ...f.alt],
        if (keyOf(x6).isEmpty) ...XprsCollectionFollows.instance.archivers().take(3),
      }..remove('');

  /// Archive [a] hears whose callsign the person here has, once a run: who is named
  /// for a torrent is known by their key, and whoever names them asks for it there.
  Future<void> _sayWho(String a) async {
    if (!_toldWho.add(a)) return;
    final w = whoIAm();
    if (w == null || !await handTo(a, w).catchError((Object _) => false)) _toldWho.remove(a);
  }

  /// Asks what others did in torrent [id] and who has which role: when somebody
  /// opens it, and before a change is refused for want of a role. Waits for the
  /// first answer, [within] at most; asked again after [again] at the earliest.
  Future<void> freshen(String id,
      {Duration within = const Duration(seconds: 6), Duration again = const Duration(minutes: 1)}) async {
    final x6 = id.toUpperCase(), me = self().split('-').first.toUpperCase();
    if (me.isEmpty) return;
    final t = DateTime.now().millisecondsSinceEpoch;
    if (t - (_freshMs[x6] ?? 0) < again.inMilliseconds) return;
    if (_isSecret(x6)) {
      _freshMs[x6] = t;
      // A door that is shut is waited for a moment; what comes later is said then.
      await _meet(x6).timeout(within + const Duration(seconds: 3), onTimeout: () => false);
      return;
    }
    final to = _askFor(x6);
    if (to.isEmpty) return;
    _freshMs[x6] = t;
    final ids = <String>{}, came = Completer<void>();
    void heard(XprsPacket p) {
      if (ids.contains(p['r']) && p['code'] != '202' && !came.isCompleted) came.complete();
    }

    XprsIngest.resultListeners.add(heard);
    try {
      await Future.wait([
        for (final a in to)
          () async {
            final w = await signMine(XprsPacket.of({
              't': 'command', 'f': me, 'd': a, 'ts': xprsNowTs(), 'cmd': 'history', 'only': x6, 'kind': 'moderate',
            }).encode());
            ids.add(xprsIdentifierOf(w) ?? '');
            unawaited(_sayWho(a));
            await send(w);
          }()
              .catchError((Object e) => LogService.instance.add('collections: $a not asked about $x6: $e'))
      ]);
      await came.future.timeout(within, onTimeout: () {});
      await _changes.settled(x6, const Duration(seconds: 4));
    } finally {
      XprsIngest.resultListeners.remove(heard);
    }
  }

  // ── What this person may do, and does ──

  /// Owner, moderator, contributor or none: the person here in torrent [id].
  Future<TorrentRole> roleIn(String id) async {
    final c = id.toUpperCase();
    if (_ownPathOf(c) != null && keyOf(c).isNotEmpty) return TorrentRole.owner;
    return self().isEmpty ? TorrentRole.none : _changes.roleOf(c, self());
  }

  Future<String> _shaAt(String id, String path) async =>
      (await CollectionBookPool.instance.use(_localPath(id), (b) => b.describe(path)))?.file.shaHex ??
      (throw StateError('$path is not in the torrent'));

  /// Makes [c] in torrent [id] as the person here. Answers `{change, skipped?,
  /// some?}`, and `waiting` when somebody has to accept it first.
  Future<Map<String, Object?>> changeTorrent(String id, TorrentChange c, {bool send = false}) async {
    final x6 = id.toUpperCase(), me = self().split('-').first.toUpperCase();
    var role = await roleIn(x6);
    if (!role.adds && !send) {
      await freshen(x6, again: const Duration(seconds: 5));
      role = await roleIn(x6);
    }
    if (role == TorrentRole.owner) {
      final zx = _ownPath(x6);
      if (_jobs.containsKey(File(zx).absolute.path)) throw StateError('another operation is in progress for this torrent');
      final now = DateTime.now();
      final by = TorrentChangeBy(c,
          id: 'own-${now.microsecondsSinceEpoch}', who: me, ts: now.millisecondsSinceEpoch, role: role);
      final f = await CollectionBookPool.instance.use(zx, (b) => TorrentFold.fold(b, [by], signKey: keyOf(x6)));
      if (f != null) await _folded(x6, f);
      await _teamChanged(x6);
      return _saidOf(by.id, f?.past.singleOrNull);
    }
    if (me.isEmpty) throw StateError('no active profile to sign the change');
    if (!role.adds && !send) throw StateError('permission denied: only the owner, moderators and contributors can edit this torrent');
    final a = await _changes.write(c);
    final wire = await _signed({
      't': 'file', 'f': me, 'd': x6, 'ts': xprsNowTs(), 'file': a.ref.startsWith('file:') ? a.ref.substring(5) : a.ref,
      'size': '${a.size}', 'tag': 'collection', if (c.why.isNotEmpty) 'm': _short(c.why),
    });
    final said = await _sayToTorrent(x6, wire);
    await _changes.settle(x6);
    if (!role.adds) return {'change': said, 'waiting': true};
    final h = (await _changes.history(x6, limit: 20)).where((p) => p['id'] == said).firstOrNull;
    return {'change': said, if (h?['skipped'] != null) ...{'skipped': h!['skipped'], 'some': h['some']}};
  }

  static String _short(String words) => words.length > 60 ? '${words.substring(0, 57)}...' : words;

  static Map<String, Object?> _saidOf(String id, TorrentPast? p) =>
      {'change': id, if ((p?.skipped ?? 0) > 0) ...{'skipped': p!.skipped, 'some': p.some}};

  /// [fields] signed by the person here.
  Future<XprsPacket> _signed(Map<String, String?> fields) async {
    final p = XprsPacket.of(fields);
    if (!p.fits) throw StateError('the change exceeds the message size limit');
    return XprsPacket.parse(await signMine(p.encode()))!;
  }

  /// Keeps [p] here and gives it to the torrent: to its device and its archives.
  Future<String> _sayToTorrent(String x6, XprsPacket p) async {
    final id = xprsIdentifier(p);
    if (_isSecret(x6)) {
      TorrentLog.instance.keep(p, atDoor: true);
      unawaited(_giveAtDoors(x6, [p.encode()], sha: p.type == 'file' ? TorrentChanges.shaOf(p['file'] ?? '') : ''));
      return id;
    }
    TorrentLog.instance.keep(p);
    await send(p.encode());
    for (final a in _askFor(x6)) {
      unawaited(_sayWho(a));
      unawaited(handTo(a, p.encode()).catchError((Object _) => false));
    }
    return id;
  }

  Future<bool> _actAsMe(String x6, Map<String, String?> act) async {
    final me = self().split('-').first.toUpperCase();
    if (me.isEmpty) return false;
    await _sayToTorrent(x6, await _signed({'t': 'moderate', 'f': me, 'd': x6, 'ts': xprsNowTs(), ...act}));
    await _changes.settle(x6);
    _listChanged();
    return true;
  }

  static String _npub(Uint8List k) =>
      NostrCrypto.encodeNpub(k.map((b) => b.toRadixString(16).padLeft(2, '0')).join());

  Future<String?> _nameContributor(String x6, String who) async {
    if (!(await roleIn(x6)).decides) await freshen(x6, again: const Duration(seconds: 5));
    if (!(await roleIn(x6)).decides) return 'permission denied: only the owner and moderators can add contributors';
    final k = await _keyOfPerson(who);
    if (k == null) return 'the public key of $who was not found';
    await _actAsMe(x6, {'grant': who, 'k': _npub(k)});
    return null;
  }

  /// A file, or a folder when nothing is called [path]: with its '/'.
  Future<({String path, String sha})> _whatIs(String id, String path) =>
      CollectionBookPool.instance.use(_localPath(id), (b) async {
        final p = path.replaceAll(RegExp(r'/+$'), '');
        final f = path.endsWith('/') ? null : (await b.describe(p))?.file;
        if (f != null) return (path: p, sha: f.shaHex);
        if ((await b.filesUnder(p, limit: 1)).isNotEmpty && p.isNotEmpty) return (path: '$p/', sha: '');
        throw StateError('$path is not in the torrent');
      });

  /// Takes the file or folder [path] out of torrent [id].
  Future<Map<String, Object?>> removeFrom(String id, String path, {String why = ''}) async {
    final w = await _whatIs(id, path);
    return changeTorrent(id, TorrentChange([TorrentStep.remove(w.path, was: w.sha)], why: why.trim()));
  }

  /// Gives the file or folder [path] of torrent [id] the name and place [to]. A
  /// folder that is there is where it goes.
  Future<Map<String, Object?>> moveIn(String id, String path, String to, {String why = ''}) async {
    final w = await _whatIs(id, path);
    var want = to.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    final name = w.path.replaceAll(RegExp(r'/$'), '').split('/').last;
    if (want.isEmpty || to.trim().endsWith('/')) want = want.isEmpty ? name : '$want/$name';
    if (torrentPathRefusal(want) case final no?) throw StateError('unsupported name: $no');
    return changeTorrent(id,
        TorrentChange([TorrentStep.move(w.path, w.path.endsWith('/') ? '$want/' : want, was: w.sha)], why: why.trim()));
  }

  /// What happened to torrent [id], the newest first.
  Future<List<Map<String, Object?>>> historyOf(String id) async {
    await freshen(id, again: const Duration(seconds: 15));
    return [
        for (final h in await _changes.history(id.toUpperCase())) {...h, 'when': _when(h['ts'] as int)}
      ];
  }

  /// `2027-01-01 14:05`, by the clock here.
  static String _when(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).toString().substring(0, 16);

  /// Takes back change [change] of torrent [id]: a change as well.
  Future<Map<String, Object?>> undo(String id, String change) async {
    final back = await CollectionBookPool.instance.use(_localPath(id), (b) => TorrentFold.undoOf(b, change));
    if (back == null) throw StateError('this change can no longer be reverted');
    return changeTorrent(id, back);
  }

  /// Who has a role in torrent [id]: `{call, role, since, until?, asked?}`, the
  /// people whose role ended last; `me` the role of the person here.
  Future<Map<String, Object?>> team(String id) async {
    final c = id.toUpperCase(), now = DateTime.now().millisecondsSinceEpoch;
    await freshen(c, again: const Duration(seconds: 15));
    bool over(TorrentPerson p) => p.until != null && p.until! <= now;
    final all = (await _changes.people(c))..sort((a, b) => (over(a) ? 1 : 0) - (over(b) ? 1 : 0));
    return {
      'me': (await roleIn(c)).name,
      'open': TorrentLog.instance.takesFiles(c),
      if (TorrentLog.instance.stoppedIn(c) case final s when s.isNotEmpty) 'stopped': s,
      'rows': [
        for (final p in all)
          {
            'call': p.who, 'role': p.role.name, 'since': p.since, 'until': ?p.until,
            if (_offers[c]?.containsKey(p.who) == true) 'asked': true,
          }
      ],
    };
  }

  // ── Adding and sending files ──

  static const String _draftsDir = '.drafts';
  /// The torrent a draft is for.
  String _draftOf(String zx) => zx.split('/').last.split('-').first;
  bool _isDraft(String zx) => zx.startsWith('$dir/$_draftsDir/');

  /// Adds the file or folder [from] of this device to torrent [id] of somebody
  /// else, at folder [at]: at once with a role in it, else as something sent
  /// that waits for a yes. Nothing is copied: the files are given from where
  /// they lie. They are read first, as work of this torrent ([jobs]).
  Future<Map<String, Object?>> addToOthers(String id, String from, {String at = '', String why = ''}) async {
    final x6 = id.toUpperCase();
    if (keyOf(x6).isNotEmpty) throw StateError('you own this torrent. Use add instead');
    if (self().isEmpty) throw StateError('no active profile to sign the change');
    if (await FileSystemEntity.type(from) == FileSystemEntityType.notFound) throw StateError('file not found: $from');
    final base = at.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    if (base.isNotEmpty) {
      if (torrentPathRefusal('$base/a') case final no?) throw StateError('unsupported folder name: $no');
    }
    // A folder is added as that folder, not as its files alone.
    final name = from.replaceAll(RegExp(r'/+$'), '').split('/').last;
    final folder = await FileSystemEntity.isDirectory(from);
    final to = !folder ? base : [if (base.isNotEmpty) base, torrentSafeName(name)].join('/');
    var role = await roleIn(x6);
    if (!role.adds) {
      await freshen(x6, again: const Duration(seconds: 5));
      role = await roleIn(x6);
    }
    if (!role.adds && !TorrentLog.instance.takesFiles(x6)) {
      throw StateError('submissions are disabled for this torrent');
    }
    final zx = '$dir/$_draftsDir/$x6-${DateTime.now().microsecondsSinceEpoch}';
    _start(zx, {
      'x6': x6, 'from': File(from).absolute.path, 'at': to, 'why': why.trim(), 'name': name,
      'kind': role.adds ? 'add' : 'send',
    });
    return {'reading': true, if (!role.adds) 'waiting': true};
  }

  void _draftSays(String zx, CollectionJob job, List m) {
    final d = _drafts[zx] ??= _Draft();
    switch (m[0]) {
      case 'batch':
        d.lists.addAll(Map<String, String>.from(m[3] as Map));
      case 'thumbs':
        for (final t in m[2] as List) {
          final jpg = (t as List)[3] as Uint8List;
          if (d.thumbBytes + jpg.length > TorrentChange.thumbsMax) break;
          d.thumbBytes += jpg.length;
          d.thumbs.add((shaHex: t[0] as String, width: t[1] as int, height: t[2] as int, jpg: jpg));
        }
      case 'left':
        d.left = List<String>.from(m[3] as List);
        return;
    }
    _worker?.send(['ack', m[1]]);
  }

  /// The files of [zx] are read: said to the torrent.
  Future<void> _draftEnds(String zx, CollectionJob job, String state, String? error) async {
    final d = _drafts.remove(zx) ?? _Draft();
    final spec = job._spec ?? const <String, String>{};
    final x6 = job.id, name = spec['name'] ?? '';
    job.state = state;
    job.error = state == 'done' ? null : error;
    if (state != 'done') return;
    try {
      final db = _index ??= openStoreDb('$dir/${XprsCollectionShelf.indexFile}', pageSize: 4096);
      final steps = <TorrentStep>[];
      var bytes = 0, files = 0, last = '';
      final said = <String>[];
      var waiting = false;
      Future<void> say() async {
        if (steps.isEmpty) return;
        final mine = {for (final s in steps) s.sha};
        final r = await changeTorrent(
            x6, TorrentChange([...steps], why: spec['why'] ?? '', thumbs: [for (final t in d.thumbs) if (mine.contains(t.shaHex)) t]),
            send: true);
        said.add('${r['change']}');
        waiting = r['waiting'] == true;
        steps.clear();
      }

      for (;;) {
        final page = db.select(
            'SELECT path, size, sha FROM files WHERE zx = ? AND path > ? ORDER BY path LIMIT 500', [zx, last]);
        if (page.isEmpty) break;
        last = page.last['path'] as String;
        // Somebody who only sends may not have the list here.
        final had = pathOf(x6) == null
            ? const <String, String>{}
            : await CollectionBookPool.instance.use(_localPath(x6), (b) async => {
                  for (final r in page)
                    if ((await b.describe('${r['path']}'))?.file case final f?) f.path: f.shaHex
                });
        for (final r in page) {
          final path = '${r['path']}', sha = [for (final x in r['sha'] as List) (x as int).toRadixString(16).padLeft(2, '0')].join();
          if (had[path] == sha) continue;
          final size = (r['size'] as num).toInt();
          steps.add(TorrentStep.add(path, sha: sha, size: size, list: d.lists[path] ?? '', was: had[path] ?? ''));
          files++;
          bytes += size;
          if (steps.length == TorrentChange.stepsMax) await say();
        }
      }
      await say();
      if (said.isEmpty) throw StateError(d.left.isEmpty ? 'all files are already in the torrent' : 'unsupported file names: ${d.left.first}');
      if (_gave.add(x6)) CollectionState.at(dir).put('gave', _gave.toList());
      for (final c in said) {
        _sent.add({
          'sub': c, 'x6': x6, 'zx': zx, 'torrent': _nameOf(x6), 'name': name, 'at': spec['at'] ?? '', 'change': true,
          'files': files, 'size': bytes, 'disk': spec['from'], 'ms': DateTime.now().millisecondsSinceEpoch,
          'state': waiting ? 'waiting' : 'accepted', if (d.left.isNotEmpty) 'left': d.left,
        });
      }
      while (_sent.length > XprsCollectionShelf.sentMax) {
        _sent.removeAt(0);
      }
      _saveSent();
      _onHolding(x6);
      publish(XprsCollectionShelf.changedTopic,
          jsonEncode({'added': x6, 'name': name, 'files': files, 'waiting': waiting, if (d.left.isNotEmpty) 'left': d.left.length}));
    } catch (e) {
      job
        ..state = 'failed'
        ..error = e is StateError ? e.message : '$e';
    }
  }

  /// Archive [a] hears how things stand in own torrent [x6], as far as it did not
  /// take it yet: it may not have known the torrent when that was said.
  Future<void> _tellStanding(String x6, String a) async {
    final st = CollectionState.at(dir);
    final told = Map<String, Object?>.from(st.get('standing') as Map? ?? const {});
    final k = '$x6|$a';
    for (final w in TorrentLog.instance.standing(x6, told[k] as int? ?? 0)) {
      if (!await handTo(a, w.wire).catchError((Object _) => false)) return;
      final now = Map<String, Object?>.from(st.get('standing') as Map? ?? const {})..[k] = w.at;
      st.put('standing', now);
    }
  }

  /// What this person gave to torrent [x6] is on another device too: then it may be
  /// deleted here. Others that have some of the torrent are asked what they have,
  /// when somebody looks at the list of what was sent, every ten minutes at most.
  Future<void> _lookForCopies(String x6) async {
    final t = DateTime.now().millisecondsSinceEpoch;
    final open = [
      for (final s in _sent)
        if (s['x6'] == x6 && s['change'] == true && s['safe'] != true && (s['state'] == 'accepted' || s['state'] == 'part')) s
    ];
    if (open.isEmpty || t - (_copiesMs[x6] ?? 0) < const Duration(minutes: 10).inMilliseconds) return;
    _copiesMs[x6] = t;
    final me = {self().split('-').first.toUpperCase(), DeviceIdentity.instance.callsign.toUpperCase()};
    final who = {
      for (final c in [...archivesOf(x6), ..._knownHolders(x6)]) c.split('-').first.toUpperCase()
    }..removeWhere((c) => c.isEmpty || me.contains(c));
    final have = (await Future.wait([
      for (final c in who.take(12)) XprsCollectionShelf.askHeld(c, x6).catchError((Object _) => null)
    ])).nonNulls.toList();
    if (have.isEmpty || !_started) return;
    final db = _index ??= openStoreDb('$dir/${XprsCollectionShelf.indexFile}', pageSize: 4096);
    var found = false;
    for (final s in open) {
      var all = true;
      for (var last = ''; all;) {
        final page = db.select('SELECT path, sha FROM files WHERE zx = ? AND path > ? ORDER BY path LIMIT 500', [s['zx'], last]);
        if (page.isEmpty) break;
        last = '${page.last['path']}';
        for (final r in page) {
          final sha = [for (final x in r['sha'] as List) (x as int).toRadixString(16).padLeft(2, '0')].join();
          // A file that was not taken into the torrent needs no copy.
          final inIt = pathOf(x6) == null ||
              await CollectionBookPool.instance.use(_localPath(x6), (b) => b.pathOfSha(XprsCollectionShelf._hexBytes(sha))) != null;
          if (inIt && !have.any((h) => h.whole || h.prefixes.any((p) => p.isNotEmpty && sha.startsWith(p.toLowerCase())))) {
            all = false;
            break;
          }
        }
      }
      if (all) found = s['safe'] = true;
    }
    if (!found) return;
    _saveSent();
    _listChanged();
  }

  // ── What was sent, for who decides ──

  /// Is [sub] a change that waits, and not a single file of an older version?
  bool isChange(String id, String sub) => TorrentLog.instance.waitingChanges(id).any((s) => s.id == sub);

  /// May everybody send files to own torrent [id]? Nobody may until its owner
  /// says so.
  Future<String?> setSending(String id, bool on) async {
    final c = id.toUpperCase();
    final own = _ownPathOf(c);
    if (own == null || keyOf(c).isEmpty) return 'permission denied: only the owner can change this setting';
    await _actAsCollection(c, {'state': on ? 'open' : 'closed'});
    _listChanged();
    return null;
  }

  /// Takes nothing from [who] any more, and refuses what waits of theirs. One
  /// who is named a contributor later is heard again.
  Future<String?> stopSender(String id, String who) async {
    final c = id.toUpperCase(), w = who.trim().toUpperCase().split('-').first;
    final role = await roleIn(c);
    if (!role.decides) return 'permission denied: only the owner and moderators can review requests';
    if (await _changes.roleOf(c, w) != TorrentRole.none) return '$w is a team member. Remove the role first';
    final act = {'revoke': w};
    role == TorrentRole.owner ? await _actAsCollection(c, act) : await _actAsMe(c, act);
    for (final s in TorrentLog.instance.waitingChanges(c).where((s) => s.who == w).toList()) {
      await refuseChange(c, s.id);
    }
    return null;
  }

  /// What waits for a decision in torrent [id], the oldest first: `{sub, from,
  /// at, words, files, bytes, rows: [..]}`; without `files` while its content is
  /// on its way. `here`: files that are in the torrent already, by their hash.
  Future<List<Map<String, Object?>>> requests(String id) async {
    final x6 = id.toUpperCase();
    await freshen(x6, again: const Duration(seconds: 15));
    final path = pathOf(x6);
    return [
      // Single files, as versions before 1.17.38 send them.
      ...submissions(x6),
      for (final w in await _changes.waiting(x6))
        {
          'sub': w.said.id, 'from': w.said.who, 'at': w.said.ts, 'change': true,
          'words': w.change?.why ?? w.said.words,
          if (w.change case final c?) ...{
            'files': c.added, 'bytes': c.bytes,
            'rows': [
              for (final (i, s) in c.steps.take(XprsCollectionShelf.pageMax).indexed)
                {
                  'n': i, 'path': s.path, 'size': s.size, 'sha': s.sha,
                  'thumb': ?await _thumbFile(c, s.sha),
                  if (path != null)
                    'here': ?await CollectionBookPool.instance.use(_localPath(x6), (b) => b.pathOfSha(XprsCollectionShelf._hexBytes(s.sha))),
                }
            ],
          },
        }
    ];
  }

  /// The small picture of file [sha] that came with change [c], as a file here.
  Future<String?> _thumbFile(TorrentChange c, String sha) async {
    final t = c.thumbs.where((t) => t.shaHex == sha).firstOrNull;
    if (t == null) return null;
    final f = File('$thumbDir/$sha.jpg');
    if (await f.exists()) return f.path;
    await f.parent.create(recursive: true);
    await File('${f.path}.part').writeAsBytes(t.jpg, flush: true);
    await File('${f.path}.part').rename(f.path);
    return f.path;
  }

  /// Accepts what was sent as [sub] to torrent [id]; [only]: these of its files;
  /// [at]: into this folder instead.
  Future<Map<String, Object?>> acceptChange(String id, String sub, {List<int>? only, String at = ''}) async {
    final x6 = id.toUpperCase();
    final w = (await _changes.waiting(x6)).where((w) => w.said.id == sub).firstOrNull;
    if (w == null) throw StateError('request not found');
    final c = w.change ?? (throw StateError('the request is still being received. Try again later'));
    final role = await roleIn(x6);
    if (!role.decides) throw StateError('permission denied: only the owner and moderators can review requests');
    final base = at.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    final part = only != null && only.length < c.steps.length || base.isNotEmpty;
    final mine = !part
        ? c
        : TorrentChange([
            for (final (i, s) in c.steps.indexed)
              if (only == null || only.contains(i))
                TorrentStep.add(base.isEmpty ? s.path : '$base/${s.path.split('/').last}',
                    sha: s.sha, size: s.size, list: s.list, title: s.title, description: s.description, tags: s.tags),
          ], why: c.why, from: w.said.who, thumbs: c.thumbs);
    if (mine.steps.isEmpty) throw StateError('select at least one file');
    if (role == TorrentRole.owner) {
      final zx = _ownPath(x6);
      if (_jobs.containsKey(File(zx).absolute.path)) throw StateError('another operation is in progress for this torrent');
      final f = await CollectionBookPool.instance.use(
          zx,
          (b) => TorrentFold.fold(b, [
                TorrentChangeBy(mine, id: sub, who: w.said.who, ts: w.said.ts, role: TorrentRole.moderator, by: self())
              ], signKey: keyOf(x6)));
      await _actAsCollection(x6, {'r': sub, 'add': 'file'}, to: w.said.who);
      if (f != null) await _folded(x6, f);
      await _teamChanged(x6);
      return _saidOf(sub, f?.past.singleOrNull);
    }
    if (!part) {
      await _actAsMe(x6, {'r': sub, 'add': 'file'});
      unawaited(handTo(w.said.who, TorrentLog.instance.wireOf(x6, sub) ?? '').catchError((Object _) => false));
      return {'change': sub};
    }
    final a = await _changes.write(mine);
    final id2 = await _sayToTorrent(
        x6,
        await _signed({
          't': 'file', 'f': self().split('-').first.toUpperCase(), 'd': x6, 'ts': xprsNowTs(),
          'file': a.ref.startsWith('file:') ? a.ref.substring(5) : a.ref, 'size': '${a.size}', 'tag': 'collection', 'r': sub,
        }));
    await _changes.settle(x6);
    return {'change': id2};
  }

  /// Refuses what was sent as [sub], with a few words on why for its sender.
  Future<bool> refuseChange(String id, String sub, {String why = ''}) async {
    final x6 = id.toUpperCase();
    final w = TorrentLog.instance.waitingChanges(x6).where((s) => s.id == sub).firstOrNull;
    if (w == null) return false;
    final act = {'r': sub, 'hide': 'message', if (why.trim().isNotEmpty) 'm': _short(why.trim())};
    final role = await roleIn(x6);
    if (!role.decides) throw StateError('permission denied: only the owner and moderators can review requests');
    if (role == TorrentRole.owner) {
      await _actAsCollection(x6, act, to: w.who);
    } else {
      await _actAsMe(x6, act);
    }
    _listChanged();
    return true;
  }
}
