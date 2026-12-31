// The person's own Telegram account in XPRS conversations
// (app/docs/plan-telegram.md, step 1): addresses, the packet a Telegram
// message becomes, the way out, and nothing to Telegram on the air.
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/bridges/xprs_account.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/mesh/mesh_courier.dart';
import 'package:xprs_core/src/services/mesh/mesh_frame.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_ids.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_topic_icon.dart';
import 'package:image/image.dart' as img;
import 'package:xprs_core/src/services/bridges/telegram/xprs_telegram.dart';
import 'package:xprs_core/src/services/xprs/xprs_callsign.dart';
import 'package:xprs_core/src/services/xprs/xprs_command_courier.dart';
import 'package:xprs_core/src/services/xprs/xprs_fetch.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_index.dart';
import 'package:xprs_core/src/services/xprs/xprs_names.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';

import 'support/founded_group.dart';

TgMessage msg(String chat, String from, String text,
        {bool out = false,
        String? media,
        String mediaText = '',
        int? topic,
        TgFile? file}) =>
    TgMessage(
        chat: chat,
        from: from,
        id: 77,
        date: DateTime.utc(2026, 12, 15, 3, 4, 5),
        text: text,
        out: out,
        topic: topic,
        media: media,
        mediaText: mediaText,
        file: file);

/// A wapp listening for messages, as Chat's engine is.
void listening() {
  WappEventBroker.instance.registerEngine('chat-test');
  WappEventBroker.instance.subscribe('chat-test', rxTopicFor('message'));
  addTearDown(() => WappEventBroker.instance.unregisterEngine('chat-test'));
}

/// An account on another network, as the core asks of it.
class _Account extends XprsAccount {
  _Account([this.asked]);
  final List<String>? asked;

  @override
  String get network => 'telegram';
  @override
  bool send(XprsPacket p, String id, {required String text, String replyTo = ''}) => true;
  @override
  bool? history(String call) {
    asked?.add(call);
    return true;
  }

  @override
  String? folderOf(String call) => telegramGroupOf(call);
  @override
  List<Map<String, Object>> find(String query, int limit) => [
        if ('tg:bob smith'.contains(query.toLowerCase()))
          {'call': 'TG555666777', 'nick': 'TG:Bob Smith', 'kind': 'user', 'ts': 0},
      ];
}

