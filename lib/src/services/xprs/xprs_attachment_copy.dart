/*
 * An archiver copies the attachment of a public message from the person's
 * other archivers (app/docs/archiver.md, "Attachments of public messages:
 * one upload, the archivers copy").
 *
 * The sender's phone hands the file to ONE of its archivers
 * (XprsPublisher._placeFile). Every other archiver the person chose sees the
 * message, and fetches the file from the person's archivers, in the person's
 * order. Only when none of them has it does an archiver ask the person's own
 * device, and then only one of them at first: the first in the person's list
 * asks at once, each later one waits its turn, so by then the first holds it
 * and the rest copy from there. A phone is the last source.
 *
 * Every archiver keeps only what its own policy allows ([mayKeep]): an
 * archiver on a metered link takes small files only, one short of space none.
 *
 * Event driven: called by the receive funnel for each message that describes
 * a file (XprsIngest), never on a clock. The waits are one-shot deadlines.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart';

import '../log_service.dart';
import 'xprs_group_index.dart' show xprsIsOpenGroupName;
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

class XprsAttachmentCopy {
  XprsAttachmentCopy._();
  static final XprsAttachmentCopy instance = XprsAttachmentCopy._();

  /// This station's archive name (its X3). Empty: not wired, nothing copied.
  String Function()? self;

  /// The archivers [call] declared (`t:mailbox hold:`), in its order.
  List<String> Function(String call)? archiversOf;

  /// Whether [call] is on a metered link (a phone on mobile data): asked
  /// last, with the person's own device (xprsArchiverMetered).
  bool Function(String call) metered = (_) => false;

  /// Whether this station holds the file [shaHex] already.
  bool Function(String shaHex)? holds;

  /// Whether this archiver's policy lets it keep a file of [size] bytes now
  /// (hosting on, under its quota, and small enough on a metered link).
  bool Function(int size)? mayKeep;

  /// Fetch [shaHex] from [holders] (asked in that order), with
  /// [lastResort] asked only when none of them has it. Completes with true
  /// once the bytes are here. Wired to XprsFileFetch.
  Future<bool> Function(List<String> holders, String shaHex, String ext,
      {List<String> lastResort})? fetch;

  /// The largest file an archiver copies on a metered link, and on any
  /// other; its quota bounds both (archiver.md: about 50 MB is reasonable
  /// on a data plan).
  static const int meteredMax = 50 * 1024 * 1024;
  static const int unmeteredMax = 2 * 1024 * 1024 * 1024;

  /// How long each archiver after the first waits, per place in the
  /// person's list, before it may ask the person's device itself.
  static Duration turn = const Duration(minutes: 3);

  /// Files being copied now, so a message heard twice copies once.
  final Set<String> _copying = {};

  int started = 0, copied = 0, skipped = 0;

  /// A message describing a file reached this station. Copies its file when
  /// this station is one of the sender's archivers and the message is
  /// public; does nothing otherwise.
  void onMessage(XprsPacket p) {
    final me = (self?.call() ?? '').trim().toUpperCase();
    final listOf = archiversOf, have = holds, get = fetch;
    if (me.isEmpty || listOf == null || have == null || get == null) return;
    // Public only: Global and the open groups. A 1:1 or a closed group's
    // file goes person to person, under its audience (11.2); Local and
    // Regional stay on the air.
    final d = (p['d'] ?? '').trim();
    if (d.isNotEmpty ? !xprsIsOpenGroupName(d)
        : !xprsReachAdmits(xprsScopeReach(p), XprsReach.global)) {
      return;
    }
    final author = (p['f'] ?? '').trim().toUpperCase();
    final field = (p['file'] ?? '').trim();
    final ref = field.isEmpty ? null : MediaRef.parse('file:$field');
    if (author.isEmpty || ref == null) return;
    final list = [for (final c in listOf(author)) c.trim().toUpperCase()];
    final place = list.indexOf(me);
    if (place < 0) return; // not one of this person's archivers
    final sha = ref.sha256Hex;
    if (have(sha) || !_copying.add(sha)) return;
    final size = int.tryParse(p['size'] ?? '') ?? 0;
    if (!(mayKeep?.call(size) ?? false)) {
      _copying.remove(sha);
      skipped++;
      return;
    }
    started++;
    // The person's archivers on a good link first, in the person's order;
    // those on a metered link (a phone on mobile data, the person's own
    // among them) last, with the person's device itself: its archive is
    // named by the person's callsign as well as by its X3.
    final onMeter = {for (final c in list) c: metered(c)}; // one read each
    final others = <String>[], device = <String>[];
    for (final c in list) {
      if (c == me || c == author) continue;
      (onMeter[c]! ? device : others).add(c);
    }
    device.add(author);
    // The archivers ahead of this one in the person's list, on a good link,
    // are the ones expected to have it first.
    final ahead = [
      for (final c in list.take(place))
        if (c != author && !onMeter[c]!) c
    ];
    unawaited(_copy(sha, ref.ext, others, device, ahead.length).whenComplete(
        () => _copying.remove(sha)));
  }

  Future<void> _copy(String sha, String ext, List<String> others,
      List<String> device, int rank) async {
    final get = fetch!;
    // First: the other archivers only.
    if (others.isNotEmpty && await get(others, sha, ext)) {
      copied++;
      return;
    }
    // Nobody had it. The first in the person's list asks the device now;
    // each later one waits its turn, then asks the others again (the first
    // holds it by then) and the device only if they still have not.
    if (rank > 0) {
      final wait = Completer<void>();
      Timer(turn * rank, wait.complete);
      await wait.future;
      if (holds?.call(sha) ?? false) return;
    }
    if (await get(others, sha, ext, lastResort: device)) {
      copied++;
    } else {
      LogService.instance.add(
          'XPRS: attachment ${sha.substring(0, 8)} not copied: nobody had it');
    }
  }
}
