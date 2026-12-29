#!/usr/bin/env python3
"""disktest.py FILE PHASE...: reads FILE past the page cache as the engine reads its experts (random ones of 1,900,544
bytes, two reads each, four threads on the four A55), without the engine and without the NPU, and tells after each phase
what the PCIe port has counted. Nothing is written.

  idle:S        nothing for S seconds
  read:S        the disk alone, without a pause
  even:S        the disk without a pause and the four A76 at full load (./burn)
  mem:S         the disk left alone; the four A76 read memory as fast as it goes (./burn m)
  full:S        the disk left alone; the four A76 compute and read memory, as much as they can of both (./burn m s)
  both:S        the disk without a pause and the load of mem
  all:S         the disk without a pause and the load of full: no load of the engine on the CPU is heavier
  eight:S       the same, and the four A55 compute too, at the lowest priority, so that the reads do not wait for them
  rests:S:W:R   both for W s, then both stop for R s, again and again, as with the engine's --cool: the longer the hotter
                the board is above 80 C (W * (t - 80) / 4 s, 3 * W at most)
  beat:S:W:R    the disk for W s, then alone for R s, the A76 idle: the engine's reads in bursts, without its computing
  pulse:S       the disk without a pause; the four A76 work and sleep in turn, all at the same moment, thousands of times a
                second, as between two jobs of the engine (./wave p)
  copy:S        the disk without a pause; the four A76 write memory as fast as it goes (./wave w)
  core:S        the disk without a pause; the four A76 compute from their L1 caches, as much as a core can, and never wait for memory
                (./wave c)
  corepulse:S   the same, but the A76 work and sleep in turn, all at the same moment, as in pulse (./wave d)
  core57:S, corepulse57:S   the same two on the last three A76 only (CPUs 5-7)
  naps:S:W:R    the A76 without a pause; the disk for W s, then alone for R s
  b.CPUS.PERIOD.WAIT:S     the disk without a pause; the CPUS (such as 67) compute as in core and wait, in turn, all at the same moment (./wave b).
                PERIOD, how long each of the two lasts: 0 5 us, 1 11 us, 2 21, 3 43, 4 85, 5 171, 6 341, 7 683, 8 1365, 9 2731 us, m 3 to 6
                in turn. WAIT: s sleep in WFE; y awake, doing nothing; o awake, and every second one of the CPUS works while the others
                wait; g awake, CPUs 4 and 5 work while 6 and 7 wait; h all of them half of the work, evenly; c no wait at all;
                bN awake, and every second one of the CPUS begins and ends its work N ticks of 24 MHz after the others; rN only begins
                it later, fN only ends it later; x no wait: work in the L1 cache and memory read in turn; z the same, and every second
                one of the CPUS reads memory while the others work; k waits as the engine's threads do in the build HOTWAIT; lN works in
                the wait too, but N ticks of 24 MHz of nothing after each quarter of a microsecond; r memory read and wait; tN without the
                counter: N times 8 cycles of work and as many of nothing, 2256 / 16 / N MHz (./wave t); uN the same, and every second one of the
                CPUS opposite; e awake, and every second one of the CPUS computes without a pause
  q.CPUS.PERIOD.WAIT:S     the same with the disk left alone
                When a counter of the port is full after it, the same again for an eighth of the time, and once more: so that it is counted

CLEAR=1 in the environment: the port's counters are set to 0 before each phase (they are full at 255, some at 15).
NO_LINK=1: FILE lies on another disk and nothing is asked of the Optane, which need not be there.
GAP=S: S seconds of nothing between two phases, so that a power meter shows each of them by itself.
Each phase tells when it begins, and every line is on the disk before the work goes on: it outlives a loss of the power.
A read that takes longer than 1 s is told at once, with the moment in the phase; no read for 5 s: exit code 1.
Above HOT C (82) the A76 stop until it is 3 C less, and that time is told."""
import itertools, mmap, os, random, signal, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import optane

SYS = os.environ.get("SYS", "/sys")
A55, A76 = [int(c) for c in os.environ.get("A55", "0,1,2,3").split(",")], [int(c) for c in os.environ.get("A76", "4,5,6,7").split(",")]
PARTS, EXPERT = ((0, 1179648), (1179648, 720896)), 1900544
HOT = float(os.environ.get("HOT", 82))
STOP_AT, WORST = int(os.environ.get("STOP_AT") or 0), 0     # so many new Receiver Errors of one port in a part with a rhythm (t, u): the parts after it are not run
DIRECT = 0 if os.environ.get("NO_DIRECT") else os.O_DIRECT
LINK = os.environ.get("NO_LINK") != "1"


