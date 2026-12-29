#!/usr/bin/env python3
"""Runs linkwin.sh here, on a board of fakeboard.py with a made-up PCIe port and Optane.

  test_linkwin.py WORK_DIR QEMU BURN WAVE [CASE...]        (BURN, WAVE: burn.s and wave.s built for AArch64)
"""
import os, shutil, subprocess, sys, threading, time
from fakeboard import EVENTS, Window, run_all

WORK, QEMU, BURN, WAVE = (os.path.abspath(p) for p in sys.argv[1:5]); HERE = os.path.dirname(os.path.abspath(__file__))
FILES = ["linkwin.sh", "guard.sh", "optane.py", "disktest.py"]


class Link(Window):
    script = "linkwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name); a = self.a; self.sleeps = "auto"
        for f in FILES: shutil.copy(os.path.join(HERE, f), self.pkg)
        for n, s in (("burn", f"exec {QEMU} -cpu max {BURN} \"$@\""), ("wave", f"exec {QEMU} -cpu max {WAVE} \"$@\""), ("xspack-arm64", 'echo "[xspack] $*: every CRC-32 right"')):
            open(f"{self.pkg}/{n}", "w").write("#!/bin/bash\n" + s + "\n"); os.chmod(f"{self.pkg}/{n}", 0o755)
        self.file = self.d + "/xs0"; open(self.file, "wb").write(os.urandom(1900544 * 9 + 4096))
        self.link(); self.count = [0] * len(EVENTS); self.grow = 0
        a.disk("/dev/nvme0n1p1 ext4", 1, "259:1")
        a.exe("fsck.ext4", 'echo "Pass 1: Checking inodes, blocks, and sizes"; exit $(cat "${0%/*}/../fsck_rc")'); a.put("fsck_rc", "0\n")
        a.exe("mount", f'[ "$*" = "-t ext4 -o ro,noatime /dev/nvme0n1p1 {self.d}" ] || exit 9; echo "/dev/nvme0n1p1 ext4" > {a.d}/fm_source')
        self.conf.update(MNT0=self.d, FILE=self.file, BYTES=os.path.getsize(self.file), IDLE='"idle:1 idle:1"', EVEN='"read:2 even:3"', FILE1=self.d + "/xs1", BYTES1=1900544 * 5 + 4096, WITHOUT='"idle:1 read:1 full:2 eight:2 eight:2"', MEMORY='"idle:1 read:1 mem:2 full:2 both:2 all:2"', GAP=1, CAUSE='"core:3 corepulse:3 core57:3 corepulse57:3"', RESTS='"rests:4:0.7:0.3 naps:2:0.15:0.35"')
        os.environ.update(NO_DIRECT="1", OPTANE_DEV="/dev/null"); os.environ.setdefault("A55", "16,17,18,19"); os.environ.setdefault("A76", "20,21,22,23"); a.put("proc/mounts", "/dev/mmcblk0p1 / ext4 rw 0 0\n")
        self.lines = ""; self.stop = False; self.t = threading.Thread(target=self.driver, daemon=True); self.t.start()

    def link(self, *a, **k): self.a.link(*a, **k)
    def events(self): self.a.events(self.count)
    def kernel(self, line): self.lines += line; self.a.klines(self.lines)

    def driver(self):                           # the port: it counts, and takes "clear"
        f = self.a.d + "/sys/kernel/debug/fe150000.pcie/err_event"; n = 0
        while not self.stop:
            try:
                if open(f).read().startswith("clear"): self.count = [0] * len(EVENTS); self.events(); self.kernel(f"[{300 + n / 100:12.6f}] rk-pcie fe150000.pcie: RAS DES Event: Clear ALL!\n")     # as the driver tells it
            except OSError: pass
            n += 1
            if self.grow and n % 20 == 0: self.count[2] += self.grow; self.count[4] += self.grow; self.events()
            time.sleep(0.01)

    def start(self, part):
        self.sums(FILES + ["burn", "wave", "xspack-arm64"]); self.a.put("conf.sh", "".join(f"{k}={v}\n" for k, v in self.conf.items()))
        env = dict(os.environ, PATH=self.a.d + "/bin:" + os.environ["PATH"], XSW_TEST=self.a.d + "/conf.sh", **self.env)
        self.p = subprocess.Popen(["bash", self.pkg + "/linkwin.sh", part], cwd="/", env=env, stdout=open(self.d + "/out.txt", "w"), stderr=subprocess.STDOUT)

    def finish(self, code, needs, never=()):
        bad = super().finish(code, needs); self.stop = True; t = self.text(); import re
        return bad + [f"'{n}' in the log" for n in never if re.search(n, t)]

    def event(self, part, f, delay=1.5):
        self.start(part)
        if self.until(f"{part}: PID"): time.sleep(delay); f()


