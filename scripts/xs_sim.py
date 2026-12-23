#!/usr/bin/env python3
"""
The cache of Qwen4's experts simulated over recorded routing: what leaves it,
what stays for good, what is loaded at the start, what reading ahead gives.
docs/CACHE.ru.md has the results.

  python3 scripts/xs_sim.py [options] check|policy|keep|topics|start|drafts|prefetch ...
  python3 scripts/xs_sim.py [options] rank OUT.txt
  python3 scripts/xs_sim.py [--rank FILE] layout > PLACE.json

  check     the choices the routers give on the traced inputs; the misses of
            LRU and Belady against those of cachesim.py (--cachesim DIR)
  policy    the scores by which an expert leaves the cache
  keep      how many of the most popular experts stay in memory (--xs-keep)
            when the second disk holds the first 2695
  topics    the same with a popularity made without the dialogues in the
            language, or on the topic, of the one measured
  start     what is loaded at the start, what a prompt reads
  drafts    the experts of passes of 1 to 4 tokens
  prefetch  reads ahead by the next layer's router on this layer's input
  rank      writes the order of all experts (scripts/xs_rank.txt)
  layout    that file as the rule for scripts/xs_plan.py --place; needs
            neither traces nor numba

  --traces DIR   the engine's traces (--route-trace), *.bin
  --model FILE   the .asmbin v7, for its routers
  --extra DIR    more dialogues, whose routing llama.cpp gave: *.rt (read_routes)
  --slots N,...  sizes of the cache
  --jobs N       processes (4)

Every figure of a dialogue comes from an order, and parameters, made from the
others only. The simulation needs numba.

The clock. A layer is 1/40 of the pass: a half without the experts, which ends
with the router's choice, and a half with them, shared equally among the
layer's experts. Those in memory are computed first, the parts of the others
(gate/up rows, down rows) as they arrive; what the layer ends later than it
would with all in memory is the wait. A disk reads one part after another. The
disks at full speed take SHARE of the cores' time through the memory. A read
ahead starts AFTER ms after the router (an A55 core makes the prediction),
only on an idle disk and only until the next layer's router has chosen; a part
that is being read is read to its end; a wrong expert leaves the cache at once.
"""
import argparse
import glob
import json
import multiprocessing
import os
import re
import struct
import sys

import numpy as np

try:
    from numba import njit
except ImportError:                     # enough for layout
    def njit(**_):
        return lambda f: f

L, E, K = 40, 256, 8                    # layers, experts of one, chosen ones
NE = L * E
EB, GUB = 1900544, 1179648              # bytes of an expert, of its gate/up rows
G, D = GUB / EB, 1 - GUB / EB           # the shares of its two parts
FAST = 7545                             # experts that the Optane holds
KEEP = NE - FAST                        # the others: on the eMMC, and in memory for good

# GB/s at a full queue, ms before an idle disk's first bytes: the board's Optane, measured; its eMMC, assumed. LOADED:
# a read of the Optane while four A76 read memory at full speed takes that much longer (2.86 ms and 2.53)
OPTANE, EMMC = (0.793, 0.133), (0.25, 0.2)
LOADED = 2.86 / 2.53
SHARE = 0.055
PASS_MS = {1: 150.0, 4: 200.0}          # the cores' time of a pass of so many tokens
TAKEN = 2.9                             # tokens that a pass of 4 gives
AFTER = {1: 0.4, 4: 0.6}
AHEAD = 8                               # at most so many reads ahead of a layer
STAYS = 1e30                            # added to a score: never leaves


# ---------------------------------------------------------------------------
# the dialogues
# ---------------------------------------------------------------------------

def margins(z):
    """logits less the eighth largest: a chosen expert has 0 or more"""
    return (z - np.partition(z, E - K, axis=-1)[..., E - K, None]).astype(np.float32)


def top8(z):
    return np.argsort(-z, axis=-1, kind="stable")[..., :K]


def read_routers(path):
    with open(path, "rb") as f:
        def at(off, fmt):
            f.seek(off)
            return struct.unpack("<" + fmt, f.read(struct.calcsize("<" + fmt)))[0]
        dim, layers, desc, stride = at(8, "I"), at(16, "I"), at(80, "Q"), at(88, "Q")
        if (layers, at(128, "I"), at(132, "I")) != (L, E, K):
            raise SystemExit("not a model of %d layers with %d experts" % (L, E))
        out = np.empty((L, E, dim), np.float32)
        for l in range(L):
            f.seek(at(desc + l * stride + 80, "Q"))         # D_ROUTER
            out[l] = np.frombuffer(f.read(E * dim * 4), "<f4").reshape(E, dim)
    return out


def read_trace(path, routers):
    """a --route-trace file: records of 144 bytes (u16 kind: 0 decode, 1 prompt; u16 n; u32 layer, position, xn,
    ids[16]; f32 weights[16]) and xn f32, the router's input of a decode token"""
    b = open(path, "rb").read()
    recs, o = ([], []), 0
    while o < len(b):
        kind, n, l, pos, xn = struct.unpack_from("<HHIII", b, o)
        recs[kind].append((pos, l, np.frombuffer(b, "<u4", 16, o + 16)[:n], np.frombuffer(b, "<f4", xn, o + 144)))
        o += 144 + 4 * xn
    x = None
    chosen = []
    for kind, r in enumerate(recs):
        token = {p: i for i, p in enumerate(sorted({q[0] for q in r}))}
        t = np.full((len(token), L, K), -1, np.int64)
        if kind == 0:
            x = np.empty((len(token), L, routers.shape[2]), np.float32)
        for pos, l, ids, v in r:
            t[token[pos], l] = ids
            if kind == 0:
                x[token[pos], l] = v
        if (t < 0).any():
            raise SystemExit("%s: a token without all its layers" % path)
        chosen.append(t)
    own = np.einsum("led,tld->tle", routers, x, optimize=True)
    ahead = np.zeros_like(own)
    ahead[:, 1:] = np.einsum("led,tld->tle", routers[1:], x[:, :-1], optimize=True)
    return dict(P=chosen[1], T=chosen[0], own=own, ahead=ahead)


