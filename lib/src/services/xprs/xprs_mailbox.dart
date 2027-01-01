/*
 * xprs_mailbox — the archiver in the middle, and what the three stations owe
 * each other.
 *
 * The failure this exists to end (reported 2026-09-08, and it is the oldest
 * failure in messaging): A writes to B, B is asleep, A's radio goes in a
 * pocket. Nothing that was still awake held a copy, so when B woke there was
 * nobody to deliver it and the message was simply gone. A retry ladder on A
 * cannot fix this — A is the station that left.
 *
 * XPRS.md 12.7 and 12.8.1 answer it: an archiver is a mailbox, it is always on
 * because that is what it is for, and it delivers what it holds the moment it
 * can reach the recipient. Every piece of that was already in this code except
 * the three joins between them, which is why mail still died: nothing DEPOSITED
 * with an archiver, nothing told the archiver's holder it could stop, and no
 * station ever said where its own mailbox was.
 *
 * This file is those three joins, and nothing else:
 *
 *   1. **the deposit** — a directed packet WE originated that has no receipt
 *      after the direct attempt is copied to our archivers, verbatim, so the
 *      copy outlives us. Any type, not just chat: the core moves packets and
 *      does not read them (docs/architecture.md 3).
 *   2. **the declaration** — `t:mailbox hold:` says where our mailbox is, so
 *      the far side can send its receipt there and the archiver can stop.
 *   3. **the receipt's other addresses** — a receipt goes to the sender AND to
 *      whoever is holding a copy on the sender's behalf: the holders named in
 *      `via:`, and the sender's declared mailboxes. Delivery is what ends
 *      custody (12.7), and a receipt only the sender hears ends it only for a
 *      station that is not holding anything.
 *
 * The archiver half — hold, retry, release — is [sweepHeld] plus the release
 * on hearing that MeshService already runs (12.8.1).
 *
 * Nothing here decides a lane or touches a bearer: the sends are injected, so
 * the whole file runs in the simulation (test/support/mail_relay_sim.dart)
 * against a virtual air, which is how the three-station dance was made to work
 * before any of it went near a radio.
 */
library;

import 'xprs_presence.dart' show xprsIsEmailDest, xprsOnlyForWhoAsks;
import 'dart:async';

import '../log_service.dart';
import '../power_state.dart';
import 'xprs_copy_ledger.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

/// Counters, because a delivery that quietly did not happen is the whole
/// subject of this file (docs/performance.md 8.10: counters, not a log line
/// per packet).
class XprsMailboxCounters {
  static int deposited = 0;
  static int depositFailed = 0;
  static int depositSkipped = 0;
  static int depositNoArchiver = 0;
  static int declared = 0;
  static int receiptsToHolders = 0;
  static int sweepDelivered = 0;
  static int sweepSkipped = 0;

  /// Reachable over the internet only, and this phone is on battery.
  static int sweepWaiting = 0;
  static int asksHandedOver = 0;
  static int asksSuperseded = 0;
  static int receiptsExpired = 0;
  static int depositExtra = 0;
  static int depositTheirs = 0;
  static int depositWaiting = 0;
  static int depositLate = 0;

  static Map<String, int> get json => {
        'deposited': deposited,
        'depositFailed': depositFailed,
        'depositSkipped': depositSkipped,
        'depositNoArchiver': depositNoArchiver,
        'declared': declared,
        'receiptsToHolders': receiptsToHolders,
        'sweepDelivered': sweepDelivered,
        'sweepSkipped': sweepSkipped,
        'sweepWaiting': sweepWaiting,
        'asksHandedOver': asksHandedOver,
        'asksSuperseded': asksSuperseded,
        'receiptsExpired': receiptsExpired,
        'depositExtra': depositExtra,
        'depositTheirs': depositTheirs,
        'depositWaiting': depositWaiting,
        'depositLate': depositLate,
      };

  static void debugReset() {
    deposited = depositFailed = depositSkipped = depositNoArchiver = 0;
    declared = receiptsToHolders = sweepDelivered = sweepSkipped = 0;
    sweepWaiting = 0;
    asksHandedOver = asksSuperseded = receiptsExpired = 0;
    depositExtra = depositTheirs = depositWaiting = depositLate = 0;
  }
}

/// One packet this station is holding for somebody else.
class HeldMail {
  const HeldMail({required this.key, required this.target, required this.wire});
  final String key;
  final String target;
  final String wire;
}

class XprsMailbox {
  XprsMailbox._();
  static final XprsMailbox instance = XprsMailbox._();

  // ── injected by the core (mesh_service); never reached for directly ───────

  /// The archivers this station leans on, in preference order.
  List<String> Function()? archivers;

  /// What the declaration names, when it is more than [archivers]: this
  /// device's own X3 first (XprsCatchup.mailboxHoldCsv). Null: [archivers].
  List<String> Function()? declared;

  /// `since:` for the declaration: when the person chose the list
  /// (xprsMailboxSince), null when they never did.
  String? Function()? since;

