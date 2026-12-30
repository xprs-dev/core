/*
 * xprs_send — the one way anything leaves this station.
 *
 * A wapp does not transmit. It says what it wants said and to whom, and the
 * core composes the packet, seals it if it can, signs it, splits it (§6.6),
 * chooses the bearers (§12.0), parks a custody copy and reports back. Every
 * decision in that list is a transport decision, and none of them belongs to
 * somebody else's code.
 *
 * Two verbs, because there are two acts. [XprsSend.message] says something TO
 * SOMEBODY: it can be sealed, it is carried when they are away, and a receipt
 * comes back. [XprsSend.broadcast] says something TO WHOEVER IS IN REACH: it
 * has no recipient, so it cannot be sealed, is not carried and is never
 * receipted. Folding the second into the first by allowing an empty `to:`
 * would put four `if (dest.isEmpty)` branches inside a method whose whole
 * contract — the key lookup, the §18.1 ask, the custody park, the outbox row —
 * is about one named station.
 *
 * ── What this replaces ───────────────────────────────────────────────────
 *
 * `hal_ble_advertise`, which handed the core arbitrary bytes and made it SNIFF
 * them to pick a subtype byte for the wire — the exact guess `enqueueAdvert`
 * had a required `subtype:` parameter to prevent, reintroduced one call later.
 *
 * `hal_lxmf_send2`, which named one Reticulum destination: a wapp choosing a
 * transport, and choosing the one transport that cannot reach a station over
 * the radio in the same room.
 *
 * And a wapp's own idea of what to do when sealing is impossible. §12.8 is not
 * a preference: plaintext is disclosure, and the two forms are released under
 * different rules, so a request to seal that cannot be met is REFUSED and said
 * out loud. It is never quietly downgraded.
 */
import '../bridges/xprs_router.dart';
import 'xprs_origin.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';


import '../../profile/profile_service.dart';
import '../log_service.dart';
import '../mesh/mesh_custody.dart';
import '../reticulum/rns_service.dart';
import 'xprs_self.dart';
import 'xprs_airtime.dart';
import 'xprs_archive.dart';
import 'xprs_body.dart';
import '../bridges/email/xprs_email_bridge.dart';
import 'xprs_file_lift.dart';
import 'xprs_id.dart';
import 'xprs_key_wait.dart';
import 'xprs_outbox.dart';
import 'xprs_ingest.dart';
import 'xprs_lxmf_bridge.dart';
import 'xprs_packet.dart';
import 'xprs_group_index.dart';
import 'xprs_group_read.dart';
import 'xprs_groups.dart';
import 'xprs_presence.dart';
import 'xprs_fetch.dart';
import 'xprs_publisher.dart';
import 'package:meta/meta.dart';

/// What became of a send, answered before the bearers have finished with it.
///
/// A caller needs two things immediately: whether the words are sealed, so it
/// can label the bubble with what actually happened rather than what was asked
/// for; and the §5 identifier, so the bubble and the core's outbox are keyed on
/// the same value and a receipt can find it.
class XprsSendOutcome {
  const XprsSendOutcome({
    required this.form,
    required this.id,
    required this.parts,
    this.refusal,
    this.foreign = false,
  });

  /// 'x' sealed, 'm' plain, 'h' held until the recipient's key arrives
  /// (XprsKeyWait; [id] is then the held id), '' nothing was sent.
  final String form;

  /// §5 identifier of the packet (of the REASSEMBLED packet when split, which
  /// is what the receiver derives and what a receipt names).
  final String id;

  final int parts;

  /// Why nothing was sent, when [form] is empty.
  final XprsSealRefusal? refusal;

  /// The recipient is a node of another network (XPRS.md 3.2): the words
  /// leave XPRS through a gateway, onto a channel anybody can read.
  final bool foreign;

  bool get ok => form.isNotEmpty;

  /// The integer a wasm caller reads: 1 sealed, 2 plain, 3 plain to a node
  /// of another network through a gateway, 4 held in the outbox until the
  /// recipient's key arrives (sealed then), -1 asked to seal and could not
  /// yet (no key heard), -3 asked to seal a message to another network,
  /// which can never be sealed, 0 malformed or refused for another reason.
  int get code {
    if (form == 'x') return 1;
    if (form == 'm') return foreign ? 3 : 2;
    if (form == 'h') return 4;
    return switch (refusal) {
      XprsSealRefusal.noRecipientKey => -1,
      XprsSealRefusal.foreignNetwork => -3,
      XprsSealRefusal.notMember => -2,
      XprsSealRefusal.needsLicence => -4,
      _ => 0,
    };
  }

  static const XprsSendOutcome malformed =
      XprsSendOutcome(form: '', id: '', parts: 0);
}

/// Somebody other than the owner of this device who says something here: a
/// person logged in from a terminal (app/docs/plan-ssh.md). What they say is
/// composed exactly as the owner's is, under their name and signed with their
/// key, and handed to [air] instead of to the publisher: the owner's outbox,
/// held messages, bridges and shared files are not theirs.
class XprsAuthor {
  const XprsAuthor(
      {required this.call, required this.key, required this.air, this.mail});

  /// Words to an e-mail address, as their mail (XprsEmailSender.sendAs): false
  /// when it cannot go. Null: this author writes no mail.
  final bool Function(String to, String text, String replyTo, String id)? mail;
  final String call;
  final BigInt key;
  final void Function(List<String> wires) air;
}

class XprsSend {
  XprsSend._();
  static final XprsSend instance = XprsSend._();

  static int sent = 0;
  static int refused = 0;

  /// A message this station just sent references a file it holds. The core
  /// decides what to do about the BYTES: hand a small one to the recipient on
  /// the packet lane so it arrives with the words, offer a large one on the
  /// bulk lane only where a link exists, and advertise it either way. Injected
  /// (mesh_service) because the lane and the store are the core's, not this
  /// composer's — this file only knows a reference went out and to whom.
  /// [dest] is empty for a broadcast. [original] is the full-resolution file
  /// a carried preview stands for (§7.7.7) — the one the far station will ask
  /// for when somebody taps the picture, so it needs advertising even though
  /// it is not what went out with the words.
  static void Function(String fileValue, String dest, {String? original})?
      onFileShared;