def back(c, before=None, code=0, needs=(), never=()):
    c.a.put("fm_source", ""); before and before(c); c.start("back"); return c.finish(code, needs, never)


def memory(c):                                  # each phase tells when it begins, and GAP seconds of nothing lie before it
    c.start("memory"); f = "[0-9.]+ s; hottest .*new errors of the link: none"; g = "[0-9.]+ s, [0-9.]+ GB, .*new errors of the link: none"
    bad = c.finish(0, ["idle: 1" + f, "read: 1" + g, "mem: 2" + f, "full: 2" + f, "both: 2" + g, "all: 2" + g, "memory: done"])
    import glob, re
    t = open(glob.glob(c.pkg + "/res-*-memory/memory.txt")[0]).read()
    at = lambda what: [int(h) * 3600 + int(m) * 60 + int(s) for h, m, s in re.findall(r"^(\d\d):(\d\d):(\d\d) \w+: " + what, t, re.M)]
    b, e = at("begins, [12] s$"), at(r"[\d.]+ s[,;]")
    return bad if len(b) == len(e) == 6 and all(y - x >= 1 for x, y in zip(e, b[1:])) else bad + [f"the phases begin at {b} and end at {e}"]


def without(c, before=None, code=0, needs=(), never=()):       # the Optane is not there, and nothing is asked of its port
    open(c.d + "/xs1", "wb").write(os.urandom(1900544 * 5 + 4096)); c.link(1, 128, disk=False); c.env = dict(OPTANE_DEV=c.d + "/none"); before and before(c); c.start("without")
    f = "[0-9.]+ s; hottest [0-9]+ C\n"; g = "[0-9.]+ s, [0-9.]+ GB, .*; hottest [0-9]+ C\n"
    return c.finish(code, needs or ["mmc0: 150000000 Hz as it has to be", "idle: 1" + f, "read: 1" + g, "full: 2" + f, "eight: 2" + g, "nothing was asked of the Optane", "without: done", "at the end: the disk DOES NOT ANSWER.*registers are left alone"],
                    never or ["errors of the link", "counters set to 0", "SMART"])


