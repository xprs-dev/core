// The Telegram bridge never makes Chat wait for Telegram (2026-12-20).
//
// A Telegram room took one to two minutes to show anything on the owner's
// phone: opening it handed over nothing until the account had connected,
// fetched its contacts, its 100 recent chats, every picture and every
// group's topics, and a message with a picture waited for its download.
// These tests drive the bridge with a fake link that records every call
// and answers only when told, so "the device first, Telegram after" is
// checked, not hoped for. Each one failed against the bridge before.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_link.dart';
import 'package:xprs_core/src/services/bridges/telegram/xprs_telegram.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/log_service.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_command_courier.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';
import 'support/main_budget.dart';

/// A link that records what it was asked, and answers only what a test
/// lets it: by default it connects and then never answers anything, as a
/// phone with no network.
class FakeLink implements TelegramLink {
  final calls = <String>[];
  final _events = StreamController<Object>.broadcast();
  bool answers = false;
  final never = Completer<Never>();
  List<TgMessage> historyGives = const [];
  Completer<bool>? download;
  Set<String> shown = {};

  void emit(Object e) => _events.add(e);

  Future<T> _maybe<T>(String what, T Function() answer) {
    calls.add(what);
    return answers ? Future.value(answer()) : never.future;
  }

  @override
  Stream<Object> get events => _events.stream;
  @override
  Future<void> connect({String? session, String? peers, int homeDc = 2}) async =>
      calls.add('connect');
  @override
  Future<int?> start() => _maybe('start', () => 1);
  @override
  void setShown(Set<String> keys) => shown = {...keys};
  @override
  Future<List<TgPeer>> contacts() => _maybe('contacts', () => const []);
  @override
  Future<List<(TgPeer, TgMessage?)>> dialogs({int limit = 100}) =>
      _maybe('dialogs', () => const []);
  @override
  Future<List<TgMessage>> history(String chat, {int limit = 30, int? topic}) =>
      _maybe('history $chat', () => historyGives);
  @override
  Future<List<TgTopic>> forumTopics(String chat) =>
      _maybe('topics $chat', () => const []);
  @override
  Future<void> react(String chat, int msg, String emoji) async =>
      calls.add('react $chat $msg $emoji');
  @override
  Future<Uint8List?> photo(String key) => _maybe('photo $key', () => null);
  @override
  Future<bool> downloadTo(TgFile f, Future<bool> Function(Uint8List) onPart) {
    calls.add('download');
    return (download ??= Completer<bool>()).future;
  }

  @override
  Future<LoginStep> qrLogin() => never.future;
  @override
  Future<String> sendCode(String phone) => never.future;
  @override
  Future<LoginStep> signIn(String code) => never.future;
  @override
  Future<LoginStep> checkPassword(String password) => never.future;
  @override
  Future<int?> send(String chat, String text, {int? replyTo, int? topic}) =>
      _maybe('send $chat', () => 9);
  @override
  Future<(Uint8List, String)?> emojiPicture(int emojiId) =>
      _maybe('emoji', () => null);
  @override
  Future<TgMessage?> message(String chat, int msg) => _maybe('message', () => null);
  @override
  Future<void> logOut() async => calls.add('logOut');
  @override
  Future<void> close() async => calls.add('close');
}

/// A link to a Telegram that cannot be reached until [refuse] is cleared.
class RefusingLink extends FakeLink {
  bool refuse = true;
  @override
  Future<void> connect({String? session, String? peers, int homeDc = 2}) async {
    calls.add('connect');
    if (refuse) throw StateError('Connection refused (test)');
  }
}

const ann = 'u555666777';
final annPeer = TgPeer(PeerKind.user, 555666777, 1, 'Ann Example');
final mePeer = TgPeer(PeerKind.user, 1, 3, 'Me Example', isSelf: true);
final groupPeer = TgPeer(PeerKind.channel, 1234567890, 2, 'Valley Radio',
    isGroup: true);

TgMessage said(String chat, int id, String text, {TgFile? file}) => TgMessage(
    chat: chat,
    from: chat == ann ? ann : ann,
    id: id,
    date: DateTime.utc(2026, 12, 20, 10, 0, id % 60),
    text: text,
    out: false,
    media: file == null ? null : 'photo',
    file: file);

/// Chat's engine, listening; the rows it was handed, in order.
List<Map<String, dynamic>> chatRows() {
  final rows = <Map<String, dynamic>>[];
  WappEventBroker.instance.registerEngine('chat-cache-test');
  WappEventBroker.instance.subscribe('chat-cache-test', rxTopicFor('message'));
  WappDelivery.onPublish = (t, r) => rows.add(r);
  addTearDown(() {
    WappEventBroker.instance.unregisterEngine('chat-cache-test');
    WappDelivery.onPublish = null;
  });
  return rows;
}

