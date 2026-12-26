import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart'
    show NostrCrypto, NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

BigInt scalarOf(String nsec) {
  var d = BigInt.zero;
  for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
    d = (d << 8) | BigInt.from(b);
  }
  return d;
}

class Who {
  Who(String prefix) {
    final k = NostrKeyGenerator.generateKeyPair();
    npub = k.npub;
    key = scalarOf(k.nsec);
    call = '$prefix${k.npub.substring(5, 9).toUpperCase()}';
    pub = Uint8List.fromList(
        HEX.decode(NostrKeyGenerator.getPublicKeyHex(k.npub)!));
  }
  late String call, npub;
  late BigInt key;
  late Uint8List pub;
}

void main() {
  final bots = XprsBots.instance;
  late Map<String, dynamic>? stored;
  late List<String> aired;
  late List<Map<String, dynamic>> rows;
  late Who owner, friend, stranger;
  var now = 0;
  var heard = <String, List<String>>{};

  XprsPacket signed(Who w, String wire) =>
      xprsSign(XprsPacket.parse(wire)!, w.key);

  setUp(() {
    bots.resetForTest();
    stored = null;
    aired = [];
    rows = [];
    heard = {};
    owner = Who('X1');
    friend = Who('X1');
    stranger = Who('X1');
    now = DateTime.utc(2026, 11, 28, 12).millisecondsSinceEpoch;
    final keys = {
      owner.call: owner.pub,
      friend.call: friend.pub,
      stranger.call: stranger.pub,
    };
    bots
      ..read = (() async => stored)
      ..write = ((d) async => stored = jsonDecode(jsonEncode(d)))
      ..air = ((w) async => aired.add(w))
      ..keyOf = ((c) => keys[c])
      ..owners = (() => [owner.call])
      ..publish = ((t, j) {
        if (t == XprsBots.topic) rows.add(jsonDecode(j));
        return 1;
      })
      ..nowMs = (() => now)
      ..readHeard = ((c) => heard[c] ?? const [])
      ..writeHeard = ((c, ids) => heard[c] = ids)
      ..bind = null
      ..lx = null;
  });

  Future<XprsBot> running({String allow = 'owner', int perHour = 30}) async {
    final b = (await bots.create(nick: 'Weather'))!;
    await bots.update(b.callsign, on: true, allow: allow, perHour: perHour);
    aired.clear();
    return b;
  }

  test('a bot is an X2 whose key the install holds, kept across a restart',
      () async {
    final b = (await bots.create(nick: 'Weather Bot'))!;
    expect(b.callsign, startsWith('X2'));
    expect(xprsKindOf(b.callsign), XprsKind.bot);
    expect(b.on, isFalse);
    expect(bots.scalarFor(b.callsign), isNull, reason: 'off: it says nothing');
    await bots.update(b.callsign, on: true);
    expect(bots.scalarFor(b.callsign), isNotNull);
    // Switching it on airs its key binding, signed with its own key.
    final id = XprsPacket.parse(aired.single)!;
    expect(id.type, 'identity');
    expect(id['k'], b.npub);
    expect(id['nick'], isNotNull);
    expect(
        xprsVerify(
            id,
            Uint8List.fromList(
                HEX.decode(NostrKeyGenerator.getPublicKeyHex(b.npub)!))),
        XprsSigState.verified);
    bots.resetForTest();
    await bots.ensure();
    expect(bots.runs(b.callsign), isTrue);
    expect(bots.all.single.nick, b.nick);
    expect(await bots.remove(b.callsign), isTrue);
    expect(bots.isOurs(b.callsign), isFalse);
  });

  test('a caller during a reload waits for the bots, never an empty list',
      () async {
    final b = (await bots.create(nick: 'Karma'))!;
    await bots.update(b.callsign, on: true);
    final saved = stored;
    final slow = Completer<void>();
    bots.read = () async {
      await slow.future;
      return saved;
    };
    // MeshService reloads without waiting; the server's bot host asks then.
    final reload = bots.ensure(reload: true);
    var seen = -1;
    final asker = bots.ensure().then((_) => seen = bots.all.length);
    await Future<void>.delayed(Duration.zero);
    expect(seen, -1, reason: 'it waits while the reload reads');
    slow.complete();
    await reload;
    await asker;
    expect(seen, 1);
    expect(bots.runs(b.callsign), isTrue);
  });

  test('a bot can take a key made elsewhere, its callsign at the length asked',
      () async {
    final keys = NostrKeyGenerator.generateKeyPair(callsignLength: 4);
    final want = NostrKeyGenerator.deriveMobileCallsign(keys.npub, length: 5)
        .toUpperCase();
    final b = (await bots.adopt(nsec: keys.nsec, length: 5, nick: 'Karma'))!;
    expect(b.callsign, want);
    expect(b.callsign.length, 7);
    expect(b.npub, keys.npub);
    expect(await bots.adopt(nsec: keys.nsec, length: 5), isNull,
        reason: 'already a bot here');
    expect(await bots.adopt(nsec: 'nsec1nonsense'), isNull);
    bots.resetForTest();
    await bots.ensure();
    expect(bots.bot(want)?.npub, keys.npub, reason: 'kept with its key');
  });

  test('a bot states its accounts on other networks as a person does (6.3.3)',
      () async {
    final b = (await bots.create(nick: 'Karma'))!;
    await bots.update(b.callsign, on: true);
    aired.clear();
    await bots.update(b.callsign,
        idtype: 'telegram', values: ['TG9299246817']);
    final st = aired.map(XprsPacket.parse).whereType<XprsPacket>()
        .where((p) => p['idtype'] == 'telegram').single;
    expect(st.type, 'identity');
    expect(st['f'], b.callsign);
    expect(st['data'], 'TG9299246817');
    expect(
        xprsVerify(
            st,
            Uint8List.fromList(
                HEX.decode(NostrKeyGenerator.getPublicKeyHex(b.npub)!))),
        XprsSigState.verified);
    bots.resetForTest();
    await bots.ensure();
    expect(bots.bot(b.callsign)!.ids['telegram'], ['TG9299246817'],
        reason: 'kept, and aired again with every announcement');
    aired.clear();
    await bots.update(b.callsign, idtype: 'telegram', values: const []);
    expect(
        aired.map(XprsPacket.parse).whereType<XprsPacket>()
            .where((p) => p['idtype'] == 'telegram').single['data'],
        '-');
    expect(bots.bot(b.callsign)!.ids, isEmpty);
  });

  test('a command passes the gate of 11.4 in order', () async {
    final b = await running();
    String cmd(Who w, {String extra = '', int? at}) =>
        't:command f:${w.call} d:${b.callsign} ts:${xprsNowTs(at ?? now)} '
        'cmd:forecast arg:lisbon$extra';

    // Unsigned: discarded, and nobody is answered.
    expect(bots.offer(XprsPacket.parse(cmd(owner))!, bearer: 'ble'), isTrue);
    expect(rows, isEmpty);
    expect(aired, isEmpty);

    // Too old.
    bots.offer(signed(owner, cmd(owner, at: now - 301 * 1000)), bearer: 'ble');
    expect(XprsPacket.parse(aired.removeLast())!['code'], '408');

    // Not on the list: refused once, however often it is repeated.
    bots.offer(signed(stranger, cmd(stranger)), bearer: 'ble');
    bots.offer(signed(stranger, cmd(stranger)), bearer: 'lan');
    expect(aired, hasLength(1));
    final no = XprsPacket.parse(aired.removeLast())!;
    expect(no['code'], '403');
    expect(no['d'], stranger.call);
    expect(rows, isEmpty);

    // The owner's, fresh and signed: handed on.
    final good = signed(owner, cmd(owner));
    bots.offer(good, bearer: 'ble');
    expect(rows.single['bot'], b.callsign);
    expect(rows.single['type'], 'command');
    expect(rows.single['sig'], 'verified');
    expect(rows.single['id'], xprsIdentifier(good));
    expect(
        (rows.single['fields'] as List).any((f) => f[0] == 'cmd' && f[1] == 'forecast'),
        isTrue);

    // The bot answers; a repeat gets the same answer and is acted on once.
    final answer = 't:result f:${b.callsign} d:${owner.call} '
        'ts:${xprsNowTs(now)} r:${xprsIdentifier(good)} code:200 m:rain';
    expect(bots.say(answer), 0);
    expect(aired.single, answer);
    bots.offer(good, bearer: 'lan');
    expect(rows, hasLength(1));
    expect(aired, [answer, answer]);
  });

  test('a relayed command is the command; its answer retraces the road',
      () async {
    final b = await running();
    final asked = signed(
        owner,
        't:command f:${owner.call} d:${b.callsign} ts:${xprsNowTs(now)} '
        'relay:X3RLY7,X3RLY8 cmd:forecast arg:lisbon');
    // What the relays did: each appended itself to via: (13.2).
    final heard = XprsPacket.parse('${asked.encode()} via:X3RLY7,X3RLY8')!;
    bots.offer(heard, bearer: 'ble');
    expect(rows.single['id'], xprsIdentifier(asked));
    expect(rows.single['sig'], 'verified');
    expect(bots.say('t:result f:${b.callsign} d:${owner.call} '
            'r:${xprsIdentifier(asked)} code:200 m:rain'),
        0);
    final back = XprsPacket.parse(aired.single)!;
    expect(back['relay'], 'X3RLY8,X3RLY7');
    expect(back['m'], 'rain');
    // Another relay's copy of the same command: answered again, acted on once.
    bots.offer(XprsPacket.parse('${asked.encode()} via:X3RLY9')!, bearer: 'lan');
    expect(rows, hasLength(1));
    expect(aired, hasLength(2));
  });

  test('the allow list names who else may command', () async {
    final b = await running(allow: friend.call);
    String cmd(Who w) => 't:command f:${w.call} d:${b.callsign} '
        'ts:${xprsNowTs(now)} cmd:ping';
    bots.offer(signed(friend, cmd(friend)), bearer: 'ble');
    bots.offer(signed(owner, cmd(owner)), bearer: 'ble');
    bots.offer(signed(stranger, cmd(stranger)), bearer: 'ble');
    expect(rows.map((r) => r['from']), [friend.call, owner.call]);
  });

  test('anybody may write to it, within the budget, and a seal is opened',
      () async {
    final b = await running(perHour: 2);
    for (var i = 0; i < 3; i++) {
      bots.offer(
          XprsPacket.parse('t:message f:${stranger.call} d:${b.callsign} '
              'ts:${xprsNowTs(now + i * 1000)} m:hello $i')!,
          bearer: 'ble');
    }
    expect(rows.map((r) => r['text']), ['hello 0', 'hello 1']);
    expect(rows.first['sig'], 'unsigned');
    expect(bots.overBudget, 1);
    // An hour on, the sender has a budget again.
    now += 3600 * 1000;
    final sealed = xprsBuildDirect(
      head: XprsPacket.parse('t:message f:${friend.call} d:${b.callsign} '
          'ts:${xprsNowTs(now)}')!,
      text: 'for your eyes only',
      private: true,
      recipientKeyHex: NostrKeyGenerator.getPublicKeyHex(b.npub),
      signingKey: friend.key,
    );
    bots.offer(sealed.packets.single, bearer: 'rns');
    expect(rows.last['text'], 'for your eyes only');
    expect(rows.last['sealed'], isTrue);
    expect(rows.last['sig'], 'verified');
    expect((rows.last['fields'] as List).any((f) => f[0] == 'x'), isFalse);
    // The answer to a sealed message leaves sealed, signed by the bot.
    aired.clear();
    expect(
        bots.say('t:message f:${b.callsign} d:${friend.call} '
            'r:${rows.last['id']} m:understood'),
        0);
    final back = XprsPacket.parse(aired.single)!;
    expect(back.has('x'), isTrue);
    expect(back.has('m'), isFalse);
    expect(back.has('ts'), isTrue, reason: 'the core writes the time');
    expect(xprsParseTs(back['ts'])! > now, isTrue,
        reason: 'dated after the message it answers, never the same second');
    expect(
        xprsReadBody(back,
                ownKey: friend.key,
                senderKeyHex: NostrKeyGenerator.getPublicKeyHex(b.npub))
            .clear,
        'understood');
  });

  test('a copy that comes after a restart is confirmed, not answered again',
      () async {
    final b = await running();
    final asked = signed(friend, 't:message f:${friend.call} '
        'd:${b.callsign} ts:${xprsNowTs(now)} m:what is new');
    bots.offer(asked, bearer: 'rns');
    expect(rows, hasLength(1));
    for (var run = 0; run < 3; run++) {
      bots.resetForTest();
      await bots.ensure();
      aired.clear();
      now += 86400 * 1000;
      bots.offer(asked, bearer: 'rns');
      bots.offer(asked, bearer: 'lan');
      expect(rows, hasLength(1), reason: 'start ${run + 1}');
      final r = XprsPacket.parse(aired.single)!;
      expect(r.type, 'receipt', reason: 'whoever holds the copy lets it go');
      expect(r['r'], xprsIdentifier(asked));
    }
    bots.offer(
        signed(friend, 't:message f:${friend.call} d:${b.callsign} '
            'ts:${xprsNowTs(now)} m:and now'),
        bearer: 'rns');
    expect(rows, hasLength(2), reason: 'new words are');
  });

  test('a message nobody took is not kept as handed over', () async {
    final b = await running();
    final asked = signed(friend, 't:message f:${friend.call} '
        'd:${b.callsign} ts:${xprsNowTs(now)} m:too early');
    final was = bots.publish;
    bots.publish = (t, j) => 0;
    bots.offer(asked, bearer: 'rns');
    bots.publish = was;
    bots.resetForTest();
    await bots.ensure();
    bots.offer(asked, bearer: 'rns');
    expect(rows.single['text'], 'too early');
  });

  test('words longer than one packet reach it as one message (6.6)',
      () async {
    final b = await running();
    final words = List.filled(9, 'a sentence the way a person talks').join(' ');
    final sealed = xprsBuildDirect(
      head: XprsPacket.parse('t:message f:${friend.call} d:${b.callsign} '
          'ts:${xprsNowTs(now)}')!,
      text: words,
      private: true,
      recipientKeyHex: NostrKeyGenerator.getPublicKeyHex(b.npub),
      signingKey: friend.key,
    );
    expect(sealed.packets.length, greaterThan(1));
    aired.clear();
    // Any order, and nothing until the set is whole.
    for (final part in sealed.packets.reversed.skip(1)) {
      bots.offer(part, bearer: 'rns');
    }
    expect(rows, isEmpty);
    bots.offer(sealed.packets.last, bearer: 'rns');
    expect(rows.single['text'], words);
    expect(rows.single['sealed'], isTrue);
    expect(rows.single['sig'], 'verified');
    expect(rows.single['id'], xprsIdentifier(sealed.rejoined!));
    expect(
        (rows.single['fields'] as List)
            .any((f) => f[0] == 'x' || f[0] == 'm' || f[0] == 'n'),
        isFalse);
    // One receipt, naming the message and never a part of it.
    final receipts = [
      for (final w in aired)
        if (XprsPacket.parse(w)?.type == 'receipt') XprsPacket.parse(w)!,
    ];
    expect(receipts.single['r'], xprsIdentifier(sealed.rejoined!));
    // The same parts again (a station replaying them) wake nobody.
    for (final part in sealed.packets) {
      bots.offer(part, bearer: 'rns');
    }
    expect(rows.length, 1);

    // In the clear, signed once over the whole (9.1.1).
    now += 60000;
    final plain = xprsBuildDirect(
      head: XprsPacket.parse('t:message f:${friend.call} d:${b.callsign} '
          'ts:${xprsNowTs(now)}')!,
      text: words,
      private: false,
      signingKey: friend.key,
    );
    expect(plain.packets.length, greaterThan(1));
    for (final part in plain.packets) {
      bots.offer(part, bearer: 'rns');
    }
    expect(rows.length, 2);
    expect(rows.last['text'], words);
    expect(rows.last['sealed'], isFalse);
    expect(rows.last['sig'], 'verified');
  });

  test('reach: a local bot takes the room and nothing from the internet',
      () async {
    final b = await running();
    await bots.update(b.callsign, reach: 'local');
    final id = aired.map((w) => XprsPacket.parse(w)!).firstWhere(
        (p) => p.type == 'identity');
    expect(id['scope'], 'local', reason: 'announced no further than it reaches');
    aired.clear();
    XprsPacket hi(int n) => XprsPacket.parse(
        't:message f:${stranger.call} d:${b.callsign} '
        'ts:${xprsNowTs(now + n * 1000)} m:hi $n')!;
    bots.offer(hi(1), bearer: 'rns');
    expect(rows, isEmpty, reason: 'came over the internet');
    expect(aired, isEmpty, reason: 'and nothing is said back that way');
    expect(bots.outOfReach, 1);
    bots.offer(hi(2), bearer: 'ble');
    expect(rows.single['text'], 'hi 2');
    aired.clear();
    expect(bots.say('t:message f:${b.callsign} d:${stranger.call} m:hello'), 0);
    expect(XprsPacket.parse(aired.single)!['scope'], 'local',
        reason: 'what it says stays within its reach');
    // Regional admits local and radio, not the internet.
    await bots.update(b.callsign, reach: 'regional');
    rows.clear();
    bots.offer(hi(3), bearer: 'lora');
    bots.offer(hi(4), bearer: 'rns');
    expect(rows.map((r) => r['text']), ['hi 3']);
    // Global is the default and announces without a scope.
    aired.clear();
    await bots.update(b.callsign, reach: 'global');
    expect(
        aired.map((w) => XprsPacket.parse(w)!).firstWhere(
            (p) => p.type == 'identity').has('scope'),
        isFalse);
  });

  test('who it answers: everybody, the owner, or the people chosen', () async {
    final b = await running();
    XprsPacket hi(Who w, int n) => XprsPacket.parse(
        't:message f:${w.call} d:${b.callsign} '
        'ts:${xprsNowTs(now + n * 1000)} m:hi')!;
    await bots.update(b.callsign, talk: 'owner');
    aired.clear();
    bots.offer(hi(stranger, 1), bearer: 'ble');
    expect(rows, isEmpty);
    expect(aired, isEmpty, reason: 'no reply and no receipt: not there for them');
    expect(bots.notAnswered, 1);
    bots.offer(hi(owner, 2), bearer: 'ble');
    expect(rows.single['from'], owner.call);
    await bots.update(b.callsign, talk: '${friend.call.toLowerCase()}, X1ZZZZ');
    expect(bots.bot(b.callsign)!.talk, '${friend.call},X1ZZZZ');
    rows.clear();
    bots.offer(hi(friend, 3), bearer: 'ble');
    bots.offer(hi(stranger, 4), bearer: 'ble');
    bots.offer(hi(owner, 5), bearer: 'ble');
    expect(rows.map((r) => r['from']), [friend.call, owner.call]);
    await bots.update(b.callsign, talk: 'all');
    rows.clear();
    bots.offer(hi(stranger, 6), bearer: 'ble');
    expect(rows, hasLength(1));
  });

  test('a sealed message from somebody whose key is unknown is not read yet',
      () async {
    final b = await running();
    final newcomer = Who('X1');
    final asked = <String>[];
    bots.askKey = asked.add;
    final sealed = xprsBuildDirect(
      head: XprsPacket.parse('t:message f:${newcomer.call} d:${b.callsign} '
          'ts:${xprsNowTs(now)}')!,
      text: 'hello',
      private: true,
      recipientKeyHex: NostrKeyGenerator.getPublicKeyHex(b.npub),
      signingKey: newcomer.key,
    ).packets.single;
    bots.offer(sealed, bearer: 'lan');
    expect(rows, isEmpty);
    expect(aired, isEmpty, reason: 'not read, so no receipt says it was');
    expect(asked, [newcomer.call], reason: 'the key is asked for');
    expect(bots.unopened, 1);
    // The key arrives; the same message comes again and is read this time.
    final keyOf = bots.keyOf;
    bots.keyOf = (c) => c == newcomer.call ? newcomer.pub : keyOf(c);
    bots.offer(sealed, bearer: 'lan');
    expect(rows.single['text'], 'hello');
    expect(aired.map((w) => XprsPacket.parse(w)!.type), ['receipt']);
    bots.askKey = null;
  });

  test('a bot that is off, or not ours, hears and says nothing', () async {
    final b = (await bots.create())!;
    final w = 't:message f:${owner.call} d:${b.callsign} '
        'ts:${xprsNowTs(now)} m:hi';
    expect(bots.offer(XprsPacket.parse(w)!, bearer: 'ble'), isTrue,
        reason: 'ours, so never carried as mail');
    expect(rows, isEmpty);
    expect(bots.say('t:message f:${b.callsign} d:${owner.call} m:hi'), -2);
    expect(
        bots.offer(
            XprsPacket.parse('t:message f:${owner.call} d:X2ABCD m:hi')!,
            bearer: 'ble'),
        isFalse);
    await bots.update(b.callsign, on: true);
    expect(bots.say('not a packet'), -1);
    expect(
        bots.say('t:identity f:${b.callsign} k:npub1other'), -3,
        reason: 'the key binding is the core\'s to say');
  });
}
