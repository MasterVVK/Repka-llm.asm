#!/usr/bin/env python3
"""Runs xsfwin.sh here: the engine under QEMU on a small model, on a board of fakeboard.py; one case for each answer that
is not right and each way to end early. The cases net_...: its files but xs0 come from another board (netdisk.py), which is
this host with sensors of its own.

  test_xsfwin.py WORK_DIR QEMU ENGINE PLE PREFIX REF.json MODEL.asmbin RECIPE PLE.sums [CASE...]
      PREFIX.dense.asmbin, .xs0, .xs1: the small model; REF.json: its prompts and answers (ask.py); RECIPE.xsr, .xs0:
      MODEL's recipe and its first store; PLE.sums: netsums.py's of "table=PLE:4096"
"""
import itertools, re, json, os, shutil, signal, struct, subprocess, sys, time, urllib.request, zlib
from fakeboard import Board, Window, run_all
os.environ["OPTANE_DEV"] = "/dev/null"         # no NVMe disk: every command is answered at once (optane.py)

WORK, QEMU, ENGINE, PLE, PREFIX, REF, MODEL, RECIPE, SUMS = (os.path.abspath(p) for p in sys.argv[1:10])
ONLY, HERE = sys.argv[10:], os.path.dirname(os.path.abspath(__file__))
MMC = "[  200.000000] mmc0: running CQE recovery\n"
NUMBER = itertools.count()
NAMES = ["xsfwin.sh", "guard.sh", "ask.py", "optane.py", "window.conf", "ask.json", "asm-llm-xs"]


class Full(Window):
    script = "xsfwin.sh"

    def __init__(self, name):
        super().__init__(WORK, name)
        for f in NAMES[:4]: shutil.copy(os.path.join(HERE, f), self.pkg)
        self.a.link()
        with open(self.pkg + "/asm-llm-xs", "w") as f: f.write(f'#!/bin/bash\nexec {QEMU} -cpu max {ENGINE} "$@"\n')
        os.chmod(self.pkg + "/asm-llm-xs", 0o755)
        self.a.disk("/dev/nvme0n1p1 ext4", 1, "259:1")
        self.a.exe("findmnt", 'case "$*" in */optane*) echo /dev/nvme0n1p1 ext4;; *) echo /dev/mmcblk0p1 ext4;; esac')
        self.a.exe("mountpoint", 'case "$*" in */optane*) echo 259:1;; *) echo 179:1;; esac')
        first = json.load(open(REF))[0]
        self.ref = [dict(first, n=3, answer=list(first["answer"])), dict(first, name="again", n=2)]
        self.what = dict(DENSE=PREFIX + ".dense.asmbin", XS0=PREFIX + ".xs0", XS1=PREFIX + ".xs1", PLE=PLE, ASK="ask.json", XSMEM=107, KEEP=11,
                         LOAD_RATE=1000, LOAD_BYTES=300000000, MEM=2000, LINK_OK=1, RUNS="(plain one)", run_plain="()", run_one="(--xs-threads 1)")
        self.what["SIZES"] = '"' + " ".join(f"{os.path.getsize(self.what[f])} {self.what[f]}" for f in ("DENSE", "XS0", "XS1", "PLE")) + '"'
        sets = os.environ.get("CPU_SETS", " ".join(f"{c}-{c + 3}" for c in range(4, os.cpu_count() - 3, 4))).split(); cpus = sets[next(NUMBER) % len(sets)]         # four of its own for each case
        self.conf.update(MNT0="/optane", AWAKE="devices/platform/fe2e0000.mmc", ANSWERS=70, A76=cpus, THREADS=min(4, 1 - eval(cpus)))

    more, names = (), NAMES

    def trial(self, probe):                     # netwin.sh instead of the engine's window
        self.net()
        self.script, self.names, self.what["PROBE"] = "netwin.sh", ["netwin.sh", "guard.sh", "netprobe.py", "window.conf"], f"({probe})"
        for f in ("netwin.sh", "netprobe.py"): shutil.copy(os.path.join(HERE, f), self.pkg)

    def net(self, rate=2000, **what):           # the second disk is another board, b
        self.b, self.mnt, self.more = Board(self.d + "/b"), self.d + "/seen", ("netdisk.py", "netserve.py", "m.xsr", "files.sums", "known_hosts")
        for f in self.more[:2]: shutil.copy(os.path.join(HERE, f), self.pkg)
        shutil.copy(RECIPE + ".xsr", self.pkg + "/m.xsr")
        shutil.copy(SUMS, self.pkg + "/files.sums")
        open(self.pkg + "/known_hosts", "w").write("none\n")
        self.a.exe("ssh", f'''while [[ $1 == -* ]]; do case $1 in -o|-c) shift 2;; *) shift;; esac; done
[ "$1" = root@model ] || exit 99; shift
[ -e {self.b.d}/refuse ] && {{ echo "Host key verification failed." >&2; exit 255; }}
export SYS={self.b.d}/sys PROC={self.b.d}/proc PATH={self.b.d}/bin:$PATH
case "$*" in *netdisk.py*) echo $$ > {self.b.d}/files.pid;; *) echo $$ > {self.b.d}/watch.pid;; esac
exec bash -c "$*"''')
        m = self.mnt
        self.what.update(MNT1="", SRC="root@model", NET=m, DENSE=m + "/m.dense", XS0=RECIPE + ".xs0", XS1=m + "/m.xs1", PLE=m + "/m.table", LOAD_RATE=rate, NETFILES='"' + " ".join(self.more) + '"',
                         NETARGS=f"(--rate {rate} --recipe m.xsr --model {MODEL} --sums files.sums --file m.dense=dense --file m.xs1=xs1 --file m.table=table:{PLE})")
        size = {f: os.path.getsize(p) for f, p in (("DENSE", RECIPE + ".dense.asmbin"), ("XS0", RECIPE + ".xs0"), ("XS1", RECIPE + ".xs1"), ("PLE", PLE))}
        self.what["SIZES"] = '"' + " ".join(f"{n} {self.what[f]}" for f, n in size.items()) + '"'
        self.what.update(what)
        os.environ["NETDISK_NUMPY"] = os.path.join(HERE, "../scripts")

    def pid(self, n): return int(open(f"{self.b.d}/{n}.pid").read())
    def finish(self, code, needs, stays=False):
        bad = super().finish(code, needs, stays)
        if self.more and self.mnt in open("/proc/mounts").read(): bad.append("the directory is still mounted")
        if self.more and os.path.exists(self.mnt): bad.append("the directory is still there")
        return bad

    def start(self):
        open(self.pkg + "/window.conf", "w").write("".join(f"{k}={v}\n" for k, v in self.what.items()))
        json.dump(self.ref, open(self.pkg + "/ask.json", "w"))
        self.sums(self.names + list(self.more))
        super().start()


