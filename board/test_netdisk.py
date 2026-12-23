#!/usr/bin/env python3
"""netdisk.py here, the other board played by this host: every byte of the small model's files through the directory, read
in each way the engine reads, and each way for the connection to fail.

  test_netdisk.py WORK_DIR MODEL.asmbin PREFIX SCRIPTS [CASE...]
      PREFIX.xsr, .dense.asmbin, .xs0, .xs1: a recipe of MODEL and its files; SCRIPTS: the directory of xs_plan.py
"""
import mmap, os, random, re, shutil, signal, subprocess, sys, threading, time

WORK, MODEL, PREFIX, SCRIPTS = (os.path.abspath(p) for p in sys.argv[1:5])
ONLY, HERE = sys.argv[5:], os.path.dirname(os.path.abspath(__file__))
FILES = dict(dense=PREFIX + ".dense.asmbin", xs0=PREFIX + ".xs0", xs1=PREFIX + ".xs1")


class Dir:
    def __init__(self, name, model=MODEL, limit=2, rate=2000, ssh='exec bash -c "${@: -1}"', table=None):
        self.d = os.path.join(WORK, name)
        shutil.rmtree(self.d, ignore_errors=True)
        os.makedirs(self.d + "/mnt")
        self.mnt = self.d + "/mnt"
        with open(self.d + "/ssh", "w") as f: f.write("#!/bin/bash\n" + ssh + "\n")
        os.chmod(self.d + "/ssh", 0o755)
        self.table = self.d + "/table"          # small pages, and a header that is not compared
        with open(self.table, "wb") as f: f.write(random.Random(1).randbytes(20_000_123))
        subprocess.run([sys.executable, HERE + "/netsums.py", self.d + "/sums", f"table={self.table}:4096:5000", f"big={self.table}:1048576"], check=True, stdout=subprocess.DEVNULL)
        if table: table(self.table)
        self.log = open(self.d + "/log", "w")
        self.p = subprocess.Popen([sys.executable, "-I", HERE + "/netdisk.py", self.mnt, "--rate", str(rate), "--recipe", PREFIX + ".xsr", "--model", model, "--sums", self.d + "/sums"]
                                  + [f"--file={k}.bin={k}" for k in FILES] + [f"--file=table=table:{self.table}", f"--file=big=big:{self.table}"],
                                  env=dict(os.environ, SSH=self.d + "/ssh -T", SRC="there", NETDISK_LIMIT=str(limit), NETDISK_NUMPY=SCRIPTS), stdout=self.log, stderr=subprocess.STDOUT)
        end = time.time() + 40
        while time.time() < end and self.p.poll() is None and not re.search("^(OK|BAD) ", self.text(), re.M): time.sleep(0.05)

    def text(self): return open(self.d + "/log").read()
    def server(self): return [int(l.split()[0]) for l in subprocess.run(["ps", "-eo", "pid,args"], capture_output=True, text=True).stdout.splitlines() if "netserve" in l and self.table in l and " -I -c " in l]
    def end(self, needs=(), code=0, sig=signal.SIGTERM):    # -> what is wrong
        if sig: self.p.send_signal(sig)
        try: rc = self.p.wait(15)
        except subprocess.TimeoutExpired: self.p.kill(); rc = "no end"
        time.sleep(0.5)
        t = self.text()
        bad = [f"no '{n}' in the log: {t[-300:]}" for n in needs if not re.search(n, t)]
        if rc != code: bad.append(f"exit {rc}, not {code}: {t[-300:]}")
        if sig != signal.SIGKILL and self.mnt in open("/proc/mounts").read(): bad.append("still mounted")
        if self.server(): bad.append("the other end still runs")
        subprocess.run(["fusermount3", "-u", "-z", self.mnt], stderr=subprocess.DEVNULL)
        return bad


def error(f, *a):                               # the error of f(*a) and how long it took
    t = time.time()
    try: f(*a); e = None
    except OSError as x: e = x.errno
    return e, time.time() - t


CASES = {}
def case(f): CASES[f.__name__] = f; return f

@case
def every_byte(_):
    d, bad = Dir("every_byte"), []
    if sorted(os.listdir(d.mnt)) != sorted([k + ".bin" for k in FILES] + ["table", "big"]): bad.append(f"the directory has {os.listdir(d.mnt)}")
    for k, real in list(FILES.items()) + [("table", d.table), ("big", d.table)]:
        seen = f"{d.mnt}/{k}.bin" if k in FILES else f"{d.mnt}/{k}"
        if os.path.getsize(seen) != os.path.getsize(real): bad.append(f"{k}: another size")
        if subprocess.run(["cmp", seen, real]).returncode: bad.append(f"{k}: other bytes")
    return bad + d.end(["^OK ", "table: [0-9]+ reads, 20.0 MB, half within", "dense.bin: [0-9]+ reads"])
