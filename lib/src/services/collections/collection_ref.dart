/*
 * A torrent's reference (plan-collections-impl §4.2): how a torrent, a
 * folder in it or a file in it is written in text, as an @mention of its X6
 * (XPRS.md 7.5.2, 10.11), which every chat draws and an XPRS app opens:
 *
 *   @X6M9Q8                              the torrent
 *   @X6M9Q8/FIELD-DAY/PHOTOS             a folder: each name as
 *                                        [torrentRefName] writes it, '/'
 *                                        between them
 *   @X6M9Q8/PHOTOS/IMG-20260614-SAT-JPG  a file by its place: the file as it
 *                                        is now, also after it changes
 *   @X6M9Q8-1F3A9C04B2E7                 one version of a file: the first 12
 *                                        hex of its SHA-256; it opens that
 *                                        content and nothing else
 *
 * That X6 is SHORT: four characters of the torrent's key, so one key in a
 * million makes the same one, and somebody who wants to can make such a key.
 * It is a name for people to read, no proof of anything. The ADDRESS of a
 * torrent (owner, 2026-12-28) is the same callsign carrying the whole key:
 * `X6` and the 58 characters that follow `npub1` in its npub.
 *
 *   X6SCGPL038WDLYJZCA5LTXTNXHHG96YV7PUCLP8UCU4ZLEFLX9RFAQFUH7A7
 *                                        the torrent of exactly this key
 *   X6SCGP...UH7A7/FIELD-DAY/PHOTOS      a folder or a file in it, as it is now
 *   X6SCGP...UH7A7-<64 hex>              one content of a file, by its whole
 *                                        SHA-256
 *
 * It stands alone, in any text, and belongs to no domain and no protocol:
 * never write it as a link of a website (owner, 2026-12-28). Its last letters
 * are check digits, so a mistyped one is no address. Only the holder of the
 * key can change what the first two lead to; nobody can change what the
 * third does.
 *
 * After the X6, '/' starts a place and '-' a version: '-' inside a place is
 * always inside a name. A mention is capitals, digits, '-' and '/', so a name
 * loses its case and every other character ("Field day", "field_day" and
 * "FIELD-DAY" all read FIELD-DAY); what a place meant is found against the
 * names really there (XprsCollectionBook.resolveRef), and the sharer checks
 * its own reference before handing it out (XprsCollectionBook.refOf).
 *
 * An invitation to a private torrent is its address and a secret:
 *   X6SCGP...UH7A7#invite=<secret>       ([torrentInvitation])
 *
 * Pure Dart: the app, the server and the web build share it.
 */
import 'package:reticulum/reticulum.dart' show NostrCrypto;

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

/// The address of the torrent with [key] (hex): `X6` and its npub without
/// the `npub1`, in capitals.
String torrentAddressOf(String key) =>
    'X6${NostrCrypto.encodeNpub(key).substring(5).toUpperCase()}';

/// The short name of the torrent with [key] (hex): `X6` and the first
/// characters of the key. Two keys can have the same.
String torrentX6Of(String key) => 'X6${NostrCrypto.deriveCallsign(key)}';

/// One parsed reference: [x6], and either the place in it ([names], each
/// as [torrentRefName] writes it; empty for the torrent itself) or one
/// version of a file ([version]: hex, capitals). [key]: the torrent's whole
/// key (hex), '' when only the X6 was given.
class TorrentRef {
  final String x6;
  final String key;
  final List<String> names;
  final String version;
  const TorrentRef(this.x6, {this.key = '', this.names = const [], this.version = ''});

  /// The torrent of [key] (hex).
  TorrentRef.ofKey(String key, {List<String> names = const [], String version = ''})
      : this(torrentX6Of(key), key: key.toLowerCase(), names: names, version: version);

  /// The address that leads here and nowhere else (above); the short one
  /// when the key is not known.
  String get address {
    if (key.isEmpty) return toString();
    final place = version.isNotEmpty
        ? '-${version.toUpperCase()}'
        : [for (final n in names) '/$n'].join();
    return '${torrentAddressOf(key)}$place';
  }

  @override
  String toString() =>
      version.isNotEmpty ? '@$x6-$version' : '@$x6${[for (final n in names) '/$n'].join()}';
}

/// The invitation to private torrent [address]: whoever opens it with
/// [secret] is let in, until its owner cancels it.
String torrentInvitation(String address, String secret) => '$address#invite=$secret';

/// The secret of an invitation in [text], '' when there is none.
String torrentInviteOf(String text) =>
    RegExp(r'#invite=([A-Za-z0-9_-]{16,64})(?![A-Za-z0-9_-])').firstMatch(text)?[1] ?? '';

/// The first torrent reference in [text]: an address, `@X6…` as written in a
/// message, or `xprs://in/x6…`, how one part of the app hands it to another
/// (any case). Null when there is none, or
/// when what follows '-' is not a version (8 to 64 hex, whole bytes).
TorrentRef? parseTorrentRef(String text) {
  // The whole one, wherever it stands: alone or in a sentence.
  final whole = RegExp(r'(?<![A-Za-z0-9])x6([02-9ac-hj-np-z]{58})(?![a-z0-9])',
          caseSensitive: false)
      .firstMatch(text);
  if (whole != null) {
    final String key;
    try {
      key = NostrCrypto.decodeNpub('npub1${whole[1]!.toLowerCase()}');
    } catch (_) {
      return null; // mistyped: its own check digits say so
    }
    final rest = RegExp(r'^[A-Za-z0-9/-]*').stringMatch(text.substring(whole.end))!;
    final r = _place(torrentX6Of(key), rest.toUpperCase());
    return r == null
        ? null
        : TorrentRef.ofKey(key, names: r.names, version: r.version);
  }
  final m = RegExp(r'(?:^|[^A-Za-z0-9_@])@(X6[A-Z0-9][A-Z0-9/-]*[A-Z0-9])|xprs://in/([xX]6[A-Za-z0-9/-]+)')
      .firstMatch(text);
  if (m == null) return null;
  var run = (m[1] ?? m[2]!).toUpperCase();
  while (run.endsWith('-') || run.endsWith('/')) {
    run = run.substring(0, run.length - 1);
  }
  final cut = run.indexOf(RegExp(r'[-/]'));
  final x6 = cut < 0 ? run : run.substring(0, cut);
  if (!RegExp(r'^X6[A-Z0-9]{2,5}$').hasMatch(x6)) return null;
  return _place(x6, cut < 0 ? '' : run.substring(cut));
}

/// What follows the torrent in a reference: [run] is '', `/NAMES` or
/// `-VERSION`, in capitals.
TorrentRef? _place(String x6, String run) {
  while (run.endsWith('-') || run.endsWith('/')) {
    run = run.substring(0, run.length - 1);
  }
  if (run.isEmpty) return TorrentRef(x6);
  final rest = run.substring(1);
  if (run[0] == '-') {
    final ok = rest.length >= 8 && rest.length <= 64 && rest.length.isEven &&
        RegExp(r'^[0-9A-F]+$').hasMatch(rest);
    return ok ? TorrentRef(x6, version: rest) : null;
  }
  if (run[0] != '/') return null;
  return TorrentRef(x6, names: [
    for (final n in rest.split('/'))
      if (n.isNotEmpty) n,
  ]);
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
