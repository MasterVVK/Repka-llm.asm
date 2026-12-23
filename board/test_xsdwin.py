#!/usr/bin/env python3
"""Runs xsdwin.sh here on a small store and table and a board of fakeboard.py: the new files have the listed parts and
nothing else, the table goes only when its parts are right, and whatever ends the window early leaves neither of them.

  test_xsdwin.py WORK_DIR TABLE XS0 TABLE.lst XS0.lst [CASE...]
      WORK_DIR in a tmpfs, on which TABLE and XS0 are too; the lists are of xs_parts.py
"""
import os, shutil, signal, sys
from fakeboard import Window, run_all

WORK, TABLE, XS0, TLIST, XLIST = (os.path.abspath(p) for p in sys.argv[1:6])
ONLY, HERE = sys.argv[6:], os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def listed(path): return [tuple(map(int, l.split())) for l in open(path)]


class Case(Window):
    script = "xsdwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        self.one, self.two = self.d + "/mnt0", self.d + "/mnt1"
        for p in (self.one, self.two + "/model"): os.makedirs(p)
        self.names = ["xsdwin.sh", "guard.sh", "filecopy.py", "table.lst", "experts.lst", "window.conf"]
        for f in self.names[:3]: shutil.copy(os.path.join(HERE, f), self.pkg)
        shutil.copy(TLIST, self.pkg + "/table.lst"); shutil.copy(XLIST, self.pkg + "/experts.lst")
        self.a.disk("unused", 0, "0:0")
        self.a.put("avail", "9000000000\n"); self.a.put("source", "/dev/mmcblk0p1 ext4\n")
        self.a.exe("mountpoint", 'case "$*" in *mnt0*) echo 259:1;; *) echo 179:1;; esac')
        self.a.exe("findmnt", f'case "$*" in *AVAIL*mnt1*) cat {self.a.d}/avail;; *mnt0*) echo "/dev/nvme0n1p1 ext4";; *mnt1*) cat {self.a.d}/source;; esac')
        self.table = self.two + "/model/table.gguf"
        os.link(TABLE, self.table); os.link(XS0, self.one + "/m.xs0")
        self.what = dict(TABLE=self.table, TABLE_SIZE=os.path.getsize(TABLE), TABLE_PARTS="table.lst", TABLE_TEST=self.two + "/model/test.table",
                         XS0=self.one + "/m.xs0", XS0_SIZE=os.path.getsize(XS0), XS0_PARTS="experts.lst", XS0_TEST=self.two + "/model/test.xs0",
                         MNT0=self.one, DEV0="/dev/nvme0n1p1", MNT1=self.two, DEV1="/dev/mmcblk0p1", RATE=60, MMC="mmc0", CLOCK=150000000)

    def start(self):
        self.files = [self.what["TABLE_TEST"], self.what["XS0_TEST"]]
        open(self.pkg + "/window.conf", "w").write("".join(f"{k}='{v}'\n" for k, v in self.what.items()))
        self.sums(self.names)
        super().start()

    def ends(self, code, needs, table, stays=False):
        """table: is it still there"""
        bad = self.finish(code, needs, stays)
        bad += [f"{f}.part is still there" for f in self.files if os.path.lexists(f + ".part")]
        if os.path.exists(self.table) != table: bad.append("the table is " + ("gone" if table else "still there"))
        return bad

    def right(self):
        bad = []
        for new, old, parts in ((self.what["TABLE_TEST"], TABLE, TLIST), (self.what["XS0_TEST"], XS0, XLIST)):
            a, b, size, end = os.open(new, os.O_RDONLY), os.open(old, os.O_RDONLY), os.path.getsize(old), 0
            if os.path.getsize(new) != size: bad.append(f"{new}: another size")
            wanted = listed(parts)
            if any(os.pread(a, n, at) != os.pread(b, n, at) for at, n in wanted): bad.append(f"{new}: another part")
            for at, n in wanted + [(size, 0)]:                  # what lies between them: zeros
                if at - end <= 1 << 26 and any(os.pread(a, min(1 << 20, at - end), end)): bad.append(f"{new}: not a hole at {end}"); break
                end = at + n
            if os.stat(new).st_blocks * 512 > sum(n for _, n in wanted) * 1.05 + (1 << 20): bad.append(f"{new}: takes more room than its parts")
        return bad


CASES = {}
def case(f): CASES[f.__name__] = f; return f

@case
def ok(c):
    c.start()
    return c.ends(0, ["of the table [0-9]+ bytes, of the experts [0-9]+; 9000000000 bytes free", "test.table: read back, as they were in", "table.gguf is removed to make room",
                      "test.xs0: read back, as they were in", "all steps done: .*test.table and .*test.xs0 are as they have to be", "memory.max 314572800, memory.swap.max 0", "0 new errors"], False, stays=True) or c.right()
