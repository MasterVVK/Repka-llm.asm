#!/usr/bin/env python3
"""Runs daywin.sh here: the everyday start with a small model in QEMU, on a board of fakeboard.py, as services and scopes of the user's systemd.

  test_daywin.py WORK_DIR QEMU ENGINE PLE PREFIX [CASE...]
      PREFIX.dense.asmbin, .xs0, .xs1: the small model. In the environment: NPU_ENGINE, a build with a stand-in for the NPU (case npu); DRAFTS, the
      engine's options for drafts and head codes, "--mtp FILE --mtp-spec .. --head-pq FILE" (case talks: without them a prompt sent once more is read
      again); CONF: what qwen4.conf has to say besides, "XSMEM=900 KEEP=0 MEM=5000"
"""
import itertools, json, os, shutil, signal, subprocess, sys, time
from fakeboard import Window, run_all

WORK, QEMU, ENGINE, PLE, PREFIX = (os.path.abspath(p) for p in sys.argv[1:6]); HERE = os.path.dirname(os.path.abspath(__file__))
os.environ["OPTANE_DEV"] = "/dev/null"         # no NVMe disk: every command is answered at once (optane.py)
FILES = ["daywin.sh", "guard.sh", "optane.py", "day.py", "qwen4.sh", "chat.py", "chat.html"]; NUMBER = itertools.count(); SETS = os.environ.get("CPU_SETS", "4-7 8-11 12-15 16-19").split()
opt = os.environ.get; size = lambda *f: " ".join(f"{os.path.getsize(x)} {x}" for x in f)


class Day(Window):              # (NPU=1 in all cases: the engine is let end by itself; it reads with the stand-in in the case npu alone, which takes long)
    script = "daywin.sh"

    def __init__(self, name, engine=ENGINE, npu=False, cool=50, talks=1):
        super().__init__(WORK, name); n = next(NUMBER); cpus = SETS[n % len(SETS)]; self.unit = f"qwen4-day{os.getpid()}-{n}"; self.sleeps = "auto"
        for f in FILES: shutil.copy(os.path.join(HERE, f), self.pkg)
        shutil.copy(os.path.join(HERE, "../scripts/serve.py"), self.pkg)
        open(self.pkg + "/asm-llm-xs", "w").write(f'#!/bin/bash\nexec {QEMU} -cpu max {engine} "$@"\n'); os.chmod(self.pkg + "/asm-llm-xs", 0o755)
        self.a.disk("/dev/nvme0n1p1 ext4", 1, "259:1"); self.a.link()
        self.a.exe("findmnt", 'case "$*" in */dev/shm*) echo /dev/nvme0n1p1 ext4;; *) echo /dev/mmcblk0p1 ext4;; esac')
        self.a.exe("mountpoint", 'case "$*" in *-q*) exit 0;; */dev/shm*) echo 259:1;; *) echo 179:1;; esac')
        self.heat = self.a.d + "/heat"; open(self.heat, "w").write(f"{cool * 1000}\n")
        d, x0, x1 = PREFIX + ".dense.asmbin", PREFIX + ".xs0", PREFIX + ".xs1"
        open(self.pkg + "/qwen4.conf", "w").write(f'''DENSE={d} XS0={x0} XS1={x1} PLE={PLE}
SIZES="{size(d, x0, x1, PLE)}"
TALK={8500 + (os.getpid() + n) % 400} TALK_HOST=127.0.0.1 XSMEM=240 KEEP=11 LOAD_RATE=1000 LOAD_BYTES=30000000000 MEM=3000 CTX=1024 TALKS={talks} MMC=mmc0 CLOCK=150000000 NPU=1 LINK_OK=1 {opt("CONF", "")}
run_talk=({opt("DRAFTS", "")} --xs-guess 1 --xs-idle 12 --xs-share --keep-script 2.5 --cool 80 --cool-from {self.heat} {"--npu --npu-mem 0 --npu-min 20" if npu else ""})
RIVALS="{self.unit}-rival.service"
''')
        self.rival = f"{os.environ['XDG_RUNTIME_DIR']}/systemd/user/{self.unit}-rival.service"; os.makedirs(os.path.dirname(self.rival), exist_ok=True); self.files = [self.rival]
        self.day = dict(ask="Столица Франции?", answer=None, most=6, text="река бежит вниз, " * (4 if npu else 12 if talks == 1 else 20), left=3, told=6, stop=3, end=200, wait=600)
        self.conf.update(MNT0="/dev/shm", MNT1="/", UNIT=self.unit, SYSTEMD="(--user)", GENTLE=200, LIMIT=1500, WINDOW=1600, FLOOR=1536, RIVAL=self.rival)
        self.a.put("q.sh", "".join(f"{k}={v}\n" for k, v in dict(UNIT=self.unit, SYS=self.a.d + "/sys", PROC=self.a.d + "/proc", SYSTEMD="(--user)", A76=cpus, A55=cpus, MNT0="/dev/shm").items()))

    def start(self):
        json.dump(self.day, open(self.pkg + "/day.json", "w"), ensure_ascii=False)
        self.sums(FILES + ["serve.py", "qwen4.conf", "day.json", "asm-llm-xs"]); self.env = dict(QWEN4_TEST=self.a.d + "/q.sh"); super().start()

    def finish(self, code, needs):
        try: self.p.wait(1500)
        except subprocess.TimeoutExpired: self.p.kill()
        if code == -9: self.until("ended after|ended by itself", 1); time.sleep(3)
        for _ in range(400):
            if self.state() == "inactive": break
            time.sleep(0.5)
        bad = super().finish(code, needs); s = self.state()
        if s != "inactive": bad.append(f"the service is {s}")
        log = subprocess.run(["journalctl", "--user", "-u", self.unit, "--no-pager", "-o", "cat"], capture_output=True, text=True).stdout
        if "SIGKILL" in log or "timed out" in log or "remains running" in log: bad.append("the engine was killed or left alone")
        return bad

    def state(self): return subprocess.run(["systemctl", "--user", "show", "-p", "ActiveState", "--value", self.unit], capture_output=True, text=True).stdout.strip()

    def reading(self, event, delay=4):          # the event comes while the long text is read
        self.start()
        if self.until_day("its visitor leaves", 300): time.sleep(delay); event()

    def until_day(self, s, t):
        end = time.time() + t
        while time.time() < end and self.p.poll() is None:
            for r in os.listdir(self.pkg):
                f = f"{self.pkg}/{r}/day.txt"
                if r.startswith("res-") and os.path.exists(f) and s in open(f, errors="replace").read(): return True
            time.sleep(0.1)
        return False


