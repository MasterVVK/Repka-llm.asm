#!/usr/bin/env python3
"""The CRC-32 of every block of files that netdisk.py takes from another board as they are:

  netsums.py OUT.sums NAME=FILE:BLOCK[:FROM] ...

BLOCK bytes a block; the blocks that begin before the byte FROM are left out (a header that may differ). OUT.sums: a line
of JSON, [[name, bytes of the file, bytes of a block, the first block], ...], then the sums as u32, file after file."""
import array, concurrent.futures, json, os, sys, zlib


def sums(job):
    path, block, a, b = job
    out = array.array("I")
    with open(path, "rb") as f:
        f.seek(a * block)
        while a < b:
            k = min(max(1, (4 << 20) // block), b - a)
            v = memoryview(f.read(k * block))
            out.extend(zlib.crc32(v[i * block:(i + 1) * block]) for i in range(k))
            a += k
    return out.tobytes()


head, parts = [], []
with concurrent.futures.ProcessPoolExecutor(6) as pool:
    for a in sys.argv[2:]:
        name, rest = a.split("=", 1)
        path, block, *start = rest.split(":")
        block, size = int(block), os.path.getsize(path)
        first, end = -(-int(start[0]) // block) if start else 0, -(-size // block)
        head.append([name, size, block, first])
        cut = list(range(first, end, max(1, (256 << 20) // block))) + [end]
        parts += pool.map(sums, [(path, block, x, y) for x, y in zip(cut, cut[1:])])
with open(sys.argv[1], "wb") as f:
    f.write(json.dumps(head).encode() + b"\n")
    for p in parts:
        f.write(p)
print(head, sum(map(len, parts)) // 4, "sums")
