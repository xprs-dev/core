// The Telegram bridge's own archive: one zx file with its conversations
// and files (telegram_archive_io.dart). None in a browser.
export 'telegram_archive_web.dart' if (dart.library.io) 'telegram_archive_io.dart';