def read_routes(path):
    """a *.rt file: i32 magic, tokens of the prompt, of all, layers; the tokens; f16 [3][layers][tokens][E]: a layer's
    logits, those of the next layer's router on its input, and of the one after"""
    with open(path, "rb") as f:
        magic, n0, n, layers = struct.unpack("<4i", f.read(16))
        if magic != 0x31545258 or layers != L:
            raise SystemExit("%s: not a file of routes" % path)
        f.seek(4 * n, 1)
        z = np.frombuffer(f.read(2 * 2 * L * n * E), "<f2").reshape(2, L, n, E).astype(np.float32)
    own, nxt = z[0].transpose(1, 0, 2), z[1].transpose(1, 0, 2)
    ahead = np.zeros((n - n0, L, E), np.float32)
    ahead[:, 1:] = nxt[n0:, :-1]
    T = top8(own)
    return dict(P=T[:n0], T=T[n0:], own=own[n0:], ahead=ahead)


def counts(t):
    c = np.zeros((L, E))
    np.add.at(c, (np.arange(L)[None, :, None], t), 1)
    return c


def load(args):
    """name -> P, T [tokens, L, K] the choices of the prompt and of the answer; Z, Q [T, L, E] the margins of the
    answer's logits, and of those predicted a layer before; engine: from the engine's own trace"""
    routers = read_routers(args.model)
    out = {}
    paths = sorted(glob.glob(os.path.join(args.traces, "*.bin")))
    if args.extra:
        paths += sorted(glob.glob(os.path.join(args.extra, "*.rt")))
    for p in paths:
        name, kind = os.path.basename(p).rsplit(".", 1)
        if name.startswith("eng_"):
            continue                                        # a trace's own tokens again
        r = read_trace(p, routers) if kind == "bin" else read_routes(p)
        r["same"] = float((top8(r["own"]) == r["T"]).all(-1).mean())
        r["Z"], r["Q"] = margins(r.pop("own")), margins(r.pop("ahead"))
        r["engine"], r["cp"], r["ct"] = kind == "bin", counts(r["P"]), counts(r["T"])
        out[name] = r
    return out


R = {}                                  # the dialogues; the processes of a pool share them


def others(name):
    return [m for m in R if m != name]


# what a dialogue is in: by its name, as those of --extra are named, or by its text. The reasoning before a Russian
# answer is in English.
ABOUT = {"code": "en code", "sum": "en", "ru019": "ru en", "ru261": "ru en", "other024": "zh", "other030": "en"}


def about(name):
    if name in ABOUT:
        return set(ABOUT[name].split())
    return set(re.sub(r"\d+$", "", name).split("_"))


def popularity(names):
    """[L, E], 0 .. 2: in how many of the dialogues' prompts an expert is used, and in how many of the answers, an
    expert of a few uses counting in part: what most dialogues need, not what a long one repeats"""
    return (sum(1 - np.exp(-R[m]["cp"]) for m in names) + sum(1 - np.exp(-R[m]["ct"] / 3) for m in names)) / len(names)


def presence(names):
    """[L, E], 0 .. 1: the share of an answer's time that an expert would be in an LRU cache which forgets one not used
    for about 200 tokens. The dialogues on code weigh as much as all the others: code needs more experts and loses
    more by a slot whose expert it does not use"""
    groups = [g for g in ([m for m in names if ("code" in about(m)) == code] for code in (False, True)) if g]
    return sum(sum(1 - np.exp(-200 * R[m]["ct"] / len(R[m]["T"])) for m in g) / len(g) for g in groups) / len(groups)


def ranking(names):
    """the order of all experts: first the KEEP that are in a cache most of the time anyway, then the others, each part
    by popularity"""
    kept = np.zeros(NE, bool)
    kept[np.argsort(-presence(names).ravel(), kind="stable")[:KEEP]] = True
    return np.lexsort((np.arange(NE), -popularity(names).ravel(), ~kept))


# ---------------------------------------------------------------------------
# the cache
# ---------------------------------------------------------------------------

@njit(cache=True)
def plain(layer, ids, stamp, S, C, N):
    """cachesim.py's rule, for the check: a step's experts are read past the cache, then the best N of all stay. layer
    [steps], ids and stamp [steps, K], S [NE] scores, C [NE] in memory: the last two are changed -> misses by step"""
    H = np.where(C, S, np.inf)
    cnt = C.sum()
    miss = np.zeros(len(layer), np.int64)
    for s in range(len(layer)):
        for k in range(K):
            i = layer[s] * E + ids[s, k]
            if not C[i]:
                miss[s] += 1
                cnt += 1
                C[i] = True
            H[i] = stamp[s, k]
        while cnt > N:
            v = np.argmin(H)
            C[v] = False
            H[v] = np.inf
            cnt -= 1
    return miss


@njit(cache=True)
def prompt(U, S, S1, C, N, hold):
    """The pass of a prompt, layer by layer, each expert of a layer once. U [NE]: used by it; S, S1 [NE]: the scores
    before and after it, a layer's change when the pass comes to it; C [NE]: in memory. S and C are changed. hold: the
    experts of the layers ahead leave the cache last -> [NE] read from a disk"""
    H = np.where(C, S + (1e15 if hold else 0.0), np.inf)
    read = np.zeros(NE, np.bool_)
    cnt = C.sum()
    for b in range(0, NE, E):
        for i in range(b, b + E):
            S[i] = S1[i]
            H[i] = S[i] if C[i] and not U[i] else np.inf    # those of this layer stay until it is done
        for i in range(b, b + E):
            if U[i] and not C[i]:
                read[i] = True
                if cnt < N:
                    cnt += 1
                else:
                    v = np.argmin(H)
                    C[v] = False
                    H[v] = np.inf
                C[i] = True
        for i in range(b, b + E):
            if U[i]:
                H[i] = S[i]
    return read


