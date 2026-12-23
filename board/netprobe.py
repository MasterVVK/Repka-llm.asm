#!/usr/bin/env python3
"""netprobe.py DIR MB DENSE XS1 TABLE [FILE...]: what the engine will ask of a directory of netdisk.py, in small: the first
MB megabytes of DENSE through the page cache, 1 MiB at a time and without reads ahead, those of XS1 past it, 50 MB of each
other FILE; then 16 random pages of TABLE at once, as for each token: 12 times a second for 15 s, then as fast as they
come for 5 s. netdisk.py compares every byte; an error of any read ends this with rc 1."""
import mmap, os, random, sys, time

d, mb, dense, xs1, table, *more = sys.argv[1], int(sys.argv[2]), *sys.argv[3:]


def front(name, flags, mb):
    fd, buf, at = os.open(f"{d}/{name}", os.O_RDONLY | flags), mmap.mmap(-1, 1 << 20), 0
    if not flags: os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
    t, slow = time.monotonic(), 0
    while at < min(mb * 1000000, os.fstat(fd).st_size):
        a = time.monotonic()
        at += os.preadv(fd, [buf], at)
        slow = max(slow, time.monotonic() - a)
    t = time.monotonic() - t
    os.close(fd)
    print(f"{name}: {at / 1e6:.0f} MB{' past the page cache' if flags else ''} in {t:.1f} s, {at / t / 1e6:.0f} MB/s, the slowest request {slow * 1e3:.0f} ms", flush=True)


def pages(seconds, passes):
    fd = os.open(f"{d}/{table}", os.O_RDONLY)
    size = os.fstat(fd).st_size
    m = mmap.mmap(fd, size, prot=mmap.PROT_READ, flags=mmap.MAP_SHARED)
    m.madvise(mmap.MADV_RANDOM)
    r, took, start, n = random.Random(int(time.time())), [], time.monotonic(), 0
    while time.monotonic() - start < seconds:
        if passes: time.sleep(max(0, start + len(took) / passes - time.monotonic()))
        ps = [r.randrange(size // 4096) for _ in range(16)]
        t = time.monotonic()
        for p in ps: m.madvise(mmap.MADV_WILLNEED, p * 4096, 4096)
        for p in ps: n += m[p * 4096]
        took.append(time.monotonic() - t)
    took.sort()
    print(f"{table}: 16 pages at once {len(took)} times{f', {passes} times a second' if passes else ''}: half within {took[len(took) // 2] * 1e3:.2f} ms, "
          f"99 of 100 within {took[len(took) * 99 // 100] * 1e3:.2f} ms, the slowest {took[-1] * 1e3:.1f} ms", flush=True)
    m.close()
    os.close(fd)


front(dense, 0, mb)
front(xs1, os.O_DIRECT, mb)
for f in more: front(f, 0, 50)
pages(15, 12)
pages(5, 0)
