/*
 * XprsPersonSpace -- the place of one person as somebody else reads it
 * (app/docs/plan-homepage.md): what they say about themselves, their updates,
 * their posts, their chat rooms and forums, and the people they name.
 *
 * It is read from their ARCHIVES (XPRS.md 12): every one they declared, in
 * their order, until one answers. The person and their devices need not be there,
 * and there is no number of archives this counts on. What this station holds
 * itself is shown at once and completed by what that archive has; with none in
 * reach it is all there is.
 *
 * The reader is somebody logged in here: a visit is made and signed as them,
 * never as this station, and what may be read is decided by who they are.
 */
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../log_service.dart';
import '../station/station_api.dart';
import '../web_chat_api.dart';
import '../web_chat_forum.dart';
import '../web_chat_rns.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_files.dart' show xprsFileSha;
import '../xprs/xprs_group_read.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart';
import 'xprs_person_archives.dart';

/// One thing said: a status, a message in a room, a comment.
class SpaceLine {
  SpaceLine(this.id, this.from, this.text, this.ts, {this.parent = ''});
  final String id, from, parent;
  String text;
  bool edited = false;

  /// Epoch seconds.
  final int ts;
}

/// A chat room or a forum of a person, and the station it is read from.
class SpaceRoom {
  const SpaceRoom(this.call, this.name, this.about, this.kind, this.canPost, this.station);
  final String call, name, about, kind, station;
  final bool canPost;
}

/// One file of a torrent: where it is in it, its reference, its bytes, and
/// what its owner says of it.
class SpaceFile {
  const SpaceFile(this.path, this.ref, this.size, this.about);
  final String path, ref, about;
  final int size;
}

/// A torrent a person shows on their page (XPRS.md 10.11): what is in it, and
/// where that was read. [kept]: from an archive that has its list, not from a
/// device that has its files.
class SpaceFiles {
  SpaceFiles(this.x6, this.name, this.files, this.from, {this.kept = false})
      : bytes = files.fold(0, (n, f) => n + f.size),
        readMs = DateTime.now().millisecondsSinceEpoch;
  final String x6, name, from;
  final bool kept;
  final int bytes, readMs;
  List<SpaceFile> files;

  /// Let go to make room: read again when it is looked at.
  bool gone = false;

  /// All that is held in this process, the oldest first, and how many files.
  static final LinkedHashSet<SpaceFiles> _all = LinkedHashSet.identity();
  static int _held = 0;
  static const int heldMax = 40000;

  void _hold() {
    if (_all.add(this)) _held += files.length;
    while (_held > heldMax && _all.length > 1) {
      _all.first._drop();
    }
  }

  void _drop() {
    if (!_all.remove(this)) return;
    _held -= files.length;
    files = const [];
    gone = true;
  }
}

class XprsPersonSpace {
  XprsPersonSpace(this.call, this.archives, {this.api});

  /// Whose place it is.
  final String call;

  /// The reader's own way to other stations.
  final XprsPersonArchives archives;
  final WebChatApi? api;

  static const Duration fresh = Duration(minutes: 1);

  /// The next archive is asked beside the first when it says nothing this long.
  static Duration nextAfter = const Duration(seconds: 3);
  static Duration patience = const Duration(seconds: 20);

  /// The archive that answered, '' when none did.
  String from = '';
  int _readMs = 0;
  Future<void>? _reading;
  final Map<String, Map<String, dynamic>> _rows = {};
  final Map<String, StationVisit> _visits = {};

  static String _base(String c) => NostrCrypto.bareCallsign(c).trim().toUpperCase();

  /// The archives this person declared, this station among them.
  List<String> get holders => archives.copies.holdersOf(call).map(_base).toList();

  /// Read now, unless it was a moment ago.
  Future<void> read({bool again = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!again && _readMs > 0 && now - _readMs < fresh.inMilliseconds) return Future.value();
    return _reading ??= _read().whenComplete(() {
      _reading = null;
      _readMs = DateTime.now().millisecondsSinceEpoch;
    });
  }