  /// What nobody opens the Info page of: the talk between stations, and the
  /// acts on somebody's message. Noting where each copy of these went was
  /// 4,215 of the 4,289 notes a server held, a commit every few seconds
  /// (performance.md 8.46).
  static const Set<String> _machinery = {
    'command', 'result', 'request', 'mailbox', 'receipt', 'reaction',
    'observation', 'moderate', 'identity', 'service',
  };

  /// A copy of message [id] was handed to [archiver]: told to whoever keeps
  /// track of where a sent message is (the outbox). Not for [_machinery].
  void Function(String id, String archiver)? onDeposited;

  /// This station's own callsign, bare.
  String Function()? selfCallsign;

  /// Send one wire to one callsign over whatever directed lane exists,
  /// verbatim. Returns false when there is no lane — which is not a failure,
  /// only a "not now".
  Future<bool> Function(String call, String wire)? sendTo;

  /// Sign and air a wire we are composing ourselves (the declaration).
  Future<void> Function(String wire)? publish;

  /// Whether a receipt for this identifier has come back yet.
  String? Function(String id)? outboxState;

  /// Whether a verified receipt naming this identifier was HEARD, for a
  /// packet that is not in our outbox: a served visitor's mail (12.8.3 step
  /// 1 done on their behalf), whose receipt comes to this station as a
  /// custodian rather than as the sender. The custody store's received-set
  /// (MeshStore.wasReceived) is the device default.
  bool Function(String id)? receiptSeen;

  /// The stations a callsign declared as its mailboxes (12.8.1 step 1).
  List<String> Function(String callsign)? holdersOf;

  /// Is there a directed lane to [call] right now: a socket, the LAN, a
  /// Reticulum path? Table lookups only (XprsPublisher.canHandTo). Null
  /// answers yes, which is what a test without lanes wants.
  bool Function(String call)? canHand;

  /// Archivers heard now on a lane that reaches past the room (Reticulum,
  /// LAN), best first: the ones a travelling station can leave one more
  /// copy with when its own are out of reach.
  List<String> Function()? nearbyArchivers;

  /// On a link somebody pays for by the megabyte now. Null answers no.
  bool Function()? metered;

  /// The person keeps their words only with the archives they chose
  /// (`xprsOnlyChosenArchivers`): no copy for the recipient's archives.
  bool Function()? onlyChosen;

  /// The clock, for the age of a copy still waiting for its archiver.
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// What we are holding for other people, and how to drop it.
  List<HeldMail> Function()? held;
  bool Function(String target)? reachable;
  void Function(String key)? noteAttempt;

  /// Drop a held packet for good (MeshStore.purgeAm on the device).
  ///
  /// Only for a held ASK: mail ends on a receipt, but a `cmd:history` or a
  /// `cmd:file` never gets one -- its answer is a `t:result` to the asker,
  /// which the holder does not see. Without this a deposited ask was re-aired
  /// every ten minutes for the store's whole seven days: measured on the live
  /// archiver as 3,500 re-airs an hour, most of them the same few asks.
  void Function(String key)? drop;

  /// How long a directed packet gets to be acknowledged before we assume the
  /// far side is not there and hand a copy to an archiver.
  ///
  /// Not tuned for speed: a deposit that races a delivery costs one packet on
  /// a cheap lane, and a deposit that never happens costs the message. The
  /// courier's own no-path verdict lands at 20 s, so this sits just past it.
  Duration depositAfter = const Duration(seconds: 30);

  final Map<String, Timer> _armed = {};

  /// Identifiers already left with an archiver.
  ///
  /// A copy is a copy: leaving a second one buys nothing and costs a send.
  /// Without this the retry ladder deposits again on every re-airing of the
  /// same unacknowledged message — measured on the bench as ten deposits of
  /// one message inside ten seconds, and two archivers handing the same mail
  /// back and forth because each re-air re-armed the other.
  final Set<String> _deposited = {};
  static const int _rememberMax = 512;

  /// A directed packet we just sent. Hold it for [depositAfter]; if no receipt
  /// has arrived by then, give a copy to our archivers.
  ///
  /// Everything about this is deliberately type-blind. The core carries
  /// packets and does not read them: a chat message, a file description, a
  /// group act and a receipt are all mail addressed to somebody who may be
  /// asleep, and the chat wapp has no idea any of this happens.
  ///
  /// [onBehalf] arms it for a packet somebody ELSE wrote: a visitor this
  /// station serves through its web page (XprsArchive.servesVisitor) has no
  /// archiver of their own, so the station it is standing next to does
  /// 12.8.3 step 1 for them — the copy leaves verbatim, with no `via:`,
  /// exactly as the author's own deposit would.
  /// Another name this install writes under (a bot it runs). Set by the
  /// owner of the bots.
  bool Function(String from)? alsoOurs;