CASES = {}
def case(f): CASES[f.__name__] = f; return f
@case
def link_slow(c): c.a.link(1, 128); c.start(); return c.finish(2, ["at the start: the disk: on the bus, .*link 2.5 GT/s x1, MaxPayload 128/128", "the Optane's link is not as after a boot"])
@case
def link_down(c):                               # the link has become slower during a run, the disk answers: the run ends, no other one is begun
    c.what["RUNS"] = "(plain more)"; c.what["run_more"] = c.what["run_plain"]; c.during(lambda: c.a.link(1, 128, 1, 0x41, True, (0, 15, 255, 3, 255, 255, 0)), 0.5, "plain")
    return c.finish(3, ["the port's counters set to 0: ", "plain: rc 0 in", "plain: the disk: .*link 2.5 GT/s x1.*Receiver Error 255.", "plain: the Optane or its link is not as at the start: no other run"])
@case
def disk_silent(c):                             # the disk does not answer, the kernel says nothing yet
    c.conf["SILENT"] = 3; c.during(c.a.silent, 0.5, "plain")
    return c.finish(3, ["STOP .*the Optane has not answered for [4-9] s"])
@case
def link_lost(c):                               # the disk goes while a run reads: the state of the link is in the log
    c.during(lambda: (c.a.link(1, 128, 1, 0x41, False, (0, 15, 255, 3, 255, 255, 0)), c.a.klines("[  900.000000] nvme nvme0: controller is down; will reset: CSTS=0xffffffff, PCI_STATUS=0x10\n")), 0.5, "plain")
    return c.finish(3, ["at the start: .*link 8 GT/s x1, MaxPayload 256/256; .*; the disk", "STOP .*controller is down", "at the end: the disk: NOT on the bus, driver's state dead; .*RxErr BadTLP, errors on lane mask 0x1; .*SYNC Header Error 15., Receiver Error 255."])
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
def whole_talk(c):                              # a talk on its own answers, longer than the reference's; the next run has to be as the first
    c.ref = [dict(c.ref[0], answer=c.ref[0]["answer"][:3], n=5), dict(name="on", prompt=[1286], answer=[], n=4, goes_on=True, same="on.json")]; c.start()
    return c.finish(0, ["plain: ask: p6: 5 tokens, all 3 tokens as they have to be, logits as they have to be", "plain: ask: on: 4 tokens, kept in on.json; prompt 12 tokens [(][1-9][0-9]* known[)]",
                        "one: ask: on: 4 tokens, as on.json; prompt 12 tokens", "one: ask: .* 2 of 2 as they", "every answer is that of"])
