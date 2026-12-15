/// Claiming a board over the cable it was just flashed on (XPRS.md 11.9).
///
/// A freshly flashed station has no owner and asks for one on its local
/// bearers; the first signer who answers owns it. That leaves a window in
/// which anybody in earshot can take a board the person holding the cable
/// just flashed. The cable closes it: whoever holds it can already rewrite
/// the board, which is why 11.9 makes a reflash reclaim a station, so the
/// core that wrote the image also writes the owner, before the board has
/// asked anybody.
///
/// It uses nothing the firmware does not already have. Every published
/// image reads `cfg set <key> <value>` lines on its USB console (xprs_config
/// `xcfg_console`, gathered by the UI task), checks the shape of a key it is
/// handed (a USB line that lost bytes is refused, not saved), and keeps its
/// owner in exactly the keys an over-the-air claim writes (`pol_take_owner`):
/// `own1` the npub a command is verified against, `own1c` the callsign the
/// owner goes by, `own2`..`own4` cleared, because a claim replaces the list.
/// The station stops asking the moment `own1` is set (`pol_owned` reads the
/// config live).
///
/// Written against [SerialPort] alone, so it runs on whichever isolate holds
/// the port (a worker on Linux, the main isolate on Android) and is tested
/// with a fake.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'serial/serial_port.dart';

/// Who the board will belong to: the active profile.
class ConsoleOwner {
  final String npub;
  final String call;
  const ConsoleOwner(this.npub, this.call);

  /// What the console accepts for `own1c` (xprs_config key_shape_error): 4
  /// to 12 letters, digits and '-'. An issued callsign with a '/' is not
  /// one, and the station is then told the X1 the key derives instead,
  /// which names the same key (the station matches owners by key, never by
  /// the label: xauth owner_key).
  static bool callFits(String c) => RegExp(r'^[A-Za-z0-9-]{4,12}$').hasMatch(c);

  Map<String, Object> toMap() => {'npub': npub, 'call': call};
  static ConsoleOwner? fromMap(Object? m) {
    if (m is! Map) return null;
    final n = m['npub'] as String? ?? '';
    final c = m['call'] as String? ?? '';
    if (!n.startsWith('npub1') || n.length != 63 || !callFits(c)) return null;
    return ConsoleOwner(n, c);
  }
}

/// What the claim came to.
class ConsoleClaim {
  /// The station's own callsign, from its boot banner; empty when the
  /// banner went by before the port was listening.
  final String station;
  final bool ok;

  /// It already belonged to this owner (a reflash without a wipe).
  final bool already;
  final String why;
  const ConsoleClaim({this.station = '', this.ok = false, this.already = false, this.why = ''});

  Map<String, Object> toMap() => {'station': station, 'ok': ok, 'already': already, 'why': why};
}

/// Talk to the console of a board that is booting on [port], and make it
/// [owner]'s. Never throws: the image is written whatever happens here, and
/// a board that could not be claimed still asks to be, over the air.
Future<ConsoleClaim> claimOverConsole(
  SerialPort port,
  ConsoleOwner owner, {
  bool Function()? cancelled,
  int bootWaitMs = 15000,
  int answerMs = 2000,
  int startMaxMs = _startMaxMs,
  Future<void> Function(int ms)? sleep,
  void Function(String line)? log,
  void Function(String message)? note,
}) async {
  final c = _Console(port, cancelled ?? () => false,
      sleep ?? (ms) => Future<void>.delayed(Duration(milliseconds: ms)), answerMs, log ?? (_) {},
      startMaxMs: startMaxMs, note: note);
  try {
    return await c.claim(owner, bootWaitMs);
  } catch (e) {
    return ConsoleClaim(station: c.station, why: '$e');
  }
}

/// What a board running XPRS says about itself on its console: who it is
/// (the boot banner), who owns it and the settings a person sets up. Never
/// its key and never the WiFi password: those are not asked for.
class ConsoleStation {
  final String station;
  final String owner; // own1, an npub; empty when nobody owns it
  final String ownerCall; // own1c
  final String name;
  final String ssid;
  final bool wifiOn;
  final String zone; // "+01:00", "auto" or empty
  final bool hotspot;

  /// The console answered at all.
  final bool answered;
  const ConsoleStation({
    this.station = '',
    this.owner = '',
    this.ownerCall = '',
    this.name = '',
    this.ssid = '',
    this.wifiOn = false,
    this.zone = '',
    this.hotspot = false,
    this.answered = false,
  });

