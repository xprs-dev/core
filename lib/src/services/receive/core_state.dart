/*
 * core_state — the core tells a wapp its state moved, so nothing has to ask.
 *
 * The event bus carried packets and nothing else. That was a real gap rather
 * than an omission: most of what a wapp draws is not a packet at all — the
 * station list, the traffic ring, the Reticulum graph, the archive's counters
 * — and with no way to be TOLD any of it changed, a wapp had exactly one
 * option, which was to ask on a timer.
 *
 * Measured across this tree before this file existed:
 *
 *   xprs       every 3 s   re-encodes 200 sightings + the station list to JSON
 *   mesh       every 2 s   re-encodes the whole Reticulum graph and hub list
 *   bluetooth  every 2 s   re-pushes the mesh topology
 *   archiver   every 5 s   re-reads the archive and node status
 *
 * All four ran whether or not anything had happened, forever, while the page
 * was open. docs/performance.md §3.2 has a name for this shape ("work redone
 * forever") and this is the largest instance of it in the app.
 *
 * ── What is published, and what is not ───────────────────────────────────
 *
 * A notification, not the data: `{"topic":…,"rev":N}`. The wapp then reads
 * what it already knows how to read (`hal_xprs_traffic`, `hal_rns_nodes`, …).
 * Pushing the payload would mean encoding it for every publication whether or
 * not anybody is subscribed, which is the cost we are removing.
 *
 * ── Coalescing is the point, not an optimisation ─────────────────────────
 *
 * A busy minute is hundreds of sightings. One publication per sighting would
 * be worse than the 3-second poll it replaces: the wapp re-reads the WHOLE
 * ring each time, so N notifications cost N full encodes. Changes inside one
 * window collapse into a single publication carrying the latest revision,
 * which is all a reader that re-reads everything can use.
 */
import 'dart:async';
import 'dart:convert';

import '../events/wapp_event_broker.dart';

class CoreState {
  CoreState._();
  static final CoreState instance = CoreState._();

  /// The station table and the traffic ring ([XprsMonitor]).
  static const monitor = 'core.monitor';

  /// Reticulum's announced nodes and the hubs behind them.
  static const rnsGraph = 'core.rns.graph';

  /// The BLE mesh neighbour table and its routes.
  static const meshTopology = 'core.mesh.topology';

  /// The archive's counters and what this station is holding for others.
  static const archive = 'core.archive';

  /// A shared file's fetch state moved: absent → seeking → fetching → ready
  /// (or failed). The event carries {topic, rev}; the wapp reads the file's
  /// state with hal_media_state. Coalesced like the rest, so a burst of chunks
  /// arriving is one publication.
  static const media = 'core.media';

  /// USB flashing moved: a device appeared, a probe answered, a download or
  /// a write advanced, a session ended. The wapp reads hal_flash_state.
  static const flash = 'core.flash';

  /// A radio on USB: plugged in or out, set, or something was heard on it.
  /// The wapp reads hal_radio_state.
  static const radio = 'core.radio';

  /// A firmware update over the air moved (xprs_fw_update.dart): a phone
  /// sending one over Bluetooth, or a carrier station reporting. The wapp
  /// reads hal_fwup_state.
  static const fwup = 'core.fwup';

  /// A background task started, finished, paused or failed.
  static const tasks = 'core.tasks';

  /// Closed-group membership moved: an act was accepted, or a roster replayed
  /// differently (§26). Group membership is a core feature every wapp can use,
  /// so it is announced like any other core state.
  static const groups = 'core.groups';

  /// The public rooms' moderation moved (XPRS.md 10.10.3): a listed
  /// moderator removed a message, or the published list changed. A wapp
  /// reads `hal_xprs_group_moderation("*")` and `hal_xprs_group_role_at("*")`
  /// again on it; what a removal looks like is the wapp's.
  static const moderation = 'core.moderation';

  /// Somebody became findable by name, or changed their name: a verified
  /// `t:identity` was stored, heard or replayed by an archiver (XPRS.md
  /// 12.9.4). Search reads `XprsArchive.names` again on it.
  static const names = 'core.names';

  /// The owner's notes on people changed (PeopleBook): a nickname, a note,
  /// a tag or a probable place. A wapp showing names reads
  /// `hal_people_get` / `hal_people_find` again on it.
  static const people = 'core.people';

  /// A datagram arrived on a wapp's own Reticulum tag. Per tag, because two
  /// wapps' private protocols are not each other's business:
  /// `core.datagram.<tag>`.
  ///
  /// The datagram already sits in that wapp's queue and is read the way it
  /// always was, with `hal_rns_recv`. What changes is that the wapp is TOLD,
  /// instead of asking once a second forever on the chance one arrived.
  static String datagram(String tag) => 'core.datagram.$tag';

