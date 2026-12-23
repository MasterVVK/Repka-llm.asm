#!/usr/bin/env python3
"""Runs xswin.sh here: its programs under QEMU, in real scopes of the user's systemd, with made-up
sensors, /proc/meminfo, dmesg and findmnt; one case for each guard.

  test_xswin.py PACKAGE_DIR WORK_DIR QEMU [CASE...]
"""
import os, re, shutil, signal, subprocess, sys, threading, time

PKG, WORK, QEMU = (os.path.abspath(p) for p in sys.argv[1:4])
ONLY = sys.argv[4:]
CPUS_L, CPUS_B = "20,21,20,21", "22,23,22,23"
OLD = "[    1.000000] boot\n[  100.500000] usb 1-1: new device\n"
ZONES = ["soc", "bigcore0", "bigcore1", "littlecore", "center", "gpu", "npu"]


class Case:
    def __init__(self, name):
        self.d = d = os.path.join(WORK, name)
        self.name = name
        shutil.rmtree(d, ignore_errors=True)
        self.f = f"/dev/shm/xswin-test-{os.getpid()}/{name}"    # what the events change: not on a busy disk
        shutil.copytree(PKG, d + "/pkg", ignore=shutil.ignore_patterns("res-*"))
        os.makedirs(d + "/mnt")
        for i, z in enumerate(ZONES):
            self.put(f"sys/class/thermal/thermal_zone{i}/type", z + "-thermal\n")
            self.temp(i, 50)
        for c in (0, 4, 6):
            self.put(f"sys/devices/system/cpu/cpu{c}/cpufreq/scaling_cur_freq", "1800000\n")
            self.put(f"sys/devices/system/cpu/cpu{c}/cpufreq/scaling_governor", "ondemand\n")
        self.put("sys/class/block/nvme0n1p1/dev", "259:1\n")
        self.put("sys/class/block/nvme0n1p1/stat", "1 0 1000 0 1 0 1000 0 0 0 0\n")
        self.put("sys/class/block/mmcblk0/stat", "1 0 1000 0 1 0 1000 0 0 0 0\n")
        self.put("sys/class/block/nvme0n1/queue/scheduler", "[none] mq-deadline\n")
        self.mem(12000); self.put("proc/loadavg", "0.1 0.1 0.1 1/100 1\n")
        self.put("dmesg", OLD)
        self.put("fm_source", "/dev/nvme0n1p1 ext4\n"); self.put("fm_avail", "14000000000\n"); self.put("mp_dev", "259:1\n")
        self.exe("dmesg", f"exec cat {self.f}/dmesg")
        self.exe("mountpoint", f"exec cat {self.f}/mp_dev")
        self.exe("findmnt", f'case "$*" in *AVAIL*) cat {self.f}/fm_avail;; *) [ -s {self.f}/fm_source ] && cat {self.f}/fm_source;; esac')
        self.exe("systemd-run", f'''echo "$*" >> {self.f}/calls.txt
a=(); while [[ $1 == -* ]]; do a+=("$1"); [ "$1" = -p ] && {{ a+=("$2"); shift; }}; shift; done
if [ -e {self.f}/hang ] && [[ " $* " == *" $(cat {self.f}/hang) "* ]]; then exec /usr/bin/systemd-run --user "${{a[@]}}" /bin/sleep 300; fi
exec /usr/bin/systemd-run --user "${{a[@]}}" {QEMU} "$@"''')
        self.conf = {"MNT": d + "/mnt", "SYS": self.f + "/sys", "PROC": self.f + "/proc", "MIB": 24, "A55": CPUS_L, "A76": CPUS_B,
                     "MS": 250, "BWMIB": 16, "BWMS": 10, "MEMMIB": 32, "SLOTS": 8}
        self.env = {}

    def put(self, p, s):
        p = os.path.join(self.f, p)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p + ".new", "w") as f: f.write(s)
        os.chmod(p + ".new", 0o755)
        os.rename(p + ".new", p)

    def exe(self, n, s):
        self.put("bin/" + n, "#!/bin/bash\n" + s + "\n"); pass

    def temp(self, i, c): self.put(f"sys/class/thermal/thermal_zone{i}/temp", f"{c * 1000}\n")
    def mem(self, mib): self.put("proc/meminfo", f"MemTotal: 16000000 kB\nMemFree: 1 kB\nMemAvailable:   {mib * 1024} kB\n")
    def klines(self, s):
        with open(self.f + "/dmesg", "a") as f: f.write(s)
    @property
    def file(self): return self.d + "/mnt/xsw1-probe.bin"

    def start(self):
        self.put("conf.sh", "".join(f"{k}={v}\n" for k, v in self.conf.items()))
        env = dict(os.environ, PATH=self.f + "/bin:" + os.environ["PATH"], XSW_TEST=self.f + "/conf.sh", **self.env)
        self.out = open(self.d + "/out.txt", "w")
        self.p = subprocess.Popen(["bash", self.d + "/pkg/xswin.sh"], cwd="/", env=env, stdout=self.out, stderr=subprocess.STDOUT,
                                  preexec_fn=lambda: [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGINT, signal.SIGHUP)])

    def text(self):
        t = open(self.d + "/out.txt", errors="replace").read()
        for r in os.listdir(self.d + "/pkg"):
            if r.startswith("res-"):
                t = open(f"{self.d}/pkg/{r}/window.log", errors="replace").read()
        return t

    def until(self, s, t=90):
        end = time.time() + t
        while time.time() < end:
            if s in self.text(): return True
            if self.p.poll() is not None: return s in self.text()
            time.sleep(0.05)
        return False

    def step_pid(self):
        m = re.findall(r"PID (\d+), memory.max", self.text())
        return int(m[-1]) if m else None