  Map<String, Object> toMap() => {
        'station': station,
        'owner': owner,
        'ownerCall': ownerCall,
        'name': name,
        'ssid': ssid,
        'wifi': wifiOn,
        'zone': zone,
        'hotspot': hotspot,
        'answered': answered,
      };

  static ConsoleStation fromMap(Object? m) {
    if (m is! Map) return const ConsoleStation();
    String s(String k) => m[k] as String? ?? '';
    bool b(String k) => m[k] == true;
    return ConsoleStation(
        station: s('station'),
        owner: s('owner'),
        ownerCall: s('ownerCall'),
        name: s('name'),
        ssid: s('ssid'),
        wifiOn: b('wifi'),
        zone: s('zone'),
        hotspot: b('hotspot'),
        answered: b('answered'));
  }
}

/// Read who a board is and how it is set up, from its console, while it
/// boots on [port] (the caller has just reset it). Never throws.
Future<ConsoleStation> readStationOverConsole(
  SerialPort port, {
  bool Function()? cancelled,
  int bootWaitMs = 12000,
  int answerMs = 2000,
  int startMaxMs = _startMaxMs,
  Future<void> Function(int ms)? sleep,
  void Function(String line)? log,
  void Function(String message)? note,
}) async {
  final c = _Console(port, cancelled ?? () => false,
      sleep ?? (ms) => Future<void>.delayed(Duration(milliseconds: ms)), answerMs, log ?? (_) {},
      startMaxMs: startMaxMs, note: note);
  try {
    return await c.read(bootWaitMs);
  } catch (e) {
    c.log('read: $e');
    return ConsoleStation(station: c.station);
  }
}

/// What an nRF52 station (the P1-Pro, the T1000-E) says it is. Its USB
/// descriptor is the XIAO's whatever it runs, so the console is asked: `?`
/// answers `call=X3S7S8 fw=0.7.1 ...` on a running XPRS image. Opening its
/// port does not restart it (native USB, no DTR reset), so nothing waits
/// for a boot. [port] is open. Never throws; null when nothing answered
/// (another firmware, or XPRS too old to know `?`).
Future<({String call, String fw, ConsoleStation station})?> askNrf52OverConsole(
  SerialPort port, {
  bool Function()? cancelled,
  int answerMs = 1500,
  Future<void> Function(int ms)? sleep,
  void Function(String line)? log,
}) async {
  final c = _Console(port, cancelled ?? () => false,
      sleep ?? (ms) => Future<void>.delayed(Duration(milliseconds: ms)), answerMs, log ?? (_) {});
  try {
    final m = await c._ask('?', RegExp(r'call=([A-Z0-9][A-Z0-9-]{3,11}) fw=([0-9][^\s(]*)'), tries: 3);
    if (m == null) return null;
    final call = m.group(1)!, fw = m.group(2)!;
    c.station = call;
    final st = await c.read(0);
    return (call: call, fw: fw, station: st);
  } catch (e) {
    c.log('nrf52 ask: $e');
    return null;
  }
}

/// The settings a person gives a board, in the words of XPRS.md 11.10's
/// setup keys (`nick`, `zone`, `ap`, `ssid`, `pass`, `wifi`, `nsec`), turned
/// into the console's `cfg` lines. A value the console would refuse is
/// refused here, before anything is written. Empty `nick` clears the name.
class ConsoleSetup {
  final Map<String, String> keys;
  const ConsoleSetup(this.keys);

  static const known = {'nick', 'zone', 'ap', 'ssid', 'pass', 'wifi', 'nsec'};

  /// Why these settings cannot be written, or null.
  String? problem() {
    for (final k in keys.keys) {
      if (!known.contains(k)) return '$k is not a setting';
    }
    for (final e in keys.entries) {
      if (e.value.contains('\n') || e.value.contains('\r')) return '${e.key}: one line only';
      if (e.value.length > 120) return '${e.key} is too long';
    }
    final n = keys['nsec'];
    if (n != null && !RegExp(r'^nsec1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}$').hasMatch(n)) {
      return 'nsec: not a key';
    }
    final z = keys['zone'];
    if (z != null && z != 'auto' && !RegExp(r'^[+-]\d\d:\d\d$').hasMatch(z)) return 'zone: like +01:00 or auto';
    final a = keys['ap'];
    if (a != null && a != 'on' && a != 'off') return 'ap: on or off';
    final w = keys['wifi'];
    if (w != null && w != 'off' && w != 'join') return 'wifi: off or join';
    final s = keys['ssid'];
    if (s != null && (s.isEmpty || s.length > 32)) return 'ssid: 1 to 32 characters';
    final p = keys['pass'];
    if (p != null && p.length > 64) return 'pass: at most 64 characters';
    return null;
  }

