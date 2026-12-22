// Seeds a desktop test profile's Telegram store with made-up chats and
// messages, through the real bridge and a fake link, then switches Telegram
// off so the desktop never tries the made-up session. For screenshots of the
// switch and of a Telegram room opened from the device alone.
//
//   dart run tool/scratch/tg_seed_demo.dart <xprs data folder> <profile id> <callsign>
// (the data folder is <home>/.local/share/xprs; the app must not be running)
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_link.dart';
import 'package:xprs_core/src/services/bridges/telegram/xprs_telegram.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/profile/device_key_store.dart';
import 'package:xprs_core/src/profile/profile_keyring.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';

class _Link implements TelegramLink {
  final _e = StreamController<Object>.broadcast();
  void emit(Object e) => _e.add(e);
  @override
  Stream<Object> get events => _e.stream;
  @override
  Future<void> connect({String? session, String? peers, int homeDc = 2}) async {}
  @override
  Future<int?> start() async => 424242;
  @override
  void setShown(Set<String> keys) {}
  @override
  Future<List<TgPeer>> contacts() async => const [];
  @override
  Future<List<(TgPeer, TgMessage?)>> dialogs({int limit = 100}) async => const [];
  @override
  Future<List<TgMessage>> history(String chat, {int limit = 30, int? topic}) async =>
      const [];
  @override
  Future<List<TgTopic>> forumTopics(String chat) async => const [];
  @override
  Future<Uint8List?> photo(String key) async => null;
  @override
  Future<bool> downloadTo(TgFile f, Future<bool> Function(Uint8List) p) async => false;
  @override
  Future<LoginStep> qrLogin() => Completer<LoginStep>().future;
  @override
  Future<String> sendCode(String phone) => Completer<String>().future;
  @override
  Future<LoginStep> signIn(String code) => Completer<LoginStep>().future;
  @override
  Future<LoginStep> checkPassword(String p) => Completer<LoginStep>().future;
  @override
  Future<int?> send(String chat, String text, {int? replyTo, int? topic}) async => null;
  @override
  Future<(Uint8List, String)?> emojiPicture(int id) async => null;
  @override
  Future<TgMessage?> message(String chat, int msg) async => null;
  @override
  Future<void> logOut() async {}
  @override
  Future<void> close() async {}
}

Future<void> main(List<String> args) async {
  final root = args[0], pid = args[1], self = args[2];
  final dir = "$root/devices/$pid";
  setStorageRootForTest(root);
  // Unlocked as the desktop does it, from the device key cache.
  final keys = await DeviceKeyStore.instance.readCachedKeys(pid);
  if (keys == null) throw StateError('no cached keys for $pid');
  ProfileKeyring.instance.putKeys(pid, keys);
  XprsArchive.instance.selfCallsign = self;
  final me = TgPeer(PeerKind.user, 424242, 1, 'Sam Rivera', isSelf: true);
  final lena = TgPeer(PeerKind.user, 5551001, 11, 'Lena Hoffmann',
      username: 'lenah', isContact: true);
  final club = TgPeer(PeerKind.channel, 7712001, 22, 'Hilltop Radio Club',
      isGroup: true);
  final omar = TgPeer(PeerKind.user, 5551002, 12, 'Omar Haddad');
  final peers = [me, lena, club, omar];
  final link = _Link();
  final tg = XprsTelegram()
    ..pathOf = (() => '$dir/telegram.zx')
    ..newLink = (() async => link);
  tg.debugSession('{"dc":2}', peers: jsonEncode([for (final p in peers) p.toJson()]));
  tg.setShown('TG7712001H', true);
  await tg.debugResume();
  for (var i = 0;
      i < 300 &&
          (tg.state()['status'] != 'online' ||
              !tg.state().containsKey('archive_files'));
      i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  final t0 = DateTime.utc(2026, 12, 20, 8, 0);
  var id = 100;
  TgMessage m(TgPeer chat, TgPeer from, String text, int minutes,
          {bool out = false}) =>
      TgMessage(
          chat: chat.key,
          from: from.key,
          id: id++,
          date: t0.add(Duration(minutes: minutes)),
          text: text,
          out: out);
  final talk = [
    m(lena, lena, 'Morning! Are you coming to the field day on Saturday?', 0),
    m(lena, me, 'Yes, I will bring the 20 m dipole and the battery box.', 4, out: true),
    m(lena, lena, 'Great. We start at 9 at the north car park.', 6),
    m(lena, me, 'See you there.', 7, out: true),
    m(club, omar, 'The repeater on the hill is back on the air after the storm.', 20),
    m(club, lena, 'Thanks Omar, I can hear it clearly from town now.', 23),
    m(club, omar, 'Net tonight at 20:00 local, same frequency as usual.', 31),
    m(club, me, 'I will check in from the car.', 35, out: true),
  ];
  for (final x in talk) {
    link.emit(TgLinkMessage(x));
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await tg.act({'action': 'telegram.enable', 'on': false});
  print('state: ${jsonEncode(tg.state())}');
  await tg.debugClose();
  print('seeded ${talk.length} messages in $dir');
  exit(0);
}