  Future<void> _read() async {
    XprsArchive.instance.flushBeforeRead();
    _take(XprsArchive.instance.query(
        from: call, types: const ['status', 'blog', 'identity'], limit: 200));
    if (holders.isEmpty) {
      await archives.copies.askWhere(call).timeout(const Duration(seconds: 8), onTimeout: () {});
    }
    // What is here already does not wait long for archives that are away; what
    // they say later is there at the next look.
    final ask = _askArchives();
    await (_rows.isEmpty ? ask : Future.any([ask, Future<void>.delayed(hereFirst)]));
  }

  static Duration hereFirst = const Duration(seconds: 5);

  Future<void> _askArchives() async {
    var bare = '';
    from = await _firstOf(holders, (v) async {
          final r = await v.history({'call': call, 'kind': 'status,blog,identity', 'limit': '200'});
          final rows = r?.json['rows'];
          if (r == null || !r.ok || rows is! List) return false;
          _take([for (final x in rows) if (x is Map<String, dynamic>) x]);
          // One that has nothing of them yet (a new device) is no answer
          // while another may have it.
          if (rows.isEmpty && bare.isEmpty) bare = v.station;
          return rows.isNotEmpty;
        }) ??
        bare;
  }

  /// The first of [stations] for which [ask] is true: one after the other, the
  /// next beside a slow one. Null when none was.
  Future<String?> _firstOf(List<String> stations, Future<bool> Function(StationVisit v) ask) async {
    // This station first, where it is one of them: it is here.
    final order = [...stations]..sort((a, b) =>
        (archives.copies.isHere(b) ? 1 : 0) - (archives.copies.isHere(a) ? 1 : 0));
    final done = Completer<String?>();
    var open = order.length;
    if (open == 0) return null;
    Future<void> one(String a) async {
      try {
        final v = await visit(a);
        if (v != null && await ask(v) && !done.isCompleted) done.complete(a);
      } catch (e) {
        LogService.instance.add('space: $a for $call: ${e.runtimeType}');
      }
      if (--open == 0 && !done.isCompleted) done.complete(null);
    }

    for (final a in order) {
      if (done.isCompleted) break;
      await Future.any([one(a), done.future, Future<void>.delayed(nextAfter)]);
    }
    return done.future.timeout(patience, onTimeout: () => null);
  }

  /// A visit to [station] as the reader; this station through its own door.
  Future<StationVisit?> visit(String station) async {
    final s = _base(station);
    final have = _visits[s];
    if (have != null) return have;
    final a = api;
    final v = archives.copies.isHere(s)
        ? a == null
            ? null
            : StationVisit(
                s,
                stationRequestCarrier((d) =>
                    webChatLinkAnswer(a, d, '${WebChatApi.terminalPeer}${archives.call}')),
                visitor: archives.visitor)
        : await archives.visit(s);
    // Not kept: a link that is lost is opened again by the next visit.
    if (v != null && archives.copies.isHere(s)) _visits[s] = v;
    return v;
  }

