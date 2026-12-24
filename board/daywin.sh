#!/bin/bash
# daywin.sh: a window on the Repka Pi 5: the everyday start (qwen4.sh with its qwen4.conf) goes through a day in some minutes:
# questions, a visitor who leaves while a long text is read, another service that Qwen4 has to give way to, a stop in the middle
# of reading (day.py, day.json). Run as root: nohup bash daywin.sh > nohup.out 2>&1 &
#
# Qwen4 is the service qwen4 here, as every day: MemoryMax=MEM of qwen4.conf, MemorySwapMax=0. day.py runs in a scope of its own
# under the guards of guard.sh: any sensor at 85 C, MemAvailable below 1.5 GiB, new kernel lines, the eMMC's clock and errors,
# the time limits. When one of them has something to say, day.py is told to end: it has the service stopped, and the engine ends
# by itself after the part of a prompt that it reads. No signal ever ends the engine, which may be in the middle of an NPU job.
# Of the board's services none is touched; the "other service" is a sleep of this window, qwen4-rival.service: one file in
# /run/systemd/system, which goes when the window ends, however it ends.
# Exit: 0 all as it has to be, 1 something was not, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time, 8 the
# disk's clock, 9 the engine still runs, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C.UTF-8
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2
MNT0=/mnt/repka-optane DEV0=/dev/nvme0n1p1 MNT1=/ DEV1=/dev/mmcblk0p1 WINDOW=1200 LIMIT=900 NPU= NPU_MIB=261 MMC= CLOCK= GENTLE=120 UNIT=qwen4 SYSTEMD=()
RIVAL=/run/systemd/system/qwen4-rival.service
. ./qwen4.conf || exit 2
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="nvme0n1 mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
off() { # is the service off?
  local t0=$SECONDS p
  systemctl "${SYSTEMD[@]}" is-active -q "${RIVAL##*/}" && { say "${RIVAL##*/} still runs: stopped"; systemctl "${SYSTEMD[@]}" stop "${RIVAL##*/}"; }
  systemctl "${SYSTEMD[@]}" is-active -q $UNIT || [ "$(systemctl "${SYSTEMD[@]}" show -p ActiveState --value $UNIT)" = deactivating ] || return 0
  p=$(cat "/sys/fs/cgroup$(systemctl "${SYSTEMD[@]}" show -p ControlGroup --value $UNIT)/cgroup.procs" 2>/dev/null | tr '\n' ' ')
  say "$UNIT still runs (PID $p): it is told to stop"
  systemctl "${SYSTEMD[@]}" stop --no-block $UNIT
  while systemctl "${SYSTEMD[@]}" show -p ActiveState --value $UNIT | grep -q -E '^(active|deactivating)$'; do
    [ $((SECONDS - t0)) -lt "$GENTLE" ] || { say "THE ENGINE STILL RUNS after $GENTLE s and is left alone, for the NPU's sake: PID $p"; return 1; }
    sleep 0.5
  done
  say "$UNIT has ended after $((SECONDS - t0)) s"
}
LAST=off
traps

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3 curl pgrep journalctl
as_listed daywin.sh guard.sh ${LINK_OK:+optane.py} day.py day.json qwen4.sh qwen4.conf chat.py chat.html serve.py "$(basename "${ENGINE:-asm-llm-xs}")"
on_disk "$MNT0" "$DEV0"
on_disk "$MNT1" "$DEV1"
mmc_at_start
[ "$(systemctl "${SYSTEMD[@]}" show -p ActiveState --value $UNIT)" = inactive ] || { LAST=; quit 2 "$UNIT runs already: not started"; }
link_says "at the start" ${LINK_OK:+clear}
[ -z "$LINK_OK" ] || [ "$LINKRC" = 0 ] || { LAST=; quit 2 "the Optane's link is not as after a boot (8 GT/s, MaxPayload 256): not started"; }
echo "time step soc hottest sensor a76_khz optane avail_mib" > "$OUT/samples.txt"
disk_temp & DISKT=$!
smart_says "at the start"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55
[ "${RIVALS##* }" = "${RIVAL##*/}" ] || quit 2 "the last one of RIVALS is not ${RIVAL##*/}: not started"
not_there "$RIVAL"
DROPPED="is not needed any more"
own "$RIVAL"
printf '[Unit]\nDescription=a sleep of daywin.sh\n[Service]\nExecStart=/usr/bin/sleep 900\n' > "$RIVAL" || quit 1 "$RIVAL cannot be written"
keeper & KEEPER=$!
step day $LIMIT $((MEM + ${NPU:+$NPU_MIB} + 0)) 0-7 python3 -I day.py day.json
say "the least memory that was free: $(awk '$2 == "day" && (m == "" || $NF < m) { m = $NF } END { print m }' "$OUT/samples.txt") MiB, the hottest sensor $(awk '$2 == "day" && $4 > m { m = $4 } END { print m }' "$OUT/samples.txt") C"
quit 0 "a day went as it has to"
