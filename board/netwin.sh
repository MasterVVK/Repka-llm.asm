#!/bin/bash
# netwin.sh: a short window on the Repka Pi 5 before xsfwin.sh runs the whole model with files of another board: is the way
# there open, does the engine's repack give the right bytes on this board, how fast do they come? Run as root by
# start_xspwin.sh, which lends it an ssh agent for the start:
#   nohup bash netwin.sh > nohup.out 2>&1 < /dev/null &
# window.conf is that of xsfwin.sh (SRC NET NETARGS NETFILES); PROBE: what netprobe.py reads. One step, on the A55:
#   read   the first MB of the dense file and of xs1, a little of the others, then 16 random pages of the table at once, as
#          for each token, 12 times a second and as fast as they come
# Every piece is compared with its CRC-32. Nothing is written on either board but the log here; the engine does not run,
# no service has to stop. Guards on both boards as in xsfwin.sh; the directory goes away with the window.
# Exit: 0 all right, 1 a read failed, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time, 8 the other
# board, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

A55=0-3 WINDOW=300 LIMIT=150 MEM=700
SRC= SRC_FLOOR=512 NET= NETARGS=() NETFILES= PROBE=()
. ./window.conf || exit 2
WINDOW=300 MEM=700                      # (window.conf has those of the whole model)
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="nvme0n1 mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
traps

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3 ssh fusermount3
as_listed netwin.sh guard.sh netprobe.py window.conf $NETFILES
[ -n "$NET" ] || quit 2 "window.conf has no NET"
echo "time step soc hottest sensor a76_khz avail_mib" > "$OUT/samples.txt"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55
ssh_way
source_start
net_on "${NETARGS[@]}"
say "both connections to $SRC are up: the agent is not needed any more"
keeper & KEEPER=$!
also() { net_look; [ -n "$WHY" ] || source_look; }
ALSO=also
cpu() { local a; read -r -a a < "$PROC/$NETPID/stat" 2>/dev/null; echo $(((${a[13]:-0} + ${a[14]:-0} + ${a[15]:-0} + ${a[16]:-0}) * 10)); }   # ms of netdisk.py
c=$(cpu)
step read $LIMIT $MEM "$A55" python3 -I netprobe.py "$NET" "${PROBE[@]}"
say "netdisk.py used $(($(cpu) - c)) ms of a CPU; $(sed -n 's/^VmRSS:[[:space:]]*//p' "/proc/$NETPID/status" 2>/dev/null) of memory"
net_told read
say "everything came as it has to be"