  /// Messages that got their first-minute re-airings on BLE (see [_repeat]).
  static int repeated = 0;

  /// THE FIRST MINUTE ON BLE: the same wire goes out three times.
  ///
  /// A `t:message` used to be handed to the BLE5 bearer exactly once. The
  /// native rotation then re-airs the registered bytes for one slice of a
  /// five-second window per minute, shared with every other frame this
  /// station has on the air, and docs/ble5.md section 1 is blunt about what
  /// one airing is worth: "a frame transmitted once may not be observed at
  /// all". Measured on the bench (2026-09-04): a 1:1 to the phone next to us
  /// missed its first airing, and the next thing that re-aired it was the
  /// custody ladder, minutes later. A Local post has no ladder at all -- one
  /// airing, or nothing.
  ///
  /// So a message is re-published at +20 s and +40 s, THE IDENTICAL WIRE in
  /// the SAME slot: section 9.3's rule for anything that must arrive
  /// ("re-airs until it is answered ... the same wire, so `ts:` and the
  /// section 5 identifier are unchanged"), and section 31.1's ("a retry is
  /// not a new packet"). Re-registering a slot refreshes the rotation entry
  /// rather than adding one, and the bearer airs the just-registered frame
  /// immediately (Ble5.kt, R4) -- which is the airing this buys. Everything
  /// after the first minute is exactly what it was: the custody park, the
  /// release ladder, the session lane.
  ///
  /// The gaps between airings: 20 s, then 20 s -- at +20 s and +40 s.
  /// Overridable so a test can run the minute in no time.
  static List<Duration> repeatAfter = const [
    Duration(seconds: 20),
    Duration(seconds: 20),
  ];

  /// How [_repeat] waits. A test replaces it to advance a fake clock.
  static Future<void> Function(Duration) wait = (d) => Future.delayed(d);

  /// The spacing the ledger enforces between the three airings: one rung,
  /// shorter than the schedule above so the schedule is what decides, and the
  /// ledger is what remembers (section 31.1 -- one count per packet, however
  /// many mechanisms air it).
  static const List<int> _messageLadderS = [15, 15];

  /// Send [text] to [to] as a `t:message`.
  ///
  /// [private] asks for §9.2's sealed body. It is a request, not a mode: when
  /// the recipient's key has not been heard the send is refused, the key is
  /// asked for (§18.1), and the caller is told — because a sealed message that
  /// silently went out in the clear is the failure nobody notices.
  ///
  /// Returns as soon as the packet exists. Airing it is the publisher's, and
  /// happens after this returns.
  ///
  /// [editOf] makes it a correction (XPRS.md 7.8.1): the §5 identifier of the
  /// ORIGINAL, never of an earlier edit. Everything else is the same send: the
  /// edit is sealed the way the original was, split like any message, carried
  /// and receipted as a packet of its own.
  ///
  /// [holdForKey] turns the no-key refusal into a wait: the words are kept in
  /// the outbox ([XprsKeyWait]), the key is looked for, and the message leaves
  /// sealed when it lands. The answer is then form `h` with a held id. Never
  /// for a correction: an edit names an original that went out, and the
  /// person is better told than left with a correction that may never go.
  ///
  /// [replyTo] is the §5 identifier this message answers (7.4). It goes in
  /// `r:`, in the envelope: sealing replaces `m:` and nothing else (6.2), so
  /// a sealed reply says which message it answers as a plain one does.
  XprsSendOutcome message(String to, String text,
      {required bool private,
      String editOf = '',
      String replyTo = '',
      bool holdForKey = false,
      bool joinRequest = false,
      String tag = ''}) {
    final dest = xprsDestOf(to);
    // Not simply the active callsign: a conversation keeps the callsign it
    // began under (XprsSelf), so somebody who wrote to EA/CT1ABC is answered
    // as EA/CT1ABC after the operator has made CT1ABC active again.
    final self = _selfFor(dest);
    final original = editOf.trim().toLowerCase();
    // An answer to an e-mail names the mail it answers, by the name mail has
    // for it (`Message-ID`), which goes into the mail and never on the air.
    final mail = xprsIsEmailDest(dest);
    final parent = mail ? '' : replyTo.trim().toLowerCase();
    if (self.isEmpty ||
        dest.isEmpty ||
        text.isEmpty ||
        !tagOk(tag) ||
        (original.isNotEmpty && !_isId(original)) ||
        (parent.isNotEmpty && !_isId(parent))) {
      refused++;
      return XprsSendOutcome.malformed;
    }

    var head = _packet({
      't': 'message', 'f': self, 'd': dest, 'ts': _now(),
      'edit': original, 'r': parent, 'tag': tag,
    });
    if (head == null) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    if (_as == null) {
      XprsSelf.instance.noteOutbound(dest, self);
    } else if (mail && _as!.mail != null) {
      final id = xprsIdentifier(head.with_('m', text));
      if (original.isNotEmpty || !_as!.mail!(dest, text, replyTo.trim(), id)) {
        refused++;
        return const XprsSendOutcome(
            form: '', id: '', parts: 0, refusal: XprsSealRefusal.noRecipientKey);
      }
      sent++;
      return XprsSendOutcome(form: 'x', id: id, parts: 1);
    } else if (xprsKindOf(dest) == XprsKind.foreign) {
      // Another network is reached over the owner's own account there.
      refused++;
      return const XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: XprsSealRefusal.foreignNetwork);
    }

    // An e-mail address (XPRS.md 3.2, 9.11.5; docs/plan-email.md "Send"):
    // the words become a mail this device keeps as files, and the gateway
    // in `relay:` is told to fetch it (XprsEmailSender). The identifier
    // stands for the words; the packet that leaves is built from the mail.
    if (xprsIsEmailDest(dest)) {
      final email = XprsEmailBridge.instance;
      final out = foreignSend['email'];
      final whole = head.with_('relay', email.gateway).with_('m', text);
      final id = xprsIdentifier(whole);
      if (!email.maySendTo(dest) ||
          out == null ||
          original.isNotEmpty ||
          !out(dest, text, replyTo.trim(), id)) {
        refused++;
        LogService.instance.add('XPRS send to an e-mail address refused: '
            '${!email.enabled || !email.send ? 'sending is off' : !email.maySend ? 'no gateway key' : 'the gateway does not send out'}');
        return const XprsSendOutcome(
            form: '', id: '', parts: 0, refusal: XprsSealRefusal.noRecipientKey);
      }
      sent++;
      return XprsSendOutcome(form: 'x', id: id, parts: 1);
    }