@case
def other_talk(c):
    c.ref += [dict(name="on", prompt=[1286], answer=[], n=4, goes_on=True, same="on.json"), dict(name="off", prompt=[1286, 5], answer=[], n=4, same="on.json")]; c.what["RUNS"] = "(plain)"; c.start()
    return c.finish(1, ["on: 4 tokens, kept in on.json", "off: 4 tokens, NOT AS on.json: [0-4] tokens alike of 4, other logits", "plain: ask: .* 3 of 4 as they", "not as they have to be: plain"])
@case
def in_memory(c):                               # no store of experts: the whole small model in memory, one run on CPUs of its own
    a, b = (int(x) for x in c.conf["A76"].split("-"))
    c.what.update(DENSE=MODEL, XS0="", XS1="", SIZES=f'"{os.path.getsize(MODEL)} {MODEL}"', run_one="()", cpus_one=f"{a}-{b - 1}"); c.start()
    bad = c.finish(0, ["plain: ask: p6: all 3 tokens as they have to be, logits as they have to be", "one: ask: .* 2 of 2 as they", "every answer is that of"])
    return bad + (["experts were read from a file"] if "experts: read" in c.text() else [])
@case
def other_engine(c):                            # one run with another build
    shutil.copy(c.pkg + "/asm-llm-xs", c.pkg + "/asm-llm-old"); open(c.pkg + "/asm-llm-old", "a").write("# older\n")
    c.names = NAMES + ["asm-llm-old"]; c.what["engine_one"] = "./asm-llm-old"; seen = []
    def look():
        for _ in range(200):
            for d in os.listdir("/proc"):
                try: a = open(f"/proc/{d}/cmdline", "rb").read().split(b"\0")
                except (OSError, ValueError): continue
                if b"./asm-llm-old" in a and any(c.pkg.encode() in x for x in a): seen.append(d); return
            time.sleep(0.2)
    c.during(look, 1, "one")
    return c.finish(0, ["md5 of .* asm-llm-old .*as in", "one: ask: .* 2 of 2 as they", "every answer is that of"]) + ([] if seen else ["the other build was not run"])
@case
def other_engine_unlisted(c): shutil.copy(c.pkg + "/asm-llm-xs", c.pkg + "/asm-llm-old"); c.what["engine_one"] = "./asm-llm-old"; c.start(); return c.finish(2, ["md5 of asm-llm-old: [0-9a-f]+, md5sums.txt has none"])
@case
def room(c):                                    # enough is free after each load, and one run may take more than the other
    c.what.update(ROOM=12000, WAIT=1, mem_one=1900); c.start()
    return c.finish(0, ["plain: PID [0-9]+, memory.max 2097152000", "one: PID [0-9]+, memory.max 1992294400", "ask: 12000 MiB of memory are free 1 s later, 12000 have to be", "one: ask: .* 2 of 2 as they", "every answer is that of"])
@case
def no_room_at_all(c):                          # not even started: it may take more than there is
    c.what.update(ROOM=12000, WAIT=1, mem_plain=10465); c.start()
    return c.finish(10, ["plain: TOO LITTLE MEMORY for it: 12000 MiB, it may take 10465 and 1536 have to stay", "one: ask: .* 2 of 2 as they", "every answer is that of", "too little memory for: plain\n"])
@case
def no_room(c):                                 # a run with too little is asked nothing, and the next one is started all the same
    c.what.update(ROOM=12001, WAIT=1); c.start()
    bad = c.finish(10, ["plain: TOO LITTLE MEMORY", "== one", "one: TOO LITTLE MEMORY", "the engine ended with rc 0", "too little memory for: plain one"])
    return bad + (["something was asked"] if "ask: p6" in c.text() else [])
@case
def logits_kept(c):                             # one run's logits, for the next questions and the next run
    p6, more = dict(c.ref[0], from0=True, cpu=True), dict(name="more", prompt=c.ref[0]["prompt"] + [1286], answer=[0], strict=False, from0=True)
    c.ref = [dict(p6, keep="p6.f32"), {"as": "p6.f32", "near": ["p6.f32", 0], **p6}, dict(more, near=["p6.f32", 50])]
    json.dump([{"as": "p6.f32", **p6}], open(c.pkg + "/ask-one.json", "w")); c.names = NAMES + ["ask-one.json"]; c.what["ask_one"] = "ask-one.json"; c.start()
    return c.finish(0, ["plain: ask: p6: .*, the logits of p6.f32, KL 0 from p6.f32, the same token first", "plain: ask: more: .*, KL [0-9.e+-]+ from p6.f32", "one: ask: p6: .*, the logits of p6.f32", "every answer is that of"])
