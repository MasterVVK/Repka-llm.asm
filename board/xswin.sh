#!/bin/bash
# xswin.sh: a window on the Repka Pi 5: how fast experts are read from the Optane (xsbench) and how fast the
# memory is read (bwprobe). Both are static AArch64 programs. Run as root from any directory: bash xswin.sh
# It makes a file of 2 GB of its own on the Optane (xsw1-probe.bin: real O_DIRECT writes, every u64 is its
# offset), reads it with O_DIRECT, and removes it whatever happens. On the disk of this directory it writes
# only the log and the programs' output (res-DATE-TIME/, some 100 KB).
#
# Steps, each a program in a scope of its own (systemd-run --scope, MemoryMax=1900M, MemorySwapMax=0) with a
# time limit:
#   gen     writes the file; its speed
#   check   reads every expert of it and compares every byte; then 100 single misses the same way
#   disk    throughput with 1, 2, 4 readers on the A55 and 2 on the A76; latency of single misses with the
#           same readers, and with 2 that poll the queue instead of sleeping
#   huge    2 readers into MAP_HUGETLB pages; says so when the kernel has none (nothing is configured)
#   mem     the memory load of decode on the four A76 alone, with 1, 2, 4 readers, with single misses, alone
#   bw      bwprobe on 4 KiB pages (the kernel has no transparent huge pages): the patterns of the CM3588's
#           window, and the A55 alone
# Before a step: the SoC at 66 C or below (waits at most 90 s), memory for it, time left for its limit.
# Every 0.5 s while it runs: any sensor at 85 C, MemAvailable below 1.5 GiB, its time limit; every 2 s and
# after it: new kernel lines (WARNING, BUG, Oops, Call trace, I/O errors, anything of mmc or nvme). Each of
# them ends the program (by its PID) and the window. The window takes at most 420 s.
# Exit: 0 done, 1 a step failed, 2 not started (the reason in the log), 3 the kernel's log, 5 memory,
# 6 temperature, 7 time, 129 / 130 / 143 stopped by HUP / INT / TERM.
# Nothing is configured: no frequencies, governors, sysctl, drop_caches; no service is touched.
export LC_ALL=C LANGUAGE=C
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$HERE" || exit 2

MNT=/mnt/repka-optane                   # the Optane's partition and where it is mounted
DEV=/dev/nvme0n1p1
MIB=1907                                # of the file: 2.0 GB, 1052 experts
A55=0,1,2,3 A76=4,5,6,7
MS=4000                                 # of each run of xsbench
BWMIB=1536 BWMS=400 MEMMIB=1024 SLOTS=128
SYS=/sys PROC=/proc
T_START=66 T_STOP=85 COOL_MAX=90        # C, C, s
FLOOR=1536 LIMIT=1900                   # MiB: least MemAvailable, MemoryMax of a step
WINDOW=420                              # s
FILES="bwprobe xsbench xswin.sh README.ru.md"
if [ -n "$XSW_TEST" ]; then . "$XSW_TEST"; fi   # tests: other paths, sizes and limits
FILE=$MNT/xsw1-probe.bin

OUT=$HERE/res-$(date -u +%Y%m%d-%H%M%S)
mkdir "$OUT" || exit 2
LOG=$OUT/window.log
TL=${TL:-}
PID= MADE=0 KEEPER= KT= KC=0 KNEW= WHY= CODE=0

say() { local l; l="$(date -u +%T) $*"; echo "$l" >> "$LOG"; echo "$l" 2>/dev/null; }
quit() { say "$2"; exit "$1"; }

