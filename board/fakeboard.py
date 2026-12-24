"""For the tests of the window scripts: a board with made-up sensors, /proc/meminfo, dmesg, findmnt and mountpoint, on
which a script runs here, its steps in real scopes of the user's systemd."""
import concurrent.futures, os, re, shutil, signal, struct, subprocess, sys, time

OLD = "[    1.000000] boot\n[  100.500000] mmc0: an old line\n"
MMC = "[  200.000000] mmc0: running CQE recovery\n"
POWER = "sys/devices/platform/fe2e0000.mmc/power/"          # of the eMMC's controller
ZONES = ["soc", "bigcore0", "bigcore1", "littlecore", "center", "gpu", "npu"]
EVENTS = ["EBUF Overflow", "SYNC Header Error", "Receiver Error", "Rx Recovery Request", "BAD TLP", "Tx Nak DLLP", "Retry TLP"]     # some of the PCIe port's counters


def config(gen, payload, lanes=0, ce=0):
    """a configuration space: the PCIe capability at 0x70, AER at 0x100, the lanes' errors at 0x148"""
    c = bytearray(4096); c[0:4] = b"\x87\x1d\x88\x35"; c[0x34] = 0x40; c[0x40:0x42] = b"\x01\x70"; c[0x70:0x72] = b"\x10\x00"
    p = {128: 0, 256: 1}[payload]
    struct.pack_into("<IH", c, 0x74, 1, p << 5 | 2 << 12); struct.pack_into("<H", c, 0x82, gen | 1 << 4)
    struct.pack_into("<I", c, 0x100, 1 | 2 << 16 | 0x148 << 20); struct.pack_into("<I", c, 0x110, ce); struct.pack_into("<II", c, 0x148, 0x19 | 1 << 16, 0); struct.pack_into("<I", c, 0x150, lanes)
    return bytes(c)


class Board:                                    # its sensors, memory and kernel lines
    def __init__(self, d):
        self.d = d
        for i, z in enumerate(ZONES):
            self.put(f"sys/class/thermal/thermal_zone{i}/type", z + "-thermal\n")
            self.temp(i, 50)
        for n in ("nvme0n1p1", "mmcblk0"):
            self.sectors(n, 1000)
        self.put("sys/class/block/nvme0n1p1/dev", "259:1\n")
        self.put("sys/class/block/mmcblk0p1/dev", "179:1\n")
        self.put(POWER + "control", "auto\n")
        self.put(POWER + "runtime_suspended_time", "17215775\n")
        self.mmc(150000000, 11)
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
    def stat(self, n, reads=1, read=1000, writes=1, wrote=1000, waiting=0): self.put(f"sys/class/block/{n}/stat", f"{reads} 0 {read} 0 {writes} 0 {wrote} 0 {waiting} 0 0\n")
    def mmc(self, hz, crc, data=0):                 # the eMMC in debugfs, as Linux 6.1 prints it
        self.put("sys/kernel/debug/mmc0/ios", f"clock:\t\t{hz} Hz\nactual clock:\t{hz} Hz\nvdd:\t\t18 (3.0 ~ 3.1 V)\n")
        self.put("sys/kernel/debug/mmc0/err_stats", f"# Command Timeout Occurred:\t 8\n# Command CRC Errors Occurred:\t {crc}\n# Data Timeout Occurred:\t 0\n# Data CRC Errors Occurred:\t {data}\n"
                 "# CMDQ RED Errors:\t 0\n# Unexpected IRQ errors:\t 0\n")
        self.put("sys/kernel/debug/clk/cclk_emmc/clk_rate", f"{hz * 99 // 100}\n")
    def control(self):
        try: return open(os.path.join(self.d, POWER, "control")).read().strip()
        except OSError: return None

    def link(self, gen=3, payload=256, lanes=0, ce=0, disk=True, counts=(0,) * len(EVENTS)):       # the Optane's PCIe port and the Optane (optane.py)
        up = "sys/devices/pci0000:00/0000:00:00.0"; down = up + "/0000:01:00.0"
        for p, cls in ((up, "0x060400"), (down, "0x010802")):
            self.put(p + "/class", cls + "\n")
            with open(f"{self.d}/{p}/config", "wb") as f: f.write(config(gen, payload, lanes if p == up else 0, ce if p == up else 0))
        d = self.d + "/sys/bus/pci/devices"; shutil.rmtree(d, ignore_errors=True); os.makedirs(d)
        for p in (up, down)[:2 if disk else 1]: os.symlink(f"{self.d}/{p}", f"{d}/{os.path.basename(p)}")
        self.put("sys/class/nvme/nvme0/state", "live\n" if disk else "dead\n"); self.put("sys/class/hwmon/hwmon7/name", "nvme\n"); self.put("sys/class/hwmon/hwmon7/temp1_input", "46850\n"); self.events(counts)

    def silent(self):                           # the disk answers nothing any more: a read of its temperature does not end
        f = self.d + "/sys/class/hwmon/hwmon7/temp1_input"; os.mkfifo(f + "_"); os.rename(f + "_", f)

    def events(self, counts): self.put("sys/kernel/debug/fe150000.pcie/err_event", "Common event signal status: 0xL0\n" + "".join(f"{n}: {min(v, 255):#x}\n" for n, v in zip(EVENTS, counts)))

    def disk(self, source, avail, number):          # what findmnt and mountpoint say of the window's disk
        self.put("fm_source", source + "\n"); self.put("fm_avail", f"{avail}\n"); self.put("mp_dev", number + "\n")
        self.exe("mountpoint", f"exec cat {self.d}/mp_dev")
        self.exe("findmnt", f'case "$*" in *AVAIL*) cat {self.d}/fm_avail;; *) [ -s {self.d}/fm_source ] && cat {self.d}/fm_source;; esac')
        self.exe("systemd-run", 'exec /usr/bin/systemd-run --user "$@"')


