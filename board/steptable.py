#!/usr/bin/env python3
"""steptable.py window.log...: of every kind of burst (disktest.py: b.CPUS.PERIOD.WAIT) the port's Receiver Errors a second, by the shortest part whose counter was not full.
A counter that is full says only "more than". Between two settings the same line is compared. Both repeats are shown, never their mean alone."""
import re, sys
PER = dict(zip("0123456789m", ("5", "11", "21", "43", "85", "171", "341", "683", "1365", "2731", "43-341"))); PER["m"] = "43-341"
WAIT = dict(s="sleep", y="awake", o="awake, every second CPU in turn", g="awake, 4-5 against 6-7", h="half, even", c="no pause", e="awake, every second CPU computes without a pause")
WAIT.update(x="no pause: L1 cache and memory in turn", z="the same, every second CPU opposite", k="the wait as in HOTWAIT", r="memory read and wait")
def waits(w): return WAIT[w] if w in WAIT else f"work for {600 / (6 + int(w[1:])):.0f} % of the wait" if w[0] == "l" else f"{2256 / 16 / int(w[1:]):.3g} MHz{', every second CPU opposite' if w[0] == 'u' else ''}" if w[0] in "tu" else f"awake, every second CPU {dict(b='begins and ends', r='begins', f='ends')[w[0]]} {int(w[1:]) / 24:g} us later"
for p in sys.argv[1:]:
    t = open(p, errors="replace").read(); runs = {}; speed = "-"
    for l in t.splitlines():
        if m := re.search(r"== speed\d+-(\d+) ", l): speed = m[1]
        m = re.search(r"\b([bq]\.[4-7]+\.[m\d]\.(?:[syoghcexzkr]|[brfltu]\d+)): ([\d.]+) s[,;].*?hottest (\d+) C, the disk (\S+)(?: C)?, CPUs 6-7 at (\S+) MHz (\S+) mV; new errors of the link: (.*)$", l)
        if not m: continue
        if l.lstrip().startswith("|") and re.search(r"^\s*\|", l) is None: continue
        n = lambda k: (int(x[1]), bool(x[2])) if (x := re.search(re.escape(k) + r" \+(\d+)( \(full\))?", m[7])) else (0, False)
        key = (speed, m[1]) if speed != "-" else ("-", m[1])
        parts = runs.setdefault(key, []); secs = float(m[2]); e, full = n("Receiver Error"); b, bf = n("BAD TLP")
        if not parts or secs >= parts[-1][-1][0] * 0.9 or not parts[-1][-1][2]: parts.append([])       # a new repeat: not shorter than the last, or the last was counted
        parts[-1].append((secs, e, full, b, bf, int(m[3]), m[5], m[6]))
    print(p)
    for (sp, k), reps in runs.items():
        kind, cpus, per, wait = k.split("."); out = []; hot = 0; mhz = set()
        for r in reps:
            secs, e, full, b, bf = r[-1][:5]; hot = max([hot] + [x[5] for x in r]); mhz |= {f"{x[6]}/{x[7]}" for x in r}
            out.append(f"{'>' if full else ''}{e / secs:.3g}/s ({e}{'+' if full else ''} in {secs:g} s; bad packets {'>' if bf else ''}{b / secs:.3g}/s)")
        print(f"  {'' if sp == '-' else sp + ' MHz '}{'disk idle, ' if kind == 'q' else ''}CPUs {cpus}, {PER[per]} us, {waits(wait)} [{k}]: {'; '.join(out)}; {hot} C; {' '.join(sorted(mhz))}")
