// A group on Telegram that an XPRS group states, on a phone that is also
// logged in to Telegram (the owner's phone and Embaixada, 2026-12-24).
//
// Every message of such a group reaches the phone twice: from its own
// Telegram account, and from the group's gateway (a bot) over XPRS. The
// two are one message. What went wrong on the owner's phone, each a test
// here:
//
//  - their own words of three days before were announced as somebody
//    else's new message;
//  - a link had no preview: the phone's own copy has none, the gateway's
//    has, and the first to arrive won.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_link.dart';
import 'package:xprs_core/src/services/bridges/telegram/xprs_telegram.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/mesh/mesh_courier.dart';
import 'package:xprs_core/src/services/mesh/mesh_frame.dart';
import 'package:xprs_core/src/services/receive/packet_gateway.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_gateway_dedup.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_parts.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';
import 'telegram_cache_first_test.dart' show FakeLink, chatRows, turns;

const forumKey = 'ch2392110483';
final forum = TgPeer(PeerKind.channel, 2392110483, 2, 'Embaixada',
    isGroup: true, isForum: true);
final me = TgPeer(PeerKind.user, 980000001, 3, 'Owner Example', isSelf: true);
final pete = TgPeer(PeerKind.user, 1732000001, 1, 'Pete');

void main() {
  late Directory dir;
  late TestGroup general;
  late FakeLink link;
  late XprsTelegram tg;
  late List<Map<String, dynamic>> rows;

  setUp(() async {
    LogService.instance.onLine = (l) => print('log: $l');
    dir = Directory.systemTemp.createTempSync('tg_forum');
    XprsArchive.instance.selfCallsign = 'X1TEST';
    XprsGroups.instance.clear();
    XprsGatewayDedup.instance.debugReset();
    XprsIngest.onDeliver = (p, b) =>
        MeshCourier.instance.deliverXprs(MeshFrame.fromXprs(p), via: b);
    rows = chatRows();
    link = _OwnerLink()..answers = true;
    tg = XprsTelegram()
      ..pathOf = (() => '${dir.path}/telegram.zx')
      ..newLink = (() async => link)
      ..debugSession('{"dc":2}',
          peers: jsonEncode([forum.toJson(), me.toJson(), pete.toJson()]));
    final stop = tg.debugListenGroups();
    addTearDown(stop);
    await tg.debugResume();
    await turns(20,
        () => tg.state()['status'] == 'online' && tg.state().containsKey('archive_files'));
    // The owner chose the group for Chat.
    expect(tg.setShown('TG2392110483H', true), isNull);
    final now = DateTime.now().millisecondsSinceEpoch;
    final karma = TestPerson('X2KARM');
    general = TestGroup.found(karma, nowMs: now - 86400000 * 9, ours: true);
    XprsProfiles.instance.offer(
        general.call,
        XprsPacket.parse(XprsPublisher.composeIdentityStatement(
          call: general.call,
          idtype: 'telegram',
          values: const ['TG2392110483H'],
          ts: xprsNowTs(now - 86400000 * 8),
          signingKey: karma.d,
          key: karma.npub,
        )!)!);
    await turns();
  });
  tearDown(() async {
    await tg.debugClose();
    XprsIngest.onDeliver = null;
    XprsGroups.instance.clear();
    XprsArchive.instance.selfCallsign = '';
    dir.deleteSync(recursive: true);
  });

  /// What the gateway carries for a Telegram message, heard over XPRS.
  void fromGateway(String wire) => PacketGateway.instance.receiveInternet(
      'X2KARM', Uint8List.fromList(utf8.encode(wire)),
      bearer: 'rns');

  String ts(DateTime d) => xprsNowTs(d.millisecondsSinceEpoch);

  /// The rows of messages only (what a room shows).
  List<Map<String, dynamic>> said() =>
      [for (final r in rows) if (r['type'] == 'message') r];

  TgMessage mine(DateTime at, String text) => TgMessage(
      chat: forumKey,
      from: 'u980000001',
      id: 44679,
      date: at,
      text: text,
      out: true,
      replyTo: 44670);

  const long = 'It is a bridge, topics posted here appear there and '
      'vice-versa. Using the most recent betas you can map your XPRS '
      'callsign to your Telegram account so that the two are known as one '
      'person on both sides, and messages written on either side reach the '
      'other with your name, your picture and the replies in their place.';

  test('what I wrote on Telegram is mine, not somebody writing to me',
      () async {
    final at = DateTime.now().toUtc().subtract(const Duration(days: 3));
    link.emit(TgLinkMessage(mine(at, 'It is a bridge')));
    await turns();
    expect(said(), hasLength(1));
    expect(said().single['to'], general.call);
    expect(said().single['own'], isTrue,
        reason: 'the person wrote it: their side, no ring');
  });

  test('the gateway copy of my own words is mine too, days later, in parts',
      () async {
    final at = DateTime.now().toUtc().subtract(const Duration(days: 3));
    link.emit(TgLinkMessage(mine(at, long)));
    await turns();
    final first = said().single;
    // The gateway knew what it answers (r:), this device did not: another
    // identifier for the same message, replayed by an archive, in parts.
    final whole = XprsPacket.parse('t:message f:TG980000001 d:${general.call} '
        'ts:${ts(at)} r:7f9e58 zmid:2392110483-44679 m:$long via:X2KARM')!;
    final parts = xprsPartsOf(whole);
    expect(parts.length, greaterThan(1), reason: 'the case is a split one');
    for (final w in parts) {
      fromGateway(w);
    }
    await turns();
    final after = said().skip(1).toList();
    expect(after, hasLength(1), reason: 'the parts joined, said once');
    expect(after.single['id'], isNot(first['id']));
    expect(after.single['own'], isTrue,
        reason: 'my account wrote it, whoever carried it');
    expect(after.single['replaces'], first['id'],
        reason: 'one message in the room, not two');
  });

  test('the gateway copy of my words is mine with no copy of my own here',
      () async {
    final at = DateTime.now().toUtc().subtract(const Duration(days: 3));
    fromGateway('t:message f:TG980000001 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44679 m:It is a bridge via:X2KARM');
    await turns();
    expect(said().single['own'], isTrue);
    expect(said().single.containsKey('replaces'), isFalse);
    // And somebody else's stays somebody else's.
    fromGateway('t:message f:TG1732000001 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44680 m:hello via:X2KARM');
    await turns();
    expect(said().last.containsKey('own'), isFalse);
  });

  test('an account four of my callsigns state is mine with no login here',
      () async {
    // Not this device's account: only what the callsigns say counts.
    final now = DateTime.now().millisecondsSinceEpoch;
    final keys = <String, Uint8List>{};
    final before = XprsProfiles.instance.keyResolver;
    XprsProfiles.instance.keyResolver =
        (c) => keys[c] ?? XprsArchive.instance.keyResolver?.call(c);
    addTearDown(() => XprsProfiles.instance.keyResolver = before);
    void states(String call) {
      final p = TestPerson(call);
      keys[call] = p.pub;
      XprsProfiles.instance.offer(
          call,
          XprsPacket.parse(XprsPublisher.composeIdentityStatement(
            call: call,
            idtype: 'telegram',
            values: const ['TG555000111'],
            ts: xprsNowTs(now - 86400000),
            signingKey: p.d,
            key: p.npub,
          )!)!);
    }

    for (final c in ['X1AAA1', 'X1BBB2', 'X1CCC3']) {
      states(c);
    }
    expect(WappDelivery.isOwnForeign('TG555000111'), isFalse,
        reason: 'other people state it, not this station');
    states('X1TEST');
    expect(WappDelivery.personOf('TG555000111'), isNull,
        reason: 'four holders: no one name for it');
    expect(WappDelivery.isOwnForeign('TG555000111'), isTrue);
    final at = DateTime.now().toUtc().subtract(const Duration(days: 3));
    fromGateway('t:message f:TG555000111 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44679 m:It is a bridge via:X2KARM');
    await turns();
    expect(said().single['own'], isTrue);
  });

  TgMessage link1(DateTime at) => TgMessage(
      chat: forumKey,
      from: 'u1732000001',
      id: 44806,
      date: at,
      text: 'https://x.com/a/status/1',
      out: false,
      media: 'webpage');

  test('a link: my copy has no card, the gateway copy with one replaces it',
      () async {
    final at = DateTime.now().toUtc().subtract(const Duration(minutes: 1));
    link.emit(TgLinkMessage(link1(at)));
    await turns();
    final bare = said().single;
    expect(bare['packet']['m'], 'https://x.com/a/status/1');
    fromGateway('t:message f:TG1732000001 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44806 m:https://x.com/a/status/1  > A on X — words '
        'via:X2KARM');
    await turns();
    expect(said(), hasLength(2), reason: 'the copy with the card gets in');
    expect(said().last['packet']['m'], contains('A on X'));
    expect(said().last['replaces'], bare['id']);
    expect(said().last.containsKey('own'), isFalse);
    // Heard again (another archive replays it): nothing more.
    fromGateway('t:message f:TG1732000001 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44806 m:https://x.com/a/status/1  > A on X — words '
        'via:X2KARM,X3ABCD');
    await turns();
    expect({for (final r in said()) r['id']}, hasLength(2),
        reason: 'the same packet again, which a room keeps once');
  });

  test('a link: the gateway copy first, then mine adds nothing', () async {
    final at = DateTime.now().toUtc().subtract(const Duration(minutes: 1));
    fromGateway('t:message f:TG1732000001 d:${general.call} ts:${ts(at)} '
        'zmid:2392110483-44806 m:https://x.com/a/status/1  > A on X — words '
        'via:X2KARM');
    await turns();
    expect(said(), hasLength(1));
    link.emit(TgLinkMessage(link1(at)));
    await turns();
    expect(said(), hasLength(1), reason: 'the bare copy does not come after');
    expect(said().single['packet']['m'], contains('A on X'));
  });

  test('what the device keeps of the group, said again, is history', () async {
    final at = DateTime.now().toUtc().subtract(const Duration(hours: 5));
    link.emit(TgLinkMessage(TgMessage(
        chat: forumKey,
        from: 'u1732000001',
        id: 44700,
        date: at,
        text: 'said this morning',
        out: false)));
    await turns();
    expect(said().single.containsKey('history'), isFalse, reason: 'live');
    final id = said().single['id'];
    // The archive writes its rows once per burst (2 s).
    await turns(1, () => false);
    // Switched off and on: Chat dropped the room and is handed it again.
    expect(tg.setShown('TG2392110483H', false), isNull);
    rows.clear();
    expect(tg.setShown('TG2392110483H', true), isNull);
    await turns(20, () => said().isNotEmpty);
    expect(said().single['id'], id);
    expect(said().single['history'], isTrue,
        reason: 'said hours ago: no ring, not unread');
  });
}

/// A link whose account is [me].
class _OwnerLink extends FakeLink {
  @override
  Future<int?> start() async {
    calls.add('start');
    return 980000001;
  }
}
