/*
 * xprs_archiver_access — who may use this device's archiver (its X3).
 *
 * An archiver is open to anybody by default (XPRS.md 12: a public archiver
 * keeps strangers' publications and holds mail for whoever declares it). Its
 * owner may want it to be a closed circle instead: the family's archiver,
 * the club's, a few friends' — they name it as their archiver, and nobody
 * else can store anything there. And, open or closed, the owner may put one
 * person out.
 *
 * Two facts, both the owner's, kept on the device:
 *
 *   closed    only the owners and [members] use it. On the wire this is
 *             11.9's `use:listed` with the members in `first:` (the policy
 *             answer and an owner's `cmd:set` carry it; no new word), and
 *             the announcement says `room:no` (13.0.2), so strangers'
 *             phones do not pick it on their own;
 *   blocked   never served and nothing of theirs kept, whatever the mode.
 *             Never aired.
 *
 * [admits] is the one answer every door asks (docs/architecture.md 3: the
 * core decides, the screen forwards intent):
 *
 *   - the receive funnel: a stranger's publication or mail is kept only from
 *     somebody admitted, or for an admitted recipient (xprsAdmitTier
 *     `admitted`), and a declaration from somebody not admitted opens no
 *     door (XprsArchive.hasActiveDecl) and is not counted (caredFor);
 *   - the history server: somebody not admitted is answered as a private
 *     station answers a stranger, its own publications only, and `cmd:put`
 *     is refused with 403;
 *   - the visitor's page: no mailbox is offered to somebody not admitted,
 *     and a member always has room.
 *
 * What it never touches: the device's own owners (always admitted), mail
 * addressed to this device or its people, closed groups this station is in,
 * and custody: a message left with this station for somebody nearby is
 * carried whoever wrote it (docs/store-and-forward.md 5.5). An archiver
 * closed to a person is not a relay closed to them.
 *
 * Change arrives as an event: [revision] moves on every change, and the
 * receive funnel's snapshot and the announcement are redone by whoever wired
 * [onChanged] (MeshService).
 */
library;

import 'package:reticulum/reticulum.dart';

import '../../profile/device_identity.dart';
import '../../util/observable.dart';
import '../preferences_service.dart';

class XprsArchiverAccess {
  XprsArchiverAccess._();
  static final XprsArchiverAccess instance = XprsArchiverAccess._();

  bool _closed = false;
  Set<String> _members = const {};
  Set<String> _blocked = const {};
  bool _loaded = false;

  /// Moves on every change, for a screen that shows the lists.
  final Observable<int> revision = Observable(0);

  /// Told after every change (the funnel's policy, the announcement).
  void Function()? onChanged;

  /// Most people a list holds. A person's own list of friends, not a
  /// directory: bounded so a set lookup on the receive path stays one.
  static const int maxPeople = 1000;

  static String _base(String c) =>
      NostrCrypto.bareCallsign(c.trim()).trim().toUpperCase();

  void _ensure() {
    if (_loaded) return;
    final p = PreferencesService.instanceSync;
    if (p == null) return;
    _loaded = true;
    _closed = p.xprsAccessClosed;
    _members = {for (final c in p.xprsAccessMembers) _base(c)}..remove('');
    _blocked = {for (final c in p.xprsAccessBlocked) _base(c)}..remove('');
  }

  /// Read the preferences again (a profile switch, a restore).
  void reload() {
    _loaded = false;
    _ensure();
    _changed(save: false);
  }

  bool get closed {
    _ensure();
    return _closed;
  }

  /// The people allowed in a closed archiver, sorted.
  List<String> get members {
    _ensure();
    return _members.toList()..sort();
  }

  /// The people put out, sorted.
  List<String> get blocked {
    _ensure();
    return _blocked.toList()..sort();
  }

  bool isMember(String call) {
    _ensure();
    return _members.contains(_base(call));
  }

  bool isBlocked(String call) {
    _ensure();
    return _blocked.contains(_base(call));
  }