  /// What a visit to another station learned (services/station): its rooms,
  /// a room's folders and items. Read with `hal_station_read`.
  static const station = 'core.station';

  /// Somebody visited this station's page (StationVisitors). The owner's
  /// figures are read with `hal_station_read {"get":"visitors"}`.
  static const visitors = 'core.visitors';

  /// A mail or an attachment the Emails wapp asked to open changed state
  /// (bridges/email/xprs_email_reader.dart). Read with `hal_email`.
  static const email = 'core.email';

  /// Every fixed topic this file publishes, for the subscription UI and for a
  /// test that wants to assert the list rather than a literal. `datagram` is
  /// not here: its topics are named after a wapp, not after core state.
  static const List<String> topics = [
    monitor,
    rnsGraph,
    meshTopology,
    archive,
    media,
    tasks,
    groups,
    moderation,
    names,
    people,
    station,
    visitors,
    email,
  ];

  /// How long changes are collected before one publication goes out.
  ///
  /// Short enough that a screen feels live, long enough that a burst of
  /// packets is one publication. A reader re-reads its whole view on each
  /// one, so the window is what stands between "told when it changed" and
  /// "told once per packet", which would cost more than the poll.
  static const Duration window = Duration(milliseconds: 250);

  /// The station table and traffic ring move with every packet heard: on a
  /// busy LAN several a second. A reader of it redraws whole lists (the XPRS
  /// and Mesh screens), so it is told at most once a second; every other
  /// topic keeps [window].
  static const Duration monitorWindow = Duration(seconds: 1);

  final Map<String, int> _revision = {};
  final Set<String> _pending = {};
  Timer? _flush;
  bool _monitorPending = false;
  Timer? _monitorFlush;

  static int published = 0;
  static int coalesced = 0;

  /// Test seam: what went out, without standing up an engine.
  static void Function(String topic, int rev)? onPublish;

  /// The state behind [topic] moved. Cheap and safe to call from a hot path:
  /// it bumps a counter and, only if anybody is listening, arms one timer.
  ///
  /// The revision moves either way, so a wapp that subscribes later still sees
  /// a number that reflects everything that happened — and it read its whole
  /// view at init regardless, which is what a revision is compared against.
  void changed(String topic) {
    _revision[topic] = (_revision[topic] ?? 0) + 1;
    // Nobody subscribed: there is nothing to deliver, so do not arm a timer to
    // deliver it. Silence has to cost nothing for any of this to be an
    // improvement on the poll it replaces.
    if (!WappEventBroker.instance.hasSubscriber(topic)) return;
    if (topic == monitor) {
      if (_monitorPending) coalesced++;
      _monitorPending = true;
      _monitorFlush ??= Timer(monitorWindow, _flushMonitor);
      return;
    }
    if (!_pending.add(topic)) coalesced++;
    _flush ??= Timer(window, _flushNow);
  }

  void _flushMonitor() {
    _monitorFlush = null;
    if (!_monitorPending) return;
    _monitorPending = false;
    _publish(monitor);
  }

  /// Current revision of [topic] — what the last publication carried.
  int revisionOf(String topic) => _revision[topic] ?? 0;

  void _flushNow() {
    _flush = null;
    if (_pending.isEmpty) return;
    _due.addAll(_pending);
    _pending.clear();
    _nextDue();
  }

  /// One topic a turn: whoever listens to several (Chat, to five of them) did
  /// the work of all in one, 197 ms after a start (TANK2, app performance.md
  /// 8.69). Armed only while a topic is left.
  void _nextDue() {
    _turn?.cancel();
    _turn = null;
    if (_due.isEmpty) return;
    final topic = _due.first;
    _due.remove(topic);
    if (_due.isNotEmpty) _turn = Timer(Duration.zero, _nextDue);
    _publish(topic);
  }

  final Set<String> _due = {};
  Timer? _turn;

  void _publish(String topic) {
    final rev = _revision[topic] ?? 0;
    WappEventBroker.instance
        .publish('core', topic, jsonEncode({'topic': topic, 'rev': rev}));
    published++;
    try {
      onPublish?.call(topic, rev);
    } catch (_) {}
  }

  /// Publish whatever is pending right now instead of at the end of the
  /// window. For a test, and for a caller that has just finished a batch and
  /// knows no more is coming.
  void flushForTest() {
    _flush?.cancel();
    _flushNow();
    while (_due.isNotEmpty) {
      _nextDue();
    }
    _monitorFlush?.cancel();
    _flushMonitor();
  }

  static void debugReset() {
    instance._flush?.cancel();
    instance._flush = null;
    instance._monitorFlush?.cancel();
    instance._monitorFlush = null;
    instance._monitorPending = false;
    instance._turn?.cancel();
    instance._turn = null;
    instance._due.clear();
    instance._pending.clear();
    instance._revision.clear();
    published = 0;
    coalesced = 0;
    onPublish = null;
  }
}
