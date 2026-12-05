/*
 * xprs_card_line — the one line of words a link card adds to a message:
 * "Title — summary", the page's own line breaks made spaces, a summary the
 * title already says left out, cut to [kCardLineMax] at a word.
 *
 * The one place that line is built: the app's chat box (LinkCards.withCard)
 * and a station answering the web chat page (WebChatApi /api/linkcard,
 * `line`) both take it from here, so a card reads the same whoever wrote the
 * message. The message is then the sender's words, a blank line, this line.
 */

/// The longest a card's line may be.
const int kCardLineMax = 200;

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
  var line = build();
  while (line.length > kCardLineMax && s.isNotEmpty) {
    final cut = s.length - (line.length - kCardLineMax) - 1;
    if (cut < 20) {
      s = '';
    } else {
      final sp = s.lastIndexOf(' ', cut);
      s = '${s.substring(0, sp > 20 ? sp : cut).trimRight()}…';
    }
    line = build();
  }
  return line.length > kCardLineMax ? '' : line;
}
