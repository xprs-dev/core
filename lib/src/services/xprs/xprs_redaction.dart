/*
 * Hidden text (XPRS.md 6.2.1): opening one, and airing one.
 *
 * A message may hide PARTS of itself -- `((secret))` becomes a run of █ bars
 * on the wire and the pieces travel encrypted in `xr:`. The reader taps a
 * barred bubble and this decides what to try, what it already knows, and what
 * to remember; the author marks a message and this builds the bars, the blob
 * and the packet.
 *
 * IT IS A CORE CAPABILITY, NOT A CHAT ONE. Any wapp reaches it through
 * `hal_xprs_unlock` / `hal_xprs_redact`, and the HTTP API could reach it too;
 * nothing here knows a wapp exists (docs/architecture.md §3). It used to live
 * inside `wapp_engine.dart` -- the wapp BRIDGE -- which put a key, a database
 * and a cipher in the layer whose one job is passing calls across the wasm
 * boundary.
 *
 * WHAT COSTS WHAT. 6.2.1 fixes the price of reading one at
 * PBKDF2-HMAC-SHA256, 100000 iterations, per message per passphrase tried,
 * and says why: "the derivation is the strength, and it costs everyone the
 * same per message ... ruin at scale for a harvester or a brute-forcer". That
 * price is not touched here, and must not be. What IS ours, and was being paid
 * needlessly:
 *
 *   - the whole remembered list, in order of popularity, on every tap. Up to
 *     201 derivations to open one message. Now: what last worked for that
 *     sender, then the default, then the rest.
 *   - the same message, again, every time it is tapped. Now: a message this
 *     reader has already opened is answered from the profile database.
 *   - a message nothing opens, re-swept on every tap. Now: the miss is
 *     remembered until the set of known passphrases changes.
 *
 * The tap itself is untouched. A reopened conversation still shows bars; only
 * the wait goes away, never the asking.
 */
import 'dart:async';
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show XprsCrypto;

import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import '../log_service.dart';
import '../mesh/mesh_service.dart';
import '../reticulum/rns_service.dart';
import 'xprs_archive.dart';
import 'xprs_body.dart';
import 'xprs_fetch.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_passphrases.dart';
import 'xprs_publisher.dart';
import 'xprs_send.dart';
import 'xprs_vocab.dart';
import 'package:meta/meta.dart';
import 'package:xprs_core/src/platform/off_thread.dart';

class XprsRedaction {
  XprsRedaction._();
  static final XprsRedaction instance = XprsRedaction._();

  /// Derivations actually paid, and the taps that cost none. Counters rather
  /// than a clock, so a test can assert the SHAPE of the work and a phone can
  /// report the truth (docs/performance.md §4: measured, not assumed).
  static int derivations = 0;
  static int cacheHits = 0;
  static int missSkips = 0;

  /// Messages no known passphrase opened, against the passphrase-store
  /// generation at the time. In memory: a restart may re-sweep once, which is
  /// cheap and self-correcting, and nothing is served from it -- it only
  /// SKIPS work that is known to be pointless.
  final Map<String, int> _missAt = {};

  @visibleForTesting
  void resetForTest() {
    _missAt.clear();
    derivations = 0;
    cacheHits = 0;
    missSkips = 0;
  }

  /// Open a redacted message by its §5 identifier and announce the result on
  /// `xprs.unlock` as `{id, ok, text}`.
  ///
  /// [pass] empty means "use what this station knows"; non-empty is a
  /// passphrase the reader just typed, and is tried alone.
  Future<void> open(String id, String pass) async {
    final sw = Stopwatch()..start();
    final before = derivations;
    final row = await _open(id, pass);
    sw.stop();
    // The one line that says whether a slow tap was the spec's price or ours.
    // Never the text: /api/log is served over the LAN (docs/performance.md
    // §8.10), and the whole point of this field is that the words are hidden.
    LogService.instance.add('xr: open $id ${row['ok'] == true ? 'ok' : 'no'} '
        'in ${sw.elapsedMilliseconds}ms, ${derivations - before} derivation(s)');
    WappEventBroker.instance.publish('core', 'xprs.unlock', jsonEncode(row));
  }

