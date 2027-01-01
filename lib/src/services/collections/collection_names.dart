/*
 * The names a torrent accepts for its files and folders (plan-collections
 * §2e, user's rule 2026-12-09). Never wider than what Linux and macOS take,
 * and narrower on purpose:
 *
 *   both     letters of any alphabet (with their accents), digits, spaces
 *            inside the name; never empty, '.' or '..', never starting with
 *            a '.' (hidden) or a space, never ending with a space, at most
 *            255 bytes (UTF-8), no '/', ':', '\', control character, sign or
 *            emoji
 *   files    also '.', '-', '_', '(' and ')'
 *   folders  also '-' and '_'
 *
 * Two names side by side that differ only in case are one name on macOS: the
 * second is left out where a folder is read (collection_job_io.dart).
 *
 * A folder being shared leaves out what this refuses and says so; a name
 * received in somebody else's torrent is flagged where it is listed and is
 * never written to this device's disk as it is ([torrentSafeName]).
 *
 * Pure Dart: the app, the server and the web build share it.
 */

import 'dart:convert' show utf8;

final RegExp _letterOrDigit = RegExp(r'^[\p{L}\p{M}\p{Nd}]$', unicode: true);

/// Why [name] cannot be the name of a file in a torrent (or of a folder,
/// with [folder]), in a few words ("the sign \"🎉\""); null when it can.
String? torrentNameRefusal(String name, {bool folder = false}) {
  if (name.isEmpty) return 'empty name';
  if (name == '.' || name == '..') return 'not a name';
  if (name.startsWith('.')) return 'hidden file (leading dot)';
  if (name.startsWith(' ') || name.endsWith(' ')) return 'leading or trailing space';
  if (utf8.encode(name).length > 255) return 'exceeds 255 bytes';
  final signs = folder ? ' -_' : ' -_.()';
  for (final r in name.runes) {
    final c = String.fromCharCode(r);
    if (signs.contains(c) || _letterOrDigit.hasMatch(c)) continue;
    if (r < 0x20 || r == 0x7f) return 'contains a control character';
    return 'unsupported character "$c"';
  }
  return null;
}

/// [name] as this device may write it to disk: what [torrentNameRefusal]
/// refuses taken out (a run of it one space), the extension kept, 'file'
/// for a name with nothing left before it. [name] itself when it is accepted.
String torrentSafeName(String name) {
  if (torrentNameRefusal(name) == null) return name;
  final out = StringBuffer();
  for (final r in name.runes) {
    final c = String.fromCharCode(r);
    out.write(' -_.()'.contains(c) || _letterOrDigit.hasMatch(c) ? c : ' ');
  }
  var s = out.toString().replaceAll(RegExp(r' {2,}'), ' ').trim();
  while (utf8.encode(s).length > 250) {
    final r = s.runes.toList();
    s = String.fromCharCodes(r.sublist(0, r.length - 1)).trimRight();
  }
  if (s.isEmpty || s == '.' || s == '..') return 'file';
  // Nothing left before the extension (or a hidden name): 'file' takes it.
  return s.startsWith('.') ? 'file$s' : s;
}

/// Why [path] (folders and a file name, '/' between them) cannot be in a
/// torrent: the first name refused, with what is wrong with it; null when
/// every name is accepted.
String? torrentPathRefusal(String path) {
  final parts = path.split('/');
  for (var i = 0; i < parts.length; i++) {
    final why = torrentNameRefusal(parts[i], folder: i < parts.length - 1);
    if (why != null) return '"${parts[i]}": $why';
  }
  return null;
}
