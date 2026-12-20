/*
 * No Telegram archive in a browser (the bridge does not run there): the
 * same API, keeping nothing.
 */
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show MediaHolder, MediaMeta;

class TelegramArchivedMessage {
  const TelegramArchivedMessage({
    required this.chat,
    required this.id,
    required this.date,
    this.topic,
    this.author = '',
    this.authorName = '',
    this.text = '',
    this.replyTo,
    this.out = false,
    this.fileSha = '',
    this.wire = '',
    this.mid = '',
  });
  final String chat;
  final int id;
  final DateTime date;
  final int? topic;
  final String author;
  final String authorName;
  final String text;
  final int? replyTo;
  final bool out;
  final String fileSha;
  final String wire;
  final String mid;
}

class TelegramCleared {
  const TelegramCleared(this.freed, this.files, this.talk);
  final int freed;
  final int files;
  final List<(String, int?)> talk;
}

class TelegramArchive implements MediaHolder {
  TelegramArchive._(this.path);
  final String path;
  static const name = 'Telegram';
  static String newKey() => '';
  static String hexOf(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Map<String, int> drainCost() => const {};

  static Future<TelegramArchive> open(String path,
          {String? secret, required String signKey}) async =>
      TelegramArchive._(path);

  (String, int)? messageOf(String mid) => null;
  String? wireOf(String chat, int id) => null;
  Future<List<(int, String, bool)>> saidOf(String chat, int? topic,
          {int max = 50}) async =>
      const [];
  Future<List<(String, String, int, bool, int?)>> keptOf(String chat,
          int? topic, {int max = 30}) async =>
      const [];
  String? tokenOfTelegram(String tg) => null;
  (int, int) fileCount() => (0, 0);
  int messagesWith(String sha) => 0;
  List<Map<String, Object?>> messagesOf(String chat, {int max = 50}) =>
      const [];
  @override
  int? sizeOf(String key) => null;
  @override
  Uint8List? readRange(String key, int offset, int length) => null;
  @override
  MediaMeta? metaOf(String key) => null;
  Future<String?> keep({
    required String tg,
    required String ext,
    required String name,
    required String mime,
    required String path,
    String caption = '',
    List<String> tags = const [],
    required Future<bool> Function(Future<bool> Function(Uint8List part) onPart)
        source,
  }) async =>
      null;
  void noteMessage(TelegramArchivedMessage m) {}
  void noteChat(String chat, String kind, String title) {}
  void notePerson(String person, String name) {}
  Future<void> flush() async {}
  Future<Map<String, int>> storage({required int bigBytes}) async => const {};
  Future<TelegramCleared> clear(
          {int? filesOver,
          bool files = false,
          bool messages = false,
          bool everything = false,
          bool groups = false}) async =>
      const TelegramCleared(0, 0, []);
  Future<void> close() async {}
}
