#!/usr/bin/env python3
"""Runs emmcwin.sh here, on a small file and a board of fakeboard.py; a case for each load that the kernel complains of
and each way to end early.

  test_emmcwin.py WORK_DIR [CASE...]                WORK_DIR on a file system with O_DIRECT (not a tmpfs)
"""
import os, shutil, signal, sys
from fakeboard import Window, run_all

WORK, ONLY, HERE = os.path.abspath(sys.argv[1]), sys.argv[2:], os.path.dirname(os.path.abspath(__file__))
MMC = "[  200.000000] mmc0: running CQE recovery\n"
NAMES = ["emmcwin.sh", "guard.sh", "diskprobe.py"]


class Probe(Window):
    script = "emmcwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        for f in NAMES: shutil.copy(os.path.join(HERE, f), self.pkg)
        self.sums(NAMES)
        self.a.disk("/dev/mmcblk0p1 ext4", 26900000000, "179:1")
        self.files = [self.d + "/probe.bin"]
        self.conf.update(MNT="/", FILE=self.files[0], MIB=128, RATE=64, START=170, FASTER=250, T_ROWS=3, T_PROMPT=3)


CASES = {}
def case(f): CASES[f.__name__] = f; return f
def stopped(step): return lambda c: (c.during(lambda: c.a.klines(MMC), 0.6, step), c.finish(3, [f"STOP in {step}: the kernel's log: .*CQE recovery", "was the probe: removed"]))[1]

@case
def ok(c): c.start(); return c.finish(0, ["every load went without a word", "full: read by 1024 KiB", "was the probe: removed", "memory.max 314572800, memory.swap.max 0"])
for s in ("write", "rows", "prompt", "start"): CASES["mmc_" + s] = stopped(s)
@case
def wrong_byte(c):
    c.a.exe("systemd-run", f'case "$*" in *-start-*) printf spoiled | dd of={c.files[0]} bs=1 seek=100000000 conv=notrunc 2>/dev/null;; esac; exec /usr/bin/systemd-run --user "$@"')
    c.start(); return c.finish(1, ["wrong bytes in the 1048576 at 99614720", "STOP: start ended with rc 1", "was the probe: removed"])
@case
def killed(c): c.during(c.kill, 1, "rows"); return c.finish(-9, ["the script was killed; .* was the probe: removed"])
@case
def term(c): c.during(lambda: c.p.send_signal(signal.SIGTERM), 1, "write"); return c.finish(143, ["stopped by TERM", "was the probe: removed"])
@case
def is_there(c):
    open(c.files[0], "w").write("mine"); c.start(); bad = c.finish(2, ["exists already: not touched"], stays=True)
    return bad + ([] if open(c.files[0]).read() == "mine" else ["it was touched"])
@case
def no_room(c): c.a.put("fm_avail", "6100000000\n"); c.start(); return c.finish(2, ["6100000000 bytes free .* have to stay: not started"])
@case
def other_disk(c): c.a.put("mp_dev", "259:1\n"); c.start(); return c.finish(2, ["/ is on device 259:1, /dev/mmcblk0p1 is 179:1: not started"])
@case
def low_memory(c): c.during(lambda: c.a.mem(1500), 0.6, "write"); return c.finish(5, ["STOP in write: MemAvailable 1500 MiB", "was the probe: removed"])
@case
def wrong_md5(c): open(c.pkg + "/diskprobe.py", "a").write("\n"); c.start(); return c.finish(2, ["md5 of diskprobe.py: .*: not started"])

os.makedirs(WORK, exist_ok=True)
run_all(Probe, CASES, ONLY, workers=7)
