// Which archiver holds which file, known across the archivers (XPRS.md
// 12.9.2, "finding the bytes across the network").
//
// A station knew a file's holders only from what it had been told about
// that one file: the author of the message that named it, and whoever
// answered a fetch with 202. An archiver asked for a hash it had never met
// answered 404 and named nobody, though the archiver next to it held the
// bytes.
//
// So an always-on public archiver says what it holds: for each file that
// lands in its store, one signed `t:file f:<itself> file:<ref> size:<n>`,
// the statement a shared folder already makes about its files (7.7.7). It
// is a publication like any other: kept, handed to the other archivers as
// it is made (12.9.8), and asked for with `kind:file` by the ones that
// missed it. An archiver that takes such a record notes the holder against
// the hash, and from then on answers `q:have` with a name in `m:try` and
// fetches the file without being told where from.
//
// The record names a hash and a holder, nothing else: no bytes move, and a
// file that is not public is still refused by its holder when asked
// (XprsFileServer.authorize). A false record costs one wasted ask, as a
// false `hears:` does (15.6.3).
//
// The class decides and counts. The store, the signer and the key check
// are injected (MeshService), so it runs in a test as in a station.
import 'dart:collection';

import 'xprs_files.dart' show xprsFileSha;
import 'xprs_folder.dart' show xprsFileRefOf;
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

class XprsFileIndex {
  XprsFileIndex._();
  static final XprsFileIndex instance = XprsFileIndex._();

  /// Records this station makes in one minute, at most: a library dropped
  /// into the store in one go is not announced file by file at once. What
  /// was not said is found by asking (`q:have`), as before.
  static const int perMinute = 20;

  /// Holders noted per file.
  static const int maxHolders = 8;
  static const int _remembered = 4096;

  /// Holders noted in all, and how often the store is told to keep to it.
  static const int maxNoted = 200000;
  static const int pruneEvery = 2000;

  /// Files of this device that nobody was told of: they are in the store to be looked
  /// at here, and are not said to be held until their owner shares them.
  static final Set<String> own = {};

  /// True when this station is an always-on public archiver now.
  bool Function()? enabled;

  /// This station's callsign, base form.
  String Function()? self;

  /// Sign and publish one canonical packet as this station's own.
  void Function(String canonical)? publish;

  /// Keep that [holder] holds [shaHex]; and read who is noted.
  void Function(String shaHex, String holder)? keep;
  List<String> Function(String shaHex)? holdersOf;

  /// Drop the oldest notes beyond [maxRows].
  void Function(int maxRows)? prune;

  /// True when [p]'s signature verifies under its author's key.
  bool Function(XprsPacket p)? verified;

  /// Works out [p]'s signature off this isolate when [verified] would have
  /// to do it here; null when it is already known (or cannot be). [offer]
  /// then waits for it and offers the record again (performance.md 8.34).
  Future<void>? Function(XprsPacket p)? warm;

  int said = 0, heldBack = 0, noted = 0;
  final LinkedHashSet<String> _saidOf = LinkedHashSet<String>();
  int _windowMs = 0, _inWindow = 0;

  /// A file of [size] bytes landed in this station's store.
  void landed(String shaHex, int size, String ext, {int? nowMs}) {
    final pub = publish;
    final me = (self?.call() ?? '').trim().toUpperCase();
    if (pub == null || me.isEmpty || !(enabled?.call() ?? false)) return;
    // The store names a file by the 43-character form; a caller may hand
    // either (7.7).
    final sha = xprsFileSha(shaHex) ?? '';
    if (sha.length != 64 || size <= 0 || _saidOf.contains(sha) || own.contains(sha)) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (now - _windowMs >= 60000 || now < _windowMs) {
      _windowMs = now;
      _inWindow = 0;
    }
    if (_inWindow >= perMinute) {
      heldBack++;
      return;
    }
    _inWindow++;
    if (_saidOf.length >= _remembered) _saidOf.remove(_saidOf.first);
    _saidOf.add(sha);
    said++;
    pub(XprsPacket.of({
      't': 'file',
      'f': me,
      'ts': xprsNowTs(now),
      'file': xprsFileRefOf(sha, ext.isEmpty ? 'bin' : ext),
      'size': '$size',
    }).encode());
  }

  /// The hash [p] says its author holds, when [p] is such a record: a
  /// `t:file` for everybody that carries a reference and no bytes. Null
  /// otherwise. Cheap; says nothing about the signature.
  static String? recordOf(XprsPacket p) {
    if (p.type != 'file') return null;
    if ((p['d'] ?? '').trim().isNotEmpty) return null;
    if (p.has('off') || p.has('b')) return null;
    return xprsFileSha(p['file']);
  }

  /// Every verified record, with its hash and holder: the holder index
  /// (XprsHolderIndex: size, type, whole or partial) and the collection
  /// indexer hear it, a repeat too, since a repeat is a holder confirming.
  void Function(XprsPacket p, String shaHex, String holder)? onRecord;

  /// Others who want to hear of them (TerminalLogins).
  final Set<void Function(XprsPacket p, String shaHex, String holder)>
      listeners = {};

  /// Feed one packet the funnel accepted. True when a holder was noted.
  bool offer(XprsPacket p, {bool warmed = false}) {
    final sha = recordOf(p);
    final k = keep;
    final heard = onRecord;
    final wanted = heard != null || listeners.isNotEmpty;
    if (sha == null || (k == null && !wanted)) return false;
    final from = (p['f'] ?? '').split('-').first.trim().toUpperCase();
    final me = (self?.call() ?? '').trim().toUpperCase();
    if (from.isEmpty || from == me) return false;
    // Who is noted is read once, and where the records are wanted anyway only
    // after the signature; the same holder saying it again is not looked up
    // for ten minutes.
    final pair = '$sha|$from';
    final now = DateTime.now().millisecondsSinceEpoch;
    bool noted_() {
      final at = _notedAt[pair];
      if (at != null && (now - at).abs() < 10 * 60 * 1000) return true;
      final held = holdersOf?.call(sha) ?? const <String>[];
      if (!held.contains(from) && held.length < maxHolders) return false;
      _noteAt(pair, now);
      return true;
    }

    if (!wanted && noted_()) return false;
    if (!warmed) {
      final w = warm?.call(p);
      if (w != null) {
        w.whenComplete(() => offer(p, warmed: true));
        return false;
      }
    }
    if (!(verified?.call(p) ?? false)) {
      // Its author's key may still be on its way: the archivers' hand-on
      // keeps the record and offers it again (XprsArchiverPush.keyLearned).
      return false;
    }
    heard?.call(p, sha, from);
    for (final l in listeners.toList()) {
      l(p, sha, from);
    }
    if (k == null || noted_()) return false;
    k(sha, from);
    _noteAt(pair, now);
    noted++;
    // What others say they hold has no end; the store keeps the newest.
    if (noted % pruneEvery == 0) prune?.call(maxNoted);
    return true;
  }

  /// When each (file, holder) was last found noted.
  final Map<String, int> _notedAt = {};
  void _noteAt(String pair, int now) {
    _notedAt.remove(pair);
    if (_notedAt.length >= _remembered) _notedAt.remove(_notedAt.keys.first);
    _notedAt[pair] = now;
  }

  Map<String, dynamic> get json =>
      {'said': said, 'heldBack': heldBack, 'noted': noted};

  /// For tests.
  void reset() {
    _saidOf.clear();
    _notedAt.clear();
    said = heldBack = noted = 0;
    _windowMs = _inWindow = 0;
  }
}
