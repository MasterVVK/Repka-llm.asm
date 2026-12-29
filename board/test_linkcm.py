"""test_linkcm.py WORK_DIR QEMU BURN WAVE [CASE...]: linkcm.sh here on a made-up board with three Optanes, each on a port of its own, and a fourth port that is not theirs"""
import os, re, shutil, subprocess, sys, threading, time
from fakeboard import EVENTS, Window, run_all, config
WORK, QEMU, BURN, WAVE = (os.path.abspath(p) for p in sys.argv[1:5]); PKG = os.path.dirname(os.path.abspath(__file__)); PORTS = ["fe150000", "fe160000", "fe170000"]; FILES = ["linkcm.sh", "guard.sh", "optane.py", "disktest.py"]
class W(Window):
    script = "linkcm.sh"
    def __init__(self, name):
        super().__init__(WORK, name); a = self.a
        for f in FILES: shutil.copy(f"{PKG}/{f}", self.pkg)
        for n in ("burn", "wave"): open(f"{self.pkg}/{n}", "w").write(f"#!/bin/bash\nexec {QEMU} -cpu max {dict(burn=BURN, wave=WAVE)[n]} \"$@\"\n"); os.chmod(f"{self.pkg}/{n}", 0o755)
        self.file = self.d + "/big"; open(self.file, "wb").write(os.urandom(1900544 * 9 + 4096)); self.dev = self.d + "/dev"; os.makedirs(self.dev)
        for i, p in enumerate(PORTS):
            up = f"sys/devices/platform/{p}.pcie/pci000{i}:00/000{i}:00:00.0"; down = up + f"/000{i}:01:00.0"
            for q, cls in ((up, "0x060400"), (down, "0x010802")):
                a.put(q + "/class", cls + "\n"); open(f"{a.d}/{q}/config", "wb").write(config(3, 256))
            a.put(f"sys/class/nvme/nvme{i}/state", "live\n"); a.put(f"sys/class/nvme/nvme{i}/model", "INTEL MEMPEK1J016GAH\n"); os.symlink(f"{a.d}/{down}", f"{a.d}/sys/class/nvme/nvme{i}/device")
            a.sectors(f"nvme{i}n1", 1000); open(f"{self.dev}/nvme{i}", "w").close()
        self.count = {p: [0] * len(EVENTS) for p in PORTS}; self.grow = {}; self.cleared = 0
        for p in PORTS: self.events(p)
        a.put("sys/kernel/debug/fe180000.pcie/err_event", "Common event signal status: 0xL0\nReceiver Error: 0x21\nBAD TLP: 0x7\n")
        a.put("sys/class/hwmon/hwmon7/name", "nvme\n"); a.put("sys/class/hwmon/hwmon7/temp1_input", "46850\n")
        a.put("proc/swaps", "Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n/dev/nvme0n1p2                          partition\t8388604\t\t0\t\t-2\n")
        a.put("sys/class/block/nvme1n1p1/dev", "259:5\n"); a.put("sys/class/block/nvme0n1p1/dev", "259:1\n"); a.disk("/dev/nvme1n1p1 ext4", 1, "259:5")
        for n in (0, 4, 6):
            for f, v in (("scaling_governor", "ondemand"), ("scaling_cur_freq", "2352000"), ("scaling_min_freq", "408000"), ("scaling_max_freq", "2352000"), ("cpuinfo_max_freq", "2352000")): a.put(f"sys/devices/system/cpu/cpufreq/policy{n}/{f}", v + "\n")
        a.put("sys/devices/system/cpu/cpu4/cpufreq/scaling_cur_freq", "2304000\n")
        self.conf.update(MNT=self.d, FILE=self.file, DEVDIR=self.dev, SHORT='"b.4567.m.s:1 b.67.m.c:1"', SWEEP='"b.67.m.y:1 b.67.m.t47:1 b.67.m.t18:1"', PAUSE=0.2)
        self.env = dict(NO_DIRECT="1", A55=os.environ.get("A55", "16,17,18,19"), A76=os.environ.get("A76", "20,21,22,23"))
        self.lines = ""; self.stop = False; self.t = threading.Thread(target=self.driver, daemon=True); self.t.start()
    def events(self, p): self.a.put(f"sys/kernel/debug/{p}.pcie/err_event", "Common event signal status: 0xL0\n" + "".join(f"{n}: {min(v, 255):#x}\n" for n, v in zip(EVENTS, self.count[p])))
    def driver(self):                           # the ports: they count, and take "clear"
        n = 0
        while not self.stop:
            for p in PORTS:
                try:
                    if open(f"{self.a.d}/sys/kernel/debug/{p}.pcie/err_event").read().startswith("clear"): self.count[p] = [0] * len(EVENTS); self.events(p); self.cleared += 1
                except OSError: pass
                if self.grow.get(p) and n % 20 == 0: self.count[p][2] += self.grow[p]; self.count[p][4] += 1; self.events(p)
            n += 1; time.sleep(0.01)
    def start(self, part):
        self.sums(FILES + ["burn", "wave"]); self.a.put("conf.sh", "".join(f"{k}={v}\n" for k, v in self.conf.items()))
        env = dict(os.environ, PATH=self.a.d + "/bin:" + os.environ["PATH"], XSW_TEST=self.a.d + "/conf.sh", **self.env)
        self.p = subprocess.Popen(["bash", self.pkg + "/linkcm.sh", part], cwd="/", env=env, stdout=open(self.d + "/out.txt", "w"), stderr=subprocess.STDOUT)
    def finish(self, code, needs, never=()):
        bad = super().finish(code, needs); self.stop = True; t = self.text()
        other = open(self.a.d + "/sys/kernel/debug/fe180000.pcie/err_event").read()
        return bad + [f"'{n}' in the log" for n in tuple(never) + ("fe180000 ",) if re.search(n, t)] + ([] if "0x21" in other else ["the fourth port's counters were touched"])
