/// How much mail one callsign, one sender and one address may move through
/// an e-mail gateway (docs/plan-email.md 6). Without it a callsign, which
/// costs nothing to make, could mail strangers in bulk in the name of the
/// domain, and one outside sender could write to every callsign it finds.
///
/// Sliding windows over the times of what was TAKEN: a refusal is not
/// counted, so somebody over a limit is let in again as the window moves.
/// Attempts are counted for one thing only, the recipients a connection
/// address asks about (guessing callsigns).
///
/// A new callsign gets less, and all new callsigns together share one pool:
/// making a thousand of them wins nothing.
///
/// Pure: the listener asks and keeps [toJson] across restarts.
library;

import 'email_policy.dart' show emailOrgDomain;

/// One limit: at most [max] in [window].
class EmailLimit {
  const EmailLimit(this.max, this.window);
  final int max;
  final Duration window;
}

const Duration _hour = Duration(hours: 1);
const Duration _day = Duration(days: 1);

class EmailLimits {
  EmailLimits({int Function()? nowMs})
      : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final int Function() _nowMs;

  /// A callsign is new until this long after its first mail here.
  static const Duration newFor = Duration(days: 3);

  // Out, by callsign.
  static const outHour = EmailLimit(20, _hour);
  static const outDay = EmailLimit(60, _day);
  static const outStrangers = EmailLimit(25, _day);
  static const outSamePerson = EmailLimit(10, _hour);
  static const newHour = EmailLimit(10, _hour);
  static const newDay = EmailLimit(20, _day);
  static const newStrangers = EmailLimit(6, _day);
  // Out, everybody together: what protects the name of the domain.
  static const outAll = EmailLimit(500, _day);
  static const newAll = EmailLimit(100, _day);

  // In.
  static const inPeerMails = EmailLimit(60, _hour);
  static const inPeerAsks = EmailLimit(120, _hour);
  static const inSenderPeople = EmailLimit(10, _day);
  static const inSenderDay = EmailLimit(60, _day);
  static const inPair = EmailLimit(20, _hour);
  static const inPerson = EmailLimit(200, _day);
  // One organisation: ten addresses of one domain are still one sender.
  static const inDomainPair = EmailLimit(60, _day);
  static const inDomain = EmailLimit(600, _day);
  static const inAll = EmailLimit(3000, _day);

  /// Fetches that brought nothing, by writer: naming files nobody has must
  /// not keep this server busy.
  static const outFailed = EmailLimit(12, _hour);

  /// Notices telling a writer a mail is over a limit: never a flood of them.
  static const notices = EmailLimit(5, _hour);

  /// Keys remembered at most; the oldest used go first.
  static const int maxKeys = 20000;

  /// What strangers can make up (connection addresses, senders) is kept
  /// apart from the callsigns, so a flood of it pushes out no callsign.
  final Map<String, List<int>> _strangers = {};
  final Map<String, List<int>> _callsigns = {};
  Map<String, List<int>> _of(String key) =>
      key.startsWith('i') ? _strangers : _callsigns;
  final Map<String, int> _firstOut = {};

  int refusedOut = 0;
  int refusedIn = 0;

  bool _full(String key, EmailLimit l) {
    final t = _of(key)[key];
    if (t == null) return false;
    final since = _nowMs() - l.window.inMilliseconds;
    var n = 0;
    for (var i = t.length - 1; i >= 0 && t[i] > since; i--) {
      if (++n >= l.max) return true;
    }
    return false;
  }

  void _note(String key) {
    // Moved to the end: the first keys are the longest unused.
    final times = _of(key);
    final t = times.remove(key) ?? <int>[];
    final now = _nowMs();
    final old = now - _day.inMilliseconds;
    if (t.isNotEmpty && t.first <= old) t.removeWhere((v) => v <= old);
    t.add(now);
    times[key] = t;
    while (times.length > maxKeys) {
      times.remove(times.keys.first);
    }
  }

  bool _within(String key, Duration d) {
    final t = _of(key)[key];
    return t != null && t.isNotEmpty && _nowMs() - t.last < d.inMilliseconds;
  }

  bool isNew(String callsign) {
    final first = _firstOut[callsign.toUpperCase()];
    return first == null || _nowMs() - first < newFor.inMilliseconds;
  }

