#!/usr/bin/env python3
"""day.py day.json: the everyday start (qwen4.sh) goes through a day in some minutes; daywin.sh runs it under a window's guards.
 1. qwen4.sh start; a question whose answer is known;
 2. a long text whose visitor closes the page while it is read; another visitor's question waits for what is left of it;
 3. the same long text again, answered; with TALKS in qwen4.conf what had been read of it for the visitor who left is not read again;
 4. another service that Qwen4 must not run beside (the last one of RIVALS: a sleep, daywin.sh has made it) is started while a new text is read: systemd stops
    Qwen4 first, the engine ends by itself, and only then does the other one run; qwen4.sh start refuses beside it;
 5. qwen4.sh start again, the question again, and qwen4.sh stop while a text is read.
The engine is never sent a signal, and nothing kills it: with the NPU it may be in the middle of a job. TERM to this script: qwen4.sh stop,
and it waits for the engine's end as long as that takes. Exit: 0 all as it has to be, 1 something was not, 143 stopped by TERM.
day.json: {"ask": a question, "answer": how its answer has to begin (or null), "most": its tokens, "text": a long text, "left": s until its
visitor leaves, "told": tokens of the answer about it, "stop": s from its start to a stop, "end": s that an engine may take to end}"""
import json, os, re, signal, subprocess, sys, threading, time, urllib.request

D = json.load(open(sys.argv[1], encoding="utf-8"))
C = {}                                  # what qwen4.sh has in force
for l in subprocess.run(["bash", "-c", '. ./qwen4.conf; [ -z "$QWEN4_TEST" ] || . "$QWEN4_TEST"; echo "PORT=$TALK"; echo "HOST=${TALK_HOST:-127.0.0.1}"; echo "UNIT=${UNIT:-qwen4}"; echo "USER=${SYSTEMD[*]}"; echo "RIVALS=$RIVALS"; echo "TALKS=${TALKS:-1}"; echo "PROC=${PROC:-/proc}"'],
                        capture_output=True, text=True, check=True).stdout.splitlines(): C.update([l.split("=", 1)])
URL = "http://%s:%s" % (C["HOST"].replace("0.0.0.0", "127.0.0.1"), C["PORT"]); CTL = ["systemctl", *C["USER"].split()]
RIVAL = C["RIVALS"].split()[-1]
T0, wrong, ENGINE, BEGAN = time.monotonic(), [], 0, time.time()


def say(s): print(f"{time.monotonic() - T0:6.1f} {s}", flush=True)


def check(ok, s):
    if not ok: wrong.append(s)
    say(("ok     " if ok else "WRONG  ") + s); return ok


def sh(*a): p = subprocess.run(a, capture_output=True, text=True); return p.returncode, (p.stdout + p.stderr).strip()


def show(what, unit=None): return sh(*CTL, "show", "-p", what, "--value", unit or C["UNIT"])[1]


def alive(p):
    try: return p > 1 and open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError: return False


