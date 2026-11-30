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
  });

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
