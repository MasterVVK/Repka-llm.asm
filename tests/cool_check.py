#!/usr/bin/env python3
"""cool_check.py [--runner "qemu-aarch64 -cpu max"] ENGINE MODEL [engine args...]: --cool without a board. A file stands for the
sensor (--cool-from). Runs of the same prompt, side by side:
plain   no --cool;
cold    --cool 80 at 50 C: no rest;
hot     --cool 80 at 82 C all the time: half as much rest as work (the last step has none after it);
stuck   --cool 80 at 120 C all the time: three times as much rest as work, and it ends;
busy    two tokens and a longer answer on a made-up board of 70 C, that goes towards 100 C while the engine works and towards 50 C while it rests (--tau: how fast): above 90 C;
board   the same with --cool 80: below 88 C (a step has to be short beside --tau: on a board a second or less beside a minute, in an emulator some seconds);
none    --cool 80 and no such file: refused at the start.
The tokens and logits have to be those of plain. In an emulator a step takes seconds, so that a rest is longer than the engine allows:
build it with --defsym COOL_MOST=60000000000. Exit: 0 all right."""
import argparse, os, re, shutil, subprocess, sys, tempfile, threading, time

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--runner", default=""); ap.add_argument("--tokens", default="1286,13555,8879,1642,6091,9648,1050,15004,8413,3617"); ap.add_argument("-n", default="16")
ap.add_argument("--tau", type=float, default=90.0, help="seconds in which the made-up board gets warm")
ap.add_argument("--threads", type=int, default=3)
ap.add_argument("engine"); ap.add_argument("model"); ap.add_argument("args", nargs=argparse.REMAINDER)
a = ap.parse_args(); T = tempfile.mkdtemp(prefix="cool."); TICK = os.sysconf("SC_CLK_TCK"); R, R0, CPUS = {}, [], sorted(os.sched_getaffinity(0)); wrong = 0


def tell(f, c):                 # (written over in place: never an empty file)
    with open(f, "r+" if os.path.exists(f) else "w") as h: h.write(f"{int(c * 1000):06d}\n")


def cpu(p): s = open(f"/proc/{p.pid}/stat").read().rsplit(")", 1)[1].split(); return (int(s[11]) + int(s[12])) / TICK


def board(p, f, seen):          # it gets warm while the engine works, whatever the emulator makes of it, and cools down while its threads sleep
    warm, was = 70.0, [(cpu(p), time.monotonic())]
    while p.poll() is None:
        time.sleep(0.1)
        try: c, now = cpu(p), time.monotonic()
        except (OSError, IndexError): break
        was.append((c, now)); dt = now - was[-2][1]
        while len(was) > 2 and was[1][1] < now - 0.5: was.pop(0)
        warm += ((100 if (c - was[0][0]) / (now - was[0][1]) > 0.3 else 50) - warm) * min(dt / a.tau, 1); tell(f, warm); seen.append(warm)


def run(name, start, n=None, made_up=False):
    tokens = ",".join(a.tokens.split(",")[:2]) if made_up else a.tokens
    mine = {CPUS[(len(R0) * a.threads + i) % len(CPUS)] for i in range(a.threads)}; R0.append(name)      # (the engine ties its threads to the first CPUs it has: each run gets its own)
    f, lg, seen = f"{T}/{name}.heat", f"{T}/{name}.lg", []; t = time.monotonic()
    if start: tell(f, start)
    p = subprocess.Popen(a.runner.split() + [a.engine, "-m", a.model, "--tokens", tokens, "-n", n or a.n, "--print-tokens", "-t", str(a.threads), "--dump-logits", lg, *a.args] + (["--cool", "80", "--cool-from", f] if name not in ("plain", "busy") else []),
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=lambda: os.sched_setaffinity(0, mine))
    if made_up: threading.Thread(target=board, args=(p, f, seen), daemon=True).start()
    err = p.communicate()[1].decode("utf-8", "replace"); m = re.search(r"cool   : ([\d.]+) s of rest, the hottest sensor ([\d.]+) C", err); g = re.search(r"^GEN_TOKENS:(.*)$", err, re.M)
    R[name] = dict(rc=p.returncode, err=err, tokens=g and g.group(1).split(","), logits=open(lg, "rb").read() if os.path.exists(lg) else None, seen=seen, rest=float(m.group(1)) if m else 0.0, top=float(m.group(2)) if m else None,
                   s=sum(float(x) for x in re.findall(r"(?:prefill|decode) *: *\d+ tok in ([\d.]+) ms", err)) / 1000, took=time.monotonic() - t)


def check(ok, line):
    global wrong
    wrong += not ok; print(("ok    " if ok else "WRONG ") + line, flush=True)


jobs = [threading.Thread(target=run, args=x) for x in (("plain", 50), ("cold", 50), ("hot", 82), ("stuck", 120, str(max(int(a.n) // 2, 1))), ("busy", 70, str(int(a.n) * 2), True), ("board", 70, str(int(a.n) * 2), True), ("none", None))]
for j in jobs: j.start()
for j in jobs: j.join()
for n in ("plain", "cold", "hot", "stuck", "busy", "board"):
    if R[n]["rc"] or not R[n]["tokens"] or not R[n]["logits"]: sys.exit(f"{n}: rc {R[n]['rc']}: {R[n]['err'][-400:]}")
for n, m in (("cold", "plain"), ("hot", "plain"), ("stuck", "plain"), ("board", "busy")): check(R[n]["tokens"] == R[m]["tokens"][:len(R[n]["tokens"])] and R[n]["logits"] == R[m]["logits"], f"{n}: tokens and logits as without --cool")
r = lambda n: R[n]["rest"] / (R[n]["s"] - R[n]["rest"]); say = lambda n: f"{n}: {R[n]['rest']:.2f} s of rest for {R[n]['s'] - R[n]['rest']:.2f} s of work, the hottest {R[n]['top']} C"
check(R["cold"]["rest"] == 0, f"cold: {R['cold']['rest']:.2f} s of rest (none)")
check(0.35 < r("hot") < 0.55 and R["hot"]["top"] == 82, say("hot") + " (about half)"); check(1.6 < r("stuck") < 3.1 and R["stuck"]["top"] == 120, say("stuck") + " (up to three times)")
b, y = R["board"], R["busy"]; check(max(b["seen"]) < 88 and b["rest"] > 0 and max(y["seen"]) > 90, f"board: at most {max(b['seen']):.1f} C with {b['rest']:.2f} s of rest in {b['s']:.1f} s; without --cool {max(y['seen']):.1f} C in {y['s']:.1f} s")
check(R["none"]["rc"] == 1 and "--cool: no sensor" in R["none"]["err"], "none: refused at the start")
shutil.rmtree(T); print(f"{wrong} wrong"); sys.exit(wrong > 0)
