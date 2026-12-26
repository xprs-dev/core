/*
 * TerminalLogins -- a station finds the password somebody set in the app
 * (app/docs/plan-ssh.md, "The password set in the app").
 *
 * The person publishes a login file (login_file.dart), described by a signed
 * `t:file tag:login` like any file they publish. This station learns of it in
 * two ways:
 *
 *   [heard]   the description passed by: the file is fetched then, while the
 *             device of the person is most likely there
 *   [ready]   somebody logs in as them: what is known is taken first, and who
 *             was never heard of is asked for among the archives
 *
 * What the file holds for this station goes to TerminalPasswords, and from
 * then on a login needs nobody else. The newest file counts, by the time the
 * person signed.
 *
 * Anybody may publish a file and anybody may try a name, so all of it is
 * bounded: the size, how many at once, how often for one callsign.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../platform/off_thread.dart';
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_catchup.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_file_catalog.dart';
import '../xprs/xprs_file_index.dart';
import '../xprs/xprs_files.dart' show XprsFileServer;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_primary.dart' show kXprsPrimaryCallsign;
import 'login_file.dart';
import 'terminal_keys.dart';
import 'terminal_passwords.dart';

class TerminalLogins {
  TerminalLogins({
    required this.passwords,
    required this.scalar,
    required this.dir,
    XprsFileCatalog? catalog,
    String? Function(String call)? keyOf,
    Future<bool> Function(String call)? askKey,
    Uint8List? Function(String shaHex)? held,
    this.least = LoginFile.minLogN,
    List<String> Function()? places,
  })  : places = places ?? _places,
        held = held ?? ((sha) => XprsFileServer.instance.bytesOf?.call(sha)),
        catalog = catalog ?? XprsFileCatalog.instance,
        keyOf = keyOf ?? RnsService.instance.pubkeyForCallsign,
        askKey = askKey ??
            ((c) => XprsFetch.instance.requestKeys(c, reason: 'login'));

  final TerminalPasswords passwords;

  /// The least work a sealed key may ask; tests lower it.
  final int least;

  /// The key of this station, which opens the boxes made for it.
  final BigInt? Function() scalar;

  /// Where a file lies while it is read.
  final String dir;
  final XprsFileCatalog catalog;
  final String? Function(String call) keyOf;
  final Future<bool> Function(String call) askKey;

  /// Where to ask for the file before the archives this station chose, which
  /// may be none: hub1, and the public archives it knows.
  final List<String> Function() places;
  static List<String> _places() => [
        kXprsPrimaryCallsign,
        ...XprsCatchup.instance.namesArchives,
      ];

  /// The bytes of a file this station holds itself.
  final Uint8List? Function(String shaHex) held;

  /// How long somebody who logs in waits for the archives, once in
  /// [askEveryMs]; a test shortens it.
  static Duration patience = Duration(seconds: 15);

  /// How much longer when the file was found and is on its way: not for every
  /// mistyped password.
  static Duration arriving = Duration(seconds: 30);
  final Set<String> _coming = {};

  /// How long one holder has to say that it has the file.
  static const Duration holderWithin = Duration(seconds: 12);
  static const Duration fetchWithin = Duration(seconds: 40);

  /// The same in the first round. The file is a few hundred bytes: who has it
  /// sends it within a second, and one holder that said yes and sent nothing
  /// kept a person waiting for 40 s, past the end of their login, while the
  /// next one had it at once (2026-12-26).
  static const Duration quickly = Duration(seconds: 6);

  /// The archives are asked for one callsign at most this often, and after
  /// [askAgainMs] when the login failed: the station may just have started, or
  /// the person set the password a moment ago.
  static const int askEveryMs = 10 * 60 * 1000, askAgainMs = 60 * 1000;
  static const int maxAtOnce = 8, maxKnown = 2000;

  /// The searches of the archives: when each began, whether the login that
  /// began it failed, and the work until a login waited for it.
  final Map<String, ({int at, bool failed, Future<void>? work})> _asked = {};
  final Map<String, Future<void>> _busy = {};
  final Map<String, XprsFileFound> _after = {};

  void start() => XprsFileIndex.instance.listeners.add(heard);
  void stop() => XprsFileIndex.instance.listeners.remove(heard);

  /// A verified description of a file passed by.
  void heard(XprsPacket p, String shaHex, String holder) {
    if ((p['tag'] ?? '') != LoginFile.tag) return;
    // Taken from the packet itself: the archive writes it down later.
    final f = XprsFileFound.of(p);
    if (f == null || f.name != LoginFile.name) return;
    unawaited(_once(f.publisher, ask: false, f: f));
  }

  /// Somebody logs in as [user]: what they set in the app is searched for,
  /// beside the first try of the password. Answers at once, with when the
  /// password kept here was set (0: none is).
  ///
  /// With [wait], after a wrong password: when that search ended, or in
  /// [patience]. Another answer than before means that something newer is
  /// here. A login waits while a search runs, whether or not there is a password
  /// here, so how long a refusal takes does not say who has one.
  Future<int> ready(String user, {bool wait = false}) async {
    final c = TerminalKeys.norm(user);
    if (c.isEmpty) return 0;
    if (wait) {
      final a = _asked[c];
      if (a != null) {
        _asked[c] = (at: a.at, failed: true, work: null);
        final w = a.work ?? _busy[c];
        await w?.timeout(patience, onTimeout: () {});
        if (_coming.contains(c)) await w?.timeout(arriving, onTimeout: () {});
      }
      return passwords.setAt(c);
    }
    final now = passwords.nowMs(), was = _asked[c];
    final ask = was == null ||
        now - was.at >= (was.failed ? askAgainMs : askEveryMs);
    final work = _once(c, ask: ask);
    if (ask) {
      if (_asked.length >= maxKnown) _asked.remove(_asked.keys.first);
      _asked[c] = (at: now, failed: false, work: work);
    }
    unawaited(work);
    return passwords.setAt(c);
  }

  /// A search for what [user] set in the app is running. Every callsign
  /// that is tried is searched for; that somebody published a login file is
  /// public anyway, what it holds is not.
  bool searching(String user) => _busy.containsKey(TerminalKeys.norm(user));

  /// One piece of work at a time for a callsign. [f]: this file, instead of
  /// looking for one.
  Future<void> _once(String call, {required bool ask, XprsFileFound? f}) {
    final c = TerminalKeys.norm(call);
    final going = _busy[c];
    if (going != null) {
      // Of several that come in the meantime only the last one waits.
      if (f != null) _after[c] = f;
      return going;
    }
    if (_busy.length >= maxAtOnce) return Future.value();
    return _busy[c] = _look(c, ask: ask, heard: f).catchError((Object e) {
      LogService.instance.add('terminal: login file of $c: $e');
    }).whenComplete(() {
      _busy.remove(c); // not returned: it would wait for itself
      final next = _after.remove(c);
      if (next != null) unawaited(_once(c, ask: false, f: next));
    });
  }

  Future<void> _look(String c,
      {required bool ask, XprsFileFound? heard}) async {
    var hex = keyOf(c);
    if (heard != null) {
      if (hex != null) await _take(c, hex, heard);
      return;
    }
    var asked = false;
    if (hex == null && ask) {
      // Both at once: somebody is waiting.
      // The key may come another way meanwhile, so no archive that is silent
      // holds this up: the next login goes on with what is here then.
      await Future.wait([askKey(c), catalog.refresh(c, first: places())])
          .timeout(patience, onTimeout: () => const []);
      asked = true;
      hex = keyOf(c);
    }
    if (hex != null) await _find(c, hex, ask: ask, asked: asked);
  }

  Future<void> _find(String c, String hex,
      {required bool ask, required bool asked}) async {
    final key = Uint8List.fromList(HEX.decode(hex));
    XprsFileFound? newest() => catalog
        .described(c, key, tag: LoginFile.tag, name: (n) => n == LoginFile.name)
        .firstOrNull;
    var f = newest();
    if (f != null && await _take(c, hex, f)) f = null;
    if (!ask) return;
    // Something newer, or what no holder known here gave.
    final had = f;
    if (!asked) await catalog.refresh(c, first: places());
    f = newest();
    if (f != null && f.shaHex != had?.shaHex) await _take(c, hex, f);
  }

  /// True when [f] is no news, or was read.
  Future<bool> _take(String c, String hex, XprsFileFound f) async {
    final d = scalar();
    if (d == null) return true;
    // A date ahead of the clock would outlive every later file.
    final now = passwords.nowMs();
    final at = f.tsMs > now ? now : f.tsMs;
    if (at <= passwords.setAt(c)) return true;
    if (f.size <= 0 || f.size > LoginFile.maxBytes) return true;
    // An archive the person chose has it already.
    var bytes = held(f.shaHex);
    if (bytes == null) {
      _coming.add(c);
      try {
        bytes = await _fetch(f);
      } finally {
        _coming.remove(c);
      }
    }
    if (bytes == null) return false;
    final npub = NostrCrypto.encodeNpub(hex);
    final got = await offThread<List<Object>, (bool, String?)>(
        _openJob, [bytes, npub, d, least], debugLabel: 'login-file');
    if (!got.$1) return true;
    if (passwords.take(c, npub, got.$2, at)) {
      LogService.instance.add(got.$2 == null
          ? 'terminal: the password of $c ended'
          : 'terminal: took the password $c set in the app');
    }
    return true;
  }

  Future<Uint8List?> _fetch(XprsFileFound f) async {
    await Directory(dir).create(recursive: true);
    final path = await catalog.fetch(f,
            destDir: dir, timeout: quickly, acceptWithin: quickly) ??
        await catalog.fetch(f,
            destDir: dir, timeout: fetchWithin, acceptWithin: holderWithin);
    if (path == null) return null;
    final file = File(path);
    try {
      if (await file.length() > LoginFile.maxBytes) return Uint8List(0);
      return Uint8List.fromList(
          [for (final part in await file.openRead().toList()) ...part]);
    } finally {
      try {
        await file.delete();
      } on FileSystemException {
        // Read already; the next one replaces it.
      }
    }
  }

  /// Is it the file of this person, and what it holds for this station.
  static (bool, String?) _openJob(List<Object> a) {
    final f = LoginFile.parse(a[0] as Uint8List);
    if (f == null || f.npub != a[1]) return (false, null);
    return (true, f.openAsStation(a[2] as BigInt, least: a[3] as int));
  }
}
