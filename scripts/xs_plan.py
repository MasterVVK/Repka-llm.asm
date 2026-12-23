#!/usr/bin/env python3
"""
The recipe (*.xsr) by which a Qwen4 .asmbin v7 becomes the files of a board
whose memory does not hold the model: the dense file and the expert stores
xs0 (the fast disk) and xs1 (the second one); docs/DESIGN.ru.md has their
formats. A recipe lists the pieces of the model's file in the order of their
offsets: how many bytes, whether copied or repacked by 4 rows as the kernels
read them, where each goes in which file, and the CRC-32 of the bytes read and
of those written; the headers and tables of the files are in it ready-made.
scripts/xs_send.py reads the pieces on the machine that has the model, and
aarch64/xspack.s writes the files on the board.

The CRCs of the repacked rows come from the NumPy functions here (repack),
written from the descriptions of the layouts and not from the assembler's
code: a pack that ends without an error says that two implementations agree
on every expert.

  python3 scripts/xs_plan.py MODEL.asmbin OUT.xsr [--overlay FILE.ovl]
      [--place PLACE.json] [--split experts|parts] [--xs0 N]
      [--xs1 rest|all|none] [--crcs FILE] [--budget SECONDS] [--jobs N]
  python3 scripts/xs_plan.py MODEL.asmbin --sizes [...]

--sizes reads the headers only and prints what each file takes. The CRCs need
every byte of the model (22 GB) once: they are kept in --crcs (OUT.xsr.crcs)
as they come, for any later placement of the same model too; with --budget
the run ends after so many seconds with status 3, and the same command goes
on from there. --overlay (scripts/make_overlay.py): the dense file is that of
the model with the overlay's pages over it.

An expert has two parts, its gate/up rows and its down rows, and each file
has any of either. The placement (--place), JSON:
  {"order": [...], "xs0": RULE, "xs1": RULE}
  order  all experts, the most popular first: numbers layer * experts + expert
         or pairs [layer, expert]; those left out follow in the default order,
         which is expert 0 of every layer, then expert 1 of every layer, ...
  RULE   which experts, both parts of each:
         N                         the first N of the order
         {"ranks": [[a, b], ...]}  places a .. b - 1 of the order
         {"ids": [...]}            these experts, written as in order
         "all", "none"
         "rest"                    (xs1) the parts that are not in xs0
         or a rule of these for each part:
         {"gate_up": RULE, "down": RULE}
--xs0 and --xs1 replace its rules. Without either: xs0 has the first 7545, or
three quarters of a file with fewer experts, and xs1 the rest. --split parts
replaces them too: the gate/up of all experts in xs0, the down of all in xs1,
two disks that read the two parts of an expert at once. A part may be in both
files. In a file the parts follow each other in the order as well, an expert's
down right after its gate/up, so that reading it from the front gives the most
popular experts first.

The recipe, little-endian:
  header, 256 bytes
      0  "ASMXSR1\\0"
      8  u32 version (1), u32 CRC-32 of the recipe from byte 16 to its end
     16  u64 bytes of the recipe, u64 the model's number (as in its files)
     32  u64 bytes of the model's file, u64 of the overlay's (0: none)
     48  u32 layers, u32 experts of a layer, u32 bytes of an expert, u32 of
         its gate/up rows
     64  u32 pieces, u32 bytes of the largest, u32 blobs, u32 bytes of the
         largest
     80  u64 offset of the pieces, u64 of the blobs
     96  u64 [3] bytes of the dense file, of xs0, of xs1 (0: no such file)
  a piece, 64 bytes; in the order of the stream, by the offset in the model
      0  u64 offset in the model (of the overlay's bytes: the one they cover)
      8  u64 offset in the file they are read from
     16  u32 bytes
     20  u8 kind: 0 copied, else repacked, the type of the expert table:
         2 Q4_K, 3 IQ4_XS, 4 Q5_K
     21  u8 read from: 0 the model's file, 1 the overlay
     22  u8 goes to: bit 0 the dense file, bit 1 xs0, bit 2 xs1
     23  u8 part: 0 dense, 1 gate/up, 2 down
     24  u16 rows, u16 values of a row (repacked pieces)
     28  u16 layer, u16 expert
     32  u32 CRC-32 of the bytes read, u32 of the bytes written
     40  u64 [3] its offsets in the dense file, xs0 and xs1
  a blob, 32 bytes: ready-made bytes of a file; a file's first is its header,
  which is written last
      0  u32 file (0 dense, 1 xs0, 2 xs1), u32 CRC-32
      8  u64 offset in the file, u64 bytes, u64 offset in the recipe (whole
         pages of 4096, as is the size in the stores)
The pieces and blobs of a file cover each of its bytes once.
"""

import argparse
import concurrent.futures
import hashlib
import json
import os
import struct
import sys
import time
import zlib

import numpy as np

PAGE = 4096
FIRST_ALIGN = 65536                     # of a store's first part
COPY_MAX = 4 << 20                      # bytes of a copied piece
XS0_DEFAULT = 7545                      # experts on the Optane (14.34 GB)
DENSE, XS0, XS1 = 0, 1, 2               # the files; bit f of a piece's mask
FILES = ("dense", "xs0", "xs1")
MODEL, OVERLAY = 0, 1                   # what a piece is read from