  /// [writer] asks to mail [to]: null when they may (counted unless
  /// [count] is false), else why not, in words for the writer.
  String? takeOut(String writer, String to, {bool count = true}) {
    final w = writer.toUpperCase();
    final a = to.toLowerCase();
    final fresh = isNew(w);
    // Somebody written to today, or who wrote to them today, is no stranger.
    final stranger = !_within('op $w $a', _day) && !_within('ip $a $w', _day);
    String? why;
    if (_full('o $w', fresh ? newHour : outHour)) {
      why = 'too many e-mails in the last hour';
    } else if (_full('o $w', fresh ? newDay : outDay)) {
      why = 'too many e-mails in the last 24 hours';
    } else if (_full('op $w $a', outSamePerson)) {
      why = 'too many e-mails to this address in the last hour';
    } else if (stranger && _full('os $w', fresh ? newStrangers : outStrangers)) {
      why = 'too many different recipients in the last 24 hours';
    } else if (_full('oall', outAll) || (fresh && _full('onew', newAll))) {
      why = 'the e-mail gateway has reached its limit for today';
    }
    if (why != null) {
      refusedOut++;
      return why;
    }
    if (!count) return null;
    _firstOut.putIfAbsent(w, _nowMs);
    while (_firstOut.length > maxKeys) {
      _firstOut.remove(_firstOut.keys.first);
    }
    _note('o $w');
    _note('op $w $a');
    if (stranger) _note('os $w');
    _note('oall');
    if (fresh) _note('onew');
    return null;
  }

  /// Whether a connection from [peer] may ask about one more recipient.
  /// Every ask counts, known callsign or not.
  bool ask(String peer) {
    final key = 'ia ${netOf(peer)}';
    if (_full(key, inPeerAsks)) {
      refusedIn++;
      return false;
    }
    _note(key);
    return true;
  }

  /// A mail from [sender] at [peer] for [callsigns]: null when taken (and
  /// counted), else an SMTP reply that makes the other server try later.
  String? takeIn(String peer, String sender, Iterable<String> callsigns) {
    final s = sender.toLowerCase();
    final o = emailOrgDomain(s.substring(s.indexOf('@') + 1));
    final n = netOf(peer);
    final to = {for (final c in callsigns) c.toUpperCase()};
    String? why;
    if (_full('i $n', inPeerMails) || _full('is $s', inSenderDay) ||
        _full('io $o', inDomain)) {
      why = '451 4.7.1 too many messages, try again later';
    } else if (_full('iall', inAll)) {
      why = '451 4.7.1 busy, try again later';
    } else {
      final fresh = to.where((c) => !_within('ip $s $c', _day)).length;
      if (_count('ist $s', inSenderPeople) + fresh > inSenderPeople.max) {
        why = '451 4.7.1 too many recipients, try again later';
      }
      for (final c in to) {
        if (_full('ip $s $c', inPair) ||
            _full('iq $o $c', inDomainPair) ||
            _full('id $c', inPerson)) {
          why = '452 4.2.2 this mailbox takes no more for now';
        }
      }
    }
    if (why != null) {
      refusedIn++;
      return why;
    }
    _note('i $n');
    _note('is $s');
    _note('io $o');
    _note('iall');
    for (final c in to) {
      if (!_within('ip $s $c', _day)) _note('ist $s');
      _note('ip $s $c');
      _note('iq $o $c');
      _note('id $c');
    }
    return null;
  }

  int _count(String key, EmailLimit l) {
    final since = _nowMs() - l.window.inMilliseconds;
    return _of(key)[key]?.where((v) => v > since).length ?? 0;
  }

  /// Whether [writer] may name one more file to fetch; [fetchFailed] says
  /// one brought nothing.
  bool mayFetch(String writer) => !_full('f ${writer.toUpperCase()}', outFailed);
  void fetchFailed(String writer) => _note('f ${writer.toUpperCase()}');

  /// Whether [writer] may be told once more that a mail did not go.
  bool notice(String writer) {
    final key = 'n ${writer.toUpperCase()}';
    if (_full(key, notices)) return false;
    _note(key);
    return true;
  }

  /// What one customer usually holds: an IPv4 address, an IPv6 /64.
  static String netOf(String ip) {
    final v = ip.startsWith('::ffff:') && ip.contains('.')
        ? ip.substring(7)
        : ip;
    if (!v.contains(':')) return v;
    final halves = v.split('::');
    final left = halves[0].isEmpty ? <String>[] : halves[0].split(':');
    if (halves.length > 1) {
      final right = halves[1].isEmpty ? 0 : halves[1].split(':').length;
      while (left.length + right < 8) {
        left.add('0');
      }
    }
    return '${left.take(4).join(':')}::/64';
  }

  Map<String, Object?> toJson() =>
      {'times': {..._strangers, ..._callsigns}, 'first': _firstOut};

  void load(Map m) {
    try {
      (m['times'] as Map).forEach((k, v) =>
          _of('$k')['$k'] = [for (final t in v as List) (t as num).toInt()]);
      (m['first'] as Map)
          .forEach((k, v) => _firstOut['$k'] = (v as num).toInt());
    } catch (_) {}
  }
}
