/*
 * The socket a Telegram session runs over: TCP to the data centre, natively;
 * nothing on the web, where there are no raw sockets.
 */
export 'telegram_connect_web.dart' if (dart.library.io) 'telegram_connect_io.dart';
