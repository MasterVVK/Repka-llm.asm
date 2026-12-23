#!/usr/bin/env python3
"""Runs xspwin.sh here on a small model and a board of fakeboard.py: xspack under QEMU, and an ssh that runs the command
here, with sensors of its own for the other board; one case for each guard and each way to end early.

  test_xspwin.py WORK_DIR QEMU XSPACK MODEL.asmbin PREFIX [CASE...]
      WORK_DIR in a tmpfs; PREFIX.xsr, .dense.asmbin, .xs0, .xs1: the recipe and what has to come out (xs_plan.py --write)
"""
import filecmp, hashlib, os, random, shutil, signal, subprocess, sys, time
from fakeboard import Board, Window, run_all

WORK, QEMU, XSPACK, MODEL, PREFIX = (os.path.abspath(p) for p in sys.argv[1:6])
ONLY, RECIPE = sys.argv[6:], PREFIX + ".xsr"
HERE = os.path.dirname(os.path.abspath(__file__))
MMC = "[  200.000000] mmc0: running CQE recovery\n"


class Case(Window):
    script = "xspwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        self.b, self.mnt = Board(self.d + "/b"), self.d + "/mnt"                # the board with the model; the disk
        os.makedirs(self.mnt)
        self.names = ["xspwin.sh", "xspcopy.sh", "guard.sh", "filecopy.py", "xs_send.py"]
        for f in self.names: shutil.copy(os.path.join(HERE, f if f != "xs_send.py" else "../scripts/xs_send.py"), self.pkg)
        shutil.copy(RECIPE, self.pkg + "/m.xsr")
        self.xspack("")
        open(self.pkg + "/known_hosts", "w").write("none\n")
        self.names += ["m.xsr", "xspack-arm64", "known_hosts", "window.conf"]
        self.a.disk("/dev/nvme0n1p1 ext4", 14000000000, "259:1")
        self.a.exe("ssh", f'''while [[ $1 == -* ]]; do case $1 in -o|-c) shift 2;; *) shift;; esac; done
[ "$1" = root@model ] || exit 99; shift
[ -e {self.b.d}/refuse ] && {{ echo "Host key verification failed." >&2; exit 255; }}
export SYS={self.b.d}/sys PROC={self.b.d}/proc PATH={self.b.d}/bin:$PATH
case "$*" in *memfd*) echo $$ > {self.b.d}/copy.pid;; *) echo $$ > {self.b.d}/watch.pid;; esac
exec bash -c "$*"''')
        self.conf.update(RATE=18, AWAKE="devices/platform/fe2e0000.mmc")
        self.what = dict(SRC="root@model", MNT=self.mnt, DEV="/dev/nvme0n1p1", DIR=self.mnt, KIND="recipe", MODEL=MODEL, RECIPE="m.xsr", FILES="xs0=m.xs0")
        self.right = {"m.xs0": PREFIX + ".xs0"}

    file = property(lambda self: self.files[0])

    def xspack(self, before):
        with open(self.pkg + "/xspack-arm64", "w") as f: f.write(f'#!/bin/bash\n{before}\nexec {QEMU} {XSPACK} "$@"\n')
        os.chmod(self.pkg + "/xspack-arm64", 0o755)

    def start(self):
        self.files = [f"{self.mnt}/{n}" for n in self.right]
        open(self.pkg + "/window.conf", "w").write("".join(f"{k}='{v}'\n" for k, v in self.what.items()))
        self.sums(self.names)
        super().start()

    def pid(self, n): return int(open(f"{self.b.d}/{n}.pid").read())
    def same(self): return [f"{n} differs" for n, r in self.right.items() if not filecmp.cmp(f"{self.mnt}/{n}", r, shallow=False)]

    def whole_files(self):                      # KIND=files: three of them, by a list
        self.right, lines = {}, []
        for n, size, a in (("table", 90000123, "sha256"), ("block", 4096 * 700, "md5"), ("codes", 5, "md5")):
            p = f"{self.d}/{n}.there"
            data = random.Random(size).randbytes(size)
            open(p, "wb").write(data)
            self.right[n + ".bin"] = p
            lines.append(f"{n}.bin {size} {a} {hashlib.new(a, data).hexdigest()} {p}\n")
        open(self.pkg + "/files.lst", "w").write("# name bytes algorithm sum path\n" + "".join(lines))
        self.names.append("files.lst")
        self.what.update(KIND="files", LIST="files.lst")