  Future<Map<String, dynamic>> _open(String id, String pass) async {
    // Already open: no derivation, no isolate, no wait. Only for the ordinary
    // tap -- a reader who typed a passphrase is answering a prompt and means
    // to try THAT one.
    if (pass.isEmpty) {
      final had = XprsPassphrases.instance.opened(id);
      if (had != null && had.isNotEmpty) {
        cacheHits++;
        return {'id': id, 'ok': true, 'text': had};
      }
    }

    final kept = _wireOf(id);
    // A sealed 1:1 is opened first: the bars are inside `x:`.
    final wire = kept == null || kept.isEmpty ? null : openedWire(kept);
    if (wire == null || wire.isEmpty) return {'id': id, 'ok': false};

    // Nothing we know opens it, and nothing has been learned since we last
    // found that out. Re-deriving the same list against the same message
    // cannot answer differently.
    final gen = XprsPassphrases.instance.generation;
    if (pass.isEmpty && _missAt[id] == gen) {
      missSkips++;
      return {'id': id, 'ok': false};
    }

    final passes = pass.isNotEmpty
        ? <String>[pass]
        : candidates(_senderOf(wire));
    final res = await offThread(
        xrUnlockCompute, <String, dynamic>{'wire': wire, 'passes': passes});
    if (res.isEmpty) {
      derivations += passes.length; // every candidate was paid for in full
      if (pass.isEmpty) _missAt[id] = gen;
      return {'id': id, 'ok': false};
    }

    final m = jsonDecode(res) as Map<String, dynamic>;
    final okPass = m['pass'] as String? ?? '';
    final text = (m['text'] ?? '').toString();
    derivations += passes.indexOf(okPass) + 1;
    _missAt.remove(id);

    // Remember only a passphrase the reader just typed that worked -- never
    // the default, and stored ones are already kept.
    if (pass.isNotEmpty && okPass != XprsCrypto.kXrDefaultPassphrase) {
      XprsPassphrases.instance.remember(okPass);
    }
    // Whoever sent it uses this passphrase: try it first for them next time.
    final peer = _senderOf(wire);
    if (peer.isNotEmpty && okPass != XprsCrypto.kXrDefaultPassphrase) {
      XprsPassphrases.instance.hint(peer, okPass);
    }
    XprsPassphrases.instance.cacheOpened(id, text, okPass);
    return {'id': id, 'ok': true, 'text': text};
  }

  /// The passphrases to try, in the order that pays for the fewest.
  ///
  /// 1. what last opened a message from this sender -- a passphrase is a
  ///    property of who you share it with;
  /// 2. the default, which 6.2.1 makes the common case and which is public
  ///    anyway, so trying it early costs nobody anything;
  /// 3. everything else, most-used first, as before.
  @visibleForTesting
  List<String> candidates(String peer) {
    final out = <String>[];
    final hint = peer.isEmpty ? null : XprsPassphrases.instance.hintFor(peer);
    if (hint != null && hint.isNotEmpty) out.add(hint);
    if (!out.contains(XprsCrypto.kXrDefaultPassphrase)) {
      out.add(XprsCrypto.kXrDefaultPassphrase);
    }
    for (final p in XprsPassphrases.instance.all()) {
      if (!out.contains(p)) out.add(p);
    }
    return out;
  }

  /// The wire of a redacted message: the archive, or -- for a post of our own
  /// that no bearer has carried yet -- the copy kept when it was composed.
  String? _wireOf(String id) {
    var wire = XprsArchive.instance.wireById(id);
    if (wire == null || wire.isEmpty) {
      // It may be admitted but not yet written (a message just heard): the
      // archive finds it among what waits, without writing anything here.
      wire = XprsArchive.instance.pendingWire(id);
    }
    if (wire == null || wire.isEmpty) {
      wire = XprsPassphrases.instance.redactionWire(id);
    }
    return wire;
  }