  /// The console lines, in order: [key, value]; an empty value is a `del`.
  List<List<String>> lines() {
    final out = <List<String>>[];
    final nick = keys['nick'];
    if (nick != null) out.add(['name', nick.trim()]);
    final zone = keys['zone'];
    if (zone == 'auto') {
      out.add(['tz', '']);
      out.add(['tz_auto', 'yes']);
    } else if (zone != null) {
      out.add(['tz', zone]);
      out.add(['tz_auto', 'no']);
    }
    final ap = keys['ap'];
    if (ap != null) out.add(['ap_on', ap == 'on' ? 'yes' : 'no']);
    final ssid = keys['ssid'];
    if (ssid != null) out.add(['ssid', ssid]);
    final pass = keys['pass'];
    if (pass != null) out.add(['pass', pass]);
    if (keys['wifi'] == 'off') {
      out.add(['wifi_on', 'no']);
    } else if (ssid != null || keys['wifi'] == 'join') {
      out.add(['wifi_on', 'yes']);
    }
    final nsec = keys['nsec'];
    if (nsec != null) out.add(['nsec', nsec]);
    return out;
  }

  Map<String, Object> toMap() => Map<String, Object>.from(keys);
  static ConsoleSetup fromMap(Object? m) => ConsoleSetup(m is Map
      ? {for (final e in m.entries) '${e.key}': '${e.value}'}
      : const {});
}

/// What writing the settings came to.
class ConsoleSetupResult {
  final bool ok;
  final String why;
  const ConsoleSetupResult({this.ok = false, this.why = ''});
  Map<String, Object> toMap() => {'ok': ok, 'why': why};
}

/// Write [setup] on the console of the board on [port], which is running
/// (not just reset: the caller resets it afterwards so it starts with
/// them). Each line is read back as saved, or the whole is reported failed
/// at that line. Never throws.
Future<ConsoleSetupResult> setUpOverConsole(
  SerialPort port,
  ConsoleSetup setup, {
  bool Function()? cancelled,
  int answerMs = 2000,
  int bootWaitMs = 0,
  int startMaxMs = _startMaxMs,
  Future<void> Function(int ms)? sleep,
  void Function(String line)? log,
  void Function(String message)? note,
}) async {
  final c = _Console(port, cancelled ?? () => false,
      sleep ?? (ms) => Future<void>.delayed(Duration(milliseconds: ms)), answerMs, log ?? (_) {},
      startMaxMs: startMaxMs, note: note);
  try {
    return await c.setUp(setup, bootWaitMs);
  } catch (e) {
    return ConsoleSetupResult(why: '$e');
  }
}

/// How long a restarted board may take to finish booting. An ESP32-C3
/// archiver with a full index took 143 s on the bench (X3SQS6, 0.7.11):
/// its index loads at a higher priority than the rest of the boot.
const int _startMaxMs = 300000;

class _Console {
  final SerialPort port;
  final bool Function() cancelled;
  final Future<void> Function(int ms) sleep;
  final int answerMs;
  final void Function(String) _log;
  final int startMaxMs;
  final void Function(String message)? note;
  final int _t0 = DateTime.now().millisecondsSinceEpoch;
  _Console(this.port, this.cancelled, this.sleep, this.answerMs, this._log,
      {this.startMaxMs = _startMaxMs, this.note});

  /// One line for the app log, with the time since the claim began: what
  /// a slow or failed claim is diagnosed from.
  void log(String what) =>
      _log('flash: console +${DateTime.now().millisecondsSinceEpoch - _t0} ms $what');

  /// What was read since the last command went out, as text, its newest
  /// 8 KB: a boot log runs to tens of KB, and this is scanned per read on
  /// whichever isolate holds the port (the main one on Android).
  String _seen = '';
  String station = '';

  void _take(Uint8List got) {
    _seen += latin1.decode(got);
    _learnStation();
    if (_seen.length > 8192) _seen = _seen.substring(_seen.length - 8192);
  }

