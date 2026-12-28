// The archives an identity names (XPRS.md 9.12, 10.1): `archive:`, and
// `hold:`, its earlier spelling.
//
// One reader and one writer for every packet that names archives: a
// person's or a bot's `t:mailbox`, a group's `t:identity`, a collection's
// declaration.
//
//  - A reader takes `archive:` when it is there and `hold:` otherwise, for
//    good: signed packets of before stay in the archives as they were
//    written, and devices that write only `hold:` stay in use for years.
//  - A writer says BOTH keys with the same list in the same signed packet,
//    `hold:` first. A device of before reads `hold:` and skips the key it
//    does not know (XPRS.md 2, rule 8). Where both do not fit the 250 bytes,
//    `hold:` alone: it is the key everybody reads.
//
// Plain functions, no singleton: they run on worker isolates too.

import 'xprs_packet.dart';

/// The key of 2026-12-28.
const String kXprsArchiveKey = 'archive';

/// Its earlier spelling, still written beside it and read for good.
const String kXprsHoldKey = 'hold';

/// Whether [p] names archives at all, under either key.
bool xprsNamesArchives(XprsPacket p) =>
    p.has(kXprsArchiveKey) || p.has(kXprsHoldKey);

/// The list [p] names, as written: `archive:` when it has one, else `hold:`.
String xprsArchivesCsv(XprsPacket p) {
  final a = (p[kXprsArchiveKey] ?? '').trim();
  return a.isNotEmpty ? a : (p[kXprsHoldKey] ?? '');
}

/// The archives [p] names, in its order: trimmed, upper case, none empty.
List<String> xprsArchivesOf(XprsPacket p) => [
      for (final c in xprsArchivesCsv(p).split(','))
        if (c.trim().isNotEmpty) c.trim().toUpperCase()
    ];

/// The fields a writer puts in a packet to name [csv]: both keys, or
/// `hold:` alone with [both] false. Nothing for an empty list.
Map<String, String> xprsArchiveFields(String csv, {bool both = true}) {
  final v = csv.trim();
  if (v.isEmpty) return const {};
  return {kXprsHoldKey: v, if (both) kXprsArchiveKey: v};
}
