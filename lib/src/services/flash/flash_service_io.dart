/// Flashing a board over USB: the core's one door.
///
/// A wapp asks (scan, probe, fetch, write, cancel) and watches one topic,
/// `core.flash`; it reads the whole state back with hal_flash_state. Serial
/// ports, the ROM loader, the catalogue and the files are all here, never in
/// a wapp (docs/architecture.md: a wapp says what it wants, the core owns
/// every device and every lane).
///
/// Threading: the Linux port blocks in poll/read, so a Linux session is a
/// worker isolate that posts progress back; the Android port is a platform
/// channel, which lives on the main isolate (docs/architecture.md 2), so
/// its session runs there as a chain of awaits, with the bridge taking a
/// run of blocks per trip (transactMany) so an image is a hundred trips and
/// not 1,500. Neither hashes a whole image in one go: the MD5 grows block
/// by block as the bytes go out. `drainStats` feeds the minute `perf:` line
/// so a session's cost is visible (performance.md 8.1).
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../profile/profile_service.dart';
import '../background_service.dart';
import '../log_service.dart';
import '../receive/core_state.dart';
import 'esp_image.dart';
import 'esp_rom_loader.dart';
import 'flash_catalog.dart';
import 'flash_catalog_io.dart';
import 'nrf52_dfu.dart';
import 'serial/serial_linux_io.dart';
import 'serial/serial_port.dart';
import 'station_console.dart';
import 'package:xprs_core/src/platform/core_host.dart';

class FlashPhase {
  static const idle = 'idle';
  static const scanning = 'scanning';
  static const probing = 'probing';
  static const fetching = 'fetching';
  static const writing = 'writing';
  static const verifying = 'verifying';
  /// Written; now telling the booting board who owns it, on its console.
  static const claiming = 'claiming';
  /// Writing settings on a running board's console.
  static const configuring = 'configuring';
  static const done = 'done';
  static const failed = 'failed';
}

/// What a session was asked to do, sendable to an isolate.
class _Job {
  final String kind; // probe | write | setup | nrf52ask | nrf52touch | nrf52dfu
  final String portId;
  final bool nativeUsb;
  final String family; // expected, for write
  final List<Map<String, Object>> parts; // {name, offset, path}
  final List<Map<String, Object>> wipe; // {name, offset, size}
  /// Who the board belongs to once written (station_console.dart); null
  /// when there is no profile to give it to.
  final ConsoleOwner? owner;

  /// Settings written on the console once the board runs (XPRS.md 11.10's
  /// setup keys, station_console.dart); empty for none.
  final ConsoleSetup setup;
  const _Job(this.kind, this.portId, this.nativeUsb,
      {this.family = '',
      this.parts = const [],
      this.wipe = const [],
      this.owner,
      this.setup = const ConsoleSetup({})});

  Map<String, Object> toMap() => {
        'kind': kind,
        'port': portId,
        'nativeUsb': nativeUsb,
        'family': family,
        'parts': parts,
        'wipe': wipe,
        if (owner != null) 'owner': owner!.toMap(),
        'setup': setup.toMap(),
      };

  static _Job fromMap(Map m) => _Job(
        m['kind'] as String,
        m['port'] as String,
        m['nativeUsb'] as bool,
        family: m['family'] as String? ?? '',
        parts: (m['parts'] as List).cast<Map<String, Object>>(),
        wipe: (m['wipe'] as List).cast<Map<String, Object>>(),
        owner: ConsoleOwner.fromMap(m['owner']),
        setup: ConsoleSetup.fromMap(m['setup']),
      );
}

class FlashService {
  FlashService._();
  static final FlashService instance = FlashService._();

  final catalog = FlashCatalog();

  String phase = FlashPhase.idle;
  String message = '';
  String error = '';
  List<SerialDevice> devices = const [];
  Map<String, FlashLocal> locals = {};

  /// The device last probed or being written, and what the probe learned.
  SerialDevice? device;
  FlashProbe? probe;
  FlashMatch? match;

  /// The board being fetched or written.
  String boardId = '';
  String partName = '';
  int partIndex = 0;
  int partCount = 0;
  int done = 0;
  int total = 0;

  /// The last cable claim (station_console.dart): `station`, `owner`, `ok`,
  /// `already`, `why`, and `seq`, which grows by one per claim so a wapp
  /// acts on each once. Empty before the first.
  Map<String, Object> claim = const {};
  int _claimSeq = 0;

  /// What the board on [device] said about itself on its console (who it
  /// is, who owns it, how it is set up), read by a probe and again after
  /// settings were written; empty when it runs no XPRS or did not answer.
  ConsoleStation station = const ConsoleStation();

  /// The last settings written over the cable: `ok`, `why`, `station` (as
  /// it came back up) and `seq`, one more per write.
  Map<String, Object> setup = const {};
  int _setupSeq = 0;

  /// The active profile, as the board will be told it (XPRS.md 11.9: the
  /// owner a claim names). Read here, on the main isolate, and handed to
  /// the session as two strings.
  static ConsoleOwner? _owner() {
    final p = ProfileService.instance.activeProfile;
    if (p == null || !p.npub.startsWith('npub1')) return null;
    final wire = p.wireCallsign.trim().toUpperCase();
    final call = ConsoleOwner.callFits(wire) ? wire : p.callsign.trim().toUpperCase();
    return ConsoleOwner.fromMap({'npub': p.npub, 'call': call});
  }

  bool _busy = false;
  bool _cancel = false;
  Isolate? _isolate;
  SendPort? _isolateCtl;
  bool _hooked = false;