def zones():
    r = []
    for z in sorted(os.listdir(SYS + "/class/thermal")):
        if z.startswith("thermal_zone"): r.append(f"{SYS}/class/thermal/{z}/temp")
    return r


ZONES = zones()


def hottest():
    t = 0
    for z in ZONES:
        try:
            with open(z) as f: t = max(t, int(f.read()) / 1000)
        except (OSError, ValueError): pass
    return t


def disk_temp():
    """the guard's last reading of it (guard.sh: disk_temp), so that no command of this program can hang"""
    try:
        a, t = open(os.path.join(os.environ.get("OUT", "."), "disk.now")).read().split()
        return f"{t} C" if time.time() - int(a) <= 12 else "-"
    except (OSError, ValueError): return "-"


class Readers:
    def __init__(self, path):
        self.fd = os.open(path, os.O_RDONLY | DIRECT)
        n = os.fstat(self.fd).st_size // EXPERT
        order = list(range(n)); random.Random(20261224).shuffle(order)
        self.jobs = ((order[k // 2 % n], k % 2) for k in itertools.count())   # (one thread at a time: self.lock)
        self.lock, self.go = threading.Lock(), threading.Condition()
        self.on, self.over, self.failed = False, False, None
        self.bytes, self.busy, self.last, self.slow, self.first, self.since = 0, 0, time.monotonic(), 0.0, [], 0.0
        self.begun = [0.0] * len(A55)
        self.threads = [threading.Thread(target=self.run, args=(i, c), daemon=True) for i, c in enumerate(A55)]
        for t in self.threads: t.start()

    def run(self, me, cpu):
        os.sched_setaffinity(0, {cpu})
        buf = mmap.mmap(-1, 2 << 20); view = memoryview(buf)
        fresh = -1.0
        while True:
            with self.go:
                while not self.on and not self.over: self.go.wait()
                if self.over: return
                since = self.since
            with self.lock: e, p = next(self.jobs)
            off, n = PARTS[p]
            t = time.monotonic(); self.begun[me] = t
            try: got = os.preadv(self.fd, [view[:n]], e * EXPERT + off)
            except OSError as x:
                self.failed = f"a read failed after {time.monotonic() - t:.3f} s: {x.strerror}"; return
            d = time.monotonic(); self.begun[me] = 0.0
            if got != n: self.failed = f"a read gave {got} bytes, not {n}"; return
            with self.lock:
                self.bytes += n; self.last = d; self.slow = max(self.slow, d - t)
                if since != fresh: self.first.append(d - t); fresh = since       # this thread's first read after a pause

    def start(self):
        with self.go: self.on, self.since = True, time.monotonic(); self.go.notify_all()

    def stop(self):
        """no new reads; waits for those on their way -> False when they do not end"""
        self.on = False
        end = time.monotonic() + 5
        while any(self.begun):
            if self.failed or time.monotonic() > end: return False
            time.sleep(0.0005)
        return True


class Load:
    """./burn on each A76; stopped and let go by signals"""
    def __init__(self):
        self.p, self.on = [], False

    def waves(self, cpus, period, wait):
        """./wave b (or c) on each of the CPUS; the first of them wakes the others"""
        for k, c in enumerate(cpus):
            late = {"o": k % 2, "z": k % 2, "g": c in A76[2:]}.get(wait, 0)
            if wait[1:].isdigit() and wait[0] != "l" and k % 2: late = wait                            # (b48: 2 us)
            if wait[0] in "tu" and wait[1:].isdigit(): a = ["t", wait[1:], str(k % 2 if wait[0] == "u" else 0)]
            else: a = ["c"] if wait == "c" or wait == "e" and k % 2 else ["b", period, wait if wait[0] in "shxkrl" else "x" if wait == "z" else "y", str(late if isinstance(late, str) else int(late))] + ["wakes"] * (k == 0)
            self.p.append(subprocess.Popen(os.environ.get("WAVE", HERE + "/wave").split() + a, preexec_fn=lambda c=c: os.sched_setaffinity(0, {c})))
        self.on = True

    def begin(self, args, small=(), n=4):
        def place(c): os.sched_setaffinity(0, {c}); os.nice(19 if c in small else 0)
        program = (os.environ.get("WAVE", HERE + "/wave") if args[:1] in (["p"], ["w"], ["c"], ["d"]) else os.environ.get("BURN", HERE + "/burn")).split()
        for c in A76[-n:] + list(small):                                         # the first of them wakes the others (wave p, wave d)
            self.p.append(subprocess.Popen(program + args + ["wakes"] * (args[:1] in (["p"], ["d"]) and c == A76[-n]), preexec_fn=lambda c=c: place(c)))
        self.on = True

    def turn(self, on):
        if on != self.on and self.p:
            for p in self.p: p.send_signal(signal.SIGCONT if on else signal.SIGSTOP)
            self.on = on

    def end(self):
        for p in self.p: p.kill()
        for p in self.p: p.wait()
        self.p, self.on = [], False


def say(*a):
    print(time.strftime("%H:%M:%S", time.gmtime()), *a, flush=True)
    try: os.fsync(1)
    except OSError: pass                                                         # (a pipe, a terminal)


def clear():
    """the port's event counters to 0, by the driver's own word for it"""
    optane.clear()


def supply():
    """the speed and the voltage of the last two A76 now; both from the kernel's own notes"""
    def rd(p):
        try:
            with open(p) as f: return f.read().strip()
        except OSError: return ""
    mv = [rd(d + "/microvolts") for d in optane.glob.glob(SYS + "/class/regulator/regulator*") if rd(d + "/name") == "vdd_cpu_big1_s0"]
    mhz = rd(SYS + "/devices/system/cpu/cpufreq/policy6/scaling_cur_freq")
    return (str(int(mhz) // 1000) if mhz.isdigit() else "-") + " MHz " + (f"{int(mv[0]) / 1000:g}" if mv and mv[0].isdigit() else "-") + " mV"


def phase(R, text):
    kind, *v = text.split(":"); v = [float(x) for x in v]
    wave = kind.split(".") if kind[:2] in ("b.", "q.") else None
    secs, work, rest = v[0], v[1] if len(v) > 1 else 0.0, v[2] if len(v) > 2 else 0.0
    L = Load()
    if LINK and not optane.answers(): say(f"{kind}: the disk does not answer: not begun"); return False
    if LINK and os.environ.get("CLEAR") == "1": clear()
    before = optane.counters() if LINK else {}                                      # (read again at the end only, when the disk still answers: optane.py)
    R.bytes, R.slow, R.first = 0, 0.0, []
    load = dict(even=[], rests=[], naps=[], mem=["m"], both=["m"], full=["m", "s"], all=["m", "s"], eight=["m", "s"],
                pulse=["p"], copy=["w"], core=["c"], corepulse=["d"], core57=["c"], corepulse57=["d"]).get(kind)
    if wave: load = ["wave"]
    say(f"{kind}: begins, {secs:.3g} s")
    if wave:
        cpus = [A76[int(c) - 4] for c in wave[1]]
        L.waves(cpus, "m", "c"); time.sleep(0.3); L.end()                         # steady work, so that the cores have their full speed when it begins
        if wave[3][0] in "tu":                                                    # how fast it is on this board, at this clock
            b = subprocess.run(os.environ.get("WAVE", HERE + "/wave").split() + ["t", wave[3][1:], "0", "time"], stdout=subprocess.PIPE, timeout=9, preexec_fn=lambda: os.sched_setaffinity(0, {cpus[0]})).stdout
            say(f"{kind}: {4096 * 24 / max(1, int.from_bytes(b, 'little')):.3f} MHz")
        L.waves(cpus, wave[2], wave[3])
    elif load is not None: L.begin(load, A55 if kind == "eight" else (), 3 if kind.endswith("57") else 4)
    t0 = now = time.monotonic(); held = 0.0; hot = False; pauses = 0; paused = 0.0; most = 0.0; told = False; seen = 0.0
    turn = t0                                                                    # when the current stretch of work began
    reads = kind not in ("idle", "mem", "full") and kind[:2] != "q."
    power = ""
    if reads: R.last = t0; R.start()
    try:
        while True:
            time.sleep(0.02); last, now = now, time.monotonic()
            if now - seen > 0.25: seen, t = now, hottest(); most = max(most, t); power = supply() if wave else ""
            if R.failed: say(f"{kind}: {now - t0:.2f} s into it, {now - turn:.3f} s after the last pause: {R.failed}"); return False
            if now - t0 >= secs: break
            if load is not None and kind != "rests":                          # the board's own limit comes first
                if not hot and t >= HOT: hot = True; L.turn(False)
                elif hot and t <= HOT - 3: hot = False; L.turn(True)
                if hot: held += now - last
            if not reads: continue
            b = min((x for x in R.begun if x), default=now)
            if now - b > 1 and not told: told = True; say(f"{kind}: NO ANSWER from the disk for {now - b:.1f} s: the read began {b - t0:.3f} s into the phase, {b - turn:.3f} s after the last pause")
            if now - b > 5: return False
            if work and now - turn >= work:
                pause = rest
                if kind == "rests": pause = max(rest, (now - turn) * min(max(t - 80, 0), 12) / 4)
                if not R.stop():
                    b = min((x for x in R.begun if x), default=now)
                    say(f"{kind}: {time.monotonic() - t0:.2f} s into it the last reads before a pause do not end{': ' + R.failed if R.failed else ''}; the oldest began {b - t0:.3f} s into the phase, {b - turn:.3f} s after the last pause")
                    return False
                if kind == "rests": L.turn(False)
                a = time.monotonic(); time.sleep(pause); paused += time.monotonic() - a; pauses += 1
                if kind == "rests": L.turn(True)
                turn = time.monotonic(); R.start(); told = False
                now = turn
        if reads and not R.stop(): say(f"{kind}: the last reads do not end{': ' + R.failed if R.failed else ''}"); return False
    finally:
        R.on = False
        L.end()
    took = time.monotonic() - t0
    s = f"{kind}: {took:.{2 if wave else 1}f} s"
    if reads: s += f", {R.bytes / 1e9:.1f} GB, {R.bytes / 1e6 / (took - paused):.0f} MB/s; the longest read {1000 * R.slow:.1f} ms"
    if pauses:
        f = sorted(R.first)
        s += f"; {pauses} pauses, {paused:.1f} s; the first reads after them {1000 * f[0]:.1f} to {1000 * f[-1]:.1f} ms, the middle one {1000 * f[len(f) // 2]:.1f}"
    if held: s += f"; the A76 were stopped {held:.1f} s for the heat"
    s += f"; hottest {most:.0f} C"
    if LINK and not optane.answers(): say(s + "; the disk does not answer any more"); return False
    after = optane.counters() if LINK else {}
    if LINK: s += f", the disk {disk_temp()}{', CPUs 6-7 at ' + power if wave else ''}; new errors of the link: {optane.grown(before, after)}"
    say(s)
    global WORST
    WORST = max([n - before.get(k, 0) for k, n in after.items() if k.endswith("Receiver Error")] or [0])
    return "full" if any(n >= optane.full(k) for k, n in after.items() if k.endswith("Receiver Error")) else True


def main():
    if len(sys.argv) < 3: sys.exit(__doc__)
    if hasattr(os, "sched_setaffinity") and A55: os.sched_setaffinity(0, set(A55))
    R = Readers(sys.argv[1])
    ok = True
    for k, p in enumerate(sys.argv[2:]):
        if k: time.sleep(float(os.environ.get("GAP", 0)))
        ok = phase(R, p)
        for less in (8, 64):                                                     # too many to be counted: a shorter time
            if ok != "full" or p[:2] not in ("b.", "q."): break
            time.sleep(float(os.environ.get("GAP", 0)))
            name, secs = p.split(":"); ok = phase(R, f"{name}:{float(secs) / less}")
        if not ok: break
        if STOP_AT and p.split(":")[0].rsplit(".", 1)[-1][0] in "tu" and WORST >= STOP_AT:
            say(f"{p.split(':')[0]}: {WORST} new Receiver Errors of one port, {STOP_AT} are enough to tell: nothing more is run"); break
    text, right = optane.line() if LINK else ("nothing was asked of the Optane", True)
    say(text)
    with R.go: R.over = True; R.go.notify_all()
    if not ok:
        sys.stdout.flush(); os._exit(1)                                          # (a thread may hang in the kernel)
    sys.exit(0 if right else 1)


if __name__ == "__main__":
    main()
