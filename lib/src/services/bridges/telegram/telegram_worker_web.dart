/*
 * No Telegram link in a browser: it has no raw sockets to reach a data
 * centre with (telegram_connect_web.dart).
 */
import 'package:mtproto/mtproto.dart' show AppInfo;

import 'telegram_link.dart';

Future<TelegramLink?> spawnTelegramLink(AppInfo info) async => null;