  bool get busy => _busy;

  /// What the sessions did since the last drain, for the minute `perf:`
  /// line: blocks and bytes written, block retries, sessions and failures.
  int _statBlocks = 0, _statBytes = 0, _statRetries = 0, _statSessions = 0, _statFailed = 0;

  Map<String, int> drainStats() {
    final m = {
      'sessions': _statSessions,
      'failed': _statFailed,
      'blocks': _statBlocks,
      'bytes': _statBytes,
      'retries': _statRetries,
    };
    _statBlocks = _statBytes = _statRetries = _statSessions = _statFailed = 0;
    return m;
  }

  void _hook() {
    if (_hooked) return;
    _hooked = true;
    if (Platform.isAndroid) {
      CoreHost.usbSerial?.onDevicesChanged = () => unawaited(scan());
    }
  }

  void _publish() => CoreState.instance.changed(CoreState.flash);

  /// The device list was read again (a scan, or a USB change on Android).
  final StreamController<void> _devChanges = StreamController<void>.broadcast();

  Future<void> _relist() async {
    devices = await _listDevices();
    _devChanges.add(null);
    _publish();
  }

  void _set(String p, {String? msg, String? err}) {
    phase = p;
    if (msg != null) message = msg;
    error = err ?? (p == FlashPhase.failed ? error : '');
    _publish();
  }

  static bool get supported => Platform.isLinux || Platform.isAndroid;

  // ── the verbs ───────────────────────────────────────────────────────

  /// Devices now, and the catalogue (refreshed when stale). Never blocks a
  /// running session.
  /// A scan is not a session: it never touches [phase], [message] or
  /// [error], because a USB attach event fires one at any moment and the
  /// verdict of the probe or write that just ended must survive it. The
  /// wapp reads [scanning] beside the phase.
  bool scanning = false;
  String catalogNote = '';

  Future<void> scan({bool force = false}) async {
    _hook();
    scanning = true;
    _publish();
    try {
      devices = await _listDevices();
      _devChanges.add(null);
      // What is already on disk first (the catalogue as last fetched, the
      // firmwares downloaded): a board on the cable is named, pictured and
      // installable at once. The network refresh after it took 100 s on a
      // busy Pi, and the list showed nameless USB rows all that time.
      await catalog.load();
      if (locals.isEmpty) await _loadLocals();
      _publish();
      await catalog.refresh(force: force);
      await _loadLocals();
      catalogNote = catalog.boards.isEmpty
          ? (catalog.lastError.isEmpty ? 'No catalogue yet' : catalog.lastError)
          : '';
    } catch (e) {
      catalogNote = 'scan failed: $e';
      LogService.instance.add('flash: scan failed: $e');
    } finally {
      scanning = false;
      _publish();
    }
  }

  Future<void> _loadLocals() async {
    final out = <String, FlashLocal>{};
    for (final b in catalog.boards) {
      final l = await catalog.local(b.id);
      if (l != null) out[b.id] = l;
    }
    locals = out;
  }

  Future<List<SerialDevice>> _listDevices() async {
    // sysfs is read with *Sync calls: a one-shot off the UI isolate.
    if (Platform.isLinux) return BackgroundService.runOffThread(() async => linuxListDevices());
    if (Platform.isAndroid) {
      return CoreHost.usbSerial?.listDevices() ?? Future.value(const []);
    }
    return const [];
  }

  SerialDevice? _find(String id) {
    for (final d in devices) {
      if (d.id == id) return d;
    }
    return null;
  }

  Future<bool> _permit(SerialDevice d) async {
    if (d.permitted) return true;
    if (Platform.isAndroid) {
      final ok = await CoreHost.usbSerial?.requestPermission(d.id) ?? false;
      if (ok) devices = await _listDevices();
      return ok;
    }
    return false;
  }

  /// Name the chip on [deviceId], its flash, and the firmware it runs.
  Future<bool> probeDevice(String deviceId) async {
    _hook();
    if (_busy) return false;
    final d = _find(deviceId);
    if (d == null) {
      _set(FlashPhase.failed, err: 'No such device');
      return false;
    }
    device = d;
    probe = null;
    match = null;
    station = const ConsoleStation();
    if (!await _permit(d)) {
      _set(FlashPhase.failed, err: 'Not allowed to use it');
      return false;
    }
    if (isNrf52UsbVendor(d.vid)) return _probeNrf52(d);
    _busy = true;
    _cancel = false;
    _statSessions++;
    _set(FlashPhase.probing, msg: 'Talking to the board...');
    try {
      final r = await _run(_Job('probe', d.id, d.isNativeUsb));
      final fam = r['chip'] as String? ?? '';
      probe = FlashProbe(fam, (r['flashBytes'] as num?)?.toInt() ?? 0,
          project: r['project'] as String? ?? '', version: r['version'] as String? ?? '');
      match = matchBoards(probe!, catalog.boards);
      station = ConsoleStation.fromMap(r['station']);
      LogService.instance.add('flash: probe ${d.port}: ${EspFamily.label(fam)} '
          '${probe!.flashBytes ~/ (1024 * 1024)} MB runs "${probe!.project}" ${probe!.version} '
          'best=${match!.suggested?.id ?? '-'} fits=${match!.likely.map((b) => b.id).join(',')} '
          'catalogue=${catalog.boards.length}'
          '${station.answered ? ' station ${station.station.isEmpty ? '?' : station.station}' : ''}');
      final s = match!.suggested;
      _set(FlashPhase.idle,
          msg: s != null
              ? 'Looks like a ${s.name}'
              : match!.likely.isEmpty
                  ? 'No published firmware for a ${EspFamily.label(fam)}'
                  : '${match!.likely.length} boards fit');
      return true;
    } on EspCancelled {
      _set(FlashPhase.idle, msg: 'Stopped');
      return false;
    } catch (e) {
      _statFailed++;
      LogService.instance.add('flash: probe ${d.port} failed: $e');
      _set(FlashPhase.failed, err: '$e');
      return false;
    } finally {
      _busy = false;
      _publish();
    }
  }