  static final _bannerCall = RegExp(r'callsign: ([A-Z0-9][A-Z0-9-]{3,11})');
  static final _stationUp = RegExp(r'XPRS station ([A-Z0-9][A-Z0-9-]{3,11})');
  // The last line of a board's boot (heap_mark "after boot", every image
  // since 0.6.0-beta.9), printed after its console task has started.
  static final _bootDone = RegExp(r'heap after boot:');

  /// After a restart: the banner, then the end of the boot, and only then
  /// may anything be written. The banner comes in the first second, the
  /// console task at the very end; in between the boot's splash steps read
  /// the console and throw away what they read, so the end of a `cfg get
  /// own1` reached the console as the keys O, W, N, 1 -- and W wipes the
  /// station's archive (0.7.11 xprs_app.c, "scripted archive wipe").
  /// False when the boot did not end in [startMaxMs]: nothing is written.
  Future<bool> _awaitBoot(int bootWaitMs) async {
    if (bootWaitMs <= 0) return true;
    await _pump(bootWaitMs, until: () => _stationUp.hasMatch(_seen));
    if (!_stationUp.hasMatch(_seen)) {
      // No restart seen: a board that was running already reads its console.
      log('no banner seen');
      return true;
    }
    log('firmware up as $station');
    if (!_bootDone.hasMatch(_seen)) {
      note?.call('It is starting. Some boards take a few minutes...');
      await _pump(startMaxMs, until: () => _bootDone.hasMatch(_seen));
    }
    if (!_bootDone.hasMatch(_seen)) {
      log('still starting after ${startMaxMs ~/ 1000} s: nothing written');
      return false;
    }
    log('started');
    await sleep(800);
    return true;
  }

  Future<ConsoleClaim> claim(ConsoleOwner owner, int bootWaitMs) async {
    // The ROM loader may have raised the line rate; the firmware's console
    // runs at 115200 (ignored on a native USB CDC).
    await port.setBaud(115200);

    // Wait for the firmware, not the ROM: the app says "XPRS station X..."
    // once it is up, and its console task reads lines from then on. A
    // missed banner is not fatal; the first `cfg get` answers either way.
    if (!await _awaitBoot(bootWaitMs)) {
      return ConsoleClaim(station: station, why: 'the board did not finish starting');
    }

    // Is anybody listening, and whose is it now?
    final now = await _ask('cfg get own1', RegExp(r'own1=(\S*)'), tries: 6);
    if (now == null) {
      return ConsoleClaim(station: station, why: 'the board did not answer on its console');
    }
    final mine = now.group(1) == owner.npub;
    if (!mine) {
      final set = await _ask('cfg set own1 ${owner.npub}',
          RegExp('own1=${RegExp.escape(owner.npub)} \\(saved\\)'), tries: 3);
      if (set == null) return ConsoleClaim(station: station, why: 'the board did not take the key');
    }
    final setc = await _ask('cfg set own1c ${owner.call}',
        RegExp('own1c=${RegExp.escape(owner.call)} \\(saved\\)'), tries: 3);
    if (setc == null) return ConsoleClaim(station: station, why: 'the board did not take the callsign');
    if (!mine) {
      // A claim replaces the list (11.9), as pol_take_owner does.
      for (final k in ['own2', 'own3', 'own4']) {
        await _ask('cfg del $k', RegExp('$k cleared'), tries: 2);
      }
    }
    // Read back what it holds now: the answer is the proof.
    final back = await _ask('cfg get own1', RegExp(r'own1=(\S*)'), tries: 3);
    if (back?.group(1) != owner.npub) {
      return ConsoleClaim(station: station, why: 'the board did not keep the key');
    }
    return ConsoleClaim(station: station, ok: true, already: mine);
  }