@njit(cache=True)
def fetch(i, q, dsk, free, t0, tend, at, busy):
    """asks disk q for the parts of expert i that have not been asked for, not before t0; none that would start at tend
    or later -> the share of the expert"""
    r = 0.0
    for part in range(2):
        if at[i, part] < np.inf:
            continue
        x = G if part == 0 else D
        s, dur = free[q], x * dsk[q]
        if s < t0:
            s, dur = t0, dur + dsk[2 + q]
        if s >= tend:
            break
        free[q] = at[i, part] = s + dur
        busy[q] += dur
        r += x
    return r


@njit(cache=True, fastmath={"nnan"})
def fade(s, z, lam, tau):
    """s = lam s + min(1, exp(z / tau)); tau 0: + 1 for the chosen"""
    for e in range(E):
        s[e] *= lam
        if z[e] >= 0:
            s[e] += 1.0
        elif tau > 0 and z[e] > -30 * tau:
            s[e] += np.exp(z[e] / tau)


# what clock counts; READ and EARLY in experts, SECOND of them from the second disk, WAIT, SLOW and TIME in ms
MISS, INTIME, LATE, WRONG, READ, EARLY, SECOND, WAIT, SLOW, TIME, TOKENS, PASSES, UNION, HIST = range(14)


@njit(cache=True)
def clock(T, stamp, Z, Q, alt, adv, B, S, C, N, lam, tau, disk, extra, dsk, half, fix, dp, margin, most):
    """The answer in passes of B tokens, of which adv[] stay; a token that does not stay is routed as token alt[] is.
    S [NE] scores, C [NE] in memory: both are changed. lam 0: the score is the stamp [T, L, K] of the last use, and
    extra [NE]; else fade's sum. disk [NE]: 0 or 1. dsk: ms of an expert on either disk, ms before their first bytes,
    SHARE, the second's traffic at full speed relative to the first's. margin: read ahead what the prediction puts at
    most that much below the chosen (-1e9: nothing), most: so many of a layer"""
    H = np.where(C, S, np.inf)
    cnt = C.sum()
    st = np.zeros(HIST + 17)
    at = np.full((NE, 2), np.inf)       # when a part arrives
    free, busy, done = np.zeros(2), np.zeros(2), np.zeros(2)
    ahead = np.zeros(4096, np.int64)    # asked for before their layer
    na = 0
    came, cost = np.empty(4 * E), np.empty(4 * E)
    un, need = np.empty(B * K, np.int64), np.zeros(E, np.bool_)
    src, best = np.empty(B, np.int64), np.empty(E)
    now, t0 = 0.0, 0
    for a in range(adv.shape[0]):
        if t0 + B > T.shape[0]:
            break
        for j in range(B):
            src[j] = t0 + j if j < adv[a] or alt[t0 + j] < 0 else alt[t0 + j]
        for l in range(L):
            b = l * E
            r0 = now + fix                                  # the router has chosen
            nu = 0
            for j in range(B):
                if lam > 0:
                    fade(S[b:b + E], Z[src[j], l], lam, tau)
                for k in range(K):
                    e = T[src[j], l, k]
                    if lam == 0:
                        S[b + e] = stamp[t0, l, k] + extra[b + e]
                    if not need[e]:
                        need[e] = True
                        un[nu] = b + e
                        nu += 1
            n = 0                                           # parts to wait for
            for x in range(na):
                i = ahead[x]
                if i // E != l:
                    continue
                if not need[i - b]:
                    st[WRONG] += 1
                    C[i] = False
                    cnt -= 1
                elif at[i, 0] <= r0 + 1e-9 and at[i, 1] <= r0 + 1e-9:
                    st[INTIME] += 1
                else:
                    st[LATE] += 1
                    st[EARLY] += fetch(i, disk[i], dsk, free, r0, np.inf, at, busy)
                    came[n], came[n + 1] = at[i]
                    cost[n], cost[n + 1] = G, D
                    n += 2
            for i in range(b, b + E):
                H[i] = S[i] if C[i] and not need[i - b] else np.inf
            m = 0
            for k in range(nu):
                i = un[k]
                if C[i]:
                    continue
                m += 1
                if cnt < N:
                    cnt += 1
                else:
                    v = np.argmin(H)
                    C[v] = False
                    H[v] = np.inf
                C[i] = True
                at[i] = np.inf
                st[READ] += fetch(i, disk[i], dsk, free, r0, np.inf, at, busy)
                st[SECOND] += disk[i]
                came[n], came[n + 1] = at[i]
                cost[n], cost[n + 1] = G, D
                n += 2
            j = 0
            for x in range(na):
                if ahead[x] // E != l:
                    ahead[j] = ahead[x]
                    j += 1
            na = j
            st[MISS] += m
            st[HIST + min(m, 16)] += 1
            st[UNION] += nu
            # those in memory first, then the parts as they arrive
            one = half / nu
            now = r0 + (nu - n // 2) * one
            for x in range(1, n):
                u, y, j = came[x], cost[x], x - 1
                while j >= 0 and came[j] > u:
                    came[j + 1], cost[j + 1] = came[j], cost[j]
                    j -= 1
                came[j + 1], cost[j + 1] = u, y
            for x in range(n):
                now = max(now, came[x]) + cost[x] * one
            wait = now - (r0 + half)
            st[WAIT] += wait
            if margin > -1e8 and l + 1 < L:
                r1, bb = now + fix, b + E
                for e in range(E):
                    v = Q[src[0], l + 1, e]
                    for j in range(1, B):
                        v = max(v, Q[src[j], l + 1, e])
                    best[e] = v
                    if C[bb + e]:
                        best[e] = -np.inf
                        if v >= -margin:
                            H[bb + e] = np.inf              # likely wanted next: stays
                for x in range(most):
                    e = np.argmax(best)
                    if best[e] < -margin:
                        break
                    best[e] = -np.inf
                    i = bb + e
                    if free[disk[i]] >= r1:
                        continue
                    if cnt < N:
                        cnt += 1
                    else:
                        v = np.argmin(H)
                        C[v] = False
                        H[v] = np.inf
                    C[i] = True
                    at[i] = np.inf
                    st[EARLY] += fetch(i, disk[i], dsk, free, r0 + dp, r1, at, busy)
                    ahead[na] = i
                    na += 1
                for i in range(bb, bb + E):
                    H[i] = S[i] if C[i] else np.inf
                for x in range(na):
                    H[ahead[x]] = np.inf
            for k in range(nu):
                H[un[k]] = S[un[k]]
                need[un[k] - b] = False
            # the reads done while the cores computed took some of the memory
            x = -wait
            for q in range(2):
                d = busy[q] - max(0.0, free[q] - now)
                x += (d - done[q]) * (1.0 if q == 0 else dsk[5])
                done[q] = d
            x = dsk[4] * max(0.0, x)
            st[SLOW] += x
            now += x
        t0 += adv[a]
        st[TOKENS] += adv[a]
        st[PASSES] += 1
    st[TIME] = now
    return st


# ---------------------------------------------------------------------------
# runs
# ---------------------------------------------------------------------------

def disks(second=EMMC, loaded=True):
    """clock's dsk"""
    f = LOADED if loaded else 1.0
    fast, slow = EB / OPTANE[0] / 1e6 * f, EB / second[0] / 1e6
    return np.array([fast, slow, OPTANE[1] * f, second[1], SHARE, EB / OPTANE[0] / 1e6 / slow])


def first(order, n, value):
    """[NE]: value for the first n of the order, 0 for the others"""
    x = np.zeros(NE)
    x[order[:n]] = value
    return x


def begin(name, N, order, keep=0, fill=None, hold=False, by_step=False):
    """load the cache with the first fill of the order, the last of them the first to leave, and run the prompt, whose
    token t gives its experts the stamp t -> scores, in memory, [NE] read by the prompt"""
    P, extra = R[name]["P"], first(order, keep, STAYS)
    S = np.empty(NE)
    S[order] = -1.0 - np.arange(NE)
    C = first(order, N if fill is None else fill, 1) > 0
    S1 = S.reshape(L, E).copy()
    for t in range(len(P)):
        for l in range(L):
            S1[l, P[t, l]] = l * len(P) + t if by_step else t
    S += extra
    return S, C, prompt(R[name]["cp"].ravel() > 0, S, S1.ravel() + extra, C, N, hold)


def passes(n, B, seed=5):
    """tokens that stay of each pass, TAKEN of 4 on average (each draft with the same chance), and for every token
    whose routing stands for a wrong draft in its place: some token nearby"""
    if B == 1:
        return np.ones(n, np.int64), np.full(n, -1)
    lo, hi = 0.0, 1.0
    for _ in range(60):
        p = (lo + hi) / 2
        lo, hi = (p, hi) if sum(p ** i for i in range(B)) < min(TAKEN, B) else (lo, p)
    rng = np.random.default_rng(seed)
    adv = np.ones(n, np.int64)
    for i in range(n):
        while adv[i] < B and rng.random() < lo:
            adv[i] += 1
    return adv, np.array([rng.integers(max(0, t - 40), min(n, t + 40)) for t in range(n)])


def run(name, N, S, C, B=1, order=None, keep=0, slow=0, second=EMMC, stamp=None, lam=0.0, tau=0.0, Z=None,
        margin=-1e9, Q=None, tokens=None, by_pass=None, go_on=False):
    """the answer of a dialogue; the first slow experts of the order are on the second disk, the first keep stay"""
    r = R[name]
    T = r["T"][:tokens]
    if stamp is None:                                       # the number of the pass's first token
        stamp = np.broadcast_to((len(r["P"]) + np.arange(len(T), dtype=float))[:, None, None], T.shape).copy()
    if not go_on:
        S, C = S.copy(), C.copy()
    adv, alt = by_pass or passes(len(T), B)
    disk = first(order, slow, 1).astype(np.int64) if slow else np.zeros(NE, np.int64)
    extra = first(order, keep, STAYS) if keep else np.zeros(NE)
    ms = PASS_MS.get(B, PASS_MS[4]) / L / 2
    return clock(T, stamp, r["Z"] if Z is None else Z, r["Q"] if Q is None else Q, alt, adv, B, S, C, N, lam, tau, disk,
                 extra, disks(second), ms, ms, AFTER.get(B, 0.0), margin, AHEAD)


def spread(work, tasks, jobs):
    """the results of work over the tasks, each a list of (key, dialogue, values) -> key -> dialogue -> values"""
    if jobs == 1:
        done = [work(t) for t in tasks]
    else:
        with multiprocessing.get_context("fork").Pool(jobs) as pool:
            done = pool.map(work, tasks, chunksize=1)
    out = {}
    for key, name, values in (x for d in done for x in d):
        out.setdefault(key, {})[name] = values
    return out


def per(rows, names, what, by=TOKENS):
    return sum(rows[n][what] for n in names) / sum(rows[n][by] for n in names)


def speed(rows, names):
    return 1e3 / per(rows, names, TIME)


def engine():
    return [n for n in R if R[n]["engine"]]


def head(title):
    print("\n## %s" % title, flush=True)


# ---------------------------------------------------------------------------
# the commands
# ---------------------------------------------------------------------------

def next_use(T):
    """[T, L, K]: minus the step of the next use of a chosen expert, [NE]: of the first use"""
    out, S = np.empty(T.shape), np.full((L, E), -1e18)
    for t in range(len(T) - 1, -1, -1):
        for l in range(L):
            out[t, l] = S[l, T[t, l]]
            S[l, T[t, l]] = -(t * L + l)
    return out, S.ravel()


def check(args):
    head("check")
    for n in engine():
        print("%-5s prompt %d, answer %d tokens; the routers give the traced choices, in their order: %.5f" % (
            n, len(R[n]["P"]), len(R[n]["T"]), R[n]["same"]))
    if not args.cachesim:
        return
    sys.path.insert(0, args.cachesim)
    import cachesim
    same = True
    for n in engine():
        P, T = R[n]["P"], R[n]["T"]
        order = ranking(others(n))
        steps, warm = cachesim.steps_of(P, T)
        init = [[(int(i // E), int(i % E)) for i in order]]
        decode = np.tile(np.arange(L), len(T))
        layer = np.concatenate([np.repeat(np.arange(L), len(P)), decode])
        ids = np.concatenate([P.transpose(1, 0, 2).reshape(-1, K), T.reshape(-1, K)])
        stamp = np.repeat(np.arange(len(layer), dtype=float), K).reshape(-1, K)
        nxt, S0 = next_use(T)
        for N in args.slots:
            S = np.empty(NE)
            S[order] = -1.0 - np.arange(NE)
            a = plain(layer, ids, stamp, S, first(order, N, 1) > 0, N)[warm:].sum()
            b = plain(decode, T.reshape(-1, K), nxt.reshape(-1, K), S0,
                      first(np.argsort(-S0, kind="stable"), N, 1) > 0, N).sum()
            a1 = sum(cachesim.simulate(steps, warm, "lru", N, False, L, init=init)[1])
            b1 = sum(cachesim.simulate(steps[warm:], 0, "opt", N, False, L)[1])
            same &= a == a1 and b == b1
            print("%-5s %d slots: LRU %d misses, cachesim.py %d; Belady %d, cachesim.py %d" % (n, N, a, a1, b, b1),
                  flush=True)
    print("all equal" if same else "DIFFERENT")


LAMS, TAUS = (0.95, 0.98, 0.99), (0.05, 0.1)
START, OF_PROMPT = 20.0, 0.5            # tokens the popularity stands for at the start; what a prompt's token adds


def policy_run(task):
    n, N = task
    r, order, out = R[n], ranking(others(n)), []

    def go(name, S, C, param=(), **kw):
        out.append(((N, name) + param, n, run(n, N, S, C, **kw)))
    S, C, _ = begin(n, N, order)
    go("LRU, pass", S, C)
    nxt, S0 = next_use(r["T"])
    go("Belady", S0, C, stamp=nxt)
    S, C, _ = begin(n, N, order, by_step=True)
    step = (len(r["P"]) + np.arange(len(r["T"]))[:, None, None]) * L + np.arange(L)[None, :, None]
    go("LRU, step", S, C, stamp=np.broadcast_to(step, r["T"].shape).astype(float).copy())
    S, C, _ = begin(n, N, order, KEEP)
    go("LRU, %d stay" % KEEP, S, C, order=order, keep=KEEP)
    prob = r["Z"] - r["Z"].max(-1, keepdims=True)           # 8 times the probability, by all 256 logits
    prob = (prob - np.log(np.exp(prob).sum(-1, keepdims=True)) + np.log(K)).astype(np.float32)
    rate = np.mean([(R[m]["cp"] + R[m]["ct"]) / (len(R[m]["P"]) + len(R[m]["T"])) for m in others(n)], 0)
    for lam in LAMS:
        S = START * rate
        S1, w = S * lam ** len(r["P"]), OF_PROMPT * lam ** np.arange(len(r["P"]) - 1.0, -1, -1)
        np.add.at(S1, (np.arange(L)[None, :, None], r["P"]), w[:, None, None])
        S, C = S.ravel(), first(order, N, 1) > 0
        prompt(r["cp"].ravel() > 0, S, S1.ravel(), C, N, False)
        go("uses, fading", S, C, (lam, 0.0), lam=lam)
        go("probabilities", S, C, (lam, 1.0), lam=lam, tau=1.0, Z=prob)
        for tau in TAUS:
            go("expected use", S, C, (lam, tau), lam=lam, tau=tau)
    return out


def policy(args):
    head("policy: misses, % of the uses by an answer; the wait as if the Optane held all")
    res = spread(policy_run, [(n, N) for N in args.slots for n in R], args.jobs)
    e, pct = engine(), 100 / (L * K)
    print("slots score            " + " ".join("%5s" % n for n in e) + " | mean of these, of all | all: MB, ms of"
          " wait a token, tokens/s")
    for N in args.slots:
        for name in ("LRU, step", "LRU, pass", "LRU, %d stay" % KEEP, "uses, fading", "probabilities", "expected use",
                     "Belady"):
            keys = [k for k in res if k[:2] == (N, name)]
            row, best = {}, {}
            for n in R:                                     # the parameters that are best on the other dialogues
                k = min(keys, key=lambda k: per(res[k], others(n), MISS))
                row[n], best[n] = res[k][n], k[2:]
            print("%d  %-16s " % (N, name) + " ".join("%5.2f" % (pct * row[n][MISS] / row[n][TOKENS]) for n in e)
                  + " | %5.2f %5.2f | %4.1f %5.1f %5.2f" % (
                      pct * per(row, e, MISS), pct * per(row, R, MISS), per(row, R, READ) * EB / 1e6, per(row, R, WAIT),
                      speed(row, R))
                  + ("  chosen: " + " ".join(str(x) for x in sorted(set(best.values()))) if best[e[0]] else ""),
                  flush=True)


KEEPS, RATES = (0, 1000, 1500, 2000, 2400, KEEP, 2900, 3200), (0.15, EMMC[0], 0.35)


def keep_run(task):
    n, N = task
    order, out = ranking(others(n)), []
    for k in KEEPS:
        S, C, _ = begin(n, N, order, k)
        for B in (1, 4):
            for v in RATES if k < KEEP else (0,):           # (0: nothing is read from the eMMC)
                out.append(((N, k, B, v), n, run(n, N, S, C, B, order, k, KEEP if v else 0, (v or 1, EMMC[1]))))
    return out


def keep(args):
    head("keep: the first %d of the order are on the eMMC, the first of them stay in memory" % KEEP)
    res = spread(keep_run, [(n, N) for N in args.slots for n in R], args.jobs)
    print("slots stay | misses a token, of them from the eMMC | tokens/s without drafts, with; the eMMC at %s GB/s" % (
        ", ".join("%.2f" % v for v in RATES)))
    for N in args.slots:
        for k in KEEPS:
            a = res[N, k, 1, RATES[0] if k < KEEP else 0]
            print("%d %4d | %5.2f %5.2f | " % (N, k, per(a, R, MISS), per(a, R, SECOND)) + " | ".join(
                " ".join("%5.2f" % speed(res[N, k, B, v], R) for v in (RATES if k < KEEP else (0,)))
                for B in (1, 4)), flush=True)


def topics_run(task):
    n, N = task
    rest = others(n)
    apart = [m for m in rest if not about(m) & about(n)]
    rng = np.random.default_rng(len(R[n]["T"]))
    made = [("all others", rest), ("not alike", apart)]
    made += [("as many, any", [rest[i] for i in rng.permutation(len(rest))[:len(apart)]]) for _ in range(5)]
    out = {}
    for tag, names in made:
        order = ranking(names)
        for k in (0, KEEP):
            S, C, read = begin(n, N, order, k)
            for B in (1, 4):
                v = np.append(run(n, N, S, C, B, order, k), [read.sum(), len(names), 1])
                out[tag, k, B] = out.get((tag, k, B), 0) + v
    return [((N,) + key, n, v) for key, v in out.items()]


def topics(args):
    head("topics: the order from all other dialogues, from those in no language and on no topic of the one measured, and"
         " from as many of any kind (5 draws)")
    kinds = [("Russian", lambda a: a == {"ru"}), ("Russian, English reasoning", lambda a: a == {"ru", "en"}),
             ("Russian on code", lambda a: a == {"ru", "code"}), ("English", lambda a: a == {"en"}),
             ("English on code", lambda a: a == {"en", "code"}), ("Chinese", lambda a: a == {"zh"}),
             ("all", lambda a: True)]
    res = spread(topics_run, [(n, N) for N in args.slots for n in R], args.jobs)
    tags = ("all others", "as many, any", "not alike")
    print("slots dialogues | misses a token, order from: %s; %d stay, in brackets none | tokens/s without drafts, with |"
          " the prompt reads, experts" % (", ".join(tags), KEEP))
    for N in args.slots:
        for kind, is_ in kinds:
            g = [n for n in R if is_(about(n))]
            if not g:
                continue
            print("%d %-26s %2d (others %2.0f, not alike %2.0f) | " % (
                N, kind, len(g), np.mean([len(R) - 1]), np.mean([res[N, "not alike", 0, 1][n][-2] for n in g]))
                + " | ".join("%5.2f (%5.2f)" % tuple(per(res[N, t, k, 1], g, MISS) for k in (KEEP, 0)) for t in tags)
                + " | " + " | ".join(" ".join("%5.2f" % speed(res[N, t, KEEP, B], g) for t in tags) for B in (1, 4))
                + " | " + " ".join("%4.0f" % np.mean([res[N, t, KEEP, 1][n][-3] / res[N, t, KEEP, 1][n][-1] for n in g])
                                   for t in tags), flush=True)
        a, b = res[N, "not alike", KEEP, 1], res[N, "all others", KEEP, 1]
        worst = sorted(R, key=lambda n: (b[n][MISS] - a[n][MISS]) / b[n][TOKENS])[:4]
        print("the worst: " + ", ".join("%s %.1f -> %.1f" % (n, b[n][MISS] / b[n][TOKENS], a[n][MISS] / a[n][TOKENS])
                                       for n in worst))


LENGTHS = (16, 32, 64, 128, 256, 512)


def start_run(task):
    n, N = task
    r, rest = R[n], others(n)
    order = ranking(rest)
    uses = sum((R[m]["cp"] + R[m]["ct"]) / (len(R[m]["P"]) + len(R[m]["T"])) for m in rest)
    out = []

    def go(tag, S, C, read, order=order, k=KEEP):
        early = run(n, N, S, C, 1, order, k, tokens=16)
        whole = run(n, N, S, C, 1, order, k)
        out.append(((N, tag), n, [read.sum(), early[MISS] / 16, whole[MISS] / whole[TOKENS]]))
    go("the order", *begin(n, N, order, KEEP))
    go("the order, layers ahead held", *begin(n, N, order, KEEP, hold=True))
    for tag, o in (("by uses a token", np.argsort(-uses.ravel(), kind="stable")),
                   ("expert 0 of all layers, 1, ...", np.arange(NE).reshape(L, E).T.ravel())):
        go(tag + ", none stay", *begin(n, N, o), order=o, k=0)
    go("the order, none stay", *begin(n, N, order), k=0)
    for part in (0.75, 0.5, 0.25, 0.0):
        go("the order, %d%% loaded, none stay" % (100 * part), *begin(n, N, order, fill=int(part * N)), k=0)
    m = rest[len(r["T"]) % len(rest)]                       # what another dialogue left
    S, C, _ = begin(m, N, order, KEEP)
    run(m, N, S, C, 1, order, KEEP, go_on=True)
    past = len(R[m]["P"]) + len(R[m]["T"])
    S1 = S.reshape(L, E).copy()
    for t in range(len(r["P"])):
        for l in range(L):
            S1[l, r["P"][t, l]] = past + t
    S1 = S1.ravel() + first(order, KEEP, STAYS)
    for hold in (False, True):
        A, B = S.copy(), C.copy()
        read = prompt(r["cp"].ravel() > 0, A, S1, B, N, hold)
        A[A < STAYS / 2] -= past                            # (run counts the tokens from this prompt)
        go("after another dialogue" + (", layers ahead held" if hold else ""), A, B, read)
    text = np.concatenate([r["P"], r["T"]])
    for k in LENGTHS:
        if len(text) >= k:
            U = counts(text[:k]).ravel() > 0
            S = np.empty(NE)
            S[order] = -1.0 - np.arange(NE)
            extra = first(order, KEEP, STAYS)
            v = [prompt(U, S + extra, np.where(U, k, S) + extra, first(order, N, 1) > 0, N, hold).sum()
                 for hold in (False, True)]
            out.append(((N, k), n, [U.sum()] + v))
    return out


def start(args):
    head("start: what is loaded, what a prompt reads; the first %d stay" % KEEP)
    res = spread(start_run, [(n, N) for N in args.slots for n in R], args.jobs)
    e, dsk = engine(), disks(loaded=False)
    mean = lambda key, names: np.mean([res[key][n] for n in names], 0)
    for N in args.slots:
        print("\n%d slots; loading: %.1f s from the eMMC (%.2f GB/s, assumed), %.1f s from the Optane" % (
            N, KEEP * dsk[1] / 1e3, EMMC[0], (N - KEEP) * dsk[0] / 1e3))
        print("loaded | experts the prompt reads: %s | mean of all, s | misses a token: first 16, whole answer" % (
            " ".join("%5s" % n for n in e)))
        for key in res:
            if key[0] == N and isinstance(key[1], str):
                x = mean(key, R)
                print("%-42s | " % key[1] + " ".join("%5d" % res[key][n][0] for n in e)
                      + " | %5d %.2f | %5.1f %5.1f" % (x[0], x[0] * dsk[0] / 1e3, x[1], x[2]), flush=True)
        print("tokens of a prompt | experts it uses | reads, layers ahead held | s")
        for k in LENGTHS:
            if (N, k) in res:
                x = mean((N, k), res[N, k])
                print("%4d (%d texts) | %5d | %5d %5d | %.2f" % (
                    k, len(res[N, k]), x[0], x[1], x[2], x[1] * dsk[0] / 1e3))


def drafts_run(task):
    n, N = task
    order, nT, out = ranking(others(n)), len(R[n]["T"]), []
    S, C, _ = begin(n, N, order, KEEP)
    for B in (1, 2, 3, 4):
        for tag, by in (("all right", (np.full(nT, B), np.full(nT, -1))), ("some wrong", passes(nT, B))):
            out.append(((N, B, tag), n, run(n, N, S, C, B, order, KEEP, by_pass=by)))
    return out


def drafts(args):
    head("drafts: passes of 1 .. 4 tokens; the first %d stay" % KEEP)
    res = spread(drafts_run, [(n, N) for N in args.slots for n in R], args.jobs)
    print("slots tokens drafts | experts of a layer: %s | all | misses a pass, a token, MB a token | share of the layers"
          " with 0, 1, 2, 3, 4, more misses" % " ".join("%4s" % n for n in engine()))
    for (N, B, tag), row in res.items():
        h = sum(row[n][HIST:] for n in R) / sum(row[n][PASSES] for n in R) / L
        print("%d %d %-10s | " % (N, B, tag) + " ".join("%4.1f" % (per(row, [n], UNION, PASSES) / L) for n in engine())
              + " | %4.1f | %5.1f %5.1f %4.0f | " % (per(row, R, UNION, PASSES) / L, per(row, R, MISS, PASSES),
                                                   per(row, R, MISS), per(row, R, READ) * EB / 1e6)
              + " ".join("%.3f" % x for x in list(h[:5]) + [h[5:].sum()]), flush=True)


RAW, FITTED = (-0.1, -0.05, 0.0), (0.05, 0.1, 0.15, 0.2)


def sums(r):
    x, y = r["Q"][:, 1:].astype(float), r["Z"][:, 1:].astype(float)
    return np.stack([x.sum(0), y.sum(0), (x * x).sum(0), (x * y).sum(0), np.full(x.shape[1:], len(x), float)])


def fitted(name):
    """the margins predicted for a dialogue, each expert's put through a line that fits them to those which the layer's
    own input gave in the other dialogues"""
    sx, sy, sxx, sxy, n = sum(R[m]["sums"] for m in others(name))
    a = (sxy - sx * sy / n) / (sxx - sx * sx / n + 1e-3 * n)
    q = R[name]["Q"].copy()
    q[:, 1:] = a * q[:, 1:] + (sy - a * sx) / n
    return q


def prefetch_run(task):
    n, N = task
    order, Q, out = ranking(others(n)), fitted(n), []
    S, C, _ = begin(n, N, order, KEEP)
    for B in (1, 4):
        kw = dict(B=B, order=order, keep=KEEP)
        out.append(((N, B, "none", 0.0), n, run(n, N, S, C, **kw)))
        out += [((N, B, "as is", m), n, run(n, N, S, C, margin=m, **kw)) for m in RAW]
        out += [((N, B, "fitted", m), n, run(n, N, S, C, margin=m, Q=Q, **kw)) for m in FITTED]
    return out


def prefetch(args):
    head("prefetch by the next layer's router; the first %d stay; gain: %% of the time" % KEEP)
    for r in R.values():
        r["sums"] = sums(r)
    res = spread(prefetch_run, [(n, N) for N in args.slots for n in R], args.jobs)
    e = engine()
    print("slots tokens prediction margin | ms a pass without, with | gain: %s | these, all, min, max | a pass: misses"
          " without, read in time, late, wrong, MB without, with" % " ".join("%4s" % n for n in e))
    for N in args.slots:
        for B in (1, 4):
            base = res[N, B, "none", 0.0]
            for how in ("as is", "fitted"):
                keys, row, margin = [k for k in res if k[:3] == (N, B, how)], {}, {}
                for n in R:                                 # the margin that is best on the other dialogues
                    k = min(keys, key=lambda k: per(res[k], others(n), TIME))
                    row[n], margin[n] = res[k][n], k[-1]
                gain = [100 * (1 - row[n][TIME] / base[n][TIME]) for n in R]
                print("%d %d %-6s %5.2f | %.1f %.1f | " % (N, B, how, np.median(list(margin.values())),
                                                        per(base, R, TIME, PASSES), per(row, R, TIME, PASSES))
                      + " ".join("%4.1f" % (100 * (1 - row[n][TIME] / base[n][TIME])) for n in e)
                      + " | %4.1f %4.1f %4.1f %4.1f | " % tuple(
                          [100 * (1 - per(row, g, TIME) / per(base, g, TIME)) for g in (e, R)] + [min(gain), max(gain)])
                      + "%.1f, %.1f, %.1f, %.1f, " % (per(base, R, MISS, PASSES), per(row, R, INTIME, PASSES),
                                                     per(row, R, LATE, PASSES), per(row, R, WRONG, PASSES))
                      + "%.0f, %.0f" % (per(base, R, READ, PASSES) * EB / 1e6, (
                          per(row, R, READ, PASSES) + per(row, R, EARLY, PASSES)) * EB / 1e6), flush=True)


# ---------------------------------------------------------------------------
# the order's file
# ---------------------------------------------------------------------------

RANK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "xs_rank.txt")


def rank(path):
    q, order = popularity(list(R)).ravel(), ranking(list(R))
    ours, rest = engine(), [n for n in R if not R[n]["engine"]]

    def size(names):
        return "%d tokens of prompts and %d of answers" % tuple(sum(len(R[n][x]) for n in names) for x in "PT")
    lines = ["The experts of Qwen4-35B-A3B (UD-Q4_K_S): layer, expert, score. Written by scripts/xs_sim.py rank.",
             "The first %d are those that an LRU cache would hold most of the time in any dialogue: they stay in" % KEEP,
             "memory (--xs-keep) and are on the slow disk. The score, 0 .. 2, orders them and then the others: the mean",
             "over the dialogues of 1 - exp(-uses by the prompt) plus 1 - exp(-uses by the answer / 3).",
             "%d dialogues traced by the engine, %s: %s" % (len(ours), size(ours), " ".join(ours))]
    if rest:
        lines += ["%d answers of the same model run through llama.cpp, %s:" % (len(rest), size(rest)),
                  " ".join(rest)]
    with open(path, "w") as f:
        f.writelines("# %s\n" % x for x in lines)
        f.writelines("%d %d %.4f\n" % (i // E, i % E, q[i]) for i in order)
    print("%s: %d experts, %d of them used by no dialogue" % (path, NE, (q == 0).sum()))


def layout(path):
    lines = open(path).read().splitlines()
    order = [int(l) * E + int(e) for l, e, _ in (x.split() for x in lines if not x.startswith("#"))]
    if sorted(order) != list(range(NE)):
        raise SystemExit("%s: not every expert once" % path)
    json.dump({"comment": " ".join(x[2:] for x in lines if x.startswith("#")), "order": order,
               "xs0": {"ranks": [[KEEP, NE]]}, "xs1": {"ranks": [[0, KEEP]]}}, sys.stdout)
    print()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", nargs="+",
                    help="check, policy, keep, topics, start, drafts, prefetch; rank OUT.txt; layout")
    ap.add_argument("--traces")
    ap.add_argument("--model")
    ap.add_argument("--extra")
    ap.add_argument("--cachesim", help="check: the directory of cachesim.py")
    ap.add_argument("--rank", default=RANK, help="layout: the file of the order")
    ap.add_argument("--slots", type=lambda x: [int(y) for y in x.split(",")], default=[4600, 4800, 5000, 5200])
    ap.add_argument("--jobs", type=int, default=4)
    args = ap.parse_args()
    todo = args.command
    if todo[0] == "layout":
        return layout(args.rank)
    if not args.traces or not args.model:
        ap.error("--traces and --model")
    known = {f.__name__: f for f in (check, policy, keep, topics, start, drafts, prefetch)}
    if (todo[0] == "rank" and len(todo) != 2) or (todo[0] != "rank" and set(todo) - set(known)):
        ap.error("commands: rank OUT.txt, layout, or any of " + ", ".join(known))
    R.update(load(args))
    print("%d dialogues, %d tokens of prompts and %d of answers" % (
        len(R), sum(len(r["P"]) for r in R.values()), sum(len(r["T"]) for r in R.values())), flush=True)
    if todo[0] == "rank":
        return rank(todo[1])
    for c in todo:
        known[c](args)


if __name__ == "__main__":
    main()
