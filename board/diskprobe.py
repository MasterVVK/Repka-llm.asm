#!/usr/bin/env python3
"""
How a disk that is not trusted bears the loads of the engine; for board/emmcwin.sh, one load a run:

  python3 -I diskprobe.py write FILE MIB RATE         makes FILE: one request of 1 MiB at a time, RATE MB/s at most
  python3 -I diskprobe.py rows FILE SECONDS PASSES PAGES
        PASSES times a second PAGES random pages at once, as the engine asks for the rows of the n-gram table:
        a read-only mapping, MADV_RANDOM, MADV_WILLNEED for each page, then a look at each
  python3 -I diskprobe.py read FILE KIB DEPTH RATE TIMES
        the whole file TIMES times, in requests of KIB (a power of 2, up to 1024), DEPTH at a time, past the page
        cache; RATE 0: no limit
  python3 -I diskprobe.py cache FILE TIMES [RATE]     the same through the page cache: as a mapped model is loaded, with
        RATE as the engine loads its main file with --load-rate: 1 MiB at a time, without reads ahead

What FILE holds is known without a table: each MiB of it is the same MiB of random bytes, turned by a number of
places of its own. Every byte read is compared. A line a second says how far it is. Standard library alone.
Exit code 1: a wrong byte or an error of the disk.
"""
import mmap, os, random, sys, threading, time

PAGE, BLOCK = 4096, 1 << 20
BASE = random.Random(2024).randbytes(BLOCK) * 2


def right(at, size):
    """the bytes at an offset, within one MiB"""
    o = at // BLOCK * 523977 * 8 % BLOCK + at % BLOCK
    return BASE[o:o + size]


def die(text):
    print(text, flush=True)
    os._exit(1)


class Told:
    """a line a second, and the pace"""
    def __init__(self, rate=0):
        self.t0 = self.last = time.monotonic()
        self.rate, self.done, self.slow, self.lock = rate * 1e6, 0, 0.0, threading.Lock()

    def add(self, size, took):
        with self.lock:
            self.done += size
            self.slow = max(self.slow, took)
            now = time.monotonic()
            if now - self.last >= 1:
                self.last = now
                print(f"{now - self.t0:6.1f} s, {self.done / 1e6:.0f} MB, the slowest request {self.slow * 1e3:.0f} ms", flush=True)
            wait = self.t0 + self.done / self.rate - now if self.rate else 0
        if wait > 0:
            time.sleep(wait)

    def end(self, what):
        s = time.monotonic() - self.t0
        print(f"{what}: {self.done / 1e6:.0f} MB in {s:.1f} s, {self.done / 1e6 / s:.0f} MB/s, the slowest request {self.slow * 1e3:.0f} ms", flush=True)


def write(path, mib, rate):
    size = mib * BLOCK
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_DIRECT, 0o600)
    os.posix_fallocate(fd, 0, size)
    buf, told = mmap.mmap(-1, BLOCK), Told(rate)
    for at in range(0, size, BLOCK):
        buf[:] = right(at, BLOCK)
        t = time.monotonic()
        if os.pwrite(fd, buf, at) != BLOCK:
            die(f"a short write at {at}")
        told.add(BLOCK, time.monotonic() - t)
    t = time.monotonic()
    os.fsync(fd)
    told.end(f"written (fsync {time.monotonic() - t:.2f} s)")


def rows(path, seconds, passes, count):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    m = mmap.mmap(fd, size, prot=mmap.PROT_READ, flags=mmap.MAP_SHARED)
    m.madvise(mmap.MADV_RANDOM)
    r, told, took, start = random.Random(7), Told(), [], time.monotonic()
    for i in range(int(seconds * passes)):
        time.sleep(max(0, start + i / passes - time.monotonic()))
        ps = [r.randrange(size // PAGE) for _ in range(count)]
        t = time.monotonic()
        for p in ps:
            m.madvise(mmap.MADV_WILLNEED, p * PAGE, PAGE)
        for p in ps:
            if m[p * PAGE:(p + 1) * PAGE] != right(p * PAGE, PAGE):
                die(f"wrong bytes in page {p}")
        took.append(time.monotonic() - t)
        told.add(count * PAGE, took[-1])
    took.sort()
    told.end(f"{len(took)} times {count} pages: half within {took[len(took) // 2] * 1e3:.2f} ms, 99 of 100 within {took[len(took) * 99 // 100] * 1e3:.2f} ms")


def read(path, kib, depth, rate, times):
    fd, size, told = os.open(path, os.O_RDONLY | os.O_DIRECT), kib * 1024, Told(rate)
    total = os.fstat(fd).st_size
    work, lock = iter([at for _ in range(times) for at in range(0, total, size)]), threading.Lock()

    def reader():
        buf = mmap.mmap(-1, size)
        while True:
            with lock:
                at = next(work, None)
            if at is None:
                return
            t, want = time.monotonic(), min(size, total - at)
            try:
                got = os.preadv(fd, [buf], at)
            except OSError as e:
                die(f"at {at}: {e}")
            t = time.monotonic() - t
            if got != want or buf[:want] != right(at, want):
                die(f"wrong bytes in the {want} at {at}")
            told.add(want, t)
    ts = [threading.Thread(target=reader) for _ in range(depth)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    told.end(f"read by {kib} KiB, {depth} at a time")


def cache(path, times, rate=0):
    fd, told = os.open(path, os.O_RDONLY), Told(rate)
    size = os.fstat(fd).st_size
    if rate:
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
    for _ in range(times):
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        for at in range(0, size, BLOCK):
            t = time.monotonic()
            b = os.pread(fd, BLOCK, at)
            t = time.monotonic() - t
            if b != right(at, len(b)) or not b:
                die(f"wrong bytes in the MiB at {at}")
            told.add(len(b), t)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    told.end("read through the page cache")


if __name__ == "__main__":
    what, path, *n = sys.argv[1:]
    {"write": write, "rows": rows, "read": read, "cache": cache}[what](path, *[float(x) if "." in x else int(x) for x in n])
