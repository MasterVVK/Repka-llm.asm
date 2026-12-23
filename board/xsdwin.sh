#!/bin/bash
# xsdwin.sh: a window on the Repka Pi 5 that lays the model out for a test from the eMMC alone, without the Optane
# (docs/DESIGN.ru.md). The eMMC has no room for all of it, so only what the test's questions read is put there: the parts
# in two lists of the package (scripts/xs_parts.py). All else in the two files is a hole, which reads as zeros: were
# something missing, the engine would refuse the expert by its CRC-32, or the answer would be another one.
# Run as root: nohup bash xsdwin.sh > nohup.out 2>&1 < /dev/null &
# window.conf:
#   TABLE TABLE_SIZE TABLE_PARTS TABLE_TEST   the n-gram table on the eMMC, its size, the list, the new file beside it
#   XS0 XS0_SIZE XS0_PARTS XS0_TEST           the experts on the Optane, likewise; the new file is on the eMMC
#   MNT0 DEV0 MNT1 DEV1   where the Optane and the eMMC are mounted, their partitions
#   RATE                  MB/s of the copy; LEAVE: bytes that have to stay free on the eMMC
#   MMC CLOCK             the eMMC's controller (mmc0) and the clock in Hz it has to keep (guard.sh)
#
#   table     its parts into TABLE_TEST, read back and compared (filecopy.py parts)
#             then TABLE is REMOVED, which makes the room: the other board has it, and xspwin.sh brings it back
#   experts   their parts into XS0_TEST, likewise
#
# Both run on the A55, in scopes of their own with MemoryMax and MemorySwapMax=0. The new files are removed, whatever ends
# the window early; they stay only when both are right. The Optane is only read. Guards: any sensor at 85 C, too little
# MemAvailable, new kernel lines (anything of mmc or nvme, I/O errors, WARNING, BUG, Oops), the eMMC's clock and errors, the
# time limits. No service, frequency or setting is touched.
# Exit: 0 done, 1 a step failed, 2 not started (the reason in the log), 3 the kernel's log or the disk's errors, 5 memory,
# 6 temperature, 7 time, 8 the disk's clock, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

A55=0,1,2,3 MEM=300 RATE=50 LEAVE=6000000000 MMC= CLOCK= WINDOW=900
TABLE_MAX=180 XS0_MAX=600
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
as_listed xsdwin.sh guard.sh filecopy.py window.conf "$TABLE_PARTS" "$XS0_PARTS"
on_disk "$MNT0" "$DEV0"
on_disk "$MNT1" "$DEV1"
mmc_at_start
for f in "$TABLE $TABLE_SIZE $MNT1" "$XS0 $XS0_SIZE $MNT0"; do
  read -r f n m <<< "$f"
  b=$(stat -c %s "$f" 2>/dev/null)
  [ "$b" = "$n" ] && [ ! -L "$f" ] || quit 2 "$f: ${b:-no file}, not a file of $n bytes: not started"
  [ "$(stat -c %d "$f")" = "$(stat -c %d "$m")" ] || quit 2 "$f is not on $m: not started"
done
for f in "$TABLE_TEST" "$XS0_TEST"; do
  not_there "$f"; not_there "$f.part"
  [ "$(stat -c %d "$(dirname "$f")")" = "$(stat -c %d "$MNT1")" ] || quit 2 "$f would not be on $MNT1: not started"
done
bytes() { awk '{ n += $2 } END { printf "%.0f", n }' "$1"; }
ta=$(bytes "$TABLE_PARTS") xa=$(bytes "$XS0_PARTS")
was=$(($(stat -c '%b * %B' "$TABLE")))   # what the table takes on the disk
b=$(free_bytes "$MNT1")
after=$((b + was - ta - xa))
[ $((b - ta)) -ge $((LEAVE / 2)) ] && [ "$after" -ge "$LEAVE" ] ||
  quit 2 "$b bytes free on $MNT1, $after would be after it, $LEAVE have to stay: not started"
say "of the table $ta bytes, of the experts $xa; $b bytes free on $MNT1 now, about $after after it"
echo "time step soc hottest sensor a76_khz avail_mib" > "$OUT/samples.txt"
taskset -cp "${A55##*,}" $$ > /dev/null 2>&1    # this script's own work on the last A55

own "$TABLE_TEST" "$TABLE_TEST.part" "$XS0_TEST" "$XS0_TEST.part"       # from here on they are this window's
keeper & KEEPER=$!
step table "$TABLE_MAX" $MEM "$A55" python3 -I filecopy.py parts "$TABLE_PARTS" "$TABLE" "$TABLE_TEST" "$RATE"
rm -f -- "$TABLE"
[ -e "$TABLE" ] && quit 1 "$TABLE cannot be removed"
say "$TABLE is removed to make room: xspwin.sh brings it back from the other board; $(free_bytes "$MNT1") bytes free on $MNT1"
step experts "$XS0_MAX" $MEM "$A55" python3 -I filecopy.py parts "$XS0_PARTS" "$XS0" "$XS0_TEST" "$RATE"
b=$(free_bytes "$MNT1")
[ "$b" -ge "$LEAVE" ] || quit 1 "only $b bytes are free on $MNT1, $LEAVE have to stay"
theirs                                  # both are right: they stay
say "all steps done: $TABLE_TEST and $XS0_TEST are as they have to be; $b bytes free on $MNT1"