def seen(c, s, t=60):                 # the step's own file has s (the window's log gets the step's lines when it is over)
    import glob
    end = time.time() + t
    while time.time() < end and c.p.poll() is None:
        if any(s in open(f, errors="replace").read() for f in glob.glob(c.pkg + "/res-*/short.txt")): return True
        time.sleep(0.05)
    return False
LIVE = "nvme1 on fe160000.pcie: driver's state live, link 8 GT/s x1, MaxPayload 256/256, the port remembers: no error"
def look(c): c.start("look"); return c.finish(0, ["nvme0: INTEL MEMPEK1J016GAH, on fe150000.pcie", LIVE, "nvme2 on fe170000.pcie", "the ports' counters: none", "read: .*/big, 17108992 bytes, on nvme1", "swap: /dev/nvme0n1p2", "policy6: governor ondemand, now 2352000 kHz", "-- nvme2", "look: done, nothing was loaded"], ["== short"]) + ([] if c.cleared == 3 else [f"cleared {c.cleared} times"])
def short(c):
    c.grow = {"fe160000": 2}; c.start("short")
    return c.finish(0, [r"b\.4567\.m\.s: 1\.\d+ s, .*new errors of the link: fe160000 Receiver Error \+\d+, fe160000 BAD TLP \+\d+", r"b\.67\.m\.t18: \d\.\d+ MHz", r"b\.67\.m\.t18: 1\.\d+ s(.|\n)*b\.67\.m\.t18: 1\.\d+ s", "at the end: .*the ports' counters: fe160000 Receiver Error \\d+", "short: done"], ["fe150000 Receiver", "fe170000 Receiver", "are enough to tell"])
def stop(c):
    c.conf.update(STOP_AT=20, SHORT='"b.67.m.c:1"'); c.start("short"); seen(c, "b.67.m.y: begins"); time.sleep(0.2); c.grow = {"fe150000": 9}
    bad = c.finish(0, [r"b\.67\.m\.t47: \d+ new Receiver Errors of one port, 20 are enough to tell: nothing more is run", "short: done"], [r"b\.67\.m\.t18: begins"])
    return bad
def swap(c): c.a.disk("/dev/nvme0n1p1 ext4", 1, "259:1"); c.start("short"); return c.finish(2, ["nvme0 has swap: it is not read"], ["== short"])
def gen(c):
    q = c.a.d + "/sys/devices/platform/fe170000.pcie/pci0002:00/0002:00:00.0/config"; open(q, "wb").write(config(2, 256)); c.start("short")
    return c.finish(1, ["nvme2 on fe170000.pcie: driver's state live, link 5 GT/s x1", "a link or a disk is not as it is after a boot"], ["== short"])
def lost(c):
    c.start("short"); seen(c, "b.4567.m.s: begins"); time.sleep(0.3); os.remove(c.dev + "/nvme0"); os.mkfifo(c.dev + "/nvme0")
    return c.finish(1, ["b.4567.m.s: .*the disk does not answer any more", "A DISK DOES NOT ANSWER .*: the ports' registers are left alone"], [r"b\.67\.m\.c: begins"])
def mem(c): c.a.mem(4500); c.start("short"); return c.finish(5, ["MemAvailable 4500 MiB, the step may take 700 and 4096 have to stay"])
def hot(c): c.start("short"); c.until("short: PID"); time.sleep(1); c.a.temp(1, 86); return c.finish(6, ["STOP in short: .* at 86 C"])
cases = {"look": look, "short": short, "stop": stop, "swap": swap, "gen": gen, "lost": lost, "mem": mem, "hot": hot}
run_all(W, cases, sys.argv[5:], workers=4)
