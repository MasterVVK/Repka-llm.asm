#!/bin/bash
# xspwin.sh: a window on the Repka Pi 5: writes files of the model (docs/DESIGN.ru.md) on one of its disks, straight
# from the board that has the originals. Run as root, with an ssh agent that may log in there (ssh -A):
#   nohup bash xspwin.sh > nohup.out 2>&1 < /dev/null &
# What goes where is in window.conf:
#   SRC                 the other board
#   MNT DEV DIR         the disk here: where it is mounted, its partition, the directory of the files
#   KIND=recipe         the dense file and the expert stores, by a recipe (scripts/xs_plan.py):
#     RECIPE MODEL OVERLAY    the recipe here; the model's file and its overlay (or nothing) there
#     FILES                   which of them, and their names: "dense=NAME xs0=NAME xs1=NAME"
#   KIND=files LIST     whole files by a list of filecopy.py
#   LEAVE VERIFY_RATE   bytes that have to stay free; MB/s at which the files are read back (0: no limit)
#   AWAKE               the disk's controller under /sys, when it must not sleep while the window lasts (guard.sh)
#
#   source  a connection to the other board that only looks: its sensors, memory and kernel lines
#   pack    another one, where the sender runs from memory (python3 -c and a memfd: no file is written there). It reads
#           what is needed, front to back, past the page cache, RATE MB/s at most, on the A55. The bytes come through
#           the pipe into the writer here, on the A55 too. xspack-arm64 compares each piece with the CRC-32 of the
#           recipe (made from another copy of the model), repacks it, compares the result with the CRC-32 that NumPy
#           has computed, and writes it; the header of a file goes in last. filecopy.py compares the sum of each file
#           on both boards; a file has the name NAME.part until verify has read it back
#   verify  everything is read back past the page cache and every sum compared
#
# The agent is needed only until both connections are up; the log says when. The files are removed, whatever ends the
# window early (a guard, a signal, a lost connection, KILL): only what verify has found right stays.
# Guards, on both boards: any sensor at 85 C, too little MemAvailable, new kernel lines (anything of mmc or nvme,
# I/O errors, WARNING, BUG, Oops); here also the time limits. Each program runs in a scope of its own with MemoryMax
# and MemorySwapMax=0. No service or frequency is touched, and no setting but that of AWAKE.
# Exit: 0 done, 1 a step failed, 2 not started (the reason in the log), 3 the kernel's log, 5 memory, 6 temperature,
# 7 time, 8 the other board does not answer, 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

A55=0,1,2,3
SRC_FLOOR=512                           # MiB: least MemAvailable of the other board
RATE=50 VERIFY_RATE=0 LEAVE=            # MB/s, MB/s, bytes
IO=1024                                 # KiB: the largest request to the disk, one at a time
MEM=700                                 # MiB: MemoryMax of a step
KIND= RECIPE= MODEL= OVERLAY= FILES= LIST= PACK_MAX= VERIFY_MAX= AWAKE=
. ./window.conf || exit 2
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
DISKS="${DEV##*/}"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log ALSO=source_look
. ./guard.sh || exit 2
SSH="ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$HERE/known_hosts -o GlobalKnownHostsFile=/dev/null"
SSH="$SSH -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o ForwardAgent=no -o ControlPath=none"
SSH="$SSH -c aes128-gcm@openssh.com"
traps

SEEN=0 SEEN_AT=0 UP=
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
    [ $((w - W0)) -gt 40000 ] && { UP=1; say "the bytes are coming: the agent is not needed any more"; }
  fi
}

# --- before anything is started ------------------------------------------------
say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start ssh
case $KIND in
  recipe) as_listed xspwin.sh xspcopy.sh guard.sh window.conf known_hosts xspack-arm64 xs_send.py "$RECIPE";;
  files) as_listed xspwin.sh xspcopy.sh guard.sh window.conf known_hosts filecopy.py "$LIST";;
  *) quit 2 "window.conf: KIND=$KIND";;
