/// An e-mail address as XPRS carries it in `f:` and `d:` (XPRS.md 3.2).
///
/// A person who writes from e-mail has no key and no callsign: the gateway
/// writes their address itself, so a reader sees who wrote, the way a
/// Meshtastic node keeps its own number. It can never be mistaken for a
/// callsign, because no callsign holds an `@`. It is written in lower case
/// and kept short enough to leave room for the message in 250 bytes.
library;

/// The longest address a packet carries.
const int xprsEmailMaxLength = 80;

// RFC 5321 dot-atom in the local part (no quoted forms: they hold spaces,
// and a packet value may not), letters, digits and hyphens in each label
// of the domain, at least two labels.
final RegExp _local =
    RegExp(r"^[a-z0-9!#$%&'*+/=?^_`{|}~-]+(\.[a-z0-9!#$%&'*+/=?^_`{|}~-]+)*$");
final RegExp _domain =
    RegExp(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$');

/// [raw] as XPRS writes it (`alice@example.org`), or null when it is not an
/// address a packet can carry: angle brackets and spaces around it are
/// dropped, case is lowered.
String? xprsEmailAddress(String raw) {
  var s = raw.trim();
  if (s.startsWith('<') && s.endsWith('>')) {
    s = s.substring(1, s.length - 1).trim();
  }
  s = s.toLowerCase();
  if (s.isEmpty || s.length > xprsEmailMaxLength) return null;
  final at = s.lastIndexOf('@');
  if (at <= 0 || at == s.length - 1) return null;
  final local = s.substring(0, at);
  final domain = s.substring(at + 1);
  if (local.length > 64) return null;
  if (!_local.hasMatch(local) || !_domain.hasMatch(domain)) return null;
  return s;
}

/// Whether [v] (an `f:` or `d:` value) is an e-mail address rather than a
/// callsign. The `@` decides: no callsign holds one.
bool xprsIsEmailAddress(String v) => v.contains('@');

/// The address in a `From:` header: `"Alice" <alice@example.org>`,
/// `alice@example.org (Alice)` or a bare address. Null when there is none
/// a packet can carry.
String? xprsEmailFromHeader(String header) {
  final lt = header.lastIndexOf('<');
  final gt = header.lastIndexOf('>');
  if (lt >= 0 && gt > lt) return xprsEmailAddress(header.substring(lt + 1, gt));
  for (final word in header.split(RegExp(r'[\s,;()]+'))) {
    if (word.contains('@')) return xprsEmailAddress(word);
  }
  return null;
}
