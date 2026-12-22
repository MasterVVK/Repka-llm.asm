# guard.sh: what the windows on a board share, sourced by their scripts: the log, the sensors, the kernel's new
# lines, a program in a scope of its own that is ended when a guard says so. It reads /sys, /proc and dmesg and writes
# nothing but the files of $OUT. watch_board is for a second board: its script comes over ssh, nothing stays there.
#
# Set by the script: OUT (its directory of results), LOG, WINDOW (s), and may be set: T_START, T_STOP, COOL_MAX (C, C, s),
# FLOOR (MiB of MemAvailable that have to stay), DISKS (block devices whose sectors a step reports), ALSO (a function
# that sets WHY and CODE too, called with every look).
# Exit codes: 1 a step failed, 2 not started, 3 the kernel's log, 5 memory, 6 temperature, 7 time.
SYS=${SYS:-/sys} PROC=${PROC:-/proc}
T_START=${T_START:-66} T_STOP=${T_STOP:-85} COOL_MAX=${COOL_MAX:-90} FLOOR=${FLOOR:-1536}
PID= CG= WHY= CODE=0 KT= KC=0 KNEW=

say() { local l; l="$(date -u +%T) $*"; echo "$l" >> "$LOG"; echo "$l" 2>/dev/null; }
quit() { say "$2"; exit "$1"; }
rd() { local v=; { read -r v < "$1"; } 2>/dev/null; echo "${v:-n/a}"; }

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
  [ -n "$b" ] && { WHY="the kernel's log: $(head -n 1 <<< "$b")"; CODE=3; return; }
  [ -n "$ALSO" ] && $ALSO
}
watch_board() { # on the second board: a line every 2 s, until nobody reads them or a guard has something to say
  LOG=/dev/null
  klog && [ -n "$KT" ] || { echo "BAD dmesg cannot be read or has no time stamps"; return; }
  while :; do
    WHY=; look all
    [ -n "$WHY" ] && { echo "BAD $WHY"; return; }
    echo "OK SoC $SOC C, hottest $HOT C, MemAvailable $AVAIL MiB" || return
    sleep 2
  done
}

kill_step() { # SIGNAL: to the programs of the step's scope, which this script has started, else to PID alone
  local p
  if [ -n "$CG" ] && [ -r "$CG/cgroup.procs" ]; then for p in $(cat "$CG/cgroup.procs" 2>/dev/null); do kill "-$1" "$p" 2>/dev/null; done; fi
  kill "-$1" "$PID" 2>/dev/null
}
gone() { # N: waits N times 0.2 s for the step to end
  local i
  for ((i = 0; i < $1; i++)); do kill -0 "$PID" 2>/dev/null || return 0; sleep 0.2; done
  return 1
}
stop_step() {
  [ -n "$PID" ] || return 0
  kill_step TERM
  gone 10 || { kill_step KILL; gone 50; }
  if kill -0 "$PID" 2>/dev/null; then  # in the kernel, waiting for the disk: no signal ends that
    say "PID $PID does not end: $(sed -n 's/^State:[[:space:]]*//p' "/proc/$PID/status" 2>/dev/null)"
  else
    wait "$PID" 2>/dev/null
  fi
  PID= CG=
}
sectors() { # NAME -> sectors read and written, by the kernel's count
  local a; { read -r -a a < "$SYS/class/block/$1/stat"; } 2>/dev/null; echo "${a[2]:-0} ${a[6]:-0}"
}
step() { # NAME LIMIT_S LIMIT_MIB CPUS PROGRAM ARGS...: STEPRC = its exit code; the script ends when a guard does
  local name=$1 limit=$2 mib=$3 cpus=$4 t0 n=0 d r w s= cg; shift 4
  local -A r0 w0
  look all
  [ -n "$WHY" ] && quit $CODE "STOP before $name: $WHY"
  t0=$SECONDS
  if [ "$SOC" -gt $T_START ]; then
    say "$name: SoC $SOC C, waiting at most $COOL_MAX s for $T_START C"
    while [ "$SOC" -gt $T_START ] && [ $((SECONDS - t0)) -lt $COOL_MAX ]; do sleep 1; temps; SOC=${SOC:-999}; done
    [ "$SOC" -gt $T_START ] && quit 6 "STOP before $name: SoC $SOC C after $((SECONDS - t0)) s of waiting"
  fi
  avail
  [ "$AVAIL" -lt $((FLOOR + mib)) ] && quit 5 "STOP before $name: MemAvailable $AVAIL MiB, the step may take $mib and $FLOOR have to stay"
  [ $((SECONDS + limit)) -gt "$WINDOW" ] && quit 7 "STOP before $name: $SECONDS s of $WINDOW gone, the step may take $limit"
  say "== $name (at most $limit s and $mib MiB, CPUs $cpus, SoC $SOC C)"
  for d in $DISKS; do read -r "r0[$d]" "w0[$d]" < <(sectors "$d"); done
  t0=$EPOCHREALTIME
  taskset -c "$cpus" systemd-run --scope --quiet --collect --unit="${0##*/}-$name-$$" -p MemoryMax="${mib}M" -p MemorySwapMax=0 \
    -p RuntimeMaxSec=$((limit + 10)) "$@" > "$OUT/$name.txt" 2>&1 < /dev/null &
  PID=$!
  local end=$((SECONDS + limit))
  while kill -0 $PID 2>/dev/null; do
    if [ $((n % 4)) = 3 ]; then look all; else look; fi
    [ -z "$WHY" ] && [ $SECONDS -ge $end ] && { WHY="over its $limit s"; CODE=7; }
    if [ $n = 1 ]; then                 # is the limit of the scope in force?
      cg=$(sed -n 's/^0:://p' "/proc/$PID/cgroup" 2>/dev/null)
      case $cg in *"${0##*/}-$name-$$"*) CG=/sys/fs/cgroup$cg;; esac
      say "$name: PID $PID, memory.max $(rd "$CG/memory.max"), memory.swap.max $(rd "$CG/memory.swap.max")"
      echo "$PID $CG" > "$OUT/step.pid"
    fi
    if [ -n "$WHY" ]; then
      say "STOP in $name: $WHY; ending it"
      stop_step
      sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"
      quit $CODE "$name ended before its end"
    fi
    [ $((n % 4)) = 0 ] && echo "$EPOCHSECONDS $name $SOC $HOT $HOTZ $AVAIL" >> "$OUT/samples.txt"
    [ $((n % 60)) = 59 ] && say "$name: $((SECONDS - end + limit)) s; $(tail -n 1 "$OUT/$name.txt" | cut -c1-150)"
    n=$((n + 1))
    sleep 0.5
  done
  wait $PID; STEPRC=$?
  PID= CG=; rm -f "$OUT/step.pid"
  sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"
  sed 's/^/  | /' "$OUT/$name.txt" 2>/dev/null
  for d in $DISKS; do read -r r w < <(sectors "$d"); s+="; $d read $(((r - r0[$d]) / 2000)) MB, wrote $(((w - w0[$d]) / 2000)) MB"; done
  temps; avail
  say "$name: rc $STEPRC in $(awk -v a="$t0" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }') s; SoC $SOC C, hottest $HOT C ($HOTZ); MemAvailable $AVAIL MiB$s"
  look all
  [ -n "$WHY" ] && quit $CODE "STOP after $name: $WHY"
  [ $STEPRC -ne 0 ] && quit 1 "STOP: $name ended with rc $STEPRC"
  return 0
}
