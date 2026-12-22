#!/usr/bin/env python3
"""Runs xspwin.sh here on a small model: xspack under QEMU, in real scopes of the user's systemd, with made-up
sensors, /proc/meminfo, dmesg and findmnt, and an ssh that runs the command here, with sensors of its own for the
other board; one case for each guard and each way to end early.

  test_xspwin.py WORK_DIR QEMU XSPACK MODEL.asmbin RECIPE.xsr STORE.xs0 [CASE...]
      WORK_DIR in a tmpfs; STORE.xs0: what has to come out (scripts/xs_plan.py --write)
"""
import concurrent.futures, filecmp, os, re, shutil, signal, subprocess, sys, time

WORK, QEMU, XSPACK, MODEL, RECIPE, STORE = (os.path.abspath(p) for p in sys.argv[1:7])
ONLY = sys.argv[7:]
HERE = os.path.dirname(os.path.abspath(__file__))
OLD = "[    1.000000] boot\n[  100.500000] mmc0: an old line\n"
MMC = "[  200.000000] mmc0: running CQE recovery\n"
ZONES = ["soc", "bigcore0", "bigcore1", "littlecore", "center", "gpu", "npu"]


class Board:                                    # its sensors, memory and kernel lines
    def __init__(self, d):
        self.d = d
        for i, z in enumerate(ZONES):
            self.put(f"sys/class/thermal/thermal_zone{i}/type", z + "-thermal\n")
            self.temp(i, 50)
        for n in ("nvme0n1p1", "mmcblk0"):
            self.sectors(n, 1000)
        self.put("sys/class/block/nvme0n1p1/dev", "259:1\n")
        self.mem(12000)
        self.put("dmesg", OLD)
        self.exe("dmesg", f"exec cat {d}/dmesg")

    def put(self, p, s, mode=0o644):
        p = os.path.join(self.d, p)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p + ".new", "w") as f:
            f.write(s)
        os.chmod(p + ".new", mode)
        os.rename(p + ".new", p)

    def exe(self, n, s): self.put("bin/" + n, "#!/bin/bash\n" + s + "\n", 0o755)
    def temp(self, i, c): self.put(f"sys/class/thermal/thermal_zone{i}/temp", f"{c * 1000}\n")
    def mem(self, mib): self.put("proc/meminfo", f"MemTotal: 16000000 kB\nMemFree: 1 kB\nMemAvailable:   {mib * 1024} kB\n")
    def sectors(self, n, w): self.put(f"sys/class/block/{n}/stat", f"1 0 1000 0 1 0 {w} 0 0 0 0\n")
    def klines(self, s): self.put("dmesg", OLD + s)