    // A shared file's reference goes in the envelope, not in the sentence
    // (§7.7). It has to happen HERE, before the body is built: a sealed 1:1
    // hides `m:` inside `x:`, and a reference nobody can read is a reference
    // nobody can fetch. §11.2 already says the hash is public and only the
    // bytes are gated.
    final lift = xprsLiftFile(text);
    head = xprsLiftOntoHead(head, lift);
    final body = lift.text;

    // A closed group (26): its words are sealed to the group's READING key
    // (xprs_group_read), never in the clear and never to the group's own key,
    // which is its authority. Posted like any group post, to the group's
    // address, with no receipt to wait for.
    final group = dest.startsWith('X5');
    if (group) {
      // 10.3: somebody outside the group asks to join with an ordinary
      // message to it -- in the clear, past the membership door, and shown
      // only to the group's admin and moderators.
      if (joinRequest) {
        // Refused only when the group's record is HERE and lists us: a
        // record that has not arrived yet fails open for posting (10.7), and
        // read that way it refused every request to a group whose acts this
        // device had never fetched (Join test B, 2026-12-14).
        if (XprsGroups.instance.rosterOf(dest).verified &&
            _mayAir(head)) {
          refused++;
          return XprsSendOutcome.malformed; // already a member
        }
        final built = xprsBuildWithFile(
            head: head, lift: lift, text: body, private: false,
            signingKey: _as?.key);
        if (!built.ok) {
          refused++;
          return XprsSendOutcome(
              form: '', id: '', parts: 0, refusal: built.refusal);
        }
        if (_saidAs(built) case final said?) return said;
        final id = xprsIdentifier(built.rejoined ?? built.packets.first);
        for (final part in built.packets) {
          unawaited(XprsPublisher.instance
              .publishWire(part.encode(), joinRequest: true));
        }
        sent++;
        return XprsSendOutcome(form: 'm', id: id, parts: built.packets.length);
      }
      if (!_mayAir(head)) {
        refused++;
        return const XprsSendOutcome(
            form: '', id: '', parts: 0, refusal: XprsSealRefusal.notMember);
      }
      // Public (10.7.1): its words travel in the clear, readable by anyone.
      final public = XprsGroupRead.instance.isPublic(dest);
      final read = public ? null : XprsGroupRead.instance.currentPubHex(dest);
      final gb = body.isEmpty || public
          ? null
          : xprsBuildWithFile(
              head: head,
              lift: lift,
              text: body,
              private: true,
              recipientKeyHex: read ?? '',
              signingKey: _as?.key,
            );
      if (gb != null && !gb.ok) {
        refused++;
        if (gb.refusal == XprsSealRefusal.noRecipientKey &&
            holdForKey &&
            _as == null &&
            original.isEmpty) {
          refused--;
          final held = XprsKeyWait.instance.hold(dest, text, replyTo: parent, tag: tag);
          return XprsSendOutcome(form: 'h', id: held, parts: 0);
        }
        return XprsSendOutcome(form: '', id: '', parts: 0, refusal: gb.refusal);
      }
      final built = gb ??
          xprsBuildWithFile(
              head: head, lift: lift, text: body, private: false,
              signingKey: _as?.key);
      if (!built.ok) {
        refused++;
        return XprsSendOutcome(form: '', id: '', parts: 0, refusal: built.refusal);
      }
      if (_saidAs(built) case final said?) return said;
      final id = xprsIdentifier(built.rejoined ?? built.packets.first);
      for (final part in built.packets) {
        unawaited(XprsPublisher.instance.publishWire(part.encode()));
      }
      if (lift.hasPreview) airFileCompanion(self, dest, id, lift);
      if (lift.found) {
        onFileShared?.call(lift.file!, dest, original: lift.original);
      }
      sent++;
      return XprsSendOutcome(
        form: built.privacy == XprsPrivacy.sealed ? 'x' : 'm',
        id: id,
        parts: built.packets.length,
      );
    }

    // A chat of the person's own Telegram account (bridges/telegram): the
    // words leave over that account's connection and never go on the air.
    // Our copy is filed as ours like any other.
    final network = xprsNetworkOf(dest);
    final carry = network == null ? null : foreignSend[network];
    if (carry != null && original.isEmpty) {
      final fb = xprsBuildWithFile(
          head: head, lift: lift, text: body, private: false);
      if (!fb.ok) {
        refused++;
        return XprsSendOutcome(form: '', id: '', parts: 0, refusal: fb.refusal);
      }
      final whole = fb.rejoined ?? fb.packets.first;
      final id = xprsIdentifier(whole);
      if (!carry(dest, text, parent, id)) {
        refused++;
        return XprsSendOutcome.malformed;
      }
      XprsIngest.own(whole.encode(), bearer: network!);
      XprsOutbox.instance.noteSent(id, dest);
      sent++;
      return XprsSendOutcome(form: 'm', id: id, parts: 1);
    }

    // A person on LXMF (app/docs/lxmf.md 4): the words leave as an LXMF
    // message to their full address, which LXMF encrypts end to end, and
    // never go on the air. Our copy is filed as ours like any other.
    if (XprsLxmfBridge.isLx(dest)) {
      final lb = xprsBuildWithFile(
          head: head, lift: lift, text: body, private: false);
      if (!lb.ok) {
        refused++;
        return XprsSendOutcome(form: '', id: '', parts: 0, refusal: lb.refusal);
      }
      final whole = lb.rejoined ?? lb.packets.first;
      final id = xprsIdentifier(whole);
      XprsIngest.own(whole.encode(), bearer: 'lxmf');
      XprsOutbox.instance.noteSent(id, dest);
      unawaited(XprsLxmfBridge.instance.sendPacket(dest, whole, id));
      sent++;
      return XprsSendOutcome(form: 'x', id: id, parts: 1, foreign: true);
    }