@case
def logits_other(c):
    p6, more = dict(c.ref[0], from0=True, keep="p6.f32"), dict(name="more", prompt=c.ref[0]["prompt"] + [1286], answer=[0], strict=False, from0=True)
    c.ref = [p6, {"as": "p6.f32", **more}, dict(more, near=["p6.f32", 1e-9])]; c.what["RUNS"] = "(plain)"; c.start()
    return c.finish(1, ["more: .*NOT THE LOGITS OF p6.f32", "more: .*TOO FAR: KL [0-9.e+-]+ from p6.f32", "plain: ask: .* 1 of 3 as they", "not as they have to be: plain"])
@case
def no_logits(c):                               # one run by its tokens alone, as every day: that engine is not asked for logits
    said = c.d + "/args.txt"; open(c.pkg + "/asm-llm-xs", "w").write(f'#!/bin/bash\necho "$*" >> {said}\nexec {QEMU} -cpu max {ENGINE} "$@"\n')
    c.ref = [dict(c.ref[0], same="p6.json"), dict(c.ref[1], same="again.json")]; c.what["nologits_one"] = 1; c.start()
    bad = c.finish(0, ["plain: ask: p6: all 3 tokens as they have to be, logits as they have to be, kept in p6.json", "one: ask: p6: all 3 tokens as they have to be, as p6.json; prompt", "one: ask: .* 2 of 2 as they", "every answer is that of"])
    had = ["--dump-logits" in l for l in open(said)]
    return bad + ([] if had == [True, False] else [f"asked for logits: {had}"])
@case
def fresh(c):                                   # one run as the disk is, one with it awake; the table is new to both; other questions for one
    disk = os.environ.get("PLE_ON_DISK")        # (a tmpfs keeps its pages)
    if disk: c.what["SIZES"] = c.what["SIZES"].replace(PLE, disk); c.what["PLE"] = disk
    c.what.update(AWAKE_FROM="one", FRESH='"plain one"', ask_one="ask-one.json"); c.names = NAMES + ["ask-one.json"]
    json.dump([dict(c.ref[1], name="other")], open(c.pkg + "/ask-one.json", "w")); c.start()
    bad = c.finish(0, ["plain: ask: again: all 2 tokens as", "plain: rc 0 .*the controller slept [0-9]+ ms", "one: ask: other: all 2 tokens as", "one: ask: .* 1 of 1 as they", "every answer is that of"]
                   + (["MB of it were in memory, 0.0 MB are now"] if disk else []))
    t = c.text()
    if not t.find("== plain") < t.find("does not sleep from here on") < t.find("== one"): bad.append("awake at another time")
    if t.count("MB of it were in memory") != 2: bad.append("the table was not left behind twice")
    return bad
@case
def talk(c, port=0):                            # a page and the model behind it, for 25 s
    port += 8300 + os.getpid() % 500
    for f in ("chat.py", "chat.html", "../scripts/serve.py"): shutil.copy(os.path.join(HERE, f), c.pkg)
    c.names = ["xsfwin.sh", "guard.sh", "optane.py", "chat.py", "chat.html", "serve.py", "window.conf", "asm-llm-xs"]
    c.what.update(TALK=port, TALK_FOR=25, RUNS="(plain)"); c.conf.pop("ANSWERS"); got = []
    def say():
        url = f"http://127.0.0.1:{port}"
        for _ in range(60):
            try: got.append(urllib.request.urlopen(url + "/", timeout=2).read()); break
            except OSError: time.sleep(0.5)
        r = urllib.request.Request(url + "/v1/chat/completions", json.dumps(dict(messages=[dict(role="user", content="secret words")], max_tokens=3)).encode(), {"Content-Type": "application/json"})
        got.append(json.load(urllib.request.urlopen(r, timeout=40))["usage"]["completion_tokens"])
    c.during(say, 1, "plain")
    bad = c.finish(0, ["plain: PID", "the time to talk is over: 1 answers"])
    return bad + ([] if len(got) == 2 and b"<title>" in got[0] and got[1] == 3 else [f"not answered: {got[1:]}"]) + (["its words are in the log"] if "secret" in c.text() else [])
@case
def talk_uutils(c):                             # the Repka's timeout has another code for the time that is over
    c.a.exe("timeout", '/usr/bin/timeout "$@"; r=$?; [ $r = 124 ] && r=125; exit $r'); return talk(c, 500)
