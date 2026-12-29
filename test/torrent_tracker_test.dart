// Who holds a file, as the archives answer (XPRS.md 12.9.2).

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_tracker.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart' show xprsIdentifier;
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  tearDown(() => TorrentTracker.within = const Duration(seconds: 12));

  /// Asks for a file; each archive answers with its fields in [says].
  Future<({List<String> found, List<String> asked})> ask(
      Map<String, Map<String, String>> says) async {
    TorrentTracker.within = const Duration(milliseconds: 100);
    final asked = <String>[], found = <String>[];
    final t = TorrentTracker.debugFresh()
      ..self = (() => 'X3SELF')
      ..archives = (() => ['X3ARCH']);
    t.send = (wire) async {
      final q = XprsPacket.parse(wire)!;
      asked.add(q['d']!);
      final a = says[q['d']];
      if (a == null) return;
      XprsIngest.dispatchResult(XprsPacket.of({
        't': 'result', 'f': q['d'], 'd': 'X3SELF', 'ts': q['ts'],
        'r': xprsIdentifier(q), ...a,
      }));
    };
    await t.holders('${'A' * 43}.bin', (c, by) => found.add('$c by $by'));
    return (found: found, asked: asked);
  }

  test('names with a size are holders', () async {
    final r = await ask({
      'X3ARCH': {'code': '404', 'size': '9', 'm': 'try X3HOLD,X3MORE'},
    });
    expect(r.found, ['X3HOLD by X3ARCH', 'X3MORE by X3ARCH']);
    expect(r.asked, ['X3ARCH']);
  });

  test('names without one are archives: asked once, never taken for holders',
      () async {
    final r = await ask({
      'X3ARCH': {'code': '404', 'm': 'try X3AAAA,X3BBBB,X3SELF'},
      'X3AAAA': {'code': '404', 'size': '9', 'm': 'try X3HOLD'},
      'X3BBBB': {'code': '404', 'm': 'try X3ARCH,X3CCCC'},
    });
    expect(r.found, ['X3HOLD by X3AAAA']);
    expect(r.asked, ['X3ARCH', 'X3AAAA', 'X3BBBB'], reason: 'one round, no chain');
  });

  test('a holder named without a size answers for itself', () async {
    final r = await ask({
      'X3ARCH': {'code': '404', 'm': 'try X3HOLD'},
      'X3HOLD': {'s': 'have', 'have': 'full'},
    });
    expect(r.found, ['X3HOLD by X3HOLD']);
  });
}
