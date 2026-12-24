#!/usr/bin/env python3
"""ask.py REF.json LOGITS CPUS ENGINE ARGS...: one `asm-llm --serve` process on these CPUs answers the prompts of REF.json one
after another; each answer's tokens and the logits after the prompt are compared with those written there.

REF.json: a list of {"name", "prompt": [ids], "answer": [ids]}, and may have "logits_md5", "n" (tokens to ask for, else as
many as the answer has; those past it have nothing to be compared with), "strict": false (a reference from another way of
computing: what differs is only told), "goes_on": true (the prompt follows all that was asked and answered so far: a talk),
"same": F (its tokens and the sum of its logits stay in the file F beside LOGITS; when an earlier run has left them there
they have to be those),
"from0": true (the prompt runs from position 0, as the reference's did, though an earlier one may begin alike) and
"stop": true (when its answer is wrong nothing more is asked) and
"mark": k (the speed over the first k tokens is told too, to be compared with a shorter answer),
"wait": s (so many seconds without a question before this one, as when a person reads and writes) and
"parts": [k, ...] (its first k tokens are read before it is asked, then those up to the next k: as while it is being typed),
"every": k and "rest": s (so are its new tokens, k at a time, with s seconds of rest after each part: a board that reads for
more than a minute without a rest gets too hot).
"cool": T (before it, and between its parts, up to 60 s more are waited until no sensor of the board shows more than T C).
For a prompt on the NPU, whose fp16 gives other logits than the CPU: "cpu": true (this one on the CPU in spite of --npu),
"keep": F (its logits stay in the file F beside LOGITS, for this run and the next ones), "as": F (its logits have to be
those of F, bit for bit) and "near": [F, d] (the KL divergence of its next token's distribution from F's is told, more
than d nats are wrong).
LOGITS: a file for --dump-logits, written anew by every prompt and removed at the end. For these the engine reads its whole
output layer, which it does not do in everyday work. With NOLOGITS=1 in the environment it is not asked for them: the tokens
alone are compared ("keep", "as" and "near" cannot be had then).
ROOM and WAIT in the environment: WAIT s after the engine is ready at least ROOM MiB of memory have to be free (MemAvailable of
the file MEMINFO), else nothing is asked.
Prints a line for every prompt and the text of its answer. Exit: 0 all as in REF.json, 1 something else came, 2 no engine,
3 too little room.
"""
import array, glob, hashlib, json, math, os, struct, subprocess, sys, time

if len(sys.argv) < 5: sys.exit(__doc__)
REF, LOGITS, CPUS, ENGINE = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3], sys.argv[4:]
READY, OLD, END, ERROR = 0xFFFFFFFC, 0xFFFFFFFD, 0xFFFFFFFF, 0xFFFFFFFE     # (OLD: of an engine without --talks: shorter frames)
AS_IDS, FROM0, ON_CPU = 1 << 16, 1 << 14, 1 << 12       # flags of a request: its text is token IDs, u32 each; from position 0
NOLOGITS = os.environ.get("NOLOGITS") == "1"
if NOLOGITS and any(k in r for r in REF for k in ("keep", "as", "near")): sys.exit("ask: NOLOGITS=1 does not go with keep, as, near")
HEAT = os.environ.get("HEAT") or "/sys/class/thermal/thermal_zone*/temp"
PART = 1 << 18                                          # the start of a question that is still being typed


def say(*a): print(*a, flush=True)


def rest(s, warm):              # s seconds without work, and up to 60 more until no sensor is warmer than warm, C (None: whatever they show)
    end = time.monotonic() + s + 60; time.sleep(s)
    while warm and time.monotonic() < end and max([int(open(f).read()) for f in glob.glob(HEAT)] or [0]) > warm * 1000: time.sleep(0.5)


def cpus(s): return {c for p in s.split(",") for a, _, b in [p.partition("-")] for c in range(int(a), int(b or a) + 1)}


