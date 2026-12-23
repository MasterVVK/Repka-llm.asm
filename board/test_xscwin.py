#!/usr/bin/env python3
"""Runs xscwin.sh here on a small store and a board of fakeboard.py, xspack under QEMU: one case for each guard and each
way to end early; the copy has to be right and stay, or be gone.

  test_xscwin.py WORK_DIR QEMU XSPACK PREFIX [CASE...]
      WORK_DIR in a tmpfs; PREFIX.xsr and PREFIX.xs0: a recipe and its store (xs_plan.py --write)
"""
import filecmp, os, shutil, signal, subprocess, sys
from fakeboard import Window, run_all

WORK, QEMU, XSPACK, PREFIX = (os.path.abspath(p) for p in sys.argv[1:5])
ONLY, HERE = sys.argv[5:], os.path.dirname(os.path.abspath(__file__))
def recovery(n, apart=20): return "".join(f"[{200 + i * apart:5d}.000000] mmc0: running CQE recovery\n" for i in range(n))


class Case(Window):
    script = "xscwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        self.one, self.two = self.d + "/mnt0", self.d + "/mnt1"
        for p in (self.one, self.two + "/dir"): os.makedirs(p)
        self.names = ["xscwin.sh", "guard.sh", "filecopy.py"]
        for f in self.names: shutil.copy(os.path.join(HERE, f), self.pkg)
        shutil.copy(PREFIX + ".xsr", self.pkg + "/m.xsr")
        self.xspack("")
        self.names += ["m.xsr", "xspack-arm64", "window.conf"]
        self.a.disk("unused", 0, "0:0")                                         # (systemd-run; the two others anew)
        self.a.put("avail", "14000000000\n"); self.a.put("source", "/dev/mmcblk0p1 ext4\n")
        self.a.exe("mountpoint", f'case "$*" in *mnt0*) echo 259:1;; *) echo 179:1;; esac')
        self.a.exe("findmnt", f'case "$*" in *AVAIL*mnt1*) cat {self.a.d}/avail;; *mnt0*) echo "/dev/nvme0n1p1 ext4";; *mnt1*) cat {self.a.d}/source;; esac')
        self.conf.update(RATE=30)
        self.what = dict(FROM=self.one + "/m.xs0", MNT0=self.one, DEV0="/dev/nvme0n1p1", TO=self.two + "/dir/m.xs0", MNT1=self.two, DEV1="/dev/mmcblk0p1",
                         KIND="xs0", RECIPE="m.xsr", LEAVE=6000000000, WORN="mmcblk0", WORN_MMC="mmc0", SPARE=3, SPARE_FAST=2)
        os.link(PREFIX + ".xs0", self.what["FROM"]) if os.stat(PREFIX + ".xs0").st_dev == os.stat(self.one).st_dev else shutil.copy(PREFIX + ".xs0", self.what["FROM"])

    def xspack(self, before):
        with open(self.pkg + "/xspack-arm64", "w") as f: f.write(f'#!/bin/bash\n{before}\nexec {QEMU} {XSPACK} "$@"\n')
        os.chmod(self.pkg + "/xspack-arm64", 0o755)

    def start(self):
        self.files = [self.what["TO"]]
        open(self.pkg + "/window.conf", "w").write("".join(f"{k}='{v}'\n" for k, v in self.what.items()))
        self.sums(self.names)
        super().start()

    def same(self): return [] if filecmp.cmp(self.what["TO"], PREFIX + ".xs0", shallow=False) else ["the copy differs"]


CASES = {}
def case(f): CASES[f.__name__] = f; return f

@case
def ok(c):
    c.start()
    return c.finish(0, ["all steps done: .*, every sum right; 0 errors of the disk", "verify: 0 MB read from mmcblk0 in this window, 0 errors", "memory.max 314572800, memory.swap.max 0", "mmc0 at 150000000 Hz, wrong CRCs of commands since the boot 11, all errors 19"], stays=True) or c.same()
