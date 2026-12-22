#!/bin/sh
# Build the packer of the expert stores (GNU as + ld, no C, no libc):
# build/xspack-arm64 from xspack.s, sys.s and the engine's kernels, whose
# repack_q4k_4x4, repack_iq4xs_4x4 and repack_q5k_4x4 it calls (matmul.s only
# for the buffers that they name). AS and LD may name a cross toolchain
# (AS=aarch64-linux-gnu-as LD=aarch64-linux-gnu-ld). The objects go to their
# own directory: build.sh links every object in build/aarch64.
set -e
cd "$(dirname "$0")"
AS=${AS:-as}
LD=${LD:-ld}
OUT=../build/aarch64-xspack
mkdir -p "$OUT"
for f in sys matmul matmulq4 matmuliq xspack; do
    $AS -o "$OUT/$f.o" "$f.s"
done
$LD -static --gc-sections -s -z noexecstack -o ../build/xspack-arm64 \
    "$OUT/xspack.o" "$OUT/sys.o" "$OUT/matmul.o" "$OUT/matmulq4.o" "$OUT/matmuliq.o"
ls -l ../build/xspack-arm64
