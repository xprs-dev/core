// The attachment of a public message: the sender uploads it once, the
// person's archivers copy it from each other, the sender's own device is the
// last source, and a reader asks the sender's archivers first
// (app/docs/archiver.md, "Attachments of public messages").
import 'dart:async';
import 'dart:io';

import 'package:reticulum/reticulum.dart' show MediaRef;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:xprs_core/src/services/xprs/xprs_archivers_known.dart';
import 'package:xprs_core/src/services/xprs/xprs_attachment_copy.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_acl.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';

const sha64 = 'Dk_LS5ToUP3Z9n-xOsMHRJz8lFnRdMppdMdPsyxa8Ro';
const shaHex =
    '0e4fcb4b94e850fdd9f67fb13ac307449cfc9459d174ca6974c74fb32c5af11a';

XprsPacket message({String? d, String? scope, String size = '21344'}) =>
    XprsPacket.of({
      't': 'message',
      'f': 'X1MCHJ',
      'd': d,
      'scope': scope,
      'ts': '2026-12-16_15:42:06',
      'file': '$sha64.jpg',
      'size': size,
      'm': 'a picture',
    });

/// What the copy asked for, in order.
class _Ask {
  _Ask(this.holders, this.lastResort);
  final List<String> holders;
  final List<String> lastResort;
}

