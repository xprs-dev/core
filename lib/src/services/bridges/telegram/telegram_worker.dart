/*
 * Where the Telegram client runs: on the `tg-link` worker isolate natively,
 * nowhere on the web (telegram_link.dart).
 */
export 'telegram_worker_web.dart' if (dart.library.io) 'telegram_worker_io.dart';
