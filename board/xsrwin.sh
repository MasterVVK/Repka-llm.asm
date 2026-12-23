#!/bin/bash
# xsrwin.sh: a window on the Repka Pi 5: the engine reads experts from the Optane and must answer bit for bit as the
# engine without a store. The model is a small one, the first two layers of Qwen4 with 64 experts each and 16384
# tokens (0.5 GB in xsr1/ on the Optane, copied before); its answers mean nothing. Run as root: bash xsrwin.sh
#
# Each step is one run of asm-llm-xs in a scope of its own (MemoryMax=2000M, MemorySwapMax=0) on the four A76, its
# reading threads on the A55:
#   all     every expert in memory: the speed without the disk
#   tight   48 of 128 experts in memory: many reads a token
#   one     the same with one reading thread a disk
#   sums    64 experts, the CRC-32 of every read compared
#   p40, p150   prompts of 40 and 150 tokens, 55 experts in memory
# The logits after the prompt and the tokens are compared with those of the unchanged engine (refs.txt, made under
# QEMU). Guards as in xspwin.sh: any sensor at 85 C, MemAvailable below 1.5 GiB, new kernel lines (anything of mmc
# or nvme, I/O errors, WARNING, BUG, Oops), the time limits. No service, frequency or setting is touched. On the
# eMMC only the log and the outputs (res-DATE-TIME/, under 1 MB); on the Optane an empty table of n-grams (a sparse
# file, removed at the end).
# Exit: 0 every answer right, 1 a step failed or answered otherwise, 2 not started, 3 the kernel's log, 5 memory,
# 6 temperature, 7 time, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

MNT=/mnt/repka-optane DEV=/dev/nvme0n1p1 DIR=xsr1
A76=4,5,6,7 A55=0-3
STEP_MAX=40 WINDOW=280 MEM=2000 LONG=200      # s, s, MiB, tokens of a long answer
PROGRAMS="xsrwin.sh guard.sh asm-llm-xs refs.txt model.md5"
ENGINE=./asm-llm-xs
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
M=$MNT/$DIR PLE=$MNT/$DIR/ple0.gguf DISKS="${DEV##*/} mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2

MADE=0
the_end() {
  local rc=$?
  trap '' INT TERM HUP
  stop_step
  [ "$MADE" = 1 ] && rm -f -- "$PLE"
  say "window over in $SECONDS s, exit code $rc; results in $OUT"
  exit "$rc"
}
trap the_end EXIT
trap '' PIPE
trap 'say "stopped by INT"; exit 130' INT
trap 'say "stopped by TERM"; exit 143' TERM
trap 'say "stopped by HUP"; exit 129' HUP

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
[ "$EUID" = 0 ] || [ -n "$XSW_TEST" ] || quit 2 "not root: systemd-run and dmesg need it"
for f in systemd-run taskset dmesg findmnt md5sum awk sed grep truncate; do command -v $f > /dev/null || quit 2 "no $f here"; done
for f in $PROGRAMS; do
  want=$(awk -v f="$f" '$2 == f { print $1 }' md5sums.txt); have=$(md5sum "$f" 2>/dev/null); have=${have%% *}
  [ -n "$want" ] && [ "$want" = "$have" ] || quit 2 "md5 of $f: ${have:-no file}, md5sums.txt has ${want:-none}: not started"
done
say "md5 of $PROGRAMS: as in md5sums.txt"
[ -n "$SOCZ" ] || quit 2 "no soc-thermal sensor"
klog && [ -n "$KT" ] || quit 2 "dmesg cannot be read or has no time stamps"
say "the kernel's log is watched from [$KT] on"
src=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$MNT") || src="nothing"
[ "${src%% *}" = "$DEV" ] || quit 2 "$MNT has $src mounted, not $DEV: not started"
(cd "$M" && md5sum -c --quiet "$HERE/model.md5") >> "$LOG" 2>&1 || quit 2 "$M: not the files of model.md5: not started"
say "$M: the files of model.md5"
if [ ! -e "$PLE" ]; then MADE=1; truncate -s 11520258240 "$PLE" || quit 2 "$PLE cannot be made"; fi
echo "time step soc hottest sensor a76_khz avail_mib" > "$OUT/samples.txt"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55

WRONG=0
run() { # NAME PROMPT N ARGS...: one run; its logits and tokens against refs.txt: "PROMPT N md5-of-logits md5-of-tokens"
  local name=$1 ids=$2 n=$3 lg gen want; shift 3
  step "$name" $STEP_MAX $MEM "$A76" "$ENGINE" -m "$M/m2.dense.asmbin" --xs "$M/m2.xs0" --xs2 "$M/m2.xs1" --ple "$PLE" -t 4 -c 512 \
    --xs-cpus "$A55" --print-tokens --dump-logits "$OUT/$name.lg" --tokens "$(sed -n "s/^$ids //p" refs.txt)" -n "$n" "$@"
  lg=$(md5sum < "$OUT/$name.lg"); lg=${lg%% *}
  gen=$(grep -a '^GEN_TOKENS' "$OUT/$name.txt" | md5sum); gen=${gen%% *}
  want=$(sed -n "s/^ref $ids $n //p" refs.txt)
  if [ "$lg $gen" = "$want" ]; then say "$name: logits and tokens as they have to be"
  else WRONG=$((WRONG + 1)); say "$name: OTHER LOGITS OR TOKENS: $lg $gen, not $want"; fi
}
run all p6 $LONG --xs-mem 240
run tight p6 $LONG --xs-mem 88
run one p6 $LONG --xs-mem 88 --xs-threads 1
run sums p6 $LONG --xs-mem 117 --xs-check 2
run p40 p40 4 --xs-mem 100
run p150 p150 1 --xs-mem 100
say "-- decode and disk"
for f in all tight one sums p40 p150; do
  say "$f: $(grep -a -h -o -E 'prefill: .*|decode : .*|experts: read .*' "$OUT/$f.txt" | tr '\n' ';')"
done
[ $WRONG = 0 ] || quit 1 "$WRONG of 6 runs answered otherwise"
say "all 6 runs answered as the engine without a store"
