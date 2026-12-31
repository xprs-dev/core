/*
 * xprs_bot_groups.dart — what a bot this station runs does about closed
 * groups (XPRS.md 3.3, 10), with its own key.
 *
 * One request in, one answer out, both JSON, so a host hands a script one
 * verb (`hal_bot_group`) and every request kind is a value of `op`, never a
 * verb of its own:
 *
 *   {"op":"found","nick":"..."}                        -> {"group":"X5..."}
 *   {"op":"state","group":"X5..","idtype":"..","data":"a,b"}  ("-" withdraws)
 *   {"op":"add","group":"X5..","calls":"X1..,X1.."}
 *   {"op":"stating","idtype":"..","data":".."}         -> {"group":"X5.."|""}
 *   {"op":"picture","group":"X5..","data":"<base64 image>"}
 *   {"op":"picture","group":"X5..","color":0x6FB9F0,"name":"Economy"}
 *                                    a disc in that colour with its initial;
 *                                    neither: the picture is taken back
 *   {"op":"cards","group":"X5.."}                    -> {"links":n}
 *                                    the links it carried in bare get cards
 *   {"op":"find","group":"X5..","mid":"<chat>-<n>" or "id":".."}
 *                              -> {"group":"X5..","id":".."} (the group or a folder)
 *   {"op":"mine"}                                      -> {"groups":["X5.."]}
 *   {"op":"person","idtype":"..","data":"..","call":"X1.."}
 *                                    account [data] told this bot, on its own
 *                                    network, that it is [call]
 *
 * `stating` is how a bot keeps one group per identity everywhere: it asks
 * which group already states a value (the oldest founding wins, 10.1) and
 * founds one only when none does. Nothing here names a bot or a network.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show XprsCrypto;

import '../bridges/telegram/telegram_topic_icon.dart';
import '../media/media_fetch.dart';
import '../people/xprs_people.dart';
import '../media/media_preview.dart';
import 'xprs_archive.dart';
import 'xprs_bots.dart';
import 'xprs_group_ops.dart';
import 'xprs_groups.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_profiles.dart';

/// Answer [request] for running bot [bot]. Always a JSON object: `ok` true
/// with what was asked for, or `ok` false with `error`.
String xprsBotGroup(String bot, String request) {
  Map<String, dynamic> fail(String why) => {'ok': false, 'error': why};
  final Map<String, dynamic> out;
  final d = XprsBots.instance.scalarFor(bot);
  if (d == null) {
    out = fail('not a running bot of this station');
  } else {
    Object? j;
    try {
      j = jsonDecode(request);
    } catch (_) {}
    out = j is Map ? _op(XprsGroupOps.signer(d, bot), j, bot) : fail('not JSON');
  }
  return jsonEncode(out);
}

/// The group among [places] holding message [id], or the one carried in as
/// [mid], and its identifier.
(String, String)? _find(List<String> places,
    {required String id, required String mid}) {
  // Said in the last seconds, it may not be written yet.
  for (final p in XprsArchive.instance.unwritten) {
    final to = (p['d'] ?? '').toUpperCase();
    if (p.type != 'message' || !places.contains(to)) continue;
    if (mid.isNotEmpty ? p['zmid'] == mid : xprsIdentifier(p) == id) {
      return (to, xprsIdentifier(p));
    }
  }
  final row = mid.isNotEmpty
      ? XprsArchive.instance.carriedAs(places, mid)
      : id.isEmpty
          ? null
          : XprsArchive.instance.query(id: id, limit: 1).firstOrNull;
  final to = '${row?['to'] ?? ''}'.toUpperCase();
  return places.contains(to) ? (to, '${row!['id']}') : null;
}

Map<String, dynamic> _op(XprsGroupSigner as, Map j, String bot) {
  String s(String k) => '${j[k] ?? ''}'.trim();
  final group = s('group').replaceFirst('#', '').toUpperCase();
  Map<String, dynamic> result(XprsGroupOpResult r) =>
      r.ok ? {'ok': true} : {'ok': false, 'error': r.error};
  switch (s('op')) {
    case 'found':
      final g = XprsGroupOps.create(nick: s('nick'), as: as);
      return g == null
          ? {'ok': false, 'error': 'the group could not be founded'}
          : {'ok': true, 'group': g.callsign, 'nick': g.nick};
    case 'folder':
      // A folder inside a group the bot administers (10.2).
      final f = XprsGroupOps.createFolder(group, nick: s('nick'), as: as);
      if (f == null) return {'ok': false, 'error': 'the folder could not be made'};
      // Its messages are kept by the archivers its group chose (the
      // folder is founded with the group's hold), so whoever is in the
      // group reads it there: nobody is invited folder by folder.
      return {'ok': true, 'group': f.callsign, 'nick': f.nick};
    case 'remove':
      // Callsigns, or a folder, out of a group the bot administers (10.3,
      // 10.2): a folder that can no longer be read is replaced, not kept.
      final out = [
        for (final c in s('calls').split(','))
          if (c.trim().isNotEmpty) c.trim().toUpperCase(),
      ];
      if (out.isEmpty) return {'ok': false, 'error': 'nobody to remove'};
      return result(XprsGroupOps.revoke(group, out, as: as));
    case 'rename':
      // A new name for a group or folder the bot administers (10.1, 10.2):
      // the name a gateway's other network gave it, kept in step.
      return result(XprsGroupOps.rename(group, s('nick'), as: as));
    case 'picture':
      return _picture(as, group, j);
    case 'cards':
      if (!XprsGroupOps.signerAdministers(group, as)) {
        return {'ok': false, 'error': 'only the admin of $group can do that'};
      }
      final n = XprsBots.instance.cardOld(group, bot);
      return n < 0
          ? {'ok': false, 'error': 'no cards here, or busy with them'}
          : {'ok': true, 'links': n};
    case 'held':
      // One packet this station holds of a group the bot administers, by
      // its identifier: its fields, so a gateway can say on the other
      // network what an answer answers.
      if (!XprsGroupOps.signerAdministers(group, as)) {
        return {'ok': false, 'error': 'only the admin of $group can read that'};
      }
      final id = s('id');
      // Said in the last seconds, it may not be written yet.
      var p = XprsArchive.instance.unwritten
          .where((q) => xprsIdentifier(q) == id)
          .firstOrNull;
      if (p == null) {
        final rows = XprsArchive.instance.query(id: id, limit: 1);
        p = rows.isEmpty ? null : XprsPacket.parse('${rows.first['wire']}');
      }
      if (p == null || (p['d'] ?? '').toUpperCase() != group) {
        return {'ok': false, 'error': 'no such message here'};
      }
      return {
        'ok': true,
        for (final e in p.fields)
          if (e.key != 'ok' && e.key != 'sig') e.key: e.value,
      };
    case 'find':
      // Where a message of the group or one of its folders is, by its
      // identifier or by the other network's id of it: a like on another
      // network names the message and never the folder.
      if (!XprsGroupOps.signerAdministers(group, as)) {
        return {'ok': false, 'error': 'only the admin of $group can read that'};
      }
      final at = _find([group, ...XprsGroups.instance.foldersUnder([group])],
          id: s('id'), mid: s('mid'));
      return at == null
          ? {'ok': false, 'error': 'no such message here'}
          : {'ok': true, 'group': at.$1, 'id': at.$2};
    case 'state':
      final data = s('data');
      return result(XprsGroupOps.stateIdentity(group, s('idtype'),
          data == '-' ? const [] : data.split(','),
          as: as));
    case 'add':
      final calls = [
        for (final c in s('calls').split(','))
          if (c.trim().isNotEmpty) c.trim().toUpperCase(),
      ];
      if (calls.isEmpty) return {'ok': false, 'error': 'nobody to add'};
      return result(XprsGroupOps.grant(group, calls, as: as));
    case 'stating':
      return {
        'ok': true,
        'group': XprsGroups.instance.statingGroup(s('idtype'), s('data')) ?? '',
      };
    case 'person':
      return _person(s('idtype'), s('data'), s('call'), as);
    case 'mine':
      final key = HEX.encode(XprsCrypto.publicKeyXOnly(as.scalar));
      return {
        'ok': true,
        'groups': [
          for (final g in XprsGroups.instance.known)
            if (XprsGroups.instance.chainOf(g)?.admin.keyHex.toLowerCase() ==
                key)
              g,
        ],
      };
  }
  return {'ok': false, 'error': 'unknown op'};
}

/// The picture of [group] (6.3.2, 10.1), from what a script was handed: an
/// image, or a colour and a name to draw as another network draws a topic
/// with no image of its own. The bytes are kept here like any shared file,
/// within a picture's budget (performance.md 8.17), and announced only when
/// they are not the picture the group has already.
Map<String, dynamic> _picture(XprsGroupSigner as, String group, Map j) {
  Map<String, dynamic> fail(String why) => {'ok': false, 'error': why};
  if (!XprsGroupOps.signerAdministers(group, as)) {
    return fail('only the admin of $group can do that');
  }
  final had = XprsProfiles.instance.pictureFor(group);
  Uint8List? bytes;
  var ext = '';
  final color = j['color'];
  final data = '${j['data'] ?? ''}';
  if (data.isNotEmpty) {
    try {
      bytes = base64.decode(data);
    } catch (_) {
      return fail('not base64');
    }
    ext = _imageKind(bytes);
    if (ext.isEmpty) return fail('not an image');
    if (bytes.length > kAvatarMaxBytes) {
      bytes = MediaPreviews.avatarThumb(bytes);
      ext = 'jpg';
    }
  } else if (color is num) {
    final name = '${j['name'] ?? ''}'.trim();
    bytes = telegramTopicIcon((
      color.toInt() & 0xffffff,
      name.isEmpty ? '' : String.fromCharCode(name.runes.first).toUpperCase()
    ));
    ext = 'png';
  } else if (had == null) {
    return {'ok': true, 'kept': true};
  }
  var token = '';
  if (data.isNotEmpty || color is num) {
    final archive = MediaFetch.instance.archive?.call();
    if (archive == null) return fail('no store for pictures here');
    if (bytes == null || bytes.length > kAvatarMaxBytes) {
      return fail('no small picture came out of it');
    }
    token = archive.putBytes(bytes, ext, name: 'group-picture.$ext');
    if (had != null && token == had.token) return {'ok': true, 'kept': true};
  }
  final r = XprsGroupOps.setPicture(group, token, as: as);
  return r.ok ? {'ok': true} : fail(r.error ?? 'refused');
}

/// The extension of the image [b] is, by its first bytes; '' when none.
String _imageKind(Uint8List b) {
  bool at(int i, List<int> w) {
    if (b.length < i + w.length) return false;
    for (var k = 0; k < w.length; k++) {
      if (b[i + k] != w[k]) return false;
    }
    return true;
  }

  if (at(0, [0x52, 0x49, 0x46, 0x46]) && at(8, [0x57, 0x45, 0x42, 0x50])) {
    return 'webp';
  }
  if (at(0, [0x89, 0x50, 0x4E, 0x47])) return 'png';
  if (at(0, [0xFF, 0xD8, 0xFF])) return 'jpg';
  return '';
}

/// One half of the link between a person and their account elsewhere (XPRS.md
/// 6.3.3): the account named them, to the bot that stands on its network. The
/// other half is the person's own statement, and nothing counts before both.
/// Only a bot that runs a group there is believed.
Map<String, dynamic> _person(String idtype, String data, String call, XprsGroupSigner as) {
  final key = HEX.encode(XprsCrypto.publicKeyXOnly(as.scalar));
  final people = XprsPeople.instance;
  final there = XprsGroups.instance.known.any((g) =>
      XprsGroups.instance.chainOf(g)?.admin.keyHex.toLowerCase() == key &&
      people.valuesOf(g, idtype).isNotEmpty);
  if (!there) return {'ok': false, 'error': 'this bot runs no group of that network'};
  final npub = people.leaseHolder(XprsIdType.normalise(XprsIdType.callsign, call));
  if (npub == null) return {'ok': false, 'error': 'nobody known by that callsign'};
  people.named(idtype, data, npub);
  return {'ok': true, 'linked': people.ownerOf(idtype, data) == npub};
}