  void armDeposit(String wire, {bool onBehalf = false}) {
    final p = XprsPacket.parse(wire);
    if (p == null) return;
    final dest = (p['d'] ?? '').trim().toUpperCase();
    final self = (selfCallsign?.call() ?? '').trim().toUpperCase();
    if (dest.isEmpty || self.isEmpty) return;
    final from = (p['f'] ?? '').trim().toUpperCase();
    // Only our own: the person's, or a bot this install runs (XPRS.md 3.3),
    // whose answers are left with a station like anybody's mail.
    final ours = from == self || (alsoOurs?.call(from) ?? false);
    if (!onBehalf && !ours) return;
    if (onBehalf && (from.isEmpty || from == self)) return;
    if (dest == self) return; // nobody deposits mail for themselves with themselves
    // A group has no mailbox (12.8.1). An e-mail address has one: its
    // gateway (XPRS.md 9.11.5, [holdersOf]). Without it a mail written
    // offline was told "Sent." and never left the phone (2026-12-22).
    if (!xprsAddressesStation(dest) && !xprsIsEmailDest(dest)) return;
    if (!xprsMayCarry(p)) return; // 13.11.1: local is for the bearers in range
    if (p.has('via')) return; // relayed traffic is not ours to deposit
    if (!worthKeeping(p)) return;
    final id = xprsIdentifier(p);
    if (_armed.containsKey(id) ||
        _deposited.contains(id) ||
        _resulted.contains(id)) {
      return;
    }
    // What a person says to a person (2026-12-19): every archive of the
    // writer, and every archive the recipient declared, gets a copy now,
    // delivered or not, so each of them holds the whole conversation. On a
    // metered link the copy waits the [depositAfter] window: unanswered it
    // goes then (the sender may be leaving), answered it waits for a link
    // that is not metered ([flushWaiting]).
    if (worthCarrying(p) && !(metered?.call() ?? false)) {
      unawaited(depositCopies(wire, id: id));
      return;
    }
    _armed[id] = Timer(depositAfter, () {
      _armed.remove(id);
      unawaited(worthCarrying(p)
          ? depositCopies(wire, id: id)
          : depositIfUnanswered(wire, id: id));
    });
  }

  /// Is this packet worth leaving with an archiver for later?
  ///
  /// Almost everything is: the core carries packets on a person's behalf and
  /// does not read them. The exception is the live negotiation of a transfer —
  /// a `cmd:file` carrying the chunk map the asker lacks RIGHT NOW, or the
  /// `t:result` answering one. Delivered tomorrow those ask a station to send
  /// bytes to somebody who stopped waiting, which is airtime spent on a
  /// question that has expired. `cmd:history` and a plain `cmd:file` are not
  /// this: they are still worth asking late.
  ///
  /// And no other command is (XPRS.md 11.4: commands are never carried).
  /// A `cmd:set`, `cmd:update` or `cmd:zdiag` delivered tomorrow acts on, or
  /// asks, a station somebody has since walked away from, and one sealed in
  /// `x:` is a WiFi password or a private key (11.10): left with an archiver
  /// it is a ciphertext of a secret, held by a stranger, for nothing. The two
  /// asks that are still worth asking late are the only ones kept.
  /// Is [p] something a person said to another person, which stations they
  /// meet carry for them over Bluetooth (USECASES.md 10, XPRS.md 12.8.3
  /// step 1)? The message, its receipt, a like, a picture's description,
  /// a group's membership act, an alert.
  ///
  /// Not the machinery that runs between two stations: an ask (`t:command`,
  /// `t:request`), its answer (`t:result`), a mailbox declaration, and a
  /// piece of a file (`off:`, `have:`). Each is useful to the two stations
  /// at the moment they talk, and carried for later it is airtime and
  /// battery spent on a question nobody is waiting for. A bench pair held
  /// 1,352 rows and not one was something a person wrote: 572 file asks,
  /// 307 history asks, 198 file pieces, the rest asks and answers
  /// (2026-12-09, performance.md 8.37). Those are handed over now or never
  /// ([MeshStore.liveFor]).
  static bool worthCarrying(XprsPacket p) {
    if (!worthKeeping(p)) return false;
    switch (p.type) {
      case 'command':
      case 'result':
      case 'request':
      case 'mailbox':
        return false;
      case 'file':
        return !(p.has('off') || p.has('have'));
    }
    return true;
  }

  static bool worthKeeping(XprsPacket p) {
    // The devices of the person ask the gateway for it (architecture.md 4).
    if (xprsOnlyForWhoAsks(p)) return false;
    // Who has a file now: whoever asks waits seconds and then asks somebody else. Left
    // as mail, each file of a torrent was one message nobody needed.
    if (p.type == 'request' && p['q'] == 'have') return false;
    if (p.type == 'command') {
      final cmd = p['cmd'];
      if (p.has('x') || (cmd != 'history' && cmd != 'file')) return false;
      return !(p.has('have') || p.has('off'));
    }
    if (p.type == 'result') return !(p.has('have') || p.has('off'));
    return true;
  }