@case
def talk_fails(c):                              # the engine does not start: that is not the end of the time
    for f in ("chat.py", "chat.html", "../scripts/serve.py"): shutil.copy(os.path.join(HERE, f), c.pkg)
    c.names = ["xsfwin.sh", "guard.sh", "optane.py", "chat.py", "chat.html", "serve.py", "window.conf", "asm-llm-xs"]
    c.a.exe("timeout", '/usr/bin/timeout "$@"; exit 125'); c.what.update(TALK=9300 + os.getpid() % 500, TALK_FOR=25, RUNS="(plain)", run_plain="(--xs-keep 5000)"); c.conf.pop("ANSWERS"); c.start()
    return c.finish(1, ["not as they have to be: plain"])
@case
def bad_option(c): c.what["run_one"] = "(--xs-keep 5000)"; c.start(); return c.finish(1, ["one: ask: the engine has ended, rc 1|the engine has ended, rc 1", "not as they have to be: one"])
@case
def mmc(c): c.during(lambda: c.a.klines(MMC), 3, "plain"); return c.finish(3, ["STOP in plain: the kernel's log: .*CQE recovery"])
def npu(c, on=1, more=""):                      # the engine writes down how it has ended: a signal to its shell leaves nothing
    if on: c.what["NPU"] = 1
    with open(c.pkg + "/asm-llm-xs", "w") as f: f.write(f'#!/bin/bash\n{QEMU} -cpu max {ENGINE} "$@"\nrc=$?{more}\necho "rc $rc" > {c.d}/engine.rc\n')
def by_itself(c, bad, yes=True):
    rc = open(c.d + "/engine.rc").read().strip() if os.path.exists(c.d + "/engine.rc") else "by a signal"
    return bad + ([] if (rc in ("rc 0", "rc 1", "rc 141")) == yes else [f"the engine has ended: {rc}"])
RKNPU = "[  200.000000] RKNPU: job: 0000000012345678, wait_count: 1, timeout\n"
@case
def npu_ok(c):                                  # what its driver says when all is well
    npu(c); c.what["RUNS"] = "(plain)"; c.during(lambda: c.a.klines("[  200.000000] RKNPU: switch iommu domain from 1 to 0\n"), 1, "plain")
    return by_itself(c, c.finish(0, ["kernel: .*switch iommu domain", "every answer is that of"]))
@case
def npu_line(c): npu(c); c.during(lambda: c.a.klines(RKNPU), 3, "plain"); return by_itself(c, c.finish(3, ["STOP in plain: the kernel's log: .*RKNPU", "the engine has ended by itself after [0-9]+ s"]))
@case
def npu_memory(c): npu(c); c.during(lambda: c.a.mem(1500), 6, "plain"); return by_itself(c, c.finish(5, ["STOP in plain: MemAvailable 1500 MiB", "the engine has ended by itself after [0-9]+ s"]))
@case
def npu_term(c): npu(c); c.during(lambda: c.p.send_signal(signal.SIGTERM), 3, "plain"); return by_itself(c, c.finish(143, ["stopped by TERM", "the engine has ended by itself after [0-9]+ s"]))
@case
def npu_stuck(c):                               # nobody ends the engine: it still runs when the window is over
    npu(c, 1, "; sleep 30"); c.what["GENTLE"] = 9; c.during(lambda: c.a.klines(RKNPU), 2, "plain")
    bad = c.finish(9, ["THE ENGINE STILL RUNS after 9 s and is left alone, .*: PID [0-9]+", "window over in .* exit code 9"])
    alone = [b for b in bad if b.startswith("still running")]
    for _ in range(80):
        if os.path.exists(c.d + "/engine.rc"): break
        time.sleep(0.5)
    return by_itself(c, [b for b in bad if b not in alone] + ([] if alone else ["the engine was gone"]))
@case
def npu_little(c):                              # the run before has left too little for the next one
    c.what.update(NPU=1, free_plain=99999, free_one=12001); c.start(); return c.finish(10, ["plain left 12000 MiB at least, one is run if that is 12001 or more", "one is not run"])
@case
def npu_enough(c): c.what.update(NPU=1, free_one=12000); c.start(); return c.finish(0, ["plain left 12000 MiB at least", "one: ask: .* 2 of 2 as they", "every answer is that of"])
@case
def npu_unused(c):                              # a window without the NPU: its driver's lines are only written down
    npu(c, 0); c.what["RUNS"] = "(plain)"; c.during(lambda: c.a.klines(RKNPU), 1, "plain"); return by_itself(c, c.finish(0, ["kernel: .*RKNPU", "every answer is that of"]))