# --- the end, whatever the reason ---------------------------------------------
stop_step() { # ends the program of the step, by its PID
  [ -n "$PID" ] || return 0
  kill -TERM "$PID" 2>/dev/null
  gone 10 || { kill -KILL "$PID" 2>/dev/null; gone 50; }
  if kill -0 "$PID" 2>/dev/null; then  # in the kernel, waiting for the disk: no signal ends that
    say "PID $PID does not end: $(sed -n 's/^State:[[:space:]]*//p' "/proc/$PID/status" 2>/dev/null)"
  else
    wait "$PID" 2>/dev/null
  fi
  PID=; rm -f "$OUT/step.pid"
}
gone() { # N: waits N times 0.2 s for the program to end
  local i
  for ((i = 0; i < $1; i++)); do kill -0 "$PID" 2>/dev/null || return 0; sleep 0.2; done
  return 1
}
drop_file() { # removes the file this window made, only it, by its exact path
  [ "$MADE" = 1 ] || return 0
  rm -f -- "$FILE"
  if [ -e "$FILE" ] || [ -L "$FILE" ]; then say "$FILE IS STILL THERE: remove it by hand"; return 1; fi
  MADE=0; rm -f "$OUT/made"
  say "$FILE removed and gone; free on $MNT: $(free_mib) MiB"
}
the_end() {
  local rc=$?
  trap '' INT TERM HUP
  stop_step
  drop_file || rc=1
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
  local p; p=$(cat "$OUT/step.pid" 2>/dev/null)
  [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  if [ -e "$OUT/made" ]; then
    rm -f -- "$FILE"
    if [ -e "$FILE" ]; then echo "the script was killed; $FILE IS STILL THERE"; else echo "the script was killed; $FILE removed and gone"; fi >> "$LOG"
  fi
}

# --- what the guards read (without other programs, but for dmesg) ---------------
free_mib() { local b; b=$(findmnt -n -b -o AVAIL --mountpoint "$MNT" 2>/dev/null); b=${b//[^0-9]/}; echo $(( ${b:-0} / 1048576 )); }
avail() { # AVAIL = MemAvailable in MiB
  local k v _; AVAIL=0
  while read -r k v _; do [ "$k" = MemAvailable: ] && { AVAIL=$((v / 1024)); break; }; done < "$PROC/meminfo"
}
ZONES=() SOCZ=
for z in "$SYS"/class/thermal/thermal_zone*; do
  [ -r "$z/temp" ] || continue
  ZONES+=("$z"); read -r t < "$z/type"
  [ "$t" = soc-thermal ] && SOCZ=$z
done
temps() { # SOC, HOT (the hottest sensor) in C, HOTZ its name; SOC empty when it cannot be read
  local z t; SOC= HOT=0 HOTZ=
  { read -r t < "$SOCZ/temp"; } 2>/dev/null && [ -n "$t" ] && SOC=$((t / 1000))
  for z in "${ZONES[@]}"; do
    t=; { read -r t < "$z/temp"; } 2>/dev/null
    [ -n "$t" ] && [ $((t / 1000)) -gt $HOT ] && { HOT=$((t / 1000)); HOTZ=$z; }
  done
  [ -n "$HOTZ" ] && read -r HOTZ < "$HOTZ/type"
}
klog() { # KNEW = the kernel's lines since the last look, by their time stamps
  local snap; KNEW=
  snap=$(dmesg 2>/dev/null) || return 1
  [ -n "$KT" ] && KNEW=$(awk -v t="$KT" -v c="$KC" '
    match($0, /^\[ *[0-9]+\.[0-9]+\]/) { s = substr($0, 2, RLENGTH - 2) + 0; on = 1 }
    on && (s > t + 0 || (s == t + 0 && ++same > c + 0))' <<< "$snap")
  local kt kc
  read -r kt kc < <(awk 'match($0, /^\[ *[0-9]+\.[0-9]+\]/) { s = substr($0, 2, RLENGTH - 2); sub(/^ */, "", s) }
    s != "" { if (s == l) n++; else { l = s; n = 1 } } END { print l, n + 0 }' <<< "$snap")
  [ "${kc:-0}" -gt 0 ] && { KT=$kt; KC=$kc; }
  [ -n "$KNEW" ] && sed 's/^/kernel: /' <<< "$KNEW" >> "$LOG"
  return 0
}
kbad() { # those of KNEW that end the window
  grep -E '\b(WARNING|BUG|Oops)\b|[Cc]all [Tt]race|I/O error|EXT4-fs (error|warning)|Internal error|Unable to handle|SError|lockup|blocked for more than|detected stall|[Oo]ut of memory|oom-kill|page allocation failure|Bus Error|AER:' <<< "$KNEW"
  grep -iE 'mmc|nvme' <<< "$KNEW" | grep -vE 'EXT4-fs \([^)]*\): (mounted|unmounting|re-mounted)|I/O error|EXT4-fs (error|warning)|Bus Error|AER:'
}
look() { # one look of the guards; WHY and CODE when the step has to end; $1: also at the kernel's log
  temps
  if [ -z "$SOC" ]; then WHY="the SoC's sensor cannot be read"; CODE=6; return; fi
  if [ "$HOT" -ge $T_STOP ]; then WHY="$HOTZ at $HOT C (the limit is $T_STOP C)"; CODE=6; return; fi
  avail
  if [ "$AVAIL" -lt $FLOOR ]; then WHY="MemAvailable $AVAIL MiB, below $FLOOR MiB"; CODE=5; return; fi
  [ -n "$1" ] || return
  klog || { WHY="dmesg cannot be read"; CODE=3; return; }
  local b; b=$(kbad)
  [ -n "$b" ] && { WHY="the kernel's log: $(head -n 1 <<< "$b")"; CODE=3; }
}
rd() { local v=; { read -r v < "$1"; } 2>/dev/null; echo "${v:-n/a}"; }
state() {
  local z s=
  for z in "${ZONES[@]}"; do s+="$(rd "$z/type" | sed 's/-thermal//') $(( $(cat "$z/temp" 2>/dev/null || echo 0) / 1000 )), "; done
  avail
  say "state: C: $s MemAvailable $AVAIL MiB; A55 $(rd "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") A76 $(rd "$SYS/devices/system/cpu/cpu4/cpufreq/scaling_cur_freq") $(rd "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_cur_freq") kHz, $(rd "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_governor") $(rd "$SYS/devices/system/cpu/cpu4/cpufreq/scaling_governor"); load $(rd "$PROC/loadavg")"
}
sectors() { # NAME -> sectors read and written, by the kernel's count
  local a; { read -r -a a < "$SYS/class/block/$1/stat"; } 2>/dev/null; echo "${a[2]:-0} ${a[6]:-0}"
}

# --- a step --------------------------------------------------------------------
step() { # NAME LIMIT_S PROGRAM ARGS...
  local name=$1 limit=${TL:-$2} t0 n=0 rc r0 w0 r1 w1 mr0 mw0 mr1 mw1 cg; shift 2     # (TL: tests)
  look all
  [ -n "$WHY" ] && quit $CODE "STOP before $name: $WHY"
  t0=$SECONDS
  if [ "$SOC" -gt $T_START ]; then
    say "$name: SoC $SOC C, waiting at most $COOL_MAX s for $T_START C"
    while [ "$SOC" -gt $T_START ] && [ $((SECONDS - t0)) -lt $COOL_MAX ]; do sleep 1; temps; SOC=${SOC:-999}; done
    [ "$SOC" -gt $T_START ] && quit 6 "STOP before $name: SoC $SOC C after $((SECONDS - t0)) s of waiting"
    say "$name: SoC $SOC C after $((SECONDS - t0)) s"
  fi
  avail
  [ "$AVAIL" -lt $((FLOOR + LIMIT)) ] && quit 5 "STOP before $name: MemAvailable $AVAIL MiB, a step may take $LIMIT and $FLOOR have to stay"
  [ $((SECONDS + limit)) -gt "$WINDOW" ] && quit 7 "STOP before $name: $SECONDS s of $WINDOW gone, the step may take $limit"
  say "== $name (at most $limit s, SoC $SOC C): $*"
  read -r r0 w0 < <(sectors "${DEV##*/}"); read -r mr0 mw0 < <(sectors mmcblk0)
  t0=$EPOCHREALTIME
  # (taskset: this script runs on one A55, its programs may use all the cores)
  taskset -c "$A55,$A76" systemd-run --scope --quiet --collect --unit="xsw1-$name-$$" -p MemoryMax=${LIMIT}M -p MemorySwapMax=0 \
    -p RuntimeMaxSec=$((limit + 10)) "$@" > "$OUT/$name.txt" 2>&1 < /dev/null &
  PID=$!
  echo $PID > "$OUT/step.pid"
  local end=$((SECONDS + limit))
  while kill -0 $PID 2>/dev/null; do
    if [ $((n % 4)) = 3 ]; then look all; else look; fi
    [ -z "$WHY" ] && [ $SECONDS -ge $end ] && { WHY="over its $limit s"; CODE=7; }
    [ -z "$WHY" ] && [ $SECONDS -ge "$WINDOW" ] && { WHY="the window's $WINDOW s are over"; CODE=7; }
    if [ -n "$WHY" ]; then
      say "STOP in $name: $WHY; ending PID $PID"
      stop_step
      sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"; state
      quit $CODE "$name ended before its end"
    fi
    if [ $n = 1 ]; then                 # is the limit of the scope in force?
      cg=$(sed -n 's/^0:://p' /proc/$PID/cgroup 2>/dev/null)
      say "$name: PID $PID, memory.max $(rd "/sys/fs/cgroup$cg/memory.max"), memory.swap.max $(rd "/sys/fs/cgroup$cg/memory.swap.max")"
    fi
    [ $((n % 2)) = 0 ] && echo "$EPOCHSECONDS $name $SOC $HOT $HOTZ $AVAIL $(rd "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") $(rd "$SYS/devices/system/cpu/cpu4/cpufreq/scaling_cur_freq") $(rd "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_cur_freq")" >> "$OUT/samples.txt"
    n=$((n + 1))
    sleep 0.5
  done
  wait $PID; rc=$?
  PID=; rm -f "$OUT/step.pid"
  read -r r1 w1 < <(sectors "${DEV##*/}"); read -r mr1 mw1 < <(sectors mmcblk0)
  sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"
  grep -v '^  us ' "$OUT/$name.txt" | sed 's/^/  | /' 2>/dev/null     # (the misses one by one: only in the log)
  [ $name = gen ] && [ $rc = 4 ] && { MADE=0; rm -f "$OUT/made"; }    # somebody else's file: it stays
  temps; avail
  say "$name: rc $rc in $(awk -v a="$t0" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }') s; SoC $SOC C, hottest $HOT C ($HOTZ); MemAvailable $AVAIL MiB; by the kernel's count the Optane read $(( (r1 - r0) / 2000 )) MB, wrote $(( (w1 - w0) / 2000 )) MB, the eMMC read $(( (mr1 - mr0) / 2 )) KB, wrote $(( (mw1 - mw0) / 2 )) KB"
  STEPRC=$rc
  look all
  [ -n "$WHY" ] && { state; quit $CODE "STOP after $name: $WHY"; }
  [ $rc -ne 0 ] && { state; quit 1 "STOP: $name ended with rc $rc"; }
  return 0
}

# --- before anything is started ------------------------------------------------
say "window start, $HERE, kernel $(uname -r)${XSW_TEST:+; A TEST: $XSW_TEST}"
[ "$EUID" = 0 ] || [ -n "$XSW_TEST" ] || quit 2 "not root: systemd-run and dmesg need it"
for f in systemd-run taskset dmesg findmnt mountpoint md5sum awk sed grep; do command -v $f > /dev/null || quit 2 "no $f here"; done
[ -r md5sums.txt ] || quit 2 "no md5sums.txt"
for f in $FILES; do
  want=$(awk -v f="$f" '$2 == f { print $1 }' md5sums.txt); have=$(md5sum "$f" 2>/dev/null); have=${have%% *}
  [ -n "$want" ] && [ "$want" = "$have" ] || quit 2 "md5 of $f: ${have:-no file}, md5sums.txt has ${want:-none}: not started"
done
say "md5 of $FILES: as in md5sums.txt"
[ -n "$SOCZ" ] || quit 2 "no soc-thermal sensor"
klog && [ -n "$KT" ] || quit 2 "dmesg cannot be read or has no time stamps"
say "the kernel's log is watched from [$KT] on"
if [ -e "$FILE" ] || [ -L "$FILE" ]; then quit 2 "$FILE exists already: not touched, not started"; fi
src=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$MNT") || src="nothing"
if [ "${src%% *}" != "$DEV" ] || [ "$(wc -l <<< "$src")" != 1 ]; then quit 2 "$MNT has $src mounted, not $DEV alone: not started"; fi
d=$(mountpoint -d "$MNT" 2>/dev/null)   # and by the device's number
[ -n "$d" ] && [ "$d" = "$(rd "$SYS/class/block/${DEV##*/}/dev")" ] || quit 2 "$MNT is on device ${d:-unknown}, $DEV is $(rd "$SYS/class/block/${DEV##*/}/dev"): not started"
[ "$(free_mib)" -ge $((MIB + 512)) ] || quit 2 "$(free_mib) MiB free on $MNT, $((MIB + 512)) needed: not started"
d=${DEV##*/}; q=$SYS/class/block/${d%p[0-9]*}/queue
say "$MNT: $src, $(free_mib) MiB free; scheduler $(rd "$q/scheduler"), max_sectors_kb $(rd "$q/max_sectors_kb"), nr_requests $(rd "$q/nr_requests"); link $(rd "$SYS/class/nvme/nvme0/device/current_link_speed") x$(rd "$SYS/class/nvme/nvme0/device/current_link_width"); $(rd "$SYS/class/nvme/nvme0/model")"
state
say "busy: $(top -bn1 2>/dev/null | awk 'NR > 7 && $9 + 0 > 20 { printf "%s %s%%  ", $12, $9 }')"
echo "time step soc hottest sensor avail_mib a55_khz a76_khz a76b_khz" > "$OUT/samples.txt"
taskset -cp "${A55##*,}" $$ > /dev/null 2>&1    # this script's own work on the last A55
keeper & KEEPER=$!

# --- the steps -------------------------------------------------------------------
R1=${A55%%,*} R2=$(cut -d, -f1,2 <<< "$A55") B2=$(cut -d, -f1,2 <<< "$A76")
MADE=1; touch "$OUT/made"               # from here on the file is this window's
step gen 45 ./xsbench gen "$FILE" $MIB
step check 40 ./xsbench "$FILE" mcpus=$A76 slots=$SLOTS n=$((MIB * 1048576 / 1900544)) ms=20000 "tv@$A55" n=100 "lv@$R2"
step disk 60 ./xsbench "$FILE" mcpus=$A76 slots=$SLOTS ms=$MS "t@$R1" "t@$R2" "t@$A55" "t@$B2" \
  dump=1 "l@$R1" "l@$R2" "l@$A55" "l@$B2" spin=100000 "l@$R2"
step huge 30 ./xsbench "$FILE" mcpus=$A76 slots=$SLOTS ms=$MS pages=2m "t@$R2" "l@$R2"
step mem 55 ./xsbench "$FILE" mcpus=$A76 slots=$SLOTS mem=$MEMMIB ms=$MS m "tm@$R1" "tm@$R2" "tm@$A55" "lm@$R1" "lm@$R2" m
drop_file || quit 1 "STOP: the file could not be removed"
P='o.q.-+i256.q.-+i4096.q.-+i32768.q.-+c32768.q.-+c8192.q.-+s2.q.-+s4.q.-+o.p.-+o.n.-'
P=$P'+o.q.1s256+o.q.1s512+o.q.1s1024+o.q.1s2048+o.q.1s4096+o.q.1k1024+o.q.2k2048+o.q.2k4096+o.q.2k8192+o.q.3k8192'
P=$P'+o.p.1s1024+o.n.1s1024+o.n.2k4096+c32768.q.1s1024+c32768.n.1s1024+c8192.q.1s1024'
step bw 55 ./bwprobe a4k $BWMIB $BWMS "$A76@$P" "$B2@o.q.-+i32768.q.-+c32768.q.-+o.n.-+o.q.1s1024+o.q.2k4096" \
  "$A55@o.q.-+c32768.q.-+o.q.1s1024+o.q.2k4096" "$A55,$A76@o.q.-+c32768.q.-+o.q.1s1024"
state
say "all steps done: rc 0, no kernel lines that stop a window"
