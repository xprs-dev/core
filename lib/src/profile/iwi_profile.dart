/*
 * IwiProfile — slimmed-down profile model for the iwi launcher.
 *
 * Ported shape from xprs/lib/models/profile.dart but stripped to the
 * fields that the launcher actually cares about. The parent project's
 * Profile carries ~20 station/location/relay fields that iwi doesn't
 * need. If iwi ever needs them, add them here rather than importing
 * the parent class — the two lifecycles are intentionally decoupled.
 *
 * Persistence: written as a JSON entry inside `profiles.json` at the
 * XPRS root by [ProfileService]. Never persist [nsec] anywhere
 * outside this file — it is the private signing key and must stay
 * inside the profile folder.
 */

/// The identities of one kind a person states of themselves (XPRS.md
/// 6.3.3): an e-mail address, the addresses of their boards, their node on
/// another mesh. [type] is the `idtype:` word, [values] what goes in `data:`,
/// [scope] how far its owner lets it be told (`local`, `regional`, `global`
/// or country codes; empty is global, as for any packet).
class StatedIdentities {
  const StatedIdentities(this.type, this.values, {this.scope = ''});

  final String type;
  final List<String> values;
  final String scope;

  Map<String, dynamic> toJson() => {
        'type': type,
        'data': values,
        if (scope.isNotEmpty) 'scope': scope,
      };

  static StatedIdentities? fromJson(Object? j) {
    if (j is! Map) return null;
    final type = '${j['type'] ?? ''}'.trim().toLowerCase();
    final values = [
      for (final v in (j['data'] as List?) ?? const [])
        if (v is String && v.trim().isNotEmpty) v.trim(),
    ];
    if (type.isEmpty) return null;
    return StatedIdentities(type, values, scope: '${j['scope'] ?? ''}'.trim());
  }
}

class IwiProfile {
  /// Stable identifier. We use the callsign so paths on disk are
  /// human-readable (`devices/X1ABCD/`) and a profile can be swapped
  /// across machines by copying its folder name.
  final String id;

  /// Display label shown in the launcher AppBar and the welcome card.
  /// Free text chosen by the user. Falls back to [callsign] if empty.
  final String nickname;

  /// Callsign derived from the npub (X1 + first 4 bech32 chars). Stays
  /// stable for the life of the profile because it is also the [id].
  ///
  /// This is the SELF-PROVING name: it is an arithmetic function of [npub], so
  /// nobody can wear it without the key (XPRS.md 3). It never changes, even
  /// for an operator who sets [licenceCallsign], because it is also the folder
  /// on disk. What goes on the air is [wireCallsign].
  final String callsign;

  /// The issued callsign ON THE AIR NOW, or empty when the operator's own
  /// derived [callsign] is. One of [licenceCallsigns] whenever it is set.
  ///
  /// The name is kept from the days when a profile held one licence, so every
  /// reader -- and every profiles.json an older build reads -- still means
  /// "the callsign this station transmits under".
  ///
  /// The callsign a radio authority issued this operator, or empty.
  ///
  /// A licensed amateur transmits under the callsign on their licence and
  /// nothing else will do (XPRS.md 6.4.1): an `X1` is self-generated, no
  /// register lists it, and on licensed spectrum it identifies nobody. So when
  /// this is set it is what goes in `f:` on every packet this station
  /// originates, and a signed `t:identity` binds it to [npub] (XPRS.md 6.4.2).
  ///
  /// **Be exact about what holding this field proves: nothing.** An issued
  /// callsign has no arithmetic relationship to any key, XPRS has no registry
  /// and issues no credentials, and a second station can announce this same
  /// callsign with a different key. Whether it was issued to this operator is
  /// answered by their administration's public register, out of band, and
  /// never by anything this app transmits.
  ///
  /// Validated on entry by `xprsIssuedCallsignRefusal`
  /// (lib/services/xprs/xprs_callsign.dart), which rejects what certainly was
  /// not issued: an `X1` to `X5` name, a foreign node number, and anything
  /// that is not callsign-shaped.
  final String licenceCallsign;