@case
def not_read_back(c):                           # as it is done on a disk that fails when it is read
    c.what.update(VERIFY=0, SPARE=0, SPARE_FAST=0); c.start()
    return c.finish(0, ["all steps done: .*, not read back; 0 errors of the disk", "at most [0-9]+ s to write, 0 s to read back"], stays=True) + (["it was read back"] if "== verify" in c.text() else []) or c.same()
@case
def three_errors(c):                            # as many as it may live with: one, then two more
    def errors():
        c.a.klines(recovery(1)); c.until("1 of the 3 that"); c.a.klines(recovery(3))
    c.during(errors, 0.5, "copy")
    return c.finish(0, ["kernel: .*running CQE recovery", "1 of the 3 that this window may live with", "3 of the 3 that this window", "every sum right; 3 errors of the disk"], stays=True) or c.same()
@case
def four_errors(c): c.during(lambda: c.a.klines(recovery(4)), 0.5, "copy"); return c.finish(3, ["STOP in copy: the disk has had 4 errors in this window, it may live with 3", "is not finished: removed"])
@case
def too_often(c): c.during(lambda: c.a.klines(recovery(3, 4)), 0.5, "copy"); return c.finish(3, ["STOP in copy: the disk has had more than 2 errors within 10 s", "is not finished: removed"])
@case
def other_count(c): c.during(lambda: c.a.mmc(200000000, 12, 1), 0.5, "copy"); return c.finish(3, ["STOP in copy: mmc0 has counted 1 errors of another kind", "is not finished: removed"])
@case
def clock(c): c.what.update(MMC="mmc0", CLOCK=150000000); c.during(lambda: c.a.mmc(200000000, 11), 0.5, "copy"); return c.finish(8, ["mmc0: 150000000 Hz as it has to be", "STOP in copy: the clock of mmc0 is 200000000 Hz, not 150000000", "is not finished: removed"])
@case
def other_clock(c): c.what.update(MMC="mmc0", CLOCK=150000000); c.a.mmc(200000000, 11); c.start(); return c.finish(2, ["the clock of mmc0 is 200000000 Hz, not 150000000: not started"])
@case
def only_crc(c): c.during(lambda: c.a.mmc(200000000, 12), 0.5, "copy"); return c.finish(0, ["wrong CRCs of commands since the boot 12, all errors 20"], stays=True) or c.same()
@case
def stuck(c):                                   # requests are in the disk, none ends
    c.conf["RATE"] = 10; c.during(lambda: c.a.stat("mmcblk0", waiting=2), 0.5, "copy"); return c.finish(3, ["STOP in copy: no request to mmcblk0 has ended for [5-9] s", "is not finished: removed"])
@case
def root_ro(c): c.during(lambda: c.a.put("proc/mounts", "/dev/mmcblk0p1 / ext4 ro,relatime 0 0\n"), 0.5, "copy"); return c.finish(3, ["STOP in copy: the root is mounted read-only", "is not finished: removed"])
@case
def one_more(c):                                # the fourth comes while the copy is read back
    c.xspack('case "$*" in *--verify*) sleep 4;; esac')
    c.during(lambda: c.a.klines(recovery(3)), 0.5, "copy")
    if c.until("verify: PID"): c.a.klines(recovery(4))
    return c.finish(3, ["3 of the 3 that", "STOP in verify: the disk has had 4 errors", "is not finished: removed"])
