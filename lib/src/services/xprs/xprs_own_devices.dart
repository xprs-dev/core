/// The person's other devices (XPRS.md 3.1.4; app/docs/plan-homepage.md §4).
///
/// Every device of one person holds the same key, so what one of them says
/// arrives at the others signed `f:<their X1>`, the callsign each of them
/// also says things under. The receive doors skipped all of that as our own
/// echo, which is right for the packet we just aired and wrong for the
/// status the person wrote on their desktop: the phone's `X3` never kept it,
/// and a visitor reading the phone saw a different person.
///
/// "Getting that message onto their other devices is their own software's
/// business" (3.1.4). This is that business, in two parts:
///
/// - **Their words.** A publication (no `d:`) signed by our own key that this
///   archive does not hold yet was written on another device: it is kept on
///   our own shelf, as if written here. One keyed read decides it is not our
///   echo; the signature is checked only then.
/// - **One list of archivers.** The `t:mailbox hold:` a device declares names
///   its own `X3` first, then the archivers the person chose. Another device
///   of theirs takes the list: replaced when the person chose it later than
///   the list held here (its `since:`, 9.12.1, the moment it was chosen),
///   merged when it was never chosen (a fresh install's default). A device
///   missing from a list it hears declares again, so each learns the others.
///
/// Nothing on the wire is new: `t:mailbox`, `hold:`, `since:` are 9.12's.
/// Pure apart from what is injected, so the bench test needs no node.
library;

import 'dart:typed_data';

import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

class XprsOwnDevices {
  XprsOwnDevices._();
  static final XprsOwnDevices instance = XprsOwnDevices._();

  /// The longest list a declaration carries: own `X3`s and chosen archivers.
  /// A signed declaration must fit one packet (9.12).
  static const int listMax = 8;

  /// Is the §5 identifier already in this archive? (Our echo, or a copy we
  /// already kept.)
  bool Function(String id) held = (_) => false;

  /// The person's key (x-only), to check that a packet really is theirs.
  Uint8List? Function() ownKey = () => null;

  /// This device's own `X3`, '' when the profile is the station itself.
  String Function() deviceX3 = () => '';

  /// Keep a publication on our own shelf.
  void Function(XprsPacket p, String bearer) keep = (_, _) {};

  /// The archivers the person chose (the list without this device's `X3`),
  /// and when they chose it (epoch seconds, 0 for never).
  List<String> Function() list = () => const [];
  int Function() chosenAt = () => 0;

  /// Set the list, chosen at [at] (null: when it was chosen does not move).
  void Function(List<String> before, List<String> after, int? at) setList =
      (_, _, _) {};

  /// Declare our list again (another device does not know this one yet).
  void Function() declare = () {};

  /// Said to the log (LogService.add at start-up; silent in a test).
  void Function(String line) log = (_) {};

  int kept = 0, listsTaken = 0, listsMerged = 0, notSigned = 0, echoes = 0;

  Map<String, int> counters() => {
        'kept': kept,
        'listsTaken': listsTaken,
        'listsMerged': listsMerged,
        'notSigned': notSigned,
        'echoes': echoes,
      };

  /// Identifiers already decided, so a packet heard on three bearers costs
  /// one lookup and at most one signature check.
  final Set<String> _decided = <String>{};
  static const int _decidedMax = 512;

  /// A packet signed with our callsign reached a receive door. Ours: either
  /// the echo of what this device said, or what another device of ours said.
  void heard(XprsPacket p, {required String bearer}) {
    final type = p.type;
    if (type == 'observation' || type == 'request' || type == 'command' ||
        type == 'result' || type == 'receipt') {
      return; // presence and conversation with stations, not words to keep
    }
    if ((p['d'] ?? '').trim().isNotEmpty) return; // mail has its own path
    final id = xprsIdentifier(p);
    if (_decided.contains(id)) return;
    if (_decided.length >= _decidedMax) _decided.remove(_decided.first);
    _decided.add(id);
    if (held(id)) {
      echoes++;
      return;
    }
    if (!p.has('sig') || xprsVerify(p, ownKey()) != XprsSigState.verified) {
      // Somebody using our callsign, or our key not loaded: said once in a
      // while, not per packet.
      if (notSigned++ % 50 == 0) {
        log('XPRS: a $type under our callsign did not verify ($notSigned)');
      }
      return;
    }
    if (type == 'mailbox') {
      _list(p);
      return;
    }
    kept++;
    keep(p, bearer);
    log('XPRS: kept a $type $id from another of my devices ($bearer)');
  }

  void _list(XprsPacket p) {
    if (p.has('remove') || p.has('until')) return; // a window, not the list
    final me = deviceX3().trim().toUpperCase();
    final hold = (p['hold'] ?? '')
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toList();
    final theirs = hold.where((c) => c != me).toList();
    final before = list();
    final sinceMs = xprsParseTs(p['since']);
    final since = sinceMs == null ? 0 : sinceMs ~/ 1000;
    List<String> next;
    int? at;
    if (since > chosenAt()) {
      next = theirs;
      at = since;
      listsTaken++;
    } else {
      next = [...before, ...theirs.where((c) => !before.contains(c))];
      if (next.length != before.length) listsMerged++;
    }
    if (next.length > listMax) next = next.sublist(0, listMax);
    final changed = next.join(',') != before.join(',');
    if (changed || at != null) setList(before, next, at);
    // A device that does not know us yet hears us now. When the list
    // changed, setting it declared already.
    if (!changed && me.isNotEmpty && !hold.contains(me)) declare();
  }

  /// Tests only.
  void resetForTest() {
    _decided.clear();
    kept = listsTaken = listsMerged = notSigned = echoes = 0;
  }
}