void main() {
  group('a fetch asks its last resort only after the others', () {
    final fetch = XprsFileFetch.instance;
    setUp(() => XprsFileFetch.lastResortGrace = const Duration(minutes: 5));
    tearDown(fetch.resetForTest);

    XprsPacket refusal(String holder, {String? m}) => XprsPacket.of({
          't': 'result',
          'f': holder,
          'd': 'X3SELF',
          'ts': '2026-12-16_15:43:00',
          'r': fetch.askIdFor(shaHex, holder)!,
          'code': '404',
          'm': m,
        });

    test('the device is asked once the archivers have all refused', () {
      unawaited(fetch.fetch(
          archiver: 'X3AAAA',
          shaHex: shaHex,
          selfCallsign: 'X3SELF',
          ext: 'jpg',
          lastResort: ['X1MCHJ']));
      unawaited(fetch.fetch(
          archiver: 'X3BBBB', shaHex: shaHex, selfCallsign: 'X3SELF'));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X3BBBB']);
      fetch.onResult(refusal('X3AAAA'));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X3BBBB'],
          reason: 'one archiver still to answer');
      fetch.onResult(refusal('X3BBBB'));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X3BBBB', 'X1MCHJ']);
    });

    test('an archiver naming the device in m:try does not jump the queue', () {
      unawaited(fetch.fetch(
          archiver: 'X3AAAA',
          shaHex: shaHex,
          selfCallsign: 'X3SELF',
          lastResort: ['X3J8Q2']));
      fetch.onResult(refusal('X3AAAA', m: 'try X3J8Q2,X3CCCC'));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X3CCCC']);
      fetch.onResult(refusal('X3CCCC'));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X3CCCC', 'X3J8Q2']);
    });

    test('and after the grace when nobody said it holds it', () async {
      XprsFileFetch.lastResortGrace = const Duration(milliseconds: 30);
      unawaited(fetch.fetch(
          archiver: 'X3AAAA',
          shaHex: shaHex,
          selfCallsign: 'X3SELF',
          lastResort: ['X1MCHJ']));
      expect(fetch.askedFor(shaHex), ['X3AAAA']);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fetch.askedFor(shaHex), ['X3AAAA', 'X1MCHJ']);
    });
  });

  group('one of the person\'s archivers copies the attachment', () {
    final copy = XprsAttachmentCopy.instance;
    late List<_Ask> asks;
    late Set<String> held;
    late bool fetchFinds;

    void wire({
      String self = 'X3BBBB',
      List<String> hold = const ['X3J8Q2', 'X3AAAA', 'X3BBBB', 'X3CCCC'],
      Set<String> metered = const {'X3J8Q2'},
      bool mayKeep = true,
    }) {
      asks = [];
      held = {};
      fetchFinds = false;
      copy
        ..self = (() => self)
        ..archiversOf = ((call) => call == 'X1MCHJ' ? hold : const [])
        ..metered = metered.contains
        ..holds = held.contains
        ..mayKeep = ((_) => mayKeep)
        ..fetch = ((holders, sha, ext, {lastResort = const []}) async {
          asks.add(_Ask(holders, lastResort));
          return fetchFinds;
        });
    }

    setUp(() => XprsAttachmentCopy.turn = const Duration(milliseconds: 40));

    test('the first of the list asks the others, then the device', () async {
      wire(self: 'X3AAAA');
      copy.onMessage(message());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, hasLength(2));
      expect(asks[0].holders, ['X3BBBB', 'X3CCCC']);
      expect(asks[0].lastResort, isEmpty);
      expect(asks[1].lastResort, ['X3J8Q2', 'X1MCHJ'],
          reason: 'the phone on mobile data and the person, last');
    });

    test('a later one waits its turn, and copies from the first', () async {
      wire(self: 'X3BBBB');
      copy.onMessage(message());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, hasLength(1), reason: 'waiting for X3AAAA to have it');
      expect(asks[0].holders, ['X3AAAA', 'X3CCCC']);
      held.add(shaHex); // X3AAAA had it meanwhile, and it came from there
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(asks, hasLength(1), reason: 'held: the device is never asked');
    });

    test('found among the archivers: the device is not asked', () async {
      wire(self: 'X3CCCC');
      fetchFinds = true;
      copy.onMessage(message());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, hasLength(1));
      expect(asks[0].holders, ['X3AAAA', 'X3BBBB']);
    });

    test('an open group is public: copied like Global', () async {
      wire(self: 'X3AAAA');
      copy.onMessage(message(d: 'HIKING'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, hasLength(2));
    });

    test('nothing for a 1:1, a closed group, Local, or a stranger', () async {
      wire();
      copy.onMessage(message(d: 'X1WATT'));
      copy.onMessage(message(d: 'X5TOWN'));
      copy.onMessage(message(scope: 'local'));
      wire(self: 'X3ZZZZ');
      copy.onMessage(message());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, isEmpty);
    });

    test("nothing beyond this archiver's own policy", () async {
      wire(mayKeep: false);
      copy.onMessage(message(size: '734003200'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asks, isEmpty);
    });
  });

  test("an open group's file is public; a 1:1's is not", () async {
    final dir = await Directory.systemTemp.createTemp('acl_open_');
    final acl = XprsFileAcl.instance..init('${dir.path}/acl.zx');
    addTearDown(() async {
      acl.close();
      await dir.delete(recursive: true);
    });
    acl.bindFromMessage(message(d: 'PICTEST'), selfCallsign: 'X3N5K5');
    expect(acl.isOpen(shaHex), isTrue);
    acl.bindFromMessage(
        XprsPacket.of({
          't': 'message', 'f': 'X1MCHJ', 'd': 'X1WATT',
          'ts': '2026-12-16_15:42:07', 'file': '${'A' * 43}.jpg',
        }),
        selfCallsign: 'X3N5K5');
    expect(acl.isOpen(MediaRef.parse('file:${'A' * 43}.jpg')!.sha256Hex),
        isFalse);
  });

  test('archivers on a metered link are asked last', () {
    final split = xprsArchiversByLink(
        ['X3J8Q2', 'x3n5k5', 'X3AAAA', 'X3N5K5'],
        metered: (c) => c == 'X3J8Q2');
    expect(split.first, ['X3N5K5', 'X3AAAA']);
    expect(split.last, ['X3J8Q2']);
  });

  test('a reader asks the sender\'s archivers of a public file first', () {
    final mf = MediaFetch.instance;
    final before = (mf.archiversOf, mf.selfCallsign);
    addTearDown(() {
      mf.archiversOf = before.$1;
      mf.selfCallsign = before.$2;
    });
    mf
      ..selfCallsign = (() => 'X1WATT')
      ..archiversOf = ((call) => (
            first: ['X3N5K5', 'X1WATT', 'X3AAAA', 'X3BBBB', 'X3CCCC'],
            last: ['X3J8Q2'],
          ));
    final ref = MediaRef.parse('file:$sha64.jpg')!;
    final via = mf.senderArchivers(ref, 'X1MCHJ');
    expect(via.first, ['X3N5K5', 'X3AAAA', 'X3BBBB'],
        reason: 'at most three, never the reader itself');
    expect(via.last, ['X3J8Q2']);
    expect(mf.senderArchivers(ref, null).first, isEmpty);
  });

  test("a sender whose archivers are unknown: the reader's own first", () {
    final mf = MediaFetch.instance;
    final before = (mf.archiversOf, mf.ownArchivers, mf.selfCallsign);
    addTearDown(() {
      mf.archiversOf = before.$1;
      mf.ownArchivers = before.$2;
      mf.selfCallsign = before.$3;
    });
    mf
      ..selfCallsign = (() => 'X1V7L6')
      ..archiversOf = ((call) => (first: <String>[], last: <String>[]))
      ..ownArchivers = (() => (first: ['X3N5K5', 'X3PTZM'], last: <String>[]));
    final ref = MediaRef.parse('file:$sha64.jpg')!;
    expect(mf.senderArchivers(ref, 'X1W2J3').first, ['X3N5K5', 'X3PTZM']);
  });

  test('the file goes to one archiver: reachable and unmetered first', () {
    final order = xprsUploadOrder(
      ['X3J8Q2', 'X36XK2', 'X3N5K5', 'X3W6ZT'],
      isDevice: (c) => c == 'X3J8Q2',
      reachable: (c) => c != 'X36XK2',
      metered: (c) => c == 'X3N5K5',
    );
    expect(order, ['X3W6ZT', 'X3N5K5', 'X36XK2']);
  });
}