  static String _senderOf(String wire) =>
      (XprsPacket.parse(wire)?['f'] ?? '').trim().toUpperCase();

  // ── Airing one ────────────────────────────────────────────────────────

  /// Air [text] with its `((...))` spans hidden, and echo the author's own
  /// barred copy on `xprs.redacted` as `{convo, id, m, ok}`.
  ///
  /// [convo] is where it goes: `#LOCAL`, `#REGIONAL` and `#GLOBAL` are the
  /// undirected rooms (XPRS.md 9.11), anything else is a callsign or `#` + a
  /// group's X5 callsign. [pass] empty = the default.
  ///
  /// [parent] is the identifier of the message this one answers (7.4): it
  /// travels as `r:`, never as words in front of the bars.
  Future<void> hide(String convo, String text, String pass,
      {String parent = ''}) async {
    final passphrase = pass.isEmpty ? XprsCrypto.kXrDefaultPassphrase : pass;
    final res = await offThread(xrRedactCompute,
        <String, dynamic>{'text': text, 'passphrase': passphrase});
    if (res.isEmpty) return _failed(convo); // nothing was marked
    final m = jsonDecode(res) as Map<String, dynamic>;
    final barred = m['barred'] as String;
    final xr = m['xr'] as String;
    final self = MeshService.instance.tableCallsign.trim();
    if (self.isEmpty) return _failed(convo);

    final wire = redactedWire(
        self: self,
        convo: convo,
        ts: xprsNowTs(),
        xr: xr,
        barred: barred,
        parent: parent);
    var p = XprsPacket.parse(wire);
    if (p == null) return _failed(convo);

    // A 1:1 is sealed (9.2) like any 1:1: the barred words go inside `x:` to
    // the recipient's key, and `xr:` stays beside it in the envelope. Outsiders
    // see neither the words nor the bars; the recipient sees the bars and
    // taps them open. It used to go out with `m:` in the clear, so everything
    // not between (( )) was readable by anyone in range.
    final dest = _oneToOne(convo);
    var sealed = false;
    if (dest != null) {
      final s = sealedRedaction(p,
          recipientKeyHex: RnsService.instance.pubkeyForCallsign(dest) ?? '');
      if (s.refusal == XprsSealRefusal.noRecipientKey) {
        // Never a quiet downgrade (12.8): ask for the key and say so.
        unawaited(XprsPublisher.instance.askIdentity(dest));
        XprsFetch.instance.requestKey(dest, reason: 'cannot seal to them');
        return _failed(convo, reason: 'no_key');
      }
      if (s.packet != null) {
        p = s.packet!;
        sealed = true;
      } else if (s.refusal != XprsSealRefusal.foreignNetwork &&
          s.refusal != XprsSealRefusal.amateurBand) {
        // Too long once sealed, or no key of our own. (Another network and
        // the amateur band can never carry a sealed body: those stay plain,
        // as every 1:1 to them does.)
        return _failed(convo,
            reason: s.refusal == XprsSealRefusal.tooLong ? 'too_long' : '');
      }
    }
    if (!p.fits) return _failed(convo, reason: 'too_long');
    if (!XprsPublisher.instance.mayAir(p)) return _failed(convo);

    if (pass.isNotEmpty) XprsPassphrases.instance.remember(pass);
    final id = xprsIdentifier(p);
    // Keep our own barred wire so we can open our own bubble later. The core
    // airs a post over whatever bearer carries it (BLE, LoRa, LAN, Reticulum)
    // and archives its own send only once a bearer took it; nothing in range
    // means no archived copy yet, so keep this one, bearer-independent.
    XprsPassphrases.instance.rememberRedaction(id, p.encode());
    // We wrote it, so we know what it says: opening our own bubble should
    // never cost a derivation.
    XprsPassphrases.instance.cacheOpened(id, plainOf(text), passphrase);
    if (sealed) {
      // The 1:1 send: custody copy, re-airing until the receipt, ticks.
      unawaited(XprsSend.instance.airDirect([p], dest: dest!, id: id));
    } else {
      unawaited(XprsPublisher.instance.publishWire(p.encode()));
    }
    WappEventBroker.instance.publish('core', 'xprs.redacted',
        jsonEncode({
          'convo': convo,
          'id': id,
          'm': barred,
          if (parent.isNotEmpty) 'parent': parent,
          'ok': true,
          if (sealed) 'sealed': true,
        }));
  }

