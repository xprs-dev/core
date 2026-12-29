/*
 * TorrentWindow -- the torrents as somebody logged in to a station sees them
 * (ssh, app/docs/plan-torrents-terminal.md 3): they are searched and looked
 * into, and nothing else. A station downloads nothing for a visitor, keeps
 * nothing of theirs and shares nothing of theirs; what does that is the program
 * on their own computer, and each answer that is a no says what to type there.
 *
 * It answers the same questions of the same wapp as the desk of a person's own
 * computer (hal_collections_io.dart, TorrentDesk). One for each visitor: the
 * answers of one are never read by another. What is shown is what any browser
 * gets from the page of the station: public torrents it holds or whose list it
 * keeps.
 */
import 'dart:async';

import '../xprs/xprs_archive.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_packet.dart';
import 'collection_pool_io.dart';
import 'collection_ref.dart';
import 'collection_shelf_io.dart';

class TorrentWindow {
  TorrentWindow(this.ready, {
    Future<Map<String, Object?>> Function(String words)? find,
    Future<Map<String, Object?>?> Function(String x6, String path)? level,
    String? Function(String x6)? keyOf,
  })  : _find = find ?? XprsCollectionShelf.instance.lookFor,
        _level = level ?? _levelHere,
        _keyOf = keyOf ?? _keyHere;

  /// The answer to the question `req` is there: the host tells the wapp
  /// (`core.collections`, `{"ready":req}`), which then reads it.
  final void Function(String req) ready;

  final Future<Map<String, Object?>> Function(String words) _find;

  /// The folder [path] of a torrent as this station lists it; null: it does not.
  final Future<Map<String, Object?>?> Function(String x6, String path) _level;

  /// The key of a torrent, hex; null: not known here.
  final String? Function(String x6) _keyOf;

  /// Answers nobody read yet, the oldest forgotten.
  final Map<String, Map<String, Object?>> _answers = {};
  static const int answersMost = 16;

  static const String elsewhere =
      'This works on your own computer. Type xprs torrents there';

  /// A question of the wapp, as [halCollectionsRequest] answers it.
  ({int code, Object? value}) request(Map<String, dynamic> q) {
    String s(String k) => (q[k] ?? '').toString();
    final req = s('req'), id = s('id').toUpperCase(), path = s('path');
    ({int code, Object? value}) later(Future<Map<String, Object?>> Function() work) {
      unawaited(() async {
        Map<String, Object?> a;
        try {
          a = await work();
        } on StateError catch (e) {
          a = {'error': e.message};
        } catch (_) {
          a = {'error': 'this station cannot answer now'};
        }
        _answers[req] = a;
        while (_answers.length > answersMost) {
          _answers.remove(_answers.keys.first);
        }
        ready(req);
      }());
      return (code: 0, value: null);
    }

    switch (s('op')) {
      case 'caps':
        return (code: 0, value: const {'write': false});
      case 'result':
        final a = _answers.remove(req);
        return a == null ? (code: -3, value: null) : (code: 0, value: a);
      // Nothing is on its way here, so nothing can be stopped.
      case 'rows' || 'list':
        return (code: 0, value: const []);
      case 'hold':
        return (code: 0, value: const {'files': 0});
      case 'find':
        return later(() => _find(s('q')));
      case 'look':
        return later(() => _look(s('ref')));
      case 'level':
        return later(() async => await _level(id, path) ?? (throw StateError(_unknown(id))));
      case 'reference':
        return later(() async => {'address': _address(id, path)});
      // Asked before a download. There is no folder here to choose.
      case 'place' when s('to').isEmpty:
        return later(() async => const {'folder': '-', 'suggested': '-'});
      case 'fetch':
        return later(() async => throw StateError(
            'A station downloads nothing for you. This does it on your own computer:\nxprs get ${_address(id, path)}\n'));
    }
    return later(() async => throw StateError(elsewhere));
  }

  static String _notHere(String address) =>
      'The list of this torrent is not kept here. On your own computer xprs files '
      'shows it and xprs get loads it, each with this address:\n$address\n';

  String _unknown(String x6) {
    final a = _keyOf(x6) == null ? x6 : _address(x6, '');
    return _notHere(a);
  }

  String _address(String x6, String path) {
    final key = _keyOf(x6);
    if (key == null) throw StateError('this station does not know $x6');
    return TorrentRef.ofKey(key, names: [
      for (final n in path.split('/'))
        if (n.isNotEmpty) torrentRefName(n),
    ]).address;
  }

  /// Where an address leads: `{id, path, name}`.
  Future<Map<String, Object?>> _look(String text) async {
    final t = text.trim();
    final r = parseTorrentRef(t) ??
        parseTorrentRef('@${t.replaceFirst(RegExp(r'^@'), '').toUpperCase()}');
    if (r == null) throw StateError('$text is not the address of a torrent');
    // Two torrents may have the same short name: the one asked for, or none.
    if (r.key.isNotEmpty && _keyOf(r.x6) != r.key) {
      throw StateError(_notHere(t));
    }
    var level = await _level(r.x6, '');
    if (level == null) throw StateError(_unknown(r.x6));
    final name = '${level['name'] ?? ''}';
    var path = '';
    for (final n in r.names) {
      final next = [
        for (final f in level!['folders'] as List? ?? const [])
          if (f is Map && torrentRefName('${f['name']}') == n) '${f['name']}',
      ].firstOrNull;
      if (next == null) break; // a file, or what is not there: its folder
      path = path.isEmpty ? next : '$path/$next';
      level = await _level(r.x6, path) ?? const {};
    }
    return {'id': r.x6, 'path': path, 'name': name.isEmpty ? r.x6 : name};
  }

  static String? _keyHere(String x6) => XprsArchive.instance.keyResolver
      ?.call(x6)
      ?.map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();

  static Future<Map<String, Object?>?> _levelHere(String x6, String path) async {
    final h = XprsHistoryServer.instance;
    final kept = (await h.keptCollection?.call(x6))?.lines;
    if (kept != null) return torrentLevelOf(kept, path);
    // Held here: only what a stranger is answered about, so never a private one.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (await h.collectionHistory?.call(x6, '', now) == null) return null;
    final shelf = XprsCollectionShelf.instance, at = shelf.pathOf(x6);
    if (at == null) return null;
    return {
      ...await CollectionBookPool.instance
          .use(at, (b) => b.level(path, max: XprsCollectionShelf.pageMax)),
      'name': shelf.nameOf(x6),
    };
  }
}

/// The folder [path] of a torrent out of the [lines] an archive gives for it
/// (`t:file`, the way in `m:`), with the name it goes by.
Map<String, Object?> torrentLevelOf(List<XprsPacket> lines, String path,
    {int max = XprsCollectionShelf.pageMax}) {
  var name = '';
  final all = <({String path, int size, String ref, String? title})>[];
  for (final p in lines) {
    if (p.type == 'identity') {
      name = p['nick'] ?? name;
    } else if (p.type == 'file' && (p['m'] ?? '').isNotEmpty) {
      if ((p['tag'] ?? '').split(',').contains('collection')) {
        name = p['m']!; // the list itself, named like the torrent
        continue;
      }
      all.add((path: p['m']!, size: int.tryParse(p['size'] ?? '') ?? 0, ref: p['file'] ?? '', title: null));
    }
  }
  return {...collectionLevel(all, path, max: max), 'name': name};
}
