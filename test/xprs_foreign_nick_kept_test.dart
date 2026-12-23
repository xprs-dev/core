/*
 * People of a bridged group keep their names across a start: nobody can sign
 * for a Telegram user, so the name is the gateway's unsigned identity, which
 * the monitor holds in memory and the archive on disk. TANK2 called Pete
 * TG1732480042 after an update (2026-12-23).
 */
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';

void main() {
  tearDown(() => XprsProfiles.instance.identityRows = null);

  test('a bridged name comes back from the archive', () {
    var reads = 0;
    XprsProfiles.instance.identityRows = (c) {
      reads++;
      return [
        if (c == 'TG1732480042') ...[
          {'wire': 't:identity f:TG1732480042 nick:Pete ts:2026-12-21_18:03:23'},
          {'wire': 't:identity f:TG1732480042 nick:Peter ts:2026-12-01_18:03:23'},
        ],
      ];
    };
    final m = XprsMonitor.instance;
    expect(m.foreignNickOf('TG1732480042'), 'Pete', reason: 'the newest');
    expect(m.foreignNickOf('TG1732480042'), 'Pete');
    expect(reads, 1, reason: 'read once, a bubble asks per sender');
    expect(m.foreignNickOf('TG55555555'), isNull);
    // An XPRS callsign is named by its own signed identity, never by this.
    expect(m.foreignNickOf('X1MCHJ'), isNull);
    expect(reads, 2);
  });
}
