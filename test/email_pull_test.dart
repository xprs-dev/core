// E-mail is asked for, never sent out (app/docs/architecture.md 4): what the
// gateway answers, to whom, and that no station carries a notice.
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

XprsPacket _p(String w) => XprsPacket.parse(w)!;

void main() {
  late Directory tmp;
  final a = XprsArchive.instance;
  final srv = XprsHistoryServer.instance;
  final d = BigInt.parse('11' * 32, radix: 16);
  final pub = Uint8List.fromList(HEX.decode(NostrCrypto.derivePublicKey('11' * 32)));

  // A dash in the address: the archive cuts a callsign at one.
  const notice = 't:message f:john-doe@example.org d:X1ME '
      'ts:2026-12-23_08:00:00 zmid:em01 m:Hello via:X3GW';

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('email-pull');
    a.init('${tmp.path}/a.zx');
    a.keyResolver = (c) => c == 'X1ME' ? pub : null;
  });
  tearDown(() {
    a.keyResolver = null;
    a.close();
    tmp.deleteSync(recursive: true);
  });

  List<String> ask(String extra, {String from = 'X1ME', bool signed = true}) {
    final p = _p('t:command f:$from d:X3GW ts:2026-12-23_09:00:00 '
        'cmd:history kind:message since:2026-12-23_00:00:00 $extra');
    return [
      for (final w in srv.serveInline(signed ? xprsSign(p, d) : p,
          selfBase: 'X3GW', bearer: 'rns'))
        if (w.startsWith('t:message')) w
    ];
  }

  test('what a notice is', () {
    expect(xprsIsEmailNotice(_p(notice)), isTrue);
    expect(xprsIsEmailNotice(_p('t:message f:X1ME d:a@b.org m:x')), isFalse);
    expect(xprsIsEmailNotice(_p('t:message f:X1A d:X1ME m:x')), isFalse);
  });

  test('nobody carries one; mail out and chat are carried as before', () {
    expect(XprsMailbox.worthKeeping(_p(notice)), isFalse);
    expect(XprsMailbox.worthCarrying(_p(notice)), isFalse);
    expect(XprsMailbox.worthKeeping(_p('t:message f:X1ME d:a@b.org m:x')), isTrue);
    expect(XprsMailbox.worthKeeping(_p('t:message f:X1A d:X1ME m:x')), isTrue);
    expect(XprsMailbox.worthKeeping(_p('t:request f:X1A d:X3ME q:have file:abc.txt')), isFalse);
    expect(XprsMailbox.worthKeeping(_p('t:request f:X1A d:X3ME q:identity')), isTrue);
  });

  test('the gateway keeps it and hands it to nobody', () {
    final carried = <String>[];
    final was = XprsIngest.onCarry;
    XprsIngest.onCarry = (wire, target) => carried.add(target);
    addTearDown(() => XprsIngest.onCarry = was);
    XprsIngest.reticulum('X3GW', Uint8List.fromList(notice.codeUnits), bearer: 'email');
    a.flush();
    expect(carried, isEmpty);
    expect(ask('only:x1me@xprs.chat'), [notice]);
  });

  test('said to be taken only when it is on disk', () async {
    XprsIngest.reticulum('X3GW', Uint8List.fromList(notice.codeUnits),
        bearer: 'email');
    expect(await XprsEmailGateway(domains: {'xprs.chat'}, spoolDir: tmp.path)
        .kept(), isTrue);
    // Read from the store as another process would, nothing flushed for it.
    final id = xprsIdentifier(_p(notice));
    expect(a.pendingWire(id), isNull);
    expect(a.query(id: id), hasLength(1));
  });

  group('asked for by address', () {
    setUp(() {
      a.admit(_p(notice), bearer: 'email', tier: Tier.followed);
      a.admit(_p('t:message f:X1ANN d:X1ME ts:2026-12-23_08:30:00 m:chat'),
          bearer: 'rns');
      a.flush();
    });

    test('its owner gets the mail, and only the mail', () {
      expect(ask('only:x1me@xprs.chat'), [notice]);
    });
    test('nothing without a signature, on either question', () {
      expect(ask('only:x1me@xprs.chat', signed: false), isEmpty);
      expect(ask('only:X1ME', signed: false).join(), isNot(contains('@')));
    });
    group('and what its owner wrote', () {
      const letter = 't:message f:X1ME d:john-doe@example.org '
          'ts:2026-12-23_08:45:00 relay:X3GW m:Back';
      setUp(() {
        a.admit(_p(letter), bearer: 'email', tier: Tier.followed);
        a.admit(_p('t:message f:X1ME d:X1ANN ts:2026-12-23_08:46:00 m:a@b.org'),
            bearer: 'rns');
        a.flush();
      });
      test('a public archive says to nobody else who was written to', () async {
        final prefs = await PreferencesService.instance();
        addTearDown(PreferencesService.resetForTest);
        expect(prefs.xprsPublicArchiver, isTrue);
        // Their chat is served, so the answer is not empty for another reason.
        final mine = ask('only:X1ME', signed: false).join();
        expect(mine, contains('d:X1ANN'));
        expect(mine, isNot(contains('john-doe')));
        expect(ask('', signed: false).join(), isNot(contains('john-doe')));
        expect(ask('only:X1ME', from: 'X1EVE').join(), isNot(contains('john-doe')));
        expect(ask('only:X1ME').join(), contains('john-doe'));
      });
      test('goes to its owner, newest first, without their chat', () {
        expect(ask('only:x1me@xprs.chat'), [letter, notice]);
      });
      test('to nobody without a signature, on either question', () {
        expect(ask('only:x1me@xprs.chat', signed: false), isEmpty);
        expect(ask('only:X1ME', signed: false).join(), isNot(contains('john-doe')));
        expect(ask('', signed: false).join(), isNot(contains('john-doe')));
      });
      test('and not to somebody else', () {
        expect(ask('only:X1ME', from: 'X1EVE').join(), isNot(contains('john-doe')));
        expect(ask('only:x1me@xprs.chat', from: 'X1EVE'), isEmpty);
      });
    });
    test('nobody asks for the mail of somebody else', () {
      expect(ask('only:x1other@xprs.chat'), isEmpty);
      expect(ask('only:x1me@xprs.chat', from: 'X1EVE'), isEmpty);
    });
  });
}
