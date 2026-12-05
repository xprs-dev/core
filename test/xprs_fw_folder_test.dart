// The publisher's folder as the phone reads it (xprs_fw_update.dart): the
// members per channel, the pick for a board, and the version order.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_update.dart';

final folder = '''
{"publisher":{"callsign":"X1WATT"},
 "stable":{"members":[
   {"board":"sensecap-p1-pro","version":"0.6.0","sha256":"${'a' * 64}","size":100,"url":"u1","approval":"${'p' * 60}"}]},
 "beta":{"members":[
   {"board":"sensecap-p1-pro","version":"0.7.0-beta.1","sha256":"${'b' * 64}","size":120,"url":"u2","approval":"${'q' * 60}","zip":"z2","uf2":"f2"},
   {"board":"tdeck","version":"0.7.0-beta.1","sha256":"${'c' * 64}","size":1,"url":"u3"},
   {"board":"broken","version":"","sha256":"x","size":0}]}}
''';

void main() {
  test('members per channel, broken ones skipped', () {
    final all = xfwParseFolder(folder);
    expect(all.length, 3);
    expect(all.where((m) => m.channel == 'beta').length, 2);
    expect(xfwParseFolder('not json'), isEmpty);
  });

  test('the pick: exact version, newest on a channel, beta sees stable', () {
    final all = xfwParseFolder(folder);
    expect(xfwPick(all, 'sensecap-p1-pro')!.version, '0.6.0');
    final b = xfwPick(all, 'sensecap-p1-pro', channel: 'beta')!;
    expect(b.version, '0.7.0-beta.1');
    expect(b.approval.length, 60);
    expect(b.zip, 'z2');
    expect(xfwPick(all, 'sensecap-p1-pro', version: '0.6.0')!.url, 'u1');
    expect(xfwPick(all, 'tdeck'), isNull); // beta only
    expect(xfwPick(all, 'nothing'), isNull);
  });

  test('version order', () {
    expect(xfwVerCmp('0.7.0', '0.7.0-beta.1'), greaterThan(0));
    expect(xfwVerCmp('0.7.0-beta.2', '0.7.0-beta.1'), greaterThan(0));
    expect(xfwVerCmp('0.6.10', '0.6.9'), greaterThan(0));
    expect(xfwVerCmp('1.0.0', '1.0.0'), 0);
  });
}
