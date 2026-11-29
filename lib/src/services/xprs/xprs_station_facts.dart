/// What a station reads of its own machine for the owner's API
/// (XprsStationApi): its addresses and its disk. Nothing on the web.
library;

export 'xprs_station_facts_web.dart'
    if (dart.library.io) 'xprs_station_facts_io.dart';
