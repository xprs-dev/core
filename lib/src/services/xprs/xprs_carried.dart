import 'xprs_archive.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

/// A message another network's words were carried in with (9.11.5), found
/// by that network's own id of it ([mid], its `zmid:`) among what this
/// station holds of [group]: its section 5 identifier, or null.
///
/// What a reply carried from that network names (`r:`). Every carrier asks
/// the same question of the same packets, so every copy of the reply comes
/// out the same. Asked only when a reply arrives: one indexed range of the
/// group's newest messages, never a scan of the archive.
String? xprsCarriedIdOf(String group, String mid) {
  if (group.isEmpty || mid.isEmpty) return null;
  for (final p in XprsArchive.instance.unwritten) {
    if (p['zmid'] == mid && (p['d'] ?? '').toUpperCase() == group) {
      return xprsIdentifier(p);
    }
  }
  for (final r in XprsArchive.instance
      .query(to: [group], types: const ['message'], limit: 500)) {
    if (XprsPacket.parse('${r['wire']}')?['zmid'] == mid) {
      return r['id'] as String?;
    }
  }
  return null;
}
