/// The publisher's firmware folder as `docs/firmware.json` carries it: its
/// members (board, version, digest, URLs, approval) per channel, the pick
/// of one, and version order. Pure: the over-the-air updates
/// (xprs_fw_update.dart) and the cable catalogue (flash_catalog_io.dart)
/// both read it.
library;

import 'dart:convert';

/// The project's firmware publisher: the maintainer's identity key, x-only,
/// the same value the station firmware pins as `fwkey`
/// (firmware/common/xprs_ota/fw_publisher.h). A description of an image
/// that does not verify against it is not firmware, whatever site served it.
const String kXprsFirmwarePublisherKey =
    '7756ba1e8d04b9eea1bd7e8be8e573b93add4cbfd388abe7bb1bf6673e7b47e9';

/// The callsign that key derives to: whose `t:file` descriptions the
/// archivers are asked for (`cmd:history kind:file only:`).
const String kXprsFirmwarePublisher = 'X1WATT';

/// The approvals file of a channel's folder: `<member name> <approval>` per
/// line, a member like the images (update-carriers.md 4.1).
String xfwApprovalsName(String channel) => 'approvals-$channel.txt';

/// The approval [text] (an approvals file) gives the member [name], or ''.
String xfwApprovalIn(String text, String name) {
  for (final line in const LineSplitter().convert(text)) {
    final sp = line.indexOf(' ');
    if (sp > 0 && line.substring(0, sp) == name) {
      return line.substring(sp + 1).trim();
    }
  }
  return '';
}

/// One image in the publisher's folder.
class XfwMember {
  final String board, version, sha256, url, approval, zip, uf2, channel;
  final int size;
  const XfwMember({
    required this.board,
    required this.version,
    required this.sha256,
    required this.size,
    required this.url,
    this.approval = '',
    this.zip = '',
    this.uf2 = '',
    this.channel = '',
  });

  static XfwMember? fromJson(Map<String, dynamic> m, String channel) {
    final board = m['board'] as String? ?? '';
    final ver = m['version'] as String? ?? '';
    final sha = (m['sha256'] as String? ?? '').toLowerCase();
    final size = (m['size'] as num?)?.toInt() ?? 0;
    if (board.isEmpty || ver.isEmpty || sha.length != 64 || size <= 0) return null;
    return XfwMember(
      board: board,
      version: ver,
      sha256: sha,
      size: size,
      url: m['url'] as String? ?? '',
      approval: m['approval'] as String? ?? '',
      zip: m['zip'] as String? ?? '',
      uf2: m['uf2'] as String? ?? '',
      channel: channel,
    );
  }
}

/// The folder's members, newest per board first within each channel.
List<XfwMember> xfwParseFolder(String json) {
  final out = <XfwMember>[];
  final Map<String, dynamic> d;
  try {
    d = jsonDecode(json) as Map<String, dynamic>;
  } catch (_) {
    return out;
  }
  for (final ch in const ['beta', 'stable']) {
    final members = (d[ch] as Map?)?['members'] as List?;
    if (members == null) continue;
    for (final m in members) {
      if (m is! Map) continue;
      final x = XfwMember.fromJson(Map<String, dynamic>.from(m), ch);
      if (x != null) out.add(x);
    }
  }
  return out;
}

/// The member for [board]: [version] exactly when given, else the newest on
/// [channel] (beta also sees stable).
XfwMember? xfwPick(List<XfwMember> all, String board,
    {String version = '', String channel = 'stable'}) {
  XfwMember? best;
  for (final m in all) {
    if (m.board != board) continue;
    if (version.isNotEmpty) {
      if (m.version == version) return m;
      continue;
    }
    if (channel == 'stable' && m.channel != 'stable') continue;
    if (best == null || xfwVerCmp(m.version, best.version) > 0) best = m;
  }
  return best;
}

/// Version order: numbers left to right; a pre-release sorts below its
/// release (0.7.0-beta.1 < 0.7.0).
int xfwVerCmp(String a, String b) {
  List<String> split(String v) => v.split('-');
  final pa = split(a), pb = split(b);
  final na = pa.first.split('.'), nb = pb.first.split('.');
  for (var i = 0; i < 3; i++) {
    final x = int.tryParse(i < na.length ? na[i] : '0') ?? 0;
    final y = int.tryParse(i < nb.length ? nb[i] : '0') ?? 0;
    if (x != y) return x.compareTo(y);
  }
  final ra = pa.length > 1 ? pa.sublist(1).join('-') : '';
  final rb = pb.length > 1 ? pb.sublist(1).join('-') : '';
  if (ra == rb) return 0;
  if (ra.isEmpty) return 1;
  if (rb.isEmpty) return -1;
  final ia = int.tryParse(ra.split('.').last), ib = int.tryParse(rb.split('.').last);
  if (ia != null && ib != null) return ia.compareTo(ib);
  return ra.compareTo(rb);
}