esac
on_disk "$MNT" "$DEV"
[ -d "$DIR" ] && [ "$(stat -c %d "$DIR")" = "$(stat -c %d "$MNT")" ] || quit 2 "$DIR is not a directory of $MNT: not started"
ALL=() PARTS=() OUTS= ONLY= SIZE=0       # the files, their unfinished names, xspack's options, bytes
if [ "$KIND" = recipe ]; then
  for f in $FILES; do
    k=${f%%=*} n=${f#*=}
    case $k in dense) at=96;; xs0) at=104;; xs1) at=112;; *) quit 2 "window.conf: FILES has $f";; esac
    b=$(od -An -t u8 -j $at -N 8 "$RECIPE" | tr -d ' ')
    [ "${b:-0}" -gt 0 ] || quit 2 "$RECIPE has no $k"
    ALL+=("$DIR/$n") OUTS+=" --$k $DIR/$n" ONLY+="${ONLY:+,}$k" SIZE=$((SIZE + b))
    say "$DIR/$n: $b bytes"
  done
else
  while read -r n b _; do
    [ -n "$n" ] && [ "${n#\#}" = "$n" ] || continue
    ALL+=("$DIR/$n") PARTS+=("$DIR/$n.part") SIZE=$((SIZE + b))
    say "$DIR/$n: $b bytes"
  done < "$LIST"
fi
[ "$SIZE" -gt 0 ] || quit 2 "window.conf names no files"
not_there "${ALL[@]}" "${PARTS[@]}"
b=$(free_bytes "$MNT")
[ "$b" -ge $((SIZE + ${LEAVE:-0} + 131072)) ] || quit 2 "$b bytes free on $MNT, the files take $SIZE and ${LEAVE:-0} have to stay: not started"
MB=$((SIZE / 1000000))
PACK_MAX=${PACK_MAX:-$((MB * 13 / 10 / RATE + 60))}
v=$VERIFY_RATE; [ "$v" -gt 0 ] || v=300
VERIFY_MAX=${VERIFY_MAX:-$((MB * 13 / 10 / v + 40))}
WINDOW=${WINDOW:-$((PACK_MAX + VERIFY_MAX + 60))}
say "$MNT: $DEV, $b bytes free, the files take $SIZE; at most $PACK_MAX s to write, $VERIFY_MAX s to read back"
: > "$OUT/source.txt"
{ cat guard.sh; echo "FLOOR=$SRC_FLOOR; watch_board"; } | $SSH "$SRC" 'exec bash -s' >> "$OUT/source.txt" 2>&1 &
WATCH=$!
for ((i = 0; i < 60; i++)); do [ -s "$OUT/source.txt" ] && break; kill -0 $WATCH 2>/dev/null || break; sleep 0.25; done
l=$(tail -n 1 "$OUT/source.txt")
case $l in "OK "*) say "$SRC: ${l#OK }";; *) quit 8 "$SRC: ${l:-no answer}: not started";; esac
SEEN_AT=$SECONDS
echo "time step soc hottest sensor avail_mib" > "$OUT/samples.txt"
taskset -cp "${A55##*,}" $$ > /dev/null 2>&1    # this script's own work on the last A55

# --- the steps -------------------------------------------------------------------
read -r _ W0 < <(sectors "${DEV##*/}")
own "${ALL[@]}" "${PARTS[@]}"           # from here on the files are this window's
keeper & KEEPER=$!
[ -n "$AWAKE" ] && stay_awake "$AWAKE"
export SRC KIND RECIPE MODEL OVERLAY LIST DIR OUTS ONLY RATE IO LEAVE SSH
step pack "$PACK_MAX" $MEM "$A55" bash ./xspcopy.sh
if [ "$KIND" = recipe ]; then
  v=; [ "$VERIFY_RATE" -gt 0 ] && v="--rate $VERIFY_RATE"
  step verify "$VERIFY_MAX" $MEM "$A55" ./xspack-arm64 --verify --recipe "$RECIPE" $OUTS $v ${IO:+--io $IO}
else
  step verify "$VERIFY_MAX" $MEM "$A55" python3 -I filecopy.py "$LIST" check "$DIR" "$VERIFY_RATE"
fi
b=0; for f in "${ALL[@]}"; do b=$((b + $(stat -c %s "$f" 2>/dev/null || echo 0))); done
[ $b = $SIZE ] || quit 1 "the files have $b bytes, not $SIZE"
theirs                                  # they are right: they stay
say "all steps done: ${ALL[*]}, $SIZE bytes, every sum right; $(free_bytes "$MNT") bytes free on $MNT"