  /// The deposit for an ask or another packet between two stations: only
  /// when nothing answered it inside the window. Public so a station that
  /// knows it has no path can deposit at once rather than wait out the
  /// window.
  Future<int> depositIfUnanswered(String wire, {String? id}) =>
      _deposit(wire, id: id, keepAnswered: false);

  /// The deposit for what a person says to a person ([worthCarrying]):
  /// delivered or not, one archive of the writer and one archive the
  /// recipient declared get a copy, and each hands it to the other archives
  /// of its person (12.9.9), so all of them hold the same conversation
  /// (2026-12-19). Answered already on a metered link: the copies wait for
  /// a link that is not ([flushWaiting]).
  Future<int> depositCopies(String wire, {String? id}) =>
      _deposit(wire, id: id, keepAnswered: true);

  Future<int> _deposit(String wire,
      {String? id, required bool keepAnswered}) async {
    final p = XprsPacket.parse(wire);
    if (p == null) return 0;
    final ident = id ?? xprsIdentifier(p);
    if (_deposited.contains(ident)) {
      XprsMailboxCounters.depositSkipped++;
      return 0;
    }
    final answered = _answered(ident);
    if (answered && !keepAnswered) {
      // Delivered or read: the copy would be spent on a message that arrived.
      XprsMailboxCounters.depositSkipped++;
      return 0;
    }
    // Answered on a metered link: the record can wait for Wi-Fi.
    final later = answered && (metered?.call() ?? false);
    final self = (selfCallsign?.call() ?? '').trim().toUpperCase();
    final dest = (p['d'] ?? '').trim().toUpperCase();
    bool fit(String c) => c.isNotEmpty && c != self && c != dest;
    // An e-mail address is written out by its gateway alone, so the gateway
    // is never one of a side that another archive answers for: when it is
    // also a chosen archive, it still gets a copy of its own (step 2).
    final gateways = xprsIsEmailDest(dest)
        ? {
            for (final c in holdersOf?.call(dest) ?? const <String>[])
              c.trim().toUpperCase()
          }
        : const <String>{};
    final preferred = [
      for (final c in archivers?.call() ?? const <String>[])
        if (fit(c.trim().toUpperCase()) &&
            !gateways.contains(c.trim().toUpperCase()))
          c.trim().toUpperCase(),
    ];
    final ledger = XprsCopyLedger.instance;
    var sent = 0, waiting = 0, extra = 0;

    // ONE archive of a side takes the copy: the first in its order that is
    // in reach and accepts it. The side's other archives get it from that
    // one (12.9.9: a person's archives keep each other in step), so in an
    // emergency one contact is enough, and nobody's bandwidth carries the
    // same copy three times. When none of them takes it now, the copy waits
    // for whichever comes back first ([flushWaiting]); the others then drop
    // it, as they will be handed it by that one.
    Future<bool> oneOf(List<String> side, {required bool waits}) async {
      if (side.isEmpty) return false;
      if (side.any((a) => ledger.has(ident, a))) return true;
      if (later) {
        for (final a in side) {
          _wait(a, ident, wire, unmetered: true, side: side);
        }
        waiting++;
        return false;
      }
      for (final a in side) {
        if (!(canHand?.call(a) ?? true)) continue;
        if (await _give(a, ident, wire, p.type, dest)) {
          sent++;
          return true;
        }
      }
      if (waits) {
        for (final a in side) {
          _wait(a, ident, wire, side: side);
        }
        waiting++;
      }
      return false;
    }

    // 1. One of the archives the operator chose, never none: the point of
    // naming them is that they end up holding the whole conversation.
    await oneOf(preferred, waits: true);

    // 2. One of the recipient's own archives (9.12: it is where they look),
    // for what a person says. Out of reach, it is left to our own archive,
    // which hands held mail to the recipient's declared mailboxes (12.8.1
    // step 1). Not for a person who keeps their words only with the
    // archives they chose.
    final seen = {...preferred};
    final theirs = keepAnswered && !(onlyChosen?.call() ?? false)
        ? [
            for (final c in holdersOf?.call(dest) ?? const <String>[])
              if (fit(c.trim().toUpperCase()) &&
                  xprsAddressesStation(c.trim().toUpperCase()) &&
                  seen.add(c.trim().toUpperCase()))
                c.trim().toUpperCase(),
          ]
        : const <String>[];
    final sentBefore = sent;
    // An e-mail address is written out by its gateway alone: out of reach,
    // the copy waits for it, as for a chosen archive.
    if (await oneOf(theirs, waits: xprsIsEmailDest(dest))) {
      extra++;
      if (sent > sentBefore) XprsMailboxCounters.depositTheirs++;
    }

    // 3. ONE more copy, with a station in reach now, while nothing answered
    // and none of the recipient's archives took one: the recipient's first
    // mailbox (an ask's case), then the best archiver heard. On the road the
    // chosen archivers are often out of reach and this is what keeps the
    // message; at home it is a spare. One, because every copy is somebody
    // else's bandwidth.
    if (!answered && extra == 0) {
      for (final c in [
        if (!keepAnswered) ...?holdersOf?.call(dest),
        ...?nearbyArchivers?.call(),
      ]) {
        final e = c.trim().toUpperCase();
        if (!fit(e) || !seen.add(e) || !xprsAddressesStation(e)) continue;
        if (ledger.has(ident, e)) {
          extra = 1; // given already
          break;
        }
        if (!(canHand?.call(e) ?? true)) continue;
        if (await _give(e, ident, wire, p.type, dest)) {
          sent++;
          extra = 1;
          XprsMailboxCounters.depositExtra++;
          break;
        }
      }
    }

    if (preferred.isEmpty && extra == 0 && sent == 0 && waiting == 0) {
      XprsMailboxCounters.depositNoArchiver++;
      return 0;
    }
    if (sent > 0 || waiting > 0) _remember(ident);
    if (sent > 0) {
      XprsMailboxCounters.deposited += sent;
      LogService.instance.add(
          'Mailbox: ${p.type} for $dest left with $sent station(s)'
          '${waiting > 0 ? ", $waiting waiting for reach or Wi-Fi" : ""}'
          '${keepAnswered ? " (one archive of each person, 12.8.3)" : " — no answer after ${depositAfter.inSeconds}s (12.7)"}');
    }
    return sent;
  }