@case
def term_table(c): c.what["RATE"] = 4; c.during(lambda: c.p.send_signal(signal.SIGTERM), 0.5, "table"); return c.ends(143, ["stopped by TERM"], True)
@case
def term_experts(c): c.during(lambda: c.p.send_signal(signal.SIGTERM), 0.7, "experts"); return c.ends(143, ["stopped by TERM", "test.table is not finished: removed"], False)
@case
def killed_table(c): c.what["RATE"] = 4; c.during(c.kill, 0.7, "table"); return c.ends(-9, ["the script was killed; .*test.table.part is not finished: removed"], True)
@case
def killed_experts(c): c.during(c.kill, 0.7, "experts"); return c.ends(-9, ["the script was killed; .*test.table is not finished: removed", "the script was killed; .*test.xs0.part is not"], False)
@case
def crc(c): c.during(lambda: c.a.mmc(150000000, 12), 0.5, "experts"); return c.ends(3, ["STOP in experts: mmc0 has counted 1 more errors"], False)
@case
def clock(c): c.what["RATE"] = 4; c.during(lambda: c.a.mmc(200000000, 11), 0.5, "table"); return c.ends(8, ["STOP in table: the clock of mmc0 is 200000000 Hz, not 150000000"], True)
@case
def other_clock(c): c.a.mmc(200000000, 11); c.start(); return c.ends(2, ["the clock of mmc0 is 200000000 Hz, not 150000000: not started"], True)
@case
def kernel_line(c): c.during(lambda: c.a.klines("[  210.000000] nvme nvme0: I/O 5 QID 2 timeout\n"), 0.5, "experts"); return c.ends(3, ["STOP in experts: the kernel's log: .*nvme0"], False)
@case
def hot(c): c.during(lambda: c.a.temp(2, 85), 0.5, "experts"); return c.ends(6, ["STOP in experts: bigcore1-thermal at 85 C"], False)
@case
def slow(c): c.conf["XS0_MAX"] = 2; c.what["RATE"] = 20; c.start(); return c.ends(7, ["STOP in experts: over its 2 s"], False)
@case
def no_room(c): c.a.put("avail", "6010000000\n"); c.start(); return c.ends(2, ["6010000000 bytes free on .*, 6000000000 have to stay: not started"], True)
@case
def is_there(c):
    open(c.what["XS0_TEST"], "w").write("mine"); c.start()
    bad = c.finish(2, ["test.xs0 exists already: not touched"], stays=None)
    return [b for b in bad if "test." not in b] + ([] if open(c.what["XS0_TEST"]).read() == "mine" and os.path.exists(c.table) else ["something was touched"])
@case
def part_there(c): open(c.what["TABLE_TEST"] + ".part", "w").write("mine"); c.start(); return c.finish(2, ["test.table.part exists already: not touched"]) + ([] if os.path.exists(c.table) else ["the table is gone"])
@case
def other_size(c): c.what["TABLE_SIZE"] += 1; c.start(); return c.ends(2, ["table.gguf: [0-9]+, not a file of [0-9]+ bytes: not started"], True)
@case
def other_disk(c): c.a.put("source", "/dev/sda1 ext4\n"); c.start(); return c.ends(2, ["not /dev/mmcblk0p1 alone: not started"], True)
@case
def list_table(c):                              # a list that is not in order: nothing is removed
    l = open(c.pkg + "/table.lst").readlines(); open(c.pkg + "/table.lst", "w").writelines(l[1:] + l[:1]); c.start()
    return c.ends(1, ["table.lst: a wrong line: 0 [0-9]+", "STOP: table ended with rc 1"], True)
@case
def list_beyond(c):                             # and one with a part behind the file's end
    open(c.pkg + "/experts.lst", "a").write(f"{os.path.getsize(XS0)} 4096\n"); c.start()
    return c.ends(1, ["experts.lst: a wrong line", "STOP: experts ended with rc 1", "test.table is not finished: removed"], False)
@case
def wrong_md5(c):
    def spoiled(names, right=c.sums): right(names); open(c.pkg + "/table.lst", "a").write("\n")
    c.sums = spoiled; c.start(); return c.ends(2, ["md5 of table.lst: .*: not started"], True)
@case
def spoiled_on_disk(c):                         # what the disk gives back is not what was written
    import filecopy
    new, sync = c.what["TABLE_TEST"], os.fsync
    def spoil(fd): os.pwrite(fd, b"x" * 4096, listed(TLIST)[-1][0]); sync(fd)
    filecopy.os.fsync = spoil
    try: filecopy.parts(TLIST, TABLE, new, 0); return ["it was taken for right"]
    except SystemExit as e: return [] if e.code == 1 and not os.path.exists(new) else [f"exit {e.code}"]
    finally: filecopy.os.fsync = sync

os.makedirs(WORK, exist_ok=True)
run_all(Case, CASES, ONLY, alone=("spoiled_on_disk",))