FLAG_XSTORE = 512                       # HDR_FLAGS: the experts are in a store
HDR_NUMBER = 504                        # u64 the model's number
HEADER = 512
F7_LMH_Q6K = 8
Q4_K, IQ4_XS, Q5_K = 2, 3, 4            # types of the expert table
TYPE_NAME = {0: "Q8_0", Q4_K: "Q4_K", IQ4_XS: "IQ4_XS", Q5_K: "Q5_K"}
# u64 file offsets in the header (0 = none)
HDR_OFFSETS = {64: "tokenizer", 72: "embedding", 80: "v6 descriptors", 96: "final norm", 112: "LM head",
               144: "expert table", 240: "v7 descriptors", 256: "final mixer norm", 264: "final mixer down",
               272: "final mixer up"}
HDR_FILE_SIZE = 104

RECIPE_MAGIC, STORE_MAGIC, OVL_MAGIC = b"ASMXSR1\0", b"ASMXST1\0", b"ASMOVL1\0"
RECIPE_HEADER = 256
PIECE = np.dtype([("src", "<u8"), ("at", "<u8"), ("bytes", "<u4"), ("kind", "u1"), ("from", "u1"), ("to", "u1"),
                  ("part", "u1"), ("rows", "<u2"), ("K", "<u2"), ("layer", "<u2"), ("expert", "<u2"),
                  ("crc_in", "<u4"), ("crc_out", "<u4"), ("dst", "<u8", 3)])
BLOB = np.dtype([("file", "<u4"), ("crc", "<u4"), ("off", "<u8"), ("bytes", "<u8"), ("at", "<u8")])
ENTRY = np.dtype([("at_gu", "<u4"), ("at_dn", "<u4"), ("crc_gu", "<u4"), ("crc_dn", "<u4"), ("rank", "<u4"),
                  ("zero", "<u4", 3)])  # of a store's table
STORE_VERSION = 2
assert PIECE.itemsize == 64 and BLOB.itemsize == 32 and ENTRY.itemsize == 32