  /// An nRF52 board (Adafruit or Seeed USB): no ROM loader to ask, and the
  /// ESP32 sync bytes would only confuse its CDC console. Its USB product id
  /// says which board it is (the descriptor names the module, a XIAO, on
  /// the P1-Pro whatever it runs); its console says whether it runs XPRS,
  /// which version and who it is. Asking does not restart it.
  Future<bool> _probeNrf52(SerialDevice d) async {
    _busy = true;
    _cancel = false;
    _set(FlashPhase.probing, msg: 'Asking it what it runs...');
    try {
      await catalog.load();
      Map<String, Object> r = const {};
      try {
        r = await _run(_Job('nrf52ask', d.id, false));
      } catch (e) {
        LogService.instance.add('flash: nrf52 ask ${d.port}: $e');
      }
      final fw = r['fw'] as String? ?? '';
      probe = FlashProbe('nrf52', 0,
          project: fw.isNotEmpty ? 'xprs' : d.product, version: fw, product: d.product, usbPid: d.pid);
      match = matchBoards(probe!, catalog.boards);
      station = ConsoleStation.fromMap(r['station']);
      LogService.instance.add('flash: probe ${d.port}: nRF52 ${d.product} pid=${d.pid.toRadixString(16)} '
          'runs ${fw.isEmpty ? 'no XPRS answer' : 'XPRS $fw as ${r['call']}'} '
          'best=${match!.suggested?.id ?? '-'}');
      final s = match!.suggested;
      _set(FlashPhase.idle,
          msg: s != null
              ? 'Looks like a ${s.name}'
              : match!.likely.isEmpty
                  ? 'An nRF52 board: no published firmware for it yet'
                  : '${match!.likely.length} nRF52 boards fit');
      return true;
    } finally {
      _busy = false;
      _publish();
    }
  }

  /// Download [id]'s parts.
  Future<bool> fetchBoard(String id) async {
    _hook();
    if (_busy) return false;
    await catalog.load();
    final b = catalog.board(id);
    if (b == null) {
      _set(FlashPhase.failed, err: 'Unknown board');
      return false;
    }
    if (!b.flashable) {
      _set(FlashPhase.failed, err: '${b.name} is not flashed over serial');
      return false;
    }
    _busy = true;
    boardId = id;
    done = 0;
    total = 0;
    _set(FlashPhase.fetching, msg: 'Downloading ${b.name} ${b.version}...');
    try {
      final l = await catalog.fetch(id, (d, t) {
        done = d;
        total = t;
        _publish();
      });
      locals[id] = l;
      _set(FlashPhase.idle, msg: '${b.name} ${l.version} downloaded');
      return true;
    } catch (e) {
      LogService.instance.add('flash: fetch $id failed: $e');
      _set(FlashPhase.failed, err: '$e');
      return false;
    } finally {
      _busy = false;
      _publish();
    }
  }

