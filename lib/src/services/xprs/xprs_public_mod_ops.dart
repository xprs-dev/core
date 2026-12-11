// A removal in the public rooms by this station's own person (XPRS.md
// 10.10.3): the half of [XprsPublicModerators] that needs the profile's key
// and the transmitter. A wapp asks through the host (the Chat does, with the
// verbs it already uses for a closed group's moderators); what a removal
// looks like on a screen is the wapp's.
import 'dart:async';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import 'xprs_archive.dart';
import 'xprs_open_group_mods.dart';
import 'xprs_packet.dart';
import 'xprs_public_moderators.dart';
import 'xprs_publisher.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart' show xprsNowTs;

class XprsPublicModOps {
  XprsPublicModOps._();

  static BigInt? _keyOf;
  static Uint8List? _key;

  /// This profile's key, worked out once per profile (a curve operation).
  static Uint8List? _mine() {
    final d = xprsProfileScalar();
    if (d == null) return null;
    if (_keyOf != d) {
      _key = XprsCrypto.publicKeyXOnly(d);
      _keyOf = d;
    }
    return _key;
  }

  /// True when this profile's key is on the published list now.
  static bool get listed {
    XprsPublicModerators.instance.wanted();
    final k = _mine();
    return k != null && XprsPublicModerators.instance.lists(k);
  }

  /// Remove [messageId] from the public rooms. Null when done (the archive
  /// drops it, the act is aired); otherwise why not. An unlisted key signs
  /// nothing: the act would be ignored by everybody, this station included.
  static String? remove(String messageId, {int? nowMs}) {
    final id = messageId.trim().toLowerCase();
    final d = xprsProfileScalar();
    if (d == null) return 'no profile open';
    if (!listed) return 'not a moderator of the public rooms';
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final raw = _packet({
      't': 'moderate',
      'f': me,
      'ts': xprsNowTs(nowMs),
      'r': id,
      'remove': 'message',
    });
    if (me.isEmpty || raw == null || !XprsPublicModerators.shaped(raw)) {
      return 'not a message identifier';
    }
    final p = xprsSign(raw, d);
    // Our own archive and screens move now: the packet is not coming back.
    if (XprsArchive.instance.publicOutOfReach(id)) {
      return 'only a message in the public rooms';
    }
    if (!XprsPublicModerators.instance.offer(p, nowMs: nowMs)) {
      return 'not a moderator of the public rooms';
    }
    XprsArchive.instance.purgePublic(id);
    unawaited(XprsPublisher.instance.publishWire(p.encode(), verbatim: true));
    return null;
  }

  /// [keys] as a packet, or null when a value would not make one (a space
  /// in an identifier or a name).
  static XprsPacket? _packet(Map<String, String?> keys) {
    try {
      return XprsPacket.of(keys);
    } on ArgumentError {
      return null;
    }
  }
}

/// The acts this station's own person makes in an open group (XPRS.md
/// 10.10.4): removing a message, naming a moderator, dismissing one. Signed
/// with the profile's key, applied here at once and aired as the group's
/// record. A wapp asks through the host, with the closed-group verbs and the
/// group's name.
class XprsOpenGroupOps {
  XprsOpenGroupOps._();

  /// What this profile is in [group]: 4 a published moderator, 3 a
  /// moderator of the group, 0 nobody.
  static int roleOf(String group) {
    if (XprsPublicModOps.listed) return 4;
    final me = XprsArchive.instance.selfCallsign;
    return XprsOpenGroupMods.instance.isMod(group, me) ? 3 : 0;
  }

  static String? _act(String group, Map<String, String?> body, {int? nowMs}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final d = xprsProfileScalar();
    if (d == null) return 'no profile open';
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final raw = XprsPublicModOps._packet({
      't': 'moderate',
      'f': me,
      'd': g,
      'ts': xprsNowTs(nowMs),
      ...body,
    });
    if (me.isEmpty || raw == null || XprsOpenGroupMods.groupOf(raw) != g) {
      return 'not an act of an open group';
    }
    if (roleOf(g) == 0) return 'not a moderator of $g';
    final p = xprsSign(raw, d);
    if (!p.fits) return 'the act does not fit one packet';
    // Our own record and screens move now: the packet is not coming back.
    XprsOpenGroupMods.instance.offer(p);
    unawaited(XprsPublisher.instance.publishWire(p.encode(), verbatim: true));
    return null;
  }

  /// Remove the message [id] from [group]. Null when done, else why not.
  static String? remove(String group, String id, {int? nowMs}) =>
      _act(group, {'r': id.trim().toLowerCase(), 'remove': 'message'},
          nowMs: nowMs);

  /// Make [call] a moderator of [group].
  static String? appoint(String group, String call, {int? nowMs}) => _act(
      group,
      {'grant': call.split('-').first.trim().toUpperCase(), 'role': 'mod'},
      nowMs: nowMs);

  /// Dismiss [call] from [group]'s moderators. On success [gone] is filled
  /// with the moderators who lost the role with them (their line): the ones
  /// the dismissing moderator owes a word to.
  static String? dismiss(String group, String call,
      {List<String>? gone, int? nowMs}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final c = call.split('-').first.trim().toUpperCase();
    final roster = XprsOpenGroupMods.instance.rosterOf(g);
    if (!roster.mods.containsKey(c)) return '$c is not a moderator of $g';
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    if (!XprsPublicModOps.listed && !roster.lineOf(me).contains(c)) {
      return 'only who appointed them, or a moderator of the public rooms';
    }
    final line = roster.lineOf(c);
    final why = _act(g, {'revoke': c}, nowMs: nowMs);
    if (why == null) gone?.addAll(line);
    return why;
  }
}
