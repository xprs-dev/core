// One copy of each message in a room, whatever the copies went through.
//
// A message reaches a station many times: over each bearer, from each relay,
// replayed by each archive. They are one message by the section 5
// identifier, and a reader shows one. Two things made a room show two
// (Global, 2026-12-20):
//
//   - a copy damaged on a Bluetooth hop, with the tail of an earlier copy
//     after its real end. It was stored before the parser read the trailing
//     fields past such damage, under the identifier its damaged text gave it;
//   - a split message completed from parts of different copies, one of them
//     damaged: words the author never signed, under a new identifier.
//
// So a reader's rows are put through [xprsOneCopyEach] before anybody sees
// them: each row's identifier is worked out again from its wire with the
// parser of today, and copies of one message collapse onto the best one.
// And one author's message at one second is one message (6.6 and 7.6 key a
// post on its sender and timestamp): where a verified copy is held, a copy
// that does not verify is a damaged one and is left out.
import 'xprs_id.dart';
import 'xprs_packet.dart';

/// How much a row's signature verdict is worth when two copies compete.
int _rank(Object? sig) => switch ('$sig') {
      'verified' => 3,
      'unsigned' || '' || 'null' => 1,
      _ => 0, // forged, or a verdict this reader does not know
    };

/// [rows] with one copy of each message, in their order. A row is a map with
/// at least `wire`; `id`, `sig` (the archive's verdict) and `from` are read
/// when present. A row whose identifier changed with today's parser has it
/// replaced, so a reader that keys on `id` sees the message's own.
List<Map<String, T>> xprsOneCopyEach<T>(List<Map<String, T>> rows) {
  final parsed = <XprsPacket?>[];
  final ids = <String?>[];
  for (final r in rows) {
    final p = XprsPacket.parse('${r['wire'] ?? ''}');
    parsed.add(p);
    ids.add(p == null ? r['id'] as String? : xprsIdentifier(p));
  }
  // The best copy of each identifier, and the verified posts by (from, ts).
  final best = <String, int>{};
  final verifiedPost = <String>{};
  for (var i = 0; i < rows.length; i++) {
    final id = ids[i];
    if (id != null) {
      final b = best[id];
      if (b == null || _rank(rows[i]['sig']) > _rank(rows[b]['sig'])) best[id] = i;
    }
    final k = _postKey(parsed[i]);
    if (k != null && _rank(rows[i]['sig']) == 3) verifiedPost.add(k);
  }
  final out = <Map<String, T>>[];
  for (var i = 0; i < rows.length; i++) {
    final id = ids[i];
    if (id != null && best[id] != i) continue; // a lesser copy of the same
    final k = _postKey(parsed[i]);
    if (k != null && _rank(rows[i]['sig']) < 3 && verifiedPost.contains(k)) {
      continue; // a damaged copy of a post held verified
    }
    final r = rows[i];
    if (id != null && r['id'] != id && r['id'] is String) {
      out.add({...r, 'id': id as T});
    } else {
      out.add(r);
    }
  }
  return out;
}

/// One author's message at one second, the way 6.6 and 7.6 name a post; null
/// for anything that is not a plain whole message.
String? _postKey(XprsPacket? p) {
  if (p == null || p.type != 'message') return null;
  // A part, a correction or withdrawal, a sealed body: each has its own rule.
  for (final k in const ['n', 'edit', 'remove', 'x']) {
    if (p.has(k)) return null;
  }
  final f = p['f'];
  final ts = p['ts'];
  if (f == null || ts == null) return null;
  return '$f|$ts';
}
