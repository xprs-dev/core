// What a simulated radio brought in stays on the station: not in an answer to
// another station that catches up on the room, and not on the page of the
// station. The same words off an antenna are served to both.
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_origin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

void main() {
  final d = BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16);
  final a = XprsArchive.instance;
  final srv = XprsHistoryServer.instance;
  late Directory dir;
  final got = <XprsPacket>[];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('simulated');
    await (await PreferencesService.instance()).setXprsPublicArchiver(true);
    a
      ..selfCallsign = 'X3ARCH'
      ..keyResolver = ((_) => XprsCrypto.publicKeyXOnly(d))
      ..init('${dir.path}/a.zx');
    srv
      ..reset()
      ..signingKey = (() => d)
      ..install()
      ..txOverride = (key, bytes, ttl) async {
        final p = XprsPacket.parse(utf8.decode(bytes));
        if (p != null) got.add(p);
        return true;
      };
  });
  tearDown(() {
    srv
      ..reset()
      ..txOverride = null;
    XprsIngest.onCommand = null;
    a.close();
    dir.deleteSync(recursive: true);
  });

  test('neither to a station that asks nor on the page', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final (id, words, sim) in [('1', 'off the antenna', false), ('2', 'only simulated', true)]) {
      a.admit(
          xprsCarriedMessage(
              from: 'CT2XYZ-7',
              words: words,
              id: id,
              atMs: now - 120000,
              station: 'X3ARCH',
              origin: XprsOrigin.fields(network: 'aprs', link: 'vhf', hz: 144800000, simulated: sim)),
          bearer: 'vhf');
    }
    a.flush();
    expect([for (final r in a.query(types: ['message'], limit: 9)) '${r['wire']}'], hasLength(2),
        reason: 'both are kept here');
    expect([for (final r in archivePublicRows(types: ['message'], limit: 9)) XprsPacket.parse('${r['wire']}')!['m']],
        ['off the antenna']);

    XprsIngest.onCommand!(
        xprsSign(
            XprsPacket.parse('t:command f:X1ANNA d:X3ARCH ts:${xprsNowTs(now)} cmd:history kind:message '
                'since:${xprsNowTs(now - 600000)}')!,
            d),
        selfBase: 'X3ARCH',
        bearer: 'lan');
    for (var i = 0; i < 400 && !got.any((p) => p.type == 'result' && p['code'] != '202'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect([for (final p in got) if (p.type == 'message') p['m']], ['off the antenna']);
  });
}