  /// What they signed and nothing else: a copy that lost its signature on the
  /// way, or a forged one, is not theirs.
  void _take(List<Map<String, dynamic>> rows) {
    for (final r in rows) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || _base(p['f'] ?? '') != call) continue;
      final id = '${r['id'] ?? xprsIdentifier(p)}';
      if (_rows.containsKey(id)) continue;
      // A part of a longer post is covered by the signature of the whole.
      if (!p.has('n') && !_theirs(p)) continue;
      // Their name, for wherever it is shown.
      if (p.type == 'identity' && !p.has('k')) XprsProfiles.instance.offer(call, p);
      // Read at another archive: kept here too, for whoever looks next.
      XprsPersonArchives.keep([r]);
      _rows[id] = {...r, 'id': id, 'ts': (xprsParseTs(p['ts']) ?? 0) ~/ 1000};
    }
  }

  Uint8List? _key;
  bool _theirs(XprsPacket p) {
    _key ??= XprsArchive.instance.keyResolver?.call(call);
    if (_key == null && p.type == 'identity' && p.has('k')) {
      final k = identityKeyOf(p, call).key;
      if (k != null) _key = k;
      return k != null;
    }
    final k = _key;
    return k != null && xprsVerify(p, k) == XprsSigState.verified;
  }

  List<XprsPacket> _of(String type) {
    final l = _rows.values.toList()..sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
    return [
      for (final r in l)
        if (XprsPacket.parse('${r['wire']}') case final p? when p.type == type) p
    ];
  }

  bool get empty => _rows.isEmpty;

  /// The newest thing they signed, epoch seconds; 0 for nothing.
  int get newest => _rows.values.fold(0, (n, r) => (r['ts'] as int) > n ? r['ts'] as int : n);

  static final RegExp _breaks = RegExp('[  ]');

  String _said(String key) {
    for (final p in _of('identity')) {
      if (!p.has('k') && !p.has('idtype') && p.has(key)) {
        final v = p[key]!.trim();
        return v == '-' ? '' : v;
      }
    }
    return '';
  }

  String get nick => _said('nick').replaceAll('-', ' ');
  String get about => _said('m').replaceAll(_breaks, '\n');

  // ---- updates ----

  /// What they told everybody, oldest first: corrected as they corrected it
  /// (7.8.1), without what they took back, without their answers to others.
  List<SpaceLine> get updates {
    final edits = <String, XprsPacket>{}, gone = <String>{}, out = <SpaceLine>[];
    final all = _of('status');
    for (final p in all) {
      if (p['remove'] == 'status') gone.add(p['r'] ?? '');
      if (p.has('edit')) edits.putIfAbsent(p['edit']!, () => p); // newest first
    }
    for (final p in all) {
      final id = xprsIdentifier(p);
      if (p.has('remove') || p.has('edit') || p.has('r') || p.has('root') || gone.contains(id)) continue;
      final e = edits[id];
      out.add(SpaceLine(id, call, _words(e ?? p), (xprsParseTs(p['ts']) ?? 0) ~/ 1000)
        ..edited = e != null);
    }
    return out.reversed.toList();
  }

  static String _words(XprsPacket p) =>
      [p['m'] ?? '', if (p.has('file')) 'file:${p['file']}'].where((s) => s.isNotEmpty).join(' ');

  // ---- posts ----

  List<ForumPost> get _posts {
    final gone = {
      for (final p in _of('blog'))
        if (p['remove'] == 'blog') p['r'] ?? ''
    };
    final byTitle = <String, ForumPost>{};
    for (final p in forumPosts(_rows.values.toList(), removed: gone)) {
      final t = p.title ?? '';
      if (t.isEmpty || p.packet.has('d') || p.packet.has('remove')) continue;
      final had = byTitle[t];
      if (had == null || had.ts < p.ts) byTitle[t] = p;
    }
    return byTitle.values.toList()..sort((a, b) => b.ts.compareTo(a.ts));
  }

  /// Their posts, newest first: the name, the words, when (epoch seconds).
  List<({String title, String text, int ts})> get posts => [
        for (final p in _posts)
          if (p.title != 'home' && shows('blog'))
            (title: p.title ?? '', text: (p.packet['m'] ?? '').replaceAll(_breaks, '\n'), ts: p.ts)
      ];

  // ---- the home post: its layout and its text ----

  static final RegExp _layout = RegExp(
      '^\\s*(sections|recommend|following|photos|music|documents)\\s*:([^  \n]*)',
      caseSensitive: false);

  late Map<String, List<String>> _lay;
  String _home = '';
  int _layMs = -1;
  void _readHome() {
    if (_layMs == _rows.length) return;
    _layMs = _rows.length;
    _lay = {};
    _home = _posts.where((p) => p.title == 'home').firstOrNull?.packet['m'] ?? '';
    for (Match? m; (m = _layout.firstMatch(_home)) != null;) {
      _lay[m![1]!.toLowerCase()] =
          [for (final x in m[2]!.split(RegExp(r'[,\s]+'))) if (x.isNotEmpty) x];
      _home = _home.substring(m.end);
    }
    _home = _home.replaceAll(_breaks, '\n').trim();
  }

  /// Their own page as they wrote it, Markdown.
  String get home {
    _readHome();
    return _home;
  }

  /// Whether they show [section] on their page; everything when they never said.
  bool shows(String section) {
    _readHome();
    final s = _lay['sections'];
    return s == null || s.any((x) => x.toLowerCase() == section);
  }

  List<String> _people(String key) => {
        for (final c in _lay[key] ?? const <String>[])
          if (_base(c) case final b when xprsAddressesStation(b)) b
      }.toList();

  List<String> get following {
    _readHome();
    return shows('following') ? _people('following') : const [];
  }

  List<String> get recommends {
    _readHome();
    return shows('recommends') ? _people('recommend') : const [];
  }

  // ---- files ----

  /// The kinds of files a page has, as its owner sorted them.
  static const List<String> fileKinds = ['photos', 'music', 'documents'];

  static final RegExp _x6 = RegExp(r'^X6[A-Z0-9]{2,5}$');

  /// The torrents they show as [kind], by callsign.
  List<String> torrents(String kind) {
    _readHome();
    if (!shows('files')) return const [];
    return {
      for (final c in _lay[kind] ?? const <String>[])
        if (_x6.hasMatch(c.toUpperCase())) c.toUpperCase()
    }.take(40).toList();
  }

  final Map<String, SpaceFiles> _files = {};
  final Map<String, Future<SpaceFiles?>> _listing = {};

  /// How long the list an archive kept waits for a device that has the files
  /// themselves.
  static Duration holderFirst = const Duration(seconds: 3);

  /// What is in torrent [x6]: from a device its own key names as holding it,
  /// else from an archive that keeps the list (12.9.2). Null when nobody in
  /// reach has it, or when it is not for this reader.
  Future<SpaceFiles?> files(String x6) async {
    final had = _files[x6];
    if (had != null && !had.gone &&
        DateTime.now().millisecondsSinceEpoch - had.readMs < fresh.inMilliseconds) {
      return had;
    }
    final f = await (_listing[x6] ??= _list(x6).whenComplete(() {
      _listing.remove(x6);
    }));
    if (f != null) _put(f);
    return f;
  }

  void _put(SpaceFiles f) {
    if (identical(_files[f.x6], f)) return;
    _files[f.x6]?._drop();
    _files[f.x6] = f;
    f._hold();
  }

  Future<SpaceFiles?> _list(String x6) async {
    SpaceFiles? own, copy;
    // A device that has nothing under this name for this reader: that is the
    // answer, whatever a list says that was kept before.
    var refused = false;
    final asked = () async {
      await _firstOf(await _holdersOf(x6), (v) async {
        final r = await v.history({'room': x6});
        if (r == null) return false;
        if (r.status == 404) refused = true;
        return (own ??= _listed(x6, r, v.station)) != null;
      });
    }();
    final kept = _firstOf({if (from.isNotEmpty) from, ...holders}.toList(), (v) async {
      final r = await v.history({'room': x6, 'kept': '1'});
      return r != null && (copy ??= _listed(x6, r, v.station)) != null;
    });
    await Future.any([asked, Future<void>.delayed(holderFirst)]);
    if (own != null || refused) return own;
    await Future.any([asked, kept]);
    if (own == null && copy == null) await Future.wait([asked, kept]);
    if (own != null || refused) return own;
    // The device comes after all: the next look has it.
    unawaited(asked.then((_) {
      if (own case final f?) _put(f);
    }));
    return copy;
  }

  /// The devices the key of [x6] names as holding it.
  Future<List<String>> _holdersOf(String x6) async {
    final here = archives.copies.holdersOf(x6).map(_base).toList();
    if (here.isNotEmpty) return here;
    var told = const <String>[];
    await _firstOf(holders, (v) async {
      final r = await v.call('GET', '/api/xprs/groups', {'g': x6});
      final l = r?.json['holders'];
      if (r == null || !r.ok || l is! List) return false;
      told = [for (final c in l) if (xprsAddressesStation(_base('$c'))) _base('$c')];
      return told.isNotEmpty;
    });
    return told;
  }

  static SpaceFiles? _listed(String x6, StationReply r, String station) {
    final rows = r.json['rows'];
    if (!r.ok || rows is! List) return null;
    var name = '';
    final files = <SpaceFile>[];
    for (final x in rows) {
      if (x is! Map) continue;
      final p = XprsPacket.parse('${x['wire'] ?? ''}');
      if (p == null || p.type != 'file') continue;
      final m = (p['m'] ?? '').trim(), ref = p['file'] ?? '';
      if ((p['tag'] ?? '').split(',').contains('collection')) {
        name = m;
        continue;
      }
      if (xprsFileSha(ref) == null || m.isEmpty) continue;
      if (m.split('/').any((s) => s.trim().isEmpty || s == '.' || s == '..')) continue;
      files.add(SpaceFile(m, ref, int.tryParse(p['size'] ?? '') ?? 0,
          XprsPacket.parse('${x['about'] ?? ''}')?['m'] ?? ''));
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
    return SpaceFiles(x6, name, files, station, kept: r.json['kept'] == true);
  }

  /// The bytes of [f] of [t], at most [max], checked against its hash: from a
  /// device that holds the torrent, else from one an archive names for that
  /// file. Null when none gives it.
  Future<Uint8List?> bytes(SpaceFiles t, SpaceFile f, {required int max}) async {
    final sha = xprsFileSha(f.ref);
    if (sha == null || f.size > max) return null;
    Uint8List? got;
    Future<bool> read(StationVisit v) async {
      final b = BytesBuilder();
      final st = await v.fileParts(f.ref, (part, offset, size) async {
        if (size > max || offset != b.length || offset + part.length > max) {
          throw const FormatException('larger than it said');
        }
        b.add(part);
      }).timeout(patience, onTimeout: () => 0);
      if (st != 200 || got != null) return got != null;
      final all = b.takeBytes();
      if (crypto.sha256.convert(all).toString() != sha) return false;
      got = all;
      return true;
    }

    final asked = {if (!t.kept) t.from, ...await _holdersOf(t.x6)};
    await _firstOf(asked.toList(), read);
    if (got != null) return got;
    // Who else has it: the archives know (12.9.2).
    final others = <String>{};
    await _firstOf(holders, (v) async {
      final r = await v.call(
          'GET', '/api/xprs/file/${f.ref}', const {}, null, const {'Range': 'bytes=0-0'});
      final l = r?.json['try'];
      if (l is List) others.addAll([for (final c in l) _base('$c')]);
      return others.isNotEmpty;
    });
    await _firstOf(
        others.difference(asked).where(xprsAddressesStation).take(4).toList(), read);
    return got;
  }

  // ---- rooms ----

  List<SpaceRoom>? _rooms;
  int _roomsMs = 0;
  Future<List<SpaceRoom>>? _asking;

  /// Their public chats and forums, wherever one of their archives keeps them.
  Future<List<SpaceRoom>> rooms() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_rooms != null && now - _roomsMs < fresh.inMilliseconds) return _rooms!;
    return _asking ??= _askRooms().whenComplete(() => _asking = null);
  }

  /// How long the folder waits for an archive that is slow to tell its rooms.
  static Duration roomsWait = const Duration(seconds: 8);

  /// And for the others, once one has told them. What comes later is there at
  /// the next look.
  static Duration roomsMore = const Duration(milliseconds: 700);

  Future<List<SpaceRoom>> _askRooms() async {
    await read();
    final found = <String, SpaceRoom>{for (final r in _rooms ?? const <SpaceRoom>[]) r.call: r};
    // Every one of them: a room may have reached only some yet.
    final one = Completer<void>();
    List<SpaceRoom> told() => _rooms = [
          for (final r in found.values)
            if (shows(r.kind == 'forum' ? 'forum' : 'chat')) r
        ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final all = Future.wait([
      for (final a in holders)
        () async {
          try {
            final v = await visit(a);
            final r = await v?.call('GET', '/api/rooms');
            final list = r?.json['rooms'];
            if (r == null || !r.ok || list is! List) return;
            for (final j in list) {
              if (j is! Map<String, dynamic>) continue;
              final kind = '${j['kind'] ?? 'chat'}';
              if ((kind != 'chat' && kind != 'forum') || j['visibility'] == 'private') continue;
              final people = j['people'];
              // An older station does not say whose a room is: its owner's.
              final theirs = people is List
                  ? people.map((x) => _base('$x')).contains(call)
                  : j['mirrored'] != true && a == holders.first;
              final c = _base('${j['call'] ?? ''}');
              if (!theirs || c.isEmpty) continue;
              // The nearest one is read: this station, else the first to say it.
              if (found.containsKey(c) && !archives.copies.isHere(a)) continue;
              found[c] = SpaceRoom(c, '${j['name'] ?? c}', '${j['about'] ?? ''}', kind,
                  j['posting'] != 'members' && j['state'] != 'closed', a);
            }
            told();
            if (!one.isCompleted) one.complete();
          } catch (_) {}
        }()
    ]);
    await Future.any([
      all,
      one.future.then((_) => Future<void>.delayed(roomsMore)),
      Future<void>.delayed(from.isEmpty ? roomsMore * 3 : roomsWait),
    ]);
    _roomsMs = DateTime.now().millisecondsSinceEpoch;
    return told();
  }

  /// The topics of forum [r]: what each is called, by whom, how many answers.
  Future<List<StationTopic>> topics(SpaceRoom r) async =>
      await (await visit(r.station))?.topics(r.call) ?? const [];

  /// What was said in [r], oldest first; in a forum the topic [root] and the
  /// answers to it. Null when its station does not answer.
  Future<List<SpaceLine>?> said(SpaceRoom r, {String root = '', int limit = 100}) async {
    final v = await visit(r.station);
    final a = await v?.history({
      'room': r.call,
      'kind': root.isEmpty ? 'message' : 'blog',
      if (root.isNotEmpty) 'root': root,
      'limit': '$limit',
    });
    final rows = a?.json['rows'];
    if (a == null || !a.ok || rows is! List) return null;
    final list = [for (final x in rows) if (x is Map<String, dynamic>) x];
    // Kept here too when everybody may read it. Of a room its own station shows
    // to its members only, nothing is copied: here others would see it.
    if (XprsGroupRead.instance.isPublic(r.call)) XprsPersonArchives.keep(list);
    final out = <SpaceLine>[];
    if (root.isNotEmpty) {
      for (final p in forumPosts(list)) {
        out.add(SpaceLine(p.id, p.from, (p.packet['m'] ?? '').replaceAll(_breaks, '\n'), p.ts,
            parent: p.packet['r'] ?? ''));
      }
    } else {
      final edits = <String, SpaceLine>{};
      for (final x in list) {
        final p = XprsPacket.parse('${x['wire'] ?? ''}');
        if (p == null || p.type != 'message' || p.has('remove')) continue;
        final l = SpaceLine('${x['id'] ?? xprsIdentifier(p)}', _base(p['f'] ?? ''), _words(p),
            (xprsParseTs(p['ts']) ?? 0) ~/ 1000,
            parent: p['r'] ?? '');
        if (p['edit'] case final e?) {
          final had = edits[e];
          if (had == null || had.ts < l.ts) edits[e] = l;
        } else {
          out.add(l);
        }
      }
      for (final l in out) {
        final e = edits[l.id];
        if (e == null || e.from != l.from) continue;
        l
          ..text = e.text
          ..edited = true;
      }
    }
    return out..sort((a, b) => a.ts.compareTo(b.ts));
  }

  /// [wires], signed by the reader, to [station]: taken when it is not null, and
  /// then what it answered.
  Future<StationReply?> hand(String station, List<String> wires) async {
    final v = await visit(station);
    if (v == null) return null;
    await v.session(); // it knows their key from now on
    StationReply? r;
    for (final w in wires) {
      r = await v.call('POST', '/api/xprs/send', const {},
          Uint8List.fromList(utf8.encode(jsonEncode({'wire': w}))));
      if (r == null || r.status >= 300) return r;
    }
    return r;
  }
}