  /// Write the downloaded [id] to [deviceId]. [wipe] erases the NVS and OTA
  /// data partitions first (a new station: key, owner and WiFi gone).
  Future<bool> writeBoard(String deviceId, String id,
      {bool wipe = false, Map<String, String> settings = const {}}) async {
    _hook();
    if (_busy) return false;
    final d = _find(deviceId);
    if (d == null) {
      _set(FlashPhase.failed, err: 'No such device');
      return false;
    }
    final b = catalog.board(id);
    final l = locals[id] ?? await catalog.local(id);
    if (b == null || l == null) {
      _set(FlashPhase.failed, err: 'Download it first');
      return false;
    }
    if (!await _permit(d)) {
      _set(FlashPhase.failed, err: 'Not allowed to use it');
      return false;
    }
    if (b.isNrf52) return _writeNrf52(d, b, l);
    final fam = EspFamily.fromWebTools(b.family) ?? l.family;
    final wipeList = <Map<String, Object>>[];
    // The partition table image says exactly where NVS and otadata sit.
    // otadata is blanked on EVERY write, not only a wipe: a station that
    // updated itself over the air boots from ota_1, and otadata keeps
    // pointing there, so the image written to ota_0 would never run (the
    // bench C3, 2026-10-26). Blank, the bootloader takes the first app
    // slot. It holds nothing else: key, owner and WiFi are in NVS, which
    // only a wipe touches.
    FlashLocalPart? pt;
    for (final p in l.parts) {
      if (p.offset == 0x8000) pt = p;
    }
    var nvs = false;
    if (pt != null) {
      // arch-ignore: no-whole-file-read the partition table is 3 KB by the format (0xC00 max), never an image
      final bytes = await File(pt.path).readAsBytes();
      for (final part in espParsePartitions(bytes)) {
        if (part.isOtaData || (wipe && part.isNvs)) {
          wipeList.add({'name': part.label, 'offset': part.offset, 'size': part.size});
          nvs |= part.isNvs;
        }
      }
    }
    final setupJob = ConsoleSetup(settings);
    final bad = settings.isEmpty ? null : setupJob.problem();
    if (bad != null) {
      _set(FlashPhase.failed, err: bad);
      return false;
    }
    if (wipe && !nvs) {
      _set(FlashPhase.failed, err: 'No partition table to find the settings in');
      return false;
    }
    device = d;
    boardId = id;
    _busy = true;
    _cancel = false;
    _statSessions++;
    partIndex = 0;
    partCount = l.parts.length + wipeList.length;
    done = 0;
    total = 0;
    _set(FlashPhase.writing, msg: 'Writing ${b.name} ${l.version}...');
    final owner = _owner();
    try {
      final r = await _run(_Job('write', d.id, d.isNativeUsb,
          family: fam,
          parts: [
            for (final p in l.parts) {'name': p.name, 'offset': p.offset, 'path': p.path, 'sha256': p.sha256},
          ],
          wipe: wipeList,
          owner: owner,
          setup: setupJob));
      final c = (r['claim'] as Map?)?.cast<String, Object>();
      var msg = '${b.name} ${l.version} written and verified.';
      if (c != null && owner != null) {
        claim = {...c, 'owner': owner.call, 'seq': ++_claimSeq};
        final st = (c['station'] as String?) ?? '';
        final name = st.isEmpty ? 'It' : st;
        msg = c['ok'] == true
            ? '$msg $name ${c['already'] == true ? 'was already' : 'is now'} yours (${owner.call}), set over the cable.'
            : '$msg Not made yours over the cable (${c['why']}): claim it when it asks.';
        LogService.instance.add('flash: claim ${st.isEmpty ? '?' : st} for ${owner.call}: '
            '${c['ok'] == true ? (c['already'] == true ? 'already theirs' : 'done') : 'failed, ${c['why']}'}');
      } else {
        msg = '$msg It is restarting${owner == null ? '; no profile to give it to, claim it when it asks' : ''}.';
      }
      msg = _noteSetup(r, msg);
      // It runs what was just written and verified: the page said "Runs
      // 0.7.11, update available" over a board that ran 0.7.12.
      final was = probe;
      if (was != null) {
        probe = FlashProbe(was.family, was.flashBytes,
            project: was.project.contains('xprs') ? was.project : '${b.id.replaceAll('-', '_')}_xprs',
            version: l.version, product: was.product, usbPid: was.usbPid);
      }
      _set(FlashPhase.done, msg: msg);
      LogService.instance.add('flash: ${b.id} ${l.version} -> ${d.port}${wipe ? ' (wiped)' : ''}');
      return true;
    } on EspCancelled {
      _set(FlashPhase.failed, err: 'Stopped before it finished: the board may not boot until flashed again');
      return false;
    } catch (e) {
      _statFailed++;
      _set(FlashPhase.failed, err: '$e');
      LogService.instance.add('flash: ${b.id} -> ${d.port} failed: $e');
      return false;
    } finally {
      _busy = false;
      _publish();
      unawaited(Future<void>.delayed(const Duration(seconds: 2), () async {
        // The CDC device re-enumerates after the reset.
        devices = await _listDevices();
        _publish();
      }));
    }
  }

  /// The nRF52 bootloader's port after the touch, told by the device list
  /// changing: Android says so itself (onDevicesChanged -> scan); on Linux
  /// the CDC node appearing under /dev is the event. Null after 10 s quiet.
  Future<SerialDevice?> _awaitBootloader(
      SerialDevice d, Set<String> before, Future<void> Function() touch) async {
    StreamSubscription<FileSystemEvent>? watch;
    if (Platform.isLinux) {
      watch = Directory('/dev')
          // modify too: udev gives a new node its group (dialout) a moment
          // after it is created, and that arrives as an attribute change.
          .watch(events: FileSystemEvent.create | FileSystemEvent.delete | FileSystemEvent.modify)
          .where((e) => e.path.contains('ttyACM'))
          .listen((_) => unawaited(_relist()));
    }
    var gone = false;
    SerialDevice? pick() {
      final ids = {for (final x in devices) x.id};
      if (!ids.contains(d.id)) gone = true;
      for (final x in devices) {
        if (!isNrf52UsbVendor(x.vid)) continue;
        // On Linux a bootloader node seen the instant it appears is still
        // root's: taken then, the install failed "Not allowed to use its
        // bootloader" (the P1-Pro, 2026-12-05). Wait for udev's dialout.
        // Android asks the person for it below instead.
        if (!x.permitted && !Platform.isAndroid) continue;
        // The same board in its bootloader: same USB serial number, another
        // product id (a XIAO: 0x8044 running, 0x0044 in the bootloader).
        if (d.serial.isNotEmpty && x.serial == d.serial && x.pid != d.pid) return x;
        if (!before.contains(x.id) || (gone && x.id == d.id)) return x;
      }
      return null;
    }

    final found = Completer<SerialDevice?>();
    final sub = _devChanges.stream.listen((_) {
      final b = pick();
      if (b != null && !found.isCompleted) found.complete(b);
    });
    try {
      await touch();
      // Whatever arrived while the touch ran, the watch's events included.
      await _relist();
      final now = pick();
      if (now != null) return now;
      return await found.future
          .timeout(const Duration(seconds: 10), onTimeout: () => null);
    } finally {
      await sub.cancel();
      await watch?.cancel();
    }
  }