@case
def none_allowed(c): c.what["SPARE"] = 0; c.during(lambda: c.a.klines(recovery(1)), 0.5, "copy"); return c.finish(3, ["STOP in copy: the kernel's log: .*CQE recovery", "is not finished: removed"])
@case
def another_line(c): c.during(lambda: c.a.klines(recovery(1) + "[  210.000000] mmc0: Timeout waiting for hardware cmd interrupt.\n"), 0.5, "copy"); return c.finish(3, ["1 of the 3 that", "STOP in copy: the kernel's log: .*Timeout waiting", "is not finished: removed"])
@case
def disk_error(c): c.during(lambda: c.a.klines("[  210.000000] I/O error, dev mmcblk0, sector 100 op 0x1:(WRITE)\n"), 0.5, "copy"); return c.finish(3, ["STOP in copy: the kernel's log: .*I/O error", "is not finished: removed"])
@case
def read_only(c): c.during(lambda: c.a.klines("[  210.000000] EXT4-fs (mmcblk0p1): Remounting filesystem read-only\n"), 0.5, "copy"); return c.finish(3, ["STOP in copy: the kernel's log: .*read-only", "is not finished: removed"])
@case
def nvme_line(c): c.during(lambda: c.a.klines("[  210.000000] nvme nvme0: I/O 5 QID 2 timeout\n"), 0.5, "copy"); return c.finish(3, ["STOP in copy: the kernel's log: .*nvme0", "is not finished: removed"])
@case
def hot(c): c.during(lambda: c.a.temp(2, 85), 0.5, "copy"); return c.finish(6, ["STOP in copy: bigcore1-thermal at 85 C", "is not finished: removed"])
@case
def low_memory(c): c.during(lambda: c.a.mem(1500), 0.5, "copy"); return c.finish(5, ["STOP in copy: MemAvailable 1500 MiB", "is not finished: removed"])
@case
def term(c): c.during(lambda: c.p.send_signal(signal.SIGTERM), 0.5, "copy"); return c.finish(143, ["stopped by TERM", "is not finished: removed"])
@case
def killed(c): c.during(c.kill, 0.5, "copy"); return c.finish(-9, ["the script was killed; .* not finished: removed"])
@case
def killed_in_verify(c): c.xspack('case "$*" in *--verify*) sleep 4;; esac'); c.during(c.kill, 0.6, "verify"); return c.finish(-9, ["the script was killed; .* not finished: removed"])
@case
def slow(c): c.conf["COPY_MAX"] = 3; c.start(); return c.finish(7, ["STOP in copy: over its 3 s", "is not finished: removed"])
@case
def bad_disk(c):                                # what verify reads is not what was written
    c.a.exe("systemd-run", f'case "$*" in *verify*) printf spoiled | dd of={c.what["TO"]} bs=1 seek=150000000 conv=notrunc 2>/dev/null;; esac; exec /usr/bin/systemd-run --user "$@"')
    c.start(); return c.finish(1, ["CRC-32", "STOP: verify ended with rc 1", "is not finished: removed"])
@case
def is_there(c): open(c.what["TO"], "w").write("mine"); c.start(); return c.finish(2, ["exists already: not touched"], stays=True) + ([] if open(c.what["TO"]).read() == "mine" else ["it was touched"])
@case
def no_room(c): c.a.put("avail", "6100000000\n"); c.start(); return c.finish(2, ["bytes free on .*, the copy takes [0-9]+ and 6000000000 have to stay: not started"])
@case
def other_disk(c): c.a.put("source", "/dev/sda1 ext4\n"); c.start(); return c.finish(2, ["not /dev/mmcblk0p1 alone: not started"])
@case
def other_store(c): c.what["KIND"] = "xs1"; c.start(); return c.finish(2, ["the recipe has [0-9]+ bytes: not started"])
@case
def not_whole(c):                               # the store on the first disk is cut
    os.unlink(c.what["FROM"]); open(c.what["FROM"], "wb").write(b"x" * 4096); c.start()
    return c.finish(2, [": 4096, the recipe has [0-9]+ bytes: not started"])
@case
def wrong_md5(c):
    def spoiled(names, right=c.sums): right(names); open(c.pkg + "/filecopy.py", "a").write("\n# changed\n")
    c.sums = spoiled; c.start(); return c.finish(2, ["md5 of filecopy.py: .*: not started"])

os.makedirs(WORK, exist_ok=True)
run_all(Case, CASES, ONLY)
