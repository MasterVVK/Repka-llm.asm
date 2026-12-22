#!/usr/bin/env python3
"""
Check of the way from a Qwen4 .asmbin v7 to the files of a board with less
memory: scripts/xs_plan.py (the recipe), scripts/xs_send.py (the stream) and
aarch64/xspack.s (the files), against docs/DESIGN.ru.md.

  AS=.. LD=.. sh aarch64/build_xspack.sh
  QEMU=qemu-aarch64-static python3 tests/xs_pack_check.py [--work DIR]
      a small model made here (random weights, all three types of experts), in
      a minute or more by the disk: the files, an overlay, the rules of a
      placement, and what must be refused: a stream with a wrong byte, one that
      ends early or late, one of another recipe, damaged files
  ... --model FILE.asmbin [--overlay FILE.ovl] [--keep PREFIX]
      the same way with a real file, which needs room for it once more; --keep
      leaves PREFIX.dense.asmbin, .xs0 and .xs1
  ... --model FILE.asmbin --compare PREFIX
      files that are there already
  ... --model FILE.asmbin --sample
      one expert of every layer only: the types and rows of a file that is too
      large to read whole

The files are read here by the text of the design and not by xs_plan.py's
tables: every tensor of the dense file byte for byte as in the model (its
extent: up to whatever the descriptors name next) and at an offset with the
same remainder by 4096; every expert at its place as the NumPy repack of the
model's rows gives it. That repack is checked by its meaning: the weights read
from the kernels' layout are those of the rows it came from.
"""

import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import make_overlay                                                     # noqa: E402
import xs_plan                                                          # noqa: E402

PAGE = 4096
FLAG_XSTORE = 512
OFFSETS = [64, 72, 80, 96, 112, 144, 240, 256, 264, 272]                # u64 file offsets in the header
XSPACK = [os.path.join(ROOT, "build", "xspack-arm64")]
if os.environ.get("QEMU"):
    XSPACK.insert(0, os.environ["QEMU"])
passed = 0


def ok(cond, what):
    global passed
    if not cond:
        raise SystemExit(f"FAIL: {what}")
    passed += 1


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def u64(b, o):
    return struct.unpack_from("<Q", b, o)[0]


# ---------------------------------------------------------------------------
# a small model
# ---------------------------------------------------------------------------

