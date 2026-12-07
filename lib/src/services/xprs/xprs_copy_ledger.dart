/*
 * xprs_copy_ledger — which stations already have a copy of our mail.
 *
 * A message to somebody who is away is worth more copies, not fewer: the
 * archivers this station chose, one more archiver it can reach, and every
 * station it meets over Bluetooth (store-and-forward.md 5.5, XPRS.md 12.8.3).
 * A repeat costs the receiver nothing, it counts it and shows it once. It
 * costs the BEARER, though, and Bluetooth is the one shared by everybody in
 * the street. So the two lanes that hand copies out, the archiver deposit
 * (XprsMailbox) and the Bluetooth session (MeshStore.pendingFor), read and
 * write this one record: nobody gets the same message twice from us, and a
 * station that took it on the LAN is not handed it again on Bluetooth.
 *
 * Memory only, and bounded. After a restart a station may get one repeat,
 * which it ignores; a record on disk would cost a write per hand-over for that.
 */
library;

class XprsCopyLedger {
  XprsCopyLedger._();
  static final XprsCopyLedger instance = XprsCopyLedger._();

  /// Messages remembered; the oldest is forgotten first.
  static const int maxIds = 512;

  /// Copies handed to one station over Bluetooth in an hour. The street's
  /// bearer is shared: a phone carrying a backlog must not hold one
  /// neighbour's radio for minutes. What is over the cap waits for the next
  /// hour or the next station.
  static const int bluetoothPerHour = 32;

  final Map<String, Set<String>> _holders = {};
  final Map<String, (int, int)> _hour = {};

  static String _k(String s) => s.trim().toUpperCase();

  /// Has [call] already got a copy of [id] from us?
  bool has(String id, String call) =>
      _holders[id]?.contains(_k(call)) ?? false;

  /// [call] took a copy of [id].
  void note(String id, String call) {
    final c = _k(call);
    if (id.isEmpty || c.isEmpty) return;
    final set = _holders.remove(id) ?? <String>{};
    set.add(c);
    _holders[id] = set; // most recent last
    while (_holders.length > maxIds) {
      _holders.remove(_holders.keys.first);
    }
  }

  /// How many stations took a copy of [id].
  int count(String id) => _holders[id]?.length ?? 0;

  /// May [call] be handed one more copy over Bluetooth this hour?
  bool bluetoothRoom(String call, int nowMs) {
    final h = _hour[_k(call)];
    if (h == null || nowMs - h.$1 >= 3600000) return true;
    return h.$2 < bluetoothPerHour;
  }

  /// One copy went to [call] over Bluetooth.
  void countBluetooth(String call, int nowMs) {
    final c = _k(call);
    final h = _hour[c];
    _hour[c] = (h == null || nowMs - h.$1 >= 3600000) ? (nowMs, 1) : (h.$1, h.$2 + 1);
    if (_hour.length > maxIds) _hour.remove(_hour.keys.first);
  }

  void debugReset() {
    _holders.clear();
    _hour.clear();
  }
}
