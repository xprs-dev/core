/*
 * XprsTermTree -- what the folders of the XPRS terminal hold, for one
 * person (app/docs/plan-ssh.md, D4). Read from the core as it stands; the
 * shell never caches it, so a group made a second ago is there.
 *
 *   /chat              the closed groups the person belongs to
 *   /chat/<group>/...  the folders of each group (10.2), at every depth
 *
 * A group is named by its nick, made shell-friendly (spaces become `_`),
 * or by its callsign when it has none or two share a nick.
 */
import '../xprs/xprs_groups.dart';
import 'term_shell.dart';

class XprsTermTree implements TermTree {
  final String user;
  final XprsGroups groups;

  XprsTermTree(this.user, {XprsGroups? groups})
      : groups = groups ?? XprsGroups.instance;

  static const _root = [TermEntry('chat', dir: true, info: 'closed groups')];

  static String _slug(String nick) => nick
      .trim()
      .replaceAll(RegExp(r'\s+'), '_')
      .replaceAll(RegExp(r'[/\x00-\x1f\x7f-\x9f]'), '');

  /// The groups under [parent] (null: the top), named for the shell.
  Map<String, String> _named(String? parent) {
    final mine = groups.memberGroups(user).toSet();
    final up = groups.parents();
    final calls = <String>[];
    if (parent == null) {
      for (final g in mine) {
        final p = up[g];
        if (p == null || !mine.contains(p)) calls.add(g);
      }
    } else {
      for (final e in up.entries) {
        if (e.value == parent) calls.add(e.key);
      }
    }
    final byName = <String, String>{};
    final nicks = {for (final c in calls) c: _slug(groups.nickOf(c))};
    final count = <String, int>{};
    for (final n in nicks.values) {
      if (n.isNotEmpty) count[n] = (count[n] ?? 0) + 1;
    }
    for (final c in calls) {
      final n = nicks[c]!;
      byName[n.isEmpty || count[n]! > 1 ? c : n] = c;
    }
    return byName;
  }

  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isEmpty) return _root;
    if (path.first != 'chat') return null;
    String? at;
    for (final name in path.skip(1)) {
      final c = _named(at)[name];
      if (c == null) return null;
      at = c;
    }
    final kids = _named(at);
    return [
      for (final e in kids.entries)
        TermEntry(e.key,
            dir: true, info: '${e.value} ${at == null ? 'group' : 'folder'}')
    ];
  }

  /// The callsign of the group or folder at [path], or null.
  String? callAt(List<String> path) {
    if (path.length < 2 || path.first != 'chat') return null;
    String? at;
    for (final name in path.skip(1)) {
      at = _named(at)[name];
      if (at == null) return null;
    }
    return at;
  }
}