GOOD = "link 8 GT/s x1, MaxPayload 256/256"
cases = {
    "back": lambda c: back(c, needs=["at the start: the disk: on the bus, driver's state live; " + GOOD, "SMART: .*ioctl", "Pass 1", "mounted: /dev/nvme0n1p1", "every CRC-32 right", "check: rc 0", "the disk is back, its file is right", "at the end: .*the disk 46 C"]),
    "check": lambda c: (c.start("check"), c.finish(0, ["SMART: .*ioctl", "every CRC-32 right", "check: rc 0", "the disk is back, its file is right"], ["Pass 1", "mounted: "]))[1],
    "back-slow": lambda c: back(c, lambda c: c.link(1, 128, 1, 0x41), 1, ["link 2.5 GT/s x1, MaxPayload 128/128; the port remembers: RxErr BadTLP, errors on lane mask 0x1", "nothing more is done"], ["Pass 1", "mounted"]),
    "back-none": lambda c: back(c, lambda c: c.link(1, 128, disk=False), 1, ["NOT on the bus", "nothing more is done"], ["Pass 1", "mounted"]),
    "back-fsck": lambda c: back(c, lambda c: c.a.put("fsck_rc", "4\n"), 1, ["fsck.ext4 -n: rc 4: not mounted"], ["mounted: "]),
    "back-mounted": lambda c: (c.start("back"), c.finish(2, ["is mounted already: .*not touched"], ["Pass 1"]))[1],
    "idle": lambda c: (setattr(c, "count", [0, 9, 255, 3, 255, 255, 0]), c.events(), c.start("idle"), c.finish(0, ["counters: SYNC Header Error 9, Receiver Error 255.,", "idle: 1.0 s; hottest 50 C, the disk 46 C; new errors of the link: none", "idle: done", "at the end: .*counters: none"]))[3],
    "even": lambda c: (c.start("even"), c.finish(0, ["read: 2.. s, [0-9.]+ GB, [0-9]+ MB/s", "even: 3.. s, .*new errors of the link: none", "even: done"]))[1],
    "memory": lambda c: memory(c),
    "without": lambda c: without(c),
    "without-clock": lambda c: without(c, lambda c: c.a.mmc(200000000, 11), 2, ["the clock of mmc0 is 200000000 Hz, not 150000000: not started"], ["without: PID"]),
    "without-mmc": lambda c: (threading.Timer(4, lambda: c.a.klines("[  900.000000] mmc0: running CQE recovery\n")).start(), without(c, None, 3, ["STOP in without: the kernel's log: .*CQE recovery"], ["without: done"]))[1],
    "rests": lambda c: (c.start("rests"), c.finish(0, ["rests: [0-9.]+ s, .*[34] pauses, .*new errors of the link: none", "naps: .* pauses", "rests: done"]))[1],
    "errors": lambda c: (setattr(c, "grow", 1), c.start("even"), c.finish(0, ["even: .*new errors of the link: Receiver Error .[0-9]+, BAD TLP .[0-9]+"]))[2],
    "silent": lambda c: (c.conf.update(SILENT=3), c.event("rests", c.a.silent, 0.2), c.finish(3, ["STOP in rests: the Optane has not answered for [4-9] s"]))[2],
    "nvme": lambda c: (c.event("even", lambda: c.kernel("[  900.000000] nvme nvme0: controller is down; will reset: CSTS=0xffffffff\n")), c.finish(3, ["STOP in even: the kernel's log: .*controller is down", "at the end: the disk: on the bus"]))[1],
    "pcie": lambda c: (c.event("rests", lambda: c.kernel("[  900.000000] rk-pcie fe150000.pcie: PCIe Link Fail\n")), c.finish(3, ["STOP in rests: the kernel's log: .*Link Fail"]))[1],
    "hot": lambda c: (c.event("even", lambda: c.a.temp(1, 86)), c.finish(6, ["STOP in even: .* at 86 C"]))[1],
    "held": lambda c: (c.a.temp(2, 83), c.start("even"), c.finish(0, ["even: .*the A76 were stopped [23].. s for the heat"]))[2],
    "sums": lambda c: (c.start("nothing"), c.finish(2, []))[1],
}
def speeds(c, before=None, code=0, needs=(), never=(), start=True):       # policy6 as the kernel shows it
    f = "sys/devices/system/cpu/cpufreq/policy6/"
    for n, v in (("scaling_max_freq", "2256000"), ("cpuinfo_max_freq", "2256000"), ("scaling_cur_freq", "2016000"), ("scaling_available_frequencies", "408000 1416000 1608000 1800000 2016000 2256000")): c.a.put(f + n, v + "\n")
    c.a.put("sys/class/regulator/regulator.33/name", "vdd_cpu_big1_s0\n"); c.a.put("sys/class/regulator/regulator.33/microvolts", "912500\n")
    c.conf.update(SPEEDS='"2256000 2016000 1416000"', SPEED='"b.67.m.s:1"', PAUSE=0.1, STEPS='"b.4567.m.s:1 b.67.0.o:1 b.4567.m.g:1 b.6.3.y:1 b.45.6.h:1 q.67.m.s:1 b.67.m.c:1"', SHORT='"b.4567.m.s:1 b.67.m.c:1"')
    before and before(c)
    return lambda: open(c.a.d + "/" + f + "scaling_max_freq").read().strip()