def read(n):
    b = p.stdout.read(n)
    if len(b) != n: sys.exit(f"ask: the engine has ended, rc {p.wait()}")
    return b


def u32(n): return struct.unpack(f"<{n}I", read(4 * n))


def beside(f): return os.path.join(os.path.dirname(LOGITS), f)


def logp(f):
    v = array.array("f", open(f, "rb").read()); top = max(v)
    s = math.log(sum(math.exp(x - top) for x in v)) + top
    return [x - s for x in v]


def kl(p, q):                                   # -> of q from p, and whether both have the same most likely token
    p, q = logp(p), logp(q)
    return sum(math.exp(a) * (a - b) for a, b in zip(p, q)), p.index(max(p)) == q.index(max(q))


def ask(ids, n, flags):
    d = struct.pack(f"<{len(ids)}I", *ids)
    p.stdin.write(struct.pack("<4sIII", b"REQ1", len(d), n, AS_IDS | flags) + d)
    p.stdin.flush()
    out, text, at = [], b"", []
    while True:
        t, k = u32(2)
        if t == ERROR: return None, k, None, None
        if t == END:
            np, ng, tp, tg, npu, cached = struct.unpack("<IIQQII", read(32))
            if magic == READY: read(16)         # (what the talks hold)
            return out, text, at, dict(stop=k, prompt=np, tokens=ng, prompt_s=tp / 1e9, decode_s=tg / 1e9, cached=cached)
        text += read(k)
        out.append(t)
        at.append(time.monotonic())


