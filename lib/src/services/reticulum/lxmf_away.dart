/*
 * LxmfAway -- who does not answer is asked less and less (performance.md 8.67).
 *
 * A send over a link that nobody answers costs a key pair, two link requests
 * and up to eighteen seconds, and says something about the RECIPIENT, not about
 * the one message. That was forgotten each time: a phone left copies of
 * everything it kept at an archive that was switched off, about one a second,
 * all day. Here the failures belong to the address. The first ones are repeated
 * quickly, since a stale path heals in seconds; then the pauses grow to a
 * quarter of an hour, one attempt at a time, and everything else for that
 * address waits for it.
 *
 * Two kinds of news end a pause: proof (it answered, or wrote to us) clears it;
 * a hint (its announce or its beacon, which a hub may replay) allows the next
 * attempt at once, and a failure goes on where it was.
 *
 * No clock of its own: it is asked.
 */
library;

class LxmfAway {
  LxmfAway({int Function()? nowMs}) : _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final int Function() _now;
  final Map<String, _Away> _by = {};

  static const List<int> pausesSec = [0, 2, 5, 15, 60, 120, 300, 600, 900];

  /// An attempt that never came back is over after this.
  static const int _attemptMs = 45000;

  /// What a person writes does not wait longer than this for its own attempt.
  static const int _urgentMs = 15000;

  /// A hint counts once in this time: a beacon comes every few seconds.
  static const int _hintMs = 60000;

  static const int _max = 512;

  /// May something go to [dest] now? [urgent]: words of the person here.
  bool mayTry(String dest, {bool urgent = false}) {
    final a = _by[dest];
    if (a == null) return true;
    final now = _now();
    if (a.busySince != 0 && now - a.busySince < _attemptMs) return false;
    if (now >= a.nextMs) return true;
    return urgent && now - a.triedMs >= _urgentMs;
  }

  /// When [dest] may be tried next; 0 when it may be now.
  int nextAt(String dest) {
    final a = _by[dest];
    if (a == null || mayTry(dest)) return 0;
    final busy = a.busySince == 0 ? 0 : a.busySince + _attemptMs;
    return a.nextMs > busy ? a.nextMs : busy;
  }

  /// An attempt begins; its token goes to [failed].
  int begin(String dest) {
    final now = _now();
    final a = _by[dest];
    if (a != null) {
      a.busySince = now;
      a.triedMs = now;
    }
    return now;
  }

  /// The attempt begun at [token] was not answered. Several that were under way
  /// together are one failure.
  void failed(String dest, int token) {
    final now = _now();
    var a = _by[dest];
    if (a != null) a.busySince = 0;
    if (a != null && token <= a.failedMs) return;
    if (a == null) {
      if (_by.length >= _max) _by.remove(_by.keys.first);
      a = _by[dest] = _Away();
    }
    a.fails++;
    a.failedMs = now;
    a.triedMs = token;
    a.nextMs = now + pausesSec[a.fails < pausesSec.length ? a.fails : pausesSec.length - 1] * 1000;
  }

  /// The attempt ended without saying anything about the address.
  void unsaid(String dest) => _by[dest]?.busySince = 0;

  /// [dest] answered or wrote to us. True when it had been away.
  bool here(String dest) => _by.remove(dest) != null;

  /// [dest] may be back. True when a pause ended by it.
  bool hint(String dest) {
    final a = _by[dest];
    final now = _now();
    if (a == null || now >= a.nextMs || now - a.hintMs < _hintMs) return false;
    a.hintMs = now;
    a.nextMs = now;
    return true;
  }

  /// Addresses in a pause now, for status.
  int get count {
    final now = _now();
    return _by.values.where((a) => a.nextMs > now).length;
  }
}

class _Away {
  int fails = 0, failedMs = 0, triedMs = 0, nextMs = 0, busySince = 0, hintMs = -LxmfAway._hintMs;
}
