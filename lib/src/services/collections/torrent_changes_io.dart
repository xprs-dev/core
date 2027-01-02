/*
 * The changes of several people to a torrent, on every device that has to do
 * with it (app docs/plan-torrents-together.md §3 and §4).
 *
 * A change is announced by a signed `t:file` to the `X6` and kept in the log
 * (torrent_log_io.dart); here its content, a small zx archive, is fetched,
 * kept and given to whoever asks for it by its hash. Then:
 *
 *   the device with the key    puts it into the signed list, and says so
 *   whoever follows            puts it into a working copy of the list, which
 *                              is what screens, searches and downloads read
 *                              ([shown]), until the signed list has it
 *   an archive of the torrent  only keeps it, for both
 *
 * Nothing asks on a clock: a change heard, a list that grew, somebody in reach
 * again are the reasons to look.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:reticulum/reticulum.dart';
import 'package:zx/zx.dart';

import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import '../xprs/xprs_packet.dart';
import 'collection_book_io.dart';
import 'collection_pool_io.dart';
import 'collection_state_io.dart';
import 'torrent_change.dart';
import 'torrent_fold_io.dart';
import 'torrent_log_io.dart';

/// A change that waits for a decision, with what is in it once it is here.
typedef TorrentWaiting = ({TorrentSaid said, TorrentChange? change});

class TorrentChanges implements AsyncRangedFileSource {
  TorrentChanges._();
  static final TorrentChanges instance = TorrentChanges._();
  static TorrentChanges debugFresh(TorrentLog log) => TorrentChanges._()..log = log;

  TorrentLog log = TorrentLog.instance;

  /// The entry of the archive a change is.
  static const String entry = 'change.jsonl';

  // ── What the host says ──

  /// Reads a range of [ref] at [holder]: the bytes and the whole size
  /// (XprsCollectionFollows, as a list is read).
  Future<(Uint8List, int)?> Function(String x6, String holder, String ref, int offset, int length)? range;

  /// Who may have the changes to torrent [x6] besides who made them: its archives.
  Iterable<String> Function(String x6) sources = (_) => const [];

  /// The signed list of torrent [x6] on this device, and the nsec it is signed
  /// with when it is one's own ('' for others); null: none here.
  ({String path, String key})? Function(String x6) listOf = (_) => null;

  /// Other work writes the own list [path] now; [settle] is called after it.
  bool Function(String path) busy = (_) => false;

  /// Own torrent [x6] has changes in its list now.
  Future<void> Function(String x6, TorrentFolded f)? folded;

  /// Torrent [x6] is another one on the screen now, or has more that waits.
  void Function(String x6)? changed;

  /// Acts as torrent [x6] (signed by it, told to its archives and to [to]).
  Future<void> Function(String x6, Map<String, String?> act, {String to})? act;

  int Function() now = () => DateTime.now().millisecondsSinceEpoch;

  String? _dir;
  final Map<String, _One> _of = {};
  final Map<String, TorrentChange> _read = {};
  final Map<String, Future<bool>> _fetching = {};
  final Map<String, int> _failedMs = {};
  final Map<String, Timer> _later = {};

  /// Since when a change that counts is not to be had, by its id.
  final Map<String, int> _missed = {};

  /// What the log's changes are kept in: one file each, named by its hash.
  String get _files => '$_dir/changes';
  String get _shown => '$_dir/.shown';

  Future<void> start(String dir) async {
    if (_dir != null) return;
    _dir = dir;
    log.kept.add(_kept);
    RnsService.instance.addFileSource(this);
    final st = CollectionState.at(dir);
    try {
      await st.open();
      for (final e in (st.get('shown') as Map? ?? const {}).entries) {
        final v = e.value as Map;
        if (!await File('$_shown/${e.key}.zx').exists()) continue;
        _of['${e.key}'] = _One()
          ..base = v['base'] as int
          ..path = '${v['path']}'
          ..ids = [for (final i in v['ids'] as List) '$i'];
      }
      await _tidy();
    } catch (e) {
      LogService.instance.add('torrents: the changes were not read: $e');
    }
  }

  Future<void> stop() async {
    log.kept.remove(_kept);
    RnsService.instance.removeFileSource(this);
    for (final t in _later.values) {
      t.cancel();
    }
    _later.clear();
    for (final o in _of.values.toList()) {
      await o.work;
    }
    _of.clear();
    _read.clear();
    _fetching.clear();
    _failedMs.clear();
    _missed.clear();
    _dir = null;
  }

  /// Files of changes that the log has forgotten.
  Future<void> _tidy() async {
    final d = Directory(_files);
    if (!await d.exists()) return;
    final cut = DateTime.now().subtract(TorrentLog.keptFor);
    await for (final f in d.list(followLinks: false)) {
      if (f is File && (await f.lastModified()).isBefore(cut)) await f.delete();
    }
  }

  // ── The content of a change ──

  static String shaOf(String ref) {
    final r = MediaRef.parse(ref.startsWith('file:') ? ref : 'file:$ref');
    return r == null ? '' : MediaRef.b64uToHex(r.sha256) ?? '';
  }

  String _fileOf(String sha) => '$_files/$sha.zx';

  /// Writes [c] as the archive that is announced; its reference and size.
  Future<({String ref, int size, String sha})> write(TorrentChange c) async {
    final tmp = await Directory.systemTemp.createTemp('xprs_change_');
    try {
      final text = File('${tmp.path}/$entry');
      await text.writeAsString(c.encode());
      final at = '${tmp.path}/c.zx';
      final a = await ZxArchive.create(
          at,
          [
            ZxSource(text.path, storedAs: entry),
            for (final t in c.thumbs)
              ZxSource((await (await File('${tmp.path}/t/${t.shaHex}').create(recursive: true)).writeAsBytes(t.jpg)).path,
                  storedAs: 'thumbs/${t.shaHex}.jpg'),
          ],
          options: const ZxOptions());
      await a.close();
      final bytes = await _bytesIn(File(at));
      if (bytes == null || bytes.length > TorrentChange.bytesMax) throw StateError('the change is too large. Add the files in smaller groups');
      final sha = sha256.convert(bytes).toString();
      await _keep(sha, bytes);
      return (ref: xprsFileRefOf(sha, 'zx'), size: bytes.length, sha: sha);
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  Future<void> _keep(String sha, List<int> bytes) async {
    final to = File(_fileOf(sha));
    await to.parent.create(recursive: true);
    await File('${to.path}.part').writeAsBytes(bytes, flush: true);
    await File('${to.path}.part').rename(to.path);
  }

  /// What is in the change with hash [sha]; null: not here, or none.
  Future<TorrentChange?> _open(String sha) async {
    final had = _read[sha];
    if (had != null) return had;
    final f = File(_fileOf(sha));
    if (sha.isEmpty || !await f.exists()) return null;
    try {
      final a = await ZxArchive.open(f.path);
      try {
        final item = a.items.where((i) => i.path == entry).firstOrNull;
        final size = item?.size ?? 0;
        if (item == null || size == 0 || size > TorrentChange.bytesMax * 4) return null;
        final b = await a.readRange(item, 0, size);
        if (b == null) return null;
        final thumbs = <String, Uint8List>{};
        var all = 0;
        for (final i in a.items) {
          final n = i.size ?? 0;
          if (!i.path.startsWith('thumbs/') || n == 0 || (all += n) > TorrentChange.thumbsMax) continue;
          final jpg = await a.readRange(i, 0, n);
          if (jpg != null) thumbs[i.path.substring(7).split('.').first] = jpg;
        }
        final c = TorrentChange.decode(utf8.decode(b), thumb: (h) => thumbs[h]);
        if (c == null) return null;
        // A few at hand: a screen asks for the same ones again.
        if (_read.length >= 32) _read.remove(_read.keys.first);
        return _read[sha] = c;
      } finally {
        await a.close();
      }
    } catch (e) {
      LogService.instance.add('torrents: a change is none: $e');
      return null;
    }
  }

  /// Fetches the content of [s] from whoever may have it: who made it, who is
  /// named for the torrent. True when it is here.
  Future<bool> _fetch(String x6, TorrentSaid s) {
    final sha = shaOf(s.ref);
    if (sha.isEmpty || s.size <= 0 || s.size > TorrentChange.bytesMax) return Future.value(false);
    final had = _failedMs[sha];
    if (had != null && now() - had < const Duration(seconds: 15).inMilliseconds) return Future.value(false);
    return _fetching[sha] ??= () async {
      try {
        if (await File(_fileOf(sha)).exists()) return true;
        // Each a moment after the one before, and the first that gives it: one that
        // is asleep, the owner mostly, kept the others waiting for 40 s.
        final named = [for (final c in [...log.devicesOf(x6), ...sources(x6)]) c.split('-').first.toUpperCase()];
        final from = {if (log.answersFor(x6)) s.who, ...named, s.who}..remove('');
        final got = Completer<List<int>?>();
        var left = from.length;
        for (final (i, c) in from.indexed) {
          unawaited(() async {
            if (i > 0) {
              await Future.any<Object?>([got.future, Future<void>.delayed(Duration(seconds: 2 * i))]);
              if (got.isCompleted) return;
            }
            final b = await _from(x6, c, s).catchError((Object _) => null);
            if (b != null && !got.isCompleted) got.complete(b);
            if (--left == 0 && !got.isCompleted) got.complete(null);
          }());
        }
        final bytes = from.isEmpty ? null : await got.future;
        if (bytes != null) {
          await _keep(sha, bytes);
          _failedMs.remove(sha);
          return true;
        }
      } catch (e) {
        LogService.instance.add('torrents: a change to $x6 was not fetched: $e');
      }
      _failedMs[sha] = now();
      return false;
    }().whenComplete(() {
      _fetching.remove(sha);
    });
  }

  /// The content of [s] from [holder], whole and right; null: not from there.
  Future<List<int>?> _from(String x6, String holder, TorrentSaid s) async {
    final got = BytesBuilder(copy: false);
    while (got.length < s.size) {
      final n = s.size - got.length < 1 << 18 ? s.size - got.length : 1 << 18;
      final r = await range?.call(x6, holder, s.ref, got.length, n).timeout(const Duration(seconds: 40), onTimeout: () => null);
      if (r == null || r.$1.isEmpty) return null;
      got.add(r.$1);
    }
    final bytes = got.takeBytes();
    return bytes.length == s.size && sha256.convert(bytes).toString() == shaOf(s.ref) ? bytes : null;
  }

  // ── Given by its hash ──

  static String _hex(List<int> b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
  File? _given(List<int> hash) {
    if (_dir == null || _hidden(_hex(hash))) return null;
    final f = File(_fileOf(_hex(hash)));
    return f.existsSync() ? f : null;
  }

  /// A change is given on any network: it is small, and somebody waits for it.
  bool gives(String shaHex) => _dir != null && !_hidden(shaHex) && File(_fileOf(shaHex)).existsSync();

  /// Of a private torrent: given at its doors alone.
  bool _hidden(String shaHex) {
    final x6 = log.ofChange(base64Url.encode([for (var i = 0; i < 64; i += 2) int.parse(shaHex.substring(i, i + 2), radix: 16)]).replaceAll('=', ''));
    return x6.isNotEmpty && log.secret(x6);
  }

  /// The content of the change with hash [sha], and one that came with its
  /// announcement.
  Future<Uint8List?> bytesOf(String sha) async {
    final f = File(_fileOf(sha));
    return sha.isEmpty || !await f.exists() ? null : await _bytesIn(f);
  }

  /// A change as it lies here; null when it is larger than one may be.
  static Future<Uint8List?> _bytesIn(File f) async {
    final b = BytesBuilder(copy: false);
    await for (final part in f.openRead(0, TorrentChange.bytesMax + 1)) {
      b.add(part);
    }
    return b.length > TorrentChange.bytesMax ? null : b.takeBytes();
  }

  Future<void> take(Uint8List bytes) async {
    if (bytes.length > TorrentChange.bytesMax) return;
    final sha = sha256.convert(bytes).toString();
    if (await File(_fileOf(sha)).exists()) return;
    await _keep(sha, bytes);
    if (await _open(sha) == null) await File(_fileOf(sha)).delete(); // not a change
  }

  @override
  Uint8List? read(Uint8List fileHash) => null;

  @override
  Future<Uint8List?> readRangeAsync(Uint8List fileHash, int offset, int length) async {
    final f = _given(fileHash);
    if (f == null) return null;
    final b = BytesBuilder(copy: false);
    await for (final p in f.openRead(offset, offset + length)) {
      b.add(p);
    }
    return b.takeBytes();
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final f = _given(fileHash);
    return f == null ? null : PieceMask.full(await f.length(), pieceSize);
  }

  // ── What counts, and what it makes of the list ──

  void _kept(String x6, XprsPacket p) {
    if (p.type == 'file' && !TorrentLog.isChange(p)) return;
    unawaited(settle(x6));
  }

  /// The list of a torrent as it is now for whoever reads it: [path], the signed
  /// one, or the working copy with the changes that are not in it yet.
  String shown(String path) {
    for (final e in _of.entries) {
      if (e.value.path == File(path).absolute.path) return '$_shown/${e.key}.zx';
    }
    return path;
  }

  /// Torrents that are shown with changes their list does not have.
  bool get any => _of.values.any((o) => o.ids.isNotEmpty);

  /// Brings torrent [x6] up to the changes known. One after another for each
  /// torrent; asked again meanwhile, it runs once more.
  Future<void> settle(String x6) {
    final c = x6.toUpperCase();
    if (_dir == null) return Future.value();
    final o = _of[c] ??= _One();
    if (o.working) {
      o.again = true;
      return o.work;
    }
    o.working = true;
    return o.work = () async {
      try {
        do {
          o.again = false;
          await _settle(c, o);
        } while (o.again && _dir != null);
      } catch (e, st) {
        LogService.instance.add('torrents: the changes to $c were not put in: $e ${'$st'.split('\n').take(3).join(' ')}');
      } finally {
        o.working = false;
        if (o.ids.isEmpty && o.path.isEmpty && o.waits.isEmpty && identical(_of[c], o)) _of.remove(c);
      }
    }();
  }

  /// Until what was heard of torrent [x6] is fetched and put in, [within] at most.
  Future<void> settled(String x6, Duration within) async {
    final end = now() + within.inMilliseconds;
    await settle(x6);
    while (_fetching.isNotEmpty && now() < end) {
      await Future.any(_fetching.values.toList())
          .timeout(Duration(milliseconds: end - now() + 1), onTimeout: () => false);
      await settle(x6);
    }
  }

  /// Until what was heard is fetched and put in (tests).
  Future<void> idle() async {
    await Future.wait([for (final o in _of.values.toList()) o.work, ..._fetching.values.toList()]);
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> _settle(String x6, _One o) async {
    final said = [...log.counting(x6), ...log.waitingChanges(x6)];
    final here = <String, TorrentChange>{};
    final missing = <TorrentSaid>[];
    for (final s in said) {
      final c = await _open(shaOf(s.ref));
      c == null ? missing.add(s) : here[s.id] = c;
    }
    for (final s in missing) {
      // Whoever comes later looks again; one that arrives settles this again.
      unawaited(_fetch(x6, s).then((ok) {
        if (ok && _dir != null) unawaited(settle(x6));
      }));
    }
    // What waits is another: said to whoever decides on it.
    final waits = [for (final s in log.waitingChanges(x6)) '${s.id}${here.containsKey(s.id) ? '' : '?'}'].join(' ');
    if (waits != o.waits) {
      o.waits = waits;
      changed?.call(x6);
    }
    final list = listOf(x6);
    if (list == null) {
      if (said.isNotEmpty) changed?.call(x6);
      return; // an archive: kept and given, no more
    }
    final path = File(list.path).absolute.path;
    if (!await File(path).exists()) return;
    final counting = log.counting(x6);
    final inIt = await CollectionBookPool.instance.use(path, (b) => TorrentFold.among(b, [for (final s in counting) s.id]));
    final open = [for (final s in counting) if (!inIt.contains(s.id)) s];
    if (list.key.isNotEmpty) {
      await _foldOwn(x6, path, list.key, open, here);
    } else {
      await _foldShown(x6, o, path, [for (final s in open) if (here.containsKey(s.id)) s], here);
    }
  }

  TorrentChangeBy _by(String x6, TorrentSaid s, TorrentChange c) {
    final role = log.roleAt(x6, s.who, s.ts);
    // Accepted by a moderator or the owner: it counts as what they did, and the
    // files are those of whoever sent them.
    return TorrentChangeBy(c,
        id: s.id, who: s.who, ts: s.ts, by: s.by == x6 ? 'Owner' : s.by, role: role == TorrentRole.none ? TorrentRole.moderator : role);
  }

  /// A change that is not here holds up the later ones for this long, so they
  /// are put in as they were made.
  static const Duration waitFor = Duration(minutes: 10);

  Future<void> _foldOwn(String x6, String path, String key, List<TorrentSaid> open, Map<String, TorrentChange> here) async {
    if (busy(path)) return; // settled again after it
    final ready = <TorrentSaid>[];
    for (final s in open) {
      if (here.containsKey(s.id)) {
        ready.add(s);
        continue;
      }
      final since = _missed[s.id] ??= now();
      final left = since + waitFor.inMilliseconds - now();
      if (left <= 0) continue;
      _later[x6] ??= Timer(Duration(milliseconds: left + 1000), () {
        _later.remove(x6);
        unawaited(settle(x6));
      });
      break;
    }
    // With the key each callsign means, so that others need nobody to ask.
    final roles = [
      for (final p in log.people(x6))
        (who: p.who, role: p.role, since: p.since, until: p.until,
          key: p.key.isNotEmpty ? p.key : _hex(log.keyFor(x6, p.who) ?? const []))
    ];
    final f = await CollectionBookPool.instance.use(path,
        (b) => TorrentFold.fold(b, [for (final s in ready) _by(x6, s, here[s.id]!)], signKey: key, roles: roles.isEmpty ? null : roles));
    if (f == null) return;
    await folded?.call(x6, f);
    for (final s in ready) {
      await act?.call(x6, {'r': s.id, 'add': 'file'}, to: s.who);
    }
    changed?.call(x6);
  }

  Future<void> _foldShown(String x6, _One o, String path, List<TorrentSaid> open, Map<String, TorrentChange> here) async {
    final want = [for (final s in open) s.id];
    final base = await File(path).length();
    final at = '$_shown/$x6.zx';
    if (want.isEmpty) {
      if (o.path.isEmpty) return;
      CollectionBookPool.instance.forget(at);
      o
        ..ids = const []
        ..path = '';
      _save();
      await _gone(at);
      changed?.call(x6);
      return;
    }
    // More of the same: the new ones are put on top. Anything else (the list
    // grew, an earlier one came late, one does not count any more): made anew.
    final on = o.path == path && o.base == base && o.ids.length <= want.length &&
        [for (var i = 0; i < o.ids.length; i++) o.ids[i] == want[i]].every((x) => x) && await File(at).exists();
    if (on && o.ids.length == want.length) return;
    final todo = [for (final s in on ? open.skip(o.ids.length) : open) _by(x6, s, here[s.id]!)];
    if (on) {
      await CollectionBookPool.instance.use(at, (b) => TorrentFold.fold(b, todo, signKey: ''));
    } else {
      final next = '$at.next';
      await Directory(_shown).create(recursive: true);
      await _gone(next);
      await File(path).copy(next);
      final b = await XprsCollectionBook.open(next);
      try {
        await TorrentFold.fold(b, todo, signKey: '');
      } finally {
        await b.close();
      }
      CollectionBookPool.instance.forget(at);
      await File(next).rename(at);
      await _gone(next);
    }
    o
      ..base = base
      ..path = path
      ..ids = want;
    _save();
    changed?.call(x6);
  }

  static Future<void> _gone(String at) async {
    for (final f in [File(at), File('$at.zx-lock')]) {
      if (await f.exists()) await f.delete();
    }
  }

  void _save() {
    if (_dir == null) return;
    CollectionState.at(_dir!).put('shown', {
      for (final e in _of.entries)
        if (e.value.path.isNotEmpty) e.key: {'base': e.value.base, 'path': e.value.path, 'ids': e.value.ids},
    });
  }

  /// Nothing of torrent [x6] is shown here any more.
  Future<void> forget(String x6) async {
    final o = _of.remove(x6.toUpperCase());
    if (o == null) return;
    final at = '$_shown/${x6.toUpperCase()}.zx';
    CollectionBookPool.instance.forget(at);
    _save();
    await _gone(at);
  }

  // ── For the screens ──

  /// What [who] may do in torrent [x6] now: by the signed list, and by what was
  /// said since.
  Future<TorrentRole> roleOf(String x6, String who) async {
    final w = who.split('-').first.toUpperCase();
    return (await people(x6)).where((p) => p.who == w && (p.until == null || p.until! > now())).firstOrNull?.role ??
        TorrentRole.none;
  }

  /// Everybody with a role, or who had one.
  Future<List<TorrentPerson>> people(String x6) async {
    final c = x6.toUpperCase();
    final by = <String, TorrentPerson>{};
    final list = listOf(c);
    if (list != null && await File(list.path).exists()) {
      for (final p in await CollectionBookPool.instance.use(list.path, TorrentFold.people)) {
        by[p.who] = p;
      }
    }
    for (final p in log.people(c)) {
      final had = by[p.who];
      if (had == null || (p.until ?? p.since) >= (had.until ?? had.since)) by[p.who] = p;
    }
    return by.values.toList()..sort((a, b) => a.who.compareTo(b.who));
  }

  /// What happened to torrent [x6], the newest first; `waits`: not in the signed
  /// list yet.
  Future<List<Map<String, Object?>>> history(String x6, {int limit = 100}) async {
    final list = listOf(x6.toUpperCase());
    if (list == null) return const [];
    final inIt = <String>{};
    final ids = _of[x6.toUpperCase()]?.ids ?? const <String>[];
    if (ids.isNotEmpty) {
      inIt.addAll(await CollectionBookPool.instance.use(list.path, (b) => TorrentFold.among(b, ids)));
    }
    return [
      for (final p in await CollectionBookPool.instance.use(shown(list.path), (b) => TorrentFold.history(b, limit: limit)))
        {...p.toJson(), if (ids.contains(p.id) && !inIt.contains(p.id)) 'waits': true}
    ];
  }

  /// What was sent to torrent [x6] and waits for a decision, the oldest first.
  Future<List<TorrentWaiting>> waiting(String x6) async => [
        for (final s in log.waitingChanges(x6)) (said: s, change: await _open(shaOf(s.ref)))
      ];

  /// The content of the change announced as [ref], when it is here.
  Future<TorrentChange?> contentOf(String ref) => _open(shaOf(ref));
}

/// What is shown of one torrent: the signed list [path] when it was [base] bytes
/// long, with the changes [ids] put in.
class _One {
  int base = 0;
  String path = '';
  List<String> ids = const [];
  String waits = '';
  bool working = false, again = false;
  Future<void> work = Future.value();
}
