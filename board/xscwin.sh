#!/bin/bash
# xscwin.sh: a window on the Repka Pi 5: a store of experts is copied from one disk of the board to the other, so that
# the same answers can be timed from both (docs/DESIGN.ru.md). Run as root:
#   nohup bash xscwin.sh > nohup.out 2>&1 < /dev/null &
# window.conf says what goes where:
#   FROM MNT0 DEV0      the file, where its disk is mounted, its partition
#   TO MNT1 DEV1        the copy (its directory is there already), the other disk's mount and partition
#   KIND RECIPE         which file of the recipe it is (xs0 or xs1), the recipe with the sums of its parts
#   RATE                MB/s of the copy
#   VERIFY VERIFY_RATE  1: read it back; MB/s of that (0: no limit)
#   LEAVE               bytes that have to stay free on the other disk
#   MMC CLOCK           the eMMC's controller (mmc0) and the clock in Hz it has to keep (guard.sh)
#   WORN WORN_MMC WORN_MAX SPARE SPARE_FAST   for a disk with known errors (guard.sh)
#
#   copy    1 MiB at a time, past the page cache on both sides, RATE MB/s at most, fsync (filecopy.py)
#   verify  the copy is read back past the page cache, the CRC-32 of every part compared (xspack-arm64). Without it the
#           engine is the first to see a wrong byte: it compares each expert's CRC-32 when it reads it for the first time
#
# Both run on the A55, each in a scope of its own with MemoryMax and MemorySwapMax=0. The copy is removed, whatever ends
# the window early (a guard, a signal, KILL): it stays only when all steps are done. FROM is only read. Guards: any
# sensor at 85 C, too little MemAvailable, new kernel lines (anything of mmc or nvme but SPARE recoveries, I/O errors,
# WARNING, BUG, Oops), the time limits. No service, frequency or setting is touched.
# Exit: 0 done, 1 a step failed, 2 not started (the reason in the log), 3 the kernel's log, 5 memory, 6 temperature,
# 7 time, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

A55=0,1,2,3 MEM=300 IO=1024 RATE=50 VERIFY=1 VERIFY_RATE=0 LEAVE=0 MMC= CLOCK=
WORN= WORN_MMC= WORN_MAX=0 SPARE=0 SPARE_FAST=0
. ./window.conf || exit 2
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="${DEV0##*/} mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
traps

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3
as_listed xscwin.sh guard.sh filecopy.py window.conf xspack-arm64 "$RECIPE"
on_disk "$MNT0" "$DEV0"
on_disk "$MNT1" "$DEV1"
mmc_at_start
for f in "$FROM $MNT0" "$(dirname "$TO") $MNT1"; do
  [ -e "${f% *}" ] && [ "$(stat -c %d "${f% *}")" = "$(stat -c %d "${f#* }")" ] || quit 2 "${f% *} is not on ${f#* }: not started"
done
case $KIND in xs0) at=104;; xs1) at=112;; *) quit 2 "window.conf: KIND=$KIND";; esac
SIZE=$(od -An -t u8 -j $at -N 8 "$RECIPE" | tr -d ' ')
b=$(stat -c %s "$FROM" 2>/dev/null)
[ "${b:-0}" -gt 0 ] && [ "$b" = "$SIZE" ] || quit 2 "$FROM: ${b:-no file}, the recipe has $SIZE bytes: not started"
not_there "$TO"
b=$(free_bytes "$MNT1")
[ "$b" -ge $((SIZE + LEAVE)) ] || quit 2 "$b bytes free on $MNT1, the copy takes $SIZE and $LEAVE have to stay: not started"
MB=$((SIZE / 1000000))
COPY_MAX=${COPY_MAX:-$((MB * 13 / 10 / RATE + 60))}
v=$VERIFY_RATE; [ "$v" -gt 0 ] || v=120         # (at least that fast)
VERIFY_MAX=${VERIFY_MAX:-$((MB * 13 / 10 / v + 40))}
[ "$VERIFY" = 1 ] || VERIFY_MAX=0
WINDOW=${WINDOW:-$((COPY_MAX + VERIFY_MAX + 60))}
say "$FROM > $TO: $SIZE bytes; $b free on $MNT1, $((b - SIZE)) after it; at most $COPY_MAX s to write, $VERIFY_MAX s to read back; errors of the disk it may live with: $SPARE"
worn_says "at the start"
echo "time step soc hottest sensor a76_khz avail_mib" > "$OUT/samples.txt"
taskset -cp "${A55##*,}" $$ > /dev/null 2>&1    # this script's own work on the last A55

own "$TO"                                # from here on the copy is this window's
keeper & KEEPER=$!
step copy "$COPY_MAX" $MEM "$A55" python3 -I filecopy.py copy "$FROM" "$TO" "$RATE"
worn_says copy
if [ "$VERIFY" = 1 ]; then
  v=; [ "$VERIFY_RATE" -gt 0 ] && v="--rate $VERIFY_RATE"
  step verify "$VERIFY_MAX" $MEM "$A55" ./xspack-arm64 --verify --recipe "$RECIPE" "--$KIND" "$TO" --io $IO $v
  worn_says verify
fi
b=$(stat -c %s "$TO" 2>/dev/null)
[ "$b" = "$SIZE" ] || quit 1 "$TO has ${b:-no} bytes, not $SIZE"
theirs                                  # it is right: it stays
s="every sum right"; [ "$VERIFY" = 1 ] || s="not read back"
say "all steps done: $TO, $SIZE bytes, $s; $SPARED errors of the disk; $(free_bytes "$MNT1") bytes free on $MNT1"