/// Lets the bridge and its archive worker run: [n] turns, then real time
/// until [until] holds (at most 3 s).
Future<void> turns([int n = 20, bool Function()? until]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  final sw = Stopwatch()..start();
  while (until != null && !until() && sw.elapsedMilliseconds < 3000) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

bool archiveOpen(XprsTelegram tg) => tg.state().containsKey('archive_files');

void main() {
  late Directory dir;
  setUp(() {
    LogService.instance.onLine = (l) => print('log: $l');
    dir = Directory.systemTemp.createTempSync('tg_cache');
    XprsArchive.instance.selfCallsign = 'X1TEST';
  });
  tearDown(() {
    XprsArchive.instance.selfCallsign = '';
    dir.deleteSync(recursive: true);
  });

  /// A bridge on this test's folder, with [link] for every connection.
  XprsTelegram bridge(FakeLink link) => XprsTelegram()
    ..pathOf = (() => '${dir.path}/telegram.zx')
    ..newLink = (() async => link);

  /// A first run: logged in, Ann and the group known, [n] messages of Ann
  /// received and kept, then the app closed.
  Future<void> firstRun({int n = 5}) async {
    final link = FakeLink()..answers = true;
    final tg = bridge(link)
      ..debugSession('{"dc":2}',
          peers: jsonEncode(
              [annPeer.toJson(), groupPeer.toJson(), mePeer.toJson()]));
    await tg.debugResume();
    await turns(20,
        () => tg.state()['status'] == 'online' && archiveOpen(tg));
    for (var i = 1; i <= n; i++) {
      link.emit(TgLinkMessage(said(ann, i, 'message $i')));
    }
    await turns();
    await tg.debugClose();
  }

  test('switched off: no link is made, and it stays off after a restart',
      () async {
    await firstRun(n: 1);
    var made = 0;
    final link = FakeLink();
    XprsTelegram off() => bridge(link)
      ..newLink = (() async {
        made++;
        return link;
      });
    final tg = off();
    expect(await tg.act({'action': 'telegram.enable', 'on': false}), isNull);
    expect(tg.state()['enabled'], isFalse);
    expect(tg.state()['linked'], isTrue, reason: 'still logged in');
    await tg.debugClose();
    final again = off();
    await again.debugResume();
    expect(made, 0, reason: 'switched off, nothing talks to Telegram');
    expect(again.state()['status'], 'off');
    await again.act({'action': 'telegram.enable', 'on': true});
    await turns(20, () => made == 1);
    expect(made, 1);
    await again.debugClose();
  });

  test('opening a room hands Chat what the device keeps, with no network',
      () async {
    await firstRun();
    final rows = chatRows();
    final link = FakeLink(); // connects, then never answers
    final tg = bridge(link);
    await tg.debugResume();
    await turns(20, () => archiveOpen(tg));
    final budget = MainBudget.start();
    final sw = Stopwatch()..start();
    expect(tg.debugOpen('TG555666777'), isTrue,
        reason: 'answered before Telegram connected');
    while (rows.isEmpty && sw.elapsedMilliseconds < 2000) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(rows, isNotEmpty);
    expect(sw.elapsedMilliseconds, lessThan(100),
        reason: 'the first cached message reached Chat after '
            '${sw.elapsedMilliseconds} ms');
    await turns(40, () => rows.length >= 5);
    expect(rows.length, 5);
    final held = await budget.stop();
    print('opening a room: $held');
    expect(held.longestMs, lessThan(100),
        reason: 'opening a room held the isolate: $held');
    expect(link.calls.where((c) => c.startsWith('history')), isEmpty,
        reason: 'nothing asked of Telegram while it is not connected');
    expect(link.calls.where((c) => c == 'contacts' || c == 'dialogs'), isEmpty);
    await tg.debugClose();
  });

  test('no network: offline, not logged out; rooms open; back when the uplink is',
      () async {
    await firstRun(n: 3);
    final rows = chatRows();
    final link = RefusingLink()..answers = true;
    final up = StreamController<void>.broadcast();
    var made = 0;
    final tg = bridge(link)
      ..reachable = (() => up.stream)
      ..newLink = (() async {
        made++;
        return link;
      });
    await tg.debugResume();
    await turns(20, () => tg.state()['status'] == 'offline' && archiveOpen(tg));
    final st = tg.state();
    expect(st['status'], 'offline', reason: 'a refused connection is offline');
    expect(st['linked'], isTrue, reason: 'still logged in');
    expect(st.containsKey('error'), isFalse, reason: 'nothing for the person to fix');
    expect(st['name'], 'Me Example', reason: 'who we are, from what is kept');
    expect(tg.debugOpen('TG555666777'), isTrue);
    await turns(40, () => rows.length >= 3);
    expect(rows.length, 3, reason: 'the device opens its rooms offline');
    final peeked = await tg.peek('TG555666777');
    expect([for (final r in peeked) r['text']],
        ['message 1', 'message 2', 'message 3'],
        reason: 'the preview page reads what is kept, oldest first');
    expect(peeked.first['from'], 'Ann Example');
    final tries = made;
    link.refuse = false;
    up.add(null); // an internet uplink came up
    await turns(40, () => tg.state()['status'] == 'online');
    expect(tg.state()['status'], 'online');
    expect(made, tries + 1, reason: 'one more connection, on the event');
    await up.close();
    await tg.debugClose();
  });

  test('messages arriving while the archive opens are kept for offline',
      () async {
    final link = FakeLink()..answers = true;
    final tg = bridge(link)
      ..debugSession('{"dc":2}',
          peers: jsonEncode([annPeer.toJson(), groupPeer.toJson()]));
    await tg.debugResume();
    // A real link speaks only once connected.
    while (!link.calls.contains('connect')) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(archiveOpen(tg), isFalse, reason: 'the race this test is about');
    for (var i = 1; i <= 4; i++) {
      link.emit(TgLinkMessage(said(ann, i, 'early $i')));
    }
    await turns(40, () => archiveOpen(tg));
    await turns();
    await tg.debugClose();
    final offline = bridge(RefusingLink());
    await offline.debugResume();
    await turns(20, () => archiveOpen(offline));
    final kept = await offline.peek('TG555666777');
    expect([for (final r in kept) r['text']],
        ['early 1', 'early 2', 'early 3', 'early 4'],
        reason: 'every early message was kept, to open with no network');
    await offline.debugClose();
  });

  test('switched off, the device still opens its rooms', () async {
    await firstRun(n: 3);
    final rows = chatRows();
    final link = FakeLink();
    final tg = bridge(link);
    await tg.act({'action': 'telegram.enable', 'on': false});
    await tg.debugResume();
    await turns(20, () => archiveOpen(tg));
    tg.debugOpen('TG555666777');
    await turns(40, () => rows.length >= 3);
    expect(rows.length, 3);
    expect(link.calls, isEmpty);
    await tg.debugClose();
  });

  test('opening a room again in the same run hands over nothing again',
      () async {
    await firstRun(n: 4);
    final rows = chatRows();
    final tg = bridge(FakeLink());
    await tg.debugResume();
    await turns(20, () => archiveOpen(tg));
    tg.debugOpen('TG555666777');
    await turns(40, () => rows.length >= 4);
    expect(rows.length, 4);
    tg.debugOpen('TG555666777');
    await turns(40);
    expect(rows.length, 4, reason: 'the same room opened twice');
    await tg.debugClose();
  });

  test('a message with a picture is in Chat before its picture is', () async {
    final rows = chatRows();
    final link = FakeLink()..answers = true;
    final tg = bridge(link)
      ..debugSession('{"dc":2}', peers: jsonEncode([annPeer.toJson()]));
    await tg.debugResume();
    await turns(20,
        () => tg.state()['status'] == 'online' && archiveOpen(tg));
    link.emit(TgLinkMessage(said(ann, 9, 'look',
        file: TgFile.described(kind: 'photo', id: 4, size: 50000))));
    await turns(40, () => link.calls.contains('download') && rows.isNotEmpty);
    expect(link.calls, contains('download'));
    expect(rows, isNotEmpty,
        reason: 'the words came without waiting for the picture');
    link.download!.complete(false);
    await tg.debugClose();
  });

  test('2,000 updates and a busy room never hold the isolate long', () async {
    await firstRun(n: 50);
    final rows = chatRows();
    final link = FakeLink()..answers = true;
    final tg = bridge(link);
    await tg.debugResume();
    await turns(20,
        () => tg.state()['status'] == 'online' && archiveOpen(tg));
    // Warm the code once, as a phone runs it compiled (performance.md 8.32).
    tg.debugOpen('TG555666777');
    await turns(200);
    final budget = MainBudget.start();
    final many = [
      for (var i = 0; i < 2000; i++)
        TgPeer(PeerKind.user, 7000000 + i, 1, 'Person $i').toJson()
    ];
    link.emit(TgLinkPeers(many));
    for (var i = 100; i < 300; i++) {
      link.emit(TgLinkMessage(said(ann, i, 'live $i')));
      if (i % 10 == 0) await Future<void>.delayed(Duration.zero);
    }
    await turns(400);
    final r = await budget.stop();
    expect(rows.length, greaterThanOrEqualTo(200));
    // On the desktop under the JIT; a phone is about ten times slower, so
    // the phone bench (app/tool/bench_main_isolate.py) holds it to 100 ms.
    print('main isolate: $r');
    expect(r.longestMs, lessThan(60), reason: '$r');
    await tg.debugClose();
  });

  // Somebody makes a group on Telegram and adds Karma: its topics become
  // folders though they never chose the group for Chat (2026-12-23).
  test('a group just bridged has its topics read and said, shown or not', () async {
    XprsGroups.instance.clear();
    final said = <XprsPacket>[];
    final was = XprsCommandCourier.instance.air;
    XprsCommandCourier.instance.air = (w, {required slot, required spread}) {
      said.add(XprsPacket.parse(w)!);
      return w;
    };
    addTearDown(() {
      XprsCommandCourier.instance.air = was;
      XprsGroups.instance.clear();
    });
    final forum = TgPeer(PeerKind.channel, 6023590805, 2, 'XPRS test 2',
        isGroup: true, isForum: true);
    final link = _TopicsLink()..answers = true;
    final tg = bridge(link)
      ..debugSession('{"dc":2}',
          peers: jsonEncode([forum.toJson(), mePeer.toJson()]));
    final stop = tg.debugListenGroups();
    addTearDown(stop);
    await tg.debugResume();
    await turns(20, () => tg.state()['status'] == 'online');
    expect(link.calls.where((c) => c.startsWith('topics')), isEmpty,
        reason: 'not chosen for Chat, not bridged');
    final now = DateTime.now().millisecondsSinceEpoch;
    final karma = TestPerson('X2KARM');
    final g = TestGroup.found(karma, nowMs: now - 60000, ours: true);
    XprsProfiles.instance.offer(
        g.call,
        XprsPacket.parse(XprsPublisher.composeIdentityStatement(
          call: g.call,
          idtype: 'telegram',
          values: const ['TG6023590805H'],
          ts: xprsNowTs(now - 1000),
          signingKey: karma.d,
          key: karma.npub,
        )!)!);
    await turns(20, () => said.any((p) => p['cmd'] == 'ztopic'));
    final asks = [for (final p in said) if (p['cmd'] == 'ztopic') p];
    expect(asks.single['arg'], 'TG6023590805H7');
    expect(asks.single['m'], 'Notícias do bairro');
    expect(asks.single['zicon'], '7322096,5434144690511290129');
    await tg.debugClose();
  });

  // Liked in the XPRS group: the person's own account likes it on Telegram.
  test('a like in a bridged group is the account own reaction there', () async {
    XprsGroups.instance.clear();
    addTearDown(XprsGroups.instance.clear);
    XprsArchive.instance.init('${dir.path}/words.zx');
    addTearDown(XprsArchive.instance.close);
    final forum = TgPeer(PeerKind.channel, 6023590806, 2, 'XPRS test 2', isGroup: true);
    final link = FakeLink()..answers = true;
    final tg = bridge(link)
      ..debugSession('{"dc":2}', peers: jsonEncode([forum.toJson(), mePeer.toJson()]));
    await tg.debugResume();
    await turns(20, () => tg.state()['status'] == 'online');
    final now = DateTime.now().millisecondsSinceEpoch;
    final karma = TestPerson('X2KARM');
    final g = TestGroup.found(karma, nowMs: now - 60000, ours: true);
    XprsProfiles.instance.offer(
        g.call,
        XprsPacket.parse(XprsPublisher.composeIdentityStatement(
          call: g.call, idtype: 'telegram', values: const ['TG6023590806H'],
          ts: xprsNowTs(now - 1000), signingKey: karma.d, key: karma.npub,
        )!)!);
    final words = XprsPacket.parse('t:message f:TG512345678 d:${g.call} '
        'ts:${xprsNowTs(now)} zmid:6023590806-41 m:hello via:X2KARM')!;
    XprsArchive.instance.admit(words, bearer: 'local', own: true);
    XprsArchive.instance.flush();
    expect(tg.debugReact(g.call, xprsIdentifier(words), false), isTrue);
    expect(tg.debugReact(g.call, xprsIdentifier(words), true), isTrue);
    expect(tg.debugReact(g.call, 'ffffff', false), isFalse, reason: 'nothing there');
    await turns(5, () => false);
    expect(link.calls.where((c) => c.startsWith('react')),
        ['react ch6023590806 41 ${XprsTelegram.likeEmoji}', 'react ch6023590806 41 ']);
    await tg.debugClose();
  });
}

class _TopicsLink extends FakeLink {
  @override
  Future<List<TgTopic>> forumTopics(String chat) => _maybe(
      'topics $chat',
      () => const [
            TgTopic(1, 'General', 7322096, null),
            TgTopic(7, 'Notícias do bairro', 7322096, 5434144690511290129),
          ]);
}