  /// One copy to one station; true when it took it.
  Future<bool> _give(
      String a, String ident, String wire, String type, String dest) async {
    // VERBATIM, and with no `via:` of our own: this is not a relay, it is
    // the author handing a copy to a station that keeps mail (12.3). The
    // archiver stores exactly what the recipient must verify, signature
    // included, and the hop budget (13.1) is untouched.
    final ok = await (sendTo?.call(a, wire) ?? Future.value(false));
    if (ok) {
      XprsCopyLedger.instance.note(ident, a);
      // Where this message now is, for whoever wrote it (the Info page).
      if (!_machinery.contains(type)) onDeposited?.call(ident, a);
    } else {
      // Counted, never silent: "no archiver" and "the archiver did not take
      // it" otherwise look identical on the bench — nothing happened.
      XprsMailboxCounters.depositFailed++;
    }
    return ok;
  }

  void _remember(String ident) {
    _deposited.add(ident);
    if (_deposited.length > _rememberMax) {
      _deposited.remove(_deposited.first);
    }
  }

  // ── copies waiting for a chosen archiver to come back in reach ───────────

  /// Copies owed to an archive that was out of reach, or that wait for a
  /// link that is not metered, by archive. Bounded: past [waitingMax] the
  /// oldest goes, and a copy older than [waitingMaxAge] is not sent. A copy
  /// of an ask answered meanwhile is not sent either; a copy of what a
  /// person said is (the archive keeps the conversation, delivered or not).
  ///
  /// Each copy names its side (the archives of one person, 12.9.9): once one
  /// of them holds it, the others' entries are dropped, because that one
  /// hands it on.
  final Map<String, List<(String, String, int, bool, List<String>)>>
      _waiting = {};
  static const int waitingMax = 512;
  static const Duration waitingMaxAge = Duration(days: 3);
  int _waitingCount = 0;

  int get waitingCount => _waitingCount;

  void _wait(String a, String ident, String wire,
      {bool unmetered = false, List<String> side = const []}) {
    final list = _waiting.putIfAbsent(a, () => []);
    if (list.any((e) => e.$1 == ident)) return;
    list.add((ident, wire, nowMs(), unmetered, side));
    _waitingCount++;
    XprsMailboxCounters.depositWaiting++;
    while (_waitingCount > waitingMax) {
      final oldest = _waiting.entries
          .where((e) => e.value.isNotEmpty)
          .reduce((x, y) => x.value.first.$3 <= y.value.first.$3 ? x : y);
      oldest.value.removeAt(0);
      _waitingCount--;
    }
  }

  /// Copies owed to their station again although the ledger says they
  /// were handed once ([handAgain]).
  final Set<String> _again = {};

  /// [wire] to [archive] again, although it was handed once: the station
  /// that must act on it has not confirmed (an e-mail gateway's receipt,
  /// xprs_email_sender.dart). Now when it is in reach, else when it comes
  /// back ([flushWaiting]). True when it was handed now.
  Future<bool> handAgain(String archive, String wire) async {
    final p = XprsPacket.parse(wire);
    final a = archive.trim().toUpperCase();
    if (p == null || a.isEmpty) return false;
    final ident = xprsIdentifier(p);
    if (canHand?.call(a) ?? true) {
      if (await _give(a, ident, wire, p.type, (p['d'] ?? '').trim())) {
        return true;
      }
    }
    _again.add(ident);
    _wait(a, ident, wire, side: [a]);
    return false;
  }

  /// Asks of ours a `t:result` answered. Bounded, oldest out first.
  final Set<String> _resulted = {};

