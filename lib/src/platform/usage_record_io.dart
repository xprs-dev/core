/*
 * UsageRecord: what this program costs the device, minute by minute, kept on
 * the device so that "it drained my battery last night" can be answered the
 * next morning (performance.md 8.48).
 *
 * One row a minute, on the minute pass the CPU summary already makes (no clock
 * of its own): CPU of the whole process and of its busiest threads from
 * /proc/self, what the workers have in hand ([WorkInHand]), memory, disk
 * traffic, battery and power tier. When something is wrong (a thread above
 * [hotPct] for [hotMinutes] minutes, memory up by [grownMb]) and otherwise
 * every half hour, a second kind of row says what the memory consists of and
 * how large the stores are and how much they grew.
 *
 * The rows go to `usage.jsonl` in the program's folder, two files of
 * [maxBytes], and to `GET /api/usage`. They hold numbers, thread names, names
 * of work and file names: no messages, no people. They leave the device only
 * when its owner takes them.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../services/log_service.dart';
import '../services/power_state.dart';
import 'off_thread.dart';
import 'work_in_hand.dart';

class UsageRecord {
  UsageRecord._();
  static final UsageRecord instance = UsageRecord._();

  static const int hotPct = 70;
  static const int hotMinutes = 3;
  static const int grownMb = 100;
  static const int maxBytes = 1 << 20;
  static const int keptRows = 720;

  /// Ticks a second of /proc's CPU times: 100 on every Linux and Android.
  static const int _hz = 100;

  /// Where /proc/self is; a test gives a folder of its own.
  String proc = '/proc/self';

  File? _file;
  String _dataRoot = '';
  final List<String> _rows = [];
  Map<String, int>? _cpu; // thread id -> ticks at the last sample
  int _whole = 0; // the whole process, in ticks
  Map<String, int> _io = {};
  final Map<String, int> _hotFor = {}; // thread id -> minutes in a row
  Map<String, int> _stores = {};
  int _anonAtDetail = 0;
  DateTime _lastAt = DateTime.now();
  DateTime? _detailAt;
  bool _busy = false;

  /// Keep the record in [dir]; [dataRoot] is where the stores are.
  Future<void> init(String dir, String dataRoot) async {
    if (!(Platform.isLinux || Platform.isAndroid)) return;
    _dataRoot = dataRoot;
    await Directory(dir).create(recursive: true);
    _file = File('$dir/usage.jsonl');
    await _write({'start': true, 'pid': pid, 'cores': Platform.numberOfProcessors});
  }

  /// One row. Called once a minute by the CPU summary.
  Future<void> sample() async {
    if (_busy || _file == null) return;
    _busy = true;
    try {
      await _sample();
    } catch (_) {
      // Telemetry never breaks the program.
    } finally {
      _busy = false;
    }
  }

  Future<void> _sample() async {
    final now = DateTime.now();
    final span = now.difference(_lastAt).inMilliseconds / 1000;
    _lastAt = now;
    final names = <String, String>{};
    final cpu = <String, int>{};
    await for (final t in Directory('$proc/task').list(followLinks: false)) {
      final tid = t.path.split('/').last;
      try {
        final (name, ticks) = parseStat(await File('${t.path}/stat').readAsString());
        names[tid] = tid == '$pid' ? 'main' : name;
        cpu[tid] = ticks;
      } catch (_) {} // the thread ended
    }
    final before = _cpu;
    _cpu = cpu;
    final status = _numbers(await File('$proc/status').readAsString());
    final (_, whole) = parseStat(await File('$proc/stat').readAsString());
    final wholeBefore = _whole;
    _whole = whole; // with the threads that ended meanwhile
    final io = await _readIo();
    final ioBefore = _io;
    _io = io;
    final open = WorkInHand.open;
    final done = WorkInHand.drain();
    if (before == null || span <= 0) return; // nothing to compare with yet

    final by = <(String, int)>[];
    final hot = <String>[];
    cpu.forEach((tid, ticks) {
      final d = ticks - (before[tid] ?? 0);
      if (d <= 0) return;
      final pct = (d * 100 / _hz / span).round();
      if (pct >= 3) by.add((tid, pct));
      if (pct >= hotPct) {
        if ((_hotFor[tid] = (_hotFor[tid] ?? 0) + 1) >= hotMinutes) hot.add(tid);
      } else {
        _hotFor.remove(tid);
      }
    });
    _hotFor.removeWhere((tid, _) => !cpu.containsKey(tid));
    by.sort((a, b) => b.$2.compareTo(a.$2));
    int moved(String k) =>
        ioBefore.isEmpty ? 0 : ((io[k] ?? 0) - (ioBefore[k] ?? 0)) >> 10;
    final power = PowerState.instance;
    final anon = (status['RssAnon'] ?? 0) >> 10;
    await _write({
      'cpu': ((whole - wholeBefore) * 100 / _hz / span).round(),
      'threads': {for (final (tid, p) in by.take(4)) '${names[tid]}/$tid': p},
      if (open.isNotEmpty) 'inHand': {for (final (w, s) in open.take(6)) w: s},
      if (done.isNotEmpty)
        'done': {for (final e in done.entries) e.key: [e.value.$1, e.value.$2]},
      'anonMB': anon,
      'swapMB': (status['VmSwap'] ?? 0) >> 10,
      // What went through files and sockets. (read_bytes, the disk's own
      // count, is 0 on phones whose kernel does not keep it.)
      'readKB': moved('rchar'),
      'writeKB': moved('wchar'),
      // Threads, and those started since the last row: work spread over many
      // short ones shows in no line of 'threads'.
      'nThreads': [cpu.length, cpu.keys.where((t) => !before.containsKey(t)).length],
      'battery': power.batteryLevel,
      'plugged': power.isPowered,
      'tier': power.tier.value.name,
      if (power.hasActiveHold) 'holds': power.status['holds'],
      if (span > 90) 'span': span.round(), // the device slept
    });

    // Said in the log when it starts, then once an hour.
    for (final tid in hot) {
      final m = _hotFor[tid]!;
      if (m != hotMinutes && m % 60 != 0) continue;
      LogService.instance.add('perf: thread ${names[tid]}/$tid busy for $m min; '
          'in hand: ${open.isEmpty ? 'nothing said' : open.take(4).map((w) => '${w.$1} ${w.$2}s').join(', ')}');
    }
    final due = _detailAt == null || now.difference(_detailAt!).inMinutes >= 30;
    final fresh = hot.any((t) => _hotFor[t] == hotMinutes);
    if (due || fresh || anon - _anonAtDetail >= grownMb) {
      _detailAt = now;
      _anonAtDetail = anon;
      final (memory, stores) =
          await offThread(_detail, ('$proc/smaps', _dataRoot), debugLabel: 'usage-detail');
      final grew = <String, List<int>>{};
      final large = stores.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
      for (final e in large.take(12)) {
        grew[e.key] = [e.value >> 10, (e.value - (_stores[e.key] ?? e.value)) >> 10];
      }
      _stores = stores;
      await _write({
        'memoryMB': memory,
        'storesKB': grew,
        // What everybody counted, while it is still in the log.
        if (fresh)
          'perf': [
            for (final l in LogService.instance.tail(400))
              if (l.contains('perf:')) l,
          ].reversed.take(20).toList(),
      });
    }
  }

  Future<Map<String, int>> _readIo() async {
    try {
      return _numbers(await File('$proc/io').readAsString());
    } catch (_) {
      return const {};
    }
  }

  Future<void> _write(Map<String, Object?> row) async {
    final line = jsonEncode({'t': DateTime.now().toIso8601String().substring(0, 19), ...row});
    _rows.add(line);
    if (_rows.length > keptRows) _rows.removeRange(0, _rows.length - keptRows);
    final f = _file;
    if (f == null) return;
    try {
      if (await f.exists() && await f.length() > maxBytes) {
        await f.rename('${f.path}.1');
      }
      await f.writeAsString('$line\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// The newest [n] rows, and where all of them are.
  Map<String, Object?> json({int n = 120}) => {
        'file': _file?.path,
        'inHand': {for (final (w, s) in WorkInHand.open) w: s},
        'rows': [
          for (final r in _rows.skip(_rows.length > n ? _rows.length - n : 0)) jsonDecode(r),
        ],
      };

  /// A line of /proc/.../stat: the thread's name, and its CPU time in ticks.
  /// The name may hold spaces and brackets, so the last bracket ends it.
  static (String, int) parseStat(String s) {
    final a = s.indexOf('('), b = s.lastIndexOf(')');
    final f = s.substring(b + 2).split(' ');
    return (s.substring(a + 1, b), int.parse(f[11]) + int.parse(f[12]));
  }

  static final RegExp _number = RegExp(r'^(\w+):\s+(\d+)', multiLine: true);
  static Map<String, int> _numbers(String s) => {
        for (final m in _number.allMatches(s)) m[1]!: int.parse(m[2]!),
      };

  /// The kind of memory a mapping of /proc/self/smaps is.
  static String kindOf(String name) {
    final n = name.toLowerCase();
    if (n.contains('dart')) return 'dart';
    if (n.contains('scudo') || n.contains('malloc') || n == '[heap]') return 'native';
    if (n.contains('dalvik')) return 'java';
    if (n.contains('kgsl') || n.contains('mali') || n.contains('dmabuf') || n.contains('/dri')) {
      return 'graphics';
    }
    if (n.startsWith('[stack') || n.contains('stack_and_tls')) return 'stacks';
    if (n.isEmpty || n.startsWith('[anon')) return 'unnamed';
    return 'files';
  }
}

/// Off the main isolate: what the memory consists of (MB, in RAM and
/// swapped), and the size of every store.
Future<(Map<String, int>, Map<String, int>)> _detail((String, String) a) async {
  final kinds = <String, int>{};
  try {
    var kind = 'unnamed';
    final head = RegExp(r'^[0-9a-f]+-[0-9a-f]+ \S+ \S+ \S+ \S+\s*(.*)$');
    await for (final l in File(a.$1)
        .openRead()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      if (l.startsWith('Anonymous:') || l.startsWith('Swap:')) {
        final kb = int.tryParse(l.split(RegExp(r'\s+'))[1]) ?? 0;
        if (kb > 0) kinds[kind] = (kinds[kind] ?? 0) + kb;
      } else {
        final m = head.firstMatch(l);
        if (m != null) kind = UsageRecord.kindOf(m[1]!.trim());
      }
    }
  } catch (_) {}
  final stores = <String, int>{};
  // A profile keeps its stores two to four folders down; anything deeper is
  // a person's own files.
  Future<void> walk(Directory d, int deep) async {
    var seen = 0;
    try {
      await for (final e in d.list(followLinks: false)) {
        if (++seen > 2000) return;
        if (e is File && e.path.contains('.zx')) {
          stores[e.path.substring(a.$2.length)] = await e.length();
        } else if (e is Directory && deep > 0) {
          await walk(e, deep - 1);
        }
      }
    } catch (_) {}
  }

  if (a.$2.isNotEmpty) await walk(Directory(a.$2), 5);
  return ({for (final e in kinds.entries) e.key: e.value >> 10}, stores);
}
