// An answer to somebody on licensed radio needs an issued callsign (XPRS.md
// 6.4.1): without one it is not composed, and the reason reaches the wapp. Words
// to everybody, and answers to anybody else, are not touched by it.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_send.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

class _Ham implements XprsNetwork {
  @override
  XprsNetworkRules get rules => const XprsNetworkRules('aprs', licensed: true);
  @override
  String refuses(XprsWho who, String as, String to) => '';
  @override
  bool say(XprsCrossing c) => true;
}

void main() {
  late Directory dir;
  final was = XprsSend.licensed;
  setUp(() async {
    await (await PreferencesService.instance()).setXprsPublicArchiver(true);
    dir = Directory.systemTemp.createTempSync('licence');
    XprsArchive.instance
      ..selfCallsign = 'X1QZ3N'
      ..init('${dir.path}/a.zx');
    XprsRouter.instance = XprsRouter()..join(_Ham());
  });
  tearDown(() {
    XprsSend.licensed = was;
    XprsArchive.instance.close();
    XprsRouter.instance = XprsRouter();
    dir.deleteSync(recursive: true);
  });

  XprsPacket heard(String more, String m) => XprsPacket.parse(
      't:message f:CT2XYZ-7 ts:${xprsNowTs()} scope:regional $more m:$m via:X3NODE')!;

  test('refused without, said with, and only where the law asks', () async {
    final a = heard('link:vhf freq:144.800MHz znet:aprs', 'where are you');
    final other = heard('znet:pigeon', 'coo');
    for (final p in [a, other]) {
      XprsArchive.instance.admit(p, bearer: 'vhf');
    }
    expect(XprsArchive.instance.unwritten.map(xprsIdentifier), contains(xprsIdentifier(a)));
    XprsSend.licensed = () => false;
    XprsSealRefusal? say(XprsPacket? to) => XprsSend.instance
        .post(scope: 'regional', text: 'here', replyTo: to == null ? '' : xprsIdentifier(to))
        .refusal;
    expect(say(a), XprsSealRefusal.needsLicence, reason: 'not yet written to the archive');
    await XprsArchive.instance.flushNow();
    expect(say(a), XprsSealRefusal.needsLicence);
    expect(say(other), isNot(XprsSealRefusal.needsLicence));
    expect(say(null), isNot(XprsSealRefusal.needsLicence));
    XprsSend.licensed = () => true;
    expect(say(a), isNot(XprsSealRefusal.needsLicence));
  });
}
