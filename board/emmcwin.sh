#!/bin/bash
# emmcwin.sh: a window on the Repka Pi 5: does its eMMC bear what the engine asks of it? Run as root:
#   nohup bash emmcwin.sh > nohup.out 2>&1 < /dev/null &
# The system is on this disk, and its controller goes into recovery now and then ("mmc0: running CQE recovery"). Two
# windows of this kind (22 and 23 December 2026) wrote 2 GB without a word from the kernel. Then they asked for 16 small
# pages at once, 12 times a second, and the recovery came after 11 and after 7 s. In the second one the controller was
# kept awake, so its sleep in the pauses is not the reason. Each recovery is an answer to a command that came with a
# wrong CRC (err_stats in /sys/kernel/debug/mmc0), at 200 MHz. So this window wants the disk at a lower clock, CLOCK.
# Who runs the board sets it before; the window only looks that it is so, before, during and after each step: when the
# kernel starts the disk anew, it goes back to 200 MHz. It writes and reads a file of 2 GiB of its own:
#
#   write   the file, 50 MB/s at most, as the model's files would be written
#   rows    16 random pages of 4 KiB at once, 12 times a second, for 180 s: the n-gram table while the model answers.
#           That is the load of both failures, 2160 times; they came at the 137th and at about the 90th
#   prompt  1600 pages at once, once a second, for 10 s: the table for prompts of 100 tokens
#   start   6.4 GB at 100 MB/s, requests of 1 MiB one at a time, past the page cache: the experts when the engine starts
#   dense   4.3 GB at 100 MB/s through the page cache, without reads ahead: its main file
#
# The first new line of the kernel about mmc or nvme ends the step and the window, so the log says which load it was
# and after how many MB; so does an error more in err_stats, or another clock. For each step the log has the clock, the
# wrong CRCs and how long the controller slept. The other guards: any sensor at 85 C, MemAvailable below 1.5 GiB, I/O
# errors, WARNING, BUG, Oops, the time limits. Every byte read is compared. The file must not exist before; it is
# removed at the end, however the window ends, KILL included; at least 6 GB stay free. Each step runs on the A55 in a
# scope of its own with MemoryMax=300M and MemorySwapMax=0. The log is on the same disk, as it was before. The window
# touches no service, no frequency and no setting.
# Exit: 0 every load went without a word from the kernel, 1 a wrong byte or an error, 2 not started (the reason in the
# log), 3 the kernel's log or its count of errors, 5 memory, 6 temperature, 7 time, 8 the disk's clock, 129 / 130 / 143
# stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

MNT=/ DEV=/dev/mmcblk0p1 FILE=/root/repka-llm-asm/emmc-probe.bin
MMC=mmc0 CLOCK=150000000                # the eMMC's controller, the clock it has to have, Hz
DEVICE=devices/platform/fe2e0000.mmc AWAKE=     # the same under /sys; AWAKE=$DEVICE: it does not sleep in this window
MIB=2048 LEAVE=6000000000               # of the file; bytes that have to stay free
RATE=50 START=100                       # MB/s
T_ROWS=180 T_PROMPT=10 PAGES=1600       # s, s, pages at once in the step prompt
WINDOW=480 MEM=300                      # s, MiB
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
mmc_at_start
not_there "$FILE"
b=$(free_bytes "$MNT")
[ "$b" -ge $((MIB * 1048576 + LEAVE)) ] || quit 2 "$b bytes free on $MNT, the file takes $((MIB * 1048576)) and $LEAVE have to stay: not started"
say "$MNT: $DEV, $b bytes free"
echo "time step soc hottest sensor a76_khz avail_mib" > "$OUT/samples.txt"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55
own "$FILE"
keeper & KEEPER=$!
SLEEPER=$SYS/$DEVICE/power/runtime_suspended_time
[ -n "$AWAKE" ] && stay_awake "$AWAKE"

probe() { local name=$1 limit=$2; shift 2; step "$name" "$limit" $MEM "$A55" python3 -I diskprobe.py "$@"; }
probe write $((MIB * 105 / 100 / RATE + 30)) write "$FILE" $MIB $RATE
probe rows $((T_ROWS + 15)) rows "$FILE" $T_ROWS 12 16
probe prompt $((T_PROMPT + 15)) rows "$FILE" $T_PROMPT 1 $PAGES
probe start $((MIB * 3 * 105 / 100 / START + 30)) read "$FILE" 1024 1 $START 3
probe dense $((MIB * 2 * 105 / 100 / START + 30)) cache "$FILE" 2 $START
say "-- every load went without a word from the kernel"
for f in write rows prompt start dense; do say "$f: $(tail -n 1 "$OUT/$f.txt")"; done
