import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_key_wait.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_send.dart';

/// The labels of XPRS.md 4.5, chosen by who says something.
void main() {
  test('a label is lower-case letters, digits and a dash, several with commas', () {
    for (final ok in ['', 'dragon', 'game,dragon', 'field-day', 'a,b,c9']) {
      expect(XprsSend.tagOk(ok), isTrue, reason: ok);
    }
    for (final no in ['Dragon', 'field day', 'a,', ',a', 'a,,b', 'x:y', 'a m:hello']) {
      expect(XprsSend.tagOk(no), isFalse, reason: no);
    }
  });

  test('the label stands in the packet, to a person, in a room and in a group', () {
    final key = BigInt.from(4711);
    final aired = <String>[];
    final as = XprsAuthor(call: 'X1ANNA', key: key, air: aired.addAll);
    XprsPacket said({String to = '', String scope = '', String tag = 'game,dragon'}) {
      aired.clear();
      final r = XprsSend.instance.post(to: to, scope: scope, text: 'Shall we?', tag: tag, as: as);
      expect(r.ok, isTrue);
      return XprsPacket.parse(aired.first)!;
    }

    for (final p in [said(to: 'X1BOA3'), said(scope: 'local'), said(to: 'LISBOA')]) {
      expect(p['tag'], 'game,dragon');
      expect(p['m'], 'Shall we?');
    }
    expect(said(to: 'X1BOA3', tag: '').has('tag'), isFalse);
    expect(XprsSend.instance.post(to: 'X1BOA3', text: 'x', tag: 'No Label', as: as).ok, isFalse);
  });

  test('a message that waits for a key leaves with its label', () {
    final w = XprsKeyWait.instance;
    final went = <String>[];
    String? key;
    w
      ..keyFor = ((_) => key)
      ..ask = ((_) {})
      ..report = null
      ..seal = ((dest, text, replyTo, tag) {
        went.add('$dest $tag');
        return 'abc123';
      });
    w.hold('X1BOA3', 'words', tag: 'game,dragon');
    key = 'k';
    w.keyLearned('X1BOA3');
    expect(went, ['X1BOA3 game,dragon']);
  });
}
