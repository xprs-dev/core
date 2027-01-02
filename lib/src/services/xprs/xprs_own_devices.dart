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
/// - **What it said before this device joined.** Each device asks the
///   person's archivers, its own other `X3`s among them,
///   `cmd:history only:<X1>`, as the person (XprsCatchup). The ask arrives at another
///   device of theirs signed with our callsign: an ask addressed to this
///   device's `X3` and signed by our key is answered (handed to the history
///   server, which serves the person's words and their mail both ways)
///   instead of being dropped as our echo.
///
/// Nothing on the wire is new: `t:mailbox`, `hold:`, `since:` are 9.12's.
/// Pure apart from what is injected, so the bench test needs no node.
library;

import 'dart:typed_data';

import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_presence.dart' show xprsIsEmailLetter;
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

class XprsOwnDevices {
  XprsOwnDevices._();
  static final XprsOwnDevices instance = XprsOwnDevices._();

  /// Is the §5 identifier already in this archive? (Our echo, or a copy we
  /// already kept.)
  bool Function(String id) held = (_) => false;

  /// The person's key (x-only), to check that a packet really is theirs.
  Uint8List? Function() ownKey = () => null;

  /// This device's own `X3`, '' when the profile is the station itself.
  String Function() deviceX3 = () => '';

  /// Keep a publication on our own shelf.
  void Function(XprsPacket p, String bearer) keep = (_, _) {};

  /// Show a letter to an e-mail address, written elsewhere, to the wapp that
  /// shows e-mail. False: nobody was there to take it, so it is not kept
  /// either, and is taken when it is offered or asked for again.
  bool Function(XprsPacket p, String bearer) letter = (_, _) => true;

  /// The archivers the person chose (the list without this device's `X3`),
  /// and when they chose it (epoch seconds, 0 for never).
  List<String> Function() list = () => const [];
  int Function() chosenAt = () => 0;

  /// Set the list, chosen at [at] (null: when it was chosen does not move).
  void Function(List<String> before, List<String> after, int? at) setList =
      (_, _, _) {};

  /// Declare our list again (another device does not know this one yet).
  void Function() declare = () {};

  /// The person's other devices' `X3`s, kept between starts: each names its
  /// own first in the declarations it signs (XprsCatchup.mailboxHoldCsv),
  /// and only our key signs those. What the catch-up asks the person's
  /// words of.
  List<String> Function() loadSiblings = () => const [];
  void Function(List<String>) saveSiblings = (_) {};
  Set<String>? _siblings;
  Set<String> get siblings => _siblings ??= {
        for (final c in loadSiblings()) c.trim().toUpperCase()
      }..removeWhere((c) => c.isEmpty);

  /// Answer an ask another device of ours addressed to this device's `X3`
  /// (the history server, as for any asker).
  void Function(XprsPacket p, String bearer) answer = (_, _) {};

  /// Said to the log (LogService.add at start-up; silent in a test).
  void Function(String line) log = (_) {};

  int kept = 0, listsTaken = 0, listsMerged = 0, notSigned = 0, echoes = 0;
  int asksAnswered = 0;

  Map<String, int> counters() => {
        'kept': kept,
        'listsTaken': listsTaken,
        'listsMerged': listsMerged,
        'notSigned': notSigned,
        'echoes': echoes,
        'asksAnswered': asksAnswered,
      };

  /// Identifiers already decided, so a packet heard on three bearers costs
  /// one lookup and at most one signature check.
  final Set<String> _decided = <String>{};
  static const int _decidedMax = 512;

  /// A packet signed with our callsign reached a receive door. Ours: either
  /// the echo of what this device said, or what another device of ours said.
  ///
  /// [answerOn] is the lane an answer goes back on, as the lane hands it to
  /// the history server (`rns` for the Reticulum lane); [bearer] by default.
  ///
  /// The signature is checked on the crypto thread first where there is one
  /// ([checkAway]); the packet is taken in when its verdict is known.
  void heard(XprsPacket p, {required String bearer, String? answerOn}) =>
      _heard(p, bearer, answerOn, checked: false);

  /// Works out the verdict for a packet elsewhere, for a later lookup; null
  /// where it is checked at once (tests).
  Future<void> Function(XprsPacket p, Uint8List? key)? checkAway;

  /// Is a packet held, answered a moment later by whoever can look elsewhere
  /// ([held] here reads the archive on the thread that draws); null where it
  /// is looked up at once.
  Future<bool> Function(String id)? heldAway;

  void _heard(XprsPacket p, String bearer, String? answerOn,
      {required bool checked, bool looked = false, bool verdictAsked = false}) {
    final type = p.type;
    final ask = type == 'request' || type == 'command';
    final me = deviceX3().trim().toUpperCase();
    final to = (p['d'] ?? '').trim().toUpperCase();
    // An ask to this device's X3 from another device of ours; any other ask
    // or answer under our name is ours to ignore, as is presence.
    if (ask && (me.isEmpty || to.split('-').first != me)) return;
    if (type == 'observation' || type == 'result' || type == 'receipt') return;
    final id = xprsIdentifier(p);
    if (!checked) {
      if (_decided.contains(id)) return;
      if (_decided.length >= _decidedMax) _decided.remove(_decided.first);
      _decided.add(id);
    }
    final look = heldAway;
    if (!looked && look != null) {
      look(id).catchError((_) => held(id)).then((h) {
        if (h) {
          echoes++;
        } else {
          _heard(p, bearer, answerOn, checked: true, looked: true);
        }
      });
      return;
    }
    if (!looked && held(id)) {
      echoes++;
      return;
    }
    final away = checkAway;
    if (away != null && !verdictAsked && !xprsVerdictKnown(p, ownKey())) {
      away(p, ownKey()).catchError((_) {}).whenComplete(
          () => _heard(p, bearer, answerOn,
              checked: true, looked: true, verdictAsked: true));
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
    if (ask) {
      asksAnswered++;
      answer(p, answerOn ?? bearer);
      return;
    }
    if (type == 'mailbox') {
      _list(p);
      return;
    }
    if (xprsIsEmailLetter(p) && !letter(p, bearer)) {
      _decided.remove(id);
      return;
    }
    kept++;
    keep(p, bearer);
    log('XPRS: kept a $type $id from another of my devices ($bearer)');
  }

  void _list(XprsPacket p) {
    if (p.has('remove') || p.has('until')) return; // a window, not the list
    final me = deviceX3().trim().toUpperCase();
    final hold = xprsArchivesCsv(p)
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toList();
    final theirs = hold.where((c) => c != me).toList();
    // The X3 the declaring device names first is its own.
    if (hold.isNotEmpty && hold.first != me && hold.first.startsWith('X3') &&
        siblings.add(hold.first)) {
      saveSiblings(siblings.toList()..sort());
      log('XPRS: ${hold.first} is another device of mine');
    }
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
    final changed = next.join(',') != before.join(',');
    if (changed || at != null) setList(before, next, at);
    // A device that does not know us yet hears us now. When the list
    // changed, setting it declared already.
    if (!changed && me.isNotEmpty && !hold.contains(me)) declare();
  }

  /// Tests only.
  void resetForTest() {
    _decided.clear();
    _siblings = null;
    kept = listsTaken = listsMerged = notSigned = echoes = asksAnswered = 0;
  }
}
