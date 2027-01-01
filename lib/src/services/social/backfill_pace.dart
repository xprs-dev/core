/// Who was asked for a topic and when, for the whole app and as long as it
/// runs: pages come and go, what they asked does not. Pure, so its rules are
/// a test.
class BackfillPace {
  static final BackfillPace instance = BackfillPace();

  /// The pause after the first round that brought nothing; it doubles with
  /// each further one, up to [longest].
  static const Duration first = Duration(minutes: 1);
  static const Duration longest = Duration(minutes: 30);
  static const int _max = 1024;

  final Map<String, ({int atMs, int empty})> _rounds = {}, _peers = {};

  static int pauseMs(int empty) => empty <= 0
      ? 0
      : (first.inMilliseconds << (empty - 1).clamp(0, 10))
          .clamp(0, longest.inMilliseconds);

  static bool _due(({int atMs, int empty})? last, int nowMs) =>
      last == null || nowMs - last.atMs >= pauseMs(last.empty);

  /// May a round for [topic] start now?
  bool mayAsk(String topic, int nowMs) => _due(_rounds[topic], nowMs);

  /// May [peer] be asked for [topic] now?
  bool mayAskPeer(String topic, String peer, int nowMs) =>
      _due(_peers['$topic|$peer'], nowMs);

  void round(String topic, int nowMs, {required int got}) =>
      _note(_rounds, topic, nowMs, got);
  void peer(String topic, String peer, int nowMs, {required int got}) =>
      _note(_peers, '$topic|$peer', nowMs, got);

  /// The pauses of the rounds end; a silent peer keeps its own.
  void forgetRounds() => _rounds.clear();

  static void _note(
      Map<String, ({int atMs, int empty})> m, String k, int nowMs, int got) {
    final empty = got > 0 ? 0 : (m.remove(k)?.empty ?? 0) + 1;
    m.remove(k);
    while (m.length >= _max) {
      m.remove(m.keys.first);
    }
    m[k] = (atMs: nowMs, empty: empty);
  }
}