  Future<ConsoleStation> read(int bootWaitMs) async {
    await port.setBaud(115200);
    if (!await _awaitBoot(bootWaitMs)) return ConsoleStation(station: station);
    final got = <String, String>{};
    for (final k in ['own1', 'own1c', 'name', 'ssid', 'wifi_on', 'tz', 'tz_auto', 'ap_on']) {
      final m = await _ask('cfg get $k', RegExp('(?:^|\\n)$k=([^\\r\\n]*)'), tries: k == 'own1' ? 4 : 2);
      if (m == null) {
        if (k == 'own1') return ConsoleStation(station: station);
        continue;
      }
      got[k] = m.group(1)!.trim();
    }
    bool yes(String? v) => v != null && v.isNotEmpty && 'yYtT1'.contains(v[0]);
    final tz = got['tz'] ?? '';
    return ConsoleStation(
      station: station,
      owner: got['own1'] ?? '',
      ownerCall: got['own1c'] ?? '',
      name: got['name'] ?? '',
      ssid: got['ssid'] ?? '',
      // Unset reads as the firmware's defaults: WiFi and the hotspot on.
      wifiOn: (got['wifi_on'] ?? '').isEmpty ? true : yes(got['wifi_on']),
      zone: tz.isNotEmpty ? tz : (yes(got['tz_auto']) || (got['tz_auto'] ?? '').isEmpty ? 'auto' : ''),
      hotspot: (got['ap_on'] ?? '').isEmpty ? true : yes(got['ap_on']),
      answered: true,
    );
  }

  Future<ConsoleSetupResult> setUp(ConsoleSetup setup, int bootWaitMs) async {
    final bad = setup.problem();
    if (bad != null) return ConsoleSetupResult(why: bad);
    await port.setBaud(115200);
    if (!await _awaitBoot(bootWaitMs)) {
      return const ConsoleSetupResult(why: 'the board did not finish starting');
    }
    // Listening at all? (Opening a native USB port can restart the board,
    // which is then a few seconds from reading its console.)
    if (await _ask('cfg get own1', RegExp(r'own1=(\S*)'), tries: 6) == null) {
      return const ConsoleSetupResult(why: 'the board did not answer on its console');
    }
    for (final l in setup.lines()) {
      final k = l[0], v = l[1];
      final ok = v.isEmpty
          ? await _ask('cfg del $k', RegExp('$k cleared \\(saved\\)'), tries: 3)
          : await _ask('cfg set $k $v', RegExp('(?:^|\\n)$k=.* \\(saved\\)'), tries: 3);
      if (ok == null) return ConsoleSetupResult(why: 'the board did not take $k');
    }
    return const ConsoleSetupResult(ok: true);
  }

  void _learnStation() {
    if (station.isNotEmpty) return;
    final m = _stationUp.firstMatch(_seen) ?? _bannerCall.firstMatch(_seen);
    if (m != null) station = m.group(1)!;
  }

  /// Send [line] and wait for [answer]; again up to [tries] times.
  Future<RegExpMatch?> _ask(String line, RegExp answer, {int tries = 3}) async {
    for (var i = 0; i < tries; i++) {
      _seen = '';
      await _send(line);
      RegExpMatch? hit;
      await _pump(answerMs, until: () {
        hit = answer.firstMatch(_seen);
        return hit != null;
      });
      if (hit != null) {
        log('${line.split(' ').take(3).join(' ')}: answered${i > 0 ? ' on try ${i + 1}' : ''}');
        return hit;
      }
    }
    log('${line.split(' ').take(3).join(' ')}: no answer after $tries tries');
    return null;
  }

  /// A console line, a few bytes at a time: an older image reads its
  /// console a character per UI tick, and the USB-JTAG ring drops the tail
  /// of a line written in one go.
  Future<void> _send(String line) async {
    final b = utf8.encode('$line\n');
    for (var o = 0; o < b.length; o += 8) {
      if (cancelled()) throw const SerialException('stopped');
      await port.write(Uint8List.fromList(b.sublist(o, o + 8 > b.length ? b.length : o + 8)));
      await sleep(15);
    }
  }

  /// Read for up to [ms], stopping early when [until] says so. A port that
  /// vanished (a native USB board re-enumerates on reset) is opened again.
  Future<void> _pump(int ms, {required bool Function() until}) async {
    final end = DateTime.now().millisecondsSinceEpoch + ms;
    while (DateTime.now().millisecondsSinceEpoch < end) {
      if (cancelled()) throw const SerialException('stopped');
      Uint8List got;
      try {
        got = await port.read(512, 100);
      } on SerialException catch (e) {
        log('port: $e, opening it again');
        await _reopen(end);
        continue;
      }
      if (got.isNotEmpty) {
        _take(got);
        if (until()) return;
      }
    }
  }

  Future<void> _reopen(int end) async {
    try {
      await port.close();
    } catch (_) {}
    while (DateTime.now().millisecondsSinceEpoch < end) {
      await sleep(300);
      try {
        await port.open(115200);
        return;
      } on SerialException {
        // Not back yet.
      }
    }
    throw const SerialException('the board did not come back after the reset');
  }
}