@case
def as_the_engine(_):                           # O_DIRECT, 1 MiB; mapped pages asked for at once; 1 MiB reads without reads ahead
    d, bad, r = Dir("as_the_engine"), [], random.Random(3)
    real, fd, buf = open(FILES["xs1"], "rb").read(), os.open(d.mnt + "/xs1.bin", os.O_RDONLY | os.O_DIRECT), mmap.mmap(-1, 1 << 20)
    for at in list(range(0, len(real), 1 << 20)) + [r.randrange(len(real) // 4096) * 4096 for _ in range(200)]:
        n = os.preadv(fd, [buf], at)
        if buf[:n] != real[at:at + (1 << 20)]: bad.append(f"O_DIRECT at {at}: {n} other bytes")
    os.close(fd)
    real, fd = open(d.table, "rb").read(), os.open(d.mnt + "/table", os.O_RDONLY)
    m = mmap.mmap(fd, len(real), prot=mmap.PROT_READ, flags=mmap.MAP_SHARED)
    m.madvise(mmap.MADV_RANDOM)
    slow = []
    for _ in range(100):
        ps, t = [r.randrange(len(real) // 4096) for _ in range(16)], time.time()
        for p in ps: m.madvise(mmap.MADV_WILLNEED, p * 4096, 4096)
        for p in ps:
            if m[p * 4096:p * 4096 + 4096] != real[p * 4096:p * 4096 + 4096]: bad.append(f"page {p}")
        slow.append(time.time() - t)
    print(f"  16 pages at once: half within {sorted(slow)[50] * 1e3:.2f} ms")
    m.close(); os.close(fd)
    real, fd, at = open(FILES["dense"], "rb").read(), os.open(d.mnt + "/dense.bin", os.O_RDONLY), 0
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
    t = time.time()
    while b := os.pread(fd, 1 << 20, at):
        if b != real[at:at + len(b)]: bad.append(f"1 MiB at {at}")
        at += len(b)
    print(f"  dense front to back: {at / 1e6 / (time.time() - t):.0f} MB/s")
    os.close(fd)
    m = mmap.mmap(os.open(d.mnt + "/big", os.O_RDONLY), 0, prot=mmap.PROT_READ)
    if m[:] != open(d.table, "rb").read(): bad.append("big, mapped: other bytes")
    m.close()
    d.p.send_signal(signal.SIGUSR1); time.sleep(0.3)
    return bad + ([] if re.search("table: 13[0-9][0-9] reads, .*half within", d.text()) else ["USR1 says nothing"]) + d.end()
@case
def many_at_once(_):                            # readers of different files, at different places
    d, bad = Dir("many_at_once"), []
    def reader(k, real, seed):
        r, a, b = random.Random(seed), open(real, "rb"), open(f"{d.mnt}/{k}", "rb", buffering=0)
        for _ in range(60):
            at, n = r.randrange(os.path.getsize(real)), r.randrange(1, 3 << 20)
            a.seek(at); b.seek(at)
            want, got = a.read(n), b""
            while len(got) < len(want): got += b.read(len(want) - len(got))
            if got != want: bad.append(f"{k}: {n} at {at}")
    ts = [threading.Thread(target=reader, args=(k, real, i)) for i, (k, real) in enumerate([(k + ".bin", f) for k, f in FILES.items()] + [("table", d.table), ("big", d.table)] * 2)]
    for t in ts: t.start()
    for t in ts: t.join()
    return bad + d.end()
@case
def pace(_):                                    # no faster than --rate
    d, t = Dir("pace", rate=50), time.time()
    n = len(open(FILES["xs1"], "rb").read()); n = 0
    with open(d.mnt + "/dense.bin", "rb", buffering=0) as f:
        while time.time() - t < 3: n += len(f.read(1 << 20))
    v = n / 1e6 / (time.time() - t)
    print(f"  {v:.0f} MB/s with --rate 50")
    return ([] if 30 < v < 56 else [f"{v:.0f} MB/s"]) + d.end()
@case
def the_other_end_dies(_):
    d, got = Dir("the_other_end_dies", rate=20), []
    t = threading.Thread(target=lambda: got.append(error(lambda: open(d.mnt + "/dense.bin", "rb").read()))); t.start()
    time.sleep(0.7)
    for p in d.server(): os.kill(p, signal.SIGKILL)
    t.join(10)
    e = error(lambda: open(d.mnt + "/xs1.bin", "rb").read(4096))
    return ([] if got and got[0][0] == 5 and got[0][1] < 3 else [f"the reader: {got}"]) + ([] if e[0] == 5 and e[1] < 0.5 else [f"the next: {e}"]) + d.end(["BAD the connection has ended"], 1)
@case
def the_other_end_hangs(_):
    d, got = Dir("the_other_end_hangs"), []
    ps = d.server()
    for p in ps: os.kill(p, signal.SIGSTOP)
    fd = os.open(d.mnt + "/table", os.O_RDONLY)
    e = error(lambda: os.pread(fd, 4096, 4096 * 77)); f = error(lambda: os.pread(fd, 4096, 4096 * 99))
    os.close(fd)
    bad = d.end(["BAD no answer for 2 s"], 1)
    for p in ps:
        try: os.kill(p, signal.SIGKILL)
        except ProcessLookupError: pass
    return ([] if e[0] == 5 and 1.5 < e[1] < 4 else [f"the reader: {e}"]) + ([] if f[0] == 5 and f[1] < 0.5 else [f"the next: {f}"]) + [b for b in bad if "other end" not in b]
@case
def idle_is_no_end(_):                          # nobody reads for longer than LIMIT, and longer than the other end waits for a sign
    d = Dir("idle_is_no_end", limit=1)
    time.sleep(33)
    return ([] if open(d.mnt + "/table", "rb").read(10) == open(d.table, "rb").read(10) else ["other bytes"]) + d.end()
@case
def wrong_page(_):
    def spoil(t):
        with open(t, "r+b") as f: f.seek(4096 * 1000 + 17); f.write(b"spoiled")
    d = Dir("wrong_page", table=spoil)
    fd = os.open(d.mnt + "/table", os.O_RDONLY)
    a, b = error(lambda: os.pread(fd, 4096, 4096 * 999)), error(lambda: os.pread(fd, 4096, 4096 * 1000))
    os.close(fd)
    return ([] if a[0] is None else [f"the page before: {a}"]) + ([] if b[0] == 5 else [f"the page: {b}"]) + d.end(["BAD table: wrong bytes at 4096000"], 1)
@case
def wrong_model(_):                             # a piece of an expert that differs in one bit
    import struct
    b = open(PREFIX + ".xsr", "rb").read()
    n, _, _, _, at = struct.unpack_from("<4IQ", b, 64)
    ps = [struct.unpack_from("<QQI4B4HII3Q", b, at + 64 * i) for i in range(n)]
    p = [p for p in ps if p[3] and p[5] >> 2 & 1][3]
    d = WORK + "/other.asmbin"
    shutil.copyfile(MODEL, d)
    with open(d, "r+b") as f: f.seek(p[1] + 1000); c = f.read(1); f.seek(p[1] + 1000); f.write(bytes([c[0] ^ 4]))
    m = Dir("wrong_model", model=d)
    e = error(lambda: open(m.mnt + "/xs1.bin", "rb").read())
    os.remove(d)
    return ([] if e[0] == 5 else [f"{e}"]) + m.end([f"BAD xs1.bin: wrong bytes in the {p[2]} at {p[15]}"], 1)
@case
def no_way(_): d = Dir("no_way", ssh="echo no route >&2; exit 255"); return d.end(["no route", "BAD the connection has ended"], 1, None)
@case
def no_file(_): d = Dir("no_file", model="/nowhere/m.asmbin"); return d.end(["No such file", "BAD the connection has ended"], 1, None)
@case
def other_size(_):
    def longer(t):
        with open(t, "ab") as f: f.write(b"x")
    d = Dir("other_size", table=longer); return d.end(["BAD .*20000124 bytes there, not 20000123"], 1, None)
@case
def killed(_):                                  # outright: readers get an error, the mount can be undone
    d = Dir("killed", rate=20); got = []
    t = threading.Thread(target=lambda: got.append(error(lambda: open(d.mnt + "/dense.bin", "rb").read()))); t.start()
    time.sleep(0.7)
    bad = d.end((), -9, signal.SIGKILL)
    t.join(5)
    return bad + ([] if got and got[0][0] else [f"the reader: {got}"]) + (["still mounted"] if d.mnt in open("/proc/mounts").read() else [])
@case
def parent_gone(_):                             # who started it is killed: the directory goes away
    d = Dir("parent_gone"); d.end()
    q = subprocess.Popen(["bash", "-c", f'"$@" > {d.d}/log2 2>&1 & echo $!; wait', "-"] + d.p.args, env=dict(os.environ, SSH=d.d + "/ssh -T", SRC="there", NETDISK_NUMPY=SCRIPTS), stdout=subprocess.PIPE, text=True)
    pid = int(q.stdout.readline())
    for _ in range(200):
        if os.path.exists(d.d + "/log2") and "OK " in open(d.d + "/log2").read(): break
        time.sleep(0.05)
    seen = d.mnt in open("/proc/mounts").read()
    q.kill(); time.sleep(1.5)
    return ([] if seen else ["not mounted at all: " + open(d.d + "/log2").read()]) + (["still mounted"] if d.mnt in open("/proc/mounts").read() else []) + (["it still runs"] if os.path.exists(f"/proc/{pid}") else [])

os.makedirs(WORK, exist_ok=True)
names, good = ONLY or list(CASES), 0
for n in names:
    try: bad = CASES[n](None)
    except Exception as e: bad = [repr(e)]
    good += not bad
    if not bad: shutil.rmtree(os.path.join(WORK, n), ignore_errors=True)
    print(f"{'ok  ' if not bad else 'FAIL'} {n} {'; '.join(bad)}", flush=True)
print(f"{good} of {len(names)} cases right")
sys.exit(good != len(names))
