#!/usr/bin/env python3
"""serve_short.py ENGINE_CMD: a few tokens with a snapshot inside them. The engine has the text up to 1 to 3 tokens before the
first turn of a user; the next prompt runs 5 tokens or fewer, and the snapshot before that turn cuts them in two. The logits
have to be those of the same prompt from the start. ENGINE_CMD as in serve_cut.py; IDS: a chat's tokens, a system text first,
without the NPU (with it the snapshot needs more tokens)."""
import hashlib, os, struct, subprocess, sys, tempfile

FROM0, IDS = 1 << 14, 1 << 16
lg = os.path.join(tempfile.gettempdir(), f"serve_short.{os.getpid()}")
p = subprocess.Popen(sys.argv[1:] + ["--serve", "--dump-logits", lg], stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def u32(n):
    b = p.stdout.read(4 * n)
    if len(b) != 4 * n: sys.exit("the engine closed its output")
    return struct.unpack(f"<{n}I", b)


def ask(ids, flags=0):
    """-> the logits' sum, tokens not run, the first token"""
    if os.path.exists(lg): os.remove(lg)
    p.stdin.write(b"REQ1" + struct.pack("<III", 4 * len(ids), 1, flags | IDS) + struct.pack(f"<{len(ids)}I", *ids)); p.stdin.flush()
    out = []
    while True:
        t, k = u32(2)
        if t == 0xFFFFFFFE: sys.exit(f"refused, error {k}")
        if t == 0xFFFFFFFF: end = u32(12); break
        p.stdout.read(k); out.append(t)
    return hashlib.md5(open(lg, "rb").read()).hexdigest()[:8], end[7], out


if u32(8)[0] != 0xFFFFFFFC: sys.exit("no ready frame")
ids = [int(x) for x in open(os.environ["IDS"]).read().replace(",", " ").split()]
turn = next(i for i in range(1, len(ids)) if ids[i] == ids[0])          # <|im_start|> of the first user
bad = cut = 0
for before in (1, 2, 3):
    for after in range(2, 7 - before):                                  # 6 - before: one token more than the short way takes
        text = ids[:turn + after]
        want = ask(text, FROM0); ask(ids[:turn - before], FROM0); got = ask(text)
        ok = got[0] == want[0] and got[2] == want[2]; bad += not ok; cut += got[1] == turn - before
        print(f"{'ok' if ok else 'WRONG'}: {turn - before} tokens kept, {before} + {after} run (not run {got[1]}): logits {got[0]}, from the start {want[0]}", flush=True)
p.stdin.close(); rc = p.wait()
if os.path.exists(lg): os.remove(lg)
print("wrong:", bad, "went on from the kept ones:", cut, "exit code:", rc)
sys.exit(1 if bad or rc or not cut else 0)
