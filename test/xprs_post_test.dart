/*
 * THE ONE DOOR (XprsSend.post, hal_xprs_post): every room kind says a like, a
 * reply, a correction or a withdrawal through here, so each is composed one
 * way. The chat wapp once had a copy per room kind, and the kind that had none
 * -- an open group -- aired its likes as the words "+like:<id>", shown as a
 * message by every other reader.
 */
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_lift.dart';
import 'package:xprs_core/src/services/xprs/xprs_key_wait.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_send.dart';

const _ts = '2026-11-30_12:00:00';

void main() {
  group('the head every room kind shares', () {
    test('a like in an open group is a reaction to the group, no words', () {
      final h = xprsPlainHead(
          'reaction', 'X1WATT', 'LISBOA', '', _ts, {'add': 'like', 'r': '7969a7'}).encode();
      expect(h, 't:reaction f:X1WATT d:LISBOA ts:$_ts add:like r:7969a7');
      final p = XprsPacket.parse(h)!;
      expect(p['m'], isNull);
      expect(p['d'], 'LISBOA');
    });

    test('a like in a room by range carries its scope, global none', () {
      expect(xprsPlainHead(
          'reaction', 'X1WATT', '', 'local', _ts, {'add': 'like', 'r': 'abc123'}).encode(),
          't:reaction f:X1WATT ts:$_ts scope:local add:like r:abc123');
      expect(xprsPlainHead(
          'reaction', 'X1WATT', '', 'regional', _ts, {'remove': 'like', 'r': 'abc123'}).encode(),
          't:reaction f:X1WATT ts:$_ts scope:regional remove:like r:abc123');
      expect(xprsPlainHead(
          'reaction', 'X1WATT', '', 'global', _ts, {'add': 'like', 'r': 'abc123'}).encode(),
          't:reaction f:X1WATT ts:$_ts add:like r:abc123',
          reason: '9.11: global is the absent field');
      expect(xprsPlainHead(
          'message', 'X1WATT', '', 'pt,es', _ts, {}).encode(),
          't:message f:X1WATT ts:$_ts scope:PT,ES');
    });

    test('a group is addressed, never scoped', () {
      expect(xprsPlainHead(
          'message', 'X1WATT', 'X5ROOM', 'local', _ts, {'r': 'abc123', 'remove': 'message'}).encode(),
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

    test('a held group post taken back airs nothing', () {
      // TANK2, 2026-12-14: taking back a group post that waited for its key
      // aired "remove:message" for a message nobody ever had.
      XprsKeyWait.instance.debugReset();
      final id = XprsKeyWait.instance.hold('X5ROOM', 'please add me');
      final r = XprsSend.instance.post(to: 'X5ROOM', withdraw: id);
      expect(r.ok, isTrue);
      expect(XprsKeyWait.instance.isHeld(id), isFalse);
      XprsKeyWait.instance.debugReset();
    });

    test('a like names a section 5 id, and only like or unlike', () {
      final s = XprsSend.instance;
      expect(s.post(to: 'LISBOA', react: 'like', replyTo: 'not-an-id').code, 0);
      expect(s.post(to: 'LISBOA', react: 'love', replyTo: 'abc123').code, 0);
      expect(s.post(scope: 'local', react: 'like').code, 0);
    });
  });

  // Status says everything through this door too (2026-12-06): a post, a
  // reply, a correction and a withdrawal are `kind: status`; a repost is a
  // reaction like a like (7.5.1).
  group('a status through the one door', () {
    test('malformed ids are refused before anything is composed', () {
      final s = XprsSend.instance;
      expect(s.post(kind: 'status', text: 'hi', replyTo: 'nope').code, 0);
      expect(s.post(kind: 'status', text: 'hi', editOf: 'nope').code, 0);
      expect(s.post(kind: 'status', withdraw: 'nope').code, 0);
    });

    // 2026-12-23: a status of two lines went out with the newline in it.
    // Stations hand packets on one to a line, so every archive kept the first
    // sentence alone, without the signature that followed the second.
    test('a line break travels as U+2028: the packet stays one line', () {
      final key = BigInt.parse('1f' * 32, radix: 16);
      for (final (typed, wire) in [
        ('SSH is coming.\nType ssh to enter', 'SSH is coming.\u2028Type ssh to enter'),
        ('one \r\n two\n\n\nthree\tx', 'one\u2028two\u2029three x'),
      ]) {
        final w = XprsPublisher.instance
            .debugStatusWires('X1WATT', typed, signingKey: key).single;
        expect(w, isNot(matches(RegExp(r'[\x00-\x1f]'))));
        final p = XprsPacket.parse(w)!;
        expect(p['m'], wire);
        expect(p.has('sig'), isTrue);
      }
      expect(xprsTypedLines('one\u2028two\u2029three'), 'one\ntwo\n\nthree');
      // Words already in wire form pass unchanged.
      expect(xprsWireLines('a\u2028\u2028b\u2029c'), 'a\u2028\u2028b\u2029c');
    });

    test('a repost is a reaction word, and nothing else is', () {
      final s = XprsSend.instance;
      expect(s.post(scope: 'global', react: 'repost', replyTo: 'not-an-id').code, 0);
      expect(s.post(scope: 'global', react: 'reshare', replyTo: 'abc123').code, 0);
      expect(xprsPlainHead(
          'reaction', 'X1WATT', '', 'global', _ts, {'add': 'repost', 'r': 'abc123'}).encode(),
          't:reaction f:X1WATT ts:$_ts add:repost r:abc123');
    });

    test('a withdrawal is r: and remove:status, with no words', () {
      final w = XprsPublisher.instance.debugStatusWires('X1WATT', '', withdraw: 'abc123');
      final p = XprsPacket.parse(w.single)!;
      expect(p.type, 'status');
      expect(p['r'], 'abc123');
      expect(p['remove'], 'status');
      expect(p.has('m'), isFalse);
    });
  });
}
