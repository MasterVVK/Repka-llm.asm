#!/usr/bin/env python3
"""The model's files that this board has no disk for, as a directory that can only be read: their bytes come from the
board that has the original model, through ssh, as they are asked for. For a run of the whole model before there is a
second disk (docs/DESIGN.ru.md). The standard library alone, FUSE without libfuse; run by xsfwin.sh:

  SSH="ssh -T ..." SRC=user@board  python3 netdisk.py DIR --rate 50 --recipe X.xsr --model M.asmbin --overlay O.ovl
      --sums files.sums --file NAME=dense --file NAME=xs1 --file NAME=table:/path/there --file NAME=mtp:/path/there

  dense, xs0, xs1   put together by the recipe (scripts/xs_plan.py) from pieces of the model's file and its overlay; the
                    experts' rows are repacked here by the engine's own code (librepack.so, aarch64/xsrepack.s). Each
                    piece must have the CRC-32 that the recipe has for it
  other files       taken as they are, each block with the CRC-32 that files.sums has for it (netsums.py). One with blocks
                    of 4 KiB is read in just the pages that are asked for: the n-gram table

netserve.py is the other end: it comes there in ssh's command line, reads and writes nothing. A piece of each kind is
fetched and compared before the directory is there; then the log (the standard output) has a line "OK ...". A wrong
byte, an error over there, a connection that ends or that brings nothing for LIMIT seconds: "BAD ..." in the log, and
from then on every read here ends with an input/output error at once: whoever reads ends too, nobody waits for ever.
USR1: what has been read since the last time, into the log. TERM, or the end of the program that started this one:
the directory goes away. Killed outright: the kernel ends all reads with an error, and the empty mount can be undone."""
import argparse, array, bisect, collections, ctypes, errno, fcntl, json, os, select, shlex, signal, socket, stat, struct, subprocess, sys, time, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
LIMIT = float(os.environ.get("NETDISK_LIMIT", 10))      # s without an answer
AHEAD, KEEP = 8 << 20, 40 << 20         # bytes asked for ahead of a reader that goes front to back; bytes kept of a file
IDLE = 3                                # s without a read, then they are let go: the memory is wanted elsewhere
IN, OUT, REQ = struct.Struct("<IIQQIIIHH"), struct.Struct("<IiQ"), struct.Struct("<IIQII")
PIECE, MAX_READ = struct.Struct("<QQI4B4HII3Q"), 1 << 20
LOOKUP, FORGET, GETATTR, OPEN, READ, STATFS, RELEASE, FLUSH, INIT, OPENDIR, READDIR, RELEASEDIR, INTERRUPT, DESTROY, BATCH_FORGET = \
    1, 2, 3, 14, 15, 17, 18, 25, 26, 27, 28, 29, 36, 38, 42


class Broken(Exception):
    pass


class Net:
    """The connection. Requests go out together when the loop has none left to look at; answers come in their order."""

    def __init__(self, command, files):
        self.p = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.out, self.inp = self.p.stdin.fileno(), self.p.stdout.fileno()
        for fd in (self.out, self.inp):
            os.set_blocking(fd, False)
        try:
            fcntl.fcntl(self.inp, 1031, 1 << 20)                # F_SETPIPE_SZ
        except OSError:
            pass
        self.todo, self.number, self.last = bytearray(), 0, time.monotonic()
        self.head, self.body, self.got = bytearray(8), None, 0
        self.sizes = None
        self.wait = collections.deque([(0, 8 * files, self.hello)])

    def hello(self, data):
        self.sizes = struct.unpack(f"<{len(data) // 8}Q", data)

    def ask(self, f, at, n, done):
        if not self.wait:
            self.last = time.monotonic()
        self.number = self.number % 0x7fffffff + 1
        self.wait.append((self.number, n, done))
        self.todo += REQ.pack(self.number, f, at, n, 0)

    def alive(self):
        self.todo += REQ.pack(0, 0xffffffff, 0, 0, 0)

    def send(self):
        while self.todo:
            try:
                del self.todo[:os.write(self.out, self.todo)]
            except BlockingIOError:
                return
            except BrokenPipeError:
                raise Broken("the connection has ended")

    def come(self):
        """what has come; a file's function is called with each whole piece"""
        while True:
            into = self.head if self.body is None else self.body
            try:
                k = os.readv(self.inp, [memoryview(into)[self.got:]])
            except BlockingIOError:
                return
            if not k:
                raise Broken("the connection has ended")
            self.got += k
            self.last = time.monotonic()
            if self.got < len(into):
                continue
            self.got = 0
            if self.body is None:
                number, n = struct.unpack("<Ii", self.head)
                if not self.wait or number != self.wait[0][0]:
                    raise Broken("an answer that nobody has asked for")
                if n < 0:
                    raise Broken(f"an error over there: {os.strerror(-n)}")
                if n != self.wait[0][1]:
                    raise Broken(f"{n} bytes instead of {self.wait[0][1]}")
                self.body = bytearray(n)
            else:
                data, self.body = self.body, None
                self.wait.popleft()[2](data)


