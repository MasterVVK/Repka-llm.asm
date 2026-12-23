#!/usr/bin/env python3
"""
Whole files from one board to another without hurry; for board/xspwin.sh (KIND=files):

  python3 -I filecopy.py LIST send RATE        where the files are: their bytes, one after the other, to the standard
                                               output, RATE MB/s at most
  python3 -I filecopy.py LIST recv DIR         from the standard input to DIR/NAME.part
  python3 -I filecopy.py LIST check DIR RATE   each DIR/NAME.part read back from the disk; if all are right they get
                                               their NAMEs. RATE 0: no limit

  python3 -I filecopy.py copy FROM TO RATE     one file from one disk of a board to another, for board/xscwin.sh: TO must
                                               not exist; what is written is not compared here
  python3 -I filecopy.py parts PARTS FROM TO RATE   the same, for board/xsdwin.sh, but only some parts of the file, each at
                                               its old place; all else in TO is a hole, which takes no room and reads as
                                               zeros. PARTS: lines OFFSET BYTES, whole pages, in order. TO gets its name
                                               when its disk gives back what was read from FROM

LIST has a line for each file: NAME BYTES ALGORITHM SUM PATH, with NAME here, PATH there and hashlib's ALGORITHM. The
sum is compared three times: of what the one board has read, of what has come over, of what the other's disk gives
back. Both disks are asked for one MiB at a time, past the page cache. Nothing that exists is written over. Standard
library alone. Exit code 1: something is not as the list says.
"""
import errno, hashlib, mmap, os, sys, time

PAGE, BLOCK, SLACK = 4096, 1 << 20, 0.25


def die(text):
    print(text, file=sys.stderr, flush=True)
    sys.exit(1)


def listed(path):
    files = []
    for line in open(path, encoding="utf-8"):
        if line.strip() and not line.startswith("#"):
            name, size, algorithm, digest, source = line.split(None, 4)
            if "/" in name or name in (".", "..") or int(size) <= 0:
                die(f"{path}: a wrong line: {line.strip()}")
            files.append((name, int(size), algorithm, digest.lower(), source.strip()))
    return files or die(f"{path}: no files")


class Pace:
    """RATE MB/s at most; a delay is made up for by SLACK seconds"""
    def __init__(self, rate):
        self.rate, self.due = rate * 1e6, time.monotonic()

    def __call__(self, size):
        if self.rate:
            now = time.monotonic()
            self.due = max(self.due, now - SLACK) + size / self.rate
            if self.due > now:
                time.sleep(self.due - now)


def direct(path, flags, mode=0o600):
    try:
        return os.open(path, flags | os.O_DIRECT, mode)
    except OSError as e:                        # (a tmpfs has none)
        if e.errno != errno.EINVAL:
            raise
        return os.open(path, flags & ~os.O_EXCL, mode)


def blocks(path, size, rate):
    """the file's bytes as views of one buffer"""
    fd, pace, buf = direct(path, os.O_RDONLY), Pace(rate), mmap.mmap(-1, BLOCK)
    if os.fstat(fd).st_size != size:
        die(f"{path}: {os.fstat(fd).st_size} bytes, not {size}")
    view = memoryview(buf)
    for at in range(0, size, BLOCK):
        want, got = min(BLOCK, size - at), 0
        while got < want:
            k = os.preadv(fd, [view[got:]], at + got)
            if k <= 0 or (k % PAGE and got + k < want):
                die(f"{path}: ends at {at + got + max(k, 0)}")
            got += k
        pace(want)
        yield view[:want]
    os.close(fd)


def compare(what, h, digest):
    if h.hexdigest() != digest:
        die(f"{what}: {h.name} {h.hexdigest()}, not {digest}")


def send(files, rate):
    for name, size, algorithm, digest, source in files:
        h = hashlib.new(algorithm)
        for b in blocks(source, size, rate):
            h.update(b)
            while b:
                b = b[os.write(1, b):]
        compare(source, h, digest)
        print(f"{name}: sent, {algorithm} as in the list", file=sys.stderr, flush=True)