CASES = {}
def case(f): CASES[f.__name__] = f; return f

@case
def ok(c):
    c.during(lambda: c.a.sectors("nvme0n1p1", 90000))
    return c.finish(0, ["all steps done", "every sum right", "the agent is not needed any more", "memory.max 734003200, memory.swap.max 0"], stays=True) or c.same()
@case
def two_files(c):                               # the dense file and the second store at once
    c.what["FILES"], c.conf["RATE"] = "dense=m.dense xs1=m.xs1", 40
    c.right = {"m.dense": PREFIX + ".dense.asmbin", "m.xs1": PREFIX + ".xs1"}
    c.start(); return c.finish(0, ["all steps done"], stays=True) or c.same()
@case
def whole(c): c.whole_files(); c.start(); return c.finish(0, ["all steps done", "table.bin: read back, sha256 as in the list"], stays=True) or c.same() or [f for f in os.listdir(c.mnt) if f.endswith(".part")]
@case
def whole_mmc(c): c.whole_files(); c.during(lambda: c.a.klines(MMC)); return c.finish(3, ["STOP in pack: the kernel's log: .*CQE recovery", "table.bin.part is not finished: removed"]) or os.listdir(c.mnt)
@case
def whole_killed(c): c.whole_files(); c.what["VERIFY_RATE"] = 20; c.during(c.kill, 0.6, "verify"); return c.finish(-9, ["the script was killed; .* not finished: removed"]) or os.listdir(c.mnt)
@case
def whole_changed(c):                           # the file there is not the one that the list means
    c.whole_files(); f = open(c.right["block.bin"], "r+b"); f.seek(100000); f.write(b"spoiled"); f.close()
    c.start(); return c.finish(1, ["block.bin as it came: md5 .*, not", "STOP: pack ended with rc 1", "not finished: removed"]) or os.listdir(c.mnt)
@case
def leave_room(c): c.what["LEAVE"] = 13900000000; c.start(); return c.finish(2, ["have to stay: not started"])
@case
def mmc_there(c): c.during(lambda: c.b.klines(MMC)); return c.finish(3, ["STOP in pack: root@model: the kernel's log: .*CQE recovery", "not finished: removed"])
@case
def mmc_here(c): c.during(lambda: c.a.klines(MMC)); return c.finish(3, ["STOP in pack: the kernel's log: .*CQE recovery", "not finished: removed"])
@case
def clock(c):                                   # the kernel has started the disk anew, at its own clock
    c.what.update(MMC="mmc0", CLOCK=150000000)
    c.during(lambda: c.a.mmc(200000000, 12))
    return c.finish(8, ["mmc0: 150000000 Hz as it has to be", "STOP in pack: the clock of mmc0 is 200000000 Hz, not 150000000", "not finished: removed"])
@case
def clock_before(c): c.what.update(MMC="mmc0", CLOCK=150000000); c.a.mmc(200000000, 11); c.start(); return c.finish(2, ["the clock of mmc0 is 200000000 Hz, not 150000000: not started"])
@case
def hot_there(c): c.during(lambda: c.b.temp(1, 86)); return c.finish(3, ["STOP in pack: root@model: bigcore0-thermal at 86 C", "not finished: removed"])
@case
def hot_here(c): c.during(lambda: c.a.temp(2, 85)); return c.finish(6, ["STOP in pack: bigcore1-thermal at 85 C", "not finished: removed"])
@case
def low_memory(c): c.during(lambda: c.a.mem(1500)); return c.finish(5, ["STOP in pack: MemAvailable 1500 MiB", "not finished: removed"])
@case
def watch_lost(c): c.during(lambda: os.kill(c.pid("watch"), 9)); return c.finish(8, ["STOP in pack: the connection to root@model has ended", "not finished: removed"])
@case
def watch_silent(c):
    c.conf["RATE"] = 8
    c.during(lambda: os.kill(c.pid("watch"), signal.SIGSTOP))
    return c.finish(8, ["STOP in pack: no word from root@model", "not finished: removed"])
