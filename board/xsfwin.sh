#!/bin/bash
# xsfwin.sh: a window on the Repka Pi 5: the whole Qwen4 answers from its files on two disks (docs/DESIGN.ru.md). Its
# tokens and the logits after each prompt must be those of the same files on a board that holds them all in memory.
# Run as root: nohup bash xsfwin.sh > nohup.out 2>&1 &
#
# window.conf says what is where and what is run:
#   DENSE XS0 XS1     the model's files; SIZES="BYTES PATH ..." of every file: a window has written and compared them.
#                     Without XS0 the model is DENSE alone, all of it in memory
#   PLE               the n-gram table; nothing: the model has none
#   RUNS=(NAME ...)   the runs, one after another; run_NAME=(...) the options that only this run has; cpus_NAME: its CPUs
#                     in place of the four A76 (with --npu all eight: the A55 get the weights ready for it); engine_NAME:
#                     another build of the engine for this run, a file beside this script
#   ASK               the prompts and what has to come out (ask.py); ask_NAME: another file for this run
#   nologits_NAME     1: this run's answers are compared by their tokens alone, as in everyday work: for the logits the
#                     engine reads its whole output layer from the disk with every question
#   XSMEM KEEP        MiB for experts; how many of them stay in memory
#   LOAD_RATE         MB/s at most from the eMMC at the start; LOAD_BYTES: how many bytes that are
#   MEM ANSWERS CTX   MiB a run may take (mem_NAME: this run); seconds for its answers; the context's tokens
#   ROOM WAIT         a run is asked nothing unless so many MiB are free WAIT s after its load: the others are run, exit 10
#   AWAKE             the eMMC's controller under /sys, when it must not sleep while the window lasts (guard.sh);
#   AWAKE_FROM        only from this run on
#   FRESH             "RUN ...": before these runs the table's rows leave the page cache: every question is a new one again
#   MMC CLOCK         the eMMC's controller (mmc0) and the clock in Hz it has to keep (guard.sh)
#   EMMC_MAX          MB/s at which the eMMC may be read for 4 s (1.5 x LOAD_RATE); 0: no limit, the experts are on it
#   COPY              files that go when the window ends, however it ends: experts that were copied to the eMMC for it
#   WORN WORN_MMC WORN_MAX SPARE SPARE_FAST   for reading experts from a disk with known errors (guard.sh)
#   SWAP SWAP_MIB     a file whose contents are not needed any more: it is swap while the window lasts; MiB of it for a run
#   FIRST_WRONG       1: a run with a wrong answer is the last one
#   TALK TALK_HOST    a port and an address: nothing is asked here, the run is chat.py, a page to talk to the model, and
#   TALK_FOR          lasts so many seconds. The log has the number of tokens of what was said, not the words
#   NPU GENTLE        1: a run uses the NPU (run_NAME=(--npu ...)); the seconds the engine has to end by itself (guard.sh)
#   free_NAME         MiB of MemAvailable that the run before this one has to have left at its worst moment, else exit 10
#   LINK_OK           1: not started unless the Optane's PCIe link is as after a boot (8 GT/s, MaxPayload 256); the port's error
#                     counters start from 0, and the log has them after every run (optane.py, beside this script), and the
#                     disk's SMART log at the start and at the end; stopped when the disk has not answered for 15 s
#   MNT1 DEV1         where the second disk is mounted; nothing for MNT1: there is none, and instead of it
#   SRC NET NETARGS   another board, a directory here, and the files of that board which are seen there (netdisk.py)
# Every run is a process of the engine (ask.py starts and asks it) in a scope of its own, MemoryMax=MEM and
# MemorySwapMax=0, on the four A76, its reading threads on the A55. Nothing is written but the log and the outputs in
# res-DATE-TIME/. No service or frequency is touched, and no setting but those of AWAKE and SWAP. Guards: any sensor at 85 C,
# MemAvailable below 1.5 GiB, new kernel lines (anything of mmc or nvme, I/O errors, WARNING, BUG, Oops), the time
# limits, and the eMMC's own: read at more than 1.5 x LOAD_RATE for 4 s, as it would be if the dense file did not fit
# into MEM and came back page by page.
# With files of another board: two connections, which need an ssh agent for their start alone (the log says when it is
# not needed any more). One only looks, with the same guards over there; through the other the bytes come, no faster
# than NETARGS' --rate, each piece compared with its CRC-32. Nothing is written there. A connection that ends or hangs
# ends the run: every read gets an error after 10 s at most. The directory goes away with the window, however it ends.
# Exit: 0 every answer right, 1 another answer or an error, 2 not started, 3 the kernel's log, 4 the eMMC read too fast,
# 5 memory, 6 temperature, 7 time, 8 the other board or the disk's clock, 9 the engine still runs (NPU), 10 too little memory
# for a run (free_NAME, ROOM), 129 / 130 / 143 stopped by HUP / INT / TERM.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

