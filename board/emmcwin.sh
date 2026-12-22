#!/bin/bash
# emmcwin.sh: a window on the Repka Pi 5: does its eMMC bear what the engine asks of it? Run as root:
#   nohup bash emmcwin.sh > nohup.out 2>&1 &
# The eMMC reads 200 MB/s, but its controller then goes into recovery now and then ("mmc0: running CQE recovery"), and
# the system is on the same disk. The engine would read 8.9 GB of it once, when it starts, and 16 small rows a token.
# So this writes a file of 2 GiB of its own and reads it, one request at a time, from the gentlest load to the hardest:
#
#   write   the file, 50 MB/s at most, as the model's files would be written
#   rows    16 random pages of 4 KiB at once, 12 times a second, for 30 s: the n-gram table while the model answers
#   prompt  1600 pages at once, once a second, for 10 s: the table for prompts of 100 tokens
#   start   8.6 GB at 100 MB/s: what the engine reads when it starts, at the speed it would keep to
#   faster  4.3 GB at 150 MB/s
#   full    6.4 GB as fast as one request at a time goes
#
# The first new line of the kernel about mmc or nvme ends the step and the window, so the log says which load it was
# and after how many MB. The other guards: any sensor at 85 C, MemAvailable below 1.5 GiB, I/O errors, WARNING, BUG,
# Oops, the time limits. Every byte read is compared. The file must not exist before; it is removed at the end,
# however the window ends, KILL included; at least 6 GB stay free. Each step runs on the A55 in a scope of its own
# with MemoryMax=300M and MemorySwapMax=0. No service, frequency or setting is touched.
# Exit: 0 every load went without a word from the kernel, 1 a wrong byte or an error, 2 not started (the reason in the
# log), 3 the kernel's log, 5 memory, 6 temperature, 7 time, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

MNT=/ DEV=/dev/mmcblk0p1 FILE=/root/repka-llm-asm/emmc-probe.bin
MIB=2048 LEAVE=6000000000               # of the file; bytes that have to stay free
RATE=50 START=100 FASTER=150            # MB/s
T_ROWS=30 T_PROMPT=10                   # s
WINDOW=420 MEM=300                      # s, MiB
A55=0-3
PROGRAMS="emmcwin.sh guard.sh diskprobe.py"
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="mmcblk0 nvme0n1p1" DROPPED="was the probe"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
traps

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3
as_listed $PROGRAMS
on_disk "$MNT" "$DEV"
not_there "$FILE"
b=$(free_bytes "$MNT")
[ "$b" -ge $((MIB * 1048576 + LEAVE)) ] || quit 2 "$b bytes free on $MNT, the file takes $((MIB * 1048576)) and $LEAVE have to stay: not started"
say "$MNT: $DEV, $b bytes free"
echo "time step soc hottest sensor avail_mib" > "$OUT/samples.txt"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55
own "$FILE"
keeper & KEEPER=$!

probe() { local name=$1 limit=$2; shift 2; step "$name" "$limit" $MEM "$A55" python3 -I diskprobe.py "$@"; }
probe write $((MIB * 105 / 100 / RATE + 30)) write "$FILE" $MIB $RATE
probe rows $((T_ROWS + 15)) rows "$FILE" $T_ROWS 12 16
probe prompt $((T_PROMPT + 15)) rows "$FILE" $T_PROMPT 1 1600
probe start $((MIB * 4 * 105 / 100 / START + 30)) read "$FILE" 1024 1 $START 4
probe faster $((MIB * 2 * 105 / 100 / FASTER + 20)) read "$FILE" 1024 1 $FASTER 2
probe full 60 read "$FILE" 1024 1 0 3
say "-- every load went without a word from the kernel"
for f in write rows prompt start faster full; do say "$f: $(tail -n 1 "$OUT/$f.txt")"; done