void main() {
  test('addresses: people, groups and channels, another network', () {
    expect(telegramCallOf('u512345678'), 'TG512345678');
    expect(telegramCallOf('c4512345678'), 'TG4512345678G');
    expect(telegramCallOf('ch1234567890'), 'TG1234567890H');
    expect(telegramPeerOf('TG512345678'), 'u512345678');
    expect(telegramPeerOf('tg4512345678g'), 'c4512345678');
    expect(telegramPeerOf('TG1234567890H'), 'ch1234567890');
    for (final c in ['TG512345678', 'TG4512345678G', 'TG1234567890H']) {
      expect(xprsNetworkOf(c), 'telegram');
      expect(xprsKindOf(c), XprsKind.foreign);
      expect(xprsAddressKind(c), 'foreign:telegram');
      expect(xprsIsForeignNodeNumber(c), isTrue);
      expect(xprsIsOpenGroupName(c), isFalse);
      expect(c.length, lessThanOrEqualTo(kXprsMaxCallsignChars));
    }
    // Ours and other networks' names stay theirs.
    expect(xprsNetworkOf('LX3F9A01C2'), 'lxmf');
    expect(xprsNetworkOf('MT0C39F654'), 'meshtastic');
    for (final c in ['X1WATT', 'X3N5K5', 'CT1ABC', 'TG4ABC-9', 'TG123456A']) {
      expect(telegramPeerOf(c), isNull);
      expect(xprsNetworkOf(c), isNot('telegram'));
    }
    // A Guatemalan licence is not a Telegram chat.
    for (final c in ['TG9ABC', 'TG9AA', 'TG1234']) {
      expect(telegramPeerOf(c), isNull);
      expect(xprsNetworkOf(c), isNull);
    }
  });

  test('a direct message comes in from the person, unsigned, via us', () {
    final bob = TgPeer(PeerKind.user, 555666777, 1, 'Bob Smith');
    final p = XprsTelegram.packetFor(
        msg('u555666777', 'u555666777', 'hello\nsecond line'), bob,
        author: bob, self: 'X1TEST', via: 'X3GATE')!;
    expect(p['t'], 'message');
    expect(p['f'], 'TG555666777');
    expect(p['d'], 'X1TEST');
    expect(p['ts'], '2026-12-15_03:04:05');
    expect(p['zmid'], 'tgu555666777.77');
    expect(p['m'], 'hello second line');
    expect(p['via'], 'X3GATE');
    expect(p.has('sig'), isFalse);
  });

  test('a link keeps the preview Telegram made for it, as a card line', () {
    final bob = TgPeer(PeerKind.user, 555666777, 1, 'Bob Smith');
    TgMessage link({String title = '', String summary = ''}) => TgMessage(
        chat: 'u555666777',
        from: 'u555666777',
        id: 78,
        date: DateTime.utc(2026, 12, 15, 3, 4, 5),
        text: 'look https://x.com/someone/status/1',
        out: false,
        media: 'webpage',
        pageTitle: title,
        pageSummary: summary);
    final card = XprsTelegram.packetFor(
        link(title: 'Someone (@someone) on X', summary: 'The words of it.'),
        bob,
        author: bob,
        self: 'X1TEST',
        via: 'X3GATE')!;
    expect(
        card['m'],
        contains('look https://x.com/someone/status/1\u2028\u2028'
            '> Someone (@someone) on X — The words of it.'));
    // No preview (not ready, or none): the words alone, nothing in brackets.
    final bare = XprsTelegram.packetFor(link(), bob,
        author: bob, self: 'X1TEST', via: 'X3GATE')!;
    expect(bare['m'], 'look https://x.com/someone/status/1');
  });

  test('a group an X5 states goes in as its gateway carries it: one packet',
      () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    final p = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'hi all\nsee you at nine'), grp,
        author: ann,
        self: 'X1TEST',
        via: 'X3MINE',
        replyId: 'abc123',
        x5: 'X5ABCD',
        authorCall: 'TG42424242')!;
    // What the gateway writes for the same Telegram message (9.11.5).
    final carried = XprsPacket.parse('t:message f:TG42424242 d:X5ABCD '
        'ts:2026-12-15_03:04:05 r:abc123 zmid:1234567890-77 '
        'm:hi all\u2028see you at nine via:X2KARMA')!;
    expect(p['m'], 'hi all\u2028see you at nine', reason: 'no author prefix');
    expect(p['r'], 'abc123', reason: 'the reply link, as the gateway names it');
    expect(xprsIdentifier(p), xprsIdentifier(carried));
    // A topic goes in to the folder that states it, the same way.
    final t = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'on topic', topic: 57),
        TgPeer(PeerKind.channel, 1234567890, 9, 'Hams',
            isGroup: true, isForum: true),
        author: ann,
        self: 'X1TEST',
        via: 'X3MINE',
        x5: 'X5FOLD',
        authorCall: 'TG42424242')!;
    expect(xprsIdentifier(t),
        xprsIdentifier(XprsPacket.parse('t:message f:TG42424242 d:X5FOLD '
            'ts:2026-12-15_03:04:05 zmid:1234567890-77 m:on topic via:X2KARMA')!));
    expect(telegramMessageId('TG4512345678G', 5), '4512345678-5');
  });

  test('in a group the author leads; my own words from elsewhere are mine', () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    final p = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'hi all', media: 'photo'), grp,
        author: ann, self: 'X1TEST')!;
    expect(p['f'], 'TG1234567890H');
    expect(p['m'], 'Ann: hi all [photo]');
    final bob = TgPeer(PeerKind.user, 555666777, 1, 'Bob');
    final out = XprsTelegram.packetFor(
        msg('u555666777', 'u1', 'on my way', out: true), bob,
        self: 'X1TEST')!;
    expect(out['m'], 'on my way',
        reason: 'marked as mine at the door (asOwn), not in the words');
    final mineInGroup = XprsTelegram.packetFor(
        msg('ch1234567890', 'u1', 'see you', out: true), grp,
        author: ann, self: 'X1TEST')!;
    expect(mineInGroup['m'], 'see you');
    final me = TgPeer(PeerKind.user, 512345678, 1, 'Me', isSelf: true);
    final saved = XprsTelegram.packetFor(
        msg('u512345678', 'u512345678', 'note to self', out: true), me,
        self: 'X1TEST')!;
    expect(saved['m'], 'note to self');
    expect(
        XprsTelegram.packetFor(msg('u1', 'u1', ''), bob, self: 'X1TEST'),
        isNull);
  });

  test('nothing addressed to a Telegram chat goes on the air', () async {
    final before = XprsPublisher.instance.foreignHeld;
    final r = await XprsPublisher.instance
        .publishWire('t:receipt f:X1TEST d:TG555666777 s:ack r:abc123');
    expect(r, isEmpty);
    expect(XprsPublisher.instance.foreignHeld, before + 1);
  });

  test('the finder hears chats of another network', () {
    XprsRouter.instance.joinAccount(_Account());
    addTearDown(() => XprsRouter.instance.leaveAccount('telegram'));
    final rows = XprsNames.find(query: 'tg:bo');
    expect(rows.first['call'], 'TG555666777');
    expect(rows.first['nick'], 'TG:Bob Smith');
    expect(XprsNames.find(query: 'tg:bo', kind: 'group'), isEmpty);
  });

  test('TG: lists every chat, and finds any part of a name', () {
    final tg = XprsTelegram.instance;
    tg.debugChats([
      (key: 'u67956577', title: 'PT João Martins', forum: false),
      (key: 'u63865092', title: 'Nuno Louro', forum: false),
    ]);
    List<String> calls(String q) =>
        [for (final r in tg.find(q, 20)) '${r['call']}'];
    expect(calls('TG:'), containsAll(['TG67956577', 'TG63865092']));
    expect(calls('TG:Martins'), ['TG67956577']);
    expect(calls('tg: louro'), ['TG63865092']);
    expect(calls('TG:TG63865092'), ['TG63865092']);
    expect(calls('martins'), ['TG67956577']);
  });

  test('a group an X5 states is found as that X5', () {
    XprsGroups.instance.clear();
    addTearDown(XprsGroups.instance.clear);
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nowMs: now - 3600000, ours: true);
    XprsProfiles.instance.offer(
        g.call,
        XprsPacket.parse(XprsPublisher.composeIdentityStatement(
          call: g.call,
          idtype: 'telegram',
          values: ['TG1234567890H'],
          ts: xprsNowTs(now - 60000),
          signingKey: a.d,
          key: a.npub,
        )!)!);
    final tg = XprsTelegram.instance;
    tg.debugChats([(key: 'ch1234567890', title: 'Hams of the valley', forum: false)]);
    final rows = tg.find('valley', 20);
    expect(rows.map((r) => r['call']), [g.call]);
    expect(rows.first['kind'], 'group');
  });

  test('a topic of a group is a folder of its own, filed under the group', () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Radio school',
        isGroup: true, isForum: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    final p = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'Bem vindos', topic: 5), grp,
        author: ann, self: 'X1TEST')!;
    // From the topic's own address, the words without the topic's name.
    expect(p['f'], 'TG1234567890H5');
    expect(p['m'], 'Ann: Bem vindos');
    // The General topic is the group itself.
    final g = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'Olá'), grp,
        author: ann, self: 'X1TEST')!;
    expect(g['f'], 'TG1234567890H');
    // The address says which group and which topic; a wapp is told the
    // folder's group, and the address is Telegram's.
    expect(telegramPeerOf('TG1234567890H5'), 'ch1234567890');
    expect(telegramTopicOf('TG1234567890H5'), 5);
    expect(telegramTopicOf('TG1234567890H'), isNull);
    expect(telegramGroupOf('TG1234567890H5'), 'TG1234567890H');
    expect(telegramGroupOf('TG1234567890H'), isNull);
    expect(xprsNetworkOf('TG1234567890H5'), 'telegram');
    XprsRouter.instance.joinAccount(_Account());
    addTearDown(() => XprsRouter.instance.leaveAccount('telegram'));
    expect(XprsNames.parentOf('TG1234567890H5'), 'TG1234567890H');
    expect(XprsNames.parentOf('TG1234567890H'), '');
  });

  test('a message in a topic reaches the wapp with the folder it is in', () {
    listening();
    XprsRouter.instance.joinAccount(_Account());
    addTearDown(() => XprsRouter.instance.leaveAccount('telegram'));
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => got.add(r);
    addTearDown(() => WappDelivery.onPublish = null);
    WappDelivery.instance.deliverMessage(
        content: 'Ann: hello', call: 'TG1234567890H5', id: 'abc900',
        bearer: 'telegram');
    expect(got.single['in'], 'TG1234567890H');
  });

  test('a topic travels the receive door to the wapp, and comes again as '
      'history when asked again', () {
    listening();
    XprsArchive.instance.selfCallsign = 'X1V7L6';
    XprsRouter.instance.joinAccount(_Account());
    XprsIngest.onDeliver = (p, b) =>
        MeshCourier.instance.deliverXprs(MeshFrame.fromXprs(p), via: b);
    addTearDown(() {
      XprsRouter.instance.leaveAccount('telegram');
      XprsIngest.onDeliver = null;
      WappDelivery.onPublish = null;
    });
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) {
      if (r['content'] != null) got.add(r);
    };
    final grp = TgPeer(PeerKind.channel, 2392110483, 9, 'Embaixada',
        isGroup: true, isForum: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    final p = XprsTelegram.packetFor(
        msg('ch2392110483', 'u42424242', 'in a topic', topic: 1725), grp,
        author: ann, self: 'X1V7L6')!;
    void hand() => PacketGateway.instance.receiveInternet('${p['f']}',
        Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'telegram');
    hand();
    expect(got.single['call'], 'TG2392110483H1725');
    expect(got.single['in'], 'TG2392110483H');
    // Once is enough for the same packet heard again...
    hand();
    expect(got, hasLength(1));
    // ...but fetched again as history (the group switched off and on, Chat
    // dropped its rooms), it is handed over again.
    WappDelivery.instance.asHistory(xprsIdentifier(p));
    hand();
    expect(got, hasLength(2));
    expect(got.last['history'], isTrue);
  });

  test('a picture sent without words reaches the wapp with its file', () {
    listening();
    XprsArchive.instance.selfCallsign = 'X1V7L6';
    XprsIngest.onDeliver = (p, b) =>
        MeshCourier.instance.deliverXprs(MeshFrame.fromXprs(p), via: b);
    addTearDown(() {
      XprsIngest.onDeliver = null;
      WappDelivery.onPublish = null;
    });
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) {
      if (r['content'] != null) got.add(r);
    };
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    const sha = 'qL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0';
    final photo = TgFile.described(kind: 'photo', id: 5, size: 120000);
    // Our own picture, from another Telegram app: no author, no words.
    final p = XprsTelegram.packetFor(
        msg('ch1234567890', 'u1', '', out: true, media: 'photo', file: photo),
        grp, self: 'X1V7L6', file: 'file:$sha.jpg')!;
    expect(p.has('m'), isFalse);
    // What older builds handed over for it said "[photo]": this one takes
    // its place.
    final before = XprsTelegram.packetFor(
        msg('ch1234567890', 'u1', '', out: true, media: 'photo', file: photo),
        grp, self: 'X1V7L6', cap: 1 << 62)!;
    expect(before['m'], '[photo]');
    WappDelivery.instance.asReplacing(xprsIdentifier(p), xprsIdentifier(before));
    PacketGateway.instance.receiveInternet('${p['f']}',
        Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'telegram');
    expect(got.single['file'], '$sha.jpg');
    expect(got.single['content'], '');
    expect(got.single['replaces'], xprsIdentifier(before));
  });

  test('a link preview adds nothing; a place is said in words', () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    final link = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'see https://xprs.dev',
            media: 'webpage'),
        grp, author: ann, self: 'X1TEST')!;
    expect(link['m'], 'Ann: see https://xprs.dev');
    final place = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', '',
            media: 'geo', mediaText: '38.72230,-9.13930'),
        grp, author: ann, self: 'X1TEST')!;
    expect(place['m'], 'Ann: 38.72230,-9.13930');
    final unknown = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', '', media: 'other'),
        grp, author: ann, self: 'X1TEST')!;
    expect(unknown['m'], 'Ann: [attachment]');
  });

  test('a copy said with words for its file or media is known as stale', () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    final photo = TgFile.described(kind: 'photo', id: 5, size: 120000);
    final m = msg('ch1234567890', 'u1', '', out: true, media: 'photo', file: photo);
    final placeholder =
        XprsTelegram.packetFor(m, grp, self: 'X1TEST', cap: 1 << 62)!;
    expect(placeholder['m'], '[photo]');
    // The file fetched since: the copy that carries it replaces this one.
    expect(XprsTelegram.saidStale(placeholder, m, 'file:abc.jpg'), isTrue);
    // Still not fetched: the copy stands.
    expect(XprsTelegram.saidStale(placeholder, m, null), isFalse);
    // A link preview once said as "[attachment]" (an older build).
    final link = msg('ch1234567890', 'u1', 'see https://xprs.dev',
        out: true, media: 'webpage');
    final old = XprsPacket.parse(XprsTelegram.packetFor(link, grp, self: 'X1TEST')!
        .with_('m', 'see https://xprs.dev [attachment]')
        .encode())!;
    expect(XprsTelegram.saidStale(old, link, null), isTrue);
    final now = XprsTelegram.packetFor(link, grp, self: 'X1TEST')!;
    expect(XprsTelegram.saidStale(now, link, null), isFalse);
  });

  test('a picture or a file travels as file:, size: and name:', () {
    final grp = TgPeer(PeerKind.channel, 1234567890, 9, 'Hams', isGroup: true);
    final ann = TgPeer(PeerKind.user, 42424242, 1, 'Ann');
    const sha = 'qL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0';
    final photo = TgFile.described(kind: 'photo', id: 5, size: 120000);
    final p = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', 'look', media: 'photo', file: photo),
        grp, author: ann, self: 'X1TEST', file: 'file:$sha.jpg')!;
    expect(p['file'], '$sha.jpg');
    expect(p['size'], '120000');
    expect(p['m'], 'Ann: look', reason: 'no "[photo]" once the photo is there');
    // No caption: the picture alone, under its author's name.
    final bare = XprsTelegram.packetFor(
        msg('ch1234567890', 'u42424242', '', media: 'photo', file: photo),
        grp, author: ann, self: 'X1TEST', file: 'file:$sha.jpg')!;
    expect(bare['m'], 'Ann:');
    // A file keeps its name when the field allows it (no spaces, 7.7.1).
    final pdf = TgFile.described(
        kind: 'document', id: 6, size: 900, name: 'plan.pdf',
        mime: 'application/pdf');
    final d = XprsTelegram.packetFor(
        msg('u42424242', 'u42424242', '', media: 'document', file: pdf), ann,
        author: ann, self: 'X1TEST', file: 'file:$sha.pdf')!;
    expect(d['name'], 'plan.pdf');
    expect(d.has('m'), isFalse);
    // Too long to fetch with its message: carried, not named yet. Its size
    // and name are fields; it is asked for by the message (7.7.7).
    final big = TgFile.described(
        kind: 'document', id: 7, size: 40 << 20, name: 'film.mkv',
        mime: 'video/x-matroska');
    final bm = msg('u42424242', 'u42424242', '', media: 'document', file: big);
    final b = XprsTelegram.packetFor(bm, ann, author: ann, self: 'X1TEST')!;
    expect(b.has('file'), isFalse);
    expect(b['size'], '${40 << 20}');
    expect(b['name'], 'film.mkv');
    expect(b.has('m'), isFalse);
    // The form said before, in words, for the identifier it had.
    final w = XprsTelegram.packetFor(bm, ann,
        author: ann, self: 'X1TEST', fileInWords: true)!;
    expect(w['m'], '[film.mkv, 40 MB]');
    expect(w.has('size'), isFalse);
  });

  test('a file is kept under its own extension, else its type\'s', () {
    TgFile doc(String name, String mime) =>
        TgFile.described(kind: 'document', id: 1, name: name, mime: mime);
    expect(XprsTelegram.fileExt(TgFile.described(kind: 'photo', id: 1)), 'jpg');
    expect(XprsTelegram.fileExt(doc('Report.PDF', 'application/pdf')), 'pdf');
    expect(XprsTelegram.fileExt(doc('', 'video/mp4')), 'mp4');
    expect(XprsTelegram.fileExt(doc('', 'audio/ogg')), 'ogg');
    expect(XprsTelegram.fileExt(doc('weird.name with space', 'x/y')), 'bin');
  });

  test('a topic without an emoji wears a disc of its colour', () {
    final png = telegramTopicIcon((0x6FB9F0, 'E'));
    final im = img.decodePng(png)!;
    expect(im.width, 96);
    // An edge pixel of the disc is the topic's colour; a corner is clear.
    final edge = im.getPixel(10, 48);
    expect([edge.r, edge.g, edge.b], [0x6F, 0xB9, 0xF0]);
    expect(im.getPixel(0, 0).a, 0);
    // A letter the font cannot draw leaves the disc alone, not a failure.
    expect(img.decodePng(telegramTopicIcon((0xFF93B2, 'Ç'))), isNotNull);
  });

  test('groups are chosen, kept, and a person always comes', () {
    final dir = Directory.systemTemp.createTempSync('tg_shown');
    addTearDown(() => dir.deleteSync(recursive: true));
    XprsTelegram open() =>
        XprsTelegram()..pathOf = () => '${dir.path}/telegram.zx';
    final tg = open();
    expect(tg.stationOf('TG555666777')!['carried'], isTrue);
    // Somebody there who is on XPRS too: the chat names the callsign that
    // states the account, so a wapp keeps one conversation for them.
    expect(tg.stationOf('TG555666777')!.containsKey('person'), isFalse);
    final stated = XprsTelegram.statedCallOf;
    XprsTelegram.statedCallOf =
        (c) => c == 'TG555666777' ? 'X2KARMA' : null;
    addTearDown(() => XprsTelegram.statedCallOf = stated);
    expect(tg.stationOf('TG555666777')!['person'], 'X2KARMA');
    expect(tg.stationOf('TG1234567890H')!.containsKey('person'), isFalse);
    expect(tg.stationOf('TG1234567890H')!['carried'], isFalse);
    expect(tg.stationOf('TG1234567890H')!['kind'], 'foreign:telegram');
    expect(tg.setShown('TG1234567890H', true), isNull);
    expect(tg.stationOf('TG1234567890H')!['carried'], isTrue);
    expect(tg.setShown('TG555666777', true), isNotNull); // a person
    // Kept in the profile's store: a restart remembers the choice.
    expect(open().stationOf('TG1234567890H')!['carried'], isTrue);
    expect(tg.setShown('TG1234567890H', false), isNull);
    expect(open().stationOf('TG1234567890H')!['carried'], isFalse);
    expect(tg.stationOf('X1TEST'), isNull);
  });

  test('a message fetched as history is delivered marked as history', () {
    listening();
    final rows = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => rows.add(r);
    addTearDown(() => WappDelivery.onPublish = null);
    WappDelivery.instance.asHistory('abc123');
    WappDelivery.instance
        .deliverMessage(call: 'TG555666777', content: 'old', id: 'abc123');
    WappDelivery.instance
        .deliverMessage(call: 'TG555666777', content: 'new', id: 'abc124');
    WappDelivery.instance
        .deliverMessage(call: 'TG555666777', content: 'again', id: 'abc123');
    expect(rows[0]['history'], isTrue);
    expect(rows[1].containsKey('history'), isFalse);
    expect(rows[2].containsKey('history'), isFalse); // once, then forgotten
  });

  test('what the person wrote elsewhere is delivered marked as their own', () {
    listening();
    final rows = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => rows.add(r);
    addTearDown(() => WappDelivery.onPublish = null);
    WappDelivery.instance.asOwn('abc200');
    WappDelivery.instance.asHistory('abc200');
    WappDelivery.instance
        .deliverMessage(call: 'TG555666777', content: 'mine', id: 'abc200');
    WappDelivery.instance
        .deliverMessage(call: 'TG555666777', content: 'theirs', id: 'abc201');
    expect(rows[0]['own'], isTrue);
    expect(rows[0]['history'], isTrue);
    expect(rows[1].containsKey('own'), isFalse);
  });

  test('a row nobody heard keeps its marks for the second offer', () {
    final rows = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => rows.add(r);
    addTearDown(() => WappDelivery.onPublish = null);
    WappDelivery.instance.asHistory('abc300');
    WappDelivery.instance.asOwn('abc300');
    // No engine yet (a profile switch, the app starting): not delivered.
    expect(
        WappDelivery.instance
            .deliverMessage(call: 'TG555666777', content: 'said', id: 'abc300'),
        XprsDelivery.noSubscriber);
    listening();
    expect(
        WappDelivery.instance
            .deliverMessage(call: 'TG555666777', content: 'said', id: 'abc300'),
        XprsDelivery.delivered);
    expect(rows.last['history'], isTrue);
    expect(rows.last['own'], isTrue);
  });

  test("a foreign conversation's history is asked of its bridge", () {
    final asked = <String>[];
    XprsRouter.instance.joinAccount(_Account(asked));
    addTearDown(() => XprsRouter.instance.leaveAccount('telegram'));
    expect(XprsFetch.instance.requestStation('tg1234567890h'), isTrue);
    expect(asked, ['TG1234567890H']);
  });

  group('topics a gateway was not there to see', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    late List<XprsPacket> aired;
    late String Function(String, {required String slot, required bool spread}) was;

    /// [group] states the Telegram address [addr] (6.3.3), said by its admin.
    void states(TestPerson admin, String group, String addr, {int ago = 60000}) =>
        XprsProfiles.instance.offer(
            group,
            XprsPacket.parse(XprsPublisher.composeIdentityStatement(
              call: group,
              idtype: 'telegram',
              values: [addr],
              ts: xprsNowTs(now - ago),
              signingKey: admin.d,
              key: admin.npub,
            )!)!);

    setUp(() {
      XprsGroups.instance.clear();
      aired = [];
      final c = XprsCommandCourier.instance;
      was = c.air;
      c.air = (w, {required slot, required spread}) {
        aired.add(XprsPacket.parse(w)!);
        return w;
      };
    });
    tearDown(() {
      XprsCommandCourier.instance.air = was;
      XprsGroups.instance.clear();
    });

    List<XprsPacket> asks() => [
          for (final p in aired)
            if (p.type == 'command' && p['cmd'] == 'ztopic') p
        ];

    test('each topic without a folder is said to the bot that is the gateway',
        () {
      final karma = TestPerson('X2KARM');
      final g = TestGroup.found(karma, nowMs: now - 3600000, ours: true);
      states(karma, g.call, 'TG1234567890H');
      // Topic 57 has its folder already.
      final f = TestGroup.found(karma, nowMs: now - 3500000, ours: true);
      states(karma, f.call, 'TG1234567890H57');
      final tg = XprsTelegram();
      tg.debugTopics('ch1234567890',
          {1: 'General', 57: 'Antennas', 88: 'Logistics', 91: 'Bulletins\nand news'});
      final a = asks();
      expect(a.map((p) => p['arg']), ['TG1234567890H88', 'TG1234567890H91'],
          reason: 'not General (the group itself), not a topic with a folder');
      expect(a.every((p) => p['d'] == 'X2KARM'), isTrue);
      expect(a.last['m'], 'Bulletins and news', reason: 'one line');
      // Read again (a reconnect, the group opened): nothing new is said.
      tg.debugTopics('ch1234567890',
          {1: 'General', 57: 'Antennas', 88: 'Logistics', 91: 'Bulletins and news'});
      expect(asks().length, 2);
    });

    // A folder made before Telegram said its title is "Topic <n>"; the
    // person whose account sees the title has it corrected, with nobody
    // asked (2026-12-22).
    test('a folder named otherwise than its topic is said again, to be renamed',
        () {
      final karma = TestPerson('X2KARM');
      final g = TestGroup.found(karma, nowMs: now - 3600000, ours: true);
      states(karma, g.call, 'TG1234567890H');
      final old = TestGroup.found(karma,
          nick: 'Topic 57', nowMs: now - 3500000, ours: true);
      states(karma, old.call, 'TG1234567890H57');
      final same = TestGroup.found(karma,
          nick: 'Logistics and food', nowMs: now - 3400000, ours: true);
      states(karma, same.call, 'TG1234567890H88');
      final tg = XprsTelegram();
      tg.debugTopics('ch1234567890', {
        1: 'General',
        57: 'Antennas',
        88: 'Logistics and food',
      });
      final a = asks();
      expect(a.map((p) => p['arg']), ['TG1234567890H57'],
          reason: 'not the folder whose name is the topic');
      expect(a.single['m'], 'Antennas');
    });

    test('nothing is said when no X5 states the group, or a person runs it',
        () {
      final tg = XprsTelegram();
      tg.debugTopics('ch1234567890', {1: 'General', 88: 'Logistics'});
      expect(asks(), isEmpty, reason: 'no X5 states it');
      final ana = TestPerson('X1ANA0');
      final g = TestGroup.found(ana, nowMs: now - 3600000, ours: true);
      states(ana, g.call, 'TG1234567890H');
      tg.debugTopics('ch1234567890', {1: 'General', 88: 'Logistics'});
      expect(asks(), isEmpty,
          reason: 'a person admin lists folders on their own device');
    });

    test('the group stated after its topics were read: said then', () async {
      final tg = XprsTelegram();
      final stop = tg.debugListenGroups();
      addTearDown(stop);
      tg.debugTopics('ch1234567890', {1: 'General', 88: 'Logistics'});
      expect(asks(), isEmpty);
      final karma = TestPerson('X2KARM');
      final g = TestGroup.found(karma, nowMs: now - 3600000, ours: true);
      await Future<void>.delayed(Duration.zero);
      expect(asks(), isEmpty, reason: 'founded, not yet stating the group');
      states(karma, g.call, 'TG1234567890H');
      await Future<void>.delayed(Duration.zero);
      expect(asks().map((p) => p['arg']), ['TG1234567890H88']);
    });
  });
}