  /// An nRF52 board (firmware/docs/update-carriers.md 2.8): the 1200-baud
  /// touch puts it in its bootloader, which comes back as a new USB device;
  /// the package goes over the bootloader's serial DFU. LittleFS (key,
  /// owner, configuration) is not touched, so the station keeps who it is.
  Future<bool> _writeNrf52(SerialDevice d, FlashBoard b, FlashLocal l) async {
    final zip = l.parts.isEmpty ? null : l.parts.first;
    if (zip == null) {
      _set(FlashPhase.failed, err: 'Download it first');
      return false;
    }
    device = d;
    boardId = b.id;
    _busy = true;
    _cancel = false;
    _statSessions++;
    partIndex = 0;
    partCount = 1;
    done = 0;
    total = 0;
    _set(FlashPhase.writing, msg: 'Asking ${b.name} to start its bootloader...');
    try {
      final before = {for (final x in devices) x.id};
      // The bootloader re-enumerates: wait for an nRF52 device that was not
      // there, or for the same one to come back. None within 10 s: the port
      // was already the bootloader's (a double-tapped reset). The watch is
      // up BEFORE the touch: a XIAO's bootloader is on the bus within two
      // seconds, under another ttyACM number, and a watch started after the
      // touch missed it, so the old, vanished port was written to and the
      // install failed as "write stalled" (the P1-Pro, 2026-12-05).
      final boot = await _awaitBootloader(d, before, () async {
            try {
              await _run(_Job('nrf52touch', d.id, false));
            } catch (_) {
              // A port already in its bootloader may refuse 1200 baud: go on.
            }
          }) ??
          _find(d.id) ??
          d;
      if (!await _permit(boot)) {
        _set(FlashPhase.failed, err: 'Not allowed to use its bootloader');
        return false;
      }
      _set(FlashPhase.writing, msg: 'Writing ${b.name} ${l.version}...');
      await _run(_Job('nrf52dfu', boot.id, false, parts: [
        {'name': zip.name, 'offset': 0, 'path': zip.path, 'sha256': ''},
      ]));
      _set(FlashPhase.done,
          msg: '${b.name} ${l.version} written. It restarts and keeps its callsign, key and owner.');
      LogService.instance.add('flash: ${b.id} ${l.version} -> ${boot.port} (nRF52 DFU)');
      return true;
    } on EspCancelled {
      _set(FlashPhase.failed,
          err: 'Stopped before it finished: it stays in its bootloader until written again');
      return false;
    } catch (e) {
      _statFailed++;
      _set(FlashPhase.failed, err: '$e');
      LogService.instance.add('flash: ${b.id} -> ${d.port} (nRF52) failed: $e');
      return false;
    } finally {
      _busy = false;
      _publish();
      unawaited(Future<void>.delayed(const Duration(seconds: 2), () async {
        devices = await _listDevices();
        _publish();
      }));
    }
  }

  /// Write [settings] (XPRS.md 11.10's setup keys) on the console of the
  /// board on [deviceId], which runs XPRS, then restart it so it comes up
  /// with them. [claim] also makes it the active profile's, as a write does.
  Future<bool> setUpDevice(String deviceId, Map<String, String> settings, {bool claim = false}) async {
    _hook();
    if (_busy) return false;
    final d = _find(deviceId);
    if (d == null) {
      _set(FlashPhase.failed, err: 'No such device');
      return false;
    }
    final job = ConsoleSetup(settings);
    final bad = job.problem();
    if (bad != null) {
      _set(FlashPhase.failed, err: bad);
      return false;
    }
    if (!await _permit(d)) {
      _set(FlashPhase.failed, err: 'Not allowed to use it');
      return false;
    }
    final owner = claim ? _owner() : null;
    if (claim && owner == null) {
      _set(FlashPhase.failed, err: 'No profile to give it to');
      return false;
    }
    device = d;
    _busy = true;
    _cancel = false;
    _statSessions++;
    _set(FlashPhase.configuring, msg: 'Writing its settings over the cable...');
    try {
      final r = await _run(_Job('setup', d.id, d.isNativeUsb, owner: owner, setup: job));
      var msg = 'Saved over the cable.';
      final c = (r['claim'] as Map?)?.cast<String, Object>();
      if (c != null && owner != null) {
        claim = c['ok'] == true;
        this.claim = {...c, 'owner': owner.call, 'seq': ++_claimSeq};
        msg = claim ? 'It is yours now (${owner.call}).' : 'Not made yours (${c['why']}).';
      }
      msg = _noteSetup(r, settings.isEmpty ? msg : '', always: true);
      _set(FlashPhase.done, msg: msg);
      return setup['ok'] == true || (settings.isEmpty && claim);
    } on EspCancelled {
      _set(FlashPhase.idle, msg: 'Stopped');
      return false;
    } catch (e) {
      _statFailed++;
      _set(FlashPhase.failed, err: '$e');
      LogService.instance.add('flash: setup -> ${d.port} failed: $e');
      return false;
    } finally {
      _busy = false;
      _publish();
      unawaited(Future<void>.delayed(const Duration(seconds: 2), () async {
        devices = await _listDevices();
        _publish();
      }));
    }
  }

  /// Take a session's `setup` and `station` results into the state, and say
  /// how the settings went after [msg].
  String _noteSetup(Map<String, Object> r, String msg, {bool always = false}) {
    final st = r['station'];
    if (st is Map) station = ConsoleStation.fromMap(st);
    final s = (r['setup'] as Map?)?.cast<String, Object>();
    if (s == null) return msg;
    setup = {...s, 'station': station.station, 'seq': ++_setupSeq};
    LogService.instance.add('flash: settings over the cable: '
        '${s['ok'] == true ? 'saved' : 'failed, ${s['why']}'}${station.station.isEmpty ? '' : ', up as ${station.station}'}');
    final up = station.station.isEmpty ? '' : ' It restarted as ${station.station}.';
    final said = s['ok'] == true
        ? 'Settings saved.$up'
        : 'The settings were not all saved (${s['why']}).$up';
    return msg.isEmpty ? said : '$msg $said';
  }

