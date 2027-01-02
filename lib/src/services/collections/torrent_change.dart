/*
 * A change to a torrent (XPRS.md 10.11, app docs/plan-torrents-together.md §3):
 * files added, removed, moved or described, by one person, with a few words on
 * why. What a moderator does, what a contributor adds and what somebody sends
 * for approval are all this one thing.
 *
 * It names files and never holds them. Every step says what was there before it
 * (`was`), so one made for a file that is no longer as it was is not applied.
 *
 * Written as lines of JSON inside a small zx archive (torrent_changes_io.dart),
 * announced by a signed `t:file` to the `X6` with `tag:collection`: the
 * signature covers the archive through its hash.
 *
 * Pure Dart: no dart:io.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'collection_names.dart';

enum TorrentStepKind { add, remove, move, describe }

/// One step. [path] is a file, or a folder ending in '/' (remove and move).
class TorrentStep {
  const TorrentStep._(this.kind, this.path,
      {this.to = '', this.sha = '', this.size = 0, this.list = '', this.was = '', this.title, this.description, this.tags});

  const TorrentStep.add(String path,
      {required String sha, required int size, String list = '', String was = '', String? title, String? description, List<String>? tags})
      : this._(TorrentStepKind.add, path,
            sha: sha, size: size, list: list, was: was, title: title, description: description, tags: tags);
  const TorrentStep.remove(String path, {String was = ''}) : this._(TorrentStepKind.remove, path, was: was);
  const TorrentStep.move(String path, String to, {String was = ''})
      : this._(TorrentStepKind.move, path, to: to, was: was);
  const TorrentStep.describe(String path, {required String was, String? title, String? description, List<String>? tags})
      : this._(TorrentStepKind.describe, path, was: was, title: title, description: description, tags: tags);

  final TorrentStepKind kind;
  final String path, to;

  /// The file added, its piece list (hex), and the content [path] had before;
  /// '' when there was nothing, or for a folder.
  final String sha, list, was;
  final int size;
  final String? title, description;
  final List<String>? tags;

  bool get folder => path.endsWith('/');

  Map<String, Object?> toJson() => {
        'do': kind.name,
        'path': path,
        if (to.isNotEmpty) 'to': to,
        if (sha.isNotEmpty) ...{'sha': sha, 'size': size},
        if (list.isNotEmpty) 'list': list,
        if (was.isNotEmpty) 'was': was,
        'title': ?title,
        'description': ?description,
        'tags': ?tags,
      };

  static final RegExp _hash = RegExp(r'^[0-9a-f]{64}$');

  /// Null for a step that is not one: a path the torrent would refuse, no hash.
  static TorrentStep? of(Object? j) {
    if (j is! Map) return null;
    final kind = TorrentStepKind.values.where((k) => k.name == j['do']).firstOrNull;
    final path = j['path'], to = j['to'] ?? '';
    if (kind == null || path is! String || to is! String || path.isEmpty) return null;
    String hash(String k) => j[k] is String && _hash.hasMatch(j[k] as String) ? j[k] as String : '';
    String? text(String k, int most) => switch (j[k]) {
          final String s => s.length > most ? s.substring(0, most) : s,
          _ => null,
        };
    bool fits(String p) =>
        torrentPathRefusal(p.endsWith('/') ? '${p}a' : p) == null && p.split('/').length <= 40;
    final tags = j['tags'] is List
        ? [for (final t in (j['tags'] as List).take(40)) if ('$t'.trim().isNotEmpty) '$t'.trim()]
        : null;
    final s = TorrentStep._(kind, path,
        to: to,
        sha: hash('sha'),
        size: j['size'] is int ? j['size'] as int : -1,
        list: hash('list'),
        was: hash('was'),
        title: text('title', 300),
        description: text('description', 8000),
        tags: tags);
    return switch (kind) {
      TorrentStepKind.add => s.folder || s.sha.isEmpty || s.size < 0 || !fits(path) ? null : s,
      // A name from before the rules may be taken out and given a better one.
      TorrentStepKind.remove => s.folder || s.was.isNotEmpty ? s : null,
      TorrentStepKind.move =>
        s.folder == to.endsWith('/') && fits(to) && to != path && (s.folder ? !to.startsWith(path) : s.was.isNotEmpty) ? s : null,
      TorrentStepKind.describe => s.folder || s.was.isEmpty ? null : s,
    };
  }
}

/// A small picture of a file that is added, as the list keeps them.
typedef TorrentThumb = ({String shaHex, Uint8List jpg, int width, int height});

class TorrentChange {
  const TorrentChange(this.steps, {this.why = '', this.undoes = '', this.from = '', this.thumbs = const []});

  /// Bytes of pictures in one change; the files after that have none.
  static const int thumbsMax = 4 << 20;

  /// Steps in one change, and the bytes of it that are read.
  static const int stepsMax = 20000;
  static const int bytesMax = 10 << 20;

  static const String format = 'xprs-change/1';

  final List<TorrentStep> steps;
  final String why;

  /// The change this one takes back; ''.
  final String undoes;

  /// Whose files they are, when a moderator takes a part of what somebody sent.
  final String from;
  final List<TorrentThumb> thumbs;

  int _n(TorrentStepKind k) => steps.where((s) => s.kind == k).length;
  int get added => _n(TorrentStepKind.add);
  int get removed => _n(TorrentStepKind.remove);
  int get moved => _n(TorrentStepKind.move);
  int get described => _n(TorrentStepKind.describe);
  int get bytes => steps.fold(0, (n, s) => n + (s.kind == TorrentStepKind.add ? s.size : 0));

  /// The first line says what it is, then one line a step.
  String encode() {
    final b = StringBuffer(jsonEncode({
      'format': format,
      if (why.isNotEmpty) 'why': why,
      if (undoes.isNotEmpty) 'undoes': undoes,
      if (from.isNotEmpty) 'from': from,
      if (thumbs.isNotEmpty) 'thumbs': [for (final t in thumbs) [t.shaHex, t.width, t.height]],
    }));
    for (final s in steps) {
      b
        ..write('\n')
        ..write(jsonEncode(s.toJson()));
    }
    return b.toString();
  }

  /// Null when [text] is no change, or holds a step that is none: a change is
  /// taken as its maker signed it or not at all.
  /// [thumb]: the picture of the file with this hash, from beside the text.
  static TorrentChange? decode(String text, {Uint8List? Function(String sha)? thumb}) {
    final lines = const LineSplitter().convert(text);
    if (lines.isEmpty || lines.length > stepsMax + 1) return null;
    try {
      final head = jsonDecode(lines.first);
      if (head is! Map || head['format'] != format) return null;
      final steps = <TorrentStep>[];
      for (final l in lines.skip(1)) {
        final s = TorrentStep.of(jsonDecode(l));
        if (s == null) return null;
        steps.add(s);
      }
      if (steps.isEmpty) return null;
      final thumbs = <TorrentThumb>[];
      for (final t in (head['thumbs'] as List? ?? const []).take(stepsMax)) {
        final jpg = t is List && t.length == 3 ? thumb?.call('${t[0]}') : null;
        if (jpg != null) thumbs.add((shaHex: '${(t as List)[0]}', jpg: jpg, width: t[1] as int, height: t[2] as int));
      }
      final why = '${head['why'] ?? ''}'.replaceAll(RegExp(r'[\x00-\x1f]+'), ' ').trim();
      return TorrentChange(steps,
          why: why.length > 500 ? why.substring(0, 500) : why, undoes: '${head['undoes'] ?? ''}',
          from: '${head['from'] ?? ''}'.toUpperCase(),
          thumbs: thumbs);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}

/// Who may do what (the table of the plan, §2).
enum TorrentRole {
  none,

  /// Adds, and changes what they added themselves.
  contributor,
  moderator,
  owner;

  bool get adds => index >= contributor.index;
  bool get decides => index >= moderator.index;
}

/// A change somebody made, as it is put into a list.
class TorrentChangeBy {
  const TorrentChangeBy(this.change, {required this.id, required this.who, required this.ts, required this.role, this.by = ''});
  final TorrentChange change;

  /// The identifier of its announcement; its maker; when they made it (ms).
  final String id, who;
  final int ts;
  final TorrentRole role;

  /// Who accepted it, when its maker had no role; ''.
  final String by;
}

/// What a change did to a list, as its history tells it.
class TorrentPast {
  const TorrentPast(
      {required this.id, required this.who, required this.ts, this.by = '', this.why = '', this.undoes = '',
      this.added = 0, this.updated = 0, this.removed = 0, this.moved = 0, this.described = 0, this.bytes = 0,
      this.folder = false,
      this.skipped = 0, this.some = const [], this.canUndo = false});

  /// [who]: '' the owner, whose callsign a torrent does not publish by itself.
  final String id, who, by, why, undoes;

  /// [updated] of the [added] replaced the content of a file that was there.
  final int ts, added, updated, removed, moved, described, bytes;

  /// Found in the folder of the owner (TorrentFold.noteFolder).
  final bool folder;

  /// Steps that were not applied, the first few with why.
  final int skipped;
  final List<String> some;
  final bool canUndo;

  Map<String, Object?> toJson() => {
        'id': id, 'who': who, 'ts': ts,
        if (by.isNotEmpty) 'by': by,
        if (why.isNotEmpty) 'why': why,
        if (undoes.isNotEmpty) 'undoes': undoes,
        if (folder) 'folder': true,
        if (added > 0) 'added': added,
        if (updated > 0) 'updated': updated,
        if (removed > 0) 'removed': removed,
        if (moved > 0) 'moved': moved,
        if (described > 0) 'described': described,
        if (bytes > 0) 'bytes': bytes,
        if (skipped > 0) ...{'skipped': skipped, 'some': some},
        if (canUndo) 'undo': true,
      };
}
