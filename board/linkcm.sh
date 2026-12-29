#!/bin/bash
# linkcm.sh look|short: do bursts of the A76 make errors on the PCIe links of a CM3588's Optanes, as they do on the Repka Pi 5?
# The same disks sit there in the board's own M.2 sockets, each on a port of its own, without an adapter and without a ribbon.
#   look    nothing is loaded: every Optane's port and link, its SMART log, the ports' counters, which disk would be read, which file
#   short   the Repka's bursts while one Optane is read: on all four A76, on CPUs 6-7, 4-5 and 5-7, with pauses (4 s) and the same work
#           without a pause (2 s), twice, the second time in the opposite order; then on CPUs 6 and 7 at 0.09 to 1.7 MHz, work and
#           nothing for as long, 0.5 s each, twice, the slowest first both times. Nothing faster: at 7 MHz the Repka's disk left the bus,
#           and one of these disks has the board's swap. When a port has counted 100 new Receiver Errors in one of the rhythms, the
#           faster ones are not run
# MNT in the environment: the mount whose disk is read, /mnt/optane-models unless told (or /mnt/optane-llm). FILE: the file of it that
# is read, the largest one unless told. It is read with O_DIRECT, as the engine reads its experts; a disk with swap is never read.
# Every Optane of the board is asked whether it answers before any port's registers are read; the counters are those of their ports
# alone, told port by port.
# It writes nothing but the log in res-DATE-PART/, mounts nothing, and changes one thing: the event counters of the Optanes' ports are
# set to 0 through the driver's own debugfs file. No service is touched, no frequency, no governor.
# Ends at once: any sensor at 85 C, MemAvailable below 4 GiB, the first new kernel line about nvme, pcie, mmc or an error.
# Exit: 0 done, 1 a disk or a link is not as it has to be, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2
PART=$1
MNT=${MNT:-/mnt/optane-models} DEVDIR=/dev FLOOR=4096 PAUSE=0.5 STOP_AT=100
SHORT="b.4567.m.s:4 b.4567.m.c:2 b.67.m.s:4 b.67.m.c:2 b.45.m.s:4 b.45.m.c:2 b.567.m.s:4 b.567.m.c:2"
SWEEP="b.67.m.y:0.5 b.67.m.t1410:0.5 b.67.m.t705:0.5 b.67.m.t282:0.5 b.67.m.t141:0.5 b.67.m.t75:0.5"
case $PART in look) WINDOW=60;; short) WINDOW=150;; *) sed -n '2,18p' "$0"; exit 2;; esac
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)-$PART
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
export OUT SYS; LINK_OK=1
back() { local w r=; for w in "$@"; do r="$w $r"; done; echo "$r"; }   # WORD...: in the opposite order
traps
say "window start, $PART, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3 find sort
as_listed linkcm.sh guard.sh optane.py disktest.py burn wave

# the Optanes of the board, and the one that is read
OPTANE_DEVS= DISKS=
for d in "$SYS"/class/nvme/nvme*; do
  [ -e "$d" ] || continue
  OPTANE_DEVS+="${OPTANE_DEVS:+ }$DEVDIR/${d##*/}" DISKS+="${DISKS:+ }${d##*/}n1"
  say "${d##*/}: $(rd "$d/model"), on $(readlink -f "$d/device" | tr / '\n' | grep '\.pcie$' || echo "NO PORT OF THE BOARD")"
done
[ -n "$OPTANE_DEVS" ] || quit 2 "no NVMe disk here"
SRC0=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$MNT") || quit 2 "$MNT is not a mount: not started"
SRC0=${SRC0%% *}
[[ $SRC0 =~ ^/dev/(nvme[0-9]+)n1(p[0-9]+)?$ ]] || quit 2 "$MNT is on $SRC0, not on an NVMe disk: not started"
READ=${BASH_REMATCH[1]}
grep -q "^/dev/${READ}n1" "$PROC/swaps" && quit 2 "$READ has swap: it is not read"
on_disk "$MNT" "$SRC0"
[ -n "$FILE" ] || FILE=$(timeout 30 find "$MNT" -xdev -type f -size +1G -printf '%s\t%p\n' 2>/dev/null | sort -n | tail -n 1 | cut -f2-)
[ -f "$FILE" ] && { [ "$(stat -c %m "$FILE")" = "$MNT" ] || [ -n "$XSW_TEST" ]; } || quit 2 "no file of more than 1 GiB on $MNT (FILE=${FILE:-none}): not started"
say "read: $FILE, $(stat -c %s "$FILE") bytes, on $READ ($SRC0 at $MNT); swap: $(awk 'NR > 1 { printf "%s ", $1 }' "$PROC/swaps")"
for p in policy0 policy4 policy6; do
  f=$SYS/devices/system/cpu/cpufreq/$p
  say "$p: governor $(rd "$f/scaling_governor"), now $(rd "$f/scaling_cur_freq") kHz, limits $(rd "$f/scaling_min_freq") to $(rd "$f/scaling_max_freq"), the highest $(rd "$f/cpuinfo_max_freq")"
done
export OPTANE_DEVS OPTANE_DEV=$DEVDIR/$READ
echo "time step soc hottest sensor a76_khz optane avail_mib" > "$OUT/samples.txt"
link_says "at the start" clear
[ "$LINKRC" = 0 ] || quit 1 "a link or a disk is not as it is after a boot (8 GT/s x1, one MaxPayload at both ends): nothing more is done"
disk_temp & DISKT=$!
keeper & KEEPER=$!
taskset -cp 3 $$ > /dev/null 2>&1

if [ "$PART" = look ]; then
  timeout 50 python3 -I optane.py all 2>&1 | tail -n +2 | while read -r l; do say "$l"; done
  quit 0 "look: done, nothing was loaded"
fi
step short 115 700 0-7 env CLEAR=1 GAP=$PAUSE STOP_AT=$STOP_AT python3 -I disktest.py "$FILE" $SHORT $(back $SHORT) $SWEEP $SWEEP
quit 0 "$PART: done"