  /// A request turned down before any session started: the state says why.
  void refuse(String why) => _set(FlashPhase.failed, err: why);

  void cancel() {
    _cancel = true;
    _isolateCtl?.send('cancel');
    // A session stuck in a long ROM erase cannot look at the flag: give it
    // five seconds to stop on its own, then pull the isolate.
    final iso = _isolate;
    final pending = _pending;
    if (iso != null && pending != null) {
      Timer(const Duration(seconds: 5), () {
        if (_isolate == iso && !pending.isCompleted) {
          iso.kill(priority: Isolate.immediate);
          pending.completeError(const EspCancelled());
        }
      });
    }
  }

  // ── running a job where the port lives ──────────────────────────────

  Future<Map<String, Object>> _run(_Job job) async {
    if (Platform.isLinux) return _runLinux(job);
    if (Platform.isAndroid) {
      // A platform channel lives on the main isolate (docs/architecture.md
      // 2), so the Android session does too: a chain of awaits, nothing
      // heavier than a block's checksum, and few trips (transactMany).
      final usb = CoreHost.usbSerial;
      if (usb == null) throw StateError('no USB serial on this host');
      return runFlashJob(usb.open(job.portId), job.toMap(), _onProgress, () => _cancel);
    }
    throw const EspLoaderException('No USB serial on this platform');
  }

  void _onProgress(Map<String, Object> p) {
    final line = p['log'] as String?;
    if (line != null) {
      LogService.instance.add(line);
      return;
    }
    final ph = p['phase'] as String?;
    if (ph != null) phase = ph;
    final b = (p['blocks'] as num?)?.toInt();
    if (b != null) {
      _statBlocks += b;
      _statBytes += (p['bytes'] as num?)?.toInt() ?? 0;
      _statRetries += (p['retries'] as num?)?.toInt() ?? 0;
    }
    partName = p['part'] as String? ?? partName;
    partIndex = (p['partIndex'] as num?)?.toInt() ?? partIndex;
    done = (p['done'] as num?)?.toInt() ?? done;
    total = (p['total'] as num?)?.toInt() ?? total;
    final m = p['message'] as String?;
    if (m != null) message = m;
    _publish();
  }

  Completer<Map<String, Object>>? _pending;

  Future<Map<String, Object>> _runLinux(_Job job) async {
    final rx = ReceivePort();
    final result = Completer<Map<String, Object>>();
    _pending = result;
    _isolateCtl = null;
    rx.listen((msg) {
      if (msg is SendPort) {
        _isolateCtl = msg;
        if (_cancel) msg.send('cancel');
        return;
      }
      if (msg is List && msg.length == 2 && !result.isCompleted) {
        // An uncaught error in the isolate (onError): [error, stack].
        result.completeError(EspLoaderException('${msg[0]}'));
        return;
      }
      if (msg is Map) {
        final m = msg.cast<String, Object>();
        switch (m['type']) {
          case 'progress':
            _onProgress(m);
          case 'done':
            if (!result.isCompleted) result.complete((m['result'] as Map?)?.cast<String, Object>() ?? {});
          case 'error':
            if (!result.isCompleted) {
              result.completeError(m['cancelled'] == true
                  ? const EspCancelled()
                  : EspLoaderException(m['error'] as String? ?? 'failed'));
            }
          case 'log':
            LogService.instance.add(m['line'] as String? ?? '');
        }
      }
    });
    try {
      _isolate = await Isolate.spawn(_linuxSessionMain, [rx.sendPort, job.toMap()],
          debugName: 'flash-session', errorsAreFatal: true, onError: rx.sendPort);
      return await result.future;
    } finally {
      rx.close();
      _isolate = null;
      _isolateCtl = null;
      _pending = null;
    }
  }

  Map<String, Object> stateJson() {
    final d = device;
    final p = probe;
    final m = match;
    // Scalars first, the rows last: a wapp that scans for one key stops at
    // the head instead of walking every board's row to find "part".
    return {
      'phase': phase,
      'busy': _busy,
      'scanning': scanning,
      'catalogNote': catalogNote,
      'message': message,
      'error': error,
      'supported': supported,
      'catalogAt': catalog.fetchedAt?.millisecondsSinceEpoch ?? 0,
      'claim': claim,
      'setup': setup,
      'board': boardId,
      'part': partName,
      'partIndex': partIndex,
      'partCount': partCount,
      'done': done,
      'total': total,
      'devices': [for (final x in devices) x.toJson()],
      'boards': [
        for (final b in catalog.boards)
          {
            ...b.toJson(),
            'local': locals[b.id]?.version ?? '',
            'localBytes': locals[b.id]?.totalBytes ?? 0,
          },
      ],
      'device': d == null
          ? const <String, Object>{}
          : {
              ...d.toJson(),
              'chip': p?.family ?? '',
              'chipLabel': p == null ? '' : EspFamily.label(p.family),
              'flashBytes': p?.flashBytes ?? 0,
              'runs': p?.project ?? '',
              'runsVersion': p?.version ?? '',
              'suggested': m?.suggested?.id ?? '',
              'likely': m == null ? '' : m.likely.map((b) => b.id).join(' '),
              'station': {
                ...station.toMap()..remove('owner'),
                'mine': station.owner.isNotEmpty && station.owner == _owner()?.npub,
                'owned': station.owner.isNotEmpty,
              },
            },
    };
  }
}