class Window:
    """a script and its package in pkg/, on the board a"""
    script, files, env = None, [], {}               # the script, the files that have to be gone or stay, what else it has in its environment

    def __init__(self, work, name):
        self.name, self.d = name, os.path.join(work, name)
        shutil.rmtree(self.d, ignore_errors=True)
        self.a, self.pkg, self.conf = Board(self.d + "/a"), self.d + "/pkg", {}
        self.conf = {"SYS": self.a.d + "/sys", "PROC": self.a.d + "/proc"}
        self.sleeps = "auto"                    # what the controller's power/control has to be when all is over
        os.makedirs(self.pkg)

    def sums(self, names):
        open(self.pkg + "/md5sums.txt", "w").write(subprocess.run(["md5sum"] + names, cwd=self.pkg, capture_output=True, text=True).stdout)

    def start(self):
        self.a.put("conf.sh", "".join(f"{k}={v}\n" for k, v in self.conf.items()))
        env = dict(os.environ, PATH=self.a.d + "/bin:" + os.environ["PATH"], XSW_TEST=self.a.d + "/conf.sh", **self.env)
        self.p = subprocess.Popen(["bash", self.pkg + "/" + self.script], cwd="/", env=env, stdout=open(self.d + "/out.txt", "w"), stderr=subprocess.STDOUT,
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

    def during(self, event, delay=1.5, step="pack"):
        self.start()
        if self.until(f"{step}: PID"):
            time.sleep(delay); event()

    def finish(self, code, needs, stays=False):     # -> what is wrong
        try:
            rc = self.p.wait(100)
        except subprocess.TimeoutExpired:
            self.p.kill(); rc = "no end"
        time.sleep(2.5 if code == -9 else 0.3)
        t, bad = self.text(), []
        if rc != code: bad.append(f"exit {rc}, not {code}")
        for n in needs:
            if not re.search(n, t): bad.append(f"no '{n}' in the log")
        for f in self.files:
            if os.path.lexists(f) != stays: bad.append(f"{os.path.basename(f)} is " + ("gone" if stays else "still there"))
        if self.a.control() != self.sleeps: bad.append(f"power/control is {self.a.control()}, not {self.sleeps}")
        left = [l for l in subprocess.run(["ps", "-eo", "pid,args"], capture_output=True, text=True).stdout.splitlines() if self.d + "/" in l and "ps -eo" not in l]
        if left: bad.append(f"still running: {left[:3]}")
        return bad

    def kill(self): self.p.send_signal(signal.SIGKILL)


def run_all(make, cases, only, workers=10, alone=()):
    """make(name) -> a Window; cases: name -> f(window) -> what is wrong; alone: those that do not run beside others"""
    def run(name):
        c = make(name)
        try:
            bad = cases[name](c)
        except Exception as e:
            bad = [repr(e)]
        if not bad: shutil.rmtree(c.d, ignore_errors=True)
        print(f"{'ok  ' if not bad else 'FAIL'} {name} {'; '.join(bad)}", flush=True)
        return not bad
    names = only or list(cases)
    with concurrent.futures.ThreadPoolExecutor(workers) as ex:
        good = list(ex.map(run, [n for n in names if n not in alone]))
    good += [run(n) for n in names if n in alone]
    print(f"{sum(good)} of {len(good)} cases right")
    sys.exit(0 if all(good) else 1)