  /// Every callsign authorities issued this operator, in the order they were
  /// added: one per jurisdiction they operate in (CT1ABC at home, EA/CT1ABC
  /// across the border). [licenceCallsign] picks which one is the default on
  /// the air; a conversation may keep another (XprsSelf). The derived
  /// [callsign] is never in this list -- it is the profile's base and its
  /// folder, and stays one whatever is added here.
  final List<String> licenceCallsigns;

  /// A longer label of this profile's own key, worn instead of [callsign]
  /// because another key holds the short one (XPRS.md 3.0.1, 6.4.2): the
  /// key that grew the same four characters first keeps them, and this one
  /// moves to five (`X1QPZR` to `X1QPZR8`). Empty for nearly everybody.
  /// [callsign] stays the profile's id and folder; only the name on the air
  /// changes, and the key still holds one `X1`.
  final String label;

  /// At most this many, so the identity bindings this station re-airs every
  /// 30 minutes (one per callsign, XPRS.md 6.4.2) stay a small cost.
  static const int maxLicences = 4;

  /// The other identities this person states of themselves, one entry per
  /// kind (6.3.3). The issued callsigns are not repeated here: they are
  /// [heldLicences], and stated from there.
  final List<StatedIdentities> identities;

  /// Bech32-encoded Nostr public key (`npub1...`). Shown to users,
  /// safe to share, used as the publisher identity when signing wapps.
  final String npub;

  /// Bech32-encoded Nostr private key (`nsec1...`). **Secret**. Kept
  /// only in the profile's own JSON entry so a profile export/backup
  /// is a single file copy.
  ///
  /// Encrypted profiles: empty while locked; hydrated in memory after
  /// unlock. [toJson] never writes it when [nsecEnvelope] is set.
  final String nsec;

  /// AES-GCM envelope holding the nsec at rest for encrypted profiles
  /// (see ProfileCrypto/NsecEnvelope). Null for plain profiles. When set,
  /// the plaintext [nsec] is never persisted.
  final Map<String, dynamic>? nsecEnvelope;

  /// Free-text bio / status the user can edit. Optional.
  final String description;

  /// Preferred avatar colour name (one of [kProfileColors]). Empty falls
  /// back to a deterministic colour derived from the callsign.
  final String color;

  /// Relative filename of the avatar image inside this profile's folder
  /// (`devices/<id>/<avatar>`), or empty when none is set (then the avatar
  /// renders as a coloured circle with the callsign initials).
  final String avatar;

  /// Unix epoch ms of creation. Used to sort profiles in the switcher.
  final int createdAt;

  const IwiProfile({
    required this.id,
    required this.nickname,
    required this.callsign,
    required this.npub,
    required this.nsec,
    required this.createdAt,
    this.description = '',
    this.color = '',
    this.avatar = '',
    this.licenceCallsign = '',
    this.licenceCallsigns = const [],
    this.identities = const [],
    this.nsecEnvelope,
    this.label = '',
  });

  /// The `X1` this profile wears: [label] when it moved to a longer one,
  /// else the derived [callsign].
  String get ownCallsign =>
      (label.isNotEmpty ? label : callsign).trim().toUpperCase();

  /// Every issued callsign this operator holds, the active one included even
  /// if a caller set it without listing it. Uppercase, no duplicates.
  List<String> get heldLicences {
    final out = <String>[];
    void add(String c) {
      final u = c.trim().toUpperCase();
      if (u.isNotEmpty && !out.contains(u)) out.add(u);
    }
    licenceCallsigns.forEach(add);
    add(licenceCallsign);
    return out;
  }

  /// Every name this station answers to: the derived base first, then each
  /// issued callsign.
  List<String> get allCallsigns =>
      [ownCallsign, ...heldLicences.where((c) => c != ownCallsign)];

  /// What this station calls itself ON THE AIR: the licensed callsign when the
  /// operator has one, else the one their key derives (XPRS.md 6.4.1).
  ///
  /// Every `f:`, every announce name and `hal_identity` read this. NOT
  /// [callsign], which is also [id] and the folder name on disk, and NOT
  /// [displayName], which may be a nickname.
  String get wireCallsign =>
      licenceCallsign.isNotEmpty ? licenceCallsign : ownCallsign;