// ── the session itself, on whichever isolate holds the port ───────────

/// Probe or write through [port] as [jobMap] says. Progress maps carry
/// phase/part/partIndex/done/total/message. Returns the probe's facts.
Future<Map<String, Object>> runFlashJob(
    SerialPort port,
    Map<String, Object> jobMap,
    void Function(Map<String, Object>) progress,
    bool Function() cancelled) async {
  final job = _Job.fromMap(jobMap);
  if (job.kind == 'setup') return _runSetup(port, job, progress, cancelled);
  if (job.kind == 'nrf52ask') {
    await port.open(115200);
    try {
      final a = await askNrf52OverConsole(port, cancelled: cancelled, log: (l) => progress({'log': l}));
      if (a == null) return const {};
      final st = a.station.toMap()..['station'] = a.call;
      return {'call': a.call, 'fw': a.fw, 'station': st};
    } finally {
      await port.close();
    }
  }
  if (job.kind == 'nrf52touch') {
    await Nrf52Dfu.touch1200(port);
    return const {};
  }
  if (job.kind == 'nrf52dfu') {
    // The package is bounded by the chip: an nRF52840 app slot is 256 KB and
    // its flash 1 MB, so a bigger file is not a package for it at all.
    final raf = await File(job.parts.first['path'] as String).open();
    final Uint8List zip;
    try {
      final len = await raf.length();
      if (len > 1024 * 1024) throw const Nrf52DfuException('the package is larger than the chip');
      zip = await raf.read(len);
    } finally {
      await raf.close();
    }
    final pkg = Nrf52Package.fromZip(zip);
    if (pkg == null) throw const Nrf52DfuException('the package is not an nRF52 DFU zip');
    // A bootloader port taken the moment it is listed has refused to open
    // ("cannot open /dev/ttyACM1", the P1-Pro, 2026-12-05) though it opened
    // a moment later: the kernel says nothing when its CDC is ready, so a
    // few bounded tries, then the real error.
    for (var tries = 1;; tries++) {
      try {
        await port.open(115200);
        if (tries > 1) progress({'log': 'flash: bootloader port opened on try $tries'});
        break;
      } on SerialException catch (e) {
        if (tries >= 6 || cancelled()) rethrow;
        progress({'log': 'flash: bootloader port: $e, try $tries'});
        await Future<void>.delayed(Duration(milliseconds: 250 * tries));
      }
    }
    try {
      await Nrf52Dfu(port).run(pkg, onProgress: (d, t) {
        if (cancelled()) throw const EspCancelled();
        progress({'done': d, 'total': t});
      });
    } finally {
      await port.close();
    }
    return const {};
  }
  final loader = EspRomLoader(port,
      nativeUsb: job.nativeUsb,
      cancelled: cancelled,
      onProgress: (ph, d, t) => progress({'phase': ph, 'done': d, 'total': t}),
      onBlocks: (n, bytes, retries) =>
          progress({'blocks': n, 'bytes': bytes, 'retries': retries}));
  await port.open(115200);
  try {
    progress({'phase': FlashPhase.probing, 'message': 'Waiting for the board...'});
    await loader.connect();
    final fam = await loader.detect();
    final result = <String, Object>{
      'chip': fam,
      'flashBytes': loader.flashSize,
      'flashId': loader.flashId,
    };
    if (job.kind == 'probe') {
      progress({'message': 'Reading what it runs...'});
      // The app is wherever the partition table puts it, and after an OTA
      // update it is in the other slot: read the table, then the
      // descriptor of every app partition, and take the first that is one.
      final offsets = <int>[];
      try {
        final table = await loader.readFlash(0x8000, 0xC00);
        for (final p in espParsePartitions(table)) {
          if (p.type == 0 && p.size > 0x100) offsets.add(p.offset);
        }
      } on EspLoaderException {
        // No readable table: the usual places.
      }
      for (final off in [0x20000, 0x10000]) {
        if (!offsets.contains(off)) offsets.add(off);
      }
      for (final off in offsets) {
        try {
          final b = await loader.readFlash(off, 0x80);
          final desc = EspAppDesc.parse(b);
          if (desc != null) {
            result['project'] = desc.project;
            result['version'] = desc.version;
            result['appOffset'] = off;
            break;
          }
        } on EspLoaderException {
          break;
        }
      }
      await loader.hardReset();
      // XPRS on it: it boots now, and says on its console who it is and
      // how it is set up (station_console.dart).
      // The image's project name says so: esp32c3_xprs, tdongle_xprs.
      if ((result['project'] as String? ?? '').contains('xprs')) {
        progress({'message': 'Asking it who it is...'});
        final st = await readStationOverConsole(port,
            cancelled: cancelled, log: (l) => progress({'log': l}), note: (m) => progress({'message': m}));
        result['station'] = st.toMap();
      }
      return result;
    }
    if (job.family.isNotEmpty && job.family != fam) {
      throw EspLoaderException(
          'this image is for ${EspFamily.label(job.family)}, the board is ${EspFamily.label(fam)}');
    }
    if (!job.nativeUsb) {
      try {
        await loader.changeBaud(460800);
      } on EspLoaderException {
        // Stay at 115200; slower, not wrong.
      }
    }
    var index = 0;
    final count = job.wipe.length + job.parts.length;
    for (final w in job.wipe) {
      final size = (w['size'] as num).toInt();
      final off = (w['offset'] as num).toInt();
      final name = w['name'] as String? ?? 'settings';
      progress({'phase': FlashPhase.writing, 'part': 'wipe $name', 'partIndex': ++index, 'partCount': count, 'done': 0, 'total': size,
        'message': 'Wiping $name...'});
      await loader.writePart(EspFlashPart.blank(off, size, name: name), verify: false);
    }
    for (final p in job.parts) {
      final name = p['name'] as String;
      final off = (p['offset'] as num).toInt();
      final file = File(p['path'] as String);
      final size = await file.length();
      // The image is read a block at a time straight off the file: the
      // loader wants 1 KB per command and the file never comes up whole.
      final raf = await file.open();
      try {
        if (off >= 0x10000) {
          await raf.setPosition(0);
          final f = espImageFamily(await raf.read(24));
          if (f != null && f != fam) {
            throw EspLoaderException('$name is built for ${EspFamily.label(f)}, the board is ${EspFamily.label(fam)}');
          }
        }
        progress({'phase': FlashPhase.writing, 'part': name, 'partIndex': ++index, 'partCount': count, 'done': 0, 'total': size,
          'message': 'Writing $name (${(size / 1024).round()} KB)...'});
        await loader.writePart(EspFlashPart(off, size, (s, n) async {
          await raf.setPosition(s);
          return raf.read(n);
        }, name: name));
      } finally {
        await raf.close();
      }
    }
    progress({'message': 'Restarting the board...'});
    await loader.reboot();
    // The cable is still ours: tell the booting board who owns it before it
    // asks anybody over the air (XPRS.md 11.9, station_console.dart).
    final owner = job.owner;
    if (owner != null) {
      progress({'phase': FlashPhase.claiming, 'message': 'Making it yours over the cable...'});
      final c = await claimOverConsole(port, owner,
          cancelled: cancelled, log: (l) => progress({'log': l}), note: (m) => progress({'message': m}));
      result['claim'] = c.toMap();
    }
    if (job.setup.keys.isNotEmpty) {
      await _setUpThenRestart(port, loader, job, result, progress, cancelled, bootWaitMs: owner == null ? 15000 : 0);
    }
    return result;
  } finally {
    await port.close();
  }
}