def do_speeds(c):
    now = speeds(c); seen = set(); c.start("speeds")
    while c.p.poll() is None: seen.add(now()); time.sleep(0.05)
    t = "b.67.m.s: 1.[0-9]+ s, .*CPUs 6-7 at 2016 MHz 912.5 mV; new errors of the link: none"
    bad = c.finish(0, ["speed1-2256: rc 0", "speed2-2016: rc 0", "speed3-1416: rc 0", "speed4-1416: rc 0", "speed5-2016: rc 0", "speed6-2256: rc 0", t, "policy6: 1416 MHz at most", "scaling_max_freq: 2256000 again", "speeds: done"])
    return bad + ([] if now() == "2256000" and seen == {"2256000", "2016000", "1416000", ""} - {""} | (seen & {""}) else [f"speeds {seen}, now {now()}"])


def killed(c):
    now = speeds(c); c.start("speeds")
    if c.until("speed2-2016: PID"): pass
    was = now(); os.kill(c.p.pid, 9); c.p.wait(); time.sleep(3); c.stop = True
    return [] if was == "2016000" and now() == "2256000" else [f"was {was}, now {now()}"]


def hot(c):
    now = speeds(c); c.start("speeds")
    if c.until("speed2-2016: PID"): c.a.temp(1, 86)
    return c.finish(6, ["STOP in speed2-2016: .* at 86 C", "scaling_max_freq: 2256000 again"]) + ([] if now() == "2256000" else [now()])


def limited(c):
    now = speeds(c, lambda c: c.a.put("sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq", "1800000\n")); c.start("speeds")
    return c.finish(9, ["scaling_max_freq was 1800000 at the end, not 2256000: nothing more is run"], ["speed2"]) + ([] if now() == "1800000" else [now()])


def full(c):                                     # so many errors that the counter is full: the same again, shorter, and not a third time
    speeds(c); c.conf["STEPS"] = '"b.67.m.s:2"'; c.grow = 40; c.start("steps"); bad = c.finish(0, ["b.67.m.s: 2.[0-9]+ s.*Receiver Error .255 .full", "b.67.m.s: begins, 0.25 s", "b.67.m.s: 0.2[0-9]+ s, .*Receiver Error .(40|80|120|160|200)", "steps: done"]); t = c.text()
    return bad + ([] if "begins, 0.031" not in t else ["a third time"])


L = "[0-9.]+ s, .*CPUs 6-7 at 2016 MHz 912.5 mV; new errors of the link: none"
cases.update({"steps": lambda c: (speeds(c), c.start("steps"), c.finish(0, [n + ": 1." + L for n in ("b.4567.m.s", "b.67.0.o", "b.4567.m.g", "b.6.3.y", "b.45.6.h", "b.67.m.c")] + ["q.67.m.s: 1.[0-9]+ s; hottest", "steps: done"]))[2],
         "short": lambda c: (speeds(c), c.start("short"), c.finish(0, ["b.4567.m.s: 1." + L + "(.|\n)*b.67.m.c: 1." + L + "(.|\n)*b.67.m.c: 1." + L + "(.|\n)*b.4567.m.s: 1." + L, "short: done"]))[2],
         "speeds": do_speeds, "killed": killed, "hot": hot, "limited": limited, "full": full,
         "lost": lambda c: (speeds(c), c.conf.update(SILENT=3), c.event("steps", c.a.silent, 0.2), c.finish(3, ["STOP in steps: the Optane has not answered for [4-9] s"]))[3],
         "nvme": lambda c: (speeds(c), c.event("steps", lambda: c.kernel("[  900.000000] nvme nvme0: controller is down; will reset: CSTS=0xffffffff\n")), c.finish(3, ["STOP in steps: the kernel's log: .*controller is down"]))[2], "gen2-short": lambda c: (speeds(c), setattr(c, "env", dict(OPTANE_GEN="2")), c.link(2, 256), c.start("short"), c.finish(0, ["link 5 GT/s x1", "b.4567.m.s: 1." + L, "short: done"]))[4]})