  String get displayName => nickname.isNotEmpty ? nickname : wireCallsign;

  IwiProfile copyWith({
    String? id,
    String? nickname,
    String? callsign,
    String? npub,
    String? nsec,
    int? createdAt,
    String? description,
    String? color,
    String? avatar,
    String? licenceCallsign,
    List<String>? licenceCallsigns,
    List<StatedIdentities>? identities,
    Map<String, dynamic>? nsecEnvelope,
    bool clearNsecEnvelope = false,
    String? label,
  }) {
    return IwiProfile(
      id: id ?? this.id,
      nickname: nickname ?? this.nickname,
      callsign: callsign ?? this.callsign,
      npub: npub ?? this.npub,
      nsec: nsec ?? this.nsec,
      createdAt: createdAt ?? this.createdAt,
      description: description ?? this.description,
      color: color ?? this.color,
      avatar: avatar ?? this.avatar,
      // '' clears it, so there is no clearLicenceCallsign flag to forget:
      // unlike nsecEnvelope this field is not nullable, and an empty string
      // already means "no licence".
      licenceCallsign: licenceCallsign ?? this.licenceCallsign,
      licenceCallsigns: licenceCallsigns ?? this.licenceCallsigns,
      identities: identities ?? this.identities,
      nsecEnvelope:
          clearNsecEnvelope ? null : (nsecEnvelope ?? this.nsecEnvelope),
      label: label ?? this.label,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'nickname': nickname,
        'callsign': callsign,
        'npub': npub,
        // Encrypted profile: persist the envelope, NEVER the plaintext key
        // (the in-memory nsec is hydrated after unlock and must not leak
        // back to disk through a routine profile save).
        if (nsecEnvelope != null) 'nsec_enc': nsecEnvelope else 'nsec': nsec,
        'createdAt': createdAt,
        'description': description,
        'color': color,
        'avatar': avatar,
        // Only when set: every existing profiles.json stays byte-identical,
        // and an older build reading a newer file ignores the key.
        if (licenceCallsign.isNotEmpty) 'licenceCallsign': licenceCallsign,
        // The whole list beside it. An older build ignores this key and keeps
        // transmitting under the active one, which is the right fallback.
        if (heldLicences.isNotEmpty) 'licenceCallsigns': heldLicences,
        // Only after a move to a longer label (6.4.2): every other profile
        // stays byte-identical.
        if (label.isNotEmpty) 'label': label,
        // Only when the person stated some: older profiles stay as written.
        if (identities.isNotEmpty)
          'identities': [for (final i in identities) i.toJson()],
      };

  factory IwiProfile.fromJson(Map<String, dynamic> json) {
    final envelope = json['nsec_enc'];
    return IwiProfile(
      id: json['id'] as String,
      nickname: (json['nickname'] as String?) ?? '',
      callsign: json['callsign'] as String,
      npub: json['npub'] as String,
      nsec: (json['nsec'] as String?) ?? '',
      createdAt: (json['createdAt'] as int?) ??
          DateTime.now().millisecondsSinceEpoch,
      description: (json['description'] as String?) ?? '',
      color: (json['color'] as String?) ?? '',
      avatar: (json['avatar'] as String?) ?? '',
      // Absent means "no licence", which is every profile written before this
      // existed. That is the whole migration.
      licenceCallsign: (json['licenceCallsign'] as String?) ?? '',
      // Absent before a profile could hold several: the one licence, if any,
      // is the list ([heldLicences] adds the active one either way).
      licenceCallsigns: [
        for (final c in (json['licenceCallsigns'] as List?) ?? const [])
          if (c is String && c.trim().isNotEmpty) c.trim().toUpperCase(),
      ],
      identities: [
        for (final j in (json['identities'] as List?) ?? const [])
          ?StatedIdentities.fromJson(j),
      ],
      nsecEnvelope: envelope is Map ? envelope.cast<String, dynamic>() : null,
      label: ((json['label'] as String?) ?? '').trim().toUpperCase(),
    );
  }
}

/// The eight avatar colour choices, matching the original XPRS palette.
const List<String> kProfileColors = [
  'red', 'blue', 'green', 'yellow', 'purple', 'orange', 'pink', 'cyan',
];
