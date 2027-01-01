/*
 * Which device of a callsign is asked first at a door (RnsService.stationRequests).
 *
 * One callsign is known by several Reticulum identities: a person has a phone and a
 * desktop, or installed the app again. The best-attested one may be a device that is
 * gone, and it was asked for ever while the one that is there was never tried
 * (2027-01-01, a private torrent between two phones on one desk).
 *
 * Asked first: one a path leads to. One that gave no link, or does not have what was
 * asked for, comes last for [lastFor].
 */
class StationWays {
  StationWays({int Function()? now}) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const Duration lastFor = Duration(minutes: 10);
  static const int _max = 512;

  final int Function() _now;
  final Map<String, int> _failedMs = {};

  void failed(String call, String id) {
    _failedMs.remove('$call|$id');
    while (_failedMs.length >= _max) {
      _failedMs.remove(_failedMs.keys.first);
    }
    _failedMs['$call|$id'] = _now();
  }

  void worked(String call, String id) => _failedMs.remove('$call|$id');

  bool hasFailed(String call, String id) {
    final at = _failedMs['$call|$id'];
    return at != null && _now() - at < lastFor.inMilliseconds;
  }

  /// [ids] of [call], the one to ask first in front; otherwise as they came.
  List<String> order(String call, Iterable<String> ids, bool Function(String id) hasPath) {
    final all = ids.toSet().toList();
    int rank(String id) => (hasFailed(call, id) ? 2 : 0) + (hasPath(id) ? 0 : 1);
    return [for (var r = 0; r < 4; r++) ...all.where((id) => rank(id) == r)];
  }
}