def up(n, to):
    return -(-n // to) * to


# ---------------------------------------------------------------------------
# the layouts of the experts' rows
# ---------------------------------------------------------------------------

def row_bytes(kind, K):
    """bytes of an asm row of K values: K/2 of codes and 16 per 256 values;
    Q5_K: 32 more per 256, the fifth bits"""
    return K // 2 + K // 16 + (K // 8 if kind == Q5_K else 0)


def repack(rows, kind, K):
    """asm rows [M][row_bytes] (uint8, M % 4 = 0) -> the kernels' rows, the same
    number of bytes: per 4 rows and 256 values a header of 64 bytes, then per 64
    values (32 code bytes a row) the 8 groups of 4 code bytes, each of rows 0..3
    in turn; Q5_K: after them the 2 groups of 4 bytes of the fifth bits, likewise.

    Header of Q4_K and Q5_K, from the rows' fp16 d and dmin, 6-bit scales sc_j
    and minimums m_j of the 8 sub-blocks of 32 values (in the asm row: 8 bytes
    sc_j & 15 | (m_j & 15) << 4, then u32 with sc_j >> 4 at bits 2j and m_j >> 4
    at 16 + 2j):
      32 bytes [j][row]     sc_j | (m_j >> 4) << 6
      16 bytes [j < 4][row] m_j & 15 | (m_j+4 & 15) << 4
      fp16 d of the 4 rows, fp16 dmin of the 4 rows
    of IQ4_XS, from fp16 d and 8 int8 scales sc_j (then 6 zeros in the asm row):
      32 bytes [j][row] sc_j, fp16 d of the 4 rows, 24 zeros."""
    M, n = len(rows), K // 256
    g = M // 4
    w = np.ascontiguousarray(rows).view("<u4").reshape(g, 4, -1)        # rows as words of 4 bytes
    codes = w[:, :, :K // 8].reshape(g, 4, n, 4, 8)                     # [group][row][256s][64s][word]
    fifth = w[:, :, K // 8 + K // 64:].reshape(g, 4, n, 4, -1)          # 2 words a pair, Q5_K only
    hdr = np.ascontiguousarray(w[:, :, K // 8:K // 8 + K // 64]).view(np.uint8).reshape(g, 4, n, 16)
    hdr = hdr.transpose(0, 2, 3, 1)                                     # [group][256s][byte][row]
    words = 8 + fifth.shape[-1]
    out = np.empty((g, n, 16 + 4 * words * 4), "<u4")
    body = out[:, :, 16:].reshape(g, n, 4, words, 4)
    assert np.shares_memory(body, out)
    body[:, :, :, :8] = codes.transpose(0, 2, 3, 4, 1)
    body[:, :, :, 8:] = fifth.transpose(0, 2, 3, 4, 1)
    head = np.zeros((g, n, 64), np.uint8)
    if kind == IQ4_XS:
        head[:, :, 0:32] = hdr[:, :, 2:10].reshape(g, n, 32)
        head[:, :, 32:40] = hdr[:, :, 0:2].transpose(0, 1, 3, 2).reshape(g, n, 8)
    else:
        lo = hdr[:, :, 4:12].astype(np.uint32)                          # [j][row]
        hi = sum(hdr[:, :, 12 + b].astype(np.uint32) << (8 * b) for b in range(4))[:, :, None, :]
        j = np.arange(8, dtype=np.uint32)[None, None, :, None]
        sc = (lo & 15) | (((hi >> (2 * j)) & 3) << 4)
        m = (lo >> 4) | (((hi >> (16 + 2 * j)) & 3) << 4)
        head[:, :, 0:32] = (sc | ((m >> 4) << 6)).reshape(g, n, 32)
        head[:, :, 32:48] = ((m[:, :, :4] & 15) | ((m[:, :, 4:] & 15) << 4)).reshape(g, n, 16)
        head[:, :, 48:56] = hdr[:, :, 0:2].transpose(0, 1, 3, 2).reshape(g, n, 8)
        head[:, :, 56:64] = hdr[:, :, 2:4].transpose(0, 1, 3, 2).reshape(g, n, 8)
    out[:, :, :16] = head.view("<u4")
    return out.reshape(-1).view(np.uint8)


# ---------------------------------------------------------------------------
# the model's file
# ---------------------------------------------------------------------------

def pread(fd, n, off):
    """n bytes at off; a file that ends before them is an error"""
    parts = []
    while n:
        b = os.pread(fd, min(n, 1 << 30), off)
        if not b:
            raise SystemExit(f"the file ends {n} bytes too early (at {off})")
        parts.append(b)
        off += len(b)
        n -= len(b)
    return parts[0] if len(parts) == 1 else b"".join(parts)


class Overlay:
    """The pages of a make_overlay.py file; checked against the model's file
    as the engine does it."""

    def __init__(self, path, fd, size):
        self.path, self.fd, self.bytes = path, os.open(path, os.O_RDONLY), os.path.getsize(path)
        magic, base, n, _ = struct.unpack("<8sQQQ", pread(self.fd, 32, 0))
        if magic != OVL_MAGIC or base != size:
            raise SystemExit(f"{path}: not an overlay of this file")
        at, end = up(32 + 32 * n, PAGE), 0
        self.extents = []               # (offset in the model, bytes, offset in the overlay)
        for off, length, was in struct.iter_unpack("<QQ16s", pread(self.fd, 32 * n, 32)):
            if off % PAGE or length % PAGE or not length or off < end or off + length > up(size, PAGE):
                raise SystemExit(f"{path}: damaged table")
            if pread(fd, min(16, size - off), off).ljust(16, b"\0") != was:
                raise SystemExit(f"{path}: not made from this file (offset {off})")
            end = off + length
            self.extents.append((off, min(end, size) - off, at))
            at += length
        if at != self.bytes:
            raise SystemExit(f"{path}: {self.bytes} bytes, {at} expected")


class Model:
    """The header, descriptors and expert table of an .asmbin v7, the tensors
    they name with their sizes, and what the dense file leaves out."""

    def __init__(self, path, overlay=None):
        self.path, self.fd, self.size = path, os.open(path, os.O_RDONLY), os.path.getsize(path)
        self.ovl = None
        self.parse()
        h = self.header
        tensors = self.tensors
        number = hashlib.sha256(h + self.table + self.desc6 + self.desc7).digest()[:8]
        self.number, = struct.unpack("<Q", number)
        if overlay:
            self.ovl = Overlay(overlay, self.fd, self.size)
            self.parse()                # as the overlay's pages have them: its flags
            if self.tensors != tensors:
                raise SystemExit(f"{overlay}: moves tensors")
            self.check_overlay()
        self.find_cuts()

    def segments(self, off, n):
        """the bytes [off, off + n) of the model with the overlay's pages over
        it -> (offset, bytes, MODEL or OVERLAY, offset in that file)"""
        out, end = [], off + n
        for a, length, at in self.ovl.extents if self.ovl else []:
            b = a + length
            if b <= off:
                continue
            if a >= end:
                break
            if a > off:
                out.append((off, a - off, MODEL, off))
                off = a
            k = min(b, end) - off
            out.append((off, k, OVERLAY, at + off - a))
            off += k
        if off < end:
            out.append((off, end - off, MODEL, off))
        return out

    def read(self, off, n):
        return b"".join(pread(self.ovl.fd if src else self.fd, k, at) for _, k, src, at in self.segments(off, n))

    def u32(self, off):
        return struct.unpack_from("<I", self.header, off)[0]

    def u64(self, off):
        return struct.unpack_from("<Q", self.header, off)[0]

    def parse(self):
        if self.size < HEADER:
            raise SystemExit(f"{self.path}: too short")
        self.header = self.read(0, HEADER)
        u32, u64 = self.u32, self.u64
        if self.header[:4] != b"ASML" or u32(4) != 7:
            raise SystemExit(f"{self.path}: not an .asmbin v7")
        if u32(60) & FLAG_XSTORE:
            raise SystemExit(f"{self.path}: its experts are in a store already")
        if u64(HDR_FILE_SIZE) != self.size:
            raise SystemExit(f"{self.path}: {self.size} bytes, its header says {u64(HDR_FILE_SIZE)}")
        if u64(88) != 128:
            raise SystemExit("descriptors of an unexpected size")
        L, E, edim, dim = u32(16), u32(128), u32(136), u32(8)
        self.layers, self.experts, self.dim, self.edim = L, E, dim, edim
        if dim % 256 or edim % 256 or not L or not E:
            raise SystemExit("unexpected shapes")
        self.desc6 = self.read(u64(80), 128 * L)
        self.desc7 = self.read(u64(240), 128 * L)
        self.table = self.read(u64(144), 32 * L)
        self.rows = []                  # per layer: offset of gate/up, of down, their types
        for l in range(L):
            gu, dn, tg, td, zero = struct.unpack_from("<QQIIQ", self.table, 32 * l)
            if not {tg, td} <= {Q4_K, IQ4_XS, Q5_K} or zero:
                raise SystemExit(f"layer {l}: experts of types {tg}, {td}")
            self.rows.append((gu, dn, tg, td))
        # an expert: 2 edim rows of dim values, dim rows of edim values
        gu_bytes = {2 * edim * row_bytes(tg, dim) for _, _, tg, _ in self.rows}
        dn_bytes = {dim * row_bytes(td, edim) for _, _, _, td in self.rows}
        if len(gu_bytes) != 1 or len(dn_bytes) != 1:
            raise SystemExit("the layers' experts differ in size: a store has places of one size")
        self.gu_bytes, self.dn_bytes = gu_bytes.pop(), dn_bytes.pop()
        if self.gu_bytes % PAGE or self.dn_bytes % PAGE:
            raise SystemExit("an expert's parts are not whole pages")
        self.expert_bytes = self.gu_bytes + self.dn_bytes
        self.tensors = self.find_tensors()

    def find_tensors(self):
        """[(offset, bytes, name)] of everything but the experts' rows, in the
        order of the file; sizes by the shapes in the header"""
        u32, u64, dim = self.u32, self.u64, self.dim
        heads, kv, hd, vocab, ht_mask = u32(20), u32(24), u32(28), u32(32), u32(56)
        _, sh, nkh, nvh, kd, vd, taps = struct.unpack_from("<7I", self.header, 160)
        hc, lr, f7 = struct.unpack_from("<3I", self.header, 228)
        ple_taps, qh, qd = u32(292), u32(484), u32(488)
        hcd = hc * dim
        q8 = lambda rows, K: rows * (K + K // 16)
        f32 = lambda n: 4 * n
        tok = self.read(u64(64), 32)
        tok_bytes = struct.unpack_from("<Q", tok, 24)[0] + 16 * (ht_mask + 1)
        head = vocab * dim // 256 * 210 if f7 & F7_LMH_Q6K else q8(vocab, dim)
        L, E = self.layers, self.experts
        out = [(0, HEADER, "header")]
        for off, n in {64: tok_bytes, 72: q8(vocab, dim), 80: 128 * L, 96: f32(dim), 112: head, 144: 32 * L,
                       240: 128 * L, 256: f32(hcd), 264: q8(lr, hcd), 272: q8(hcd, lr)}.items():
            if u64(off):
                out.append((u64(off), n, HDR_OFFSETS[off]))
        for l in range(L):
            d, d7 = (struct.unpack_from("<16Q", x, 128 * l) for x in (self.desc6, self.desc7))
            attn = d[0]
            if attn not in (0, 1) or d[14] or d[15]:
                raise SystemExit(f"layer {l}: an unknown descriptor")
            width = heads * hd if attn else nvh * vd
            fused = 2 * (heads + kv) * hd if attn else 2 * nkh * kd + 2 * nvh * vd
            sizes = [0, f32(dim), f32(dim), f32(hd if attn else vd), f32(hd), q8(fused, dim), f32(2 * nvh * dim),
                     f32(taps * (2 * nkh * kd + nvh * vd)), q8(dim, width), f32(2 * nvh), f32(E * dim),
                     q8(2 * sh, dim), q8(dim, sh), f32(dim)]
            names = ["", "input norm", "post norm", "q norm", "k norm", "projections", "b, a", "convolution", "O",
                     "dt, A", "router", "shared gate/up", "shared down", "shared gate"]
            out += [(d[i], sizes[i], f"layer {l} {names[i]}") for i in range(1, 14) if d[i]]
            mix = [f32(hcd), q8(lr + hc, hcd), q8(hcd, lr)]
            sizes = mix + mix + [f32(hcd * dim), f32(dim * dim), f32(hcd), f32(hcd), f32(hcd), f32(ple_taps * hcd),
                                 f32(qh * qd * dim), f32(qd * dim), f32(qd), f32(qd)]
            names = ["mixer norm", "mixer down", "mixer up", "MLP mixer norm", "MLP mixer down", "MLP mixer up",
                     "PLE key", "PLE value", "PLE key norm", "PLE stream norm", "PLE value norm", "PLE taps",
                     "indexer q", "indexer k", "indexer q norm", "indexer k norm"]
            out += [(d7[i], sizes[i], f"layer {l} {names[i]}") for i in range(16) if d7[i]]
        out.sort()
        for (a, n, name), (b, _, after) in zip(out, out[1:] + [(self.size, 0, "the end of the file")]):
            if a + n > b:
                raise SystemExit(f"{name} at {a} ({n} bytes) runs into {after} at {b}")
        return out

    def expert_ranges(self):
        for l, (gu, dn, _, _) in enumerate(self.rows):
            yield gu, self.experts * self.gu_bytes, f"layer {l} experts' gate/up"
            yield dn, self.experts * self.dn_bytes, f"layer {l} experts' down"

    def check_overlay(self):
        """The model's number says nothing of the rows, so experts that an
        overlay changes would go unnoticed: refused. (Its extents are whole
        pages and may reach into the first expert, the bytes there the same.)"""
        for off, n, name in self.expert_ranges():
            for a, k, src, at in self.segments(off, n):
                if src and pread(self.ovl.fd, k, at) != pread(self.fd, k, a):
                    raise SystemExit(f"{self.ovl.path}: changes {name}")

    def find_cuts(self):
        """What the dense file leaves out, .cuts: [(first, end)]: the experts'
        rows and, of bytes that nothing refers to, whole multiples of 4096, so
        that every offset keeps its remainder. .unused: [(offset, bytes)]"""
        rows = [(a, a + n) for a, n, _ in self.expert_ranges()]
        used = sorted([(a, a + n) for a, n, _ in self.tensors] + rows)
        self.unused = []
        for (_, a), (b, _) in zip(used, used[1:] + [(self.size, 0)]):
            if a > b:
                raise SystemExit(f"tensors or experts' rows that overlap at {b}")
            n = (b - up(a, 64)) // PAGE * PAGE  # (after the padding to 64)
            if n > 0:
                self.unused.append((b - n, n))
        self.cuts = []
        for a, b in sorted(rows + [(a, a + n) for a, n in self.unused]):
            if self.cuts and self.cuts[-1][1] == a:
                a = self.cuts.pop()[0]
            self.cuts.append((a, b))
        self.dense_bytes = self.size - sum(b - a for a, b in self.cuts)

    def moved(self, off):
        """an offset of the model's file -> of the dense file"""
        gone = 0
        for a, b in self.cuts:
            if a <= off < b:
                raise SystemExit(f"offset {off} is in a part that the dense file leaves out")
            gone += b - a if b <= off else 0
        return off - gone

    def kept(self):
        """the ranges of the model's file that the dense one has"""
        at = 0
        for a, b in self.cuts + [(self.size, 0)]:
            if a > at:
                yield at, a
            at = b


# ---------------------------------------------------------------------------
# what goes where
# ---------------------------------------------------------------------------

class Placement:
    """.order: experts (layer * E + expert) by popularity, .rank: the place of
    each in it, .has: bool [xs0, xs1][gate/up, down][expert]"""

    PARTS = {"gate_up": "all", "down": "none"}, {"gate_up": "none", "down": "all"}      # --split parts

    def __init__(self, m, path=None, xs0=None, xs1=None, split="experts"):
        total, E = m.layers * m.experts, m.experts
        spec = json.load(open(path, encoding="utf-8")) if path else {}
        if set(spec) - {"order", "xs0", "xs1", "comment"}:
            raise SystemExit(f"{path}: unknown keys {sorted(set(spec) - {'order', 'xs0', 'xs1', 'comment'})}")

        def ids(items):
            a = np.array([x[0] * E + x[1] if isinstance(x, (list, tuple)) else x for x in items], np.int64)
            bad = [x for x in items if isinstance(x, (list, tuple)) and not (len(x) == 2 and 0 <= x[1] < E)]
            if bad or len(a) and (a.min() < 0 or a.max() >= total) or len(np.unique(a)) != len(a):
                raise SystemExit(f"{path}: not experts of this model, or one of them twice")
            return a

        default = np.arange(total).reshape(m.layers, E).T.reshape(-1)
        order = ids(spec.get("order", []))
        self.unnamed = total - len(order) if len(order) else 0
        self.order = np.concatenate([order, default[~np.isin(default, order)]])
        self.rank = np.empty(total, np.int64)
        self.rank[self.order] = np.arange(total)

        def pick(rule, xs0):            # -> bool [expert]; xs0: which are there, for the rest
            if rule == "rest" and xs0 is not None:
                return ~xs0
            if rule in ("all", "none"):
                rule = total if rule == "all" else 0
            if type(rule) is int and 0 <= rule <= total:
                some = self.order[:rule]
            elif isinstance(rule, dict) and list(rule) == ["ranks"]:
                where = np.concatenate([np.arange(total)[a:b] for a, b in rule["ranks"]] or [np.arange(0)])
                if len(np.unique(where)) != len(where):
                    raise SystemExit("ranks named twice")
                some = self.order[where]
            elif isinstance(rule, dict) and list(rule) == ["ids"]:
                some = ids(rule["ids"])
            else:
                raise SystemExit(f"a rule that is none: {rule}")
            return np.isin(np.arange(total), some)

        def parts(rule, xs0=(None, None)):
            if not (isinstance(rule, dict) and set(rule) == {"gate_up", "down"}):
                rule = {"gate_up": rule, "down": rule}
            return [pick(rule["gate_up"], xs0[0]), pick(rule["down"], xs0[1])]

        if split == "parts":
            xs0, xs1 = self.PARTS
        first = parts(spec.get("xs0", min(XS0_DEFAULT, total * 3 // 4)) if xs0 is None else xs0)
        self.has = np.array([first, parts(spec.get("xs1", "rest") if xs1 is None else xs1, first)])

    @staticmethod
    def say(has):
        """bool [gate/up, down][expert] -> how many, in words"""
        gu, dn = (int(x) for x in has.sum(1))
        return f"{gu} experts" if (has[0] == has[1]).all() else f"{gu} gate/up, {dn} down"


class Plan:
    """The pieces and blobs of a recipe; the CRCs of the pieces are 0 until
    Crcs.fill, and so are those in the stores' tables until blobs()"""

    def __init__(self, m, place, dense=True):
        self.m, self.place = m, place
        L, E = m.layers, m.experts
        self.first = up(PAGE + ENTRY.itemsize * L * E, FIRST_ALIGN)
        self.sizes = [m.dense_bytes if dense else 0]
        # where a store has each part, 0: it has not
        self.at = np.zeros((2, 2, L * E), np.int64)             # [xs0, xs1][gate/up, down][expert]
        for f in range(2):
            n = place.has[f][:, place.order].T * [m.gu_bytes, m.dn_bytes]       # bytes [rank][part]
            end = self.first + np.cumsum(n).reshape(-1, 2)
            self.at[f][:, place.order] = np.where(n, end - n, 0).T
            self.sizes.append(int(end[-1, 1]) if n.any() else 0)
        pieces = []
        # the dense file: all that is kept, but for the parts with offsets in them
        fixed = sorted([(0, HEADER), (m.u64(80), 128 * L), (m.u64(240), 128 * L), (m.u64(144), 32 * L)])
        for a, b in m.kept() if dense else []:
            for s, n in fixed + [(b, 0)]:
                if not a <= s <= b:
                    continue
                for off, k, src, at in m.segments(a, s - a):
                    for i in range(0, k, COPY_MAX):
                        pieces.append((off + i, at + i, min(COPY_MAX, k - i), 0, src, 1 << DENSE, 0, 0, 0, 0, 0, 0, 0,
                                       (m.moved(off + i), 0, 0)))
                a = s + n
        # the experts
        for i in np.flatnonzero(place.has.any((0, 1))):
            l, e = divmod(int(i), E)
            gu, dn, tg, td = m.rows[l]
            for part, src, n, kind, rows, K in ((0, gu, m.gu_bytes, tg, 2 * m.edim, m.dim),
                                                (1, dn, m.dn_bytes, td, m.dim, m.edim)):
                dst = [int(x) for x in self.at[:, part, i]]
                to = sum(1 << (1 + f) for f in range(2) if dst[f])
                if to:
                    pieces.append((src + e * n, src + e * n, n, kind, MODEL, to, 1 + part, rows, K, l, e, 0, 0,
                                   (0, *dst)))
        self.pieces = np.array(pieces, PIECE)
        self.pieces = self.pieces[np.argsort(self.pieces["src"], kind="stable")]
        p = self.pieces
        if (p["src"][1:] < p["src"][:-1] + p["bytes"][:-1]).any():
            raise SystemExit("pieces that overlap")

    def dense_header(self):
        """the header, the descriptors and the expert table of the dense file:
        [(offset there, bytes)]"""
        m = self.m
        h = bytearray(m.header)
        struct.pack_into("<I", h, 60, m.u32(60) | FLAG_XSTORE)
        for off in HDR_OFFSETS:
            if m.u64(off):
                struct.pack_into("<Q", h, off, m.moved(m.u64(off)))
        struct.pack_into("<Q", h, HDR_FILE_SIZE, m.dense_bytes)
        if any(h[HDR_NUMBER:]):
            raise SystemExit(f"the header's bytes from {HDR_NUMBER} on are in use")
        struct.pack_into("<Q", h, HDR_NUMBER, m.number)
        d6 = np.frombuffer(m.desc6, "<u8").reshape(-1, 16).copy()
        d7 = np.frombuffer(m.desc7, "<u8").reshape(-1, 16).copy()
        for d, i0 in ((d6, 1), (d7, 0)):                        # (d6[0]: the layer's kind)
            for x in np.argwhere(d[:, i0:]):
                x = (x[0], x[1] + i0)
                d[x] = m.moved(int(d[x]))
        table = b"".join(struct.pack("<QQIIQ", 0, 0, tg, td, 0) for _, _, tg, td in m.rows)
        return [(0, bytes(h)), (m.moved(m.u64(80)), d6.tobytes()), (m.moved(m.u64(240)), d7.tobytes()),
                (m.moved(m.u64(144)), table)]

    def store_header(self, f):
        """the first page of store f (0 or 1), then its table"""
        m, L, E = self.m, self.m.layers, self.m.experts
        head = struct.pack("<8s6IQQQQQ", STORE_MAGIC, STORE_VERSION, f, L, E, m.expert_bytes, m.gu_bytes, PAGE,
                           self.first, int(self.place.has[f].sum()), self.sizes[1 + f], m.number)
        t = np.zeros(L * E, ENTRY)
        t["at_gu"], t["at_dn"] = self.at[f] // PAGE
        t["rank"] = self.place.rank
        for part, name in ((1, "crc_gu"), (2, "crc_dn")):       # also of parts that are in the other file only
            p = self.pieces[self.pieces["part"] == part]
            t[name][p["layer"].astype(np.int64) * E + p["expert"]] = p["crc_out"]
        return [(0, head.ljust(PAGE, b"\0")), (PAGE, t.tobytes().ljust(self.first - PAGE, b"\0"))]

    def blobs(self):
        """[(file, offset in it, bytes)], the header of each file first"""
        out = [(DENSE, *x) for x in self.dense_header()] if self.sizes[DENSE] else []
        for f in (0, 1):
            out += [(1 + f, *x) for x in self.store_header(f)] if self.sizes[1 + f] else []
        return out

    def check_cover(self, blobs):
        """every byte of every file comes from one blob or piece"""
        for f in range(3):
            p = self.pieces[(self.pieces["to"] >> f) & 1 == 1]
            runs = sorted([(o, len(b)) for g, o, b in blobs if g == f]
                          + [(int(d), int(n)) for d, n in zip(p["dst"][:, f], p["bytes"])])
            end = 0
            for o, n in runs:
                if o != end:
                    raise SystemExit(f"{FILES[f]}: bytes {end} .. {o} from nowhere or twice")
                end = o + n
            if end != self.sizes[f]:
                raise SystemExit(f"{FILES[f]}: {end} bytes planned, {self.sizes[f]} expected")

    def recipe(self):
        m, blobs = self.m, self.blobs()
        self.check_cover(blobs)
        at_pieces = RECIPE_HEADER
        at_blobs = at_pieces + self.pieces.nbytes
        at = up(at_blobs + BLOB.itemsize * len(blobs), PAGE)
        table, data = np.zeros(len(blobs), BLOB), []
        for i, (f, off, b) in enumerate(blobs):
            table[i] = (f, zlib.crc32(b), off, len(b), at)
            data.append(b.ljust(up(len(b), PAGE), b"\0"))
            at += len(data[-1])
        head = struct.pack("<QQQQ4I4IQQ3Q", at, m.number, m.size, m.ovl.bytes if m.ovl else 0, m.layers, m.experts,
                           m.expert_bytes, m.gu_bytes, len(self.pieces), int(self.pieces["bytes"].max()), len(blobs),
                           max(len(b) for _, _, b in blobs), at_pieces, at_blobs, *self.sizes)
        rest = head.ljust(RECIPE_HEADER - 16, b"\0") + self.pieces.tobytes() + table.tobytes()
        rest = rest.ljust(up(at_blobs + table.nbytes, PAGE) - 16, b"\0") + b"".join(data)
        assert len(rest) + 16 == at
        return RECIPE_MAGIC + struct.pack("<II", 1, zlib.crc32(rest)) + rest

    def report(self, out=sys.stdout):
        m, gb = self.m, lambda n: f"{n / 1e9:8.3f} GB {n:15,d}"
        print(f"{m.path}: {m.layers} layers of {m.experts} experts, {m.expert_bytes} bytes each "
              f"({m.gu_bytes} gate/up, {m.dn_bytes} down)", file=out)
        types = [(TYPE_NAME[tg], TYPE_NAME[td]) for _, _, tg, td in m.rows]
        for t in sorted(set(types)):
            print(f"  gate/up {t[0]}, down {t[1]}: {types.count(t)} layers", file=out)
        print(f"  model number {m.number:016x}", file=out)
        print(f"  the file       {gb(m.size)}", file=out)
        print(f"  the experts    {gb(m.layers * m.experts * m.expert_bytes)}", file=out)
        for a, n in m.unused:
            print(f"  of no tensor   {gb(n)}  at {a}: left out", file=out)
        for f, name in enumerate(FILES):
            if self.sizes[f]:
                n = f"  {self.place.say(self.place.has[f - 1])}" if f else ""
                print(f"  {name:5s}          {gb(self.sizes[f])}{n}", file=out)
        nowhere = ~self.place.has.any(0)
        if nowhere.any():
            print(f"  NOTE: {self.place.say(nowhere)} are in no file", file=out)
        if self.place.unnamed:
            print(f"  NOTE: the order leaves out {self.place.unnamed} experts: put after the others", file=out)
        p = self.pieces
        for to, name in ((7, "all files"), (1, "dense"), (2, "xs0"), (4, "xs1")):
            of = p[(p["to"] & to) != 0]
            print(f"  read for {name:9s} {gb(int(of['bytes'].sum()))}  {len(of)} pieces, "
                  f"{int(of['bytes'][of['from'] == OVERLAY].sum()):,d} bytes of the overlay", file=out)


# ---------------------------------------------------------------------------
# the CRCs
# ---------------------------------------------------------------------------

class Crcs:
    """CRC-32 of the pieces as read and as written, kept in a file: records of
    (read from, offset there, bytes, kind) -> two CRCs, bound to the size, time
    and number of the files they come from"""

    REC = np.dtype([("from", "<i8"), ("at", "<i8"), ("bytes", "<i8"), ("kind", "<i8"), ("crc_in", "<u4"),
                    ("crc_out", "<u4")])

    def __init__(self, path, m):
        self.path, self.known = path, {}
        self.bind = [f"{m.size} {os.stat(m.path).st_mtime_ns} {m.number:016x}",
                     f"{m.ovl.bytes} {os.stat(m.ovl.path).st_mtime_ns}" if m.ovl else ""]
        if path and os.path.exists(path):
            with np.load(path) as z:
                bind, rec = [str(x) for x in z["bind"]], z["rec"]
            if bind[0] != self.bind[0]:
                print(f"{path}: of another file, made anew")
                return
            if bind[1] != self.bind[1]:
                rec = rec[rec["from"] == MODEL]
            for r in rec.tolist():
                self.known[r[:4]] = r[4:]

    def save(self):
        if self.path:
            rec = np.array([(*k, *v) for k, v in self.known.items()], self.REC)
            with open(self.path + ".tmp", "wb") as f:
                np.savez(f, bind=np.array(self.bind), rec=rec)
            os.replace(self.path + ".tmp", self.path)

    @staticmethod
    def key(p):
        return int(p["from"]), int(p["at"]), int(p["bytes"]), int(p["kind"])

    def fill(self, plan, budget=0, jobs=4):
        """the CRCs of all pieces; False if the time was up before"""
        m, pieces = plan.m, plan.pieces
        todo = [i for i in range(len(pieces)) if self.key(pieces[i]) not in self.known]
        t0 = saved = time.time()
        total = int(pieces["bytes"][todo].sum()) if todo else 0
        done, runs = 0, []
        for i in todo:                  # runs of pieces of one kind that follow each other, up to 24 MB
            p, last = pieces[i], pieces[runs[-1][-1]] if runs else None
            if runs and all(p[k] == last[k] for k in ("from", "kind", "bytes")) and p["kind"] \
                    and p["at"] == last["at"] + last["bytes"] and len(runs[-1]) * int(p["bytes"]) < 24e6:
                runs[-1].append(i)
            else:
                runs.append([i])

        def crcs(run):
            return run, [(zlib.crc32(a), zlib.crc32(b)) for a, b in read_pieces(m, pieces[run])]

        with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
            queue, runs = [], iter(runs)
            while True:
                while len(queue) < 2 * jobs and not (budget and done and time.time() - t0 > budget):
                    run = next(runs, None)
                    if run is None:
                        break
                    queue.append(pool.submit(crcs, run))
                if not queue:
                    break
                run, got = queue.pop(0).result()
                for i, c in zip(run, got):
                    self.known[self.key(pieces[i])] = c
                    done += int(pieces[i]["bytes"])
                if time.time() - saved > 10:
                    self.save()
                    saved = time.time()
                    print(f"  CRCs: {done / 1e9:.2f} of {total / 1e9:.2f} GB, "
                          f"{done / 1e6 / (saved - t0):.0f} MB/s", flush=True)
        if todo:
            self.save()
        left = 0
        for i in range(len(pieces)):
            c = self.known.get(self.key(pieces[i]))
            if c is None:
                left += int(pieces[i]["bytes"])
            else:
                pieces[i]["crc_in"], pieces[i]["crc_out"] = c
        if left:
            print(f"CRCs: {left / 1e9:.2f} GB to go: the same command goes on")
        return not left


def read_pieces(m, run):
    """[(bytes read, bytes to write)] of pieces of one kind that follow each
    other in a file"""
    p, n = run[0], int(run[0]["bytes"])
    data = pread(m.ovl.fd if p["from"] else m.fd, int(run["bytes"].sum()), int(p["at"]))
    if not p["kind"]:
        return [(data, data)] if len(run) == 1 else [
            (data[a:a + int(q["bytes"])],) * 2 for q, a in zip(run, np.cumsum(run["bytes"]) - run["bytes"])]
    kind, K = int(p["kind"]), int(p["K"])
    out = repack(np.frombuffer(data, np.uint8).reshape(-1, row_bytes(kind, K)), kind, K)
    view = memoryview(data)
    return [(view[i * n:(i + 1) * n], out[i * n:(i + 1) * n].data) for i in range(len(run))]


def write_files(plan, prefix, only=(0, 1, 2)):
    """the files themselves, by NumPy: for tests of the engine and of xspack"""
    names = [f"{prefix}{x}" for x in (".dense.asmbin", ".xs0", ".xs1")]
    fds = {f: os.open(names[f] + ".part", os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
           for f in only if plan.sizes[f]}
    for f, fd in fds.items():
        os.truncate(fd, plan.sizes[f])
    for f, off, b in plan.blobs():
        if f in fds:
            os.pwrite(fds[f], b, off)
    for p in plan.pieces:
        to = [f for f in fds if p["to"] >> f & 1]
        if to:
            (got, b), = read_pieces(plan.m, p[None])
            if (zlib.crc32(got), zlib.crc32(b)) != (p["crc_in"], p["crc_out"]):
                raise SystemExit(f"the model changed at {p['src']}")
            for f in to:
                if os.pwrite(fds[f], b, int(p["dst"][f])) != len(b):
                    raise SystemExit(f"{names[f]}: short write")
    for f, fd in fds.items():
        os.close(fd)
        os.replace(names[f] + ".part", names[f])
        print(f"{names[f]}: {plan.sizes[f]:,d} bytes")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("model")
    ap.add_argument("out", nargs="?", help="the recipe, *.xsr")
    ap.add_argument("--overlay", help="pages over the model's (scripts/make_overlay.py)")
    ap.add_argument("--place", help="the experts' order and which file has which (JSON)")
    ap.add_argument("--split", choices=["experts", "parts"], default="experts",
                    help="parts: all gate/up rows in xs0, all down rows in xs1; experts (default): by the rules")
    ap.add_argument("--xs0", type=int, help="experts in xs0: the first N of the order")
    ap.add_argument("--xs1", choices=["rest", "all", "none"], help="experts in xs1")
    ap.add_argument("--sizes", action="store_true", help="read the headers only and print the sizes")
    ap.add_argument("--crcs", help="where the CRCs are kept (default OUT.xsr.crcs)")
    ap.add_argument("--budget", type=float, default=0, help="stop after so many seconds of CRCs, status 3")
    ap.add_argument("--jobs", type=int, default=4, help="threads for the CRCs")
    ap.add_argument("--write", metavar="PREFIX", help="also write PREFIX.dense.asmbin, .xs0 and .xs1 here, by NumPy")
    a = ap.parse_args()
    if not a.out and not a.sizes:
        ap.error("the recipe's name, or --sizes")
    if a.split == "parts" and (a.xs0 is not None or a.xs1):
        ap.error("--split parts says what both files have: not with --xs0 or --xs1")
    m = Model(a.model, a.overlay)
    plan = Plan(m, Placement(m, a.place, a.xs0, a.xs1, a.split))
    plan.report()
    if a.sizes:
        plan.check_cover(plan.blobs())
        return 0
    if not Crcs(a.crcs or a.out + ".crcs", m).fill(plan, a.budget, a.jobs):
        return 3
    data = plan.recipe()
    with open(a.out + ".tmp", "wb") as f:
        f.write(data)
    os.replace(a.out + ".tmp", a.out)
    print(f"{a.out}: {len(data):,d} bytes")
    if a.write:
        write_files(plan, a.write)
    return 0


if __name__ == "__main__":
    sys.exit(main())
