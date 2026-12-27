/*
 * XprsNotices -- what happened to a person while they were away: who liked,
 * answered or named them in public (app/docs/plan-ssh.md, "Notifications").
 *
 * Noted as it is heard, one keyed lookup for a packet that points at another
 * one, so nobody's login searches the archive. Kept for the callsigns the host
 * asks for ([wanted]: those who use its terminal), the newest [most] each, for
 * [keep]. Only what everybody may read is written in words; what was said in a
 * closed group is named, never quoted.
 *
 * Their private messages are not here: those are opened for them while they are
 * logged in (XprsPerson.mail). What of all this they have seen is theirs, so it
 * is kept locked with their key.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../profile/key_derivation.dart';
import '../../profile/profile_crypto.dart';
import '../../storage/kv_write_behind.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_parts.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart';

enum XprsNoticeKind { like, answer, mention, game }

class XprsNotice {
  const XprsNotice(
      {required this.id,
      required this.kind,
      required this.ts,
      this.from = '',
      this.target = '',
      this.type = '',
      this.to = '',
      this.scope = '',
      this.text = '',
      this.about = ''});

  /// The packet that did it (section 5).
  final String id;
  final XprsNoticeKind kind;

  /// Epoch seconds.
  final int ts;
  final String from;

  /// The packet of theirs it is about, and the first words of that.
  final String target, about;

  /// `message` or `status`, and where it was said: the group, or the scope.
  final String type, to, scope;
  final String text;

  Map<String, Object> toJson() => {
        'i': id, 'k': kind.name, 't': ts, //
        for (final (k, v) in [
          ('f', from), ('r', target), ('y', type), ('d', to), ('s', scope), ('m', text), ('a', about) //
        ])
          if (v.isNotEmpty) k: v,
      };

  static XprsNotice? of(Object? j) {
    if (j is! Map) return null;
    String s(String k) => '${j[k] ?? ''}';
    final kind = XprsNoticeKind.values.where((k) => k.name == s('k')).firstOrNull;
    final ts = j['t'];
    if (kind == null || ts is! int) return null;
    return XprsNotice(
        id: s('i'), kind: kind, ts: ts, from: s('f'), target: s('r'), //
        type: s('y'), to: s('d'), scope: s('s'), text: s('m'), about: s('a'));
  }
}

class XprsNotices {
  XprsNotices();
  static final XprsNotices instance = XprsNotices();

  static const int most = 60, seenMost = 600, textMost = 200;
  static const Duration keep = Duration(days: 30);

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// Whose notices are kept: asked with a callsign for every like, answer and
  /// mention heard.
  bool Function(String call) wanted = (_) => false;

  ZxSqlDb? _db;
  KvWriteBehind? _kv;
  final XprsPartTable _parts = XprsPartTable();

  void init(String path) {
    close();
    try {
      final db = _db = openStoreDb(path);
      _kv = KvWriteBehind(db.kv('notices'));
    } catch (e) {
      LogService.instance.add('terminal: no notifications are kept: $e');
    }
  }

  void close() {
    _kv?.flush();
    _db?.dispose();
    _db = null;
    _kv = null;
  }

  static String _base(String? c) => NostrCrypto.bareCallsign(c ?? '').trim().toUpperCase();

  // ---- what is heard ----

  static final RegExp _named = RegExp(r'(?:^|[^A-Za-z0-9_@])@(X1[A-Z0-9]{2,8})(?![A-Za-z0-9])');

  /// [p] was heard. Nothing for the many that point at nobody.
  void note(XprsPacket p) {
    if (_kv == null) return;
    final type = p.type;
    if (type != 'message' && type != 'status' && type != 'reaction') return;
    // What is said to one person is theirs to open, not the station's.
    final to = _base(p['d']);
    if (to.isNotEmpty && !to.startsWith('X5') && !(p['d'] ?? '').startsWith('#') && _isCall(to)) return;
    var whole = p, words = p['m'] ?? '';
    if (p.has('n')) {
      final done = _parts.offer(p, clear: p.has('x') ? null : words);
      if (done == null) return;
      words = done.text;
      whole = done.sig == null ? done.packet : done.packet.with_('sig', done.sig!);
    }
    if (whole.has('edit')) return;
    final at = whole['r'] ?? '';
    if (at.isEmpty && !words.contains('@X1')) return;
    unawaited(_note(whole, words, at).catchError((Object e) {
      LogService.instance.add('terminal: a notification was not kept: ${e.runtimeType}');
    }));
  }

  /// A callsign or an address, not the name of an open group.
  static bool _isCall(String to) => to.contains('@') || RegExp(r'^(X[1-4]|MT|MC|TG|LX)').hasMatch(to);

  Future<void> _note(XprsPacket p, String words, String at) async {
    final from = _base(p['f']);
    final target = at.isEmpty ? null : _packet(at);
    final owner = _base(target?['f']);
    final like = p.type == 'reaction';
    final back = like ? p['remove'] == 'like' : p.has('remove');
    if (like && !back && p['add'] != 'like') return;

    // Whom it concerns: who wrote what it points at, and who is named in it.
    final who = <String, XprsNoticeKind>{
      if (!like && !back)
        for (final m in _named.allMatches(words)) m[1]!: XprsNoticeKind.mention,
      if (owner.startsWith('X1') && !back) owner: like ? XprsNoticeKind.like : XprsNoticeKind.answer,
    }..removeWhere((c, _) => c == from || !wanted(c));

    // Taken back: a like by who gave it, words by who said them.
    final gone = <String>{
      if (back && like && owner.startsWith('X1')) owner,
      if (back && !like && owner == from) ...{
        for (final m in _named.allMatches(target?['m'] ?? '')) m[1]!,
        if (_base(_packet(target?['r'] ?? '')?['f']) case final o when o.startsWith('X1')) o,
      },
    }..removeWhere((c) => !wanted(c));
    if (who.isEmpty && gone.isEmpty) return;

    if (!await _signed(p, from)) return;
    for (final c in gone) {
      final l = of(c);
      final left = [
        for (final n in l)
          if (like ? !(n.kind == XprsNoticeKind.like && n.from == from && n.target == at) : n.id != at) n
      ];
      if (left.length != l.length) _put(c, list: left);
    }
    for (final MapEntry(key: c, value: kind) in who.entries) {
      add(
          c,
          XprsNotice(
              id: xprsIdentifier(p),
              kind: kind,
              ts: (xprsParseTs(p['ts']) ?? nowMs()) ~/ 1000,
              from: from,
              target: at,
              type: like ? target?.type ?? '' : p.type,
              to: (p['d'] ?? '').trim().toUpperCase(),
              scope: p['scope'] ?? '',
              text: like || p.has('x') ? '' : _short(words),
              about: target == null || target.has('x') ? '' : _short(target['m'] ?? '')));
    }
  }

  static XprsPacket? _packet(String id) {
    if (id.isEmpty) return null;
    final a = XprsArchive.instance;
    final w = a.pendingWire(id) ?? a.wireById(id);
    return w == null ? null : XprsPacket.parse(w);
  }

  static String _short(String s) =>
      s.runes.length <= textMost ? s : String.fromCharCodes(s.runes.take(textMost));

  /// Whether [from] really said it: signed with their key, or carried here from
  /// a network that signs nothing.
  static Future<bool> _signed(XprsPacket p, String from) async {
    if (!p.has('sig')) return xprsNetworkOf(from) != null;
    final key = XprsArchive.instance.keyResolver?.call(from);
    if (key == null) return false;
    await xprsWarmVerdict(p, key);
    return xprsVerify(p, key) == XprsSigState.verified;
  }

  // ---- what is kept ----

  Map<String, dynamic> _get(String call) {
    try {
      final s = _kv?.getString(call);
      return s == null ? {} : (jsonDecode(s) as Map).cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  void _put(String call, {List<XprsNotice>? list, Map<String, int>? places, bool? read}) {
    final j = _get(call);
    if (list != null) {
      final old = nowMs() ~/ 1000 - keep.inSeconds;
      final l = [for (final n in list) if (n.ts >= old) n]..sort((a, b) => b.ts.compareTo(a.ts));
      j['l'] = [for (final n in l.take(most)) n.toJson()];
    }
    if (places != null) j['p'] = places;
    if (read != null) j['b'] = read;
    _kv?.putString(call, jsonEncode(j));
  }

  /// The notices of [call], newest first.
  List<XprsNotice> of(String call) => [
        for (final x in (_get(call)['l'] as List? ?? const []))
          if (XprsNotice.of(x) case final n?) n
      ];

  void add(String call, XprsNotice n) {
    final l = of(call);
    if (l.any((x) => x.id == n.id)) return;
    // One like of one person on one message, however often it was given.
    if (n.kind == XprsNoticeKind.like) {
      l.removeWhere((x) => x.kind == n.kind && x.from == n.from && x.target == n.target);
    }
    _put(call, list: [...l, n]);
  }

  /// What the archive already holds for [call], the first time they come: the
  /// newest likes, posts and public messages, a page each.
  Future<void> firstLook(String call) async {
    if (_kv == null || _get(call)['b'] == true) return;
    _put(call, read: true);
    final since = nowMs() - keep.inMilliseconds;
    for (final type in const ['reaction', 'status', 'message']) {
      final rows = XprsArchive.instance.query(types: [type], to: const [''], limit: 200);
      for (final r in rows.reversed) {
        final p = XprsPacket.parse('${r['wire'] ?? ''}');
        if (p == null || (xprsParseTs(p['ts']) ?? 0) < since || p.has('n') || p.has('edit')) continue;
        final words = p['m'] ?? '', at = p['r'] ?? '';
        if (!words.contains('@$call') && _base(_packet(at)?['f']) != call) continue;
        await _note(p, words, at);
      }
      await Future<void>(() {}); // the station goes on between the pages
    }
  }

  // ---- how far their archives were read ----

  /// When the mail of [call] at [archive] was last read whole, epoch ms.
  int? readAt(String call, String archive) => int.tryParse(_kv?.getString('read/$call/$archive') ?? '');
  void setReadAt(String call, String archive, int ms) => _kv?.putString('read/$call/$archive', '$ms');

  // ---- the places in the games ----

  /// Where they stood on each board at their last visit; null: never looked.
  Map<String, int>? places(String call) {
    final p = _get(call)['p'];
    return p is Map ? {for (final e in p.entries) if (e.value is int) '${e.key}': e.value as int} : null;
  }

  void setPlaces(String call, Map<String, int> now) => _put(call, places: now);

  // ---- what they have seen ----

  /// The lock of the person whose private key is [key].
  static Uint8List _lockOf(BigInt key) => Uint8List.fromList(
      crypto.Hmac(crypto.sha256, utf8.encode('xprs-notices-v1'))
          .convert(utf8.encode(key.toRadixString(16).padLeft(64, '0')))
          .bytes);

  /// What they have seen, oldest first; null: nothing was ever kept.
  List<String>? seen(String call, BigInt key) {
    final s = _kv?.getString('seen/$call');
    if (s == null) return null;
    try {
      final b = GcmBox.fromJson((jsonDecode(s) as Map).cast<String, dynamic>());
      return utf8.decode(KeyDerivation.decryptSync(b.ct, b.mac, _lockOf(key), b.iv))
          .split(' ')
          .where((id) => id.isNotEmpty)
          .toList();
    } catch (_) {
      return null;
    }
  }

  void setSeen(String call, BigInt key, Iterable<String> ids) {
    if (_kv == null) return;
    final l = ids.toList();
    final iv = ProfileCrypto.randomBytes(12);
    final e = KeyDerivation.encryptSync(
        Uint8List.fromList(utf8.encode((l.length > seenMost ? l.sublist(l.length - seenMost) : l).join(' '))),
        _lockOf(key),
        iv);
    _kv!.putString('seen/$call', jsonEncode(GcmBox(iv: iv, ct: e.ciphertext, mac: e.authTag).toJson()));
  }
}
