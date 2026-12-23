#!/bin/bash
# mkpkg.sh OUT BWPROBE: builds xsbench ($AS and $LDA name the AArch64 assembler and linker; as and ld if they are
# not set) and puts the window's package into OUT. BWPROBE is bwprobe's program (aarch64/bwprobe.s of llm.asm's
# decode-bw branch), taken as it is if its md5 is the one below. TESTDEF='--defsym TEST_NOSYNC=1' makes the
# package for test_xswin.py: gen without its fsync.
set -e
cd "$(dirname "$0")"
OUT=$1 BW=$2 T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
[ -n "$OUT" ] && [ -f "$BW" ] || { echo "usage: mkpkg.sh OUT BWPROBE"; exit 2; }
[ "$(md5sum < "$BW" | cut -c1-32)" = a66ddd01fdfccf58676220fa8d790bcd ] || { echo "$BW is another bwprobe"; exit 1; }
for f in xsbench sys; do ${AS:-as} $TESTDEF -I ../aarch64 -o "$T/$f.o" ../aarch64/$f.s; done
mkdir -p "$OUT"
${LDA:-ld} -static --gc-sections -s -z noexecstack -o "$OUT/xsbench" "$T/xsbench.o" "$T/sys.o"
cp "$BW" "$OUT/bwprobe"
cp xswin.sh README.ru.md "$OUT/"
chmod 755 "$OUT/xsbench" "$OUT/bwprobe" "$OUT/xswin.sh"
(cd "$OUT" && md5sum bwprobe xsbench xswin.sh README.ru.md | tee md5sums.txt)
