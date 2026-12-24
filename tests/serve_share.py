#!/usr/bin/env python3
"""serve_share.py REFERENCE_CMD -- ENGINE_CMD: with --xs-share the experts give way to a talk and come back after it: the
answers stay what they are.

Both are command lines of `asm-llm ... --serve` (without --serve and --dump-logits; under QEMU as well); IDS names a file with
the tokens that the questions are made of. Talks that grow by short and long questions, are cut back, begin anew, and end in a
long answer, each question against the reference engine's answer to the same tokens from position 0: its tokens and the logits
after the question. SAME=1: the reference engine gets the same requests as they are, for engines whose answers depend on
where a question is taken up (--npu). The engine tells after each request how many experts it has room for and how many
gave way during it: some have to in two requests or more, so those had come back in between.
ROUNDS (3): how many talks; SEED. Exit: 0 right, 1 wrong, 2 the experts did not have to give way often enough."""
import hashlib, os, random, re, struct, subprocess, sys, tempfile

IDS, FROM0 = 1 << 16, 1 << 14
SHARE = re.compile(rb"share  : room for (\d+) experts beside a talk of (\d+) tokens, (\d+) gave way")


class Engine:
    def __init__(self, cmd, name):
        self.lg = os.path.join(tempfile.gettempdir(), f"serve_share.{os.getpid()}.{name}")
        self.err = open(self.lg + ".err", "w+b")
        self.p = subprocess.Popen(cmd + ["--serve", "--dump-logits", self.lg], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err)
        self.old = self.u32(1)[0] == 0xFFFFFFFD                     # (an engine without --talks: shorter frames)
        self.ctx = self.u32(5 if self.old else 7)[1]

    def u32(self, n):
        b = self.p.stdout.read(4 * n)
        if len(b) != 4 * n:
            self.err.seek(0); sys.exit("the engine closed its output: " + self.err.read()[-600:].decode(errors="replace"))
        return struct.unpack(f"<{n}I", b)

    def ask(self, ids, n, flags=0):
        """-> its tokens, the logits' sum, how many of the question's were not run"""
        if os.path.exists(self.lg): os.remove(self.lg)
        self.p.stdin.write(b"REQ1" + struct.pack("<III", 4 * len(ids), n, flags | IDS) + struct.pack(f"<{len(ids)}I", *ids))
        self.p.stdin.flush()
        out = []
        while True:
            t, k = self.u32(2)
            if t == 0xFFFFFFFE: sys.exit(f"refused, error {k}")
            if t == 0xFFFFFFFF: cached = self.u32(8 if self.old else 12)[7]; break
            self.p.stdout.read(k); out.append(t)
        return out, hashlib.md5(open(self.lg, "rb").read()).hexdigest(), cached

    def end(self):
        self.p.stdin.close(); rc = self.p.wait()
        self.err.seek(0); said = self.err.read(); self.err.close()
        for f in (self.lg, self.lg + ".err"):
            if os.path.exists(f): os.remove(f)
        return rc, said


cut = sys.argv.index("--")
words = [int(x) for x in open(os.environ["IDS"]).read().replace(",", " ").split()]
rnd = random.Random(int(os.environ.get("SEED") or 7))
ref, eng, bad, asked = Engine(sys.argv[1:cut], "ref"), Engine(sys.argv[cut + 1:], "eng"), 0, 0
ctx = min(ref.ctx, eng.ctx)
for talk in range(int(os.environ.get("ROUNDS") or 3)):
    ids = [rnd.choice(words) for _ in range(rnd.randrange(4, 24))]
    turns = [(rnd.randrange(2, 30), rnd.randrange(1, 6)) for _ in range(2)] + [(rnd.randrange(ctx // 4, ctx // 2), rnd.randrange(8, 24))]
    rnd.shuffle(turns)
    turns.append((3, ctx // 6))                                     # a long answer
    for more, n in turns:
        ids = ids + [rnd.choice(words) for _ in range(more)]
        if len(ids) + n >= ctx: ids = ids[:max(4, ctx - n - 1 - more)] + ids[-more:]    # (its middle goes: it runs from there)
        a, b = ref.ask(ids, n, 0 if os.environ.get("SAME") else FROM0), eng.ask(ids, n)
        ok = a[:2] == b[:2]; bad += not ok; asked += 1
        print(f"talk {talk + 1}: {len(ids)} tokens, {b[2]} of them not run, {n} for the answer: " + ("as it has to be" if ok else f"WRONG {b} for {a}"), flush=True)
        ids = ids + b[0][:-1]
(rc, _), (rc2, said) = ref.end(), eng.end()
room = [tuple(map(int, m)) for m in SHARE.findall(said)]
print("room for the experts after each:", " ".join(str(r[0]) for r in room) or "never told")
print("of them gave way during it:     ", " ".join(str(r[2]) for r in room))
print("wrong:", bad, "exit codes:", rc, rc2)
if bad or rc or rc2: sys.exit(1)
if len(room) != asked or sum(r[2] > 0 for r in room) < 2: print("this shows nothing: some have to in two requests or more, --xs-mem is too large for it"); sys.exit(2)
