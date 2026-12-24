#!/bin/bash
# linkwin.sh PART: a short window on the Repka Pi 5 that looks at the Optane and its PCIe link, without the engine and
# without the NPU. Run as root: nohup bash linkwin.sh PART > nohup.PART 2>&1 &
#   back    the disk is there again after the board was switched on: the link's state, SMART, the file system looked at
#           (fsck.ext4 -n: changes nothing), mounted read-only, every expert of the file compared with its CRC-32
#   check   the same without fsck and mount, when it is mounted already
#   idle    the port's error counters set to 0, then nothing for two minutes, looked at every 30 s
#   even    45 s of reading alone, 45 s with the four A76 at full load, both without a pause
#   memory  10 s of nothing; 10 s of the disk alone; 20 s of the four A76 reading memory as fast as it goes, 20 s of them
#           computing as well; 20 s and 30 s of the same with the disk: no lighter than the engine's work, without the engine;
#           tells in three minutes whether the board's power and the link bear it. 10 s of nothing between two of them, and the
#           log has the moment when each begins: with a power meter at the supply one can tell what each of them takes
#   without the board alone, when it has failed under memory: nothing is asked of the Optane, which may be taken off; its place
#           takes a file of experts on the eMMC, and the four A55 compute as well: 10 s of nothing, 10 s of the eMMC alone, 20 s
#           of the four A76, 30 s and 30 s of everything at once. If the board bears this, the adapter with the Optane comes next
#   rests   60 s of both with the pauses that the engine's --cool makes, 30 s of short reads with the disk left alone between
# It writes nothing but the log in res-DATE-PART/, and changes: back: the mount; idle, even, memory, rests: the port's event
# counters, set to 0 through the driver's own debugfs file; without: nothing. No service or frequency is touched.
# Ends at once: any sensor at 85 C, MemAvailable below 1.5 GiB, the first new kernel line about nvme, pcie, mmc or an error.
# Exit: 0 done, 1 the disk or the link is not as it has to be, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2
PART=$1
MNT0=/mnt/repka-optane DEV0=/dev/nvme0n1p1 FILE=$MNT0/qwen4-r2.xs0 BYTES=14339997696
IDLE="idle:30 idle:30 idle:30 idle:30" EVEN="read:45 even:45" MEMORY="idle:10 read:10 mem:20 full:20 both:20 all:30" GAP=10 RESTS="rests:60:2:0.3 naps:30:0.15:0.35"
WITHOUT="idle:10 read:10 full:20 eight:30 eight:30" FILE1=/root/repka-llm-asm/model/qwen4-r2.xs1 BYTES1=5122359296
case $PART in back | check) WINDOW=240;; idle | even | rests) WINDOW=200;; memory) WINDOW=260;; without) WINDOW=220;; *) sed -n '2,20p' "$0"; exit 2;; esac
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="nvme0n1 mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)-$PART
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
export OUT SYS; LINK_OK=1; [ "$PART" = without ] && LINK_OK= DISKS=mmcblk0 FILE=$FILE1 BYTES=$BYTES1 MMC=mmc0 CLOCK=150000000
traps
say "window start, $PART, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3 fsck.ext4 mount
as_listed linkwin.sh guard.sh optane.py disktest.py burn xspack-arm64
echo "time step soc hottest sensor a76_khz optane avail_mib" > "$OUT/samples.txt"
if [ -n "$LINK_OK" ]; then
  link_says "at the start" clear
  [ "$LINKRC" = 0 ] || quit 1 "the link or the disk is not as it is after a boot (8 GT/s, MaxPayload 256): nothing more is done"
  disk_temp & DISKT=$!
fi
mmc_at_start
keeper & KEEPER=$!
taskset -cp 3 $$ > /dev/null 2>&1

[ "$PART" = back ] || [ "$PART" = check ] && timeout 60 python3 -I optane.py all 2>&1 | tail -n +2 | while read -r l; do say "$l"; done
if [ "$PART" = back ]; then
  if l=$(findmnt -n -o SOURCE,OPTIONS --mountpoint "$MNT0"); then quit 2 "$MNT0 is mounted already: $l: not touched"; fi
  if grep -q "^$DEV0 " "$PROC/mounts"; then quit 2 "$DEV0 is mounted already: not touched"; fi
  l=$(LC_ALL=C timeout 60 fsck.ext4 -f -n "$DEV0" 2>&1); rc=$?
  while read -r x; do say "  | $x"; done <<< "$l"
  [ $rc = 0 ] || quit 1 "fsck.ext4 -n: rc $rc: not mounted"
  mount -t ext4 -o ro,noatime "$DEV0" "$MNT0" || quit 1 "it cannot be mounted"
  say "mounted: $(findmnt -n -o SOURCE,OPTIONS --mountpoint "$MNT0")"
fi
[ -z "$LINK_OK" ] || on_disk "$MNT0" "$DEV0"
b=$(stat -c %s "$FILE" 2>/dev/null); [ "$b" = "$BYTES" ] || quit 2 "$FILE: ${b:-no file}, not $BYTES bytes"
case $PART in back | check)
  step check 120 200 0-7 taskset -c 4-7 ./xspack-arm64 --verify --xs0 "$FILE"
  quit 0 "the disk is back, its file is right";;
esac
[ "$PART" = idle ] && step idle 135 200 0-7 env CLEAR=1 python3 -I disktest.py "$FILE" $IDLE
[ "$PART" = even ] && step even 110 200 0-7 env CLEAR=1 python3 -I disktest.py "$FILE" $EVEN
[ "$PART" = memory ] && step memory 190 700 0-7 env CLEAR=1 GAP=$GAP python3 -I disktest.py "$FILE" $MEMORY
[ "$PART" = without ] && step without 160 700 0-7 env NO_LINK=1 GAP=$GAP python3 -I disktest.py "$FILE" $WITHOUT
[ "$PART" = rests ] && step rests 110 200 0-7 env CLEAR=1 python3 -I disktest.py "$FILE" $RESTS
quit 0 "$PART: done"
