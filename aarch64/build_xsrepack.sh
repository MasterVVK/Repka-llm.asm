#!/bin/sh
# Build build/librepack.so (AArch64) from xsrepack.s and the engine's kernels: one function, xs_repack, no libc. AS and LD
# may name a cross toolchain, as in build_xspack.sh.
set -e
cd "$(dirname "$0")"
AS=${AS:-as}
LD=${LD:-ld}
OUT=../build/aarch64-xsrepack
mkdir -p "$OUT"
for f in sys matmul matmulq4 matmuliq xsrepack; do
    $AS -o "$OUT/$f.o" "$f.s"
done
echo '{ global: xs_repack; local: *; };' > "$OUT/only"
$LD -shared --gc-sections -s -z noexecstack --version-script="$OUT/only" -soname librepack.so -o ../build/librepack.so \
    "$OUT/xsrepack.o" "$OUT/sys.o" "$OUT/matmul.o" "$OUT/matmulq4.o" "$OUT/matmuliq.o"
ls -l ../build/librepack.so
