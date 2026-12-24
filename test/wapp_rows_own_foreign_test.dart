// Archive rows as a wapp reads them (xprsWappRows): whose the words of
// another network are. The archive's `own` is what this station said or
// carried; a wapp must hear "the reader wrote this" instead.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_wapp_answers.dart';

Map<String, dynamic> row(String wire, {bool own = false}) => {
      'id': 'aa0001',
      'ts': 1700000000,
      'bearer': 'local',
      'from': '',
      'to': 'X5GRPA',
      'type': 'message',
      'mine': false,
      'own': own,
      'sig': 'unsigned',
      'wire': wire,
    };

void main() {
  tearDown(WappDelivery.ownForeign.clear);

  const theirs = 't:message f:TG1732480042 d:X5GRPA ts:2026-12-21_19:00:00 '
      'zmid:1-2 m:hello via:X2KARM';
  const mine = 't:message f:TG980000001 d:X5GRPA ts:2026-12-21_19:00:01 '
      'zmid:1-3 m:my words via:X2KARM';

  test('words a gateway of this station carried in are not the station own',
      () {
    // The archive kept them as "ours": this station carried them.
    final r = xprsWappRows([row(theirs, own: true)]).single;
    expect(r['own'], isFalse);
    expect(r['carried'], 'telegram');
  });

  test('the words of this person own account are own, read back', () {
    WappDelivery.ownForeign.add('TG980000001');
    expect(xprsWappRows([row(mine)]).single['own'], isTrue);
    expect(xprsWappRows([row(theirs)]).single['own'], isFalse);
  });

  test('a reader who is not the person of this device: nobody own', () {
    WappDelivery.ownForeign.add('TG980000001');
    final r =
        xprsWappRows([row(mine, own: true)], ownForeign: (_) => false).single;
    expect(r['own'], isFalse);
  });

  test('a signed XPRS row keeps the archive answer', () {
    const said = 't:message f:X1TEST d:X5GRPA ts:2026-12-21_19:00:02 m:hi '
        'sig:abcd';
    expect(xprsWappRows([row(said, own: true)]).single['own'], isTrue);
  });
}
