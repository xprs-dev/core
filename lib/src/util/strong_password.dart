/// What a password that guards a private key has to be: [strongPasswordMin]
/// characters or more, with an uppercase letter, a number and a special
/// character (user, 2026-12-23). Whoever holds the locked key can guess at
/// leisure, so the password is what stands between them and the key.
///
/// Asked when one is CHOSEN, never when one is typed to open something.
library;

const int strongPasswordMin = 12;

final RegExp _upper = RegExp(r'\p{Lu}', unicode: true);
final RegExp _digit = RegExp(r'\p{Nd}', unicode: true);
final RegExp _special = RegExp(r'[^\p{L}\p{N}\p{Z}\p{C}]', unicode: true);

bool strongPassword(String p) =>
    p.length >= strongPasswordMin &&
    _upper.hasMatch(p) &&
    _digit.hasMatch(p) &&
    _special.hasMatch(p);
