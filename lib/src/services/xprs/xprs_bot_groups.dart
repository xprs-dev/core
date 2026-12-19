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
 *   {"op":"mine"}                                      -> {"groups":["X5.."]}
 *
 * `stating` is how a bot keeps one group per identity everywhere: it asks
 * which group already states a value (the oldest founding wins, 10.1) and
 * founds one only when none does. Nothing here names a bot or a network.
 */
import 'dart:convert';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show XprsCrypto;

import 'xprs_bots.dart';
import 'xprs_group_ops.dart';
import 'xprs_groups.dart';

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
    out = j is Map ? _op(XprsGroupOps.signer(d, bot), j) : fail('not JSON');
  }
  return jsonEncode(out);
}

Map<String, dynamic> _op(XprsGroupSigner as, Map j) {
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
      // Its members are offered a place in it (membership does not travel
      // down by itself, 10.2): what Chat does for a person's own folder.
      final offer = [
        for (final e in XprsGroups.instance.rosterOf(group).roles.entries)
          if (e.value == XprsRole.member || e.value == XprsRole.mod) e.key,
      ];
      if (offer.isNotEmpty) XprsGroupOps.grant(f.callsign, offer, as: as);
      return {'ok': true, 'group': f.callsign, 'nick': f.nick};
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
