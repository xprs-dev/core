/*
 * xprs_page_meta — what a web page says about itself: its title, a short
 * summary, its picture, read from the page's head. The one reader for every
 * link card this project makes: the phone's Link cards wapp asks the core for
 * it (hal_link_card), and a station answers the web chat page with it
 * (WebChatApi /api/linkcard). It replaced the C reader the wapp carried
 * (apps/sdk/wapp_page_meta.h), rule for rule; the same fixture pages hold it
 * to the same answers (test/fixtures/linkcard).
 *
 * The rules are the ones every link preview follows (Open Graph first, then
 * Twitter cards, then JSON-LD, then the plain <title> and description), in a
 * scanner over the head rather than a DOM: the head is the only part read,
 * and it is a few kilobytes. Pure: no I/O, so a test feeds it pages directly.
 * It works on BYTES, as a fetched page arrives, so a page that is not valid
 * UTF-8 is read the way the C reader read it.
 */
import 'dart:convert';
import 'dart:typed_data';

/// The longest title a card carries, in characters.
const int kPageTitleMax = 80;

/// The longest summary a card carries, in characters.
const int kPageSummaryMax = 160;

/// What a page says about itself, cleaned for a card. [image] is an absolute,
/// public http(s) address, or empty.
class XprsPageMeta {
  const XprsPageMeta(
      {required this.title,
      required this.summary,
      required this.site,
      required this.image});
  final String title;
  final String summary;
  final String site;
  final String image;

  /// The page said something a card can show.
  bool get usable => title.isNotEmpty || summary.isNotEmpty;
}

// ── Small byte helpers ─────────────────────────────────────────────────────

