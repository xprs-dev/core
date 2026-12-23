/// A command whose fields only the station it is for can read (XPRS.md 11.4,
/// 11.10): a private key or a WiFi password travels in one.
///
/// It is never kept: not in an archive, which serves what it holds and hands
/// it to other archives, and not in a log. Asked at each of those doors.
library;

import 'xprs_packet.dart';

bool xprsIsSealedCommand(XprsPacket p) => p.type == 'command' && p.has('x');