A76=4-7 A55=0-3 ENGINE=./asm-llm-xs THREADS=4
MNT0=/mnt/repka-optane DEV0=/dev/nvme0n1p1 MNT1=/ DEV1=/dev/mmcblk0p1
MEM=12288 ANSWERS=200 CTX=2048 WINDOW=900 AWAKE= MMC= CLOCK=
SRC= SRC_FLOOR=512 NET= NETARGS=() NETFILES= EMMC_MAX= COPY= FIRST_WRONG=0 AWAKE_FROM= FRESH=
WORN= WORN_MMC= WORN_MAX=0 SPARE=0 SPARE_FAST=0 SWAP= SWAP_MIB=0 TALK= TALK_HOST=127.0.0.1 TALK_FOR=1800 NPU= GENTLE=60
ROOM= WAIT=20 LINK_OK=
RUNS=()
. ./window.conf || exit 2
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths and limits
EMMC_MAX=${EMMC_MAX:-$((LOAD_RATE * 3 / 2))}
DISKS="nvme0n1 mmcblk0"
OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
. ./guard.sh || exit 2
traps

say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
can_start python3
if [ -n "$TALK" ]; then ASKING="chat.py chat.html serve.py"; else ASKING="ask.py $ASK"; fi
for r in "${RUNS[@]}"; do more=ask_$r; ASKING+=" ${!more}"; more=engine_$r; ASKING+=" ${!more#./}"; done
as_listed xsfwin.sh guard.sh $ASKING window.conf "${ENGINE#./}" $NETFILES ${LINK_OK:+optane.py}
on_disk "$MNT0" "$DEV0"
[ -n "$MNT1" ] && on_disk "$MNT1" "$DEV1"
mmc_at_start
worn_says "at the start"
[ ${#RUNS[@]} -gt 0 ] || quit 2 "window.conf has no RUNS"
if [ -n "$NET" ]; then
  command -v ssh > /dev/null && command -v fusermount3 > /dev/null || quit 2 "no ssh or no fusermount3 here"
  ssh_way
  source_start
  net_on "${NETARGS[@]}"
  say "both connections to $SRC are up: the agent is not needed any more"
fi
set -- $SIZES
while [ $# -ge 2 ]; do
  b=$(stat -L -c %s "$2" 2>/dev/null)
  [ "$b" = "$1" ] || quit 2 "$2: ${b:-no file}, not $1 bytes: not started"
  shift 2
done
say "the files have the sizes of window.conf"
link_says "at the start" ${LINK_OK:+clear}
[ -z "$LINK_OK" ] || [ "$LINKRC" = 0 ] || quit 2 "the Optane's link is not as after a boot (8 GT/s, MaxPayload 256): not started"
echo "time step soc hottest sensor a76_khz optane avail_mib" > "$OUT/samples.txt"
disk_temp & DISKT=$!
smart_says "at the start"
taskset -cp 3 $$ > /dev/null 2>&1       # this script's own work on the last A55
DROPPED="is not needed any more"
[ -n "$COPY" ] && own $COPY
keeper & KEEPER=$!
[ -n "$AWAKE" ] && SLEEPER=$SYS/$AWAKE/power/runtime_suspended_time      # (each step says how long it slept)
[ -n "$AWAKE" ] && [ -z "$AWAKE_FROM" ] && stay_awake "$AWAKE"
[ -n "$SWAP" ] && swap_on "$SWAP"

AT= WAS= FAST=0 PEAK=0
emmc() { # with every look at the kernel's log: how fast the eMMC is read; what the run has in memory, into memory.txt
  local r now=${EPOCHREALTIME/./} v
  read -r r _ < <(sectors "${DISKS##* }")
  if [ -n "$AT" ] && [ $((now - AT)) -gt 500000 ]; then
    v=$(((r - WAS) * 512 / (now - AT)))         # bytes in a microsecond: MB/s
    [ $v -gt $PEAK ] && PEAK=$v
    if [ "$EMMC_MAX" -gt 0 ] && [ $v -gt "$EMMC_MAX" ]; then FAST=$((FAST + 1)); else FAST=0; fi
    [ $FAST -ge 2 ] && { WHY="the eMMC is read at $v MB/s, it should be $EMMC_MAX at most"; CODE=4; FAST=0; }
    AT=$now WAS=$r
  fi
  [ -n "$AT" ] || { AT=$now WAS=$r; }
  [ -n "$CG" ] && awk -v t="$EPOCHSECONDS" -v v="${v:-0}" '$1 ~ /^(anon|file|file_mapped|swapcached|workingset_refault_file|workingset_refault_anon|pswpin|pswpout)$/ { s = s " " $1 " " $2 }
    END { print t, "emmc_mb_s", v s }' "$CG/memory.stat" >> "$OUT/memory.txt" 2>/dev/null
}
also() { emmc; [ -n "$WHY" ] || net_look; [ -n "$WHY" ] || source_look; }
forget() { # FILE: its pages leave the page cache (only its own, and only those that nobody has mapped)
  say "$1: $(python3 -I -c 'import ctypes as c, os, sys
fd = os.open(sys.argv[1], os.O_RDONLY); n = os.fstat(fd).st_size; pages = -(-n // 4096)
C = c.CDLL(None, use_errno=True); C.mmap.restype = c.c_void_p
C.mmap.argtypes = [c.c_void_p, c.c_size_t, c.c_int, c.c_int, c.c_int, c.c_long]
def there():
    p, v = C.mmap(None, n, 1, 1, fd, 0), (c.c_ubyte * pages)()
    if p == c.c_void_p(-1).value or C.mincore(c.c_void_p(p), c.c_size_t(n), v): sys.exit("mincore: " + os.strerror(c.get_errno()))
    C.munmap(c.c_void_p(p), c.c_size_t(n)); return bytes(v).translate(bytes(i & 1 for i in range(256))).count(1) * 4096 / 1e6
was = there(); os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
print(f"{was:.1f} MB of it were in memory, {there():.1f} MB are now")' "$1" 2>&1 | tail -n 1)"
}
ALSO=also

[ -n "$TALK" ] && ANSWERS=$((TALK_FOR + 15))
LIMIT=$((LOAD_BYTES / 1000000 / LOAD_RATE * 110 / 100 + 20 + ANSWERS)) WRONG= DONE=0 BEFORE= FULL=
[ -n "$ROOM" ] && LIMIT=$((LIMIT + WAIT))
for r in "${RUNS[@]}"; do
  declare -n more="run_$r"
  ask=ask_$r; ask=${!ask:-$ASK}
  [ "$r" = "$AWAKE_FROM" ] && stay_awake "$AWAKE"
  case " $FRESH " in *" $r "*) forget "$PLE";; esac
  need=free_$r
  if [ -n "${!need}" ] && [ -n "$BEFORE" ]; then
    least=$(awk -v n="$BEFORE" '$2 == n && (m == "" || $NF < m) { m = $NF } END { print m + 0 }' "$OUT/samples.txt")
    say "$BEFORE left $least MiB at least, $r is run if that is ${!need} or more"
    [ "$least" -ge "${!need}" ] || quit 10 "$r is not run"
  fi
  BEFORE=$r
  mask=cpus_$r; mask=${!mask:-$A76} opts=(-t $THREADS)
  bin=engine_$r; bin=${!bin:-$ENGINE}
  [ -n "$XS0" ] && opts+=(--xs "$XS0" --xs2 "$XS1" --xs-mem "$XSMEM" --xs-keep "$KEEP" --load-rate "$LOAD_RATE" --xs-cpus "$A55")
  opts+=("${more[@]}")
  if [ -n "$TALK" ]; then
    DONE="12[45]"                       # timeout's, when the time is over: 124 from GNU, 125 from uutils (Ubuntu 25.10)
    run=(timeout ${NPU:+--foreground} -k 10 $((LIMIT - 15)) python3 -I chat.py --engine "$bin" --model "$DENSE" --name Qwen4-35B-A3B ${PLE:+--ple "$PLE"} --ctx $CTX --cpus "$mask"
      --host "$TALK_HOST" --port "$TALK" -- "${opts[@]}")
  else
    plain=nologits_$r                   # (not more: that is another name of run_$r)
    run=(env NOLOGITS="${!plain}" ROOM="$ROOM" WAIT="$WAIT" MEMINFO="$PROC/meminfo" python3 -I ask.py "$ask" "$OUT/logits.bin" "$mask" "$bin" -m "$DENSE" ${PLE:+--ple "$PLE"} -c $CTX "${opts[@]}")
  fi
  began=$SECONDS mem=mem_$r
  if [ -n "$ROOM" ]; then
    avail; [ "$AVAIL" -lt $((FLOOR + ${!mem:-$MEM})) ] && { say "$r: TOO LITTLE MEMORY for it: $AVAIL MiB, it may take ${!mem:-$MEM} and $FLOOR have to stay"; FULL+=" $r"; continue; }
  fi
  # (a wrong answer ends the run with rc 1, and the others are still worth their time)
  step "$r" $LIMIT "${!mem:-$MEM}" 0-7 bash -c '"$@"; echo "rc $?"' - "${run[@]}"
  if [ -n "$ROOM" ] && [ "$(tail -n 1 "$OUT/$r.txt")" = "rc 3" ]; then say "$r: TOO LITTLE MEMORY for it: it was asked nothing"; FULL+=" $r"; continue; fi
  [[ $(tail -n 1 "$OUT/$r.txt") =~ ^rc\ $DONE$ ]] && { [ -z "$TALK" ] || [ $((SECONDS - began)) -ge "$TALK_FOR" ]; } || WRONG+=" $r"
  worn_says "$r"
  link_says "$r"; [ -z "$LINK_OK" ] || [ "$LINKRC" = 0 ] || quit 3 "$r: the Optane or its link is not as at the start: no other run"
  say "$r: the eMMC was read at $PEAK MB/s at most; $(tail -n 1 "$OUT/memory.txt" 2>/dev/null | cut -d' ' -f4-)"
  net_told "$r"
  PEAK=0
  [ -n "$TALK" ] && [ -z "$WRONG" ] && quit 0 "the time to talk is over: $(grep -c '"POST /v1/.* 200 ' "$OUT/$r.txt") answers"
  [ -n "$WRONG" ] && [ "$FIRST_WRONG" = 1 ] && { say "a wrong answer: nothing more is run"; break; }
done
say "-- what came out"
for r in "${RUNS[@]}"; do [ -e "$OUT/$r.txt" ] && grep -a -h -E '^ask: |experts: |load   :|draft|mtp' "$OUT/$r.txt" | grep -v '^ask: tokens' | sed "s/^/$r: /" | while read -r l; do say "$l"; done; done
[ -z "$WRONG" ] || quit 1 "not as they have to be:$WRONG"
say "every answer is that of the board with 32 GB"
[ -z "$FULL" ] || quit 10 "too little memory for:$FULL"
