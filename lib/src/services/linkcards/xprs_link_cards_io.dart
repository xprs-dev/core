/*
 * xprs_link_cards_io — make a link card: the page's title, a short summary,
 * its site and a small picture, for a link somebody is about to share.
 *
 * The ONE maker, for every station that has the internet: the phone's Link
 * cards wapp asks it through hal_link_card, and the server edition answers
 * the web chat page with it (WebChatApi GET /api/linkcard). The card is made
 * once, by the sender's station, and travels inside the message (the words,
 * then a blank line, then the card's line; the picture as the message's one
 * small file, XPRS.md 7.7.7), so no reader's device ever contacts the site.
 *
 *   1. The page, at most its first 1 MB (the head is at the start; a Range
 *      asks for no more and the read stops there anyway).
 *   2. Its head read by xprsPageMetaRead.
 *   3. Its picture, at most 1 MB, put in the media archive and shrunk to the
 *      small preview that travels (MediaPreviews); the full download is
 *      dropped.
 *
 * Never a private address: the address is checked as written, every address
 * its name resolves to is checked, and every redirect is followed by hand and
 * checked the same way, so a public name that points inside the network, or
 * a page that redirects there, is not fetched.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../media/media_preview.dart';
import 'package:reticulum/reticulum.dart' show MediaRef;
import 'xprs_card_line.dart';
import 'xprs_page_meta.dart';

/// A card for one link. [file] is the picture's `file:` token, or null.
class XprsLinkCard {
  const XprsLinkCard(
      {required this.url,
      required this.title,
      required this.summary,
      required this.site,
      this.file});
  final String url, title, summary, site;
  final String? file;

  /// What the `link.card` functionality answers (wapp-interfaces.md 5),
  /// with `line`: the words the card adds to a message (xprsCardLine).
  Map<String, dynamic> toJson() => {
        'url': url,
        'title': title,
        'summary': summary,
        'site': site,
        'line': xprsCardLine(title, summary),
        if (file != null) 'file': file,
      };
}

/// Why no card: the reason words of the `link.card` functionality.
class XprsLinkCardRefusal implements Exception {
  const XprsLinkCardRefusal(this.why);

  /// `refused: …`, `unreachable: …`, `nothing: …` or `busy: …`.
  final String why;
  @override
  String toString() => why;
}

class XprsLinkCards {
  XprsLinkCards._();
  static final XprsLinkCards instance = XprsLinkCards._();

  static const int pageMax = 1024 * 1024; // YouTube names its title ~850 kB in
  static const int imageMax = 1024 * 1024;
  static const int busyMax = 4;
  static const Duration timeout = Duration(seconds: 10);

  /// Generic on purpose: the request says no more about the sender than any
  /// browser does.
  static const String _ua = 'Mozilla/5.0 (compatible; link preview)';

  int _running = 0;

  /// Tests only: let 127.0.0.1 through, so a local server can play the web.
  /// Every other private address stays refused.
  static bool allowLoopbackForTests = false;

  static bool _publicHttp(String url) =>
      xprsUrlIsPublicHttp(url) ||
      (allowLoopbackForTests && xprsUrlHost(url) == '127.0.0.1');

  /// The card for [url]. Throws [XprsLinkCardRefusal] with the reason.
  Future<XprsLinkCard> make(String url) async {
    url = url.trim();
    if (url.isEmpty || url.length > 2000 || !_publicHttp(url)) {
      throw const XprsLinkCardRefusal('refused: not a public http(s) address');
    }
    if (_running >= busyMax) {
      throw const XprsLinkCardRefusal('busy: too many cards being made');
    }
    _running++;
    try {
      // X shows a post to a signed-in browser only and says nothing in the
      // page; its public embed service says who wrote it and what.
      final embed = xprsEmbedAddress(url);
      if (embed != null) {
        final said = await _get(embed, pageMax, 'application/json');
        final meta = said == null ? null : xprsEmbedRead(said.body);
        if (meta == null || !meta.usable) {
          throw const XprsLinkCardRefusal(
              'nothing: the site says nothing about this post');
        }
        return XprsLinkCard(
            url: url, title: meta.title, summary: meta.summary, site: meta.site);
      }
      final page = await _get(url, pageMax,
          'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5');
      if (page == null) {
        throw const XprsLinkCardRefusal('unreachable: the page did not answer');
      }
      final meta = xprsPageMetaRead(page.body, page.url);
      if (!meta.usable) {
        throw const XprsLinkCardRefusal(
            'nothing: the page says nothing about itself');
      }
      String? file;
      if (meta.image.isNotEmpty) file = await _picture(meta.image);
      return XprsLinkCard(
          url: url,
          title: meta.title,
          summary: meta.summary,
          site: meta.site,
          file: file);
    } finally {
      _running--;
    }
  }

  /// The picture at [url], put in the archive as the small preview that
  /// travels, or null (none, not a picture, too big, no archive).
  Future<String?> _picture(String url) async {
    final img = await _get(
        url, imageMax, 'image/jpeg,image/png,image/webp,image/gif;q=0.9');
    if (img == null) return null;
    final ext = xprsImageExt(img.body);
    // A body as long as the cap was cut there: a broken picture, so none.
    if (ext == null || img.body.length >= imageMax) return null;
    final archive = MediaPreviews.instance.archive?.call();
    if (archive == null) return null;
    final token = await archive.putBytesAsync(img.body, ext);
    final ref = MediaRef.parse(token);
    if (ref == null) return null;
    // The small preview travels; the full download is dropped. A picture
    // small already travels as it is.
    final preview = await MediaPreviews.instance.ensureFor(token);
    if (preview != null) {
      archive.delete(ref.sha256);
      return preview;
    }
    final size = archive.getMeta(ref.sha256)?.size ?? 0;
    if (size > 0 && size <= kPreviewMaxBytes) return token;
    archive.delete(ref.sha256);
    return null;
  }

  /// GET [url] (following up to five redirects, each one checked), at most
  /// [max] bytes of a 2xx body, or null.
  Future<({Uint8List body, String url})?> _get(
      String url, int max, String accept) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = _ua;
    try {
      var at = url;
      for (var hop = 0; hop < 6; hop++) {
        if (!_publicHttp(at)) return null;
        final uri = Uri.tryParse(at);
        if (uri == null || !await _resolvesPublic(uri.host)) return null;
        final req = await client.getUrl(uri).timeout(timeout);
        req.followRedirects = false;
        req.headers.set(HttpHeaders.acceptHeader, accept);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${max - 1}');
        final res = await req.close().timeout(timeout);
        if (res.isRedirect) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>().catchError((_) {});
          if (loc == null) return null;
          at = uri.resolve(loc).toString();
          continue;
        }
        if (res.statusCode < 200 || res.statusCode > 299) {
          await res.drain<void>().catchError((_) {});
          return null;
        }
        final b = BytesBuilder(copy: false);
        await for (final chunk in res.timeout(timeout)) {
          final room = max - b.length;
          if (room <= 0) break;
          b.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
          if (b.length >= max) break;
        }
        return (body: b.takeBytes(), url: at);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Every address [host] resolves to is one the internet serves.
  static Future<bool> _resolvesPublic(String host) async {
    try {
      final addrs = await InternetAddress.lookup(host).timeout(timeout);
      if (addrs.isEmpty) return false;
      for (final a in addrs) {
        if (allowLoopbackForTests && a.address == '127.0.0.1') continue;
        if (a.isLoopback || a.isLinkLocal || a.isMulticast) return false;
        if (a.type == InternetAddressType.IPv4) {
          if (xprsAddressIsPrivate(a.rawAddress)) return false;
        } else {
          final r = a.rawAddress;
          // Unique local (fc00::/7) and the IPv4-mapped range (::ffff:0:0/96).
          if ((r[0] & 0xFE) == 0xFC) return false;
          final mapped = r.take(10).every((x) => x == 0) && r[10] == 0xFF && r[11] == 0xFF;
          if (mapped && xprsAddressIsPrivate(r.sublist(12))) return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// [XprsLinkCards.make] as the `link.card` answer: `{ok:true, ...card}` or
/// `{ok:false, error}`. What a host plugs into WebChatApi.linkCard and what
/// the app's hal_link_card hands the Link cards wapp.
Future<Map<String, dynamic>> xprsLinkCardJson(String url) async {
  try {
    final c = await XprsLinkCards.instance.make(url);
    return {'ok': true, ...c.toJson()};
  } on XprsLinkCardRefusal catch (r) {
    return {'ok': false, 'error': r.why};
  } catch (e) {
    return {'ok': false, 'error': 'unreachable: $e'};
  }
}
