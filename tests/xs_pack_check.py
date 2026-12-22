#!/usr/bin/env python3
"""
Check of the way from a Qwen4 .asmbin v7 to the files of a board with less
memory: scripts/xs_plan.py (the recipe), scripts/xs_send.py (the stream) and
aarch64/xspack.s (the files), against docs/DESIGN.ru.md.

  AS=.. LD=.. sh aarch64/build_xspack.sh
  QEMU=qemu-aarch64-static python3 tests/xs_pack_check.py [--work DIR]
      a small model made here (random weights, all three types of experts), in
      a minute or more by the disk. --only files: the files, an overlay, the
      rules of a placement, and what must be refused: a stream with a wrong
      byte, one that ends early or late, one of another recipe, damaged files.
      --only disk: how the disk is treated: the size of a request and the pace
      (--io, --rate) by QEMU's list of the system calls; several files read
      back in one go, every byte of the dense file; the room that is left
      (--leave), to the block on file systems made for it (unshare); a disk
      that fails (strace)
  ... --model FILE.asmbin [--split parts] [--overlay FILE.ovl] [--keep PREFIX]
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
same remainder by 4096; the parts of the experts one after the other by
popularity, each as the NumPy repack of the model's rows gives it. That repack
is checked by its meaning: the weights read from the kernels' layout are those
of the rows it came from.
"""

