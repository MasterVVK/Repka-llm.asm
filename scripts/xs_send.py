#!/usr/bin/env python3
"""
The pieces of a model's file that a recipe names (scripts/xs_plan.py), to the
standard output for build/xspack-arm64 on the board:

  python3 xs_send.py MODEL.xsr MODEL.asmbin --only xs0 |
      ssh BOARD ./xspack-arm64 --recipe MODEL.xsr --xs0 /optane/MODEL.xs0

Runs on the machine that has the model's file, with the standard library
alone. The file is read once, front to back, only what the chosen files need
(--only dense,xs0,xs1; all of them by default), and no faster than --rate
(50 MB/s). The machine may be serving the model meanwhile, so the reads leave
its page cache as it is: O_DIRECT, or where the file system has none, pages
given back after they are read (--io).

The model's number and the CRC-32 of every piece are checked here too: a file
other than the recipe's, or one that the disk reads wrong, stops the stream
with status 1, and xspack then says that it ended early.

The stream: 32 bytes, "ASMXSS1\\0", u32 the CRC-32 of the recipe (its bytes
12 .. 15), u32 the files it is for (bit 0 dense, bit 1 xs0, bit 2 xs1), u64
bytes that follow, u64 0; then the pieces for these files in the recipe's
order, one after the other.
"""

import argparse
import errno
import hashlib
import mmap
import os
import struct
import sys
import time
import zlib

PAGE = 4096
CHUNK = 1 << 20                         # bytes of a read and of a write
FILES = ("dense", "xs0", "xs1")
PIECE = struct.Struct("<QQI4B4HII3Q")
SLACK = 0.25                            # seconds of delay that a later burst may make up for


class Recipe:
    def __init__(self, path):
        with open(path, "rb") as f:
            b = f.read()
        if len(b) < 256 or b[:8] != b"ASMXSR1\0" or struct.unpack_from("<I", b, 8)[0] != 1:
            raise SystemExit(f"{path}: not a recipe of xs_plan.py")
        self.crc, size, self.number, self.model_bytes, self.overlay_bytes = struct.unpack_from("<IQQQQ", b, 12)
        if size != len(b) or zlib.crc32(memoryview(b)[16:]) != self.crc:
            raise SystemExit(f"{path}: damaged")
        n, _, _, _, at = struct.unpack_from("<4IQ", b, 64)
        self.sizes = struct.unpack_from("<3Q", b, 96)
        self.pieces = []                # (offset in the file, bytes, 1 for the overlay's, files, CRC-32)
        for i in range(n):
            p = PIECE.unpack_from(b, at + PIECE.size * i)
            self.pieces.append((p[1], p[2], p[4], p[5], p[11]))