RIGHT = ["the visitor has left", "the engine goes on, the answer is the same", "ok +meanwhile qwen4.sh status: Модель выключается", "the engine has ended by itself", "the other service has waited", "qwen4.sh start beside it: .*вместе с моделью нельзя",
         "the same answer as before", "qwen4.sh stop: rc 0", "ok +nothing was killed", " 0 wrong", "a day went as it has to"]
cases = {
    "right": lambda c: (c.start(), c.finish(0, RIGHT))[1],
    "npu": lambda c: (c.start(), c.finish(0, RIGHT + ["npu +: prompt matmuls on the NPU"]))[1],
    "warm": lambda c: (c.start(), c.finish(0, RIGHT + ["cool +: [1-9][0-9.]* s of rest, the hottest sensor 88"]))[1],      # it rests twice as long as it works
    "talks": lambda c: (c.start(), c.finish(0, RIGHT + ["ok +[1-9][0-9]+ of its tokens were not read again, another question had come between"]))[1],
    "hot": lambda c: (c.reading(lambda: c.a.temp(1, 86)), c.finish(6, ["STOP in day: .* at 86 C", "stopped by TERM: Qwen4 is told to stop", "the engine has ended by itself after"]))[1],
    "memory": lambda c: (c.reading(lambda: c.a.mem(1500)), c.finish(5, ["STOP in day: MemAvailable 1500 MiB", "the engine has ended by itself after"]))[1],
    "term": lambda c: (c.reading(lambda: c.p.send_signal(signal.SIGTERM)), c.finish(143, ["stopped by TERM", "the engine has ended by itself after"]))[1],
    "killed": lambda c: (c.reading(c.kill), c.finish(-9, ["the engine has ended by itself after"]))[1],
    "lost": lambda c: (c.reading(c.lose), c.finish(1, ["still runs .*it is told to stop", "has ended after"]))[1],
    "restarts": lambda c: restarting(c),
    "gone": lambda c: gone(c),
    "slow": lambda c: (c.a.link(1, 128), c.start(), c.finish(2, ["link 2.5 GT/s x1", "the Optane's link is not as after a boot"]))[2],
    "ending": lambda c: ending(c),
}