def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False


CASES = {}
def case(f): CASES[f.__name__] = f; return f

def finish(c, code, needs, wait=120, gone=True):
    try: rc = c.p.wait(wait)
    except subprocess.TimeoutExpired: c.p.kill(); rc = "no end"
    t = c.text(); bad = []
    if rc != code: bad.append(f"exit {rc}, not {code}")
    for n in ([needs] if isinstance(needs, str) else needs):
        if not re.search(n, t): bad.append(f"no '{n}' in the log")
    if gone and os.path.lexists(c.file): bad.append("the file is still there")
    pid = c.step_pid()
    if pid and alive(pid): bad.append(f"the program {pid} still runs")
    return bad

def during(c, step, event, delay=0.6):
    c.start()
    if not c.until(f"{step}: PID"): return ["never came to " + step]
    time.sleep(delay); event()

@case
def ok(c):
    c.start()
    bad = finish(c, 0, ["all steps done", "removed and gone", "memory.max 1992294400, memory.swap.max 0", r"both parts of 12 experts of 12|both parts of 13 experts of 13",
                        "run t@.*MB/s", "run l@.*median", "run tm@.*of m alone", "no MAP_HUGETLB", "bwprobe: done", "gen .*O_DIRECT in .*MB/s"], 200)
    if len(re.findall(r"^\S+ == ", c.text(), re.M)) != 6: bad.append("not 6 steps")
    # the percentiles again, from the misses printed one by one
    got, n = [], 0
    for l in c.text().splitlines():
        if "us both/gate-up:" in l: got += [tuple(map(int, x.split("/"))) for x in l.split("gate-up: ")[1].split()]
        elif got:
            m = re.search(r"(\d+) misses .*both parts: median (\d+), p90 (\d+), max (\d+), min (\d+) us; gate/up: median (\d+), p90 (\d+), max (\d+), min (\d+)", l)
            v = [int(x) for x in m.groups()]; w = [len(got)]
            for k in (0, 1):
                a = sorted(x[k] for x in got); w += [a[(len(a) * p + 99) // 100 - 1] for p in (50, 90, 100)] + [a[0]]
            if v != w: bad.append(f"percentiles {v}, from the misses {w}")
            got = []; n += 1
    want = len(re.findall(r"run l@\S+ on 4k pages.*: [1-9]\d* misses", c.text()))    # (a busy host: a run may have none)
    if not n or n != want: bad.append(f"{n} runs with their misses, {want} with some")
    return bad
@case
def benign_lines(c):
    r = during(c, "disk", lambda: c.klines("[  200.100000] usb 1-1: reset\n[  200.200000] EXT4-fs (nvme0n1p1): re-mounted. Quota mode: none.\n[  201.0] audit: type=1400 debug\n"))
    return r or finish(c, 0, ["all steps done", "kernel: .*usb 1-1: reset"], 200)
@case
def hot_big(c): return during(c, "disk", lambda: c.temp(2, 85)) or finish(c, 6, ["bigcore1-thermal at 85 C", "removed and gone"])
@case
def hot_soc_mem(c): return during(c, "mem", lambda: c.temp(0, 91)) or finish(c, 6, ["soc-thermal at 91 C", "removed and gone"])
@case
def hot_84_goes_on(c): return during(c, "disk", lambda: c.temp(1, 84)) or finish(c, 0, "all steps done", 200)
@case
def hot_start(c): c.temp(0, 70); c.conf["COOL_MAX"] = 3; c.start(); return finish(c, 6, "SoC 70 C after 3 s of waiting")
@case
def cools(c):
    c.temp(0, 67); c.start()
    if not c.until("waiting at most"): return ["did not wait"]
    time.sleep(2); c.temp(0, 66)
    return finish(c, 0, ["gen: SoC 66 C after", "all steps done"], 200)
@case
def sensor_gone(c): return during(c, "disk", lambda: os.remove(c.f + "/sys/class/thermal/thermal_zone0/temp")) or finish(c, 6, "sensor cannot be read")
@case
def low_mem(c): return during(c, "disk", lambda: c.mem(1535)) or finish(c, 5, ["MemAvailable 1535 MiB, below 1536", "removed and gone"])
@case
def low_mem_start(c): c.mem(3000); c.start(); return finish(c, 5, "STOP before gen: MemAvailable 3000")
def kernel(line, want):
    def f(c): return during(c, "disk", lambda: c.klines(line)) or finish(c, 3, ["STOP in disk: the kernel's log", want, "removed and gone"])
    return f
CASES["k_warning"] = kernel("[  200.1] WARNING: CPU: 3 PID: 77 at mm/page_alloc.c:5000 x+0x1/0x2\n", "kernel: .*WARNING")
CASES["k_bug"] = kernel("[  200.1] BUG: scheduling while atomic: x/1/0x2\n", "kernel: .*BUG")
CASES["k_oops"] = kernel("[  200.1] Internal error: Oops: 0000000096000004 [#1] SMP\n", "kernel: .*Oops")
CASES["k_trace"] = kernel("[  200.1] Call trace:\n", "kernel: .*Call trace")
CASES["k_mmc"] = kernel("[  200.1] mmc0: running CQE recovery\n", "kernel: .*CQE")
CASES["k_nvme"] = kernel("[  200.1] nvme nvme0: I/O 5 QID 3 timeout, aborting\n", "kernel: .*timeout")
CASES["k_same_stamp"] = kernel("[  100.500000] blk_update_request: I/O error, dev nvme0n1, sector 8\n", "kernel: .*I/O error")
@case
def k_unreadable(c): return during(c, "disk", lambda: c.exe("dmesg", "exit 1")) or finish(c, 3, "dmesg cannot be read")
def md5(f):
    def g(c):
        with open(f"{c.d}/pkg/{f}", "ab") as x: x.write(b"\n")
        c.start(); b = finish(c, 2, [f"md5 of {f}: .*not started"])
        return b + (["something was started"] if os.path.exists(c.f + "/calls.txt") else [])
    return g
for f in ("xsbench", "bwprobe", "xswin.sh", "README.ru.md"): CASES["md5_" + f.split(".")[0]] = md5(f)
@case
def file_exists(c):
    open(c.file, "w").write("somebody's\n"); c.start()
    b = finish(c, 2, "exists already: not touched", gone=False)
    return b + ([] if open(c.file).read() == "somebody's\n" else ["the file was changed"])
@case
def file_appears(c): # somebody makes it between the check and gen: not removed
    c.exe("top", f"echo other > {c.file}"); c.start()
    b = finish(c, 1, ["errno 17", "STOP: gen ended with rc 4"], gone=False)
    return b + ([] if os.path.exists(c.file) and open(c.file).read() == "other\n" else ["the file was changed"])
@case
def link_exists(c):
    os.symlink("/nowhere", c.file); c.start(); b = finish(c, 2, "exists already", gone=False)
    return b + ([] if os.path.islink(c.file) else ["the link is gone"])
def refused(want, **put):
    def f(c):
        for k, v in put.items(): c.put(k, v)
        c.start(); b = finish(c, 2, want)
        return b + (["something was started"] if os.path.exists(c.f + "/calls.txt") else [])
    return f
CASES["mount_emmc"] = refused("has /dev/mmcblk0p2 ext4 mounted", fm_source="/dev/mmcblk0p2 ext4\n")
CASES["mount_none"] = refused("has nothing mounted", fm_source="")
CASES["mount_two"] = refused("not /dev/nvme0n1p1 alone", fm_source="/dev/nvme0n1p1 ext4\n/dev/mmcblk0p2 ext4\n")
CASES["mount_number"] = refused("is on device 179:2", mp_dev="179:2\n")
CASES["no_space"] = refused("MiB free on", fm_avail="500000000\n")
@case
def step_time(c): c.put("hang", "ms=250"); c.conf["TL"] = 12; c.start(); return finish(c, 7, ["STOP in disk: over its 12 s", "removed and gone"])
@case
def window_time(c): c.conf["WINDOW"] = 60; c.start(); return finish(c, 7, [r"STOP before \w+: .* of 60 gone", "removed and gone"], 200)
def sig(s, code, step):
    def f(c): return during(c, step, lambda: c.p.send_signal(s)) or finish(c, code, ["stopped by " + s.name[3:], "removed and gone"])
    return f
CASES["sig_int"] = sig(signal.SIGINT, 130, "disk")
CASES["sig_term"] = sig(signal.SIGTERM, 143, "check")
CASES["sig_hup"] = sig(signal.SIGHUP, 129, "mem")
@case
def killed(c):
    r = during(c, "disk", lambda: c.p.kill())
    if r: return r
    c.p.wait(); time.sleep(3.5)
    return finish(c, -9, "the script was killed; .* removed and gone")
@case
def wrong_data(c):
    c.start()
    if not c.until("gen: rc 0"): return ["no gen"]
    with open(c.file, "r+b") as f: f.seek(3000000); f.write(b"\1")
    return finish(c, 1, ["WRONG DATA|STOP: check ended with rc 1", "removed and gone"])

def one(n, sem, res):
    with sem:
        t = time.time()
        try:
            c = Case(n); bad = CASES[n](c)
        except Exception as e: bad = [repr(e)]
        res[n] = bad
        print(f"{'ok  ' if not bad else 'FAIL'} {n} ({time.time() - t:.0f} s) {'; '.join(bad)}", flush=True)

names = ONLY or list(CASES)
sem, res = threading.Semaphore(int(os.environ.get("JOBS", "8"))), {}
bystander = subprocess.Popen(["bash", "-c", "exec -a xsbench sleep 1000"])
ts = [threading.Thread(target=one, args=(n, sem, res)) for n in names]
[t.start() for t in ts]; [t.join() for t in ts]
print("a process of the same name, not ours, still runs:", bystander.poll() is None)
bystander.kill()
shutil.rmtree(f"/dev/shm/xswin-test-{os.getpid()}", ignore_errors=True)
print(f"{sum(not b for b in res.values())} of {len(names)} cases ok")
sys.exit(any(res.values()))