@case
def emmc_fast(c):                               # the dense file comes back page by page
    def fast(n=[1000]):
        for _ in range(16): n[0] += 1000000; c.a.put("sys/class/block/mmcblk0/stat", f"1 0 {n[0]} 0 1 0 0 0 0 0 0\n"); time.sleep(0.5)
    c.what["LOAD_RATE"] = 100; c.during(fast, 1, "plain"); return c.finish(4, ["STOP in plain: the eMMC is read at [0-9]+ MB/s, it should be 150 at most"])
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
@case
def clock(c): c.what.update(MMC="mmc0", CLOCK=150000000); c.during(lambda: c.a.mmc(200000000, 11), 3, "plain"); return c.finish(8, ["mmc0: 150000000 Hz as it has to be", "STOP in plain: the clock of mmc0 is 200000000 Hz, not 150000000"])

# the same answers from the experts' copy on the disk that has errors now and then; it goes, whatever happens
def recovery(n, apart=20): return "".join(f"[{200 + i * apart:5d}.000000] mmc0: running CQE recovery\n" for i in range(n))
def copied(c):
    there = c.d + "/copy.xs0"
    shutil.copy(c.what["XS0"], there); c.files = [there]
    for r in c.ref: r.update(stop=True, mark=2)
    c.what.update(COPY=there, FIRST_WRONG=1, EMMC_MAX=0, WORN="mmcblk0", WORN_MMC="mmc0", WORN_MAX=16000, SPARE=15, SPARE_FAST=3, RUNS="(optane emmc again)", run_optane="()", run_emmc=f"(--xs {there})", run_again="()")
    c.what["SIZES"] = c.what["SIZES"][:-1] + f' {os.path.getsize(there)} {there}"'
GONE = "copy.xs0 is not needed any more: removed"
@case
def copy_ok(c):
    copied(c); c.conf["ANSWERS"] = 60
    def look():                                 # is it this file that the engine reads in the second run?
        fds = [os.readlink(f"/proc/{p}/fd/{f}") for p in family(c.p.pid) for f in (os.listdir(f"/proc/{p}/fd") if os.path.exists(f"/proc/{p}/fd") else []) if os.path.lexists(f"/proc/{p}/fd/{f}")]
        c.seen = any(f.startswith(c.what["COPY"]) for f in fds)
        c.a.klines(recovery(15)); c.a.mmc(200000000, 26); c.a.stat("mmcblk0", 900, 1000 + 20000000)
    c.during(look, 2, "emmc")
    return c.finish(0, ["optane: 0 MB read from mmcblk0", "15 of the 15 that this window may live with", "emmc: 10240 MB read from mmcblk0 in this window, 15 errors", "again: ask: .* 2 of 2 as they", "optane: ask: p6: .*, the first 2 at [0-9.]+ a second, the longest", "every answer is that of", GONE]) + ([] if c.seen else ["the engine has not opened the copy"])
@case
def copy_wrong(c): copied(c); c.ref[0]["answer"][1] += 1; c.start(); return c.finish(1, ["optane: ask: a wrong answer: nothing more is asked", "a wrong answer: nothing more is run", "not as they have to be: optane\n", GONE]) + (["another run"] if "== emmc" in c.text() else [])
@case
def copy_16(c): copied(c); c.during(lambda: c.a.klines(recovery(16)), 2, "optane"); return c.finish(3, ["STOP in optane: the disk has had 16 errors in this window, it may live with 15", GONE])
@case
def copy_4_at_once(c): copied(c); c.during(lambda: c.a.klines(recovery(4, 3)), 2, "optane"); return c.finish(3, ["STOP in optane: the disk has had more than 3 errors within 10 s", GONE])
@case
def copy_too_much(c): copied(c); c.during(lambda: c.a.stat("mmcblk0", 900, 1000 + 31300000), 2, "optane"); return c.finish(3, ["STOP in optane: 16025 MB read from mmcblk0, 16000 at most in this window", GONE])
@case
def copy_io_error(c): copied(c); c.during(lambda: c.a.klines(recovery(1) + "[  210.000000] I/O error, dev mmcblk0, sector 100 op 0x0:(READ)\n"), 2, "optane"); return c.finish(3, ["STOP in optane: the kernel's log: .*I/O error", GONE])
@case
def copy_clock(c):                              # the kernel has started the disk anew, at its own clock
    copied(c); c.what.update(MMC="mmc0", CLOCK=150000000)
    c.during(lambda: (c.a.klines(recovery(1)), c.a.mmc(150000000, 12), c.until("1 of the 15 that"), c.a.mmc(200000000, 12)), 2, "optane")
    return c.finish(8, ["mmc0: 150000000 Hz as it has to be", "1 of the 15 that this window may live with", "STOP in optane: the clock of mmc0 is 200000000 Hz, not 150000000", GONE])
