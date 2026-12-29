/*
 * The publisher's word for a release file (app docs/updates.md 4.1): one
 * signed `t:file tag:update` description per file, read the same way by the
 * servers that mirror releases, the app and the `xprs` command. Pure.
 */
import 'dart:typed_data';

import '../xprs/xprs_folder.dart' show xprsFileShaOf;
import '../xprs/xprs_fw_folder.dart'
    show kXprsFirmwarePublisher, kXprsFirmwarePublisherKey;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_sig.dart';
import 'update_models.dart';

/// The `tag:` of an update record: a value of an existing key (7.7.1).
const String kAppUpdateTag = 'update';

/// Who signs the releases: the project's publisher, the key that signs the
/// firmware folder (one key, pinned in every build).
const String kAppReleasePublisher = kXprsFirmwarePublisher;
const String kAppReleasePublisherKey = kXprsFirmwarePublisherKey;

/// The publisher's description of one release file, if [wire] is one: a
/// `t:file f:<publisher> tag:update` naming a release asset, verified
/// against [pub]. Pure.
XprsPacket? appReleaseDescription(String wire, Uint8List pub) {
  final p = XprsPacket.parse(wire);
  if (p == null || p.type != 'file' || p['d'] != null || p['kind'] != null) {
    return null;
  }
  if ((p['f'] ?? '').toUpperCase() != kAppReleasePublisher) return null;
  if ((p['tag'] ?? '') != kAppUpdateTag) return null;
  if (versionFromAssetName(p['name'] ?? '') == null) return null;
  if (xprsFileShaOf(p['file'] ?? '') == null) return null;
  if (xprsVerify(p, pub) != XprsSigState.verified) return null;
  return p;
}