int _lower(int c) => (c >= 0x41 && c <= 0x5A) ? c + 32 : c;
bool _space(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C;

/// [a, a+an) equals [b] ignoring ASCII case.
bool _ieq(Uint8List s, int a, int an, String b) {
  if (an != b.length) return false;
  for (var i = 0; i < an; i++) {
    if (_lower(s[a + i]) != _lower(b.codeUnitAt(i))) return false;
  }
  return true;
}

/// The first place in [p, e) where [needle] starts, ignoring case, or -1.
int _ifind(Uint8List s, int p, int e, String needle) {
  final n = needle.length;
  for (; p + n <= e; p++) {
    var i = 0;
    while (i < n && _lower(s[p + i]) == _lower(needle.codeUnitAt(i))) {
      i++;
    }
    if (i == n) return p;
  }
  return -1;
}

int _indexOf(Uint8List s, int c, int p, int e) {
  for (; p < e; p++) {
    if (s[p] == c) return p;
  }
  return -1;
}

int _hexv(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  return -1;
}

void _utf8Put(BytesBuilder out, int cp) {
  if (cp < 0x80) {
    out.addByte(cp);
  } else if (cp < 0x800) {
    out.addByte(0xC0 | (cp >> 6));
    out.addByte(0x80 | (cp & 0x3F));
  } else if (cp < 0x10000) {
    out.addByte(0xE0 | (cp >> 12));
    out.addByte(0x80 | ((cp >> 6) & 0x3F));
    out.addByte(0x80 | (cp & 0x3F));
  } else {
    out.addByte(0xF0 | (cp >> 18));
    out.addByte(0x80 | ((cp >> 12) & 0x3F));
    out.addByte(0x80 | ((cp >> 6) & 0x3F));
    out.addByte(0x80 | (cp & 0x3F));
  }
}

const Map<String, int> _named = {
  'amp': 0x26, 'lt': 0x3C, 'gt': 0x3E, 'quot': 0x22, 'apos': 0x27,
  'nbsp': 0x20, 'hellip': 0x2026, 'mdash': 0x2014, 'ndash': 0x2013,
  'rsquo': 0x2019, 'lsquo': 0x2018, 'ldquo': 0x201C, 'rdquo': 0x201D,
  'middot': 0x00B7, 'copy': 0x00A9, 'reg': 0x00AE, 'trade': 0x2122,
  'laquo': 0x00AB, 'raquo': 0x00BB, 'eacute': 0x00E9, 'aacute': 0x00E1,
  'oacute': 0x00F3, 'uacute': 0x00FA, 'iacute': 0x00ED, 'ccedil': 0x00E7,
  'atilde': 0x00E3, 'otilde': 0x00F5, 'uuml': 0x00FC, 'ouml': 0x00F6,
  'auml': 0x00E4, 'szlig': 0x00DF,
};

/// One character entity at [p] (just after '&'), decoded into [out]. Returns
/// the bytes consumed after the '&', or 0 when it is not one we read.
int _entity(Uint8List s, int p, int e, BytesBuilder out) {
  var q = p;
  while (q < e && q - p < 12 && s[q] != 0x3B) {
    q++;
  }
  if (q >= e || s[q] != 0x3B || q == p) return 0;
  final n = q - p;
  if (s[p] == 0x23) {
    var cp = 0;
    var d = p + 1;
    final hex = d < q && (s[d] == 0x78 || s[d] == 0x58);
    if (hex) d++;
    if (d >= q) return 0;
    for (; d < q; d++) {
      final v = hex
          ? _hexv(s[d])
          : (s[d] >= 0x30 && s[d] <= 0x39 ? s[d] - 0x30 : -1);
      if (v < 0) return 0;
      cp = cp * (hex ? 16 : 10) + v;
      if (cp > 0x10FFFF) return 0;
    }
    if (cp == 0 || (cp >= 0xD800 && cp < 0xE000)) cp = 0xFFFD;
    _utf8Put(out, cp);
    return n + 1;
  }
  final cp = _named[String.fromCharCodes(s, p, q)];
  if (cp == null) return 0;
  _utf8Put(out, cp);
  return n + 1;
}

/// Length of the valid UTF-8 sequence at [p], or 0.
int _utf8Len(Uint8List s, int p, int e) {
  final c = s[p];
  final n = c < 0x80
      ? 1
      : (c >> 5) == 6
          ? 2
          : (c >> 4) == 14
              ? 3
              : (c >> 3) == 30
                  ? 4
                  : 0;
  if (n == 0 || p + n > e) return 0;
  for (var i = 1; i < n; i++) {
    if ((s[p + i] & 0xC0) != 0x80) return 0;
  }
  return n;
}

/// [s, p, e) as one clean line for a card: entities decoded, tags dropped,
/// every run of space (and every control or separator character, U+2028/2029
/// included, since they break a line on the wire) made one space, invalid
/// UTF-8 replaced, trimmed, and cut to [max] characters at a word with "…".
String _clean(Uint8List s, int p, int e, int max) {
  final dec = BytesBuilder(copy: false);
  while (p < e) {
    if (s[p] == 0x26) {
      final used = _entity(s, p + 1, e, dec);
      if (used > 0) {
        p += 1 + used;
        continue;
      }
    }
    if (s[p] == 0x3C) {
      final q = _indexOf(s, 0x3E, p, e);
      if (q >= 0) {
        p = q + 1;
        dec.addByte(0x20);
        continue;
      }
    }
    dec.addByte(s[p++]);
  }
  final d = dec.takeBytes();
  final out = <int>[];
  var chars = 0, lastSpaceAt = 0, lastSpaceChars = 0;
  var pending = false, cut = false;
  var i = 0;
  while (i < d.length) {
    var l = _utf8Len(d, i, d.length);
    var cp = 0;
    if (l == 0) {
      cp = 0xFFFD;
      l = 1;
    } else if (l == 1) {
      cp = d[i];
    } else if (l == 3 &&
        d[i] == 0xE2 &&
        d[i + 1] == 0x80 &&
        (d[i + 2] == 0xA8 || d[i + 2] == 0xA9)) {
      cp = 0x20;
    }
    final isSpace = cp == 0x20 ||
        (cp != 0 && cp < 0x20) ||
        cp == 0x7F ||
        (l == 2 && d[i] == 0xC2 && d[i + 1] == 0xA0);
    if (isSpace) {
      if (out.isNotEmpty) pending = true;
      i += l;
      continue;
    }
    if (pending) {
      if (chars + 1 > max) {
        cut = true;
        break;
      }
      lastSpaceAt = out.length;
      lastSpaceChars = chars;
      out.add(0x20);
      chars++;
      pending = false;
    }
    if (chars + 1 > max) {
      cut = true;
      break;
    }
    if (cp == 0xFFFD) {
      out.addAll(const [0xEF, 0xBF, 0xBD]);
    } else {
      out.addAll(d.sublist(i, i + l));
    }
    chars++;
    i += l;
  }
  if (cut) {
    // Back to the last word boundary when it is not far, then "…".
    if (lastSpaceAt > 0 && chars - lastSpaceChars < 20) {
      out.length = lastSpaceAt;
    } else if (chars >= max) {
      // Make room for the ellipsis: drop one character.
      var k = out.length;
      while (k > 0 && (out[k - 1] & 0xC0) == 0x80) {
        k--;
      }
      if (k > 0) k--;
      out.length = k;
    }
    while (out.isNotEmpty && ' ,.;:'.codeUnits.contains(out.last)) {
      out.removeLast();
    }
    out.addAll(const [0xE2, 0x80, 0xA6]);
  }
  return utf8.decode(out, allowMalformed: true);
}

// ── URLs ───────────────────────────────────────────────────────────────────

/// The length of the scheme://authority part of [url], or 0.
int _originLen(String url) {
  final s = url.indexOf('://');
  if (s < 0) return 0;
  var a = s + 3;
  while (a < url.length && !'/?#'.contains(url[a])) {
    a++;
  }
  return a;
}

/// The host of [url], lowercased ('' when there is none).
String xprsUrlHost(String url) {
  final s = url.indexOf('://');
  if (s < 0) return '';
  var a = s + 3;
  var end = _originLen(url);
  final at = url.lastIndexOf('@', end - 1);
  if (at >= a) a = at + 1;
  if (a < end && url[a] == '[') {
    final rb = url.indexOf(']', a);
    if (rb >= 0 && rb < end) end = rb + 1;
  } else {
    final colon = url.indexOf(':', a);
    if (colon >= 0 && colon < end) end = colon;
  }
  return a < end ? url.substring(a, end).toLowerCase() : '';
}

/// Whether [url] is http(s) to a host somebody on the internet could serve:
/// not a private, loopback or link-local address, not a name that only means
/// this machine or this network, and no user:password@ in front (the classic
/// way to make a link read as one site and go to another).
bool xprsUrlIsPublicHttp(String url) {
  int sl;
  if (url.startsWith('https://')) {
    sl = 8;
  } else if (url.startsWith('http://')) {
    sl = 7;
  } else {
    return false;
  }
  final ol = _originLen(url);
  if (ol <= sl) return false;
  if (url.substring(sl, ol).contains('@')) return false;
  for (final c in url.codeUnits) {
    if (c <= 0x20) return false;
  }
  final h = xprsUrlHost(url);
  if (h.isEmpty || h.startsWith('[') || !h.contains('.')) return false;
  if (h == 'localhost' ||
      h.endsWith('.local') ||
      h.endsWith('.localhost') ||
      h.endsWith('.internal') ||
      h.endsWith('.lan')) {
    return false;
  }
  final parts = h.split('.');
  final numeric = parts.every((p) => RegExp(r'^[0-9]+$').hasMatch(p));
  if (numeric) {
    if (parts.length != 4) return false;
    final o = parts.map(int.parse).toList();
    if (o.any((v) => v > 255)) return false;
    return !xprsAddressIsPrivate(o);
  }
  return true;
}

/// Whether the IPv4 address [o] (four octets) is one no public site serves:
/// this network, private, loopback, link-local, carrier-grade NAT, multicast
/// or reserved. A fetcher checks the RESOLVED address with it too, so a
/// public name that points at 127.0.0.1 is no way in.
bool xprsAddressIsPrivate(List<int> o) =>
    o[0] == 0 ||
    o[0] == 10 ||
    o[0] == 127 ||
    (o[0] == 169 && o[1] == 254) ||
    (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
    (o[0] == 192 && o[1] == 168) ||
    (o[0] == 100 && o[1] >= 64 && o[1] <= 127) ||
    o[0] >= 224;

/// [ref] (an href or a content URL from the page) made absolute against the
/// page's [base]. Empty when it cannot be.
String xprsUrlResolve(String base, String ref) {
  ref = ref.replaceAll(RegExp(r'^[ \t\n\r\f]+|[ \t\n\r\f]+$'), '');
  if (ref.isEmpty) return '';
  final low = ref.toLowerCase();
  if ((ref.length > 7 && low.startsWith('http://')) ||
      (ref.length > 8 && low.startsWith('https://'))) {
    return ref;
  }
  final ol = _originLen(base);
  if (ol == 0) return '';
  if (ref.length > 2 && ref.startsWith('//')) {
    return base.substring(0, base.indexOf(':') + 1) + ref;
  }
  // data:, javascript:, mailto: ... never.
  if (RegExp(r'^[A-Za-z]+:').hasMatch(ref)) return '';
  if (ref.startsWith('/')) return base.substring(0, ol) + ref;
  // Relative to the base's directory (its query and fragment dropped).
  var bl = base.length;
  final qf = base.indexOf(RegExp(r'[?#]'));
  if (qf >= 0) bl = qf;
  var dir = bl;
  while (dir > ol && base[dir - 1] != '/') {
    dir--;
  }
  return dir <= ol ? '${base.substring(0, ol)}/$ref' : base.substring(0, dir) + ref;
}

// ── The head scanner ───────────────────────────────────────────────────────

/// The value of attribute [name] in the tag body [p, e), as (start, end), or
/// null.
(int, int)? _attr(Uint8List s, int p, int e, String name) {
  while (p < e) {
    while (p < e && (_space(s[p]) || s[p] == 0x2F)) {
      p++;
    }
    final ns = p;
    while (p < e &&
        !_space(s[p]) &&
        s[p] != 0x3D &&
        s[p] != 0x3E &&
        s[p] != 0x2F) {
      p++;
    }
    final nl = p - ns;
    while (p < e && _space(s[p])) {
      p++;
    }
    var vs = p, ve = p;
    if (p < e && s[p] == 0x3D) {
      p++;
      while (p < e && _space(s[p])) {
        p++;
      }
      if (p < e && (s[p] == 0x22 || s[p] == 0x27)) {
        final q = s[p++];
        vs = p;
        while (p < e && s[p] != q) {
          p++;
        }
        ve = p;
        if (p < e) p++;
      } else {
        vs = p;
        while (p < e && !_space(s[p]) && s[p] != 0x3E) {
          p++;
        }
        ve = p;
      }
    }
    if (nl == 0) {
      if (p < e) p++;
      continue;
    }
    if (_ieq(s, ns, nl, name)) return (vs, ve);
  }
  return null;
}

/// The first string value of "key" in a JSON-LD block, raw (still escaped).
(int, int)? _ldValue(Uint8List s, int p, int e, String key) {
  final k = _ifind(s, p, e, '"$key"');
  if (k < 0) return null;
  var q = k + key.length + 2;
  while (q < e && (_space(s[q]) || s[q] == 0x3A)) {
    q++;
  }
  // An image may be a list, or an object with a url: take that string.
  if (q < e && s[q] == 0x5B) {
    q++;
    while (q < e && _space(s[q])) {
      q++;
    }
  }
  if (q < e && s[q] == 0x7B) {
    final u = _ifind(s, q, e, '"url"');
    if (u < 0) return null;
    q = u + 5;
    while (q < e && (_space(s[q]) || s[q] == 0x3A)) {
      q++;
    }
  }
  if (q >= e || s[q] != 0x22) return null;
  final st = ++q;
  while (q < e && s[q] != 0x22) {
    if (s[q] == 0x5C) q++;
    q++;
  }
  if (q >= e) return null;
  return (st, q);
}

/// Read [html] (the start of a page fetched from [base]). The answer is
/// [XprsPageMeta.usable] when the page said a title or a summary.
XprsPageMeta xprsPageMetaRead(Uint8List html, String base) {
  // Candidates, best first within each list; the first found wins.
  final slots = <String, Uint8List>{};
  void offer(String slot, int a, int b) {
    if (slots.containsKey(slot) || b <= a) return;
    slots[slot] = Uint8List.sublistView(html, a, b);
  }

  final s = html;
  final e = s.length;
  var p = 0;
  while (p < e) {
    final lt = _indexOf(s, 0x3C, p, e);
    if (lt < 0) break;
    p = lt + 1;
    if (p < e && s[p] == 0x21) {
      // A comment or a doctype.
      final end = (p + 2 < e && s[p + 1] == 0x2D && s[p + 2] == 0x2D)
          ? _ifind(s, p, e, '-->')
          : _indexOf(s, 0x3E, p, e);
      p = end >= 0 ? end + 1 : e;
      continue;
    }
    final ns = p;
    while (p < e &&
        ((s[p] >= 0x61 && s[p] <= 0x7A) ||
            (s[p] >= 0x41 && s[p] <= 0x5A) ||
            (s[p] >= 0x30 && s[p] <= 0x39))) {
      p++;
    }
    final nl = p - ns;
    // The tag body ends at the first '>' outside quotes.
    final bs = p;
    var q = 0;
    while (p < e && (q != 0 || s[p] != 0x3E)) {
      if (q != 0) {
        if (s[p] == q) q = 0;
      } else if (s[p] == 0x22 || s[p] == 0x27) {
        q = s[p];
      }
      p++;
    }
    final be = p;
    if (p < e) p++;
    if (_ieq(s, ns, nl, 'body')) break;
    if (nl == 4 && _ieq(s, ns, nl, 'meta')) {
      final k = _attr(s, bs, be, 'property') ??
          _attr(s, bs, be, 'name') ??
          _attr(s, bs, be, 'itemprop');
      final v = _attr(s, bs, be, 'content');
      if (k == null || v == null) continue;
      bool key(String w) => _ieq(s, k.$1, k.$2 - k.$1, w);
      if (key('og:title')) {
        offer('og_title', v.$1, v.$2);
      } else if (key('twitter:title')) {
        offer('tw_title', v.$1, v.$2);
      } else if (key('og:description')) {
        offer('og_desc', v.$1, v.$2);
      } else if (key('twitter:description')) {
        offer('tw_desc', v.$1, v.$2);
      } else if (key('description')) {
        offer('meta_desc', v.$1, v.$2);
      } else if (key('og:image') ||
          key('og:image:url') ||
          key('og:image:secure_url')) {
        offer('og_image', v.$1, v.$2);
      } else if (key('twitter:image') || key('twitter:image:src')) {
        offer('tw_image', v.$1, v.$2);
      } else if (key('og:site_name')) {
        offer('og_site', v.$1, v.$2);
      }
    } else if (nl == 5 && _ieq(s, ns, nl, 'title')) {
      final end = _ifind(s, p, e, '</title');
      if (end >= 0) {
        offer('tag_title', p, end);
        p = end;
      }
    } else if (nl == 4 && _ieq(s, ns, nl, 'link')) {
      final rel = _attr(s, bs, be, 'rel');
      final href = _attr(s, bs, be, 'href');
      if (rel == null || href == null || slots.containsKey('icon')) continue;
      // A bitmap icon only: an .ico or an .svg is no picture for a card.
      bool inHref(String w) => _ifind(s, href.$1, href.$2, w) >= 0;
      if (_ifind(s, rel.$1, rel.$2, 'apple-touch-icon') >= 0 ||
          (_ifind(s, rel.$1, rel.$2, 'icon') >= 0 &&
              (inHref('.png') ||
                  inHref('.jpg') ||
                  inHref('.jpeg') ||
                  inHref('.webp')))) {
        offer('icon', href.$1, href.$2);
      }
    } else if (nl == 6 && _ieq(s, ns, nl, 'script')) {
      final t = _attr(s, bs, be, 'type');
      final end = _ifind(s, p, e, '</script');
      if (end < 0) break;
      if (t != null && _ifind(s, t.$1, t.$2, 'ld+json') >= 0) {
        for (final (k, slot) in const [
          ('headline', 'ld_title'),
          ('description', 'ld_desc'),
          ('image', 'ld_image'),
        ]) {
          final v = _ldValue(s, p, end, k);
          if (v != null) offer(slot, v.$1, v.$2);
        }
      }
      p = end;
    } else if (nl == 5 && _ieq(s, ns, nl, 'style')) {
      final end = _ifind(s, p, e, '</style');
      p = end >= 0 ? end : e;
    }
  }

  // JSON-LD strings are JSON-escaped: decode before cleaning.
  for (final k in const ['ld_title', 'ld_desc', 'ld_image']) {
    final raw = slots[k];
    if (raw == null) continue;
    try {
      final v = jsonDecode('"${utf8.decode(raw, allowMalformed: true)}"');
      slots[k] = Uint8List.fromList(utf8.encode(v as String));
    } catch (_) {
      slots.remove(k);
    }
  }

  Uint8List pick(List<String> ks) {
    for (final k in ks) {
      final v = slots[k];
      if (v != null && v.isNotEmpty) return v;
    }
    return Uint8List(0);
  }

  String clean(Uint8List b, int max) => _clean(b, 0, b.length, max);

  final title = clean(pick(['og_title', 'tw_title', 'ld_title', 'tag_title']),
      kPageTitleMax);
  var summary = clean(
      pick(['og_desc', 'tw_desc', 'ld_desc', 'meta_desc']), kPageSummaryMax);
  // The same words twice are no summary.
  if (summary.isNotEmpty && summary == title) summary = '';
  var site = clean(pick(['og_site']), 40);
  if (site.isEmpty) site = xprsUrlHost(base);
  var image = '';
  final img = pick(['og_image', 'tw_image', 'ld_image', 'icon']);
  if (img.isNotEmpty) {
    image = xprsUrlResolve(base, clean(img, 2000));
    if (image.isNotEmpty && !xprsUrlIsPublicHttp(image)) image = '';
  }
  return XprsPageMeta(title: title, summary: summary, site: site, image: image);
}

/// The picture type of [b] by its first bytes ("jpg", "png", "gif", "webp"),
/// or null when it is not a picture a card can show.
String? xprsImageExt(List<int> b) {
  bool at(int i, List<int> want) {
    if (b.length < i + want.length) return false;
    for (var k = 0; k < want.length; k++) {
      if (b[i + k] != want[k]) return false;
    }
    return true;
  }

  if (at(0, const [0xFF, 0xD8, 0xFF])) return 'jpg';
  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'png';
  if (at(0, 'GIF87a'.codeUnits) || at(0, 'GIF89a'.codeUnits)) return 'gif';
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) return 'webp';
  return null;
}

// ── A post on X ────────────────────────────────────────────────────────────

final RegExp _xPost = RegExp(
    r'^https?://(?:www\.|mobile\.)?(?:x|twitter)\.com/[^/?#]+/status(?:es)?/\d+',
    caseSensitive: false);

/// Where a post on X is told by its public embed service (oEmbed), or null
/// for any other address. The post's own page says only "X" to whoever is
/// not signed in, and most links of a news group are such posts.
String? xprsEmbedAddress(String url) {
  final m = _xPost.firstMatch(url.trim());
  return m == null
      ? null
      : 'https://publish.x.com/oembed?omit_script=1&dnt=true&url='
          '${Uri.encodeQueryComponent(m[0]!)}';
}

/// What an embed answer says: who wrote the post, and its words. It names no
/// picture. Null when it is not one.
XprsPageMeta? xprsEmbedRead(Uint8List body) {
  final Object? j;
  try {
    j = jsonDecode(utf8.decode(body, allowMalformed: true));
  } catch (_) {
    return null;
  }
  if (j is! Map) return null;
  String clean(String s, int max) {
    final b = Uint8List.fromList(utf8.encode(s));
    return _clean(b, 0, b.length, max);
  }

  final author = '${j['author_name'] ?? ''}';
  final p = RegExp(r'<p[^>]*>(.*?)</p>', dotAll: true)
      .firstMatch('${j['html'] ?? ''}');
  final words = (p?[1] ?? '')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]*>'), '')
      // Where its picture is, which the card cannot show, and shortened
      // links that say nothing.
      .replaceAll(RegExp(r'(?:pic\.twitter\.com/|https?://t\.co/)\S+'), '');
  final site = '${j['provider_name'] ?? 'X'}';
  return XprsPageMeta(
      title: author.trim().isEmpty ? '' : clean('$author on $site', kPageTitleMax),
      summary: clean(words, kPageSummaryMax),
      site: site,
      image: '');
}