class Case:
    def __init__(self, name):
        self.name, self.d = name, os.path.join(WORK, name)
        shutil.rmtree(self.d, ignore_errors=True)
        self.a, self.b = Board(self.d + "/a"), Board(self.d + "/b")         # the Repka, the board with the model
        self.pkg, self.mnt = self.d + "/pkg", self.d + "/mnt"
        os.makedirs(self.pkg); os.makedirs(self.mnt)
        for f in ("xspwin.sh", "xspcopy.sh", "guard.sh"):
            shutil.copy(os.path.join(HERE, f), self.pkg)
        shutil.copy(os.path.join(HERE, "../scripts/xs_send.py"), self.pkg)
        shutil.copy(RECIPE, self.pkg + "/m.xsr")
        self.model = MODEL
        with open(self.pkg + "/xspack-arm64", "w") as f:
            f.write(f'#!/bin/bash\nexec {QEMU} {XSPACK} "$@"\n')
        os.chmod(self.pkg + "/xspack-arm64", 0o755)
        open(self.pkg + "/known_hosts", "w").write("none\n")
        self.file = self.mnt + "/m.xs0"
        self.a.put("fm_source", "/dev/nvme0n1p1 ext4\n"); self.a.put("fm_avail", "14000000000\n"); self.a.put("mp_dev", "259:1\n")
        self.a.exe("mountpoint", f"exec cat {self.a.d}/mp_dev")
        self.a.exe("findmnt", f'case "$*" in *AVAIL*) cat {self.a.d}/fm_avail;; *) [ -s {self.a.d}/fm_source ] && cat {self.a.d}/fm_source;; esac')
        self.a.exe("systemd-run", 'exec /usr/bin/systemd-run --user "$@"')
        self.a.exe("ssh", f'''while [[ $1 == -* ]]; do case $1 in -o|-c) shift 2;; *) shift;; esac; done
[ "$1" = root@model ] || exit 99; shift
[ -e {self.b.d}/refuse ] && {{ echo "Host key verification failed." >&2; exit 255; }}
export SYS={self.b.d}/sys PROC={self.b.d}/proc PATH={self.b.d}/bin:$PATH
case "$*" in *memfd*) echo $$ > {self.b.d}/copy.pid;; *) echo $$ > {self.b.d}/watch.pid;; esac
exec bash -c "$*"''')
        self.conf = {"MNT": self.mnt, "SYS": self.a.d + "/sys", "PROC": self.a.d + "/proc", "RATE": 18}

    def start(self):
        open(self.pkg + "/window.conf", "w").write(f"SRC=root@model MODEL={self.model} RECIPE=m.xsr NAME=m.xs0\n")
        names = ["xspwin.sh", "xspcopy.sh", "guard.sh", "xspack-arm64", "xs_send.py", "window.conf", "known_hosts", "m.xsr"]
        open(self.pkg + "/md5sums.txt", "w").write(subprocess.run(["md5sum"] + names, cwd=self.pkg, capture_output=True, text=True).stdout)
        self.a.put("conf.sh", "".join(f"{k}={v}\n" for k, v in self.conf.items()))
        env = dict(os.environ, PATH=self.a.d + "/bin:" + os.environ["PATH"], XSW_TEST=self.a.d + "/conf.sh")
        self.p = subprocess.Popen(["bash", self.pkg + "/xspwin.sh"], cwd="/", env=env, stdout=open(self.d + "/out.txt", "w"), stderr=subprocess.STDOUT,
                                  preexec_fn=lambda: [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGINT, signal.SIGHUP)])

    def text(self):
        for r in os.listdir(self.pkg):
            if r.startswith("res-") and os.path.exists(f"{self.pkg}/{r}/window.log"):
                return open(f"{self.pkg}/{r}/window.log", errors="replace").read()
        return open(self.d + "/out.txt", errors="replace").read()

    def until(self, s, t=60):
        end = time.time() + t
        while time.time() < end:
            if s in self.text():
                return True
            if self.p.poll() is not None:
                return s in self.text()
            time.sleep(0.05)
        return False

    def pid(self, n): return int(open(f"{self.b.d}/{n}.pid").read())


CASES = {}
def case(f): CASES[f.__name__] = f; return f

def finish(c, code, needs, stays=False):
    try:
        rc = c.p.wait(100)
    except subprocess.TimeoutExpired:
        c.p.kill(); rc = "no end"
    time.sleep(2.5 if code == -9 else 0.3)
    t, bad = c.text(), []
    if rc != code: bad.append(f"exit {rc}, not {code}")
    for n in needs:
        if not re.search(n, t): bad.append(f"no '{n}' in the log")
    if os.path.lexists(c.file) != stays: bad.append("the store is " + ("gone" if stays else "still there"))
    left = [l for l in subprocess.run(["ps", "-eo", "pid,args"], capture_output=True, text=True).stdout.splitlines() if c.d + "/" in l and "ps -eo" not in l]
    if left: bad.append(f"still running: {left[:3]}")
    return bad

def during(c, event, delay=1.5, step="pack"):
    c.start()
    if not c.until(f"{step}: PID"): return
    time.sleep(delay); event()

@case
def ok(c):
    during(c, lambda: c.a.sectors("nvme0n1p1", 90000))
    bad = finish(c, 0, ["all steps done", "every sum right", "the agent is not needed any more", "memory.max 734003200, memory.swap.max 0"], stays=True)
    if not bad and not filecmp.cmp(c.file, STORE, shallow=False): bad.append("the store differs from NumPy's")
    return bad
@case
def mmc_there(c): during(c, lambda: c.b.klines(MMC)); return finish(c, 3, ["STOP in pack: root@model: the kernel's log: .*CQE recovery", "not finished: removed"])
@case
def mmc_here(c): during(c, lambda: c.a.klines(MMC)); return finish(c, 3, ["STOP in pack: the kernel's log: .*CQE recovery", "not finished: removed"])
@case
def hot_there(c): during(c, lambda: c.b.temp(1, 86)); return finish(c, 3, ["STOP in pack: root@model: bigcore0-thermal at 86 C", "not finished: removed"])
@case
def hot_here(c): during(c, lambda: c.a.temp(2, 85)); return finish(c, 6, ["STOP in pack: bigcore1-thermal at 85 C", "not finished: removed"])
@case
def low_memory(c): during(c, lambda: c.a.mem(1500)); return finish(c, 5, ["STOP in pack: MemAvailable 1500 MiB", "not finished: removed"])
@case
def watch_lost(c): during(c, lambda: os.kill(c.pid("watch"), 9)); return finish(c, 8, ["STOP in pack: the connection to root@model has ended", "not finished: removed"])
@case
def watch_silent(c):
    c.conf["RATE"] = 8
    during(c, lambda: os.kill(c.pid("watch"), signal.SIGSTOP))
    return finish(c, 8, ["STOP in pack: no word from root@model", "not finished: removed"])