  /// A `t:result` to [p]`r:`. An ask is answered by that, whatever its code:
  /// 404 is an answer, and it names who else to try (12.6). No receipt ever
  /// comes for one, so every ask, answered within the second, was left with
  /// other archives 30 s later all the same (measured 2026-12-23: 20 asks, 20
  /// answers at once, 20 asks sent again).
  void noteResult(XprsPacket p) {
    final id = (p['r'] ?? '').trim();
    final asked = _armed.remove(id);
    if (asked != null) {
      asked.cancel();
      XprsMailboxCounters.depositSkipped++;
    } else if (id.isEmpty ||
        (p['d'] ?? '').trim().toUpperCase() !=
            (selfCallsign?.call() ?? '').trim().toUpperCase()) {
      return; // no ask of ours; one so quick it is not armed yet is kept
    }
    _resulted.add(id);
    if (_resulted.length > _rememberMax) _resulted.remove(_resulted.first);
  }

  bool _answered(String ident) {
    if (_resulted.contains(ident)) return true;
    final state = outboxState?.call(ident);
    if (state != null) return state != 'sent';
    return receiptSeen?.call(ident) ?? false;
  }

  /// A chosen archiver may be back in reach: hand it what waits for it.
  ///
  /// Called on the events that bring one back (a socket up, an uplink up)
  /// and by the minute sweep; nothing is checked when nothing waits.
  Future<int> flushWaiting() async {
    if (_waitingCount == 0) return 0;
    final now = nowMs();
    final onMetered = metered?.call() ?? false;
    final ledger = XprsCopyLedger.instance;
    bool stale((String, String, int, bool, List<String>) e) {
      if (now - e.$3 > waitingMaxAge.inMilliseconds) return true;
      // Another archive of the same side took it: it hands it on.
      if (!_again.contains(e.$1) && e.$5.any((s) => ledger.has(e.$1, s))) {
        return true;
      }
      // An ask answered meanwhile is spent; what a person said is kept.
      final p = XprsPacket.parse(e.$2);
      return p != null && !worthCarrying(p) && _answered(e.$1);
    }

    var sent = 0;
    for (final a in _waiting.keys.toList()) {
      final list = _waiting[a]!;
      final before = list.length;
      list.removeWhere(stale);
      _waitingCount -= before - list.length;
      if (!(canHand?.call(a) ?? true)) {
        if (list.isEmpty) _waiting.remove(a);
        continue; // still away
      }
      final go = [
        for (final e in list)
          if (!(e.$4 && onMetered)) e,
      ];
      list.removeWhere((e) => go.contains(e));
      _waitingCount -= go.length;
      if (list.isEmpty) _waiting.remove(a);
      for (final (ident, wire, _, _, side) in go) {
        if (!_again.remove(ident)) {
          if (ledger.has(ident, a)) continue;
          // Taken by another of its side earlier in this same pass.
          if (side.any((s) => ledger.has(ident, s))) continue;
        }
        final p = XprsPacket.parse(wire);
        if (p == null) continue;
        final dest = (p['d'] ?? '').trim().toUpperCase();
        if (await _give(a, ident, wire, p.type, dest)) {
          sent++;
          XprsMailboxCounters.deposited++;
          XprsMailboxCounters.depositLate++;
        }
      }
    }
    if (sent > 0) {
      LogService.instance.add(
          'Mailbox: $sent copy(ies) left with a chosen archiver back in reach');
    }
    return sent;
  }

