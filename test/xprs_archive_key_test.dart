// `archive:` names the archives of a person or a group, and `hold:` is its
// earlier spelling (XPRS.md 9.12, 10.1; xprs_archive_key.dart).
//
// What must stay true for the devices already in use: a packet written now
// still carries `hold:` with the whole list, fits 250 bytes signed, and an
// archive reads a declaration under either key.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_chain.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

BigInt _key(int seed) {
  final r = Random(seed);
  var d = BigInt.zero;
  for (var i = 0; i < 31; i++) {
    d = (d << 8) | BigInt.from(r.nextInt(256));
  }
  return d + BigInt.one;
}

/// What a device of before reads: `hold:` and nothing else.
List<String> _asBefore(XprsPacket p) => [
      for (final c in (p['hold'] ?? '').split(','))
        if (c.trim().isNotEmpty) c.trim().toUpperCase()
    ];

void main() {
  group('reading', () {
    test('either key names the archives, archive: first when both are there', () {
      XprsPacket p(String rest) =>
          XprsPacket.parse('t:mailbox f:X1QZ3N ts:2026-12-28_10:00:00 $rest')!;
      expect(xprsArchivesOf(p('hold:X3RLY7,x32dva')), ['X3RLY7', 'X32DVA']);
      expect(xprsArchivesOf(p('archive:X3RLY7,X32DVA')), ['X3RLY7', 'X32DVA']);
      expect(xprsArchivesOf(p('hold:X3OLD1 archive:X3NEW1,X3NEW2')), ['X3NEW1', 'X3NEW2']);
      expect(xprsArchivesOf(p('since:2026-12-01_00:00:00')), isEmpty);
      expect(xprsNamesArchives(p('archive:X3RLY7')), isTrue);
      expect(xprsNamesArchives(p('hold:X3RLY7')), isTrue);
      expect(xprsNamesArchives(p('until:2026-12-30_00:00:00')), isFalse);
      expect(xprsHoldOf(p('archive:X3RLY7')), ['X3RLY7'], reason: 'a group reads it the same way');
    });
  });

  group('a person writes both keys', () {
    final d = _key(5);
    final m = XprsMailbox.instance;

    test('the same list under hold: and archive:, in one packet that fits', () {
      final wires = m.declaration(
          self: 'X1QZ3N', holds: ['X3DEV1', 'X3RLY7', 'X32DVA'], since: '2026-12-01_00:00:00');
      expect(wires, hasLength(1));
      final p = XprsPacket.parse(wires.single)!;
      expect(p['hold'], 'X3DEV1,X3RLY7,X32DVA');
      expect(p['archive'], p['hold']);
      expect(_asBefore(p), xprsArchivesOf(p), reason: 'a device of before reads the same list');
      final signed = xprsSign(p, d);
      expect(signed.fits, isTrue);
      // A browser's signature is 80 characters, twenty more than a device's.
      expect(signed.byteLength + 20, lessThanOrEqualTo(XprsPacket.maxBytes));
      expect(wires.single.indexOf(' hold:'), lessThan(wires.single.indexOf(' archive:')));
    });

    test('a long list is cut so that every piece fits signed, both keys in each', () {
      final many = [for (var i = 0; i < 40; i++) 'X3${(100000 + i).toRadixString(36).toUpperCase()}'];
      final wires = m.declaration(self: 'X1QZ3N-15', holds: many, since: '2026-12-01_00:00:00');
      expect(wires.length, greaterThan(1));
      final read = <String>[], before = <String>[];
      for (final w in wires) {
        final p = XprsPacket.parse(w)!;
        expect(xprsSign(p, d).fits, isTrue, reason: w);
        expect(p['archive'], p['hold']);
        read.addAll(xprsArchivesOf(p));
        before.addAll(_asBefore(p));
      }
      expect(read, many, reason: 'nothing left out, order kept');
      expect(before, many, reason: 'and the same for a device of before');
    });

    test('pieces count the bytes of both keys', () {
      final many = [for (var i = 0; i < 30; i++) 'CT1ABC${i % 10}-${i % 16}'];
      for (final l in XprsMailbox.pieces(many, self: 'CT1XYZ-15', since: '2026-12-01_00:00:00')) {
        final p = XprsPacket.of({
          't': 'mailbox', 'f': 'CT1XYZ-15', 'ts': '2026-12-28_10:00:00',
          ...xprsArchiveFields(l.join(',')), 'since': '2026-12-01_00:00:00',
        });
        expect(utf8.encode(p.encode()).length + 65, lessThanOrEqualTo(XprsPacket.maxBytes));
      }
    });
  });

  group('a group', () {
    final d = _key(11);
    final pub = Uint8List.fromList(XprsCrypto.publicKeyXOnly(d));
    final npub = NostrCrypto.encodeNpub(HEX.encode(pub));
    tearDown(() => XprsGroupAct.ownLx = null);

    test('a short founding carries both keys', () {
      final f = XprsGroupAct.found(npub: npub, scalar: d, hold: ['X3RLY7'], nick: 'lisboa-net')!;
      expect(f.fits, isTrue);
      expect(xprsVerify(f, pub), XprsSigState.verified);
      expect(f['hold'], 'X3RLY7');
      expect(f['archive'], 'X3RLY7');
      expect(f['nick'], 'lisboa-net');
      expect(xprsIsFounding(f), isTrue, reason: 'the callsign derives from k: and ts: as before');
    });

    test('where both do not fit, hold: alone, and the name is as long as before', () {
      XprsGroupAct.ownLx = () => '0123456789abcdef0123456789abcdef';
      const hold = ['X36XK2', 'X3J0YH', 'X3N5K5'];
      final f = XprsGroupAct.found(npub: npub, scalar: d, hold: hold, nick: 'lisboa-net')!;
      expect(f.fits, isTrue);
      expect(f['hold'], hold.join(','));
      expect(f.has('archive'), isFalse);
      // As long a name as the founding carried before the second key existed.
      expect(f['nick'], 'lisboa-ne');
      final ids = XprsGroupAct.identities(
          group: f['f']!, npub: npub, scalar: d, nick: 'lisboa-net', hold: hold);
      for (final i in ids) {
        expect(i.fits, isTrue);
        if (xprsNamesArchives(i)) expect(_asBefore(i), hold);
      }
      expect(ids.any(xprsNamesArchives), isTrue);
    });
  });

  group('an archive', () {
    late Directory dir;
    final a = XprsArchive.instance;
    final alice = _key(1), bob = _key(2), carol = _key(3);
    final keys = {
      'X1ALIC': XprsCrypto.publicKeyXOnly(alice),
      'X1BOBB': XprsCrypto.publicKeyXOnly(bob),
      'X1CARO': XprsCrypto.publicKeyXOnly(carol),
    };

    setUp(() {
      dir = Directory.systemTemp.createTempSync('xprs-archive-key');
      a
        ..keyResolver = ((c) => keys[c])
        ..init('${dir.path}/archive.zx');
    });
    tearDown(() {
      a
        ..close()
        ..keyResolver = null;
      dir.deleteSync(recursive: true);
    });

    test('reads who keeps a person under either key', () async {
      a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:X1ALIC ts:2026-12-09_10:00:00 hold:X3FONE,X3ARCH')!, alice));
      a.recordMailboxDecl(xprsSign(
          XprsPacket.parse('t:mailbox f:X1BOBB ts:2026-12-09_10:00:00 archive:X3FONE,X3ARCH')!, bob));
      a.recordMailboxDecl(xprsSign(
          XprsPacket.parse(
              't:mailbox f:X1CARO ts:2026-12-09_10:00:00 hold:X3FONE,X3ARCH archive:X3FONE,X3ARCH')!,
          carol));
      await a.flushNow();
      expect(a.holdersFor('X1ALIC'), ['X3FONE', 'X3ARCH'], reason: 'a device of before');
      expect(a.holdersFor('X1BOBB'), ['X3FONE', 'X3ARCH'], reason: 'the new key alone');
      expect(a.holdersFor('X1CARO'), ['X3FONE', 'X3ARCH'], reason: 'both, as written now');
    });
  });
}
