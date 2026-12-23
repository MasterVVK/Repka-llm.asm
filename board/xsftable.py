#!/usr/bin/env python3
"""The runs of one or more windows of xsfwin.sh side by side.

  xsftable.py RES_DIR... [--first RUN]        RES_DIR: a window's directory of results; RUN: the others are compared with it

A line for every run: how fast its answers came (all their tokens but the first of each over the time they took), how long
the first word took on average (a prompt's time), experts read from the disk, the least memory that was free, the hottest
sensor and the lowest clock of an A76 while it answered (every 2 s).
"""
import argparse, os, re, sys

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("dir", nargs="+"); ap.add_argument("--first")
o = ap.parse_args()
ASK = re.compile(r"^ask: (.+?): (.*); prompt (\d+) tokens \((\d+) known\) in ([\d.]+) s, answer (\d+) in ([\d.]+) s")
READ = re.compile(r"experts: read (\d+) of (\d+) for the prompt, (\d+) of (\d+) for the answer")
rows = []
for d in o.dir:
    samples = [l.split() for l in open(d + "/samples.txt")][1:]
    for name in dict.fromkeys(s[1] for s in samples):
        text = open(f"{d}/{name}.txt", errors="replace").read()
        asked = [m.groups() for m in map(ASK.match, text.splitlines()) if m]
        if not asked: rows.append((name, None)); continue
        mine, read = [s for s in samples if s[1] == name], [list(map(int, r)) for r in READ.findall(text)]
        t = sum(float(a[6]) for a in asked)
        rows.append((name, dict(speed=sum(int(a[5]) - 1 for a in asked) / t, first=sum(float(a[4]) for a in asked) / len(asked), prompt=sum(r[0] for r in read), answer=sum(r[2] for r in read),
                                free=min(int(s[-1]) for s in mine), hot=max(int(s[3]) for s in mine), clock=[int(s[5]) // 1000 for s in mine if len(s) > 6 and s[5].isdigit()],
                                wrong=sum("OTHER" in a[1] for a in asked), asked=len(asked))))
base = next((r for n, r in rows if r and n == (o.first or rows[0][0])), None)
print("| Run | Tokens a second | | First word, s | | Experts read: prompts, answers | Least free, MiB | Hottest, C |\n|---|---:|---:|---:|---:|---:|---:|---:|")
for n, r in rows:
    if not r: print(f"| {n} | nothing was asked | | | | | | |"); continue
    print(f"| {n} | {r['speed']:.2f} | {(r['speed'] / base['speed'] - 1) * 100:+.1f} % | {r['first']:.2f} | {(r['first'] / base['first'] - 1) * 100:+.1f} % | {r['prompt']}, {r['answer']} | {r['free']} | {r['hot']} |"
          + (f" {r['wrong']} of {r['asked']} WRONG" if r["wrong"] else ""))