class Source:
    """A file read front to back in whole pages; .take(at, n, end) gives n
    bytes as views of a buffer that the next call writes over, reading ahead
    as far as end."""

    def __init__(self, path, size, io):
        if os.path.getsize(path) != size:
            raise SystemExit(f"{path}: {os.path.getsize(path):,d} bytes, the recipe's has {size:,d}")
        self.path, self.size, self.io = path, size, io
        self.fd = -1
        if io == "direct":
            try:
                self.fd = os.open(path, os.O_RDONLY | os.O_DIRECT)
                os.preadv(self.fd, [mmap.mmap(-1, PAGE)], 0)
            except OSError as e:
                if e.errno != errno.EINVAL:
                    raise
                if self.fd >= 0:
                    os.close(self.fd)
                self.fd, self.io = -1, "drop"
                print(f"{path}: no O_DIRECT here, its pages are dropped after they are read", file=sys.stderr)
        if self.fd < 0:
            self.fd = os.open(path, os.O_RDONLY)
            if self.io == "drop":               # (no more pages than are asked for)
                os.posix_fadvise(self.fd, 0, 0, os.POSIX_FADV_RANDOM)
        self.buf = mmap.mmap(-1, CHUNK)         # (page aligned, as O_DIRECT needs it)
        self.view = memoryview(self.buf)
        self.at = self.end = 0                  # what of the file the buffer holds
        self.done = 0                           # bytes read

    def take(self, at, n, end):
        while n:
            if not self.at <= at < self.end:
                self.fill(at // PAGE * PAGE, end)
            k = min(n, self.end - at)
            yield self.view[at - self.at:at - self.at + k]
            at += k
            n -= k

    def fill(self, at, end):
        got = 0
        room = min(CHUNK, -(-end // PAGE) * PAGE - at)
        want = min(room, self.size - at)
        while got < want:                       # (a short read of O_DIRECT ends on a page or at the end)
            k = os.preadv(self.fd, [self.view[got:room]], at + got)
            if k <= 0 or (k % PAGE and got + k < want):
                raise SystemExit(f"{self.path}: ends at {at + got + max(k, 0):,d}")
            got += k
        if self.io == "drop":
            os.posix_fadvise(self.fd, at, room, os.POSIX_FADV_DONTNEED)
        self.at, self.end = at, at + got
        self.done += got


def model_number(path):
    """as in docs/DESIGN.ru.md: of the header, the expert table and the two
    descriptor tables"""
    with open(path, "rb") as f:
        h = f.read(512)
        if h[:4] != b"ASML" or struct.unpack_from("<I", h, 4)[0] != 7:
            raise SystemExit(f"{path}: not an .asmbin v7")
        layers, = struct.unpack_from("<I", h, 16)
        sha = hashlib.sha256(h)
        for at, n in ((144, 32), (80, 128), (240, 128)):
            f.seek(struct.unpack_from("<Q", h, at)[0])
            sha.update(f.read(n * layers))
    return struct.unpack("<Q", sha.digest()[:8])[0]


def run_ends(pieces):
    """for each piece the end of the run of bytes that is needed from it on: the
    pieces that follow it in the same file without a gap"""
    ends, nearest = [], {}
    for at, n, overlay, _, _ in reversed(pieces):
        start, end = nearest.get(overlay, (None, None))
        nearest[overlay] = at, end if start == at + n else at + n
        ends.append(nearest[overlay][1])
    return ends[::-1]


def write_all(fd, view):
    while view:
        view = view[os.write(fd, view):]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("recipe")
    ap.add_argument("model", help="the .asmbin that the recipe was made from")
    ap.add_argument("--overlay", help="the overlay that it was made with, if the dense file is sent")
    ap.add_argument("--only", default="dense,xs0,xs1", help="the files to send for, with commas between")
    ap.add_argument("--rate", type=float, default=50, help="MB/s at most (default 50; 0: no limit)")
    ap.add_argument("--io", choices=["direct", "drop", "cached"], default="direct",
                    help="direct: O_DIRECT; drop: drop the pages after reading; cached: leave them in the cache")
    a = ap.parse_args()
    if os.isatty(1):
        ap.error("the stream goes to the standard output: pipe it into xspack")
    r = Recipe(a.recipe)
    mask = 0
    for name in a.only.split(","):
        if name not in FILES:
            ap.error(f"--only: {name}? One of {', '.join(FILES)}")
        if r.sizes[FILES.index(name)]:
            mask |= 1 << FILES.index(name)
        elif a.only != ap.get_default("only"):
            ap.error(f"the recipe has no {name}")
    pieces = [p for p in r.pieces if p[3] & mask]
    total = sum(p[1] for p in pieces)
    sources = [Source(a.model, r.model_bytes, a.io), None]
    if model_number(a.model) != r.number:
        raise SystemExit(f"{a.model}: not the file that the recipe was made from")
    if any(p[2] for p in pieces):
        if not a.overlay:
            ap.error("the recipe was made with an overlay: --overlay FILE")
        sources[1] = Source(a.overlay, r.overlay_bytes, a.io)
    write_all(1, struct.pack("<8sIIQQ", b"ASMXSS1\0", r.crc, mask, total, 0))
    start = due = said = time.monotonic()
    sent = 0
    for (at, n, overlay, _, crc), end in zip(pieces, run_ends(pieces)):
        c = 0
        for view in sources[overlay].take(at, n, end):
            now = time.monotonic()
            if due > now:
                time.sleep(due - now)
            due = max(due, now - SLACK) + (len(view) / (a.rate * 1e6) if a.rate else 0)
            c = zlib.crc32(view, c)
            write_all(1, view)
            sent += len(view)
        if c != crc:
            raise SystemExit(f"{sources[overlay].path}: the {n} bytes at {at} are not those of the recipe")
        now = time.monotonic()
        if now - said > 10:
            said = now
            print(f"sent {sent / 1e9:.2f} of {total / 1e9:.2f} GB, {sent / 1e6 / (now - start):.1f} MB/s",
                  file=sys.stderr, flush=True)
    now = time.monotonic()
    print(f"sent {sent:,d} bytes in {now - start:.1f} s, {sent / 1e6 / max(now - start, 1e-9):.1f} MB/s; "
          f"{sum(s.done for s in sources if s):,d} read", file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
        raise SystemExit("the reader closed the stream")