t0 = time.monotonic()
on = (lambda: os.sched_setaffinity(0, cpus(CPUS))) if CPUS != "all" else None
try: p = subprocess.Popen(ENGINE + ["--serve"] + ([] if NOLOGITS else ["--dump-logits", LOGITS]), stdin=subprocess.PIPE, stdout=subprocess.PIPE, preexec_fn=on)
except OSError as e: say(f"ask: {e}"); sys.exit(2)
if CPUS != "all": os.sched_setaffinity(0, {min(os.sched_getaffinity(0) - cpus(CPUS) or {3})})     # not among the engine's
magic, vocab, ctx, npu, _, threads = u32(6)
if magic not in (READY, OLD): sys.exit("ask: no ready frame")
if magic == READY: read(8)
say(f"ask: ready after {time.monotonic() - t0:.1f} s, context {ctx}, {threads & 255} threads")
if os.environ.get("ROOM"):
    time.sleep(float(os.environ.get("WAIT") or 0))
    free = next(int(l.split()[1]) // 1024 for l in open(os.environ.get("MEMINFO") or "/proc/meminfo") if l.startswith("MemAvailable:"))
    say(f"ask: {free} MiB of memory are free {os.environ.get('WAIT') or 0} s later, {os.environ['ROOM']} have to be")
    if free < int(os.environ["ROOM"]):
        p.stdin.close(); say(f"ask: too little: nothing is asked; the engine ended with rc {p.wait()}"); sys.exit(3)
wrong, talk = 0, []
for r in REF:
    want, strict = r["answer"], r.get("strict", r.get("prompt_path", "cpu") == "cpu")
    n = r.get("n", len(want)); want = want[:n]
    prompt = (talk if r.get("goes_on") else []) + r["prompt"]
    if os.path.exists(LOGITS): os.remove(LOGITS)
    rest(r.get("wait", 0), r.get("cool"))
    how, before = (FROM0 if r.get("from0") else 0) | (ON_CPU if r.get("cpu") else 0), 0.0
    parts = r.get("parts", [])
    if "every" in r: parts = list(range(len(prompt) - len(r["prompt"]) + r["every"], len(prompt), r["every"]))
    for k in parts:
        got, text, at, end = ask(prompt[:k], 1, how | PART)
        if got is None: break
        how &= ~FROM0; before += end["prompt_s"]
        if os.path.exists(LOGITS): os.remove(LOGITS)
        rest(r.get("rest", 0), r.get("cool"))
    got, text, at, end = ask(prompt, n, how); time.sleep(0.2)       # (the engine's own lines about it first: both write into one log, it in pieces)
    if got is None: say(f"ask: {r['name']}: the engine refuses it, error {text}"); wrong += 1; continue
    talk = prompt + got
    # the stop token may be counted in the reference and is not sent by --serve
    same = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
    full = same == len(want) or (same == len(got) == len(want) - 1 and end["stop"] == 0)
    md5 = hashlib.md5(open(LOGITS, "rb").read()).hexdigest() if os.path.exists(LOGITS) else "none"
    lg = "" if "logits_md5" not in r or NOLOGITS else ", logits as they have to be" if md5 == r["logits_md5"] else f", OTHER LOGITS {md5}"
    off = strict and (not full or "OTHER" in lg)
    if "as" in r:
        same_bits = md5 != "none" and md5 == hashlib.md5(open(beside(r["as"]), "rb").read()).hexdigest()
        lg += f", the logits of {r['as']}" if same_bits else f", NOT THE LOGITS OF {r['as']}"; off |= not same_bits
    if "near" in r:
        d, top = kl(beside(r["near"][0]), LOGITS); far = not d <= r["near"][1]
        lg += f", {'TOO FAR: ' if far else ''}KL {d:.2g} from {r['near'][0]}, {'the same' if top else 'another'} token first"; off |= far
    if "same" in r:
        f, mine = beside(r["same"]), dict(prompt=len(prompt), tokens=got, logits=md5)
        if os.path.exists(f):
            his = json.load(open(f))
            if "none" in (md5, his["logits"]): mine["logits"] = his["logits"]       # (one of the two runs had none)
            alike = next((i for i, (a, b) in enumerate(zip(got, his["tokens"])) if a != b), min(len(got), len(his["tokens"])))
            lg += f", as {r['same']}" if mine == his else f", NOT AS {r['same']}: {alike} tokens alike of {len(his['tokens'])}, {'the same' if mine['logits'] == his['logits'] else 'other'} logits"
            off |= mine != his
        else: json.dump(mine, open(f, "w")); lg += f", kept in {r['same']}"
    if "keep" in r: os.replace(LOGITS, beside(r["keep"]))
    wrong += off
    gaps = sorted(b - a for a, b in zip(at, at[1:]))
    s = f"all {min(len(got), len(want))} tokens as they have to be" if full else f"{'OTHER TOKENS' if strict else 'other tokens'} from number {same} of {len(want)}"
    if n > len(want): s = f"{len(got)} tokens" + (f", {s}" if want else "")
    say(f"ask: {r['name']}: {s}{lg}{'' if strict else ' (only to be told)'}; prompt {end['prompt']} tokens ({end['cached']} known"
        + (f", read before in {len(parts)} parts and {before:.2f} s" if parts else "") + f") in {end['prompt_s']:.2f} s, "
        f"answer {end['tokens']} in {end['decode_s']:.2f} s = {(end['tokens'] - 1) / max(end['decode_s'], 1e-9):.2f} a second"
        + (f", the first {r['mark']} at {(r['mark'] - 1) / (at[r['mark'] - 1] - at[0]):.2f} a second" if 1 < r.get("mark", 0) <= len(at) else "")
        + (f", the longest wait for one {gaps[-1] * 1000:.0f} ms" if gaps else ""))
    for line in text.decode("utf-8", "replace").split("\n"): say("  > " + line)
    if not full: say("ask: tokens " + ",".join(map(str, got)))
    if wrong and r.get("stop"): say("ask: a wrong answer: nothing more is asked"); break
p.stdin.close()
rc = p.wait()
if os.path.exists(LOGITS): os.remove(LOGITS)
say(f"ask: the engine ended with rc {rc}; {len(REF) - wrong} of {len(REF)} as they have to be")
sys.exit(1 if wrong or rc else 0)
