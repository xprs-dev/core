/*
 * The words torrents and files are found by, the same on the side that keeps
 * them and on the side that asks.
 */
library;

import 'collection_ref.dart';

/// The words of [text]: letters and digits, small, Latin letters without
/// their marks; other scripts as they are written.
List<String> torrentWords(String text) => [
      for (final m in RegExp(r'[\p{L}\p{N}]+', unicode: true).allMatches(text))
        if (torrentRefName(m[0]!) case final latin)
          latin.isEmpty ? m[0]!.toLowerCase() : latin.toLowerCase(),
    ];