  /// The callsign a conversation id addresses one person by, or null: the
  /// rooms and the groups begin with `#`.
  static String? _oneToOne(String convo) {
    final c = convo.trim().toUpperCase();
    return c.isEmpty || c.startsWith('#') ? null : c;
  }

  /// [plain] (a redacted `t:message` with `d:`, `xr:` and the barred `m:`)
  /// with its `m:` sealed into `x:` for [recipientKeyHex], signed, in ONE
  /// packet: a hidden-text message is never split (the reader's unlock
  /// restores bars across one wire). `xr:` stays in the envelope: it is
  /// already ciphered with the passphrase, and 6.2.1 reads it beside the
  /// body whichever form the body takes.
  @visibleForTesting
  static ({XprsPacket? packet, XprsSealRefusal? refusal}) sealedRedaction(
      XprsPacket plain,
      {required String recipientKeyHex,
      BigInt? signingKey}) {
    final built = xprsBuildDirect(
        head: plain.without(const {'m', 'sig'}),
        text: plain['m'] ?? '',
        private: true,
        recipientKeyHex: recipientKeyHex,
        signingKey: signingKey);
    if (!built.ok) return (packet: null, refusal: built.refusal);
    if (built.packets.length != 1) {
      return (packet: null, refusal: XprsSealRefusal.tooLong);
    }
    return (packet: built.packets.first, refusal: null);
  }

  /// [wire] with a sealed body opened back into `m:`, so the bars can be
  /// restored across it; [wire] itself when its body is not sealed, null
  /// when it is and does not open. Both ends hold the key: the reader opens
  /// it against the author ([f:]), the author against the reader ([d:]).
  @visibleForTesting
  static String? openedWire(String wire,
      {BigInt? ownKey, String? Function(String call)? keyOf}) {
    final p = XprsPacket.parse(wire);
    if (p == null || !p.has('x')) return wire;
    final key = keyOf ?? RnsService.instance.pubkeyForCallsign;
    for (final who in [p['f'], p['d']]) {
      final k = key((who ?? '').trim().toUpperCase());
      if (k == null || k.isEmpty) continue;
      final body = xprsReadBody(p, ownKey: ownKey, senderKeyHex: k);
      final clear = body.clear;
      if (clear != null && XprsCrypto.hasBars(clear)) {
        return p.without(const {'x', 'sig'}).with_('m', clear).encode();
      }
    }
    return null;
  }

  /// Tell the wapp its redaction did not go out. Every refusal here used to
  /// end in a bare `return`: no packet, no bubble, and nothing said -- which
  /// looks exactly like a feature that does not work.
  /// [reason] when the wapp can say something better than "could not send":
  /// `no_key` (the recipient's key is not known yet, and has been asked
  /// for), `too_long` (it does not fit in one packet).
  void _failed(String convo, {String reason = ''}) =>
      WappEventBroker.instance.publish(
          'core',
          'xprs.redacted',
          jsonEncode({
            'convo': convo,
            'ok': false,
            if (reason.isNotEmpty) 'reason': reason,
          }));