import argparse
import collections
import hashlib
import json
import os
import re
import shutil
import signal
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
    """stores: the paths of xs0 and xs1, or None -> the experts (layer * E +
    expert) whose [gate/up, down] rows each has, and all by popularity"""
    src = File(model)
    h, _, _, table, _ = named(src)
    L, E, dim, edim = u32(h, 16), u32(h, 128), u32(h, 8), u32(h, 136)
    row = {2: 9, 3: 9, 4: 11}           # sixteenths of a byte a value
    entries, have = [], [[set(), set()], [set(), set()]]
    for f, path in enumerate(stores):
        if path is None:
            continue
        s = File(path)
        magic, ver, num, layers, experts, size, gu_size, at, first, count, total, model_no = struct.unpack(
            "<8s6I5Q", s.read(0, 72))
        gu_all = {2 * edim * dim * row[t[2]] // 16 for t in table}
        dn_all = {dim * edim * row[t[3]] // 16 for t in table}
        ok((magic, ver, num, layers, experts) == (b"ASMXST1\0", 2, f, L, E), f"{path}: header")
        ok(gu_all == {gu_size} and dn_all == {size - gu_size}, f"{path}: bytes of an expert")
        ok(at == PAGE and first % 65536 == 0 and first >= at + 32 * L * E, f"{path}: offsets")
        ok(total == s.size, f"{path}: its size")
        ok(model_no == number(model), f"{path}: the model's number")
        ok(not any(s.read(72, at - 72)) and not any(s.read(at + 32 * L * E, first - at - 32 * L * E)),
           f"{path}: zeros between")
        t = np.frombuffer(s.read(at, 32 * L * E), "<u4").reshape(L * E, 8)
        ok(not t[:, 5:].any(), f"{path}: zeros in the table")
        ok(sorted(t[:, 4]) == list(range(L * E)), f"{path}: the order of popularity")
        # the parts by popularity, one right after the other, down after gate/up
        end = first
        for i in np.argsort(t[:, 4]):
            l, e = divmod(int(i), E)
            gu, dn, tg, td, _ = table[l]
            for part, where, n, kind, rows in ((0, gu, gu_size, tg, 2 * edim), (1, dn, size - gu_size, td, dim)):
                if not t[i, part]:
                    continue
                name = f"{path}: layer {l} expert {e} {('gate/up', 'down')[part]}"
                ok(int(t[i, part]) * PAGE == end, f"{name}: its place")
                b = np.frombuffer(src.read(where + e * n, n), np.uint8).reshape(rows, -1)
                b = xs_plan.repack(b, kind, (dim, edim)[part]).tobytes()
                ok(s.read(end, n) == b, name)
                ok(zlib.crc32(b) == t[i, 2 + part], f"{name}: CRC-32")
                end += n
                have[f][part].add(int(i))
        gus, dns = len(have[f][0]), len(have[f][1])
        ok(end == total and gus + dns == count, f"{path}: nothing after its parts, {count} of them")
        entries.append(t)
        print(f"  {os.path.basename(path)}: {total:,d} bytes, {gus} gate/up and {dns} down as NumPy repacks them")
    if len(entries) == 2:
        ok((entries[0][:, 2:] == entries[1][:, 2:]).all(), "the same CRCs and order in both tables")
    if all_there:
        ok((sum(t[:, :2] > 0 for t in entries) > 0).all(), "every part is somewhere")
    return have, [int(x) for x in np.argsort(entries[0][:, 4])]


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
    for how in ("drop", "cached"):
        ok(stream(recipe, model, "--io", how) == whole, "the same stream however it is read")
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
    # a recipe of stores in the format before this one
    old = bytearray(r)
    for i in range(u32(r, 72)):
        o = u64(r, 88) + 32 * i
        if u32(r, o) and not u64(r, o + 8):
            a, n = u64(r, o + 24), u64(r, o + 16)
            struct.pack_into("<I", old, a + 8, 1)
            struct.pack_into("<I", old, o + 4, zlib.crc32(old[a:a + n]))
    struct.pack_into("<I", old, 12, zlib.crc32(old[16:]))
    open(p("bad.xsr"), "wb").write(old)
    refused(whole, "stores of another version", recipe=p("bad.xsr"))
    ok(not any(os.path.exists(p("x" + f)) for f in want), "no file is touched")
    run([*XSPACK, "--verify", "--recipe", p("bad.xsr"), *files(p("s"))], status=1, says="stores of another version")
    for at in (0, 8, 100, 300, len(r) - 1):
        open(p("bad.xsr"), "wb").write(flipped(r, at))
        refused(whole, "not a recipe", recipe=p("bad.xsr"))
        s = subprocess.run([*SEND, p("bad.xsr"), model], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ok(s.returncode == 1, "xs_send.py: a damaged recipe")

    # the sender with a model that is not the recipe's
    m = open(model, "rb").read()
    for at, why in ((int(t["src"][-5]), "are not those of the recipe"), (17, "not the file")):
        open(p("other.asmbin"), "wb").write(flipped(m, at))
        s = subprocess.run([*SEND, recipe, p("other.asmbin")], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ok(s.returncode == 1 and why in s.stderr.decode(), f"xs_send.py: {why}")
    # a disk that is too small (a limit on the size of a file stands for it)
    import resource

    def limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (1 << 20, 1 << 20))

    pack(recipe, files(p("x"), ["xs0"]), whole, status=1, says="no room", preexec_fn=limit)

    # files that went bad on the disk
    def damaged(f, at, says, how=("--recipe", recipe), of=want):
        """at: the byte that is wrong, or what makes the file from the right one"""
        open(p("d" + f), "wb").write(at(of[f]) if callable(at) else flipped(of[f], at))
        run([*XSPACK, "--verify", *how, "--" + f.split(".")[1], p("d" + f)], status=1, says=says)

    damaged(".dense.asmbin", 700, "the model's bytes at")
    damaged(".dense.asmbin", 505, "the bytes at 0 ")
    damaged(".dense.asmbin", len(want[".dense.asmbin"]) - 1, "DAMAGED, 1 parts")
    damaged(".dense.asmbin", lambda b: b[:-1], "bytes, the recipe has")
    plan(model, p("q.xsr"), "--split", "parts", "--crcs", p("s1.crcs"))
    pack(p("q.xsr"), files(p("q")), stream(p("q.xsr"), model))
    parts = {f: open(p("q" + f), "rb").read() for f in (".dense.asmbin", ".xs0", ".xs1")}
    ok(parts[".dense.asmbin"] == want[".dense.asmbin"], "one dense file for every placement")
    for of, rec in ((want, recipe), (parts, p("q.xsr"))):
        first = u64(of[".xs0"], 40)
        size, gu = u32(of[".xs0"], 24), u32(of[".xs0"], 28)
        step = size if of is want else gu
        for how in ((), ("--recipe", rec)):
            bad = lambda f, at, says: damaged(f, at, says, how, of)
            table = "its table is damaged" if not how else "the bytes at 4096"
            head = "not the header" if not how else "the bytes at 0 "
            bad(".xs0", first, "gate/up: CRC-32")
            bad(".xs0", first + gu - 1, "gate/up: CRC-32")
            bad(".xs0", first + 3 * step + 5, "gate/up: CRC-32")
            if of is want:
                bad(".xs0", first + 3 * size + gu, "down: CRC-32")
            bad(".xs1", len(of[".xs1"]) - 1, "down: CRC-32")
            bad(".xs0", 4096 + 8, "gate/up: CRC-32" if not how else table)
            bad(".xs0", lambda b: b[:-4096], "not the header" if not how else "the recipe has")
            for at in (1, 8, 12, 20, 32, 40, 56):       # (20: 16 experts become 0)
                bad(".xs0", at, head)
            for at in (16, 25, 29, 48):         # layers, bytes, how many parts: the table is not of these
                if at != 25 or of is want or how:       # (gate/up alone say nothing of an expert's bytes)
                    bad(".xs0", at, "its table is damaged" if not how else head)
            for f, part in ((".xs0", 0), (".xs1", 1)):  # the table, u32 [64][8]
                t = np.frombuffer(of[f][4096:6144], "<u4").reshape(64, 8)
                i, j = (int(x) for x in np.flatnonzero(t[:, part])[:2])
                absent = [(int(k), q) for k, q in np.argwhere(t[:, :2] == 0)][:2]

                def other(*new):        # with these [entry, u32 of it, value]
                    x = t.copy()
                    for k, q, value in new:
                        x[k, q] = value
                    ok((x != t).any(), "another table")
                    bad(f, lambda b: b[:4096] + x.tobytes() + b[6144:], table)

                other([i, part, t[j, part]])                                    # two at one place
                other([i, part, t[i, part] + 1])
                other([i, part, 0])                                             # not there, but it is
                for k, q in absent:                                             # there, but it is not
                    other([k, q, t[i, part]])
                    other([k, q, len(of[f]) // PAGE])
                other([i, part, t[j, part]], [j, part, t[i, part]])             # not by popularity
                other([i, 4, t[j, 4]], [j, 4, t[i, 4]])
                other([i, 4, t[j, 4]])                                          # two of one rank
                other([i, 4, 64])
                for q in (5, 6, 7):                                             # not zeros
                    other([63, q, 1])

    # placements: whole experts, then their parts
    E, L = 16, 4
    order = [int(x) for x in np.random.default_rng(3).permutation(L * E)]
    by_default = [l * E + e for e in range(E) for l in range(L)]
    some = order[:20] + [x for x in by_default if x not in order[:20]]
    o, every, none = lambda a, b: set(order[a:b]), set(order), set()
    for place, args, has in (
            ({"order": order, "xs0": 40, "xs1": "all"}, (), [[o(0, 40), o(0, 40)], [every, every]]),
            ({"order": [[x // E, x % E] for x in some[:20]], "xs0": {"ranks": [[5, 30], [40, 45]]}}, (),
             [[set(some[5:30] + some[40:45])] * 2, [set(some[:5] + some[30:40] + some[45:])] * 2]),
            ({"xs0": {"ids": [[3, 1], 7]}, "xs1": "none"}, (), [[{49, 7}, {49, 7}], [none, none]]),
            ({"order": order}, ("--split", "parts"), [[every, none], [none, every]]),
            ({"order": order, "xs0": 3, "xs1": "all"}, ("--split", "parts"), [[every, none], [none, every]]),
            ({"order": order}, ("--split", "experts", "--xs0", "10"), [[o(0, 10)] * 2, [o(10, 64)] * 2]),
            # a file with the gate/up of all experts and the down of some
            ({"order": order, "xs0": {"gate_up": "all", "down": 20}}, (), [[every, o(0, 20)], [none, o(20, 64)]]),
            ({"order": order, "xs0": {"gate_up": 40, "down": {"ranks": [[30, 50]]}},
              "xs1": {"gate_up": "rest", "down": "all"}}, (), [[o(0, 40), o(30, 50)], [o(40, 64), every]]),
            ({"order": order, "xs0": {"gate_up": "none", "down": {"ids": [5, 6, 7]}},
              "xs1": {"gate_up": 10, "down": "none"}}, (), [[none, {5, 6, 7}], [o(0, 10), none]])):
        json.dump(place, open(p("place.json"), "w"))
        sizes = plan(model, "--sizes", "--place", p("place.json"), *args)
        text = plan(model, p("p.xsr"), "--place", p("place.json"), "--crcs", p("s1.crcs"), *args)
        ok(text.startswith(sizes), "--sizes says the same")
        whole_model = all(has[0][i] | has[1][i] == every for i in (0, 1))
        ok(("are in no file" in text) != whole_model, "a note on parts that are nowhere")
        which = [f for f, x in zip(("xs0", "xs1"), has) if x[0] or x[1]]
        pack(p("p.xsr"), files(p("p"), which), stream(p("p.xsr"), model, "--only", ",".join(which)))
        have, ranks = check_stores(model, [p("p." + f) if f in which else None for f in ("xs0", "xs1")], whole_model)
        ok(have == has, f"which parts are where: {place} {args}")
        given = {0: by_default, 20: some, 64: order}[len(place.get("order", ()))]
        ok(ranks == given, "the order of the placement")
        for how in ((), ("--recipe", p("p.xsr"))):
            text = run([*XSPACK, "--verify", *how, *files(p("p"), which)])
            for f, x in zip(("xs0", "xs1"), has):
                ok(f not in which or f"p.{f}: {len(x[0])} gate/up, {len(x[1])} down, " in text, "--verify counts them")
    for place, says in (({"order": [1, 1]}, "twice"), ({"xs0": "rest"}, "a rule that is none"),
                        ({"xs0": {"gate_up": 3}}, "a rule that is none"), ({"xs0": 65}, "a rule that is none"),
                        ({"xs0": {"gate_up": {"gate_up": 1, "down": 1}, "down": 1}}, "a rule that is none"),
                        ({"xs0": True}, "a rule that is none"), ({"xs2": 1}, "unknown keys")):
        json.dump(place, open(p("place.json"), "w"))
        plan(model, p("p.xsr"), "--place", p("place.json"), status=1, says=says)
    plan(model, p("p.xsr"), "--split", "parts", "--xs0", "5", status=2, says="not with --xs0")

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


# ---------------------------------------------------------------------------
# how the disk is treated: --io, --rate, --leave
# ---------------------------------------------------------------------------

NAMES = (".dense.asmbin", ".xs0", ".xs1")
Call = collections.namedtuple("Call", "name path direct n off flags at")
ARGUMENTS = {"pread64": (2, 3, 3), "pwrite64": (2, 3, 3), "sync_file_range": (2, 1, 3), "fadvise64": (2, 1, 3)}


def traced(args, data=None, stop=None):
    """xspack under QEMU's -strace -> its calls to do with files; at: what the
    clock said, in ns, when it was last asked. stop: (requests, seconds), after
    so many reads the program is held up for so long."""
    with tempfile.TemporaryFile() as out:
        x = subprocess.Popen([XSPACK[0], "-strace", *XSPACK[1:], *map(str, args)], stderr=out,
                             stdin=subprocess.DEVNULL if data is None else subprocess.PIPE)
        if stop:
            while x.poll() is None and os.pread(out.fileno(), 1 << 24, 0).count(b"pread64(") < stop[0]:
                time.sleep(0.01)
            x.send_signal(signal.SIGSTOP)
            time.sleep(stop[1])
            x.send_signal(signal.SIGCONT)
        x.communicate(data)
        out.seek(0)
        text = out.read().decode(errors="replace")
    ok(x.returncode == 0, f"xspack {args}: status {x.returncode}: {text[-2000:]}")
    calls, fds, at = [], {}, 0
    for m in re.finditer(r"^\d+ (\w+)\((.*?)\) = (-?\d+)\b(.*)", text, re.M):
        name, inside, result = m[1], m[2].split(","), int(m[3])
        if name == "clock_gettime":
            at = sum(int(x) * k for x, k in zip(re.findall(r"tv_n?sec = (\d+)", m[4]), (10 ** 9, 1)))
        elif name == "openat" and result >= 0:
            fds[result] = inside[1].strip('"'), "O_DIRECT" in inside[2]
        elif name in ARGUMENTS:
            calls.append(Call(name, *fds[int(inside[0])], *(int(inside[i]) for i in ARGUMENTS[name]), at))
    ok(at and calls, "a list of the calls that this test can read")
    return calls


def once(runs, end):
    """each byte before end is in one of the [(offset, bytes)]"""
    at = 0
    for off, n in sorted(runs):
        if off != at:
            return False
        at += n
    return at == end


def of_recipe(path, f):
    """[(offset, bytes)] in file f of the pieces and of the ready-made bytes"""
    r = open(path, "rb").read()
    t = np.frombuffer(r, xs_plan.PIECE, u32(r, 64), u64(r, 80))
    t = t[t["to"] >> f & 1 == 1]
    b = [struct.unpack_from("<IIQQ", r, u64(r, 88) + 32 * i) for i in range(u32(r, 72))]
    return [(int(o), int(n)) for o, n in zip(t["dst"][:, f], t["bytes"])], [(o, n) for g, _, o, n in b if g == f]


def gentle(work):
    p = lambda name: os.path.join(work, name)
    model, recipe = p("small.asmbin"), p("g.xsr")
    small_model(model, [(4, 2), (4, 3), (4, 3), (4, 2)], 1)
    plan(model, recipe, "--split", "parts", "--write", p("g"))          # NumPy's own files
    want = {f: open(p("g" + f), "rb").read() for f in NAMES}
    whole = stream(recipe, model)
    shm = tempfile.mkdtemp(dir="/dev/shm") if os.path.isdir("/dev/shm") else tempfile.mkdtemp(dir=work)
    try:
        if len(XSPACK) > 1:
            requests(recipe, whole, want, work, shm)
            pace(recipe, os.path.join(work, "w"))
        else:
            print("  not checked: the requests and their pace (QEMU's -strace shows them)")
    finally:
        shutil.rmtree(shm)
    numbers = lambda *a, mode: run([*XSPACK, *mode, "--recipe", recipe, *files(p("x"), ["xs1"]), *a], 2, "usage", b"")
    for a in (["--io", x] for x in ("0", "3", "6", "4100", "5000", "-4", "4k", "", "18014398509481988")):
        numbers(*a, mode=[])
        numbers(*a, mode=["--verify"])
    for a in (["--io"], ["--leave"], ["--leave", "-1"], ["--leave", "1G"], ["--leave", str(1 << 64)], ["--rate", "5"]):
        numbers(*a, mode=[])
    for a in (["--rate"], ["--rate", "1.5"], ["--rate", "-1"], ["--rate", "18446744073710"], ["--leave", "5"]):
        numbers(*a, mode=["--verify"])

    # several files in one go, each of them to its end
    pack(recipe, files(p("w")), whole)
    said = lambda f, good: f"w{f}: " + ("DAMAGED, 1 parts" if not good else "")
    how = ["--verify", "--recipe", recipe, "--io", "1024", "--rate", "100"]
    for which in (["dense", "xs1"], ["dense", "xs0", "xs1"]):
        mine = [f for f in NAMES if f.split(".")[1] in which]
        for bad in [()] + [(f,) for f in mine] + [tuple(mine)]:
            for f in mine:
                open(p("w" + f), "wb").write(flipped(want[f], len(want[f]) * 2 // 3) if f in bad else want[f])
            text = run([*XSPACK, *how, *files(p("w"), which)], status=1 if bad else 0)
            for f in mine:
                ok(said(f, f not in bad) in text, f"{f} of {which} with {bad} damaged: {text}")
            ok(text.count("every CRC-32 right") == len(mine) - len(bad), f"{which}, {bad} damaged: {text}")
    # the recipe has a CRC-32 for each byte of the dense file
    pieces, blobs = of_recipe(recipe, 0)
    ok(once(pieces + blobs, len(want[".dense.asmbin"])), "pieces and tables are all of the dense file")
    for off, n in pieces + blobs:
        for at in {off, off + n - 1}:
            open(p("d.dense.asmbin"), "wb").write(flipped(want[".dense.asmbin"], at))
            run([*XSPACK, "--verify", "--recipe", recipe, *files(p("d"), ["dense"])], 1, "DAMAGED, 1 parts")
    print(f"  dense: a wrong byte at either end of its {len(pieces)} pieces and {len(blobs)} tables is found")

    # the room on this disk: what is kept for root is none
    def refused(says, *a, which=("dense", "xs1"), left=()):
        pack(recipe, [*files(p("x"), which), *a], whole, status=1, says=says)
        there = [f for f in os.listdir(work) if f.startswith("x.")]
        ok(there == list(left), f"files made or left: {there}")

    v = os.statvfs(work)
    users, root = v.f_bavail * v.f_frsize, v.f_bfree * v.f_frsize
    refused(f"no room on its file system: {blocks(want, 0, 2) * PAGE} bytes to write", "--leave", 2 * root)
    if root - users > 1 << 32:
        refused("no room on its file system", "--leave", (users + root) // 2)
        print(f"  --leave: {(root - users) / 1e9:.0f} GB of this disk are root's alone and do not count")
    else:
        print("  not checked: --leave where a part of the disk is root's alone")
    two = files(p("x"), ["dense", "xs1"])
    pack(recipe, [*two, "--leave", users // 2], whole)
    ok(all(open(p("x" + f), "rb").read() == want[f] for f in (NAMES[0], NAMES[2])), "the files with --leave")
    for name in two[1::2]:
        os.remove(name)

    def told(what):                     # strace answers in the kernel's place
        return ["strace", "-f", "-o", os.devnull, "-e", "inject=" + what]

    def told_room(free, users):         # another struct statfs: so many blocks for root, for users
        st = struct.pack("<15q", 0xef53, PAGE, 1 << 24, free, users, 1 << 20, 1 << 19, 0, 255, PAGE, *[0] * 5)
        return told(f"statfs:poke_exit=@arg2={st.hex()}")

    if shutil.which("strace") and not subprocess.run([*told_room(1, 1), "true"], stderr=subprocess.DEVNULL).returncode:
        n = blocks(want, 0, 2)
        no = "no room on its file system"
        for free, users, says in ((9 * n, n - 1, no), (9 * n, n, None),             # makes the files
                                  (9 * n, 0, no), (1, 0, no), (0, 0, None), (9 * n, 1, None)):
            run([*told_room(free, users), *XSPACK, "--recipe", recipe, *two], 1 if says else 0, says, whole)
            ok(all(os.path.exists(x) for x in two[1::2]) == (says is None or users == 0), "files made or left")
        print("  room: what root has left does not count, nor what the old files would give back to it")
        # a disk that fails: the request or fsync tells it, and no header goes in
        run([*told("pread64:error=EIO:when=40"), *XSPACK, "--verify", "--recipe", recipe, *two, "--io", "64"], 1,
            "errno 5")
        for call in ("pwrite64:error=EIO:when=3", "sync_file_range:error=EIO:when=3", "fsync:error=EIO:when=1"):
            run([*told(call), *XSPACK, "--recipe", recipe, *two, "--io", "1024"], 1, "errno 5", whole)
            ok(not any(open(two[1], "rb").read(8)), f"{call}: no header")
        for name in two[1::2]:
            os.remove(name)
        print("  a disk that fails at a read, a write, a wait for one or at the end: told, and no header")
    else:
        print("  not checked: a file system that has room for root alone, a disk that fails (strace 5.11)")

    # names: a link, a directory that is not there, no directory at all
    os.symlink("nowhere", p("x.xs1"))
    refused("a link to a file that is not there", which=["dense", "xs1"], left=["x.xs1"])
    ok(not os.path.exists(p("nowhere")), "nothing made behind the link")
    open(p("nowhere"), "wb").close()
    pack(recipe, files(p("x"), ["xs1"]), whole)
    ok(open(p("nowhere"), "rb").read() == want[".xs1"] and os.path.islink(p("x.xs1")), "through a link to a file")
    os.remove(p("x.xs1"))
    pack(recipe, files(p("no/x"), ["xs1"]), whole, status=1, says="no/x.xs1: errno 2")
    pack(os.path.abspath(recipe), files("x", ["xs1"]), whole, cwd=work)
    ok(open(p("x.xs1"), "rb").read() == want[".xs1"], "a name without a directory")

    # file systems of a few blocks more or less
    open(p("g.stream"), "wb").write(whole)
    os.mkdir(p("a"))
    alone = ["unshare", "-Urm"]
    if shutil.which("unshare") and not subprocess.run([*alone, "mount", "-t", "tmpfs", "none", p("a")],
                                                      stderr=subprocess.DEVNULL).returncode:
        text = run([*alone, sys.executable, os.path.abspath(__file__), "--room", os.path.abspath(work)], says="PASS")
        for _ in range(int(text.split("PASS: ")[1].split()[0])):
            ok(True, "")
        print("  room: right to the block, on one file system and on two")
    else:
        print("  not checked: file systems that the files just fit in (unshare -Urm)")


def requests(recipe, whole, want, disk, shm):
    """the sizes of the requests to the disk, and what is waited for"""
    largest = max(n for i in range(3) for _, n in of_recipe(recipe, i)[0])
    for place, kib in ((disk, 0), (disk, 64), (disk, 1000), (shm, 0), (shm, 4), (shm, 12), (shm, 4096)):
        limit = ["--io", kib] if kib else []
        prefix = os.path.join(place, "w")
        for step in ("write", "read"):
            args = ["--recipe", recipe, *files(prefix), *limit]
            calls = traced(args, whole) if step == "write" else traced(["--verify", *args])
            name = "pwrite64" if step == "write" else "pread64"
            here = f"--io {kib}, {step} in {place}"
            moved = [c for c in calls if c.name in ("pread64", "pwrite64")]
            if kib:                     # no larger, and in no more pages than that
                io = kib << 10
                ok(all(c.n <= io and c.off // io == (c.off + c.n - 1) // io for c in moved), f"{here}: requests")
                ok(max(c.n for c in moved if c.name == name) >= min(io, largest), f"{here}: no smaller than need be")
            for i, f in enumerate(NAMES):
                mine = [(c.off, c.n) for c in moved if c.path == prefix + f]
                pieces, blobs = of_recipe(recipe, i)
                ok(max(n for _, n in blobs) > (12 << 10) * (i > 0), "a table that a small --io cuts")
                if step == "read":
                    pages = {k for off, n in mine for k in range(off // PAGE, (off + n) // PAGE)}
                    ok(pages == set(range(-(-len(want[f]) // PAGE))), f"{here}: all of {f}")
                    continue
                ok(open(prefix + f, "rb").read() == want[f], f"{here}: {f}")
                ok(once(mine, len(want[f])), f"{here}: {f}, each byte once")
                ok(kib or sorted(mine) == sorted(pieces + blobs), f"{here}: {f}, whole pieces")
                ok(mine[-1][0] == 0 and all(off for off, _ in mine[:-1]), f"{here}: {f}, its header last")
            # through the page cache: on the disk before the next request; read without what lies ahead
            for c, d in zip(calls, calls[1:] + [None]):
                if c.name == "pwrite64" and not c.direct:
                    ok(d == c._replace(name="sync_file_range", flags=7 if kib else 2), f"{here}: {c}, then {d}")
            cached = {c.path for c in moved if not c.direct and c.name == "pread64"}
            ok(recipe in cached and all(any(c.name == "fadvise64" and c.path == x and c.flags == 1 for c in calls)
                                        == bool(kib) for x in cached), f"{here}: nothing read ahead")
        n = sum(c.name == name for c in calls)
        print(f"  {here.split(',')[0] if kib else 'no --io'}, {'disk' if place == disk else 'tmpfs'}: "
              f"{n} requests to read the files back, {max(c.n for c in moved):,d} bytes at most")


def pace(recipe, prefix):
    """--rate by the program's own clock, just before each request"""
    for rate, limit, stop in ((8, ["--io", "128"], None), (20, [], None), (8, ["--io", "128"], (20, 1.2))):
        calls = traced(["--verify", "--recipe", recipe, *files(prefix), "--rate", rate, *limit], stop=stop)
        calls = [c for c in calls if c.name == "pread64"]
        t, n = np.array([[c.at, c.n] for c in calls]).T
        due = (np.cumsum(n) - n) * 1000 // rate                         # ns from the first request on
        late = t - t[0] - due
        ok((late >= 0).all(), f"--rate {rate}: {-late.min() / 1e9} s too early")
        burst = int((np.maximum.accumulate(late) - late).max())
        ok(burst <= 250000000 + 1, f"--rate {rate}: {burst / 1e9} s of a delay are made up for")
        took, least = (t[-1] - t[0]) / 1e9, due[-1] / 1e9
        if stop:
            ok(np.diff(t).max() > (stop[1] - 0.1) * 1e9, "it was held up")
            ok(took > least + stop[1] - 0.35, "the time is not won back")
        else:
            ok(took < 1.5 * least + 3, f"--rate {rate}: {took:.2f} s, {least:.2f} would do")
        print(f"  --rate {rate}{f', held up for {stop[1]} s' if stop else ''}: {n.sum():,d} bytes in {took:.3f} s, "
              f"{least:.3f} at least; {burst / 1e9:.3f} s made up for")


def blocks(want, *which):
    return sum(-(-len(want[NAMES[i]]) // PAGE) for i in which)


def room(work):
    """--leave on file systems of an exact size: run by gentle in a mount
    namespace of its own"""
    p = lambda name: os.path.join(work, name)
    want = {f: open(p("g" + f), "rb").read() for f in NAMES}
    whole = open(p("g.stream"), "rb").read()
    os.makedirs(p("b"), exist_ok=True)

    def fresh(**size):                  # blocks
        for d, n in size.items():
            subprocess.run(["umount", p(d)], stderr=subprocess.DEVNULL)
            subprocess.run(["mount", "-t", "tmpfs", "-o", f"size={4 * n}k", "none", p(d)], check=True)
            ok(os.statvfs(p(d)).f_bavail == n and not os.listdir(p(d)), "a file system of this size")

    def fits(leave, dense, xs1, says=None):
        """dense and xs1: the directories"""
        before = {d: {f: open(os.path.join(p(d), f), "rb").read() for f in os.listdir(p(d))} for d in {dense, xs1}}
        pack(p("g.xsr"), ["--dense", p(dense + "/f.dense"), "--xs1", p(xs1 + "/f.xs1"), "--leave", str(leave)], whole,
             status=1 if says else 0, says=says)
        if says:
            for d, was in before.items():
                ok(was == {f: open(os.path.join(p(d), f), "rb").read() for f in os.listdir(p(d))}, f"{d} as it was")
        else:
            ok(open(p(dense + "/f.dense"), "rb").read() == want[NAMES[0]]
               and open(p(xs1 + "/f.xs1"), "rb").read() == want[NAMES[2]], "the files")
            ok(os.statvfs(p(dense)).f_bavail * PAGE >= leave, "what is left")

    d, x = blocks(want, 0), blocks(want, 2)
    ok(d != x, "files of two sizes")
    no = "no room on its file system"
    fresh(a=d + x + 5)
    fits(5 * PAGE + 1, "a", "a", f"{no}: {(d + x) * PAGE} bytes to write, {(d + x + 5) * PAGE} free for users, 0 ")
    fits(5 * PAGE, "a", "a")
    ok(os.statvfs(p("a")).f_bavail == 5, "it is full but for --leave")
    fits(5 * PAGE, "a", "a")            # in place of the files that are there
    fits(5 * PAGE + 1, "a", "a", f"{5 * PAGE} free for users, {(d + x) * PAGE} more when the old files are emptied")
    fresh(a=d + x)
    fits(0, "a", "a")
    fresh(a=d + x - 1)
    fits(0, "a", "a", no)
    # each on its own: what one has to spare is no help for the other
    fresh(a=d + 1, b=x + 1)
    fits(PAGE, "a", "b")
    fresh(a=d + 1, b=x)
    fits(PAGE, "a", "b", f"b/f.xs1: {no}: {x * PAGE} bytes to write")
    fresh(a=d - 1, b=x + 1000)
    fits(0, "a", "b", f"a/f.dense: {no}: {d * PAGE} bytes to write")
    # a tmpfs without a limit does not say what is free
    fresh(a=d)
    subprocess.run(["umount", p("a")], check=True)
    subprocess.run(["mount", "-t", "tmpfs", "-o", "size=0", "none", p("a")], check=True)
    ok(os.statvfs(p("a")).f_blocks == 0, "no number of blocks")
    fits(0, "a", "a")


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


def real(model, overlay, work, keep, budget, split):
    p = lambda name: os.path.join(work, name)
    prefix = keep or p("real")
    recipe = prefix + ".xsr"
    t0 = time.time()
    print(plan(model, recipe, "--split", split, "--crcs", recipe + ".crcs", "--budget", budget), end="")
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
        print(plan(model, p("ov.xsr"), "--split", split, "--overlay", overlay, "--crcs", recipe + ".crcs"), end="")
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


def sample(model, work, split):
    """one expert of every layer: a recipe without a dense file"""
    p = lambda name: os.path.join(work, name)
    m = xs_plan.Model(model)
    some = {"ids": [[l, (37 * l + 5) % m.experts] for l in range(m.layers)]}
    json.dump({"xs0": some, "xs1": "none"} if split == "experts" else
              {"xs0": {"gate_up": some, "down": "none"}, "xs1": {"gate_up": "none", "down": some}},
              open(p("place.json"), "w"))
    q = xs_plan.Plan(m, xs_plan.Placement(m, p("place.json")), dense=False)
    ok(xs_plan.Crcs(None, m).fill(q), "the CRCs")
    open(p("sample.xsr"), "wb").write(q.recipe())
    q.report()
    which = ["xs0", "xs1"][:1 if split == "experts" else 2]
    pack(p("sample.xsr"), files(p("sample"), which), stream(p("sample.xsr"), model, "--io", "cached"))
    check_stores(model, [p("sample." + f) if f in which else None for f in ("xs0", "xs1")], all_there=False)
    print(last_lines(run([*XSPACK, "--verify", *files(p("sample"), which)])), end="")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work", default=os.path.join(ROOT, "build", "xs_pack_check"), help="for files that go again")
    ap.add_argument("--model", help="a real .asmbin v7")
    ap.add_argument("--split", choices=["experts", "parts"], default="experts", help="with --model: as xs_plan.py's")
    ap.add_argument("--overlay", help="an overlay of it, for the dense file once more")
    ap.add_argument("--keep", metavar="PREFIX", help="leave the files of --model there")
    ap.add_argument("--compare", metavar="PREFIX", help="with --model: check files that are there already")
    ap.add_argument("--sample", action="store_true", help="with --model: one expert of every layer")
    ap.add_argument("--budget", default="0", help="seconds for the CRCs of --model (xs_plan.py --budget)")
    ap.add_argument("--only", choices=["files", "disk"], help="without --model: one half of the checks")
    ap.add_argument("--room", metavar="DIR", help=argparse.SUPPRESS)
    a = ap.parse_args()
    if a.room:
        room(a.room)
        print(f"PASS: {passed} checks")
        return
    made = not os.path.isdir(a.work)
    os.makedirs(a.work, exist_ok=True)
    work = os.path.join(a.work, f"check-{os.getpid()}")
    os.mkdir(work)
    try:
        if not a.model:
            for name, part in (("files", small), ("disk", gentle)):
                if a.only in (None, name):
                    part(work)
        elif a.sample:
            sample(a.model, work, a.split)
        elif a.compare:
            real_check(a.model, a.compare)
        else:
            real(a.model, a.overlay, work, a.keep, a.budget, a.split)
    finally:
        shutil.rmtree(work)
        if made:
            os.rmdir(a.work)
    print(f"PASS: {passed} checks")


if __name__ == "__main__":
    main()