def restarting(c):                              # qwen4.sh start beside a service that is just waiting for its next try: it is refused, the service stays as it is
    env = dict(os.environ, PATH=c.a.d + "/bin:" + os.environ["PATH"], QWEN4_TEST=c.a.d + "/q.sh"); name = os.path.basename(c.rival); ctl = lambda *a: subprocess.run(["systemctl", "--user", *a], capture_output=True, text=True).stdout
    now = lambda: ctl("show", "-p", "ActiveState,SubState", "--value", name).split()
    open(c.rival, "w").write("[Service]\nExecStart=/bin/false\nRestart=always\nRestartSec=900\n"); ctl("daemon-reload"); ctl("start", name); time.sleep(1); a = now()
    r = subprocess.run(["bash", "qwen4.sh", "start"], cwd=c.pkg, env=env, capture_output=True, text=True); b = now(); up = c.state(); ctl("stop", name, c.unit); os.remove(c.rival); ctl("daemon-reload")
    return [x for x, bad in ((f"the service was {a}, not waiting", a != ["activating", "auto-restart"]), (f"it became {b}", a != b), (f"start: rc {r.returncode} {r.stderr[-120:]!r}", r.returncode != 1 or "вместе с моделью нельзя" not in r.stderr),
                             (f"Qwen4 is {up}", up != "inactive")) if bad]


def gone(c):                                    # the board does not see the Optane: start and status say so, nothing is started
    env = dict(os.environ, PATH=c.a.d + "/bin:" + os.environ["PATH"], QWEN4_TEST=c.a.d + "/q.sh"); shutil.rmtree(c.a.d + "/sys/class/block/nvme0n1p1")
    a, b = (subprocess.run(["bash", "qwen4.sh", what], cwd=c.pkg, env=env, capture_output=True, text=True) for what in ("start", "status"))
    return [x for x, bad in ((f"start: rc {a.returncode} {a.stderr[-120:]!r}", a.returncode != 1 or "Не запущено: диск Optane пропал" not in a.stderr), (f"status: {b.stdout!r}", "Диск Optane пропал" not in b.stdout), (f"Qwen4 is {c.state()}", c.state() != "inactive")) if bad]


def ending(c):                                  # qwen4.sh while the service is on its way out: start is refused, status says so, stop waits for the end
    env = dict(os.environ, PATH=c.a.d + "/bin:" + os.environ["PATH"], QWEN4_TEST=c.a.d + "/q.sh"); f = os.path.dirname(c.rival) + f"/{c.unit}.service"; ctl = lambda *a: subprocess.run(["systemctl", "--user", *a], capture_output=True, text=True).stdout
    open(f, "w").write("[Service]\nExecStart=/bin/sleep 900\nExecStop=/bin/sleep 6\n"); ctl("daemon-reload"); ctl("start", c.unit); ctl("stop", "--no-block", c.unit); time.sleep(0.5)
    q = lambda what: subprocess.run(["bash", "qwen4.sh", what], cwd=c.pkg, env=env, capture_output=True, text=True)
    a, b = q("start"), q("status"); between = c.state(); t = time.time(); d = q("stop"); t = time.time() - t; after = c.state(); e = q("status"); os.remove(f); ctl("daemon-reload")
    return [x for x, bad in ((f"it was {between}, not on its way out", between != "deactivating"), (f"start: rc {a.returncode} {a.stderr[-120:]!r}", a.returncode != 1 or "ещё выключается" not in a.stderr), (f"status: {b.stdout[:90]!r}", "Модель выключается" not in b.stdout),
                             (f"stop: rc {d.returncode} after {t:.1f} s, then {after}: {d.stdout[-90:]!r}", d.returncode != 0 or t < 2 or after != "inactive"), (f"status in the end: {e.stdout[:90]!r}", "Модель выключена" not in e.stdout)) if bad]


def lose(self):                                 # day.py itself is killed: the window's end has the service stopped
    for r in os.listdir(self.pkg):
        if r.startswith("res-"):
            for p in open("/sys/fs/cgroup" + open(f"{self.pkg}/{r}/step.pid").read().split()[1].replace("/sys/fs/cgroup", "") + "/cgroup.procs").read().split(): os.kill(int(p), signal.SIGKILL)


Day.lose = lose
make = lambda name: Day(name, os.environ["NPU_ENGINE"], True) if name == "npu" else Day(name, cool=88) if name == "warm" else Day(name, talks=2) if name == "talks" else Day(name)
run_all(make, cases, sys.argv[6:] or [c for c in cases if (c != "npu" or opt("NPU_ENGINE")) and (c != "talks" or opt("DRAFTS"))], workers=int(os.environ.get("CASES", 4)))