def small_model(path, types, seed=1):
    """An .asmbin v7 of the shapes that scripts/export_gguf_q4.py writes, but
    tiny: dim 256, 4 layers, 16 experts. types: (gate/up, down) of each layer.
    With a head that nothing refers to before the LM head and unused bytes
    between two layers' experts, neither a multiple of a page."""
    rng = np.random.default_rng(seed)
    dim, edim, L, E, vocab, heads, kv, hd, sh, hc, lr = 256, 256, 4, 16, 64, 2, 1, 128, 64, 4, 32
    nkh, nvh, kd, vd, taps, hcd, mask = 1, 2, 128, 128, 4, hc * dim, 15
    f = bytearray(512)

    def put(n):
        f.extend(b"\0" * (-len(f) % 64))
        at = len(f)
        f.extend(rng.integers(0, 256, n, np.uint8).tobytes())
        return at

    def rows(M, K, kind):               # asm rows; IQ4_XS: the zeros of its headers
        r = rng.integers(0, 256, (M, xs_plan.row_bytes(kind, K)), np.uint8)
        if kind == 3:
            r[:, K // 2:].reshape(M, -1, 16)[:, :, 10:] = 0
        return r.tobytes()

    q8 = lambda M, K: M * (K + K // 16)
    tok = put(2000 + 16 * (mask + 1))
    struct.pack_into("<4Q", f, tok, 32, 1056, 1400, 2000)
    emb = put(q8(vocab, dim))
    at6, at7 = put(128 * L), put(128 * L)
    d6, d7 = np.zeros((L, 16), np.uint64), np.zeros((L, 16), np.uint64)
    for l in range(L):
        attn = l == 3
        d6[l, 0] = attn
        d6[l, 3] = put(4 * (hd if attn else vd))
        if attn:
            d6[l, 4] = put(4 * hd)
        d6[l, 5] = put(q8(2 * (heads + kv) * hd if attn else 2 * nkh * kd + 2 * nvh * vd, dim))
        if not attn:
            d6[l, 6] = put(4 * 2 * nvh * dim)
            d6[l, 7] = put(4 * taps * (2 * nkh * kd + nvh * vd))
            d6[l, 9] = put(4 * 2 * nvh)
        d6[l, 8] = put(q8(dim, 256))
        d6[l, 10], d6[l, 11], d6[l, 12], d6[l, 13] = (put(4 * E * dim), put(q8(2 * sh, dim)), put(q8(dim, sh)),
                                                      put(4 * dim))
        for i in (0, 3):
            d7[l, i], d7[l, i + 1], d7[l, i + 2] = put(4 * hcd), put(q8(lr + hc, hcd)), put(q8(hcd, lr))
        if l == 1:
            d7[l, 6], d7[l, 7] = put(4 * hcd * dim), put(4 * dim * dim)
            d7[l, 8], d7[l, 9], d7[l, 10], d7[l, 11] = put(4 * hcd), put(4 * hcd), put(4 * hcd), put(16 * hcd)
        if attn:
            d7[l, 12], d7[l, 13], d7[l, 14], d7[l, 15] = (put(4 * 512 * dim), put(4 * 128 * dim), put(512), put(512))
    fin = put(4 * hcd), put(q8(lr, hcd)), put(q8(hcd, lr))
    table = b""
    for l, (tg, td) in enumerate(types):
        gu = put(0)
        f.extend(b"".join(rows(2 * edim, dim, tg) for _ in range(E)))
        dn = put(0)
        f.extend(b"".join(rows(dim, edim, td) for _ in range(E)))
        table += struct.pack("<QQIIQ", gu, dn, tg, td, 0)
        if l == 1:
            put(5000)
    at_table = put(32 * L)
    put(3 * PAGE + 1000)
    head = put(vocab * dim // 256 * 210)
    f.extend(b"\0" * (-len(f) % 64))
    f[at6:at6 + 128 * L], f[at7:at7 + 128 * L] = d6.astype("<u8").tobytes(), d7.astype("<u8").tobytes()
    f[at_table:at_table + 32 * L] = table
    h = struct.pack("<4sIIIIIIIIIffIIIIQQQQQQQI4s", b"ASML", 7, dim, 2 * edim, L, heads, kv, hd, vocab, 1024, 1e-6,
                    1e7, 1, 2, mask, 198, tok, emb, at6, 128, 0, len(f), head, 0, b"")
    h += struct.pack("<IIIIQQ", E, 2, edim, 1, at_table, 0) + struct.pack("<8I", 64, sh, nkh, nvh, kd, vd, taps, 0)
    h += struct.pack("<8I4I", *range(8), 7, hc, lr, 15) + struct.pack("<QQ3Q", at7, 0, *fin)
    h += struct.pack("<6I3Q32I", 1, 3, 8, 4, 0, 32, 3, 5, 7, *range(32))
    h += struct.pack("<QQQI4I", 1000, 192, 1 << 20, 20, 4, 128, 2048, 4)
    ok(len(h) == 500, "the small model's header")
    f[:500] = h
    with open(path, "wb") as o:
        o.write(f)


# ---------------------------------------------------------------------------
# the files as the design describes them
# ---------------------------------------------------------------------------

class File:
    """reads of a file, with an overlay's pages over it if there is one"""

    def __init__(self, path, overlay=None):
        self.fd, self.size, self.pages = os.open(path, os.O_RDONLY), os.path.getsize(path), []
        if overlay:
            self.ov = os.open(overlay, os.O_RDONLY)
            _, _, n, _ = struct.unpack("<8sQQQ", os.pread(self.ov, 32, 0))
            at = (32 + 32 * n + PAGE - 1) // PAGE * PAGE
            for off, k, _ in struct.iter_unpack("<QQ16s", os.pread(self.ov, 32 * n, 32)):
                self.pages.append((off, off + k, at))
                at += k

    def read(self, off, n):
        b = bytearray(os.pread(self.fd, n, off))
        while len(b) < n:
            more = os.pread(self.fd, n - len(b), off + len(b))
            ok(more, f"{n} bytes at {off}")
            b += more
        for a, end, at in self.pages:
            s, e = max(a, off), min(end, off + n)
            while s < e:
                got = os.pread(self.ov, e - s, at + s - a)
                b[s - off:s - off + len(got)] = got
                s += len(got)
        return bytes(b)


def named(f):
    """header, descriptors and expert table, and the offsets they name"""
    h = f.read(0, 512)
    L = u32(h, 16)
    at = {("header", o): u64(h, o) for o in OFFSETS if u64(h, o)}
    d6 = np.frombuffer(f.read(u64(h, 80), 128 * L), "<u8").reshape(L, 16)
    d7 = np.frombuffer(f.read(u64(h, 240), 128 * L), "<u8").reshape(L, 16)
    at.update({("v6", int(l), int(i)): int(d6[l, i]) for l, i in np.argwhere(d6) if i})
    at.update({("v7", int(l), int(i)): int(d7[l, i]) for l, i in np.argwhere(d7)})
    table = list(struct.iter_unpack("<QQIIQ", f.read(u64(h, 144), 32 * L)))
    return h, d6, d7, table, at


def number(path):
    f = File(path)
    h = f.read(0, 512)
    L = u32(h, 16)
    parts = h + f.read(u64(h, 144), 32 * L) + f.read(u64(h, 80), 128 * L) + f.read(u64(h, 240), 128 * L)
    return u64(hashlib.sha256(parts).digest(), 0)


def check_dense(model, overlay, dense):
    src, dst = File(model, overlay), File(dense)
    h, d6, d7, table, at = named(src)
    g, e6, e7, table2, at2 = named(dst)
    ok(u32(g, 60) == u32(h, 60) | FLAG_XSTORE, "the flag of the store")
    ok(u64(g, 104) == dst.size and u64(h, 104) == src.size, "the file's size in the header")
    ok(u64(g, 504) == number(model), "the model's number")
    a, b = bytearray(h), bytearray(g)
    for o, n in [(60, 4), (104, 8), (504, 8)] + [(o, 8) for o in OFFSETS]:
        a[o:o + n] = b[o:o + n] = b"\0" * n
    ok(a == b, "the other bytes of the header")
    ok([(0, 0, *r[2:]) for r in table] == table2, "the expert table: no offsets, the types")
    ok((d6[:, 0] == e6[:, 0]).all() and at.keys() == at2.keys(), "the same tensors")
    # each from its offset up to the next one that is named
    ends = sorted([*at.values(), src.size] + [r[0] for r in table] + [r[1] for r in table])
    ends2 = sorted([*at2.values(), dst.size])
    after = lambda x, all: next(e for e in all if e > x)
    total = 0
    for name in at:
        o, p = at[name], at2[name]
        ok(o % PAGE == p % PAGE, f"{name}: the remainder of its offset")
        n, k = after(o, ends) - o, after(p, ends2) - p
        total += k
        if name in (("header", 80), ("header", 240), ("header", 144)):
            continue                    # descriptors and table: compared above
        ok(k >= n, f"{name}: cut short")
        for i in range(0, n, 1 << 25):
            m = min(1 << 25, n - i)
            ok(src.read(o + i, m) == dst.read(p + i, m), f"{name}: other bytes")
    ok(total == dst.size - min(at2.values()) and min(at2.values()) == min(at.values()), "the whole file")
    ok(sorted(at, key=at.get) == sorted(at2, key=at2.get), "the order of the tensors")
    print(f"  dense: {dst.size:,d} bytes, {len(at)} tensors as in the model")


def check_stores(model, stores, all_there=True):
    """stores: the paths of xs0 and xs1, or None"""
    src = File(model)
    h, _, _, table, _ = named(src)
    L, E, dim, edim = u32(h, 16), u32(h, 128), u32(h, 8), u32(h, 136)
    row = {2: 9, 3: 9, 4: 11}           # sixteenths of a byte a value
    entries = []
    for f, path in enumerate(stores):
        if path is None:
            continue
        s = File(path)
        magic, ver, num, layers, experts, size, gu_size, at, first, count, total, model_no = struct.unpack(
            "<8s6I5Q", s.read(0, 72))
        gu_all = {2 * edim * dim * row[t[2]] // 16 for t in table}
        dn_all = {dim * edim * row[t[3]] // 16 for t in table}
        ok((magic, ver, num, layers, experts) == (b"ASMXST1\0", 1, f, L, E), f"{path}: header")
        ok(gu_all == {gu_size} and dn_all == {size - gu_size}, f"{path}: bytes of an expert")
        ok(at == PAGE and first % 65536 == 0 and first >= at + 16 * L * E, f"{path}: offsets")
        ok(total == s.size == first + count * size, f"{path}: its size")
        ok(model_no == number(model), f"{path}: the model's number")
        ok(not any(s.read(72, at - 72)) and not any(s.read(at + 16 * L * E, first - at - 16 * L * E)),
           f"{path}: zeros between")
        t = np.frombuffer(s.read(at, 16 * L * E), "<u4").reshape(L * E, 4)
        ok(sorted(t[t[:, 0] > 0, 0]) == list(range(1, count + 1)), f"{path}: every place once")
        ok(sorted(t[:, 3]) == list(range(L * E)), f"{path}: the order of popularity")
        ok((np.argsort(t[t[:, 0] > 0, 0]) == np.argsort(t[t[:, 0] > 0, 3])).all(), f"{path}: places by popularity")
        for i in np.flatnonzero(t[:, 0]):
            l, e = divmod(int(i), E)
            gu, dn, tg, td, _ = table[l]
            a = src.read(gu + e * gu_size, gu_size)
            b = src.read(dn + e * (size - gu_size), size - gu_size)
            a = xs_plan.repack(np.frombuffer(a, np.uint8).reshape(2 * edim, -1), tg, dim).tobytes()
            b = xs_plan.repack(np.frombuffer(b, np.uint8).reshape(dim, -1), td, edim).tobytes()
            ok(s.read(first + (int(t[i, 0]) - 1) * size, size) == a + b, f"{path}: layer {l} expert {e}")
            ok((zlib.crc32(a), zlib.crc32(b)) == (t[i, 1], t[i, 2]), f"{path}: layer {l} expert {e}: CRC-32")
        entries.append(t)
        print(f"  {os.path.basename(path)}: {total:,d} bytes, {count} experts as NumPy repacks them")
    if len(entries) == 2:
        ok((entries[0][:, 1:] == entries[1][:, 1:]).all(), "the same CRCs and order in both tables")
    if all_there:
        ok((sum(t[:, 0] > 0 for t in entries) > 0).all(), "every expert is somewhere")


# ---------------------------------------------------------------------------
# the repack by its meaning
# ---------------------------------------------------------------------------

def asm_values(rows, kind, K):
    """asm rows (scripts/export_gguf_q4.py, export_gguf_moe.py) -> codes [M][K],
    scales and minimums [M][K / 32], d and dmin [M][K / 256] (fp16 bits)"""
    M, n = len(rows), K // 256
    b = rows[:, :K // 2].reshape(M, -1, 32)
    q = np.concatenate([b & 15, b >> 4], axis=2).reshape(M, K).astype(int)
    h = rows[:, K // 2:K // 2 + K // 16].reshape(M, n, 16)
    d, dm = (h[..., i].astype(int) | h[..., i + 1].astype(int) << 8 for i in (0, 2))
    if kind == 3:
        return q, h[..., 2:10].astype(np.int8).reshape(M, -1).astype(int), None, d, None
    bits = np.unpackbits(h[..., 12:16], axis=2, bitorder="little").reshape(M, n, 2, 8, 2)
    high = (bits[..., 0].astype(int) | bits[..., 1].astype(int) << 1) << 4              # [2: sc, m][8]
    sc = (h[..., 4:12] & 15).astype(int) | high[:, :, 0]
    m = (h[..., 4:12] >> 4).astype(int) | high[:, :, 1]
    if kind == 4:                       # byte b of part P: bits 2k, 2k + 1 for byte 16P + 4k + b of the pair
        x = rows[:, K // 2 + K // 16:].reshape(M, -1, 2, 4)
        five = np.empty((M, x.shape[1], 2, 32), int)
        for i in range(32):
            five[:, :, 0, i] = x[:, :, i // 16, i % 4] >> (2 * (i // 4 % 4)) & 1
            five[:, :, 1, i] = x[:, :, i // 16, i % 4] >> (2 * (i // 4 % 4) + 1) & 1
        q |= five.reshape(M, K) << 4
    return q, sc.reshape(M, -1), m.reshape(M, -1), d, dm


def kernel_values(data, kind, K, M):
    """the same from the kernels' rows, a value at a time as matmulq4.s and
    matmuliq.s say they lie"""
    n, pair = K // 256, 160 if kind == 4 else 128
    b = data.reshape(M // 4, n, 64 + 4 * pair)
    q = np.empty((M, K), int)
    sc, m = np.empty((M, 8 * n), int), np.zeros((M, 8 * n), int)
    d, dm = np.empty((M, n), int), np.zeros((M, n), int)
    for r in range(4):
        for v in range(256):
            p, sub, i = v // 64, v // 32 % 2, v % 32
            kg, byte = i // 4, i % 4
            at = 64 + pair * p + 16 * kg + 4 * r + byte
            code = b[:, :, at] >> (4 * sub) & 15
            if kind == 4:               # H0 for k-groups 0 .. 3, H1 for 4 .. 7
                fifth = b[:, :, 64 + pair * p + 128 + 16 * (kg // 4) + 4 * r + byte]
                code = code | (fifth >> (2 * (kg % 4) + sub) & 1) << 4
            q[r::4, v::256] = code
        for j in range(8):
            x = b[:, :, 4 * j + r]
            if kind == 3:
                sc[r::4, j::8] = x.astype(np.int8)
            else:
                sc[r::4, j::8] = x & 63
                m[r::4, j::8] = (x >> 6).astype(int) << 4 | b[:, :, 32 + 4 * (j % 4) + r] >> (4 * (j // 4)) & 15
        o = 32 if kind == 3 else 48
        d[r::4] = b[:, :, o + 2 * r].astype(int) | b[:, :, o + 1 + 2 * r].astype(int) << 8
        if kind != 3:
            dm[r::4] = b[:, :, 56 + 2 * r].astype(int) | b[:, :, 57 + 2 * r].astype(int) << 8
    return q, sc, m if kind != 3 else None, d, dm if kind != 3 else None


def check_repack():
    rng = np.random.default_rng(7)
    for kind, name in ((2, "Q4_K"), (3, "IQ4_XS"), (4, "Q5_K")):
        for M, K in ((8, 512), (4, 2048), (12, 256)):
            rows = rng.integers(0, 256, (M, xs_plan.row_bytes(kind, K)), np.uint8)
            if kind == 3:
                rows[:, K // 2:].reshape(M, -1, 16)[:, :, 10:] = 0
            out = xs_plan.repack(rows, kind, K)
            ok(out.size == rows.size, "the size stays")
            for x, y in zip(asm_values(rows, kind, K), kernel_values(out, kind, K, M)):
                ok((x is None) == (y is None) and (x is None or (x == y).all()), f"{name}: the same weights")
    print("  repack: the weights of the kernels' rows are those of the asm rows (Q4_K, IQ4_XS, Q5_K)")


# ---------------------------------------------------------------------------
# the programs
# ---------------------------------------------------------------------------

def run(cmd, status=0, says=None, stdin=None, **kw):
    r = subprocess.run([str(x) for x in cmd], input=stdin, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw)
    text = r.stdout.decode(errors="replace")
    if r.returncode != status or (says and says not in text):
        raise SystemExit(f"FAIL: {' '.join(map(str, cmd))}\nstatus {r.returncode}, {status} expected"
                         f"{f', and {says!r}' if says else ''}:\n{text}")
    ok(True, "")
    return text


def plan(*args, **kw):
    return run([sys.executable, os.path.join(ROOT, "scripts", "xs_plan.py"), *args], **kw)


SEND = [sys.executable, os.path.join(ROOT, "scripts", "xs_send.py")]


def stream(*args):
    return subprocess.run([*SEND, *args, "--rate", "0"], check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE).stdout


def files(prefix, which=("dense", "xs0", "xs1")):
    """--dense PREFIX.dense.asmbin ..."""
    names = {"dense": ".dense.asmbin", "xs0": ".xs0", "xs1": ".xs1"}
    return [x for f in which for x in ("--" + f, prefix + names[f])]


def pack(recipe, args, data, **kw):
    return run([*XSPACK, "--recipe", recipe, *args], stdin=data, **kw)


def flipped(data, at):
    b = bytearray(data)
    b[at] ^= 0x10
    return bytes(b)


def small(work):
    p = lambda name: os.path.join(work, name)
    check_repack()
    model = p("small.asmbin")
    # gate/up and down in all types, the sizes the same in every layer
    for i, types in enumerate([[(4, 2), (4, 3), (4, 3), (4, 2)], [(3, 4), (2, 4), (2, 4), (3, 4)]]):
        small_model(model, types, i)
        plan(model, p("s.xsr"), "--crcs", p(f"s{i}.crcs"))
        text = pack(p("s.xsr"), files(p("s")), stream(p("s.xsr"), model))
        ok("every CRC-32 right" in text, "the message")
        check_dense(model, None, p("s.dense.asmbin"))
        check_stores(model, [p("s.xs0"), p("s.xs1")])
    want = {f: open(p("s" + f), "rb").read() for f in (".dense.asmbin", ".xs0", ".xs1")}
    recipe = p("s.xsr")
    whole = stream(recipe, model)
    ok(len(whole) == 32 + struct.unpack_from("<Q", whole, 16)[0], "the stream's length")

    # NumPy's own files, the CRCs in several runs, the reads through the cache
    plan(model, p("n.xsr"), "--write", p("n"))
    ok(all(open(p("n" + f), "rb").read() == want[f] for f in want), "the files of --write")
    known = []
    for _ in range(3):
        plan(model, p("b.xsr"), "--budget", "1e-6", "--jobs", "1", status=3, says="the same command goes on")
        known.append(len(np.load(p("b.xsr.crcs"))["rec"]))
    ok(0 < known[0] < known[1] < known[2] and not os.path.exists(p("b.xsr")), "a part of the CRCs at a time")
    plan(model, p("b.xsr"), "--budget", "60")
    ok(open(p("b.xsr"), "rb").read() == open(recipe, "rb").read(), "the same recipe from the CRCs of several runs")
    ok(all(stream(recipe, model, "--io", x) == whole for x in ("drop", "cached")), "the same stream however it is read")
    for only in ("xs0", "xs1", "dense"):
        s = subprocess.run([*SEND, recipe, model, "--only", only, "--rate", "0"], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE)
        n = int(s.stderr.decode().split("; ")[-1].split()[0].replace(",", ""))
        t = np.frombuffer(open(recipe, "rb").read(), xs_plan.PIECE, u32(open(recipe, "rb").read(68), 64), 256)
        t = t[t["to"] >> xs_plan.FILES.index(only) & 1 == 1]
        gaps = 1 + int((t["at"][1:] != t["at"][:-1] + t["bytes"][:-1]).sum())
        ok(len(s.stdout) - 32 == t["bytes"].sum() and n <= len(s.stdout) + 2 * PAGE * gaps, f"{only}: {n} bytes read")
    t0 = time.time()
    s = subprocess.run([*SEND, recipe, model, "--rate", "5"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok(s.stdout == whole and time.time() - t0 > (len(whole) - (1 << 20)) / 5e6, "the limit on the speed")

    # one file after the other
    for f in ("xs0", "xs1", "dense"):
        pack(recipe, files(p("o"), [f]), stream(recipe, model, "--only", f))
    ok(all(open(p("o" + f), "rb").read() == want[f] for f in want), "files written one by one")
    pack(recipe, files(p("o"), ["xs1"]), whole)
    ok(open(p("o.xs1"), "rb").read() == want[".xs1"], "one file from the stream of all")

    # a file system without O_DIRECT (tmpfs before Linux 6.6)
    if os.path.isdir("/dev/shm"):
        shm = tempfile.mkdtemp(dir="/dev/shm")
        try:
            pack(recipe, files(os.path.join(shm, "s")), whole)
            ok(all(open(os.path.join(shm, "s" + f), "rb").read() == want[f] for f in want), "the files on a tmpfs")
            text = run([*XSPACK, "--verify", "--recipe", recipe, *files(os.path.join(shm, "s"))])
            print(f"  tmpfs: {'no O_DIRECT, ' if 'no O_DIRECT' in text else ''}the same files")
        finally:
            shutil.rmtree(shm)

    # reading back
    run([*XSPACK, "--verify", "--recipe", recipe, *files(p("s"))], says="model")
    run([*XSPACK, "--verify", *files(p("s"), ["xs0", "xs1"])], says="every CRC-32 right")
    run([*XSPACK, "--verify", *files(p("s"), ["dense"])], status=2)
    run([*XSPACK, "--verify", "--xs1", p("s.xs0")], status=1, says="not the header of this store")

    # streams that are not right: no file may end up with a header
    def refused(data, says, args=None, recipe=recipe):
        for f in want:
            if os.path.exists(p("x" + f)):
                os.remove(p("x" + f))
        pack(recipe, args or files(p("x")), data, status=1, says=says)
        for f in want:
            if os.path.exists(p("x" + f)):
                ok(not any(open(p("x" + f), "rb").read(PAGE)[:8]), "a file that was not finished has no magic")

    pieces = xs_plan.PIECE
    r = open(recipe, "rb").read()
    t = np.frombuffer(r, pieces, u32(r, 64), u64(r, 80))
    starts = 32 + np.cumsum(t["bytes"], dtype=np.int64) - t["bytes"]
    for part, name in ((0, "the model's bytes at"), (1, "gate/up"), (2, "down")):
        i = int(np.flatnonzero(t["part"] == part)[-1])
        for at in (0, int(t["bytes"][i]) - 1):
            refused(flipped(whole, int(starts[i]) + at), "damaged on the way")
            refused(flipped(whole, int(starts[i]) + at), name)
    refused(flipped(whole, 3), "not a stream")
    refused(flipped(whole, 9), "another recipe")
    refused(flipped(whole, 17), "not of the")
    for n in (0, 31):
        refused(whole[:n], "not a stream")
    for n in (32, 33, len(whole) // 2, len(whole) - 1):
        refused(whole[:n], f"ends after {n - 32} of")
    refused(whole + b"\0", "not of the")
    refused(stream(recipe, model, "--only", "xs0"), "nothing for dense file")
    refused(stream(recipe, model, "--only", "dense,xs1"), "nothing for xs0")
    # a recipe whose CRCs are of other rows than the program's: as a wrong repack
    bad = bytearray(r)
    i = int(np.flatnonzero(t["part"] == 2)[5])
    bad[u64(r, 80) + 64 * i + 36] ^= 1
    struct.pack_into("<I", bad, 12, zlib.crc32(bad[16:]))
    open(p("bad.xsr"), "wb").write(bad)
    data = bytearray(whole)
    data[8:12] = bad[12:16]
    refused(bytes(data), "repacked here", recipe=p("bad.xsr"))
    for at in (0, 8, 100, 300, len(r) - 1):
        open(p("bad.xsr"), "wb").write(flipped(r, at))
        refused(whole, "not a recipe", recipe=p("bad.xsr"))
        ok(subprocess.run([*SEND, p("bad.xsr"), model], stdout=subprocess.PIPE, stderr=subprocess.PIPE).returncode == 1,
           "xs_send.py: a damaged recipe")

    # the sender with a model that is not the recipe's
    m = open(model, "rb").read()
    for at, why in ((int(t["src"][-5]), "are not those of the recipe"), (17, "not the file")):
        open(p("other.asmbin"), "wb").write(flipped(m, at))
        s = subprocess.run([*SEND, recipe, p("other.asmbin")], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ok(s.returncode == 1 and why in s.stderr.decode(), f"xs_send.py: {why}")
    # a disk that is too small (a limit on the size of a file stands for it)
    import resource
    import signal

    def limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (1 << 20, 1 << 20))

    pack(recipe, files(p("x"), ["xs0"]), whole, status=1, says="no room", preexec_fn=limit)

    # files that went bad on the disk
    def damaged(f, at, says, how=("--recipe", recipe)):
        open(p("d" + f), "wb").write(at(want[f]) if callable(at) else flipped(want[f], at))
        run([*XSPACK, "--verify", *how, "--" + f.split(".")[1], p("d" + f)], status=1, says=says)

    first = u64(want[".xs0"], 40)
    size, gu = u32(want[".xs0"], 24), u32(want[".xs0"], 28)
    damaged(".dense.asmbin", 700, "the model's bytes at")
    damaged(".dense.asmbin", 505, "the bytes at 0 ")
    damaged(".dense.asmbin", len(want[".dense.asmbin"]) - 1, "DAMAGED, 1 parts")
    damaged(".dense.asmbin", lambda b: b[:-1], "bytes, the recipe has")
    for how in ((), ("--recipe", recipe)):
        damaged(".xs0", first, "gate/up: CRC-32", how)
        damaged(".xs0", first + gu - 1, "gate/up: CRC-32", how)
        damaged(".xs0", first + 3 * size + gu, "down: CRC-32", how)
        damaged(".xs1", len(want[".xs1"]) - 1, "down: CRC-32", how)
        damaged(".xs0", 4096 + 4, "gate/up: CRC-32" if not how else "the bytes at 4096", how)
        damaged(".xs0", lambda b: b[:-4096], "not the header" if not how else "the recipe has", how)
        damaged(".xs0", 1, "not the header" if not how else "the bytes at 0 ", how)
    damaged(".xs0", lambda b: b[:4096] + b[4112:4116] + b[4100:], "its table is damaged", ())

    # placements
    E, L = 16, 4
    order = [int(x) for x in np.random.default_rng(3).permutation(L * E)]
    for place, n0, n1 in (({"order": order, "xs0": 40, "xs1": "all"}, 40, 64),
                          ({"order": [[x // E, x % E] for x in order[:20]], "xs0": {"ranks": [[5, 30], [40, 45]]}},
                           30, 34),
                          ({"xs0": {"ids": [[3, 1], 7]}, "xs1": "none"}, 2, 0)):
        json.dump(place, open(p("place.json"), "w"))
        text = plan(model, p("p.xsr"), "--place", p("place.json"), "--crcs", p("s1.crcs"))
        ok(("experts are in no file" in text) == (n0 + n1 < 64), "a note on experts that are nowhere")
        pack(p("p.xsr"), files(p("p"), ["xs0", "xs1"][:1 + (n1 > 0)]), stream(p("p.xsr"), model, "--only",
                                                                            "xs0,xs1" if n1 else "xs0"))
        check_stores(model, [p("p.xs0"), p("p.xs1") if n1 else None], n0 + n1 >= 64)
        ok(u64(open(p("p.xs0"), "rb").read(72), 48) == n0, "how many are in xs0")
        ranks = np.frombuffer(open(p("p.xs0"), "rb").read(4096 + 1024)[4096:], "<u4").reshape(-1, 4)[:, 3]
        if "order" in place:
            ok([int(x) for x in np.argsort(ranks)][:20] == order[:20], "the order of the placement")
    json.dump({"order": [1, 1]}, open(p("place.json"), "w"))
    plan(model, p("p.xsr"), "--place", p("place.json"), status=1, says="twice")

    # an overlay: other dense rows, a flag in the header; make_overlay.py makes it
    h, _, _, table, at = named(File(model))
    b = bytearray(m)
    b[236] |= 16
    for name in (("v6", 0, 5), ("v6", 2, 8), ("v7", 3, 2), ("header", 272)):
        o = at[name]
        b[o + 100:o + 30000] = bytes(x ^ 1 for x in b[o + 100:o + 30000])
    open(p("other.asmbin"), "wb").write(b)
    make_overlay.make(model, p("other.asmbin"), p("s.ovl"))
    plan(model, p("v.xsr"), "--overlay", p("s.ovl"))
    data = stream(p("v.xsr"), model, "--overlay", p("s.ovl"))
    pack(p("v.xsr"), files(p("v")), data)
    check_dense(model, p("s.ovl"), p("v.dense.asmbin"))
    make_overlay.apply(model, p("s.ovl"), p("applied.asmbin"))
    ok(open(p("applied.asmbin"), "rb").read() == b, "make_overlay.py --apply")
    x, y = File(p("applied.asmbin")), File(model, p("s.ovl"))
    ok(x.read(0, x.size) == y.read(0, y.size), "the overlay as it is read here")
    ok(all(open(p("v" + f), "rb").read() == want[f] for f in (".xs0", ".xs1")), "the stores are those without it")
    run([*XSPACK, "--verify", "--recipe", p("v.xsr"), *files(p("v"))])
    s = subprocess.run([*SEND, p("v.xsr"), model], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok(s.returncode == 2 and b"--overlay" in s.stderr, "xs_send.py asks for the overlay")
    b[table[2][0] + 70000] ^= 1
    open(p("other.asmbin"), "wb").write(b)
    make_overlay.make(model, p("other.asmbin"), p("s.ovl"))
    plan(model, p("v.xsr"), "--overlay", p("s.ovl"), status=1, says="changes layer 2 experts' gate/up")


def piped(recipe, model, args, extra=(), cut=None, flip=None, only=None):
    """xs_send.py | xspack, with a byte of the stream changed or its end cut off
    on the way -> xspack's status and what it said"""
    cmd = [*SEND, recipe, model, "--rate", "0", "--io", "cached", *extra] + (["--only", only] if only else [])
    s = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    x = subprocess.Popen([*XSPACK, "--recipe", recipe, *args], stdin=s.stdout if cut is flip else subprocess.PIPE,
                         stderr=subprocess.PIPE)
    if cut is not flip:
        at = 0
        try:
            while cut is None or at < cut:
                b = s.stdout.read(1 << 20 if cut is None else min(1 << 20, cut - at))
                if not b:
                    break
                if flip is not None and at <= flip < at + len(b):
                    b = flipped(b, flip - at)
                x.stdin.write(b)
                at += len(b)
            x.stdin.close()
        except BrokenPipeError:
            pass
    s.stdout.close()
    text = x.stderr.read().decode()
    status = x.wait()
    s.wait()
    return status, text


def last_lines(text, n=4):
    return "".join(f"    {x}\n" for x in text.strip().split("\n")[-n:])


def real(model, overlay, work, keep, budget):
    p = lambda name: os.path.join(work, name)
    prefix = keep or p("real")
    recipe = prefix + ".xsr"
    t0 = time.time()
    print(plan(model, recipe, "--crcs", recipe + ".crcs", "--budget", budget), end="")
    print(f"  plan: {time.time() - t0:.0f} s", flush=True)
    t0 = time.time()
    status, text = piped(recipe, model, files(prefix))
    print(last_lines(text), end="")
    ok(status == 0, f"packed: status {status}")
    print(f"  pack: {time.time() - t0:.0f} s", flush=True)
    real_check(model, prefix)
    head = open(prefix + ".dense.asmbin", "rb").read(512)
    if not keep:                        # room for the next ones
        for name in files(prefix)[1::2]:
            os.remove(name)
    # a wrong byte and an early end, near the front to be quick about it
    size = u64(open(recipe, "rb").read(104), 96)
    for kw, says in (({"flip": 32 + 30000001}, "damaged on the way"),
                     ({"cut": 32 + 30000001}, "ends after 30000001 of")):
        status, text = piped(recipe, model, files(p("bad"), ["dense"]), only="dense", **kw)
        ok(status == 1 and says in text and os.path.getsize(p("bad.dense.asmbin")) == size, f"{kw}: {text}")
        ok(not any(open(p("bad.dense.asmbin"), "rb").read(512)), "no header")
        print(last_lines(text, 1), end="")
    os.remove(p("bad.dense.asmbin"))
    if overlay:
        print(plan(model, p("ov.xsr"), "--overlay", overlay, "--crcs", recipe + ".crcs"), end="")
        status, text = piped(p("ov.xsr"), model, files(p("ov"), ["dense"]), ("--overlay", overlay), only="dense")
        print(last_lines(text), end="")
        ok(status == 0, f"packed with the overlay: status {status}")
        check_dense(model, overlay, p("ov.dense.asmbin"))
        other = open(p("ov.dense.asmbin"), "rb").read(512)
        ok(u64(head, 504) == u64(other, 504), "the overlay leaves the model's number")
        run([*XSPACK, "--verify", "--recipe", p("ov.xsr"), *files(p("ov"), ["dense"])])
        os.remove(p("ov.dense.asmbin"))


def real_check(model, prefix):
    t0 = time.time()
    check_dense(model, None, prefix + ".dense.asmbin")
    check_stores(model, [prefix + ".xs0", prefix + ".xs1"])
    print(f"  compared: {time.time() - t0:.0f} s", flush=True)
    t0 = time.time()
    print(last_lines(run([*XSPACK, "--verify", "--recipe", prefix + ".xsr", *files(prefix)])), end="")
    print(f"  read back: {time.time() - t0:.0f} s", flush=True)


def sample(model, work):
    """one expert of every layer: a recipe without a dense file"""
    p = lambda name: os.path.join(work, name)
    m = xs_plan.Model(model)
    json.dump({"xs0": {"ids": [[l, (37 * l + 5) % m.experts] for l in range(m.layers)]}, "xs1": "none"},
              open(p("place.json"), "w"))
    q = xs_plan.Plan(m, xs_plan.Placement(m, p("place.json")), dense=False)
    ok(xs_plan.Crcs(None, m).fill(q), "the CRCs")
    open(p("sample.xsr"), "wb").write(q.recipe())
    q.report()
    pack(p("sample.xsr"), files(p("sample"), ["xs0"]), stream(p("sample.xsr"), model, "--io", "cached"))
    check_stores(model, [p("sample.xs0"), None], all_there=False)
    print(last_lines(run([*XSPACK, "--verify", *files(p("sample"), ["xs0"])])), end="")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work", default=os.path.join(ROOT, "build", "xs_pack_check"), help="for files that go again")
    ap.add_argument("--model", help="a real .asmbin v7")
    ap.add_argument("--overlay", help="an overlay of it, for the dense file once more")
    ap.add_argument("--keep", metavar="PREFIX", help="leave the files of --model there")
    ap.add_argument("--compare", metavar="PREFIX", help="with --model: check files that are there already")
    ap.add_argument("--sample", action="store_true", help="with --model: one expert of every layer")
    ap.add_argument("--budget", default="0", help="seconds for the CRCs of --model (xs_plan.py --budget)")
    a = ap.parse_args()
    made = not os.path.isdir(a.work)
    os.makedirs(a.work, exist_ok=True)
    work = os.path.join(a.work, f"check-{os.getpid()}")
    os.mkdir(work)
    try:
        if not a.model:
            small(work)
        elif a.sample:
            sample(a.model, work)
        elif a.compare:
            real_check(a.model, a.compare)
        else:
            real(a.model, a.overlay, work, a.keep, a.budget)
    finally:
        shutil.rmtree(work)
        if made:
            os.rmdir(a.work)
    print(f"PASS: {passed} checks")


if __name__ == "__main__":
    main()
