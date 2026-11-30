/*
 * THE ONE DOOR (XprsSend.post, hal_xprs_post): every room kind says a like, a
 * reply, a correction or a withdrawal through here, so each is composed one
 * way. The chat wapp once had a copy per room kind, and the kind that had none
 * -- an open group -- aired its likes as the words "+like:<id>", shown as a
 * message by every other reader.
 */
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_send.dart';

const _ts = '2026-11-30_12:00:00';

void main() {
  group('the head every room kind shares', () {
    test('a like in an open group is a reaction to the group, no words', () {
      final h = xprsPlainHead(
          't:reaction', 'X1WATT', 'LISBOA', '', _ts, ' add:like r:7969a7');
      expect(h, 't:reaction f:X1WATT d:LISBOA ts:$_ts add:like r:7969a7');
      final p = XprsPacket.parse(h)!;
      expect(p['m'], isNull);
      expect(p['d'], 'LISBOA');
    });

    test('a like in a room by range carries its scope, global none', () {
      expect(xprsPlainHead('t:reaction', 'X1WATT', '', 'local', _ts, ' add:like r:abc123'),
          't:reaction f:X1WATT ts:$_ts scope:local add:like r:abc123');
      expect(xprsPlainHead('t:reaction', 'X1WATT', '', 'regional', _ts, ' remove:like r:abc123'),
          't:reaction f:X1WATT ts:$_ts scope:regional remove:like r:abc123');
      expect(xprsPlainHead('t:reaction', 'X1WATT', '', 'global', _ts, ' add:like r:abc123'),
          't:reaction f:X1WATT ts:$_ts add:like r:abc123',
          reason: '9.11: global is the absent field');
      expect(xprsPlainHead('t:message', 'X1WATT', '', 'pt,es', _ts, ''),
          't:message f:X1WATT ts:$_ts scope:PT,ES');
    });

    test('a group is addressed, never scoped', () {
      expect(xprsPlainHead('t:message', 'X1WATT', 'X5ROOM', 'local', _ts, ' r:abc123 remove:message'),
          't:message f:X1WATT d:X5ROOM ts:$_ts r:abc123 remove:message');
    });
  });

  group('what the door refuses', () {
    test('no profile: nothing is composed, whatever is asked', () {
      final s = XprsSend.instance;
      for (final r in [
        s.post(to: 'LISBOA', react: 'like', replyTo: 'abc123'),
        s.post(scope: 'local', text: 'hello', replyTo: 'abc123'),
        s.post(to: 'LISBOA', text: 'hello'),
        s.post(to: 'LISBOA', withdraw: 'abc123'),
        s.post(scope: 'local', editOf: 'abc123', text: 'fixed'),
      ]) {
        expect(r.ok, isFalse);
        expect(r.code, 0);
      }
    });

    test('a like names a section 5 id, and only like or unlike', () {
      final s = XprsSend.instance;
      expect(s.post(to: 'LISBOA', react: 'like', replyTo: 'not-an-id').code, 0);
      expect(s.post(to: 'LISBOA', react: 'love', replyTo: 'abc123').code, 0);
      expect(s.post(scope: 'local', react: 'like').code, 0);
    });
  });
}