@case
def copy_lost(c): c.during(lambda: os.kill(c.pid("copy"), 9)); return c.finish(1, ["the stream ends", "STOP: pack ended with rc 1", "not finished: removed"])
@case
def refused(c): c.b.put("refuse", ""); c.start(); return c.finish(8, ["Host key verification failed.*not started"])
@case
def term(c): c.during(lambda: c.p.send_signal(signal.SIGTERM)); return c.finish(143, ["stopped by TERM", "not finished: removed"])
@case
def killed(c): c.during(c.kill); return c.finish(-9, ["the script was killed; .* not finished: removed"])
@case
def killed_in_verify(c):
    c.xspack('case "$*" in *--verify*) sleep 4;; esac')
    c.during(c.kill, 0.6, "verify"); return c.finish(-9, ["the script was killed; .* not finished: removed"])
@case
def bad_byte(c):                                # the other board reads one byte wrong
    there = c.what["MODEL"] = c.d + "/model.asmbin"
    shutil.copy(MODEL, there)
    at = int(subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {os.path.join(HERE, '../scripts')!r}); import xs_send as s; r = s.Recipe({RECIPE!r}); "
                             "p = [p for p in r.pieces if p[3] & 2]; print(p[len(p) // 2][0] + 4567)"], capture_output=True, text=True).stdout)
    with open(there, "r+b") as f:
        f.seek(at); b = f.read(1); f.seek(at); f.write(bytes([b[0] ^ 4]))
    c.start(); return c.finish(1, ["are not those of the recipe", "STOP: pack ended with rc 1", "not finished: removed"])
@case
def slow(c): c.conf["PACK_MAX"] = 4; c.start(); return c.finish(7, ["STOP in pack: over its 4 s", "not finished: removed"])
@case
def bad_disk(c):                                # what verify reads is not what was written
    c.a.exe("systemd-run", f'case "$*" in *verify*) printf spoiled | dd of={c.mnt}/m.xs0 bs=1 seek=150000000 conv=notrunc 2>/dev/null;; esac; exec /usr/bin/systemd-run --user "$@"')
    c.start(); return c.finish(1, ["CRC-32", "STOP: verify ended with rc 1", "not finished: removed"])
@case
def is_there(c): f = c.mnt + "/m.xs0"; open(f, "w").write("mine"); c.start(); return c.finish(2, ["exists already: not touched"], stays=True) + ([] if open(f).read() == "mine" else ["it was touched"])
@case
def other_disk(c): c.a.put("fm_source", "/dev/mmcblk0p2 ext4\n"); c.start(); return c.finish(2, ["not /dev/nvme0n1p1 alone: not started"])
@case
def no_room(c): c.a.put("fm_avail", "100000000\n"); c.start(); return c.finish(2, ["the files take [0-9]+ and 0 have to stay: not started"])
@case
def wrong_md5(c):
    def spoiled(names, right=c.sums): right(names); open(c.pkg + "/xs_send.py", "a").write("\n# changed\n")
    c.sums = spoiled; c.start(); return c.finish(2, ["md5 of xs_send.py: .*: not started"])
@case
def wrong_place(c): c.what["DIR"] = "/proc"; c.start(); return c.finish(2, ["/proc is not a directory of .*: not started"])

os.makedirs(WORK, exist_ok=True)
run_all(Case, CASES, ONLY)
