#!/usr/bin/env python3
"""Lock a file so that only the holder of one Nostr key can open it.

    sealed_file.py seal <npub1...> <file> <file.sealed>
    sealed_file.py open <file.sealed> <file>        asks for the nsec, unseen

Needs Python 3 and the openssl command, nothing else, so a backup opens on a
computer with no XPRS on it. Nobody who can only seal can open: a one-time
secp256k1 key agrees on a secret with the npub (ECDH), HKDF-SHA256 makes two
keys of it, the content is AES-256-CTR under the first and HMAC-SHA256 under
the second covers everything, checked before a byte is written out.

File: "XPRSEAL1", the one-time public key (32 bytes, x only), the 32-byte
npub it is for, the HMAC (32 bytes), then what openssl wrote.
"""
import getpass, hashlib, hmac, os, secrets, subprocess, sys, tempfile

MAGIC = b"XPRSEAL1"
P = 2**256 - 2**32 - 977
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)
CHARS = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def add(a, b):
    if a is None: return b
    if b is None: return a
    if a[0] == b[0]:
        if (a[1] + b[1]) % P == 0: return None
        m = 3 * a[0] * a[0] * pow(2 * a[1], -1, P) % P
    else:
        m = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (m * m - a[0] - b[0]) % P
    return x, (m * (a[0] - x) - a[1]) % P


def mul(k, p):
    r = None
    while k:
        if k & 1: r = add(r, p)
        p = add(p, p)
        k >>= 1
    return r


def lift(x):
    y2 = (pow(x, 3, P) + 7) % P
    y = pow(y2, (P + 1) // 4, P)
    if x >= P or y * y % P != y2: sys.exit("not a public key")
    return x, y if y % 2 == 0 else P - y


def bech32(text, hrp):
    text = text.strip().lower()
    if not text.startswith(hrp + "1") or any(c not in CHARS for c in text[len(hrp) + 1:]):
        sys.exit("not an " + hrp)
    data = [CHARS.index(c) for c in text[len(hrp) + 1:]]
    chk = 1
    for v in [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp] + data:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ v
        for i, g in enumerate((0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)):
            chk ^= g if top >> i & 1 else 0
    if chk != 1: sys.exit("mistyped " + hrp)
    acc = bits = 0
    out = bytearray()
    for v in data[:-6]:
        acc, bits = acc << 5 | v, bits + 5
        if bits >= 8:
            bits -= 8
            out.append(acc >> bits & 255)
    if len(out) != 32: sys.exit("not an " + hrp)
    return bytes(out)


def keys(shared_x, eph, pub):
    prk = hmac.new(MAGIC, shared_x.to_bytes(32, "big"), hashlib.sha256).digest()
    a = hmac.new(prk, eph + pub + b"\x01", hashlib.sha256).digest()
    b = hmac.new(prk, a + eph + pub + b"\x02", hashlib.sha256).digest()
    return a, b


def openssl(key, src, dst, back):
    # The key goes by the environment: a command line is seen by everybody.
    subprocess.run(["openssl", "enc", "-aes-256-ctr", "-pbkdf2", "-md", "sha256",
                    "-iter", "10000", "-pass", "env:SEAL_KEY", "-in", src, "-out", dst]
                   + (["-d"] if back else []),
                   env={**os.environ, "SEAL_KEY": key.hex()}, check=True)


def mac_of(key, head, path, skip):
    m = hmac.new(key, head, hashlib.sha256)
    with open(path, "rb") as f:
        f.seek(skip)
        while part := f.read(1 << 20): m.update(part)
    return m.digest()


def copy(src, dst, skip=0):
    src.seek(skip)
    while part := src.read(1 << 20): dst.write(part)


def seal(npub, src, dst):
    pub = bech32(npub, "npub")
    k = secrets.randbelow(N - 1) + 1
    eph = mul(k, G)[0].to_bytes(32, "big")
    enc, mac = keys(mul(k, lift(int.from_bytes(pub, "big")))[0], eph, pub)
    body = dst + ".part"
    openssl(enc, src, body, False)
    head = MAGIC + eph + pub
    with open(dst, "wb") as o, open(body, "rb") as b:
        o.write(head + mac_of(mac, head, body, 0))
        copy(b, o)
    os.remove(body)


def unseal(src, dst, nsec):
    with open(src, "rb") as f: head = f.read(104)
    if len(head) < 104 or head[:8] != MAGIC: sys.exit("not a sealed file")
    eph, pub, tag = head[8:40], head[40:72], head[72:104]
    d = int.from_bytes(bech32(nsec, "nsec"), "big")
    if not 0 < d < N or mul(d, G)[0].to_bytes(32, "big") != pub:
        sys.exit("this file is sealed for another key")
    enc, mac = keys(mul(d, lift(int.from_bytes(eph, "big")))[0], eph, pub)
    if not hmac.compare_digest(tag, mac_of(mac, head[:72], src, 104)):
        sys.exit("the file is damaged")
    os.umask(0o077)
    with tempfile.NamedTemporaryFile(dir=os.path.dirname(os.path.abspath(dst))) as t:
        with open(src, "rb") as f: copy(f, t, 104)
        t.flush()
        openssl(enc, t.name, dst, True)


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) == 4 and a[0] == "seal":
        seal(a[1], a[2], a[3])
    elif len(a) == 3 and a[0] == "open":
        unseal(a[1], a[2], getpass.getpass("nsec: "))
        print("opened:", a[2])
    else:
        sys.exit(__doc__)