def recv(files, where):
    if any(os.path.lexists(os.path.join(where, n + e)) for n, *_ in files for e in ("", ".part")):
        die(f"{where}: some of the files exist already")
    buf = mmap.mmap(-1, BLOCK)
    view, told = memoryview(buf), time.monotonic()
    for name, size, algorithm, digest, _ in files:
        part = os.path.join(where, name + ".part")
        fd, h = direct(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL), hashlib.new(algorithm)
        os.posix_fallocate(fd, 0, -(-size // PAGE) * PAGE)
        stream = disk = slow = 0.0              # seconds: which of the two holds the copy up
        for at in range(0, size, BLOCK):
            want, got, t = min(BLOCK, size - at), 0, time.monotonic()
            while got < want:
                k = sys.stdin.buffer.readinto(view[got:want])
                if not k:
                    die(f"{name}: the stream ends at {at + got} of {size}")
                got += k
            stream += time.monotonic() - t
            h.update(view[:want])
            whole = -(-want // PAGE) * PAGE
            view[want:whole] = bytes(whole - want)
            t = time.monotonic()
            if os.pwrite(fd, view[:whole], at) != whole:
                die(f"{part}: a short write at {at}")
            disk, slow = disk + time.monotonic() - t, max(slow, time.monotonic() - t)
            if time.monotonic() - told >= 5:
                told = time.monotonic()
                print(f"{name}: {(at + want) / 1e6:.0f} of {size / 1e6:.0f} MB; waited {stream:.0f} s for the stream, {disk:.0f} s for the disk, "
                      f"{slow * 1e3:.0f} ms for the slowest write", flush=True)
        os.ftruncate(fd, size)
        os.fsync(fd)
        os.close(fd)
        compare(f"{name} as it came", h, digest)
        print(f"{name}: written, {size} bytes, {algorithm} as in the list", flush=True)
    if sys.stdin.buffer.read(1):
        die("the stream goes on after the last file")


def copy(source, there, rate):
    size, told, t0 = os.stat(source).st_size, time.monotonic(), time.monotonic()
    fd = direct(there, os.O_WRONLY | os.O_CREAT | os.O_EXCL)
    os.posix_fallocate(fd, 0, size)
    at, slow = 0, 0.0
    for b in blocks(source, size, rate):        # (whole pages: the views end where the file does)
        if len(b) % PAGE:
            die(f"{source}: {size} bytes are not whole pages")
        t = time.monotonic()
        if os.pwrite(fd, b, at) != len(b):
            die(f"{there}: a short write at {at}")
        slow = max(slow, time.monotonic() - t)
        at += len(b)
        if time.monotonic() - told >= 5:
            told = time.monotonic()
            print(f"{at / 1e6:.0f} of {size / 1e6:.0f} MB, the slowest write {slow * 1e3:.0f} ms", flush=True)
    os.fsync(fd)
    os.close(fd)
    print(f"{there}: written, {size} bytes in {time.monotonic() - t0:.0f} s, the slowest write {slow * 1e3:.0f} ms", flush=True)


def named(part):
    """NAME.part is right: NAME (link does not write over a file, rename would)"""
    os.link(part, part[:-5])
    os.unlink(part)


def ranges(path, size):
    found, end = [], 0
    for line in open(path):
        at, n = map(int, line.split())
        if at < end or n <= 0 or at % PAGE or n % PAGE or at + n > -(-size // PAGE) * PAGE:
            die(f"{path}: a wrong line: {line.strip()}")
        found.append((at, n))
        end = at + n
    return found or die(f"{path}: no parts")


def pieces(path, where, size, rate, h):
    """(place, bytes) of these ranges, whole pages, a MiB at most, past the page cache; h gets them all"""
    fd, pace, view = direct(path, os.O_RDONLY), Pace(rate), memoryview(mmap.mmap(-1, BLOCK))
    if os.fstat(fd).st_size != size:
        die(f"{path}: {os.fstat(fd).st_size} bytes, not {size}")
    for first, n in where:
        for at in range(first, first + n, BLOCK):
            want = min(BLOCK, first + n - at)
            got = os.preadv(fd, [view[:want]], at)
            if got != min(want, size - at):
                die(f"{path}: {got} of {want} bytes at {at}")
            view[got:want] = bytes(want - got)  # (the file's last page)
            h.update(view[:want])
            pace(want)
            yield at, view[:want]
    os.close(fd)


def parts(which, source, there, rate):
    size, t0, told = os.stat(source).st_size, time.monotonic(), time.monotonic()
    where, h, back = ranges(which, size), hashlib.sha256(), hashlib.sha256()
    if os.path.lexists(there):
        die(f"{there}: exists already")
    fd = direct(there + ".part", os.O_WRONLY | os.O_CREAT | os.O_EXCL)
    os.ftruncate(fd, size)
    whole, done, slow = sum(n for _, n in where), 0, 0.0
    for at, n in where:                         # (a part in one piece on the disk, if it has room for that)
        if n > PAGE:
            os.posix_fallocate(fd, at, n)
    for at, b in pieces(source, where, size, rate, h):
        t = time.monotonic()
        if os.pwrite(fd, b, at) != len(b):
            die(f"{there}: a short write at {at}")
        done, slow = done + len(b), max(slow, time.monotonic() - t)
        if time.monotonic() - told >= 5:
            told = time.monotonic()
            print(f"{done / 1e6:.0f} of {whole / 1e6:.0f} MB, the slowest write {slow * 1e3:.0f} ms", flush=True)
    os.ftruncate(fd, size)                      # (its last page may not be a whole one)
    os.fsync(fd)
    os.close(fd)
    print(f"{there}: {len(where)} parts written, {whole} of {size} bytes in {time.monotonic() - t0:.0f} s", flush=True)
    t0 = time.monotonic()
    for _ in pieces(there + ".part", where, size, 0, back):
        pass
    compare(f"{there} from the disk", back, h.hexdigest())
    named(there + ".part")
    print(f"{there}: read back, as they were in {source}, {whole / 1e6 / max(time.monotonic() - t0, 1e-3):.0f} MB/s", flush=True)


def check(files, where, rate):
    for name, size, algorithm, digest, _ in files:
        h, t = hashlib.new(algorithm), time.monotonic()
        for b in blocks(os.path.join(where, name + ".part"), size, rate):
            h.update(b)
        compare(f"{name} from the disk", h, digest)
        print(f"{name}: read back, {algorithm} as in the list, {size / 1e6 / (time.monotonic() - t):.0f} MB/s", flush=True)
    for name, *_ in files:
        named(os.path.join(where, name + ".part"))
    fd = os.open(where, os.O_RDONLY)
    os.fsync(fd)


if __name__ == "__main__":
    if sys.argv[1] == "copy":
        copy(sys.argv[2], sys.argv[3], float(sys.argv[4]))
        sys.exit(0)
    if sys.argv[1] == "parts":
        parts(sys.argv[2], sys.argv[3], sys.argv[4], float(sys.argv[5]))
        sys.exit(0)
    files, what, n = listed(sys.argv[1]), sys.argv[2], sys.argv[3:]
    if what == "send":
        try:
            send(files, float(n[0]))
        except BrokenPipeError:
            die("the other side has gone")
    elif what == "recv":
        recv(files, n[0])
    else:
        check(files, n[0], float(n[1]))
