// A password set in the app opens the terminal of a station the person never
// was at (app/docs/plan-ssh.md): the file, who can open it, and which counts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/profile_storage.dart';
import 'package:xprs_core/src/services/terminal/login_file.dart';
import 'package:xprs_core/src/services/terminal/login_words.dart';
import 'package:xprs_core/src/services/terminal/terminal_logins_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_passwords.dart';
import 'package:xprs_core/src/services/terminal/xprs_login.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_catalog.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

typedef Id = ({String call, String npub, String hex, BigInt d});
Id _new({bool station = false}) {
  final k = NostrKeyGenerator.generateKeyPair(
      callsignLength: NostrCrypto.kDefaultCallsignLength);
  final hex = NostrCrypto.decodeNsec(k.nsec);
  return (
    call: station ? 'X3${k.callsign.substring(2)}' : k.callsign,
    npub: k.npub,
    hex: NostrCrypto.derivePublicKey(hex),
    d: BigInt.parse(hex, radix: 16)
  );
}

/// A station with a door: its store, and the network as the test plays it.
class _Station {
  _Station(this.id, this.net, String dir,
      {Future<bool> Function(String call)? askKey, Future<void>? slow, Future<void> Function(String holder)? bytes}) {
    final store = <String, Map<String, dynamic>>{};
    passwords = TerminalPasswords()
      ..logN = 4
      ..nowMs = (() => net.now)
      ..pepper = (() => Uint8List(32))
      ..count = (() => store.length)
      ..read = ((c) => store[c])
      ..write = (c, e) => e == null ? store.remove(c) : store[c] = e;
    logins = TerminalLogins(
        passwords: passwords,
        scalar: () => id.d,
        dir: '$dir/${id.call}',
        keyOf: (c) => net.keys[c],
        askKey: askKey ?? ((_) async => false),
        held: (_) => null,
        least: 4,
        places: () => const [],
        catalog: XprsFileCatalog.forTest()
          ..selfCallsign = (() => id.call)
          ..archivers = (() => ['X3HUBB'])
          ..rowsOf = ((p) => [for (final w in known) {'wire': w}])
          ..ask = ((p, f) async {
            asked++;
            await slow;
            known = [...net.wires];
            return true;
          })
          ..fetchFrom = (f, holder, to, _) async {
            fetched++;
            await bytes?.call(holder);
            final b = net.files[f.shaHex];
            if (b == null) return null;
            final o = File('$to/${f.shaHex}.json');
            await o.writeAsBytes(b);
            return o.path;
          });
  }
  final Id id;
  final _Net net;
  late final TerminalPasswords passwords;
  late final TerminalLogins logins;
  List<String> known = [];
  int asked = 0, fetched = 0;

  Future<bool> login(String user, String password) async {
    // As TerminalDoor does it.
    net.now += 3000;
    final at = await logins.ready(user);
    if ((await passwords.unlock(user, password)).nsec != null) return true;
    if (await logins.ready(user, wait: true) == at) return false;
    net.now += 3000;
    return (await passwords.unlock(user, password)).nsec != null;
  }
}

class _Net {
  int now = DateTime.utc(2026, 12, 25, 12).millisecondsSinceEpoch;
  final keys = <String, String>{};
  final files = <String, Uint8List>{};
  final wires = <String>[];
  bool up = true;
  final ups = StreamController<void>.broadcast(sync: true);
}