@case
def copy_lost(c): during(c, lambda: os.kill(c.pid("copy"), 9)); return finish(c, 1, ["the stream ends", "STOP: pack ended with rc 1", "not finished: removed"])
@case
def refused(c): c.b.put("refuse", ""); c.start(); return finish(c, 8, ["Host key verification failed.*not started"])
@case
def term(c): during(c, lambda: c.p.send_signal(signal.SIGTERM)); return finish(c, 143, ["stopped by TERM", "not finished: removed"])
@case
def killed(c): during(c, c.p_kill); return finish(c, -9, ["the script was killed; .* not finished: removed"])
@case
def killed_in_verify(c):
    with open(c.pkg + "/xspack-arm64", "w") as f:
        f.write(f'#!/bin/bash\ncase "$*" in *--verify*) sleep 4;; esac\nexec {QEMU} {XSPACK} "$@"\n')
    during(c, c.p_kill, 0.6, "verify"); return finish(c, -9, ["the script was killed; .* not finished: removed"])
@case
def bad_byte(c):                                # the other board reads one byte wrong
    c.model = c.d + "/model.asmbin"
    shutil.copy(MODEL, c.model)
    at = int(subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {os.path.join(HERE, '../scripts')!r}); import xs_send as s; r = s.Recipe({RECIPE!r}); "
                             "p = [p for p in r.pieces if p[3] & 2]; print(p[len(p) // 2][0] + 4567)"], capture_output=True, text=True).stdout)
    with open(c.model, "r+b") as f:
        f.seek(at); b = f.read(1); f.seek(at); f.write(bytes([b[0] ^ 4]))
    c.start(); return finish(c, 1, ["are not those of the recipe", "STOP: pack ended with rc 1", "not finished: removed"])
@case
def slow(c): c.conf["PACK_MAX"] = 4; c.start(); return finish(c, 7, ["STOP in pack: over its 4 s", "not finished: removed"])
@case
def bad_disk(c):                                # what verify reads is not what was written
    c.a.exe("systemd-run", f'case "$*" in *verify*) printf spoiled | dd of={c.file} bs=1 seek=150000000 conv=notrunc 2>/dev/null;; esac; exec /usr/bin/systemd-run --user "$@"')
    c.start(); return finish(c, 1, ["CRC-32", "STOP: verify ended with rc 1", "not finished: removed"])
@case
def is_there(c): open(c.file, "w").write("mine"); c.start(); r = finish(c, 2, ["exists already: not touched"], stays=True); return r + ([] if open(c.file).read() == "mine" else ["it was touched"])
@case
def other_disk(c): c.a.put("fm_source", "/dev/mmcblk0p2 ext4\n"); c.start(); return finish(c, 2, ["not /dev/nvme0n1p1 alone: not started"])
@case
def no_room(c): c.a.put("fm_avail", "100000000\n"); c.start(); return finish(c, 2, ["the store takes [0-9]+: not started"])
Case.p_kill = lambda self: self.p.send_signal(signal.SIGKILL)

@case
def wrong_md5(c):
    real = subprocess.run
    def spoiled(cmd, **k):
        r = real(cmd, **k)
        if cmd[0] == "md5sum": open(c.pkg + "/xs_send.py", "a").write("\n# changed\n")
        return r
    subprocess.run = spoiled
    try: c.start()
    finally: subprocess.run = real
    return finish(c, 2, ["md5 of xs_send.py: .*: not started"])


def run(name):
    c = Case(name)
    try:
        bad = CASES[name](c)
    except Exception as e:
        bad = [repr(e)]
    if not bad: shutil.rmtree(c.d, ignore_errors=True)
    print(f"{'ok  ' if not bad else 'FAIL'} {name} {'; '.join(bad)}", flush=True)
    return not bad

if __name__ == "__main__":
    os.makedirs(WORK, exist_ok=True)
    names = ONLY or [n for n in CASES if n != "wrong_md5"]
    with concurrent.futures.ThreadPoolExecutor(10) as ex:
        good = list(ex.map(run, names))
    if not ONLY: good.append(run("wrong_md5"))
    print(f"{sum(good)} of {len(good)} cases right")
    sys.exit(0 if all(good) else 1)
