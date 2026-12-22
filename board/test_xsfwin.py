#!/usr/bin/env python3
"""Runs xsfwin.sh here: the engine under QEMU on a small model, on a board of fakeboard.py; one case for each answer that
is not right and each way to end early.

  test_xsfwin.py WORK_DIR QEMU ENGINE PLE PREFIX REF.json [CASE...]
      PREFIX.dense.asmbin, .xs0, .xs1: the small model; REF.json: its prompts and answers (ask.py)
"""
import itertools, re, json, os, shutil, signal, sys, time
from fakeboard import Window, run_all

WORK, QEMU, ENGINE, PLE, PREFIX, REF = (os.path.abspath(p) for p in sys.argv[1:7])
ONLY, HERE = sys.argv[7:], os.path.dirname(os.path.abspath(__file__))
MMC = "[  200.000000] mmc0: running CQE recovery\n"
NUMBER = itertools.count()
NAMES = ["xsfwin.sh", "guard.sh", "ask.py", "window.conf", "ask.json", "asm-llm-xs"]


class Full(Window):
    script = "xsfwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        for f in NAMES[:3]: shutil.copy(os.path.join(HERE, f), self.pkg)
        with open(self.pkg + "/asm-llm-xs", "w") as f: f.write(f'#!/bin/bash\nexec {QEMU} -cpu max {ENGINE} "$@"\n')
        os.chmod(self.pkg + "/asm-llm-xs", 0o755)
        self.a.disk("/dev/nvme0n1p1 ext4", 1, "259:1")
        self.a.exe("findmnt", 'case "$*" in */optane*) echo /dev/nvme0n1p1 ext4;; *) echo /dev/mmcblk0p1 ext4;; esac')
        self.a.exe("mountpoint", 'case "$*" in */optane*) echo 259:1;; *) echo 179:1;; esac')
        first = json.load(open(REF))[0]
        self.ref = [dict(first, n=3, answer=list(first["answer"])), dict(first, name="again", n=2)]
        self.what = dict(DENSE=PREFIX + ".dense.asmbin", XS0=PREFIX + ".xs0", XS1=PREFIX + ".xs1", PLE=PLE, ASK="ask.json", XSMEM=107, KEEP=11,
                         LOAD_RATE=1000, LOAD_BYTES=300000000, MEM=2000, RUNS="(plain one)", run_plain="()", run_one="(--xs-threads 1)")
        self.what["SIZES"] = '"' + " ".join(f"{os.path.getsize(self.what[f])} {self.what[f]}" for f in ("DENSE", "XS0", "XS1", "PLE")) + '"'
        cpu = 4 + 4 * (next(NUMBER) % (os.cpu_count() // 4 - 1))                 # four of its own for each case
        self.conf.update(MNT0="/optane", AWAKE="devices/platform/fe2e0000.mmc", ANSWERS=70, A76=f"{cpu}-{cpu + 3}")

    def start(self):
        open(self.pkg + "/window.conf", "w").write("".join(f"{k}={v}\n" for k, v in self.what.items()))
        json.dump(self.ref, open(self.pkg + "/ask.json", "w"))
        self.sums(NAMES)
        super().start()


CASES = {}
def case(f): CASES[f.__name__] = f; return f
@case
def ok(c): c.start(); return c.finish(0, ["plain: ask: p6: all 3 tokens as they have to be, logits as they have to be", "one: ask: again: all 2 tokens as .*known", "one: ask: .* 2 of 2 as they", "plain: the eMMC was read at 0 MB/s at most; anon [0-9]+ file", "every answer is that of", "memory.max 2097152000, memory.swap.max 0"])
@case
def from0(c):                                   # a prompt that goes on from the last answer, and the same from position 0
    p6 = c.ref[0]; more = dict(name="more", prompt=p6["prompt"] + p6["answer"][:3] + [1286], answer=[0, 0], strict=False)
    c.ref = [p6, more, p6, dict(more, name="fresh", from0=True)]; c.what["RUNS"] = "(plain)"; c.start()
    bad = c.finish(0, ["more: .*; prompt 10 tokens [(][1-9][0-9]* known[)]", "fresh: .*; prompt 10 tokens [(]0 known[)]"])
    told = re.findall("ask: tokens (.*)", c.text())
    return bad + ([] if len(told) == 2 and told[0] == told[1] else [f"not the same tokens: {told}"])
@case
def other_token(c): c.ref[0]["answer"][1] += 1; c.start(); return c.finish(1, ["plain: ask: p6: OTHER TOKENS from number 1 of 3", "one: ask: .* 1 of 2 as they", "not as they have to be: plain one"])
@case
def other_logits(c): c.ref[1]["logits_md5"] = "0" * 32; c.what["RUNS"] = "(plain)"; c.start(); return c.finish(1, ["again: all 2 tokens as they have to be, OTHER LOGITS", "not as they have to be: plain"])
@case
def only_told(c): c.ref[0]["answer"][1] += 1; c.ref[0]["strict"] = False; c.what["RUNS"] = "(plain)"; c.start(); return c.finish(0, ["p6: other tokens from number 1 of 3.*only to be told", "every answer is that of"])
@case
def bad_option(c): c.what["run_one"] = "(--xs-keep 5000)"; c.start(); return c.finish(1, ["one: ask: the engine has ended, rc 1|the engine has ended, rc 1", "not as they have to be: one"])
@case
def mmc(c): c.during(lambda: c.a.klines(MMC), 3, "plain"); return c.finish(3, ["STOP in plain: the kernel's log: .*CQE recovery"])
@case
def emmc_fast(c):                               # the dense file comes back page by page
    def fast(n=[1000]):
        for _ in range(16): n[0] += 1000000; c.a.put("sys/class/block/mmcblk0/stat", f"1 0 {n[0]} 0 1 0 0 0 0 0 0\n"); time.sleep(0.5)
    c.what["LOAD_RATE"] = 100; c.during(fast, 1, "plain"); return c.finish(4, ["STOP in plain: the eMMC is read at [0-9]+ MB/s, it should be 100 at most"])
@case
def low_memory(c): c.during(lambda: c.a.mem(1500), 3, "plain"); return c.finish(5, ["STOP in plain: MemAvailable 1500 MiB"])
@case
def hot(c): c.during(lambda: c.a.temp(1, 86), 3, "plain"); return c.finish(6, ["STOP in plain: bigcore0-thermal at 86 C"])
@case
def slow(c): c.conf["ANSWERS"] = -15; c.start(); return c.finish(7, ["STOP in plain: over its 5 s"])
@case
def killed(c): c.during(c.kill, 3, "plain"); return c.finish(-9, [])
@case
def term(c): c.during(lambda: c.p.send_signal(signal.SIGTERM), 3, "plain"); return c.finish(143, ["stopped by TERM"])
@case
def no_file(c): c.what["SIZES"] = '"1 /nowhere/x"'; c.start(); return c.finish(2, ["/nowhere/x: no file, not 1 bytes: not started"])
@case
def other_size(c): c.what["SIZES"] = f'"5 {c.what["DENSE"]}"'; c.start(); return c.finish(2, ["dense.asmbin: [0-9]+, not 5 bytes: not started"])
@case
def no_memory(c): c.a.mem(3000); c.start(); return c.finish(5, ["STOP before plain: MemAvailable 3000 MiB, the step may take 2000"])

os.makedirs(WORK, exist_ok=True)
run_all(Full, CASES, ONLY, workers=5)
