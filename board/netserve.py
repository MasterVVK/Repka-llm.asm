"""The other end of netdisk.py, on the board that has the model's files. It comes there through ssh's command line, runs from
memory and writes nothing: python3 -I -c "$(cat netserve.py)" RATE_MB_S FILE...

Requests on the standard input, 24 bytes each: u32 number, u32 file (its place on the command line), u64 offset, u32
bytes, u32 0; file 0xffffffff asks for nothing (a sign of life). Answers on the standard output, in the same order: u32
number, i32 bytes that follow or -errno, the bytes. The first answer, number 0, is for all files: their sizes, u64 each.

Large pieces are read past the page cache (O_DIRECT) and small ones through it: what the board has there stays there.
All requests that have come are announced to the disk before the first one is read, so 16 small reads take little more
than one. No more than RATE_MB_S altogether. It ends with its input, or after 30 s without a request."""
import errno, mmap, os, select, struct, sys, time

REQ = struct.Struct("<IIQII")
BIG = 65536


def serve(rate, paths, inp=0, out=1, quiet=30):
    files = []
    for p in paths:
        fd = os.open(p, os.O_RDONLY)
        try:
            direct = os.open(p, os.O_RDONLY | os.O_DIRECT)
        except OSError:
            direct = fd                         # (a file system without it)
        files.append((fd, direct, os.fstat(fd).st_size))
    buf = mmap.mmap(-1, (4 << 20) + 8192)
    view = memoryview(buf)

    def put(*parts):
        for p in parts:
            p = memoryview(p)
            while p:
                p = p[os.write(out, p):]

    def read(fd, direct, at, n):                # -> a view of n bytes
        lo, skip = (at // 4096 * 4096, at % 4096) if direct != fd else (at, 0)
        want = -(-(skip + n) // 4096) * 4096 if direct != fd else n
        got = 0
        while got < skip + n:
            k = os.preadv(direct, [view[got:want]], lo + got)
            if k <= 0:
                raise OSError(errno.EIO, "short")
            got += k
        return view[skip:skip + n]

    put(struct.pack("<Ii", 0, 8 * len(files)), struct.pack(f"<{len(files)}Q", *(f[2] for f in files)))
    have, due = b"", time.monotonic()
    while True:
        if not select.select([inp], [], [], quiet)[0]:
            return "nobody asks any more"
        more = os.read(inp, 1 << 20)
        if not more:
            return ""
        have += more
        whole = len(have) // REQ.size * REQ.size
        todo = [r for r in REQ.iter_unpack(have[:whole]) if r[1] != 0xffffffff]
        have = have[whole:]
        for _, f, at, n, _ in todo:
            if f < len(files) and n < BIG:
                os.posix_fadvise(files[f][0], at, n, os.POSIX_FADV_WILLNEED)
        for number, f, at, n, _ in todo:
            now = time.monotonic()
            if due > now:
                time.sleep(due - now)
            due = max(due, now - 0.05) + n / rate / 1e6
            try:
                if f >= len(files) or n > 4 << 20 or at + n > files[f][2]:
                    raise OSError(errno.EINVAL, "no such piece")
                fd, direct, _ = files[f]
                data = read(fd, direct if n >= BIG else fd, at, n)
            except OSError as e:
                put(struct.pack("<Ii", number, -(e.errno or errno.EIO)))
                continue
            put(struct.pack("<Ii", number, n), data)


if __name__ == "__main__":
    try:
        word = serve(float(sys.argv[1]), sys.argv[2:])
    except BrokenPipeError:
        word = "the connection has ended"
    if word:
        sys.exit("netserve: " + word)