    final built = xprsBuildWithFile(
      head: head,
      lift: lift,
      // Nothing left to seal once the words are gone: a file with no caption
      // is a plain packet whose one statement is its `file:` field.
      text: body,
      private: private && body.isNotEmpty,
      // The key the recipient published in their own `t:identity` (§9.3),
      // learned from the air and re-announced every half hour (§18.1).
      recipientKeyHex: private
          ? (RnsService.instance.pubkeyForCallsign(dest) ?? '')
          : null,
      signingKey: _as?.key,
    );

    if (!built.ok) {
      refused++;
      if (built.refusal == XprsSealRefusal.noRecipientKey) {
        if (holdForKey && _as == null && original.isEmpty) {
          // Not a refusal after all: it waits, and the wait looks for the key
          // (the station's own q:identity and the archivers, XprsKeyWait).
          refused--;
          final held = XprsKeyWait.instance.hold(dest, text, replyTo: parent, tag: tag);
          return XprsSendOutcome(form: 'h', id: held, parts: 0);
        }
        // Section 8 / 29.1: ask for the key rather than wait for the next
        // announcement.
        unawaited(XprsPublisher.instance.askIdentity(dest));
        XprsFetch.instance.requestKey(dest, reason: 'cannot seal to them');
      }
      LogService.instance
          .add('XPRS send to $dest refused: ${built.refusal?.name}');
      return XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: built.refusal);
    }

    if (_saidAs(built) case final said?) return said;

    // The identifier of the whole message. When the body was split, that is
    // the packet the parts reassemble into — the value the RECEIVER derives,
    // and the one a receipt names in `r:`.
    final id = xprsIdentifier(built.rejoined ?? built.packets.first);

    unawaited(airDirect(built.packets, dest: dest, id: id));
    if (lift.hasPreview) airFileCompanion(self, dest, id, lift);
    if (lift.found) {
      onFileShared?.call(lift.file!, dest, original: lift.original);
    }
    sent++;
    return XprsSendOutcome(
      form: built.privacy == XprsPrivacy.sealed ? 'x' : 'm',
      id: id,
      parts: built.packets.length,
      foreign: xprsKindOf(dest) == XprsKind.foreign,
    );
  }

  /// Withdraw a message this station sent to [to] (XPRS.md 7.8.2):
  /// `r:<id> remove:message`, a packet of its own with no body, so nothing in it is
  /// sealed and nothing in it is readable beyond who and which.
  ///
  /// It travels as the original did, to the same `d:`, carried and receipted
  /// like mail, and a carrier holding the original discards its copy on hearing
  /// it. The words in it are nobody's to give back afterwards, which is the
  /// wapp's side of the promise: it destroys its own copy.
  XprsSendOutcome withdraw(String to, String id) {
    // A message still waiting for its key never left: taking it back is
    // dropping it from the outbox, and there is nothing to say on the air.
    if (_as == null && XprsKeyWait.instance.release(id)) {
      return XprsSendOutcome(form: 'm', id: id.trim().toLowerCase(), parts: 0);
    }
    final dest = xprsDestOf(to);
    // The same name the conversation uses, or a withdrawal would come from a
    // different callsign than the message it withdraws (XPRS.md 7.8).
    final self = _selfFor(dest);
    final target = id.trim().toLowerCase();
    if (self.isEmpty || dest.isEmpty || !_isId(target)) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    final head = _packet({
      't': 'message', 'f': self, 'd': dest, 'ts': _now(),
      'r': target, 'remove': 'message',
    });
    if (head == null) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    final built = xprsBuildDirect(
        head: head, text: '', private: false, signingKey: _as?.key);
    if (!built.ok) {
      refused++;
      return XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: built.refusal);
    }
    if (_saidAs(built) case final said?) return said;
    final wid = xprsIdentifier(built.packets.first);
    if (XprsLxmfBridge.isLx(dest)) return _toLxmf(dest, built, wid);
    unawaited(airDirect(built.packets, dest: dest, id: wid));
    sent++;
    return XprsSendOutcome(form: 'm', id: wid, parts: 1);
  }

  /// Who is speaking, while [post] composes (it is synchronous): null is the
  /// owner of this device.
  XprsAuthor? _as;

  String _selfFor(String dest) =>
      _as?.call ??
      (dest.isNotEmpty
          ? XprsSelf.instance.forPeer(dest)
          : (ProfileService.instance.activeProfile?.wireCallsign ?? '')
              .trim()
              .toUpperCase());

  bool _mayAir(XprsPacket head) {
    final who = _as;
    if (who == null) return XprsPublisher.instance.mayAir(head);
    final g = (head['d'] ?? '').trim().toUpperCase();
    return !g.startsWith('X5') ||
        XprsGroups.instance.mayPostNow(g, who.call,
            haveKey: XprsGroups.instance.keyResolver?.call(g) != null);
  }

  /// [built] said by [_as]: their door takes it, and nothing of the owner's.
  XprsSendOutcome? _saidAs(XprsBodyResult built) {
    final who = _as;
    if (who == null) return null;
    who.air([for (final p in built.packets) p.encode()]);
    sent++;
    return XprsSendOutcome(
        form: built.privacy == XprsPrivacy.sealed ? 'x' : 'm',
        id: xprsIdentifier(built.rejoined ?? built.packets.first),
        parts: built.packets.length);
  }

  /// A §5 identifier: six lowercase hex characters.
  /// The wire a repost re-airs, by its §5 id. Injectable for tests.
  static String? Function(String id) repostWireOf = XprsArchive.instance.wireById;

  static bool _isId(String s) => RegExp(r'^[0-9a-f]{6}$').hasMatch(s);

  /// [XprsPacket.of], or null where a value cannot be a field (a space in
  /// it): the caller refuses the send as malformed rather than throw.
  static XprsPacket? _packet(Map<String, String?> json) {
    try {
      return XprsPacket.of(json);
    } on ArgumentError {
      return null;
    }
  }

  /// Say [text] to everybody in reach, as an undirected `t:message`.
  ///
  /// The undirected half of [message]. [scope] is §13.11's reach — `local` for
  /// the bearers in range now (§13.11.1), `global` for everywhere, or ISO
  /// 3166-1 alpha-2 codes. [replyTo] is the §5 identifier this post answers
  /// (§6.4), empty for none.
  ///
  /// THERE IS NO `private`. §9.2 seals to ONE public key and a broadcast has no
  /// recipient, so this door does not offer a promise it could never keep —
  /// which is different from [message], where the request is meaningful and a
  /// refusal is the answer. [XprsSendOutcome.form] is `m` on success, always.
  ///
  /// No custody copy and no outbox row; see [airBroadcast] for why.
  /// What this person said to everybody, for whoever takes words further (the
  /// radios here). Told of the message whole, as it was composed.
  static void Function(XprsPacket p)? onBroadcast;

  /// Has this person a callsign an authority issued?
  static bool Function() licensed = () {
    final p = ProfileService.instance.activeProfile;
    return p != null && p.heldLicences.isNotEmpty;
  };

  /// Would an answer to [parent] go where only licensed people may speak? What
  /// the packet says of its origin, and what that network says of itself.
  static bool _needsLicence(String parent) {
    if (!_isId(parent) || licensed()) return false;
    XprsPacket? p;
    for (final q in XprsArchive.instance.unwritten) {
      if (q.type == 'message' && xprsIdentifier(q) == parent) p = q;
    }
    p ??= XprsPacket.parse(
        '${XprsArchive.instance.query(id: parent, limit: 1).firstOrNull?['wire'] ?? ''}');
    if (p == null) return false;
    return XprsRouter.instance[XprsOrigin.of(p).network]?.rules.licensed ?? false;
  }

  XprsSendOutcome broadcast(String text,
      {String scope = 'local', String replyTo = '', String tag = ''}) {
    if (_as == null && _needsLicence(replyTo.trim().toLowerCase())) {
      refused++;
      return const XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: XprsSealRefusal.needsLicence);
    }

    final self = _selfFor('');
    if (self.isEmpty || text.trim().isEmpty || !tagOk(tag)) {
      refused++;
      return XprsSendOutcome.malformed;
    }

    final reach = scope.trim().toLowerCase();
    if (!scopeOk(reach)) {
      // A word nobody defined must not reach the wire: `xprsScope` would read
      // it as a country list and the publisher would gate every bearer on it,
      // so a typo would become silence rather than an error.
      refused++;
      return XprsSendOutcome.malformed;
    }

    // The same lift as a 1:1 (§7.7): the reference is a field, the caption is
    // words. A broadcast is never sealed, so this is only about the wire form.
    final lift = xprsLiftFile(text);
    // 9.11: global IS the absent field. Writing `scope:global` would be
    // twelve bytes saying the default on a bearer that charges by the byte.
    // Country codes go on the wire in uppercase: a lowercase word is one a
    // receiver does not know, and 9.11 has it stop relaying the packet.
    final word = reach.isEmpty || reach == 'global'
        ? null
        : (reach == 'local' || reach == 'regional' ? reach : reach.toUpperCase());
    final h = _packet({
      't': 'message',
      'f': self,
      'ts': _now(),
      'file': lift.found ? lift.file : null,
      'size': lift.found ? lift.size?.toString() : null,
      'scope': word,
      'r': replyTo.trim().toLowerCase(),
      'tag': tag,
    });
    if (h == null) {
      refused++;
      return XprsSendOutcome.malformed;
    }

    // The same plain path a 1:1 gets — §9.1 signing, §6.6 splitting at spaces
    // with the signature over the reassembled packet (§9.1.1) — minus the seal
    // it cannot have.
    final built = xprsBuildDirect(
        head: h, text: lift.text, private: false, signingKey: _as?.key);
    if (!built.ok) {
      refused++;
      LogService.instance
          .add('XPRS broadcast refused: ${built.refusal?.name}');
      return XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: built.refusal);
    }

    if (_saidAs(built) case final said?) return said;

    final id = xprsIdentifier(built.rejoined ?? built.packets.first);
    unawaited(airBroadcast(built.packets, id: id));
    onBroadcast?.call(built.rejoined ?? built.packets.first);
    if (lift.hasPreview) airFileCompanion(self, '', id, lift);
    if (lift.found) {
      onFileShared?.call(lift.file!, '', original: lift.original);
    }
    sent++;
    return XprsSendOutcome(form: 'm', id: id, parts: built.packets.length);
  }

  /// THE ONE DOOR a wapp says anything through (hal_xprs_post).
  ///
  /// A wapp names WHERE and WHAT, never the packet: [to] is a person's
  /// callsign, a closed group's X5 callsign or an open group's name; with no
  /// [to] it is said to everybody in reach under [scope] (9.11). [text] is
  /// the words, [replyTo] the §5 identifier they answer (7.4, `r:`).
  /// [react] `like` or `unlike` makes it a reaction (7.5) on [replyTo]
  /// instead; [editOf] a correction of one's own message (7.8.1); [withdraw]
  /// takes one's own message back (7.8.2). [private], [holdForKey] and
  /// [joinRequest] are [message]'s.
  ///
  /// Every room kind goes through here, so a like, a reply, a correction or a
  /// withdrawal is composed ONE way whatever the room: the chat wapp once had
  /// a copy per room kind, and the room kind that had none (an open group)
  /// aired its likes as the words `+like:<id>`, shown as a message by every
  /// other reader.
  /// Networks whose chats this device writes to over its own account
  /// (bridges/telegram), by the name [xprsNetworkOf] gives: hand over
  /// [text] for [to] (with the §5 [id] it has, and the [replyTo] it
  /// answers); false when it cannot go. Set by the bridge when it starts.
  static final Map<String,
          bool Function(String to, String text, String replyTo, String id)>
      foreignSend = {};

  /// Told of each like this person gives or takes back ([undo]) on message
  /// [parent] of [to], so a bridge shows it on the other network in their
  /// own name (bridges/telegram). True when [to] is a chat of that network
  /// alone: the like is then kept here and never aired.
  static final Map<String,
      bool Function(String to, String parent, bool undo)> foreignReact = {};

  XprsSendOutcome post({
    String to = '',
    String scope = '',
    String text = '',
    String replyTo = '',
    String react = '',
    String editOf = '',
    String withdraw = '',
    bool private = false,
    bool holdForKey = false,
    bool joinRequest = false,
    String kind = '',
    String tag = '',
    XprsAuthor? as,
  }) {
    _as = as;
    try {
      return _post(
          to: to, scope: scope, text: text, replyTo: replyTo, react: react,
          editOf: editOf, withdraw: withdraw, private: private,
          holdForKey: holdForKey, joinRequest: joinRequest, kind: kind,
          tag: tag.trim());
    } finally {
      _as = null;
    }
  }

  XprsSendOutcome _post({
    required String to,
    required String scope,
    required String text,
    required String replyTo,
    required String react,
    required String editOf,
    required String withdraw,
    required bool private,
    required bool holdForKey,
    required bool joinRequest,
    required String kind,
    required String tag,
  }) {
    if (kind == 'status' && react.isEmpty) {
      return _status(text, replyTo, editOf, withdraw);
    }
    final dest = xprsDestOf(to);
    final reach = scope.trim().toLowerCase();
    final parent = replyTo.trim().toLowerCase();
    final group = dest.startsWith('X5');
    final open = dest.isNotEmpty && !group && xprsIsOpenGroupName(dest);
    if (react.isNotEmpty) {
      // like | unlike | repost | unrepost: `add:` or `remove:` one of the
      // reaction words (XPRS.md 7.5, 7.5.1).
      final undo = react.startsWith('un');
      final what = undo ? react.substring(2) : react;
      if (!_isId(parent) || (what != 'like' && what != 'repost')) {
        refused++;
        return XprsSendOutcome.malformed;
      }
      final extra = {undo ? 'remove' : 'add': what, 'r': parent};
      if (what == 'like' && _as == null) {
        final net = xprsNetworkOf(dest);
        final there = net == null ? null : foreignReact[net];
        if (there != null) {
          final self = _selfFor(dest);
          if (self.isEmpty || !there(dest, parent, undo)) {
            refused++;
            return XprsSendOutcome.malformed;
          }
          final p = xprsPlainHead('reaction', self, dest, reach, _now(), extra);
          XprsIngest.own(p.encode(), bearer: net!);
          sent++;
          return XprsSendOutcome(
              form: 'm', id: xprsIdentifier(p), parts: 1);
        }
      }
      final out = _plain('reaction', dest, reach, extra, '');
      if (out.ok && what == 'like' && _as == null && group) {
        for (final f in foreignReact.values) {
          f(dest, parent, undo);
        }
      }
      // A repost passes the original on unchanged (7.5.1): its own wire,
      // f:, ts: and sig: untouched, re-aired like a history replay. Only a
      // packet that fits as it is; parts are not re-cut under another sig.
      if (out.ok && what == 'repost' && !undo && !XprsLxmfBridge.isLx(dest)) {
        final w = repostWireOf(parent);
        final p = w == null ? null : XprsPacket.parse(w);
        if (w != null && p != null && p.fits) unawaited(XprsPublisher.instance.publishWire(w));
      }
      return out;
    }
    final gone = withdraw.trim().toLowerCase();
    if (gone.isNotEmpty) {
      // A person's copy is carried and receipted like mail ([this.withdraw]);
      // a group's or a room's is posted where the original was.
      if (dest.isNotEmpty && !group && !open) return this.withdraw(dest, gone);
      // A group post still waiting for its key never left either: dropped
      // from the outbox, nothing aired. It aired a withdrawal of a message
      // nobody had (TANK2, 2026-12-14).
      if (_as == null && XprsKeyWait.instance.release(gone)) {
        return XprsSendOutcome(form: 'm', id: gone, parts: 0);
      }
      if (!_isId(gone)) {
        refused++;
        return XprsSendOutcome.malformed;
      }
      return _plain('message', dest, reach,
          {'r': gone, 'remove': 'message'}, '');
    }
    final original = editOf.trim().toLowerCase();
    if (dest.isEmpty || open) {
      if (original.isNotEmpty) {
        if (!_isId(original)) {
          refused++;
          return XprsSendOutcome.malformed;
        }
        return _plain('message', dest, reach, {'edit': original, 'tag': tag}, text);
      }
      if (dest.isEmpty) {
        return broadcast(text,
            scope: reach.isEmpty ? 'local' : reach, replyTo: parent, tag: tag);
      }
      if (parent.isNotEmpty && !_isId(parent)) {
        refused++;
        return XprsSendOutcome.malformed;
      }
      return _plain('message', dest, '', {'r': parent, 'tag': tag}, text);
    }
    return message(dest, text,
        private: private,
        editOf: original,
        replyTo: xprsIsEmailDest(dest) ? replyTo : parent,
        holdForKey: holdForKey,
        joinRequest: joinRequest,
        tag: tag);
  }

  /// A status (XPRS.md 16): published to anyone in range, a reply (`r:`),
  /// a correction (`edit:`, 7.8.1) or a withdrawal (`remove:status`, 7.8.2).
  /// Composed and named at once, aired by the publisher afterwards, which
  /// also deposits it with the chosen archivers.
  XprsSendOutcome _status(String text, String replyTo, String editOf, String withdraw) {
    final parent = replyTo.trim().toLowerCase();
    final original = editOf.trim().toLowerCase();
    final gone = withdraw.trim().toLowerCase();
    if ((parent.isNotEmpty && !_isId(parent)) ||
        (original.isNotEmpty && !_isId(original)) ||
        (gone.isNotEmpty && !_isId(gone))) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    final as = _as;
    if (as != null) {
      // Somebody logged in here: composed the same way, in their name and with
      // their key, and handed to the station as a visitor's is.
      final said = XprsPublisher.instance.composeStatusAs(as.call, as.key, text,
          replyTo: parent, editOf: original, withdraw: gone);
      if (said.wires.isEmpty) {
        refused++;
        return XprsSendOutcome.malformed;
      }
      as.air(said.wires);
      return XprsSendOutcome(form: 'm', id: said.id, parts: said.wires.length);
    }
    final built = XprsPublisher.instance.composeStatus(text,
        replyTo: parent.isEmpty ? null : parent,
        editOf: original.isEmpty ? null : original,
        withdraw: gone.isEmpty ? null : gone);
    if (built.wires.isEmpty) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    unawaited(XprsPublisher.instance.airStatus(built.wires));
    return XprsSendOutcome(form: 'm', id: built.id, parts: built.wires.length);
  }

  /// A plain packet of type [type] said to [dest] (a group, never sealed) or,
  /// with no [dest], to everybody in reach under [reach]; [extra] its fields
  /// after `ts:` and [text] its words. Signed, split and aired by the
  /// publisher, which refuses a closed group's post from a non-member.
  /// A packet of ours to a person on LXMF (app/docs/lxmf.md 4): filed as
  /// ours, handed to the bridge, never aired.
  XprsSendOutcome _toLxmf(String dest, XprsBodyResult built, String id) {
    final whole = built.rejoined ?? built.packets.first;
    XprsIngest.own(whole.encode(), bearer: 'lxmf');
    unawaited(XprsLxmfBridge.instance.sendPacket(dest, whole, id));
    sent++;
    return XprsSendOutcome(form: 'm', id: id, parts: 1, foreign: true);
  }

  XprsSendOutcome _plain(String type, String dest, String reach,
      Map<String, String?> extra, String text) {
    final self = _selfFor(dest);
    if (self.isEmpty ||
        (dest.isEmpty && !scopeOk(reach)) ||
        !tagOk(extra['tag'] ?? '')) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    XprsPacket? head;
    try {
      head = xprsPlainHead(type, self, dest, reach, _now(), extra);
    } on ArgumentError {
      head = null;
    }
    if (head == null) {
      refused++;
      return XprsSendOutcome.malformed;
    }
    if (!_mayAir(head)) {
      refused++;
      return const XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: XprsSealRefusal.notMember);
    }
    final lift = xprsLiftFile(text);
    head = xprsLiftOntoHead(head, lift);
    final built = xprsBuildDirect(
        head: head, text: lift.text, private: false,
        signingKey: _as?.key);
    if (!built.ok) {
      refused++;
      return XprsSendOutcome(
          form: '', id: '', parts: 0, refusal: built.refusal);
    }
    if (_saidAs(built) case final said?) return said;
    final id = xprsIdentifier(built.rejoined ?? built.packets.first);
    if (XprsLxmfBridge.isLx(dest)) return _toLxmf(dest, built, id);
    for (final part in built.packets) {
      unawaited(XprsPublisher.instance.publishWire(part.encode()));
    }
    if (lift.hasPreview) airFileCompanion(self, dest, id, lift);
    if (lift.found) {
      onFileShared?.call(lift.file!, dest, original: lift.original);
    }
    sent++;
    return XprsSendOutcome(form: 'm', id: id, parts: built.packets.length);
  }

  /// The labels of `tag:` (XPRS.md 4.5): lower-case letters, digits and `-`,
  /// several with commas between them; '' for none. Whoever says something
  /// chooses them, and a wapp knows its own by them (`game,dragon`).
  static bool tagOk(String s) => s.isEmpty || _labels.hasMatch(s);
  static final RegExp _labels = RegExp(r'^[a-z0-9-]+(,[a-z0-9-]+)*$');

  /// `local`, `regional`, `global`, or a comma list of ISO 3166-1 alpha-2
  /// codes (XPRS.md 9.11).
  ///
  /// Public so it can be tested on its own: a scope word is the difference
  /// between "the people in this building" and "everyone", and a typo that
  /// reached the wire would be read as a country list and silence every
  /// bearer — a failure that looks exactly like a radio that is off.
  static bool scopeOk(String s) {
    if (s.isEmpty || s == 'local' || s == 'regional' || s == 'global') return true;
    // Uppercase on the wire; lowercased here, so check the shape, not the case.
    for (final c in s.split(',')) {
      final t = c.trim();
      if (t.length != 2) return false;
      for (final u in t.codeUnits) {
        if (u < 0x61 || u > 0x7a) return false;
      }
    }
    return true;
  }

  /// Airing, and nothing else.
  ///
  /// NO CUSTODY PARK. §13.11.3 says a `local` packet is not carried, and
  /// [MeshCustodyDelegate] refuses it twice over — an undirected packet names
  /// no station to carry it to, and the scope is refused on top. Calling it
  /// would be a log line saying no.
  ///
  /// NO [XprsOutbox.noteSent]. §13.7.1's first exclusion is a packet with no
  /// destination: nobody owes a receipt for a broadcast, so a row recorded here
  /// could only ever sit at `sent`. An outbox row that can never advance is a
  /// tick that never arrives, and a bug with no name.
  ///
  /// Public only for the test that runs it without a profile.
  @visibleForTesting
  Future<void> airBroadcast(List<XprsPacket> parts,
      {required String id}) async {
    final again = <_Aired>[];
    for (var i = 0; i < parts.length; i++) {
      // ITS OWN ADVERT SLOT, per message and per part.
      //
      // Registering a slot replaces whatever frame is in it. The default for a
      // packet with no `d:` is the bare type (`publishWire`), so every Local
      // post this station ever made would key on the single string `message`
      // and evict its predecessor before the rotation reached it — two posts
      // in a minute, one on the air. The same reasoning `moderate` already
      // carries there: a distinct record keys on its own §5 identifier.
      final slot = 'message:$id:${i + 1}';
      final report = await XprsPublisher.instance
          .publishWire(parts[i].encode(), slot: slot);
      if (report['ble5'] == 'sent') {
        again.add(_Aired(
            XprsPublisher.instance.lastWire ?? parts[i].encode(), slot));
      }
    }
    unawaited(_repeat(again, id: id));
  }

  /// Air a composed 1:1 the way [message] does: custody copy, re-airing
  /// until the receipt, the outbox's ticks. Also for a 1:1 another core
  /// service composed (a hidden-text message, XprsRedaction), and for the
  /// test that runs it without a profile.
  Future<void> airDirect(List<XprsPacket> parts,
      {required String dest, required String id}) async {
    final again = <_Aired>[];
    for (var i = 0; i < parts.length; i++) {
      // Per record, like the broadcast: the default slot for a packet with a
      // `d:` is `message:<dest>`, so two messages to the same station inside
      // the advert TTL shared one rotation entry -- and once a message is
      // re-registered at +20 s and +40 s, a shared slot would put the OLDER
      // one back in the entry and evict the newer.
      final slot = 'message:$id:${i + 1}';
      final report =
          await XprsPublisher.instance.publishWire(parts[i].encode(), slot: slot);
      // Park a custody copy of exactly the bytes that went out — the signed
      // wire, not the one composed here, or the parked copy and the air carry
      // different identifiers and a receipt releases neither.
      final signed = XprsPublisher.instance.lastWire ?? parts[i].encode();
      try {
        MeshCustodyDelegate.onAirFrame(Uint8List.fromList(utf8.encode(signed)),
            outbound: true);
      } catch (_) {
        // Custody is best-effort; a message that went out is out.
      }
      if (report['ble5'] == 'sent') again.add(_Aired(signed, slot));
    }
    XprsOutbox.instance.noteSent(id, dest);
    unawaited(_repeat(again, id: id, dest: dest));
  }

  /// The two further airings of [repeatAfter], for the wires the BLE5 bearer
  /// actually put on the air. Nothing else qualifies: a wire the session lane
  /// took (`session`, `gatt-1:1`) went over a link and arrived or failed
  /// there, and a bearer that was inactive or deferred is the custody
  /// ladder's business, not this one's.
  ///
  /// A 1:1 stops the moment its receipt arrives (section 13.7 -- the receipt
  /// is what ends re-airing). A broadcast has no receipt and runs the
  /// schedule out. Each airing is spent on the packet's one ledger entry, so
  /// the custody ladder that follows sees three attempts, not none.
  ///
  /// `prefer: 'ble5'` because that is the bearer whose first airing is the
  /// unreliable one; when it carries the wire the others are left alone, and
  /// when it cannot the fan-out is what it always is.
  Future<void> _repeat(List<_Aired> wires,
      {required String id, String? dest}) async {
    if (wires.isEmpty) return;
    final ledger = XprsRetryLedger.instance;
    ledger.spend(id);
    var airings = 1;
    for (final after in repeatAfter) {
      await wait(after);
      if (dest != null) {
        final s = XprsOutbox.instance.stateOf(id);
        if (s == TxState.delivered || s == TxState.read) return;
      }
      if (!ledger.may(id, reachable: true, ladderS: _messageLadderS)) continue;
      ledger.spend(id);
      for (final w in wires) {
        await XprsPublisher.instance.publishWire(w.wire,
            slot: w.slot, verbatim: true, prefer: 'ble5');
      }
      airings++;
    }
    repeated++;
    // Once per message, at the end -- not per airing (docs/performance.md
    // section 8.10).
    LogService.instance.add('XPRS: $id aired ${airings}x on ble5 in its '
        'first minute');
  }

  /// Say what the full-resolution file behind a preview is: a `t:file`
  /// describing it, pointed at the message that carried the preview with `r:`
  /// (§7.7.1 describes and never delivers; §5's `r:` refers). The receiver
  /// renders the preview immediately and fetches this one when asked.
  /// Describe the ORIGINAL a carried preview stands for:
  /// `t:file r:<message id> file:<original> size: name:` (XPRS.md 7.7.7). Public because every
  /// sender that seals owes it — the composer and the remote API both — and
  /// two copies of it would drift.
  static void airFileCompanion(
      String self, String dest, String msgId, XprsFileLift lift) {
    final base = XprsPacket.of({
      't': 'file',
      'f': self,
      'd': dest,
      'ts': _now(),
      'r': msgId,
      'file': '${lift.original}',
      'size': lift.originalSize?.toString(),
    });
    unawaited(() async {
      // `ph:` names the file's piece list (7.7.1, 7.7.2), which is what lets
      // a reader take pieces from several holders. A file of one piece has
      // none. Then the name, a courtesy: each is added only while the
      // description still fits one packet, the piece list first.
      var p = base;
      String? ph;
      try {
        final original = lift.original;
        ph = original == null ? null : await pieceListRef?.call(original);
      } catch (_) {
        ph = null;
      }
      if (ph != null && ph.isNotEmpty && p.with_('ph', ph).fits) {
        p = p.with_('ph', ph);
      }
      final name = lift.originalName;
      if (name != null && p.with_('name', name).fits) p = p.with_('name', name);
      await XprsPublisher.instance.publishWire(p.encode());
    }());
  }

  /// The reference (`<hash>.xpl`) of the piece list of a file this station
  /// holds, or null when it is one piece or not held. Wired by the mesh
  /// service to the file layer, which cuts and stores the list.
  static Future<String?> Function(String fileRef)? pieceListRef;

  static String _now() {
    final n = DateTime.now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${two(n.month)}-${two(n.day)}_'
        '${two(n.hour)}:${two(n.minute)}:${two(n.second)}';
  }

  static void debugReset() {
    sent = 0;
    refused = 0;
    repeated = 0;
  }
}

/// One wire the BLE5 bearer aired, and the slot it went out under -- what a
/// re-airing has to repeat exactly.
class _Aired {
  const _Aired(this.wire, this.slot);
  final String wire;
  final String slot;
}

/// The head of a plain packet [XprsSend.post] composes: [type] said by
/// [self] to [dest] (a group's name or X5) or, with no [dest], to everybody
/// in reach under [reach] (9.11: `global` is the absent field, country codes
/// go uppercase), stamped [ts], then [extra], its own fields in order. Pure,
/// so the one composition every room kind shares is tested on its own.
/// Throws ArgumentError when a value is not one word (XprsPacket.of).
XprsPacket xprsPlainHead(String type, String self, String dest, String reach,
    String ts, Map<String, String?> extra) {
  final scoped = dest.isEmpty && reach.isNotEmpty && reach != 'global';
  return XprsPacket.of({
    't': type,
    'f': self,
    'd': dest,
    'ts': ts,
    if (scoped)
      'scope': reach == 'local' || reach == 'regional'
          ? reach
          : reach.toUpperCase(),
    ...extra,
  });
}
