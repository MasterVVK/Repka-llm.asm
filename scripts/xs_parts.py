#!/usr/bin/env python3
"""Which parts of its files the engine reads: the experts of the first store and the pages of the n-gram table, from the
logs of runs under QEMU (qemu-aarch64 -strace -D LOG asm-llm ...). For a test on a disk that has no room for all of
them: board/filecopy.py parts copies these alone (board/xsdwin.sh).

  xs_parts.py XS0 TABLE OUT_XS0 OUT_TABLE LOG...

XS0 and TABLE: the paths as the runs had them (--xs, --ple). OUT_...: lines OFFSET BYTES, whole pages, in order, those that
touch each other made one. Runs of one question each give what a run of them all needs, if they start with the same
experts in memory (--xs-mem, --xs-keep): it reads no expert that its question alone does not use.
"""
import os, re, sys

PAGE, WILLNEED = 4096, 3


def read_log(path, xs0, table):
    """-> ranges read from the store, ranges of the table asked for. Two threads may write into one line of the log"""
    text = open(path, errors="replace").read()
    fds, store, asked, base, size = {}, [], [], None, os.path.getsize(table)
    seen = dict.fromkeys(("pread64", "madvise"), 0)
    for m in re.finditer(r"(openat|close|mmap|pread64|madvise)\(([^()]*)\)(?: = (0x[0-9a-f]+|-?\d+))?", text):
        name, a, r = m[1], m[2].split(","), int(m[3], 16 if m[3].startswith("0x") else 10) if m[3] else None
        if name in seen: seen[name] += 1
        if name == "openat" and r is not None and r >= 0: fds[r] = m[2].split('"')[1]
        elif name == "close": fds.pop(int(a[0]), None)
        elif name == "pread64" and fds.get(int(a[0])) == xs0: store.append((int(a[3]), int(a[2])))
        elif name == "mmap" and r and a[4].isdigit() and fds.get(int(a[4])) == table: base = r
        elif name == "madvise" and base is not None and int(a[2]) == WILLNEED and base <= int(a[0]) < base + size:
            asked.append((int(a[0]) - base, int(a[1])))
    for name, n in seen.items():
        if text.count(name + "(") != n: sys.exit(f"{path}: {text.count(name + '(')} calls of {name}, {n} of them can be read")
    if base is None or not store: sys.exit(f"{path}: the table is not mapped or no expert is read")
    return store, asked


def pages(ranges, size):
    """whole pages, in order, neighbours together"""
    have = sorted({p for at, n in ranges for p in range(at // PAGE, -(-(at + n) // PAGE)) if p * PAGE < size})
    out = []
    for p in have:
        if out and out[-1][0] + out[-1][1] == p: out[-1][1] += 1
        else: out.append([p, 1])
    return [(p * PAGE, n * PAGE) for p, n in out]


if __name__ == "__main__":
    if len(sys.argv) < 6: sys.exit(__doc__)
    xs0, table, out0, out1 = sys.argv[1:5]
    store, asked = [], [(0, 1 << 20)]                       # (the table's header too)
    for log in sys.argv[5:]:
        s, a = read_log(log, xs0, table)
        store += s; asked += a
        print(f"{log}: {len(s)} reads of experts, {len(a)} pages of the table asked for")
    for what, ranges, size, out in (("experts", store, os.path.getsize(xs0), out0), ("the table", asked, os.path.getsize(table), out1)):
        got = pages(ranges, size)
        with open(out, "w") as f: f.writelines(f"{at} {n}\n" for at, n in got)
        print(f"{what}: {len(got)} parts, {sum(n for _, n in got)} of {size} bytes")