/// Settings on a running board's console, then a restart so it comes up
/// with them, then who it is now (a new key is a new callsign).
Future<void> _setUpThenRestart(SerialPort port, EspRomLoader loader, _Job job,
    Map<String, Object> result, void Function(Map<String, Object>) progress, bool Function() cancelled,
    {int bootWaitMs = 0}) async {
  progress({'phase': FlashPhase.configuring, 'message': 'Writing its settings over the cable...'});
  final s = await setUpOverConsole(port, job.setup,
      cancelled: cancelled, bootWaitMs: bootWaitMs, log: (l) => progress({'log': l}), note: (m) => progress({'message': m}));
  result['setup'] = s.toMap();
  progress({'message': 'Restarting it with its settings...'});
  await loader.hardReset();
  final st = await readStationOverConsole(port, cancelled: cancelled, log: (l) => progress({'log': l}), note: (m) => progress({'message': m}));
  result['station'] = st.toMap();
}

/// A board already running XPRS: claim it and write its settings over the
/// console, with no loader and nothing flashed.
Future<Map<String, Object>> _runSetup(SerialPort port, _Job job,
    void Function(Map<String, Object>) progress, bool Function() cancelled) async {
  final loader = EspRomLoader(port, nativeUsb: job.nativeUsb, cancelled: cancelled);
  await port.open(115200);
  final result = <String, Object>{};
  try {
    final owner = job.owner;
    if (owner != null) {
      progress({'message': 'Making it yours over the cable...'});
      final c = await claimOverConsole(port, owner,
          cancelled: cancelled, bootWaitMs: 0, log: (l) => progress({'log': l}));
      result['claim'] = c.toMap();
    }
    if (job.setup.keys.isNotEmpty) {
      await _setUpThenRestart(port, loader, job, result, progress, cancelled);
    } else {
      progress({'message': 'Restarting it...'});
      await loader.hardReset();
      final st = await readStationOverConsole(port, cancelled: cancelled, log: (l) => progress({'log': l}), note: (m) => progress({'message': m}));
      result['station'] = st.toMap();
    }
    return result;
  } finally {
    await port.close();
  }
}

Future<void> _linuxSessionMain(List<Object> args) => _sessionMain(args, (id) => LinuxSerialPort(id));

Future<void> _sessionMain(List<Object> args, SerialPort Function(String) openPort) async {
  final out = args[0] as SendPort;
  final jobMap = (args[1] as Map).cast<String, Object>();
  final ctl = ReceivePort();
  var cancelled = false;
  ctl.listen((m) {
    if (m == 'cancel') cancelled = true;
  });
  out.send(ctl.sendPort);
  final portId = jobMap['port'] as String;
  var last = 0;
  try {
    final r = await runFlashJob(openPort(portId), jobMap, (p) {
      // At most ten progress posts a second, plus every phase change.
      final now = DateTime.now().millisecondsSinceEpoch;
      if (p.containsKey('phase') || p.containsKey('message') || p.containsKey('blocks') || p.containsKey('log') ||
          now - last >= 100 || p['done'] == p['total']) {
        last = now;
        out.send({'type': 'progress', ...p});
      }
    }, () => cancelled);
    out.send({'type': 'done', 'result': r});
  } on EspCancelled {
    out.send({'type': 'error', 'cancelled': true});
  } catch (e) {
    out.send({'type': 'error', 'error': '$e'});
  } finally {
    ctl.close();
  }
}