@case
def copy_killed(c): copied(c); c.during(c.kill, 2, "optane"); return c.finish(-9, ["the script was killed; .*copy.xs0 is not needed any more: removed"])

# all experts in memory, and swap for those that have no room there
def swap(c):
    c.sw, c.swaps = c.d + "/xs0.old", c.a.d + "/proc/swaps"
    open(c.sw, "wb").write(b"x" * 8192)
    c.a.put("proc/swaps", "Filename Type Size Used Priority\n/swapfile file 1048572 11520 -2\n")
    c.a.exe("mkswap", 'printf SWAPSPACE2 > "$1"; echo made')
    c.a.exe("swapon", f'[ "$1 $2" = "-p 100" ] && echo "$3 file 8 4 100" >> {c.swaps}')
    c.a.exe("swapoff", f'grep -v "^$1 " {c.swaps} > {c.swaps}.new; mv {c.swaps}.new {c.swaps}')
    # (the systemd of this host may be older than MemoryZSwapMax: it only has to be asked for)
    os.rename(c.a.d + "/bin/systemd-run", c.a.d + "/bin/systemd-run.user")
    c.a.exe("systemd-run", f'a=(); while [ $# -gt 0 ]; do if [ "$1 $2" = "-p MemoryZSwapMax=0" ]; then echo asked > {c.d}/zswap; shift 2; '
        f'else a+=("$1"); shift; fi; done; exec {c.a.d}/bin/systemd-run.user "${{a[@]}}"')
    c.what.update(SWAP=c.sw, SWAP_MIB=300, XSMEM=600, KEEP=11)
OFF = ["xs0.old is swap from here on: 8 kB, priority 100", "xs0.old: 4 kB of it are in use", "xs0.old is no swap any more"]
def off(c): return [] if open(c.swaps).read().count("\n") == 2 and "xs0.old" not in open(c.swaps).read() else ["the swap is still on: " + open(c.swaps).read()]
@case
def swap_ok(c): swap(c); c.start(); return c.finish(0, OFF + ["plain: PID [0-9]+, memory.max 2097152000, memory.swap.max 314572800, memory.zswap.max (0|n/a)", "every answer is that of"]) + off(c) + ([] if os.path.exists(c.d + "/zswap") else ["zswap is not kept out"])
@case
def swap_term(c): swap(c); c.during(lambda: c.p.send_signal(signal.SIGTERM), 2, "plain"); return c.finish(143, OFF + ["stopped by TERM"]) + off(c)
@case
def swap_killed(c): swap(c); c.during(c.kill, 2, "plain"); time.sleep(1); return c.finish(-9, OFF) + off(c)
@case
def swap_refused(c): swap(c); c.a.exe("swapon", "echo 'swapon failed: Invalid argument' >&2; exit 1"); c.start(); return c.finish(1, ["swapon .*xs0.old: swapon failed: Invalid argument", "xs0.old is no swap any more"]) + off(c)
@case
def swap_stays(c): swap(c); c.a.exe("swapoff", "echo no >&2; exit 1"); c.start(); return c.finish(1, ["every answer is that of", "xs0.old IS STILL SWAP: swapoff "])

NET = ["root@model: SoC 50 C", "the files of root@model are there: .*m.dense [0-9]+, m.xs1 [0-9]+, m.table 11520258240", "the agent is not needed any more", "seen is gone, and the connection with it"]
@case
def net_ok(c):
    c.net(); c.start()
    return c.finish(0, NET + ["plain: ask: p6: all 3 tokens as they have to be, logits as they have to be", "one: ask: again: all 2 tokens as", "plain: from root@model: m.dense: [0-9]+ reads, 2[67][0-9].* MB", "one: from root@model: m.xs1: ",
                              "from root@model: m.table: [0-9]+ reads, .* half within", "every answer is that of"])
@case
def net_dies(c): c.net(rate=60); c.during(lambda: os.kill(c.pid("files"), signal.SIGKILL), 2, "plain"); return c.finish(8, NET + ["STOP (in|after) plain: the files of root@model: the connection has ended"])
@case
def net_watch_dies(c): c.net(rate=60); c.during(lambda: os.kill(c.pid("watch"), signal.SIGKILL), 2, "plain"); return c.finish(8, NET + ["STOP in plain: the connection to root@model has ended"])
@case
def net_hangs(c):                               # nothing comes any more: an error for the engine, not a wait without an end
    c.net(rate=60); c.conf["NETDISK_LIMIT"] = 3
    pid = []
    c.during(lambda: (pid.append(c.pid("files")), [os.kill(p, signal.SIGSTOP) for p in family(pid[0])]), 2, "plain")
    bad = c.finish(8, NET + ["STOP (in|after) plain: the files of root@model: no answer for 3 s"])
    for p in family(pid[0]):
        try: os.kill(p, signal.SIGKILL)
        except ProcessLookupError: pass
    return [b for b in bad if "still running" not in b]
