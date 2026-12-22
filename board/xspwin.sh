#!/bin/bash
# xspwin.sh: a window on the Repka Pi 5: writes the expert store of its Optane (docs/DESIGN.ru.md), up to 14.3 GB,
# straight from the board that has the model's file. Run as root, with an ssh agent that may log in there
# (ssh -A): bash xspwin.sh. The settings are in window.conf.
#
#   source  a connection to the other board (SRC) that only looks: its sensors, memory and kernel lines
#   pack    another one, where xs_send.py runs from memory (python3 -c and a memfd: no file is written there). It
#           reads the experts' rows, front to back, past the page cache, RATE MB/s at most, on the A55. They come
#           through the pipe into xspack-arm64 here, on the A55 too, which compares each piece with the CRC-32 of
#           the recipe (made from another copy of the model), repacks it, compares the result with the CRC-32
#           that NumPy has computed, and writes it. The file's header goes in last.
#   verify  the whole file is read back past the page cache and every sum compared
#
# The agent is needed only until both connections are up; the log says when. The file is removed, whatever ends the
# window early (a guard, a signal, a lost connection, KILL): only a file that verify has found right stays.
# Guards, on both boards: any sensor at 85 C, too little MemAvailable, new kernel lines (anything of mmc or nvme,
# I/O errors, WARNING, BUG, Oops); here also the time limits. Each program runs in a scope of its own with MemoryMax
# and MemorySwapMax=0. No service, frequency or setting is touched.
# Exit: 0 done, 1 a step failed, 2 not started (the reason in the log), 3 the kernel's log, 5 memory, 6 temperature,
# 7 time, 8 the other board does not answer, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

MNT=/mnt/repka-optane DEV=/dev/nvme0n1p1
A55=0,1,2,3
SRC_FLOOR=512                           # MiB: least MemAvailable of the other board
RATE=50                                 # MB/s
PACK_MAX=600 VERIFY_MAX=120 WINDOW=780  # s
MEM=700                                 # MiB: MemoryMax of a step
PROGRAMS="xspwin.sh xspcopy.sh guard.sh xspack-arm64 xs_send.py window.conf known_hosts"
. ./window.conf || exit 2               # SRC, MODEL, RECIPE, NAME: the other board, its file, the recipe, the store's name
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
FILE=$MNT/$NAME DISKS="${DEV##*/} mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log ALSO=source_look
. ./guard.sh || exit 2
export SRC MODEL RECIPE FILE RATE HERE
SSH="ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$HERE/known_hosts -o GlobalKnownHostsFile=/dev/null"
SSH="$SSH -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o ForwardAgent=no -o ControlPath=none"
export SSH="$SSH -c aes128-gcm@openssh.com"

