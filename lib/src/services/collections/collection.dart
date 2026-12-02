/*
 * A collection (docs/plan-collections.md): a curated tree of files that
 * changes over time, kept in one sealed zx archive. Its versions are the
 * archive's generations, its admin and maintainers the Seal's, its
 * metadata the archive's zx_meta table. These are the plain values the
 * library hands out; collection_book_io.dart reads and writes them.
 *
 * Pure Dart, no dart:io: the web build may show them.
 */

/// One file of a collection, as of one version.
class CollectionEntry {
  const CollectionEntry({
    required this.path,
    required this.shaHex,
    required this.size,
    required this.sinceGeneration,
    this.title,
    this.description,
    this.tags = const [],
    this.byRef = false,
  });

  /// Listed by reference: the catalog names it (path, size, hash) and the
  /// bytes stay where they are on the owner's device, served from there
  /// (plan-collections §2c). False: its bytes are inside the archive.
  final bool byRef;

  /// Its path inside the collection (`Music/Jazz/take5.flac`).
  final String path;

  /// Lowercase hex SHA-256: the file's identity on every lane (`file:`).
  final String shaHex;
  final int size;

  /// The version that last wrote this content.
  final int sinceGeneration;

  final String? title;
  final String? description;
  final List<String> tags;

  /// The extension after the last dot of the name, lowercase, or ''.
  String get ext {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
  }
}

/// What happened to one path in one version.
enum CollectionChangeKind { added, changed, deleted }

/// One change of a path, for a follower asking "what changed under this
/// folder since that version".
class CollectionChange {
  const CollectionChange({
    required this.path,
    required this.generation,
    required this.kind,
    required this.time,
    this.shaHex,
    this.size,
  });

  final String path;
  final int generation;
  final CollectionChangeKind kind;
  final DateTime time;

  /// The content after the change (before it, for a deletion).
  final String? shaHex;
  final int? size;
}

/// What a file is described as (Arca's manifest fields, zx_meta).
class CollectionMeta {
  const CollectionMeta({this.title, this.description, this.tags = const [], this.mime});
  final String? title;
  final String? description;
  final List<String> tags;
  final String? mime;
}

/// The path (and its sub-paths) [prefix] names: '' is everything, a
/// folder ends with '/'.
bool collectionPathUnder(String path, String prefix) =>
    prefix.isEmpty || path == prefix || path.startsWith(prefix.endsWith('/') ? prefix : '$prefix/');

/// The extensions a file beside another can be a companion of it with only
/// its stem in common (`Talk.jpg` the cover of `Talk.webm`): subtitles,
/// pictures, notes. Anything else must start with the main file's whole
/// name (`Song.mp3.en.srt` beside `Song.mp3` and `Song.flac`).
const Set<String> collectionCompanionExts = {
  'srt', 'vtt', 'ass', 'ssa', 'sub', 'lrc', //
  'jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', //
  'nfo', 'txt', 'md', 'pdf',
};

/// The companions of the file at [mainPath] among [candidates], paths in
/// the same folder that start with its stem (Arca's sidecars,
/// `<base>.<lang>.srt`, plus covers and stills): what a question about the
/// file is answered with beside it. Arca's own manifest (`.arca.json`) is
/// not one; its fields are the file's metadata already.
List<String> collectionCompanionsOf(String mainPath, Iterable<String> candidates) {
  final slash = mainPath.lastIndexOf('/');
  final dir = mainPath.substring(0, slash + 1);
  final name = mainPath.substring(slash + 1);
  final dot = name.lastIndexOf('.');
  final stem = dot <= 0 ? name : name.substring(0, dot);
  final out = <String>[];
  for (final c in candidates) {
    if (c == mainPath || !c.startsWith(dir)) continue;
    final n = c.substring(dir.length);
    if (n.contains('/') || n.endsWith('.arca.json')) continue;
    if (n.startsWith('$name.')) {
      out.add(c);
      continue;
    }
    if (!n.startsWith('$stem.')) continue;
    final d = n.lastIndexOf('.');
    if (collectionCompanionExts.contains(n.substring(d + 1).toLowerCase())) out.add(c);
  }
  return out;
}