cases["cause"] = lambda c: (c.start("cause"), c.finish(0, ["core: 3.. s, .*new errors of the link: none", "corepulse: 3.. s, .*new errors of the link: none", "core57: 3.. s", "corepulse57: 3.. s", "cause: done"]))[1]
# the bursts that were added on 29.12.2026: shift, mix, sweep, slow, danger
SW = dict(SHIFT='"b.67.m.y:1 b.67.m.b12:1 b.67.m.r192:1 b.67.m.f768:1 b.67.m.e:1"', MIX='"b.67.m.x:1 b.67.m.z:1 b.67.m.k:1 b.67.m.l18:1 b.67.m.r:1"',
          SWEEP='"b.67.m.y:1 b.67.m.t47:1 b.6.m.t47:1"', WORST='"b.67.m.t18:1"', WORST_SLOW='"b.67.m.t18:1 b.67.m.t14:1"', DANGER='"b.45.m.t18:1 b.67.m.u18:1"')


def order(c, names):                             # the parts began in this order; the guard's line about a long step repeats one
    import re
    got = re.findall(r"^  \| \S+ (b\.[0-9]+\.m\.[a-z0-9]+): begins", c.text(), re.M)
    return [] if got == names else [f"the order was {got}"]


def part(name, names, needs=()):
    def run(c):
        speeds(c); c.conf.update(SW); c.start(name)
        return c.finish(0, [n.replace(".", "[.]") + ": 1." + L for n in names] + list(needs) + [name + ": done"]) + order(c, names + names[::-1] if name in ("shift", "mix") else names)
    return run


def slow(c):
    now = speeds(c); c.conf.update(SW); c.start("slow"); bad = c.finish(0, ["policy6: 1800 MHz at most from here on", "scaling_max_freq: 2256000 again", "slow: done"])
    return bad + order(c, ["b.67.m.y", "b.67.m.t47", "b.6.m.t47", "b.67.m.t18", "b.67.m.t14", "b.6.m.t47", "b.67.m.t47", "b.67.m.y", "b.67.m.t18", "b.67.m.t14"]) + ([] if now() == "2256000" else [now()])


def slow_killed(c):
    now = speeds(c); c.conf.update(SW); c.start("slow"); c.until("slow: PID"); time.sleep(1)
    was = now(); os.kill(c.p.pid, 9); c.p.wait(); time.sleep(3); c.stop = True
    return [] if was == "1800000" and now() == "2256000" else [f"was {was}, now {now()}"]


cases.update({"shift": part("shift", ["b.67.m.y", "b.67.m.b12", "b.67.m.r192", "b.67.m.f768", "b.67.m.e"]), "mix": part("mix", ["b.67.m.x", "b.67.m.z", "b.67.m.k", "b.67.m.l18", "b.67.m.r"]),
              "sweep": part("sweep", ["b.67.m.y", "b.67.m.t47", "b.6.m.t47", "b.67.m.t18", "b.6.m.t47", "b.67.m.t47", "b.67.m.y", "b.67.m.t18"], ["b.67.m.t18: [0-9.]+ MHz"]),
              "danger": part("danger", ["b.45.m.t18", "b.67.m.u18", "b.45.m.t18", "b.67.m.u18"]), "slow": slow, "slow-killed": slow_killed})
run_all(Link, cases, sys.argv[5:], workers=4)
