#!/usr/bin/env python3
"""Decrypt a QNAP QTS firmware image (.img) into the .tgz it wraps.

QTS images encrypt only their first bytes (1 MiB for current images) with
QNAP's variant of Alexander Pukall's PC1 cipher, and end with a 74-byte
footer:

    0   6  "icpnas"
    6   4  encrypted length (little-endian int)
    10  16 model    (e.g. "TS-X71")
    26  16 version  (e.g. "5.2.12")
    42  16 date     (e.g. "20261216")
    58  16 build    (e.g. "3715")

QNAP's PC1 differs from textbook PC1-128 in two ways:
  * it runs len(key) // 2 rounds (7 for "QNAPNASVERSION5"), so the 15th key
    character is never used and QNAPNASVERSION4 / ...5 decrypt identically;
  * key bytes are signed chars, so the high byte of each key word is
    sign-extended.

The algorithm follows ulidtko's qnap-qts-fw-cryptor.py
  https://gist.github.com/ulidtko/966277a465f1856109b2d2674dcee741
which is based on https://pastebin.com/KHbX85nG ; a C version (pc1.c) is at
  https://gist.github.com/galaxy4public/0420c7c9a8e3ff860c8d5dce430b2669

Pure Python 3, no dependencies. Decrypting 1 MiB takes a few seconds.

Usage:
    qnap-fw-decrypt.py <firmware.img> <out.tgz> [key]   (key: QNAPNASVERSION5)
    mkdir fw && tar -xzf out.tgz -C fw     # "trailing garbage" error is normal
"""
import struct
import sys

M16 = 0xFFFF
M32 = 0xFFFFFFFF
FOOTER_LEN = 74


def signed(b):
    """C char promotion as done by QNAP's implementation."""
    return b if b < 0x80 else b - 0x101


class Cipher:
    def __init__(self, key: bytes):
        self.key = list(key)
        self.n = len(key) // 2
        if self.n % 2 == 0:
            self.key.append(0)
        # Key words only depend on the running XOR of the plaintext (acc),
        # so precompute the per-round values for all 256 acc values.
        self.tables = [self._table(a) for a in range(256)]
        self.acc = 0
        self.y = 0
        self.z = 0

    def _table(self, a):
        out, st = [], 0
        for i in range(self.n):
            q = M32 & ((signed(self.key[2 * i] ^ a) << 8) + (self.key[2 * i + 1] ^ a))
            x = st ^ q
            y = M16 & (0x4E35 * x + 1)
            z = M16 & (0x15A * x)
            out.append((z, y))
            st = y
        return out

    def keybyte(self):
        res = 0
        for i, (zz, t2) in enumerate(self.tables[self.acc]):
            prev = self.y
            self.y = zz
            self.z = M16 & (self.y + prev + 0x4E35 * (self.z + i))
            res ^= t2 ^ self.z
        return (res >> 8) ^ (res & 0xFF)

    def decrypt(self, data: bytes) -> bytes:
        out = bytearray(len(data))
        for n, b in enumerate(data):
            p = 0xFF & (b ^ self.keybyte())
            self.acc ^= p
            out[n] = p
        return bytes(out)


def field(raw: bytes) -> str:
    return raw.split(b"\0", 1)[0].decode("ascii", "replace")


def main(argv):
    if len(argv) not in (3, 4):
        print(__doc__.strip().split("Usage:")[1], file=sys.stderr)
        return 2
    src, dst = argv[1], argv[2]
    key = (argv[3] if len(argv) == 4 else "QNAPNASVERSION5").encode("ascii")

    with open(src, "rb") as f:
        size = f.seek(0, 2)
        if size < FOOTER_LEN:
            sys.exit("file too small to be a QNAP firmware image")
        f.seek(size - FOOTER_LEN)
        footer = f.read(FOOTER_LEN)
        if footer[:6] != b"icpnas":
            sys.exit("no 'icpnas' footer: not a QNAP firmware image")
        (enc_len,) = struct.unpack("<i", footer[6:10])
        enc_len = max(0, min(enc_len, size - FOOTER_LEN))
        print(f"model {field(footer[10:26])}, version {field(footer[26:42])}, "
              f"date {field(footer[42:58])}, build {field(footer[58:74])}, "
              f"encrypted {enc_len} bytes", file=sys.stderr)
        f.seek(0)
        head = f.read(enc_len)
        rest = f.read(size - FOOTER_LEN - enc_len)

    plain = Cipher(key).decrypt(head)
    if plain[:3] != b"\x1f\x8b\x08":
        print("warning: output does not start with a gzip header; wrong key?",
              file=sys.stderr)
    with open(dst, "wb") as f:
        f.write(plain)
        f.write(rest)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