  /// The device's own people: its X3 and its owners (11.9).
  static bool _isOwner(String b) {
    final dev = DeviceIdentity.instance;
    if (!dev.ready) return false;
    if (_base(dev.callsign) == b) return true;
    for (final o in dev.owners()) {
      if (_base(o) == b) return true;
    }
    return false;
  }

  /// May [call] use this archiver: be served what it keeps for others, and
  /// have their words and mail kept here?
  bool admits(String call) {
    _ensure();
    final b = _base(call);
    if (b.isEmpty) return false;
    // The common case, an open archiver with nobody put out, costs nothing
    // on the receive path (performance.md 4.2).
    if (!_closed && _blocked.isEmpty) return true;
    if (_isOwner(b)) return true;
    if (_blocked.contains(b)) return false;
    return !_closed || _members.contains(b);
  }

  /// Is traffic from [from] to [to] (empty: to everybody) this archiver's
  /// to keep? Somebody blocked is never; otherwise either end admitted: a
  /// member's mail is held for them whoever wrote it.
  bool admitsTraffic(String from, String to) {
    _ensure();
    if (!_closed && _blocked.isEmpty) return true;
    final f = _base(from);
    if (!_isOwner(f) && _blocked.contains(f)) return false;
    return admits(f) || (to.trim().isNotEmpty && admits(to));
  }

  /// Is traffic from [from] to [to] a member's, on a closed public
  /// archiver? Then it is kept on the protected shelf, never evicted as a
  /// stranger's (the shelf a served visitor's mail is on, 12.7): the circle
  /// chose this archiver to keep it.
  bool protects(String from, String to) {
    _ensure();
    if (!_closed || _members.isEmpty) return false;
    if (!(PreferencesService.instanceSync?.xprsPublicArchiver ?? false)) {
      return false;
    }
    final f = _base(from);
    if (_blocked.contains(f)) return false;
    return _members.contains(f) ||
        (to.trim().isNotEmpty && _members.contains(_base(to)));
  }

  // ── the owner's changes ──────────────────────────────────────────────────

  void setClosed(bool v) {
    _ensure();
    if (_closed == v) return;
    _closed = v;
    _changed();
  }

  /// Let [call] in: a member, and no longer blocked.
  void allow(String call) {
    _ensure();
    final b = _base(call);
    if (b.isEmpty || _members.length >= maxPeople) return;
    _members = {..._members, b};
    _blocked = {..._blocked}..remove(b);
    _changed();
  }

  /// Put [call] out: not a member any more, and blocked.
  void block(String call) {
    _ensure();
    final b = _base(call);
    if (b.isEmpty || _isOwner(b) || _blocked.length >= maxPeople) return;
    _blocked = {..._blocked, b};
    _members = {..._members}..remove(b);
    _changed();
  }

  /// Forget [call] in both lists: back to whatever the mode says.
  void forget(String call) {
    _ensure();
    final b = _base(call);
    if (!_members.contains(b) && !_blocked.contains(b)) return;
    _members = {..._members}..remove(b);
    _blocked = {..._blocked}..remove(b);
    _changed();
  }

  /// An owner's `cmd:set first:` (11.9): the members, replaced.
  void setMembers(Iterable<String> calls) {
    _ensure();
    _members = {for (final c in calls.take(maxPeople)) _base(c)}..remove('');
    _blocked = _blocked.difference(_members);
    _changed();
  }

  void _changed({bool save = true}) {
    if (save) {
      final p = PreferencesService.instanceSync;
      if (p != null) {
        p.xprsAccessClosed = _closed;
        p.xprsAccessMembers = members;
        p.xprsAccessBlocked = blocked;
      }
    }
    revision.value = revision.value + 1;
    onChanged?.call();
  }

  /// Tests: forget everything, persist nothing.
  void debugSet({bool closed = false, Set<String> members = const {},
      Set<String> blocked = const {}}) {
    _loaded = true;
    _closed = closed;
    _members = {for (final c in members) _base(c)};
    _blocked = {for (final c in blocked) _base(c)};
  }
}