def free():
    return next(int(l.split()[1]) // 1024 for l in open(C["PROC"] + "/meminfo") if l.startswith("MemAvailable"))


def ended(t, s):                        # the engine is gone within s seconds; how long it took from t on
    while alive(ENGINE) and time.monotonic() - t < s: time.sleep(0.1)
    return not alive(ENGINE), time.monotonic() - t


def term(*_):
    say("stopped by TERM: Qwen4 is told to stop")
    subprocess.run([*CTL, "stop", "--no-block", C["UNIT"]])
    while alive(ENGINE): time.sleep(0.2)                         # (daywin.sh says so when that takes too long)
    subprocess.run([*CTL, "stop", RIVAL], stderr=subprocess.DEVNULL)
    say("the engine has ended by itself"); os._exit(143)


def start():
    global ENGINE
    t = time.monotonic()
    while True:                         # (it does not start on a hot board)
        rc, out = sh("bash", "qwen4.sh", "start"); say("qwen4.sh start: " + " | ".join(out.splitlines()))
        if rc == 0 or "горячая" not in out or time.monotonic() - t > 180: break
        time.sleep(10)
    main = show("MainPID"); p = sh("pgrep", "-P", main)[1].split() if main.isdigit() and main != "0" else []; ENGINE = int(p[0]) if p else 0
    if not check(rc == 0 and alive(ENGINE), f"start: rc {rc}, engine {ENGINE}, {time.monotonic() - t:.0f} s, {free()} MiB free"): sys.exit(1)


def post(text, n, leave=None):          # a visitor's question; leave: the page is closed after so many seconds
    t = time.monotonic(); r = urllib.request.Request(URL + "/v1/chat/completions", json.dumps(dict(messages=[dict(role="user", content=text)], max_tokens=n, temperature=0)).encode(), {"Content-Type": "application/json"})
    try: a = json.load(urllib.request.urlopen(r, timeout=leave or D.get("wait", 900)))
    except (OSError, ValueError) as e: return dict(error=f"{type(e).__name__}: {e}", s=time.monotonic() - t)
    return dict(a["timings"], s=time.monotonic() - t, text=a["choices"][0]["message"]["content"], end=a["choices"][0]["finish_reason"])


def told(name, a):
    if "error" in a: return check(False, f"{name}: {a['error']}")
    say(f"{name}: {a['prompt_n']} tokens read in {a['prompt_ms'] / 1000:.1f} s ({a['cache_n']} known), first word after {a['first_token_ms'] / 1000:.2f} s, {a['predicted_n']} tokens at "
        f"{a['predicted_per_second'] or 0:.1f} a second, waited {a['queued_ms'] / 1000:.1f} s for its turn, NPU {a['npu']}, {a['end']}"); return True


def ask(name):
    a = post(D["ask"], D["most"])
    if told(name, a) and D.get("answer"): check(a["text"].startswith(D["answer"]), f"{name}: {a['text'][:60]!r}")
    return a


def later(f, *a): r = []; t = threading.Thread(target=lambda: r.append(f(*a))); t.start(); return t, r


signal.signal(signal.SIGTERM, term)
before = free(); start(); first = ask("the question")

say(f"a text of {len(D['text'])} characters; its visitor leaves after {D['left']} s")
gone, left = later(post, D["text"], D["told"], D["left"]); time.sleep(D["left"] - 1 if D["left"] > 2 else D["left"] / 2)
other = post(D["ask"], D["most"]); gone.join()
check("error" in left[0], f"the visitor has left after {left[0]['s']:.1f} s"); told("another visitor's question", other)
check(alive(ENGINE) and other.get("text") == first.get("text"), "the engine goes on, the answer is the same")

a = post(D["text"], D["told"]); told("the text again", a); check(bool(a.get("text")), f"it is answered: {(a.get('text') or '')[:60]!r}")
known = a.get("cache_n", 0)             # (of a long text its first part of 2048 tokens at least, of a shorter one all: main.s, srv_same)
if int(C["TALKS"]) > 1: check(known > min(256, 0.9 * (known + a.get("prompt_n", 0))), f"{known} of its tokens were not read again, another question had come between")

say(f"{RIVAL} is started {D['stop']} s after another long text has been sent"); asking, _ = later(post, "И ещё. " + D["text"], D["told"])       # (nothing of it is known: the engine is in the middle of it then)
time.sleep(D["stop"]); t = time.monotonic(); rc, out = sh(*CTL, "start", "--no-block", RIVAL); check(rc == 0, f"asked for it: rc {rc} {out}")
both = False; time.sleep(1); rc, out = sh("bash", "qwen4.sh", "status")
if alive(ENGINE): check("выключается" in out, "meanwhile qwen4.sh status: " + out.splitlines()[0])
while alive(ENGINE) and time.monotonic() - t < D["end"]: both |= show("ActiveState", RIVAL) == "active" and alive(ENGINE); time.sleep(0.2)
ok, s = ended(t, D["end"]); check(ok, f"the engine has ended by itself {s:.1f} s later"); check(not both, "the other service has waited for that"); asking.join()
while show("ActiveState", RIVAL) != "active" and time.monotonic() - t < s + 20: time.sleep(0.2)
check(show("ActiveState", RIVAL) == "active", f"it runs {time.monotonic() - t:.1f} s after it was asked for"); check(show("ActiveState") != "active", "Qwen4 does not")
rc, out = sh("bash", "qwen4.sh", "start"); check(rc != 0, "qwen4.sh start beside it: " + out.splitlines()[-1]); sh(*CTL, "stop", RIVAL)
say(f"{free()} MiB are free, {before} before the start"); start(); again = ask("the question"); check(again.get("text") == first.get("text"), "the same answer as before")

say(f"qwen4.sh stop {D['stop']} s after the long text has been sent"); asking, _ = later(post, D["text"], D["told"])
time.sleep(D["stop"]); t = time.monotonic(); rc, out = sh("bash", "qwen4.sh", "stop"); ok, s = ended(t, D["end"]); asking.join()
check(rc == 0 and ok, f"qwen4.sh stop: rc {rc} after {s:.1f} s: {out}")
time.sleep(2); say(f"{free()} MiB are free, {before} before the start")
log = sh("journalctl", *C["USER"].split(), "-u", C["UNIT"], "--since", "@%d" % (BEGAN - 1), "--no-pager", "-o", "cat")[1].splitlines()
for l in log:
    if not re.search(r"POST |GET ", l) and re.search(r"npu |cool |experts:|load |left|gone|timed out|SIGKILL|[Ff]ail|Kill|Stopp|Error|error", l): print("     | " + l[:190])
check(not any(re.search(r"SIGKILL|timed out|remains running|Failed with|status=9", l) for l in log), "nothing was killed")
say(f"{len(wrong)} wrong"); sys.exit(1 if wrong else 0)