class Pages:
    """A file whose small pages are read here and there: only they are fetched, nothing is kept (the kernel does)."""

    def __init__(self, disk, name, index, size, sums):
        self.disk, self.name, self.index, self.size = disk, name, index, size
        self.block, self.first, self.sums = sums
        self.times, self.bytes = [], 0

    def right(self, at, data):
        v, b = memoryview(data), self.block
        for i in range(-(-at // b), -(-(at + len(data)) // b)):
            part = v[i * b - at:(i + 1) * b - at]
            if i >= self.first and (len(part) == b or i * b + len(part) == self.size) and zlib.crc32(part) != self.sums[i - self.first]:
                raise Broken(f"{self.name}: wrong bytes at {i * b}")

    def read(self, unique, at, n):
        t = time.monotonic()

        def done(data):
            self.right(at, data)
            self.disk.reply(unique, data)
            self.times.append(time.monotonic() - t)
            self.bytes += n
        self.disk.ask(unique, self.index, at, n, done)

    def probes(self):                           # a page in its middle
        at = self.size // 2 // self.block * self.block
        n = min(self.block, self.size - at)
        yield lambda ready: self.disk.net.ask(self.index, at, n, lambda data: (self.right(at, data), ready()))

    def idle(self, now):
        pass

    def told(self):
        t = sorted(self.times)
        self.times, n, self.bytes = [], self.bytes, 0
        return f"{len(t)} reads, {n / 1e6:.1f} MB, half within {t[len(t) // 2] * 1e3:.2f} ms, 99 of 100 within {t[len(t) * 99 // 100] * 1e3:.2f} ms, the slowest {t[-1] * 1e3:.1f} ms" if t else None


class Pieces:
    """A file put together from pieces, each fetched whole, compared and kept for a while.
    units: (offset, bytes, ready bytes or None, (file there, offset there, kind, rows, K), CRC-32), without a gap"""

    def __init__(self, disk, name, size, units):
        self.disk, self.name, self.size, self.units = disk, name, size, sorted(units, key=lambda u: u[0])
        end = 0
        for u in self.units:
            if u[0] != end:
                raise SystemExit(f"{name}: the recipe has nothing for byte {end}")
            end += u[1]
        if end != size:
            raise SystemExit(f"{name}: the recipe has {end} bytes of {size}")
        self.starts = [u[0] for u in self.units]
        self.have, self.kept = collections.OrderedDict(), 0     # number of a unit -> its bytes
        self.pending = {}                       # number of a unit -> what waits for it
        self.last, self.bytes, self.reads, self.when = -1, 0, 0, 0

    def idle(self, now):
        if self.have and not self.pending and now - self.when > IDLE:
            self.have.clear()
            self.kept = 0

    def fetch(self, j, wants=None):
        """wants(bytes) is called as soon as unit j is here"""
        at, n, ready, there, crc = self.units[j]
        if ready is None:
            ready = self.have.get(j)
        if ready is not None:
            if j in self.have:
                self.have.move_to_end(j)
            if wants:
                wants(ready)
            return
        if j in self.pending:
            if wants:
                self.pending[j].append(wants)
            return
        self.pending[j] = [wants] if wants else []
        f, off, kind, rows, K = there

        def done(data):
            if kind:
                data = self.disk.repack(data, rows, K, kind)
            if zlib.crc32(data) != crc:
                raise Broken(f"{self.name}: wrong bytes in the {n} at {at}")
            self.have[j] = data
            self.kept += n
            while self.kept > KEEP:
                self.kept -= len(self.have.popitem(last=False)[1])
            for w in self.pending.pop(j):
                w(data)
        self.disk.net.ask(f, off, n, done)

    def read(self, unique, at, n):
        a = bisect.bisect_right(self.starts, at) - 1
        b = bisect.bisect_left(self.starts, at + n)
        parts = [None] * (b - a)
        self.disk.open_reads.add(unique)

        def wants(i):
            lo, u = self.starts[a + i], self.units[a + i]

            def here(data):
                parts[i] = memoryview(data)[max(at - lo, 0):min(at + n - lo, u[1])]
                if all(p is not None for p in parts):
                    self.disk.reply(unique, *parts)
            return here
        for i in range(b - a):
            self.fetch(a + i, wants(i))
        self.reads += 1
        self.bytes += n
        self.when = time.monotonic()
        if a in (self.last, self.last + 1):
            ahead, j = 0, b
            while j < len(self.units) and ahead < AHEAD:
                self.fetch(j)
                ahead += self.units[j][1]
                j += 1
        self.last = b - 1

    def probes(self):                           # the first unit of each kind, from each file there
        seen = set()
        for j, u in enumerate(self.units):
            if u[2] is None and (u[3][0], u[3][2]) not in seen:
                seen.add((u[3][0], u[3][2]))
                yield lambda ready, j=j: self.fetch(j, lambda data: ready())

    def told(self):
        n, r, self.bytes, self.reads = self.bytes, self.reads, 0, 0
        return f"{r} reads, {n / 1e6:.1f} MB" if r else None


def library(path):
    f = ctypes.CDLL(path).xs_repack
    f.argtypes, f.restype = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint64, ctypes.c_uint32], None

    def repack(data, rows, K, kind):
        out = bytearray(len(data))
        a, b = (ctypes.c_char * len(data)).from_buffer(data), (ctypes.c_char * len(data)).from_buffer(out)
        f(ctypes.addressof(a), ctypes.addressof(b), rows, K, kind)
        return out
    return repack


class Disk:
    def __init__(self, a):
        self.dir, self.bad, self.open_reads, self.repack = a.dir, None, set(), None
        paths, plan = [], []                    # the files over there; what is to be seen here
        b = None
        if a.recipe:
            with open(a.recipe, "rb") as f:
                b = f.read()
            crc, size, _, model, overlay = struct.unpack_from("<IQQQQ", b, 12)
            if b[:8] != b"ASMXSR1\0" or size != len(b) or zlib.crc32(memoryview(b)[16:]) != crc:
                raise SystemExit(f"{a.recipe}: not a recipe, or damaged")
            paths += [(a.model, model)] + ([(a.overlay, overlay)] if overlay else [])
        sums = {}
        if a.sums:
            with open(a.sums, "rb") as f:
                for name, size, block, first in json.loads(f.readline()):
                    s = array.array("I")
                    s.frombytes(f.read(4 * (-(-size // block) - first)))
                    sums[name] = size, block, first, s
        for f in a.file:
            name, what = f.split("=", 1)
            if what in ("dense", "xs0", "xs1"):
                plan.append((name, self.by_recipe, (b, ("dense", "xs0", "xs1").index(what))))
            else:
                key, path = what.split(":", 1)
                size, block, first, s = sums[key]
                plan.append((name, self.as_it_is, (len(paths), size, block, first, s)))
                paths.append((path, size))
        with open(os.path.join(HERE, "netserve.py")) as f:
            code = f.read()
        there = "exec nice -n 10 taskset -c 0-3 python3 -I -c " + shlex.quote(code) + f" {a.rate:g} " + " ".join(shlex.quote(p) for p, _ in paths)
        self.net = Net(shlex.split(os.environ["SSH"]) + [os.environ["SRC"], there], len(paths))
        self.until(lambda: self.net.sizes is not None, 30)
        for (p, want), size in zip(paths, self.net.sizes):
            if size != want:
                raise Broken(f"{p}: {size} bytes there, not {want}")
        self.files = [(name, make(name, *more)) for name, make, more in plan]
        if any(isinstance(f, Pieces) and any(u[3] and u[3][2] for u in f.units) for _, f in self.files):
            self.repack = library(os.path.join(HERE, "librepack.so")) if not os.environ.get("NETDISK_NUMPY") else by_numpy(os.environ["NETDISK_NUMPY"])
        left = [None]
        for _, f in self.files:
            for probe in f.probes():
                left.append(None)
                probe(left.pop)
        left.pop()
        self.until(lambda: not left, 30)
        self.started = int(time.time())

    def by_recipe(self, name, b, which):
        n, _, blobs, _, at, blobs_at = struct.unpack_from("<4IQQ", b, 64)
        units = []
        for i in range(n):
            _, off, size, kind, there, to, _, rows, K, _, _, _, crc, *dst = PIECE.unpack_from(b, at + PIECE.size * i)
            if to >> which & 1:
                units.append((dst[which], size, None, (there, off, kind, rows, K), crc))
        for i in range(blobs):
            f, crc, off, size, where = struct.unpack_from("<IIQQQ", b, blobs_at + 32 * i)
            if f == which:
                units.append((off, size, b[where:where + size], None, crc))
        return Pieces(self, name, struct.unpack_from("<3Q", b, 96)[which], units)

    def as_it_is(self, name, index, size, block, first, sums):
        if block <= 4096:
            return Pages(self, name, index, size, (block, first, sums))
        return Pieces(self, name, size, [(at, min(block, size - at), None, (index, at, 0, 0, 0), sums[at // block]) for at in range(0, size, block)])

    def until(self, true, limit):               # before the directory is there
        end = time.monotonic() + limit
        while not true():
            self.net.send()
            if time.monotonic() > end:
                raise Broken(f"no answer for {limit} s")
            if select.select([self.net.inp], [], [], 1)[0]:
                self.net.come()

    # --- FUSE ---------------------------------------------------------------------------------------------------
    def mount(self):
        a, b = socket.socketpair()
        r = subprocess.run(["fusermount3", "-o", f"ro,nosuid,nodev,noatime,max_read={MAX_READ},fsname=netdisk", "--", self.dir],
                           env=dict(os.environ, _FUSE_COMMFD=str(a.fileno())), pass_fds=[a.fileno()], stderr=subprocess.PIPE, text=True)
        if r.returncode:                        # (AppArmor's profile of fusermount3 allows /root, /mnt, /media, /tmp, /run/user)
            raise Broken(f"{self.dir} cannot be mounted: {r.stderr.strip()}")
        _, extra, _, _ = b.recvmsg(1, socket.CMSG_LEN(4))
        self.fuse, = struct.unpack("i", extra[0][2][:4])
        a.close()
        b.close()
        os.set_blocking(self.fuse, False)

    def umount(self):
        subprocess.run(["fusermount3", "-u", "-z", "--", self.dir], check=False)

    def reply(self, unique, *parts, error=0):
        self.open_reads.discard(unique)
        try:
            os.writev(self.fuse, [OUT.pack(OUT.size + sum(map(len, parts)), -error, unique), *parts])
        except OSError as e:
            if e.errno not in (errno.ENOENT, errno.ENODEV):     # (who asked for it is gone; so is the directory)
                raise

    def ask(self, unique, index, at, n, done):
        self.open_reads.add(unique)
        self.net.ask(index, at, n, done)

    def attr(self, node):
        size, mode = (0, stat.S_IFDIR | 0o555) if node == 1 else (self.files[node - 2][1].size, stat.S_IFREG | 0o444)
        t = self.started
        return struct.pack("<6Q10I", node, size, -(-size // 512), t, t, t, 0, 0, 0, mode, 1, 0, 0, 0, 4096, 0)

    def requests(self):
        while True:
            try:
                b = os.read(self.fuse, 65536)
            except BlockingIOError:
                return True
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.EINTR):
                    continue
                if e.errno == errno.ENODEV:     # unmounted
                    return False
                raise
            _, op, unique, node, *_ = IN.unpack_from(b)
            body = memoryview(b)[IN.size:]
            if op in (FORGET, BATCH_FORGET, INTERRUPT):
                continue
            if op != INIT and not 1 <= node <= len(self.files) + 1 and op not in (DESTROY, STATFS):
                self.reply(unique, error=errno.ESTALE)
            elif op == READ:
                _, at, n = struct.unpack_from("<QQI", body)
                f = self.files[node - 2][1]
                n = min(n, max(f.size - at, 0))
                if self.bad:
                    self.reply(unique, error=errno.EIO)
                elif not n:
                    self.reply(unique)
                else:
                    f.read(unique, at, n)
            elif op == LOOKUP:
                name = bytes(body).split(b"\0")[0].decode(errors="replace")
                k = next((i for i, (n, _) in enumerate(self.files) if n == name), None) if node == 1 else None
                if k is None:
                    self.reply(unique, error=errno.ENOENT)
                else:
                    self.reply(unique, struct.pack("<4Q2I", k + 2, 0, 86400, 86400, 0, 0) + self.attr(k + 2))
            elif op == GETATTR:
                self.reply(unique, struct.pack("<Q2I", 86400, 0, 0) + self.attr(node))
            elif op in (OPEN, OPENDIR):
                write = op == OPEN and struct.unpack_from("<I", body)[0] & 3
                self.reply(unique, error=errno.EROFS) if write else self.reply(unique, struct.pack("<Q2I", 0, 2 if op == OPEN else 0, 0))   # FOPEN_KEEP_CACHE
            elif op == READDIR:
                _, at, n = struct.unpack_from("<QQI", body)
                out = b""
                for i, (name, kind) in enumerate([(".", 4), ("..", 4)] + [(f[0], 8) for f in self.files]):
                    e = name.encode()
                    e = struct.pack("<QQII", max(i, 1), i + 1, len(e), kind) + e
                    e += bytes(-len(e) % 8)
                    if i >= at and len(out) + len(e) <= n:
                        out += e
                self.reply(unique, out)
            elif op == INIT:
                _, minor, ahead, flags = struct.unpack_from("<4I", body)
                # ASYNC_READ, BIG_WRITES, ASYNC_DIO, PARALLEL_DIROPS, MAX_PAGES; 64 reads at once in the background
                self.reply(unique, struct.pack("<4I2H2I2HI28x", 7, min(minor, 31), min(ahead, MAX_READ), flags & 0x448021, 64, 48, 4096, 1, MAX_READ // 4096, 0, 0))
            elif op == STATFS:
                n = sum(f.size for _, f in self.files) // 4096
                self.reply(unique, struct.pack("<5Q4I24x", n, 0, 0, len(self.files), 0, 4096, 255, 4096, 0))
            elif op in (RELEASE, RELEASEDIR, FLUSH, DESTROY):
                self.reply(unique)
            else:
                self.reply(unique, error=errno.ENOSYS)

    def ends(self, why):
        self.bad = why
        print("BAD", why, flush=True)
        for u in list(self.open_reads):
            self.reply(u, error=errno.EIO)
        self.net.p.kill()

    def told(self):
        for name, f in self.files:
            t = f.told()
            if t:
                print(f"{name}: {t}", flush=True)

    def serve(self):
        poll = select.poll()
        poll.register(self.fuse, select.POLLIN)
        poll.register(self.net.inp, select.POLLIN)
        alive = time.monotonic()
        while True:
            ready = poll.poll(500)
            now = time.monotonic()
            for fd, _ in ready:
                if fd == self.fuse:
                    if not self.requests():
                        return
                elif not self.bad:
                    try:
                        self.net.come()
                    except Broken as e:
                        self.ends(str(e))
            if self.bad:
                if self.net:
                    poll.unregister(self.net.inp)
                    self.net = None
                continue
            try:
                if now - alive > 5:
                    self.net.alive()
                    alive = now
                    for _, f in self.files:
                        f.idle(now)
                self.net.send()
                if self.net.wait and now - self.net.last > LIMIT:
                    raise Broken(f"no answer for {LIMIT:g} s")
            except Broken as e:
                self.ends(str(e))


def by_numpy(scripts):                          # for tests on a host without an ARM
    sys.path.insert(0, scripts)
    import numpy, xs_plan
    return lambda data, rows, K, kind: xs_plan.repack(numpy.frombuffer(data, numpy.uint8).reshape(rows, -1), kind, K).tobytes()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("dir")
    p.add_argument("--rate", type=float, default=50)
    for o in ("recipe", "model", "overlay", "sums"):
        p.add_argument("--" + o)
    p.add_argument("--file", action="append", default=[])
    a = p.parse_args()
    parent = os.getppid()
    ctypes.CDLL(None).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG
    if os.getppid() != parent:
        sys.exit("who started this is gone")
    disk = None
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1 if disk and disk.bad else 0))
    try:
        disk = Disk(a)
        disk.mount()
    except Broken as e:
        print("BAD", e, flush=True)
        sys.exit(1)
    try:
        signal.signal(signal.SIGUSR1, lambda *_: disk.told())
        print("OK", a.dir, ", ".join(f"{n} {f.size}" for n, f in disk.files), flush=True)
        disk.serve()
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        disk.umount()
        disk.told()
        if disk.net:
            disk.net.p.kill()
    sys.exit(1 if disk.bad else 0)


if __name__ == "__main__":
    main()