void main() {
  final st = MemoryProfileStorage();
  late Directory dir;
  late _Net net;
  late Id me, chat, other;
  late XprsLogin phone;
  const pw = 'river candle offer moon trial';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('xprs_login_');
    net = _Net();
    me = _new();
    chat = _new(station: true);
    other = _new(station: true);
    net.keys[me.call] = me.hex;
    phone = XprsLogin(
        storage: () => st,
        scalar: () => me.d,
        callsign: () => me.call,
        keyOf: (c) async => {chat.call: chat.hex, other.call: other.hex}[c],
        logN: 4,
        nowMs: () => net.now,
        publish: (b, w, _) async {
          if (!net.up) return false;
          net.files[sha256.convert(b).toString()] = b;
          net.wires.add(w);
          return true;
        },
        online: () => net.ups.stream);
  });
  tearDown(() async {
    await st.delete(XprsLogin.path);
    await dir.delete(recursive: true);
  });

  Future<void> go(List<String> at) async {
    expect(await phone.set(pw), isNull);
    expect(await phone.allow(at), isNull);
  }

  test('set on the phone, and in at a station never seen before', () async {
    await go([chat.call]);
    final s = _Station(chat, net, dir.path);
    expect(await s.login(me.call, pw), isTrue);
    // From now on nobody is asked.
    net.files.clear();
    final n = s.fetched;
    expect(await s.login(me.call, pw), isTrue);
    expect(s.fetched, n);
    expect(await s.login(me.call, 'river candle offer moon trail'), isFalse);
  });

  test('a station that is not allowed gets nothing to guess at', () async {
    await go([chat.call]);
    final s = _Station(other, net, dir.path);
    expect(await s.login(me.call, pw), isFalse);
    expect(s.passwords.has(me.call), isFalse);
    final f = LoginFile.parse(net.files.values.last)!;
    expect(f.openAsStation(other.d, least: 4), isNull);
    expect(f.openAsStation(chat.d, least: 4), startsWith('ncryptsec1'));
    expect(f.openAsPerson(me.d, least: 4), startsWith('ncryptsec1'));
    // Nothing in the file is the sealed key itself.
    for (final b in net.files.values) {
      expect(utf8.decode(b), isNot(contains('ncryptsec')));
    }
  });

  test('a station is added without the password, and taken away', () async {
    await go([chat.call]);
    expect(await phone.allow([chat.call, other.call]), isNull);
    expect((await phone.state())['stations'], [chat.call, other.call]);
    final a = _Station(chat, net, dir.path), b = _Station(other, net, dir.path);
    expect(await a.login(me.call, pw), isTrue);
    expect(await b.login(me.call, pw), isTrue);
    net.now += 60000;
    expect(await phone.allow([chat.call]), isNull);
    // It passes by before any archive has written it down.
    b.logins.heard(XprsPacket.parse(net.wires.last)!, '', me.call);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(b.passwords.has(me.call), isFalse);
    expect(await phone.allow(['X1WATT']), 'station');
    expect(await phone.allow(['X3ZZZZ']), 'unknown');
  });

  test('the newest password counts, and an older file brings nothing back',
      () async {
    await go([chat.call]);
    final s = _Station(chat, net, dir.path);
    expect(await s.login(me.call, pw), isTrue);
    net.now += 60000;
    expect(await phone.set('Harbour#42xyz'), isNull);
    s.known = [...net.wires];
    final had = await s.logins.ready(me.call); // found beside the login
    expect(await s.logins.ready(me.call, wait: true), greaterThan(had));
    expect(await s.login(me.call, 'Harbour#42xyz'), isTrue);
    net.now += 60000;
    expect(await s.login(me.call, pw), isFalse);
    // Removed at the terminal: the file in the archives is older.
    net.now += 60000;
    s.passwords.remove(me.call);
    net.now += TerminalLogins.askEveryMs;
    expect(await s.login(me.call, 'Harbour#42xyz'), isFalse);
    expect(s.passwords.has(me.call), isFalse);
  });

  test('removed on the phone ends it at the station', () async {
    await go([chat.call]);
    final s = _Station(chat, net, dir.path);
    expect(await s.login(me.call, pw), isTrue);
    net.now += 60000;
    expect(await phone.remove(), isNull);
    expect((await phone.state())['set'], isFalse);
    s.known = [...net.wires];
    await s.logins.ready(me.call);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await s.login(me.call, pw), isFalse);
  });

  test('set without internet: published when it is back, once', () async {
    net.up = false;
    await go([chat.call]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(net.wires, isEmpty);
    net.up = true;
    net.ups.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(net.wires, hasLength(1));
    net.ups.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(net.wires, hasLength(1));
    expect(await _Station(chat, net, dir.path).login(me.call, pw), isTrue);
  });

  test('a file of somebody else, a costly key or rubbish is not taken',
      () async {
    final eve = _new();
    await go([chat.call]);
    // Eve publishes the file of the person as hers.
    final w = XprsPacket.parse(net.wires.last)!;
    final s = _Station(chat, net, dir.path)..known = [w.with_('f', eve.call).encode()];
    net.keys[eve.call] = eve.hex;
    expect(await s.login(eve.call, pw), isFalse);
    expect(s.passwords.has(eve.call), isFalse);
    // Too little work is no protection; 2^20 would take a gigabyte here.
    expect(LoginFile.parse(net.files.values.last)!.openAsStation(chat.d), isNull);
    final costly = LoginFile.compose(me.d,
        await TerminalPasswords.lock(me.d, pw, logN: 17), {chat.call: chat.hex});
    expect(LoginFile.parse(costly)!.openAsStation(chat.d), isNull);
    expect(LoginFile.costOf('ncryptsec1qgg9947rlpvqu76pj5ecreduf9jxhselq2nae2kghhvd5g7dgjtcxfqtd67p9m0w57lspw8gsq6yphnm8623nsl8xn9j4jdzz84zm3frztj3z7s35vpzmqf6ksu8r89qk5z2zxfmu5gv8th8wclt0h4p'), 16);
    expect(LoginFile.parse(Uint8List.fromList(utf8.encode('{}'))), isNull);
    expect(LoginFile.parse(Uint8List(9000)), isNull);
  });

  test('the archives are asked once in ten minutes, and after one minute '
      'when they had nothing', () async {
    final s = _Station(chat, net, dir.path);
    for (var i = 0; i < 5; i++) {
      await s.login(me.call, pw);
    }
    expect(s.asked, 1);
    // Set a moment later: found at the next try that may ask.
    await go([chat.call]);
    net.now += TerminalLogins.askAgainMs;
    expect(await s.login(me.call, pw), isTrue);
    expect(s.asked, 2);
    // Its first try had failed, so once more after a minute, and then no more.
    for (var i = 0; i < 3; i++) {
      net.now += TerminalLogins.askAgainMs;
      expect(await s.login(me.call, pw), isTrue);
      expect(s.asked, 3);
    }
  });

  test('a wrong password waits while the search runs, whoever it is for',
      () async {
    await go([chat.call]);
    final gate = Completer<void>();
    final s = _Station(chat, net, dir.path, slow: gate.future);
    TerminalLogins.patience = const Duration(milliseconds: 60);
    addTearDown(() => TerminalLogins.patience = const Duration(seconds: 15));
    for (final who in [me.call, 'X1NONE']) {
      await s.logins.ready(who);
      final w = Stopwatch()..start();
      await s.logins.ready(who, wait: true);
      expect(w.elapsedMilliseconds, greaterThan(50), reason: who);
      w.reset();
      await s.logins.ready(who);
      await s.logins.ready(who, wait: true);
      // Its file is on the way: the next try waits as well. For a name with
      // no file the search is over.
      expect(w.elapsedMilliseconds, who == me.call ? greaterThan(50) : lessThan(80), reason: '$who, at the next try');
      expect(s.logins.searching(who), who == me.call, reason: who);
    }
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (final who in [me.call, 'X1NONE']) {
      expect(s.logins.searching(who), isFalse, reason: who);
      final w = Stopwatch()..start();
      await s.logins.ready(who, wait: true);
      expect(w.elapsedMilliseconds, lessThan(50), reason: '$who: nothing left to wait for');
    }
  });

  test('a file that was found is waited for longer: one try is enough', () async {
    await go([chat.call]);
    TerminalLogins.patience = const Duration(milliseconds: 60);
    addTearDown(() => TerminalLogins.patience = const Duration(seconds: 15));
    final s = _Station(chat, net, dir.path,
        bytes: (_) => Future<void>.delayed(const Duration(milliseconds: 300)));
    expect(await s.login(me.call, pw), isTrue);
  });

  test('the key of the person is asked for together with the file', () async {
    await go([chat.call]);
    net.keys.clear();
    final s = _Station(chat, net, dir.path,
        askKey: (c) async => (net.keys[c] = me.hex).isNotEmpty);
    expect(await s.login(me.call, pw), isTrue);
    expect(s.asked, 1);
  });

  test('what may be chosen: twelve characters, or words', () async {
    expect(phone.fault('Short#1a'), PasswordFault.short);
    expect(phone.fault('longerbutplain'), PasswordFault.upper);
    expect(phone.fault('Harbour#42xyz'), isNull);
    expect(phone.fault('one two six ten'), PasswordFault.upper);
    expect(phone.fault('river river river river river'), PasswordFault.upper);
    for (var i = 0; i < 200; i++) {
      final w = LoginWords.draw();
      expect(w.split(' ').toSet(), hasLength(LoginWords.count));
      expect(phone.fault(w), isNull, reason: w);
    }
    expect(LoginWords.list, hasLength(2048));
    expect(await phone.set('x'), 'short');
    expect((await phone.state())['set'], isFalse);
  });
}
