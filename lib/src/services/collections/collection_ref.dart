/*
 * A torrent's reference (plan-collections-impl §4.2): how a torrent, a
 * folder in it or a file in it is written in text, as an @mention of its X6
 * (XPRS.md 7.5.2, 10.11), which every chat draws and an XPRS app opens:
 *
 *   @X6M9Q8                     the torrent
 *   @X6M9Q8-PHOTOS-SATURDAY     a folder: each name as [torrentRefName]
 *                               writes it, '-' between them
 *   @X6M9Q8/FIELD-DAY/PHOTOS    the same, strict: '/' between folders, so
 *                               '-' is always inside a name. Written when
 *                               the '-' form would lead somewhere else.
 *   @X6M9Q8-1F3A9C04B2E7        a file: the first 12 hex of its SHA-256
 *
 * A mention is capitals, digits, '-' and '/', so a name loses its case and
 * every other character: "Field day", "field-day" and "FIELD_DAY" are all
 * FIELD-DAY. What a reference meant is therefore found by the best match
 * against the folders that are really there (XprsCollectionBook.resolveRef),
 * and the sharer checks its own reference before handing it out
 * (XprsCollectionBook.refOf). No website address is part of it: a domain is
 * one way in, and it changes.
 *
 * Pure Dart: the app, the server and the web build share it.
 */

/// [name] as a reference writes it: letters (accents taken off) and digits
/// in capitals, any other run of characters (space, '-', '_', '.') one '-',
/// none at either end. '' when nothing is left.
String torrentRefName(String name) {
  final out = StringBuffer();
  var gap = false;
  for (final r in name.runes) {
    final c = _plain(r);
    final up = c >= 0x61 && c <= 0x7a ? c - 32 : c;
    final keep = (up >= 0x41 && up <= 0x5a) || (up >= 0x30 && up <= 0x39);
    if (!keep) {
      gap = true;
      continue;
    }
    if (gap && out.isNotEmpty) out.write('-');
    gap = false;
    out.writeCharCode(up);
  }
  return out.toString();
}

/// One parsed reference: [x6], and what follows it ([rest], without the
/// leading '-' or '/'); [strict] when the folders are separated by '/'.
class TorrentRef {
  final String x6;
  final String rest;
  final bool strict;
  const TorrentRef(this.x6, this.rest, {this.strict = false});

  /// Whether [rest] can be a file's hash (8 to 64 hex, whole bytes).
  bool get mayBeFile =>
      !strict && rest.length >= 8 && rest.length <= 64 && rest.length.isEven &&
      RegExp(r'^[0-9A-F]+$').hasMatch(rest);

  @override
  String toString() => '@$x6${rest.isEmpty ? '' : (strict ? '/' : '-')}$rest';
}

/// The first torrent reference in [text]: `@X6…` as written in a message,
/// or the app's link `xprs://in/x6…` (any case). Null when there is none.
TorrentRef? parseTorrentRef(String text) {
  final m = RegExp(r'(?:^|[^A-Za-z0-9_@])@(X6[A-Z0-9][A-Z0-9/-]*[A-Z0-9])|/in/([xX]6[A-Za-z0-9/-]+)')
      .firstMatch(text);
  if (m == null) return null;
  var run = (m[1] ?? m[2]!).toUpperCase();
  while (run.endsWith('-') || run.endsWith('/')) {
    run = run.substring(0, run.length - 1);
  }
  final cut = run.indexOf(RegExp(r'[-/]'));
  final x6 = cut < 0 ? run : run.substring(0, cut);
  if (!RegExp(r'^X6[A-Z0-9]{2,5}$').hasMatch(x6)) return null;
  if (cut < 0) return TorrentRef(x6, '');
  return TorrentRef(x6, run.substring(cut + 1), strict: run[cut] == '/');
}

/// Latin letters with a mark, as the letter (é -> e, Ç -> C, ß -> s); any
/// other character as it is.
int _plain(int r) {
  if (r < 0xc0) return r;
  if (r <= 0x17f) {
    // From each letter's decomposition (é = e + ´), the rest by hand
    // (ø, ß, ł, œ...); a sign that is not a letter (× ÷) is a gap.
    const latin1 = 'AAAAAAACEEEEIIIIDNOOOOO OUUUUYTsaaaaaaaceeeeiiiidnooooo ouuuuyty'; // C0-FF
    if (r <= 0xff) return latin1.codeUnitAt(r - 0xc0);
    const extA = 'AaAaAaCcCcCcCcDdDdEeEeEeEeEeGgGgGgGgHhHhIiIiIiIiIiIiJjKkkLlLlLlLlLlNnNnNnnNnOoOoOoOoRrRrRrSsSsSsSsTtTtTtUuUuUuUuUuUuWwYyYZzZzZzs'; // 100-17F
    return extA.codeUnitAt(r - 0x100);
  }
  return r;
}
