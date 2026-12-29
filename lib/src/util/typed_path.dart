// A path as people type it in a terminal. Pure.

/// What somebody typed for a folder, as a full path: `~` is [home], anything
/// else is seen from [cwd].
String typedPath(String typed, {required String home, required String cwd}) {
  var p = typed.trim();
  if (p == '~') return home;
  if (p.startsWith('~/')) p = '$home/${p.substring(2)}';
  if (!p.startsWith('/') && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(p)) p = '$cwd/$p';
  final out = <String>[];
  for (final s in p.split('/')) {
    if (s.isEmpty || s == '.') continue;
    if (s == '..') {
      if (out.isNotEmpty) out.removeLast();
      continue;
    }
    out.add(s);
  }
  return '${p.startsWith('/') ? '/' : ''}${out.join('/')}';
}