  /// `t:mailbox hold:` — where this station's mail should be left (13.12).
  ///
  /// Composed and aired whenever the archiver list changes, because it is the
  /// only way anybody else can learn where to send a receipt, and a receipt
  /// that never reaches the holder is why an archiver re-airs mail that
  /// arrived days ago.
  List<String> declaration(
      {required String self, required List<String> holds, String? since}) {
    final me = self.trim().toUpperCase();
    final list = holds
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty && c != me)
        .toList();
    if (me.isEmpty) return const [];
    final ts = xprsNowTs();
    return [
      for (final l in pieces(list, self: me, since: since))
        XprsPacket.of({
          't': 'mailbox',
          'f': me,
          'ts': ts,
          ...xprsArchiveFields(l.join(',')),
          'since': since,
        }).encode()
    ];
  }

  /// [holds] cut into lists that each fit one signed packet (9.12) with both
  /// keys, `hold:` and `archive:` (xprs_archive_key.dart).
  /// A person names as many archives as they like: what does not fit goes in
  /// further declarations of the same `ts:`, which are read as one list
  /// (XprsArchive.holdersFor). The first carries the ones that come first.
  static List<List<String>> pieces(Iterable<String> holds,
      {required String self, String? since}) {
    final out = <List<String>>[];
    var at = <String>[];
    bool fits(List<String> l) =>
        XprsPacket.of({
          't': 'mailbox', 'f': self, 'ts': '2026-01-01_00:00:00',
          ...xprsArchiveFields(l.join(',')), 'since': since,
        }).byteLength + _signature <= XprsPacket.maxBytes;
    for (final h in holds) {
      if (at.isNotEmpty && !fits([...at, h])) {
        out.add(at);
        at = <String>[];
      }
      at.add(h);
    }
    if (at.isNotEmpty) out.add(at);
    return out;
  }

  /// ` sig:` and its 60 characters.
  static const int _signature = 65;

  Future<bool> declare() async {
    final self = (selfCallsign?.call() ?? '').trim().toUpperCase();
    final wires = declaration(
        self: self,
        holds: (declared ?? archivers)?.call() ?? const <String>[],
        since: since?.call());
    if (wires.isEmpty || publish == null) return false;
    for (final w in wires) {
      await publish!(w);
    }
    XprsMailboxCounters.declared++;
    LogService.instance.add('Mailbox: declared ${[for (final w in wires) xprsArchivesCsv(XprsPacket.parse(w) ?? const XprsPacket([]))].join(' ')} '
        'as this station\'s mailbox (13.12)');
    return true;
  }

  /// Everyone besides the sender who should hear a receipt for [source].
  ///
  /// Two kinds, and both are stations that may be HOLDING a copy right now:
  ///
  ///   - the relays in `via:`: they carried it, so they have it;
  ///   - the sender's declared mailboxes: the sender deposited with them, and
  ///     they will keep re-delivering until somebody tells them not to.
  ///
  /// This is the join that was missing. A receipt that goes only to the sender
  /// ends the sender's ladder and leaves every holder still trying — and the
  /// sender is precisely the station that is offline, which is why an archiver
  /// held the copy in the first place.
  List<String> receiptFanout(XprsPacket source, {required String selfBase}) {
    final self = selfBase.trim().toUpperCase();
    final from = (source['f'] ?? '').trim().toUpperCase();
    final out = <String>[];
    void add(String c) {
      final v = c.trim().toUpperCase();
      if (v.isEmpty || v == self || v == from || out.contains(v)) return;
      if (!xprsAddressesStation(v)) return;
      out.add(v);
    }

    for (final v in (source['via'] ?? '').split(',')) {
      add(v);
    }
    for (final h in holdersOf?.call(from) ?? const <String>[]) {
      add(h);
    }
    return out;
  }

  /// The archiver's own duty: try again, for everything held whose recipient
  /// is reachable now.
  ///
  /// The release-on-hearing of 12.8.1 covers the recipient that SPEAKS to us.
  /// An always-on archiver on the internet mostly does not hear the recipient
  /// speak — it learns the recipient exists because a path to them appeared —
  /// so without this sweep an internet mailbox holds mail forever while the
  /// recipient sits online three hops away.
  ///
  /// [max] bounds one round: a release is a page (12.8.2), and a backlog of
  /// two hundred must not become two hundred sends in one second.
  /// One sweep at a time. A sweep awaits each send, and a second one started
  /// meanwhile (a socket registering, the minute tick) read the same rows
  /// before the first had dropped them: measured as the same eight packets
  /// delivered twice within a second.
  bool _sweeping = false;

  /// Asked for while one ran: that one had read its rows already, and a message
  /// that came in meanwhile waited for the next minute (up to 76 s, 2026-12-31).
  bool _sweepAgain = false;

  /// Does this device carry other people's mail over the internet now
  /// (PowerState.worksForOthers)?
  bool Function() worksForOthers = () => PowerState.instance.worksForOthers;

  /// Is [call] here: heard directly on a radio or the LAN, or on a socket
  /// with this station?
  bool Function(String call)? here;

  /// Is [call] one of this station's own names?
  bool Function(String call)? mine;

  Future<int> sweepHeld({int max = 8}) async {
    if (_sweeping) {
      _sweepAgain = true;
      return 0;
    }
    _sweeping = true;
    var n = 0;
    try {
      // The minute's other half: copies waiting for a chosen archiver that
      // was out of reach. Nothing is looked at when nothing waits.
      if (_waitingCount > 0) await flushWaiting();
      do {
        _sweepAgain = false;
        n += await _sweepHeld(max: max);
        // Once more for what was asked meanwhile. Not on and on: the rest of a
        // long list is the next minute's, as before.
      } while (_sweepAgain && n < max);
      return n;
    } finally {
      _sweeping = _sweepAgain = false;
    }
  }

  Future<int> _sweepHeld({required int max}) async {
    final rows = held?.call() ?? const <HeldMail>[];
    if (rows.isEmpty) return 0;
    final me = (selfCallsign?.call() ?? '').trim().toUpperCase();
    // One asker, one question (12.9.4, 12.10.2): of several held asks from
    // the same station to the same station about the same thing, only the
    // newest is still a question; the rest are the ones it already gave up
    // on. Rows arrive newest first per target.
    final asked = <String>{};
    var done = 0;
    for (final m in rows) {
      final q = _askKey(m);
      final hp = XprsPacket.parse(m.wire);
      if (hp != null && staleReceipt(hp)) {
        drop?.call(m.key);
        XprsMailboxCounters.receiptsExpired++;
        continue;
      }
      // Parked by a version that pushed e-mail: its reader asks for it.
      if (hp != null && xprsOnlyForWhoAsks(hp)) {
        drop?.call(m.key);
        continue;
      }
      // A held `t:result` is the answer to an ask, which gets no receipt
      // either.
      final once = q != null || hp?.type == 'result' || hp?.type == 'receipt';
      if (q != null && !asked.add(q)) {
        drop?.call(m.key);
        XprsMailboxCounters.asksSuperseded++;
        continue;
      }
      if (done >= max) break;
      // Never "deliver" to ourselves. A copy of our OWN mail sits in this same
      // store — the courier parks one so a carrier can pick it up — and
      // sweeping it would put a packet on the air addressed to this station,
      // which every neighbour then hears us relay to nobody.
      if (m.target.trim().toUpperCase() == me) {
        XprsMailboxCounters.sweepSkipped++;
        continue;
      }
      if (!(reachable?.call(m.target) ?? false)) {
        XprsMailboxCounters.sweepSkipped++;
        continue;
      }
      // On battery other people's mail is handed to whoever is HERE (heard
      // on Bluetooth or the LAN, or on a socket), never sent after them over
      // the internet: that waits for the charger. Our own goes either way.
      if (!worksForOthers() &&
          !(mine?.call(hp?['f'] ?? '') ?? false) &&
          !(here?.call(m.target) ?? false)) {
        XprsMailboxCounters.sweepWaiting++;
        continue;
      }
      noteAttempt?.call(m.key);
      // Delivering somebody else's mail IS a relay, so we sign it as one:
      // `via:` gains this station's callsign (12.8.1), which costs the packet
      // nothing it can spare and buys the two things custody needs. The loop
      // check gets an entry, and — the reason the receipt loop used to hang
      // open — the RECIPIENT learns who is holding a copy, and can tell that
      // station to stop. A sender that is asleep cannot pass the message on,
      // and the recipient has no other way to know an archiver was involved.
      var out = m.wire;
      final held = XprsPacket.parse(m.wire);
      if (held != null && me.isNotEmpty && !xprsVia(held).contains(me)) {
        final carried = xprsAppendVia(held, me);
        if (carried.fits) out = carried.encode();
      }
      final ok = await (sendTo?.call(m.target, out) ?? Future.value(false));
      if (!ok) continue;
      done++;
      XprsMailboxCounters.sweepDelivered++;
      // An ask, or the answer to one, is handed over once. Nothing will ever
      // come back to end its custody, and an asker still waiting asks again
      // (12.10.2), which deposits a fresh copy.
      if (once) {
        drop?.call(m.key);
        XprsMailboxCounters.asksHandedOver++;
      }
    }
    if (done > 0) {
      LogService.instance
          .add('Mailbox: delivered $done held packet(s) to reachable '
              'recipients (12.8.1)');
    }
    return done;
  }

  /// Is [p] handed over once and then let go (12.8.2)? An ask or the answer
  /// to one: nothing ever comes back to end its custody. Every path that
  /// releases held packets asks this, the sweep and the release on hearing.
  ///
  /// A receipt too (2026-11-27): it is what ends the writer's retry ladder,
  /// so it is carried back like any mail, but nothing ever acknowledges a
  /// receipt, and a holder kept handing the same one to the writer at every
  /// sighting until it aged out. Handed to the writer once, it is delivered;
  /// another holder, or the next sighting of a copy still held elsewhere,
  /// covers the one the writer missed.
  static bool handOverOnce(XprsPacket p) =>
      p.type == 'command' || p.type == 'result' || p.type == 'receipt';

  /// How long a carried receipt is worth handing over (2026-11-27). A writer
  /// gone longer than this has long since given the message up or learned
  /// of it another way; after it the receipt is dropped, not sent.
  static const Duration receiptMaxAge = Duration(days: 3);

  /// Is [p] a receipt older than [receiptMaxAge]? A receipt with no readable
  /// `ts:` is not judged old.
  static bool staleReceipt(XprsPacket p, {int? nowMs}) {
    if (p.type != 'receipt') return false;
    final ts = xprsParseTs(p['ts']);
    if (ts == null) return false;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return now - ts > receiptMaxAge.inMilliseconds;
  }

  /// `asker>target|cmd|kind|only|file` for a held command, null for mail.
  static String? _askKey(HeldMail m) {
    final p = XprsPacket.parse(m.wire);
    if (p == null || p.type != 'command') return null;
    final f = (p['f'] ?? '').trim().toUpperCase();
    return '$f>${m.target.trim().toUpperCase()}|${p['cmd'] ?? ''}'
        '|${p['kind'] ?? ''}|${p['only'] ?? ''}|${p['file'] ?? ''}';
  }

  void debugReset() {
    for (final t in _armed.values) {
      t.cancel();
    }
    _armed.clear();
    _resulted.clear();
    _deposited.clear();
    _waiting.clear();
    _again.clear();
    _waitingCount = 0;
    _sweeping = _sweepAgain = false;
    canHand = null;
    nearbyArchivers = null;
    metered = null;
    onlyChosen = null;
    nowMs = () => DateTime.now().millisecondsSinceEpoch;
  }
}
