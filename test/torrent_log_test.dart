// What was sent to a torrent while its owner was away (torrent_log_io.dart):
// kept by an archive the torrent names, told to its devices and moderators and
// to nobody else, gone once the torrent says what became of it.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show collectionCallsignOf;
import 'package:xprs_core/src/services/collections/torrent_log_io.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

Uint8List _hex(String h) =>
    Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

class _Who {
  _Who(String cls) {
    final k = NostrCrypto.generateKeyPair();
    key = _hex(k.publicKeyHex);
    d = BigInt.parse(k.privateKeyHex, radix: 16);
    call = cls == 'X6' ? collectionCallsignOf(k.publicKeyHex) : '$cls${NostrCrypto.deriveCallsign(k.publicKeyHex)}';
  }
  late final String call;
  late final Uint8List key;
  late final BigInt d;
  XprsPacket says(String rest) => xprsSign(XprsPacket.parse(rest.replaceFirst(' ', ' f:$call '))!, d);
}

void main() {
  late Directory dir;
  late TorrentLog log;
  final x6 = _Who('X6'), owner = _Who('X3'), sender = _Who('X1'), mod = _Who('X1'), other = _Who('X1');
  final known = {for (final w in [x6, owner, sender, mod, other]) w.call: w.key};
  var now = DateTime.utc(2027, 1, 1, 12).millisecondsSinceEpoch;
  var n = 0;
  String ts() => xprsNowTs(now + 1000 * n++);
  XprsPacket file(_Who by, {String name = 'talk.mp4'}) => by.says(
      't:file d:${x6.call} ts:${ts()} file:${base64Url.encode(Uint8List(32)..[0] = n).replaceAll('=', '')}.mp4 size:16 name:$name m:Videos/');
  XprsPacket ask(_Who by, {String? since}) =>
      by.says('t:command d:X3ARCH ts:${ts()} cmd:history only:${x6.call}${since == null ? '' : ' since:$since'}');

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('torrent_log_');
    log = TorrentLog.debugFresh()
      ..answersFor = ((c) => c == x6.call)
      ..devicesOf = ((c) => [owner.call, 'X3ARCH'])
      ..keyOf = ((c) => known[c])
      ..now = (() => now);
    await log.start('${dir.path}/log.zx');
  });
  tearDown(() {
    log.stop();
    dir.deleteSync(recursive: true);
  });

  test('kept, told to the devices of the torrent and its moderators, to nobody else', () {
    final a = file(sender);
    expect(log.keep(a), isTrue);
    expect(log.keep(a), isFalse, reason: 'the same once');
    expect(log.answer(ask(owner), owner.call, x6.call), [a.encode()]);
    expect(log.answer(ask(other), other.call, x6.call), isEmpty);
    expect(log.answer(ask(sender), sender.call, x6.call), isEmpty);
    // Somebody who only says they are the owner.
    final forged = XprsPacket.parse(
        't:command f:${owner.call} d:X3ARCH ts:${ts()} cmd:history only:${x6.call}')!;
    expect(log.answer(forged, owner.call, x6.call), isEmpty);

    // A moderator, from the grant of the torrent until it takes it back.
    final grant = x6.says('t:moderate d:${x6.call} ts:${ts()} grant:${mod.call} role:mod');
    expect(log.answer(ask(mod), mod.call, x6.call), isEmpty);
    expect(log.keep(other.says('t:moderate d:${x6.call} ts:${ts()} grant:${mod.call} role:mod')), isTrue,
        reason: 'an act of somebody: kept, and it makes nobody a moderator');
    expect(log.answer(ask(mod), mod.call, x6.call), isEmpty);
    expect(log.keep(grant), isTrue);
    expect(log.answer(ask(mod), mod.call, x6.call), containsAll([grant.encode(), a.encode()]));
    final revoke = x6.says('t:moderate d:${x6.call} ts:${ts()} revoke:${mod.call}');
    expect(log.keep(revoke), isTrue);
    // Who has a role is no secret, what waits is.
    expect(log.answer(ask(mod), mod.call, x6.call), [revoke.encode()]);
  });

  test('decided: told no more, and not taken again; also after a restart', () async {
    final a = file(sender), b = file(sender);
    log
      ..keep(a)
      ..keep(b);
    final act = x6.says('t:moderate d:${x6.call} ts:${ts()} r:${xprsIdentifier(a)} add:file');
    // A decision of the torrent counts when the torrent signed it.
    log.keep(XprsPacket.parse('t:moderate f:${x6.call} d:${x6.call} ts:${ts()} r:${xprsIdentifier(b)} hide:message sig:${'0' * 60}')!);
    expect(log.decided(x6.call, xprsIdentifier(b)), isFalse);
    expect(log.keep(act), isTrue);
    log.stop();
    await log.start('${dir.path}/log.zx');
    expect(log.decided(x6.call, xprsIdentifier(a)), isTrue);
    expect(log.answer(ask(owner), owner.call, x6.call), [act.encode(), b.encode()]);
    // Who sent it hears what became of it, and nothing of what waits.
    expect(log.answer(ask(sender), sender.call, x6.call), [act.encode()]);
    expect(log.answer(ask(other), other.call, x6.call), isEmpty);
  });

  test('nobody fills it: three a day from one person, two hundred waiting, what is old goes', () {
    expect([for (var i = 0; i < 5; i++) log.keep(file(sender))], [true, true, true, false, false]);
    now += const Duration(days: 1, minutes: 1).inMilliseconds;
    expect(log.keep(file(sender)), isTrue);
    // Unsigned, a piece of a transfer, for another torrent, no torrent at all.
    expect(log.keep(XprsPacket.parse('t:file f:X1OTHR d:${x6.call} ts:${ts()} file:AAAA.mp4 size:1 name:a m:-')!), isFalse);
    expect(log.keep(sender.says('t:file d:X6ZZZZ ts:${ts()} file:AAAA.mp4 size:1 name:a m:-')), isFalse);
    expect(log.keep(sender.says('t:message d:${x6.call} ts:${ts()} m:hello')), isFalse);
    now += TorrentLog.keptFor.inMilliseconds + 1;
    final late = file(other);
    expect(log.keep(late), isTrue);
    expect(log.answer(ask(owner), owner.call, x6.call), [late.encode()]);
  });

  test('asked as followers ask, the history server hands it on as it was signed', () async {
    final keys = NostrKeyGenerator.generateKeyPair();
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
    final dev = DeviceIdentity.instance.callsign;
    final a = XprsArchive.instance..init('${dir.path}/spool.zx');
    a.keyResolver = (c) => known[c];
    await (await PreferencesService.instance()).setXprsPublicArchiver(true);
    final srv = XprsHistoryServer.instance..install();
    final aired = <String>[];
    srv
      ..collectionHistory = ((_, _, _) async => null)
      ..txOverride = (key, bytes, ttl) async {
        aired.add(utf8.decode(bytes));
        return true;
      };
    addTearDown(() {
      srv
        ..collectionHistory = null
        ..txOverride = null;
      a
        ..keyResolver = null
        ..close();
      DeviceIdentity.instance.resetForTest();
    });
    final sent = file(sender);
    XprsIngest.dispatchHeard(sent);
    Future<List<String>> asks(_Who by) async {
      aired.clear();
      XprsIngest.onCommand!(
          by.says('t:command d:$dev ts:${xprsNowTs()} cmd:history only:${x6.call}'), selfBase: dev, bearer: 'lan');
      for (var i = 0; i < 100 && !aired.any((w) => w.startsWith('t:result')); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return List.of(aired);
    }

    expect(await asks(owner), contains(sent.encode()));
    final stranger = await asks(other);
    expect(stranger, isNot(contains(sent.encode())));
    expect(stranger.last, contains('code:404'));
  });
}