@case
def net_mmc_there(c): c.net(rate=60); c.during(lambda: c.b.klines(MMC), 2, "plain"); return c.finish(3, NET + ["STOP in plain: root@model: the kernel's log: .*CQE recovery"])
@case
def net_mmc_here(c): c.net(rate=60); c.during(lambda: c.a.klines(MMC), 2, "plain"); return c.finish(3, NET + ["STOP in plain: the kernel's log: .*CQE recovery"])
@case
def net_term(c): c.net(rate=60); c.during(lambda: c.p.send_signal(signal.SIGTERM), 2, "plain"); return c.finish(143, NET + ["stopped by TERM"])
@case
def net_killed(c): c.net(rate=60); c.during(c.kill, 2, "plain"); time.sleep(3); return c.finish(-9, NET)
@case
def net_refused(c): c.net(); c.a.put("../b/refuse", ""); c.start(); return c.finish(8, ["root@model: Host key verification failed.: not started"])
@case
def net_denied(c):                              # as AppArmor does it for a place that is not in fusermount3's profile
    no = 'audit: type=1400 audit(1.1:2): apparmor="DENIED" operation="mount" info="failed mntpnt match" error=-13 profile="fusermount3" name="/seen/"'
    c.net(); c.a.exe("fusermount3", f"echo '[  200.000000] {no}' >> {c.a.d}/dmesg; echo 'fusermount3: mount failed: Permission denied' >&2; exit 1"); c.start()
    return c.finish(8, ["the files of root@model: BAD .*seen cannot be mounted: fusermount3: mount failed: Permission denied; the kernel: .*" + re.escape(no) + ": not started", "seen is gone"])
@case
def net_no_model(c): c.net(); c.what["NETARGS"] = c.what["NETARGS"].replace(MODEL, "/nowhere/m.asmbin"); c.start(); return c.finish(8, ["the files of root@model: BAD the connection has ended: not started"])
@case
def net_in_use(c): c.net(); os.makedirs(c.mnt); open(c.mnt + "/mine", "w").write("x"); c.start(); bad = c.finish(2, ["is not an empty directory: not started"]); return [b for b in bad if "still there" not in b] + ([] if os.path.exists(c.mnt + "/mine") else ["it was touched"])
@case
def net_wrong_byte(c):                          # a piece that is not the recipe's: the engine never sees it
    c.net(rate=60)
    r = bytearray(open(RECIPE + ".xsr", "rb").read())
    n, at = struct.unpack_from("<I", r, 64)[0], struct.unpack_from("<Q", r, 80)[0]
    i = [i for i in range(n) if r[at + 64 * i + 22] & 1][-1]                # the last piece of the dense file: another sum
    struct.pack_into("<I", r, at + 64 * i + 36, 12345)
    struct.pack_into("<I", r, 12, zlib.crc32(memoryview(r)[16:]))
    open(c.pkg + "/m.xsr", "wb").write(r)
    c.start(); return c.finish(8, NET + ["STOP (in|after) plain: the files of root@model: m.dense: wrong bytes in the [0-9]+ at"])

@case
def trial(c):
    c.trial("100 m.dense m.xs1 m.table"); c.start()
    return c.finish(0, NET + ["m.dense: 10[0-9] MB in", "m.xs1: 6[01] MB past the page cache in", "m.table: 16 pages at once 1[78][0-9] times, 12 times a second: half within", "netdisk.py used [0-9]+ ms of a CPU; [0-9]+ kB",
                              "read: from root@model: m.table: [0-9]+ reads", "everything came as it has to be"])
@case
def trial_dies(c): c.trial("100 m.dense m.xs1 m.table"); c.during(lambda: os.kill(c.pid("files"), signal.SIGKILL), 3, "read"); return c.finish(8, NET + ["STOP (in|after) read: the files of root@model: the connection has ended"])


def family(pid):                                # a process and those it has started
    out, all_ = [pid], [l.split() for l in subprocess.run(["ps", "-eo", "pid,ppid"], capture_output=True, text=True).stdout.splitlines()[1:]]
    for p in out: out += [int(a) for a, b in all_ if int(b) == p]
    return out

os.makedirs(WORK, exist_ok=True)
run_all(Full, CASES, ONLY, workers=int(os.environ.get("AT_ONCE", 5)))
