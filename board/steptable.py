#!/usr/bin/env python3
"""steptable.py window.log...: of every kind of burst (disktest.py: b.CPUS.PERIOD.WAIT) the port's Receiver Errors a second, by the shortest part whose counter was not full.
A counter that is full says only "more than". Between two settings the same line is compared. Both repeats are shown, never their mean alone.
A log of a board with several disks (optane.py with OPTANE_DEVS: "fe160000 Receiver Error +3") gives a table for every port that has counted anything, and names the others."""
import re, sys
PER = dict(zip("0123456789m", ("5", "11", "21", "43", "85", "171", "341", "683", "1365", "2731", "43-341"))); PER["m"] = "43-341"
WAIT = dict(s="sleep", y="awake", o="awake, every second CPU in turn", g="awake, 4-5 against 6-7", h="half, even", c="no pause", e="awake, every second CPU computes without a pause")
WAIT.update(x="no pause: L1 cache and memory in turn", z="the same, every second CPU opposite", k="the wait as in HOTWAIT", r="memory read and wait")
def waits(w): return WAIT[w] if w in WAIT else f"work for {600 / (6 + int(w[1:])):.0f} % of the wait" if w[0] == "l" else f"{2256 / 16 / int(w[1:]):.3g} MHz{', every second CPU opposite' if w[0] == 'u' else ''}" if w[0] in "tu" else f"awake, every second CPU {dict(b='begins and ends', r='begins', f='ends')[w[0]]} {int(w[1:]) / 24:g} us later"
for p in sys.argv[1:]:
    t = open(p, errors="replace").read(); runs = {}; speed = "-"; had = set()
    on = dict((b, a) for a, b in re.findall(r"\b(nvme\d+) on (fe\d{6})\.pcie", t)); ports = sorted(set(re.findall(r"\b(fe\d{6}) [A-Za-z ]+ \+\d", t))) or [""]
    for l in t.splitlines():
        if m := re.search(r"== speed\d+-(\d+) ", l): speed = m[1]
        m = re.search(r"\b([bq]\.[4-7]+\.[m\d]\.(?:[syoghcexzkr]|[brfltu]\d+)): ([\d.]+) s[,;].*?hottest (\d+) C, the disk (\S+)(?: C)?, CPUs 6-7 at (\S+) MHz (\S+) mV; new errors of the link: (.*)$", l)
        if not m: continue
        at = re.search(r"(\d\d:\d\d:\d\d) " + re.escape(m[1]) + ":", l)
        if at and (at[1], m[1], m[2]) in had: continue                                               # the same line a second time: the step's file and the window's log in one
        if at: had.add((at[1], m[1], m[2]))
        for port in ports:
            n = lambda k: (int(x[1]), bool(x[2])) if (x := re.search(re.escape((port + " " if port else "") + k) + r" \+(\d+)( \(full\))?", m[7])) else (0, False)
            parts = runs.setdefault((port, speed, m[1]), []); secs = float(m[2]); e, full = n("Receiver Error"); b, bf = n("BAD TLP")
            if not parts or secs >= parts[-1][-1][0] * 0.9 or not parts[-1][-1][2]: parts.append([])       # a new repeat: not shorter than the last, or the last was counted
            parts[-1].append((secs, e, full, b, bf, int(m[3]), m[5], m[6]))
    print(p)
    if on: print("  " + "; ".join(f"{b} ({a}): {'see below' if b in ports else 'no error in any part'}" for b, a in sorted(on.items())))
    was = None
    for (port, sp, k), reps in sorted(runs.items(), key=lambda x: x[0][0]):
        if port != was and port: print(f"  -- {port} ({on.get(port, '?')})")
        was = port
        kind, cpus, per, wait = k.split("."); out = []; hot = 0; mhz = set()
        for r in reps:
            secs, e, full, b, bf = r[-1][:5]; hot = max([hot] + [x[5] for x in r]); mhz |= {f"{x[6]}/{x[7]}" for x in r}
            out.append(f"{'>' if full else ''}{e / secs:.3g}/s ({e}{'+' if full else ''} in {secs:g} s; bad packets {'>' if bf else ''}{b / secs:.3g}/s)")
        print(f"  {'' if sp == '-' else sp + ' MHz '}{'disk idle, ' if kind == 'q' else ''}CPUs {cpus}, {PER[per]} us, {waits(wait)} [{k}]: {'; '.join(out)}; {hot} C; {' '.join(sorted(mhz))}")