  /// The authored text with its `((` `))` marks taken out -- what the author
  /// typed, and what `restore` would hand back to anyone with the passphrase.
  ///
  /// It walks the marks exactly as [XprsCrypto.redact] does (first `))` after
  /// each `((`, an unclosed `((` left verbatim) rather than deleting every
  /// bracket, so the author's own bubble cannot disagree with what the
  /// recipients read.
  @visibleForTesting
  static String plainOf(String authored) {
    final out = StringBuffer();
    var i = 0;
    while (i < authored.length) {
      final open = authored.indexOf('((', i);
      if (open < 0) {
        out.write(authored.substring(i));
        break;
      }
      final close = authored.indexOf('))', open + 2);
      if (close < 0) {
        out.write(authored.substring(i));
        break;
      }
      out.write(authored.substring(i, open));
      out.write(authored.substring(open + 2, close));
      i = close + 2;
    }
    return out.toString();
  }

  /// The wire a redacted post travels as.
  ///
  /// `#LOCAL`, `#REGIONAL` and `#GLOBAL` are the undirected rooms: each becomes
  /// a broadcast with no `d:` and its scope (XPRS.md 9.11; global is the
  /// absent field), not an addressed packet. Anything else is a
  /// station's callsign, or `#` + a group's X5 callsign. `xr:` precedes
  /// `m:`, which only `sig:` and `via:` follow, as in the §6.2.1 worked packet.
  @visibleForTesting
  static String redactedWire({
    required String self,
    required String convo,
    required String ts,
    required String xr,
    required String barred,
    String parent = '',
  }) {
    final room = convo.trim();
    final up = room.toUpperCase();
    final undirected = up == '#LOCAL' || up == '#REGIONAL' || up == '#GLOBAL';
    return XprsPacket.of({
      't': 'message',
      'f': self,
      'd': undirected ? null : (room.startsWith('#') ? room.substring(1) : room),
      'ts': ts,
      'scope': up == '#LOCAL'
          ? 'local'
          : up == '#REGIONAL'
              ? 'regional'
              : null,
      'r': RegExp(r'^[0-9a-f]{6}$').hasMatch(parent) ? parent : null,
      'xr': xr,
    }).with_('m', barred).encode();
  }
}

// ── §6.2.1 crypto, run off the UI isolate via compute ───────────────────────
//
// Top-level so `compute` can spawn them. Pure functions over primitives: no
// database, no service state — the caller does the archive read and the
// passphrase store, these only derive keys and cipher, which is the part that
// may exceed a few milliseconds (architecture §2).

/// Try each passphrase against a redacted packet's whole wire; on the first that
/// opens it (the `->` sentinel), return the restored MESSAGE body as
/// `{"text":..,"pass":..}` JSON. Empty string = none opened it.
@visibleForTesting
String xrUnlockCompute(Map<String, dynamic> args) {
  final wire = args['wire'] as String;
  final passes = (args['passes'] as List).cast<String>();
  final p = XprsPacket.parse(wire);
  final xr = p?['xr'] ?? '';
  if (xr.isEmpty) return '';
  for (final pass in passes) {
    final restoredWire = XprsCrypto.restore(wire, xr, pass);
    if (restoredWire == null) continue;
    final rp = XprsPacket.parse(restoredWire);
    return jsonEncode({'text': rp?['m'] ?? '', 'pass': pass});
  }
  return '';
}

/// Redact the ((...)) spans in [text] with [passphrase]; return
/// `{"barred":..,"xr":..}` JSON, or empty string when nothing was marked.
@visibleForTesting
String xrRedactCompute(Map<String, dynamic> args) {
  final text = args['text'] as String;
  final passphrase = args['passphrase'] as String;
  final red = XprsCrypto.redact(text, passphrase: passphrase);
  if (red == null) return '';
  return jsonEncode({'barred': red.$1, 'xr': red.$2});
}
