/*
 * The xprs.dev link to a station, a group or a torrent, written and read in
 * one place: `https://xprs.dev/<name>` in lower case, the page that opens it
 * over Reticulum in any browser (xprs-dev.github.io 404.html, in/shell.js).
 * Links shared before 2026-12-10 say `/in/<name>`, and the portal's
 * `/in/g/<name>`: they open the same and are read the same.
 */
library;

/// Names a page of xprs.dev has, or may have, at the top level. A callsign
/// (X and a digit) is never one of them; a group named like one is linked as
/// `/in/<name>`. The same list as the site's 404.html `RESERVED`, the chat
/// wapp's `group_link()` and the portal's `groupLink()`.
const Set<String> kXprsWebLinkReserved = {
  'in', 'g', 'docs', 'tool', 'updates', 'wapps', 'spec', 'firmware', 'app',
  'apps', 'downloads', 'server', 'api', 'rns', 'lib', 'map', 'help', 'about',
  'blog', 'admin', 'circle', 'index', 'well-known',
};

final RegExp _name = RegExp(r'^[a-z0-9][a-z0-9_-]{0,15}$');

/// The link to [name]: a callsign, an X5, an open group's name (a leading
/// `#` is dropped) or an X6, under [base].
String xprsWebLink(String name, {String base = 'https://xprs.dev'}) {
  var n = name.trim();
  if (n.startsWith('#')) n = n.substring(1);
  n = n.toLowerCase();
  return kXprsWebLinkReserved.contains(n) ? '$base/in/$n' : '$base/$n';
}

/// The name an xprs.dev link points to, upper case, or null when [url] is
/// none: `https://xprs.dev/<name>`, `/in/<name>`, `/in/g/<name>`, and the
/// app's `xprs://in/<name>`. What the name is (a station, a group, a
/// torrent) is the reader's to decide.
String? xprsWebLinkName(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  var p = [for (final s in uri.pathSegments) if (s.isNotEmpty) s.toLowerCase()];
  if ((uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.toLowerCase() == 'xprs.dev') {
    if (p.length == 1) {
      return kXprsWebLinkReserved.contains(p[0]) || !_name.hasMatch(p[0])
          ? null
          : p[0].toUpperCase();
    }
    if (p.isEmpty || p.first != 'in') return null;
    p = p.sublist(1);
  } else if (!(uri.scheme == 'xprs' && uri.host.toLowerCase() == 'in')) {
    return null;
  }
  if (p.length == 2 && p.first == 'g') p = p.sublist(1);
  if (p.length != 1 || !_name.hasMatch(p[0]) || p[0] == 'index') return null;
  return p[0].toUpperCase();
}
