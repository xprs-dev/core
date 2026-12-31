/*
 * What somebody who is not this station's owner may read about the stations
 * it knows (`hal_station_read` of a wapp used in a terminal): what any visitor
 * of its page reads already, and nothing that is the owner's.
 *
 *   list     who is present, by bearer: no distance, which would tell from
 *            the station's exact place
 *   ways     how a station is reached, as far as it is known: nobody is asked
 *            for it, so a guest causes no traffic
 *   active   who announced themselves in the last day. The owner reads who
 *            said ANYTHING, a private message included; when somebody wrote
 *            one is not a guest's to know
 *   host     which station this is
 *
 * Not here: a visit to another station (`offers`, `folders`, `items`), which is
 * made and signed as this station.
 */
import '../xprs/xprs_activity.dart';
import '../xprs/xprs_archive.dart';
import 'station_browse.dart';
import 'station_routes.dart';

/// The answer to [q], null when it is not a guest's to ask.
Map<String, dynamic>? stationReadGuest(Map<String, dynamic> q) {
  final from = q['offset'] is int && q['offset'] as int > 0 ? q['offset'] as int : 0;
  final call = '${q['call'] ?? ''}'.trim();
  switch ('${q['get'] ?? ''}') {
    case 'list':
      return StationBrowse.instance.list(
          scope: '${q['scope'] ?? 'all'}',
          search: '${q['search'] ?? ''}',
          offset: from,
          forOwner: false);
    case 'ways':
      return call.isEmpty ? null : StationRoutes.instance.read(call, ask: false);
    case 'active':
      final now = XprsActivity.nowMs(), since = now - XprsActivity.day.inMilliseconds;
      final rows = [
        for (final r in XprsArchive.instance.names(limit: 500))
          // Whoever counts for the owner (XprsActivity.who): no group and
          // no torrent, each with what they are.
          if (r.tsMs >= since)
            if (XprsActivity.who(r.call.trim().toUpperCase()) case final w?)
              {
                'call': r.call,
                'ts': (r.tsMs > now ? now : r.tsMs) ~/ 1000,
                'net': w.net,
                if (w.kind.isNotEmpty) 'kind': w.kind,
              },
      ];
      return {
        'day': rows.length,
        'reach': rows.length,
        'offset': from,
        'rows': rows.skip(from).take(200).toList(),
      };
    case 'host':
      final s = XprsArchive.instance.archiverName.toUpperCase().split('-').first;
      return {'call': s, 'station': s};
  }
  return null;
}
