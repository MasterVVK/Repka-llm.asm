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
#   cause   what makes the link's errors, when only the engine on four A76 has them: twice 40 s of each, in turn, the disk
#           steady: core (the four A76 compute from their L1 caches, as much as a core can), corepulse (they do it and
#           sleep in turn, together), core57 and corepulse57 (both on CPUs 5-7 only). Read off by README.ru.md, written before the first run
#   steps   which cores, which rhythm and which phase of the bursts make the errors: 21 kinds of them (disktest.py: b.CPUS.PERIOD.WAIT),
#           4 s each, twice, the second time in the opposite order; README.ru.md has the rules by which it is read off
#   short   in two minutes, for each setting of the link or of the board that is tried: bursts (6 s) and the same work without a pause
#           (3 s) on all four A76, on CPUs 6-7, 4-5 and 5-7, twice, the second time in the opposite order
#   speeds  only by the owner's word: the bursts with CPUs 6 and 7 at 2256, 2016, 1800, 1608 and 1416 MHz at most, twice, the second time
#           in the opposite order. Changes scaling_max_freq of policy6 and puts it back after each of them, however the window ends
# It writes nothing but the log in res-DATE-PART/, and changes: back: the mount; idle, even, memory, rests, cause, steps, short: the port's event
# counters, set to 0 through the driver's own debugfs file; without: nothing. No service is touched,
# and no frequency but by speeds.
# Ends at once: any sensor at 85 C, MemAvailable below 1.5 GiB, the first new kernel line about nvme, pcie, mmc or an error.
# Exit: 0 done, 1 the disk or the link is not as it has to be, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2
PART=$1
MNT0=/mnt/repka-optane DEV0=/dev/nvme0n1p1 FILE=$MNT0/qwen4-r2.xs0 BYTES=14339997696
IDLE="idle:30 idle:30 idle:30 idle:30" EVEN="read:45 even:45" MEMORY="idle:10 read:10 mem:20 full:20 both:20 all:30" GAP=10 RESTS="rests:60:2:0.3 naps:30:0.15:0.35"
WITHOUT="idle:10 read:10 full:20 eight:30 eight:30" FILE1=/root/repka-llm-asm/model/qwen4-r2.xs1 BYTES1=5122359296
STEPS="b.4567.m.s:4 b.45.m.s:4 b.67.m.s:4 b.6.m.s:4 b.7.m.s:4 b.457.m.s:4 b.67.0.s:4 b.67.1.s:4 b.67.2.s:4 b.67.3.s:4 b.67.4.s:4 b.67.5.s:4 b.67.6.s:4 b.67.8.s:4 b.67.m.y:4 b.67.m.o:4 b.4567.m.y:4 b.4567.m.o:4 b.4567.m.g:4 q.67.m.s:4 b.67.m.c:4"
SHORT="b.4567.m.s:6 b.4567.m.c:3 b.67.m.s:6 b.67.m.c:3 b.45.m.s:6 b.45.m.c:3 b.567.m.s:6 b.567.m.c:3" SPEEDS="2256000 2016000 1800000 1608000 1416000" SPEED="b.67.m.s:4 b.4567.m.s:4" PAUSE=0.5
CAUSE="corepulse:40 core57:40 corepulse57:40 core:40 corepulse:40 core57:40 corepulse57:40 core:40"
case $PART in back | check) WINDOW=240;; idle | even | rests) WINDOW=200;; memory) WINDOW=260;; without) WINDOW=220;;
  cause) WINDOW=520;; steps) WINDOW=440;; short) WINDOW=200;; speeds) WINDOW=540;; *) sed -n '2,34p' "$0"; exit 2;; esac
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="nvme0n1 mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)-$PART
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
back() { local w r=; for w in "$@"; do r="$w $r"; done; echo "$r"; }   # WORD...: in the opposite order
export OUT SYS; LINK_OK=1 FAST_CORES=policy6; [ "$PART" = without ] && LINK_OK= DISKS=mmcblk0 FILE=$FILE1 BYTES=$BYTES1 MMC=mmc0 CLOCK=150000000
traps
say "window start, $PART, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3 fsck.ext4 mount
as_listed linkwin.sh guard.sh optane.py disktest.py burn wave xspack-arm64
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
[ "$PART" = cause ] && step cause 440 700 0-7 env CLEAR=1 GAP=$GAP python3 -I disktest.py "$FILE" $CAUSE
[ "$PART" = steps ] && step steps 380 700 0-7 env CLEAR=1 GAP=$PAUSE python3 -I disktest.py "$FILE" $STEPS $(back $STEPS)
[ "$PART" = short ] && step short 150 700 0-7 env CLEAR=1 GAP=$PAUSE python3 -I disktest.py "$FILE" $SHORT $(back $SHORT)
if [ "$PART" = speeds ]; then
  n=0
  for k in $SPEEDS $(back $SPEEDS); do
    n=$((n + 1)) f=$SYS/devices/system/cpu/cpufreq/$FAST_CORES/scaling_max_freq
    [ "$k" = "$(rd "${f%/*}/cpuinfo_max_freq")" ] || speed_limit "$k"
    step "speed$n-$((k / 1000))" 45 700 0-7 env CLEAR=1 GAP=$PAUSE python3 -I disktest.py "$FILE" $SPEED
    [ "$(rd "$f")" = "$k" ] || quit 9 "$f was $(rd "$f") at the end, not $k: nothing more is run"
    speed_back || quit 9 "the speed of CPUs 6 and 7 is not what it was: nothing more is run"
  done
fi
quit 0 "$PART: done"