MADE=0 KEEPER= WATCH= SEEN=0 SEEN_AT=0 UP=
drop_file() { # removes the file this window made, only it, by its exact path
  [ "$MADE" = 1 ] || return 0
  rm -f -- "$FILE"
  if [ -e "$FILE" ] || [ -L "$FILE" ]; then say "$FILE IS STILL THERE: remove it by hand"; return 1; fi
  MADE=0; rm -f "$OUT/made"
  say "$FILE is not finished: removed"
}
the_end() {
  local rc=$?
  trap '' INT TERM HUP
  stop_step
  drop_file || rc=1
  if [ -n "$WATCH" ]; then              # (a connection that hangs does not hold the window)
    kill "$WATCH" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$WATCH" 2>/dev/null || break; sleep 0.2; done
    kill -KILL "$WATCH" 2>/dev/null; wait "$WATCH" 2>/dev/null
  fi
  [ -n "$KEEPER" ] && kill -KILL "$KEEPER" 2>/dev/null
  say "window over in $SECONDS s, exit code $rc; results in $OUT"
  exit "$rc"
}
trap the_end EXIT
trap '' PIPE                            # the terminal gone: goes on to the end
trap 'say "stopped by INT"; exit 130' INT
trap 'say "stopped by TERM"; exit 143' TERM
trap 'say "stopped by HUP"; exit 129' HUP
keeper() { # the script killed outright (KILL): its trap does not run, so this ends the step and removes the file
  trap '' INT TERM HUP
  while kill -0 $$ 2>/dev/null; do sleep 1; done
  local p g i
  read -r p g < "$OUT/step.pid" 2>/dev/null
  if [ -n "$g" ] && [ -r "$g/cgroup.procs" ]; then for i in $(cat "$g/cgroup.procs"); do kill -KILL "$i" 2>/dev/null; done; fi
  [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  kill "$1" 2>/dev/null
  if [ -e "$OUT/made" ]; then
    rm -f -- "$FILE"
    if [ -e "$FILE" ]; then echo "the script was killed; $FILE IS STILL THERE"; else echo "the script was killed; $FILE is not finished: removed"; fi >> "$LOG"
  fi
}
source_look() { # with every full look of the guards: the last word of the other board
  local l n w
  l=$(tail -n 1 "$OUT/source.txt" 2>/dev/null); n=$(stat -c %s "$OUT/source.txt" 2>/dev/null)
  case $l in
    "BAD "*) WHY="$SRC: ${l#BAD }"; CODE=3; return;;
  esac
  if ! kill -0 "$WATCH" 2>/dev/null; then WHY="the connection to $SRC has ended: $l"; CODE=8; return; fi
  if [ "$n" != "$SEEN" ]; then SEEN=$n SEEN_AT=$SECONDS
  elif [ $((SECONDS - SEEN_AT)) -ge 12 ]; then WHY="no word from $SRC for 12 s"; CODE=8; return; fi
  if [ -z "$UP" ] && [ -n "$W0" ]; then # the stream runs: both connections are up
    read -r _ w < <(sectors "${DEV##*/}")
    [ $((w - W0)) -gt 40000 ] && { UP=1; say "the pieces are coming: the agent is not needed any more"; }
  fi
}
free_mib() { local b; b=$(findmnt -n -b -o AVAIL --mountpoint "$MNT" 2>/dev/null); b=${b//[^0-9]/}; echo $(( ${b:-0} / 1048576 )); }

# --- before anything is started ------------------------------------------------
say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
[ "$EUID" = 0 ] || [ -n "$XSW_TEST" ] || quit 2 "not root: systemd-run and dmesg need it"
for f in systemd-run taskset dmesg findmnt mountpoint md5sum awk sed grep ssh tail stat; do command -v $f > /dev/null || quit 2 "no $f here"; done
[ -r md5sums.txt ] || quit 2 "no md5sums.txt"
for f in $PROGRAMS "$RECIPE"; do
  want=$(awk -v f="$f" '$2 == f { print $1 }' md5sums.txt); have=$(md5sum "$f" 2>/dev/null); have=${have%% *}
  [ -n "$want" ] && [ "$want" = "$have" ] || quit 2 "md5 of $f: ${have:-no file}, md5sums.txt has ${want:-none}: not started"
done
say "md5 of $PROGRAMS $RECIPE: as in md5sums.txt"
[ -n "$SOCZ" ] || quit 2 "no soc-thermal sensor"
klog && [ -n "$KT" ] || quit 2 "dmesg cannot be read or has no time stamps"
say "the kernel's log is watched from [$KT] on"
if [ -e "$FILE" ] || [ -L "$FILE" ]; then quit 2 "$FILE exists already: not touched, not started"; fi
src=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$MNT") || src="nothing"
if [ "${src%% *}" != "$DEV" ] || [ "$(wc -l <<< "$src")" != 1 ]; then quit 2 "$MNT has $src mounted, not $DEV alone: not started"; fi
d=$(mountpoint -d "$MNT" 2>/dev/null)   # and by the device's number
[ -n "$d" ] && [ "$d" = "$(rd "$SYS/class/block/${DEV##*/}/dev")" ] || quit 2 "$MNT is on device ${d:-unknown}, $DEV is $(rd "$SYS/class/block/${DEV##*/}/dev"): not started"
size=$(od -An -t u8 -j 104 -N 8 "$RECIPE" | tr -d ' ')          # of xs0, by the recipe
[ "${size:-0}" -gt 0 ] || quit 2 "$RECIPE has no xs0"
b=$(findmnt -n -b -o AVAIL --mountpoint "$MNT"); b=${b//[^0-9]/}
[ "${b:-0}" -ge $((size + 131072)) ] || quit 2 "$b bytes free on $MNT, the store takes $size: not started"
say "$MNT: $src, $(free_mib) MiB free; the store $NAME takes $size bytes"
: > "$OUT/source.txt"
{ cat guard.sh; echo "FLOOR=$SRC_FLOOR; watch_board"; } | $SSH "$SRC" 'exec bash -s' >> "$OUT/source.txt" 2>&1 &
WATCH=$!
for ((i = 0; i < 60; i++)); do [ -s "$OUT/source.txt" ] && break; kill -0 $WATCH 2>/dev/null || break; sleep 0.25; done
l=$(tail -n 1 "$OUT/source.txt")
case $l in "OK "*) say "$SRC: ${l#OK }";; *) quit 8 "$SRC: ${l:-no answer}: not started";; esac
SEEN_AT=$SECONDS
echo "time step soc hottest sensor avail_mib" > "$OUT/samples.txt"
taskset -cp "${A55##*,}" $$ > /dev/null 2>&1    # this script's own work on the last A55
keeper $WATCH & KEEPER=$!

# --- the steps -------------------------------------------------------------------
read -r _ W0 < <(sectors "${DEV##*/}")
MADE=1; touch "$OUT/made"               # from here on the file is this window's
step pack $PACK_MAX $MEM "$A55" bash ./xspcopy.sh
step verify $VERIFY_MAX $MEM "$A55" ./xspack-arm64 --verify --recipe "$RECIPE" --xs0 "$FILE"
[ "$(stat -c %s "$FILE")" = "$size" ] || quit 1 "$FILE has $(stat -c %s "$FILE") bytes, not $size"
MADE=0; rm -f "$OUT/made"               # it is right: it stays
say "all steps done: $FILE, $size bytes, every sum right; $(free_mib) MiB free on $MNT"
