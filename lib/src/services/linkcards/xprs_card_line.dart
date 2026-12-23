/*
 * xprs_card_line — the one line of words a link card adds to a message:
 * "> Title — summary", the page's own line breaks made spaces, a summary the
 * title already says left out, cut to [kCardLineMax] at a word. It is a
 * Markdown quote (2026-12-13), so every reader draws the page's words apart
 * from the sender's own; a reader without Markdown still shows "> ".
 *
 * The one place that line is built: the app's chat box (LinkCards.withCard)
 * and a station answering the web chat page (WebChatApi /api/linkcard,
 * `line`) both take it from here, so a card reads the same whoever wrote the
 * message. The message is then the sender's words, a blank line, this line.
 */

/// The longest a card's line may be, its quote mark included.
const int kCardLineMax = 200;

/// What starts the line: a Markdown quote.
const String kCardQuote = '> ';

/// The card's line for [title] and [summary], or '' when there is nothing to
/// say or it cannot be made to fit.
String xprsCardLine(String title, String summary) {
  String plain(String s) =>
      s.replaceAll(RegExp(r'[  \r\n\t]+'), ' ').trim();
  final t = plain(title);
  var s = plain(summary);
  // Many pages put the start of their summary in the title already
  // ("GitHub - owner/repo: Flutter makes it easy…"): said once is enough.
  final head = s.length > 40 ? s.substring(0, 40) : s;
  if (head.isNotEmpty &&
      t.toLowerCase().contains(head.toLowerCase().replaceAll('…', ''))) {
    s = '';
  }
  String build() => [if (t.isNotEmpty) t, if (s.isNotEmpty) s].join(' — ');
  const max = kCardLineMax - kCardQuote.length;
  var line = build();
  if (line.isEmpty) return '';
  while (line.length > max && s.isNotEmpty) {
    final cut = s.length - (line.length - max) - 1;
    if (cut < 20) {
      s = '';
    } else {
      final sp = s.lastIndexOf(' ', cut);
      s = '${s.substring(0, sp > 20 ? sp : cut).trimRight()}…';
    }
    line = build();
  }
  return line.length > max ? '' : '$kCardQuote$line';
}

/// The longest message that takes a card; past this the words go alone.
const int kCardMessageMax = 880;

final RegExp _url = RegExp(r"""https?://[^\s<>"'`]+""", caseSensitive: false);

/// The first web address in [text], without the punctuation a sentence puts
/// after it. Null when there is none.
String? xprsFirstUrl(String text) {
  final m = _url.firstMatch(text);
  if (m == null) return null;
  var u = m[0]!;
  while (u.isNotEmpty && '.,;:!?)]}'.contains(u[u.length - 1])) {
    // A closing bracket the address itself opened stays.
    final last = u[u.length - 1];
    if (last == ')' && '('.allMatches(u).length >= ')'.allMatches(u).length) {
      break;
    }
    u = u.substring(0, u.length - 1);
  }
  return u.length > 10 ? u : null;
}

/// [text] with a card's [line] after it, one blank line between, written as
/// line breaks travel (XPRS.md 4.11); [text] alone when it would not fit.
String xprsWithCard(String text, String line) {
  if (line.isEmpty || line.length > kCardLineMax) return text;
  final out = '$text\u2028\u2028$line';
  return out.length > kCardMessageMax ? text : out;
}
