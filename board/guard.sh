# guard.sh: what the windows on a board share, sourced by their scripts: the log, the sensors, the kernel's new
# lines, a program in a scope of its own that is ended when a guard says so. It reads /sys, /proc and dmesg and writes
# nothing but the files of $OUT. watch_board is for a second board: its script comes over ssh, nothing stays there.
#
# Set by the script: OUT (its directory of results), LOG, WINDOW (s), and may be set: T_START, T_STOP, COOL_MAX (C, C, s),
# FLOOR (MiB of MemAvailable that have to stay), DISKS (block devices whose sectors a step reports), ALSO (a function
# that sets WHY and CODE too, called with every look), SRC and SRC_FLOOR (a second board, user@address, and the least
# MemAvailable there, MiB), NET (a directory of netdisk.py, files of the second board), DROPPED
# (what the log says of a file that is removed), MMC and CLOCK (an mmc controller, mmc0, and the clock in Hz it has to keep).
# For a window that has to read a disk with known errors: WORN and WORN_MMC (the disk, mmcblk0, and its controller, mmc0),
# WORN_MAX (MB that may be read from it), SPARE and SPARE_FAST (how many "running CQE recovery" the window may live with, in
# all and within 10 s; the kernel gets over them by itself). Without them the first new line of a disk ends the window.
# SWAP_MIB: MiB of swap that a step's scope may use (0), in the file that swap_on has made swap; its pages go to the disk
# itself, not into zswap, which would first try to compress them in memory.
# NPU: 1 when the steps use the NPU. New lines of its driver end the window too then (but for "switch iommu domain", which
# the Repka's driver writes whenever a job is in another domain than the last one), and no signal ever ends the engine, which
# may be in the middle of an NPU job: ask.py or chat.py goes, the engine finds its input closed and ends after the prompt it
# is at. When it still runs after GENTLE seconds it is left as it is, for somebody to look at: exit code 9.
# LAST: a function that the window's end calls after the step is over, however it ends (daywin.sh: Qwen4 runs as a service).
# stay_awake and swap_on are all that changes a setting of the board here, and the window's end puts it back.
# Exit codes: 1 a step failed, 2 not started, 3 the kernel's log or its count of the disk's errors, 5 memory,
# 6 temperature, 7 time, 8 the disk's clock or the second board, 9 the engine still runs, 129 / 130 / 143 stopped by HUP /
# INT / TERM.
ulimit -c 0                             # a program that a signal ends leaves no core on the board's disk
SYS=${SYS:-/sys} PROC=${PROC:-/proc}
T_START=${T_START:-66} T_STOP=${T_STOP:-85} COOL_MAX=${COOL_MAX:-90} FLOOR=${FLOOR:-1536}
NPU=${NPU:-} GENTLE=${GENTLE:-60} LAST=${LAST:-}
PID= CG= WHY= CODE=0 KT= KC=0 KNEW= MINE=() KEEPER= WATCH= DISKT= LINK= LINKRC=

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
  [ -n "$NPU" ] && grep -iE 'rknpu|iommu|iova' <<< "$KNEW" | grep -vE 'RKNPU: switch iommu domain from [0-9]+ to [0-9]+$'
  grep -iE 'mmc|nvme|pcie|pci 0000:|pcieport' <<< "$KNEW" | grep -vE 'RAS DES Event: Clear ALL!$|EXT4-fs \([^)]*\): (mounted|unmounting|re-mounted)|I/O error|EXT4-fs (error|warning)|Bus Error|AER:'
}
RECOVERY='mmc[0-9]+: running CQE recovery$' RECOVERED= SPARED=0
spare() { # the disk's recoveries that this window may live with are taken out of KNEW, and told
  local t
  t=$(grep -E "$RECOVERY" <<< "$KNEW" | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' | tr '\n' ' ')
  [ -n "$t" ] || return 0
  RECOVERED+=$t                         # their time stamps, all of this window
  SPARED=$(wc -w <<< "$RECOVERED")
  if [ "$SPARED" -gt "$SPARE" ]; then WHY="the disk has had $SPARED errors in this window, it may live with $SPARE"; CODE=3; return; fi
  if ! awk -v k="${SPARE_FAST:-$SPARE}" '{ for (i = k + 1; i <= NF; i++) if ($i - $(i - k) <= 10) exit 1 }' <<< "$RECOVERED"; then
    WHY="the disk has had more than $SPARE_FAST errors within 10 s"; CODE=3; return
  fi
  KNEW=$(grep -v -E "$RECOVERY" <<< "$KNEW")
  say "the disk has got over an error by itself: $SPARED of the $SPARE that this window may live with"
}
OTHERS= WORN_AT= WORN_SINCE=0 WORN0= WORN_MB=0
worn_look() { # the disk with known errors: anything but wrong CRCs of commands, a request that does not end, too much read
  [ -n "$WORN" ] || return 0
  local MMC=$WORN_MMC HZ CRC ERRS o a=()
  mmc_state
  [ -n "$ERRS" ] || { WHY="the errors of $MMC cannot be read"; CODE=3; return; }
  o=$((ERRS - CRC)); OTHERS=${OTHERS:-$o}
  [ $o = "$OTHERS" ] || { WHY="$MMC has counted $((o - OTHERS)) errors of another kind than wrong CRCs of commands"; CODE=3; return; }
  { read -r -a a < "$SYS/class/block/$WORN/stat"; } 2>/dev/null
  [ ${#a[@]} -ge 9 ] || { WHY="the counts of $WORN cannot be read"; CODE=3; return; }
  if [ "${a[8]}" -gt 0 ] && [ "${a[0]} ${a[4]}" = "$WORN_AT" ]; then  # requests in the disk, and none has ended
    [ $((SECONDS - WORN_SINCE)) -ge 5 ] && { WHY="no request to $WORN has ended for $((SECONDS - WORN_SINCE)) s"; CODE=3; return; }
  else
    WORN_AT="${a[0]} ${a[4]}" WORN_SINCE=$SECONDS
  fi
  WORN0=${WORN0:-${a[2]}} WORN_MB=$(((a[2] - WORN0) * 512 / 1000000))
  if [ "${WORN_MAX:-0}" -gt 0 ] && [ $WORN_MB -gt "$WORN_MAX" ]; then WHY="$WORN_MB MB read from $WORN, $WORN_MAX at most in this window"; CODE=3; return; fi
  if grep -q -E '^[^ ]+ / [^ ]+ ro[, ]' "$PROC/mounts" 2>/dev/null; then WHY="the root is mounted read-only"; CODE=3; fi
}
worn_says() { # NAME: into the log
  [ -n "$WORN" ] || return 0
  worn_look; say "$1: $WORN_MB MB read from $WORN in this window, $SPARED errors that it has got over"
  mmc_says "$WORN_MMC"
}
look() { # one look of the guards; WHY and CODE when the step has to end; $1: also at the kernel's log
  temps
  if [ -z "$SOC" ]; then WHY="the SoC's sensor cannot be read"; CODE=6; return; fi
  if [ "$HOT" -ge $T_STOP ]; then WHY="$HOTZ at $HOT C (the limit is $T_STOP C)"; CODE=6; return; fi
  avail
  if [ "$AVAIL" -lt $FLOOR ]; then WHY="MemAvailable $AVAIL MiB, below $FLOOR MiB"; CODE=5; return; fi
  [ -n "$1" ] || return
  klog || { WHY="dmesg cannot be read"; CODE=3; return; }
  if [ "${SPARE:-0}" -gt 0 ]; then spare; [ -n "$WHY" ] && return; fi
  local b; b=$(kbad)
  [ -n "$b" ] && { WHY="the kernel's log: $(head -n 1 <<< "$b")"; CODE=3; return; }
  mmc_look; [ -n "$WHY" ] && return
  disk_look; [ -n "$WHY" ] && return
  worn_look; [ -n "$WHY" ] && return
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

# --- the second board, SRC: with ssh, an agent for the first seconds and the package's known_hosts -------------------
SEEN=0 SEEN_AT=0 NETPID=
ssh_way() {
  SSH="ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$HERE/known_hosts -o GlobalKnownHostsFile=/dev/null"
  SSH="$SSH -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o ForwardAgent=no -o ControlPath=none"
  SSH="$SSH -c aes128-gcm@openssh.com"
}
source_start() { # a connection that only looks: its sensors, memory and kernel lines
  local i l
  : > "$OUT/source.txt"
  { cat guard.sh; echo "FLOOR=${SRC_FLOOR:-512}; watch_board"; } | $SSH "$SRC" 'exec bash -s' >> "$OUT/source.txt" 2>&1 &
  WATCH=$!
  for ((i = 0; i < 60; i++)); do [ -s "$OUT/source.txt" ] && break; kill -0 $WATCH 2>/dev/null || break; sleep 0.25; done
  l=$(tail -n 1 "$OUT/source.txt")
  case $l in "OK "*) say "$SRC: ${l#OK }";; *) quit 8 "$SRC: ${l:-no answer}: not started";; esac
  SEEN_AT=$SECONDS
}
source_look() { # with every full look of the guards: the last word of the other board
  local l n up=1
  [ -n "$WATCH" ] || return 0
  kill -0 "$WATCH" 2>/dev/null || up=   # (first: its last word, if it has ended, is there by then)
  l=$(tail -n 1 "$OUT/source.txt" 2>/dev/null); n=$(stat -c %s "$OUT/source.txt" 2>/dev/null)
  case $l in
    "BAD "*) WHY="$SRC: ${l#BAD }"; CODE=3; return;;
  esac
  if [ -z "$up" ]; then WHY="the connection to $SRC has ended: $l"; CODE=8; return; fi
  if [ "$n" != "$SEEN" ]; then SEEN=$n SEEN_AT=$SECONDS
  elif [ $((SECONDS - SEEN_AT)) -ge 12 ]; then WHY="no word from $SRC for 12 s"; CODE=8; return; fi
}
net_mounted() { grep -q -F " $NET fuse" /proc/mounts; }
net_on() { # ARGS...: files of the second board in the directory NET, by netdisk.py ARGS, until the window's end
  local i l
  mkdir -p "$NET" && [ -z "$(ls -A "$NET" 2>&1)" ] && ! net_mounted || quit 2 "$NET is not an empty directory: not started"
  : > "$OUT/net.txt"
  taskset -c "${NET_CPUS:-0-3}" systemd-run --scope --quiet --collect --unit="${0##*/}-net-$$" -p MemoryMax=300M -p MemorySwapMax=0 \
    env SSH="$SSH" SRC="$SRC" NETDISK_LIMIT="${NETDISK_LIMIT:-10}" python3 -I netdisk.py "$NET" "$@" > "$OUT/net.txt" 2>&1 < /dev/null &
  NETPID=$!
  echo "$NETPID $NET" > "$OUT/net"
  for ((i = 0; i < 240; i++)); do grep -q -E '^(OK|BAD) ' "$OUT/net.txt" && break; kill -0 $NETPID 2>/dev/null || break; sleep 0.25; done
  if ! l=$(grep -m 1 '^OK ' "$OUT/net.txt") || ! net_mounted; then
    klog; l=$(grep -m 1 'apparmor="DENIED".*fusermount3' <<< "$KNEW")   # (every new line of the kernel is in the log now)
    quit 8 "the files of $SRC: $(tail -n 1 "$OUT/net.txt")${l:+; the kernel: $l}: not started"
  fi
  say "the files of $SRC are there: ${l#OK }"
}
net_look() { # does it still bring them?
  local l
  [ -n "$NETPID" ] || return 0
  if l=$(grep -m 1 '^BAD ' "$OUT/net.txt"); then WHY="the files of $SRC: ${l#BAD }"; CODE=8
  elif ! kill -0 "$NETPID" 2>/dev/null; then WHY="the files of $SRC: netdisk.py has ended: $(tail -n 1 "$OUT/net.txt")"; CODE=8; fi
}
net_told() { # NAME: into the log: what has been read since the last time
  local n
  [ -n "$NETPID" ] || return 0
  n=$(wc -l < "$OUT/net.txt"); kill -USR1 "$NETPID" 2>/dev/null; sleep 1
  tail -n +$((n + 1)) "$OUT/net.txt" | while read -r l; do say "$1: from $SRC: $l"; done
}
net_off() { # by $OUT/net, so that keeper can do it too
  local p d i
  [ -e "$OUT/net" ] || return 0
  read -r p d < "$OUT/net"
  kill "$p" 2>/dev/null
  for ((i = 0; i < 25; i++)); do kill -0 "$p" 2>/dev/null || break; sleep 0.2; done
  kill -KILL "$p" 2>/dev/null           # (its end breaks the connection to the kernel: who reads there gets an error)
  [ -n "$NETPID" ] && wait "$NETPID" 2>/dev/null
  NET=$d
  net_mounted && { umount -l "$d" 2>/dev/null || fusermount3 -u -z "$d" 2>/dev/null; }
  if net_mounted; then say "$d IS STILL MOUNTED: umount -l $d"; return 1; fi
  rmdir "$d" 2>/dev/null; rm -f "$OUT/net"; NETPID=
  say "$d is gone, and the connection with it"
}

# Swap for one window, in a file that is there already and whose contents are not needed any more: ahead of any other swap.
swapped() { awk -v f="$1" '$1 == f { n = 1 } END { exit !n }' "$PROC/swaps" 2>/dev/null; }     # FILE: is it in use as swap?
swap_on() { # FILE
  [ -f "$1" ] && ! swapped "$1" || quit 2 "$1 is no file or is swap already: not started"
  chmod 600 "$1" && mkswap "$1" > "$OUT/swap.txt" 2>&1 || quit 1 "mkswap $1: $(tail -n 1 "$OUT/swap.txt")"
  echo "$1" > "$OUT/swap"
  swapon -p 100 "$1" >> "$OUT/swap.txt" 2>&1; swapped "$1" || quit 1 "swapon $1: $(tail -n 1 "$OUT/swap.txt")"
  say "$1 is swap from here on: $(awk -v f="$1" '$1 == f { print $3 " kB, priority " $5 }' "$PROC/swaps")"
}
swap_off() { # by $OUT/swap, so that keeper can do it too
  local f
  [ -e "$OUT/swap" ] || return 0
  read -r f < "$OUT/swap"
  swapped "$f" && { say "$f: $(awk -v f="$f" '$1 == f { print $4 }' "$PROC/swaps") kB of it are in use"; swapoff "$f" >> "$OUT/swap.txt" 2>&1; }
  if swapped "$f"; then say "$f IS STILL SWAP: swapoff $f"; return 1; fi
  rm -f "$OUT/swap"; say "$f is no swap any more"
}

asker_first() { # CGROUP of a step with the NPU: 0 when nothing runs there any more, 1 when something does after GENTLE s
  local p t0=$SECONDS
  [ -n "$NPU" ] && [ -n "$1" ] && [ -n "$(cat "$1/cgroup.procs" 2>/dev/null)" ] || return 0
  for p in $(cat "$1/cgroup.procs"); do case $(cat "/proc/$p/comm" 2>/dev/null) in python*) kill -TERM "$p" 2>/dev/null;; esac; done
  while [ -n "$(cat "$1/cgroup.procs" 2>/dev/null)" ]; do
    [ $((SECONDS - t0)) -lt "$GENTLE" ] || { say "THE ENGINE STILL RUNS after $GENTLE s and is left alone, for the NPU's sake: PID $(tr '\n' ' ' < "$1/cgroup.procs")"; return 1; }
    sleep 0.2
  done
  say "the engine has ended by itself after $((SECONDS - t0)) s"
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
  asker_first "$CG" || { PID= CG=; return 1; }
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
# The clock of an mmc disk and the errors its controller has counted since the boot, both from debugfs. The eMMC of the
# Repka Pi 5: each "running CQE recovery" is an answer to a command that came with a wrong CRC, at 200 MHz. A lower clock
# can be set while the board runs, but the kernel goes back to 200 MHz when it has to start the disk anew.
HZ= CRC= ERRS= ERR0=
mmc_state() { # HZ = its clock, CRC = the wrong CRCs of commands, ERRS = all errors; empty when they cannot be read
  HZ=$(awk '$1 == "clock:" { print $2; exit }' "$SYS/kernel/debug/$MMC/ios" 2>/dev/null)
  read -r CRC ERRS < <(awk -F: '/^#/ { n += $2; k++ } /Command CRC/ { c = $2 + 0 } END { if (k) print c + 0, n }' "$SYS/kernel/debug/$MMC/err_stats" 2>/dev/null)
}
mmc_says() { # MMC: its clock and errors, into the log; no reason to end anything
  local MMC=$1 HZ CRC ERRS; mmc_state
  say "$1 at ${HZ:-unknown} Hz, wrong CRCs of commands since the boot ${CRC:-unknown}, all errors ${ERRS:-unknown}"
}
mmc_look() { # WHY and CODE when the clock is another one or an error has been added since the window's start
  [ -n "$MMC" ] || return 0
  mmc_state
  if [ "$HZ" != "$CLOCK" ]; then WHY="the clock of $MMC is ${HZ:-unknown} Hz, not $CLOCK"; CODE=8; return 0; fi
  [ -n "$ERRS" ] || { WHY="the errors of $MMC cannot be read"; CODE=3; return 0; }
  ERR0=${ERR0:-$ERRS}
  [ -n "$WORN" ] && return 0            # (worn_look has its own limits for them)
  [ "$ERRS" = "$ERR0" ] || { WHY="$MMC has counted $((ERRS - ERR0)) more errors"; CODE=3; }
}
mmc_told() { # what the log says of them
  [ -n "$MMC" ] || return 0
  mmc_state
  echo "; $MMC at ${HZ:-unknown} Hz, wrong CRCs of commands ${CRC:-unknown}, $((ERRS - ERR0)) new errors"
}
mmc_at_start() { # before anything is done
  [ -n "$MMC" ] || return 0
  WHY=; mmc_look
  [ -z "$WHY" ] || quit 2 "$WHY: not started"
  say "$MMC: $HZ Hz as it has to be (the clock itself $(rd "$SYS/kernel/debug/clk/cclk_emmc/clk_rate") Hz), wrong CRCs of commands since the boot $CRC, all errors $ERRS"
}
# A disk's controller that stops its clock after 50 ms without a request, and now and then does not get going again
# when many requests wait for it at once (the eMMC of the Repka Pi 5: "running CQE recovery").
SLEEPER=
stay_awake() { # DEVICE under /sys: its power/control is "on" from here to the window's end, then what it was
  local c=$SYS/$1/power/control was
  was=$(rd "$c")
  case $was in auto | on) ;; *) quit 2 "$c: $was: not started";; esac
  echo "$c $was" > "$OUT/awake"
  { echo on > "$c"; } 2>/dev/null
  [ "$(rd "$c")" = on ] || quit 2 "$c cannot be set to on: not started"
  SLEEPER=$SYS/$1/power/runtime_suspended_time
  say "$1 does not sleep from here on: power/control on, it was $was"
}
as_it_was() {
  local c was
  [ -e "$OUT/awake" ] || return 0
  read -r c was < "$OUT/awake"
  { echo "$was" > "$c"; } 2>/dev/null
  if [ "$(rd "$c")" = "$was" ]; then rm -f "$OUT/awake"; say "$c: $was again"; return 0; fi
  say "$c IS $(rd "$c"), it was $was: put it back by hand"; return 1
}
FAST_CORES=${FAST_CORES:-policy4 policy6}
speed_limit() { # KHZ: the A76 run no faster than that until speed_back. What was there is in $OUT/speed before anything is written, so that the_end and keeper can put it back. A new start of the board puts it back too
  local p f was
  : > "$OUT/speed" || quit 2 "$OUT/speed cannot be written: not started"
  for p in $FAST_CORES; do
    f=$SYS/devices/system/cpu/cpufreq/$p/scaling_max_freq; was=$(rd "$f")
    [[ $was =~ ^[0-9]+$ ]] && [ "$was" = "$(rd "${f%/*}/cpuinfo_max_freq")" ] || quit 2 "$f: $was, not the highest speed: not started"
    [[ " $(rd "${f%/*}/scaling_available_frequencies") " == *" $1 "* ]] || quit 2 "$p has no speed of $1 kHz: not started"
    echo "$f $was" >> "$OUT/speed"
  done
  while read -r f was; do
    { echo "$1" > "$f"; } 2>/dev/null
    [ "$(rd "$f")" = "$1" ] || quit 2 "$f cannot be set to $1: not started"
  done < "$OUT/speed"
  say "$FAST_CORES: $(($1 / 1000)) MHz at most from here on"
}
speed_back() {
  local f was bad=0
  [ -e "$OUT/speed" ] || return 0
  while read -r f was; do
    { echo "$was" > "$f"; } 2>/dev/null
    if [ "$(rd "$f")" = "$was" ]; then say "$f: $was again"; else say "$f IS $(rd "$f"), it was $was: put it back by hand"; bad=1; fi
  done < "$OUT/speed"
  [ $bad = 0 ] && rm -f "$OUT/speed"
  return $bad
}
slept() { # MS: what the log says of the controller's sleep since its count was MS
  local n; [ -n "$SLEEPER" ] || return 0
  n=$(rd "$SLEEPER"); [ "$n" != n/a ] && [ "$1" != n/a ] && echo "; the controller slept $((n - $1)) ms"
}

step() { # NAME LIMIT_S LIMIT_MIB CPUS PROGRAM ARGS...: STEPRC = its exit code; the script ends when a guard does
  local name=$1 limit=$2 mib=$3 cpus=$4 t0 n=0 d r w s= cg z0; shift 4
  local -A r0 w0
  local swap=(-p MemorySwapMax="${SWAP_MIB:-0}M") most=(-p RuntimeMaxSec=$((limit + 10))); [ -n "$NPU" ] && most=()
  [ "${SWAP_MIB:-0}" -gt 0 ] && swap+=(-p MemoryZSwapMax=0)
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
  z0=$(rd "$SLEEPER")
  t0=$EPOCHREALTIME
  taskset -c "$cpus" systemd-run --scope --quiet --collect --unit="${0##*/}-$name-$$" -p MemoryMax="${mib}M" "${swap[@]}" \
    "${most[@]}" "$@" > "$OUT/$name.txt" 2>&1 < /dev/null &
  PID=$!
  local end=$((SECONDS + limit))
  while kill -0 $PID 2>/dev/null; do
    if [ $((n % 4)) = 3 ]; then look all; else look; fi
    [ -z "$WHY" ] && [ $SECONDS -ge $end ] && { WHY="over its $limit s"; CODE=7; }
    if [ $n = 1 ]; then                 # is the limit of the scope in force?
      cg=$(sed -n 's/^0:://p' "/proc/$PID/cgroup" 2>/dev/null)
      case $cg in *"${0##*/}-$name-$$"*) CG=/sys/fs/cgroup$cg;; esac
      say "$name: PID $PID, memory.max $(rd "$CG/memory.max"), memory.swap.max $(rd "$CG/memory.swap.max")${SWAP:+, memory.zswap.max $(rd "$CG/memory.zswap.max")}"
      echo "$PID $CG" > "$OUT/step.pid"
    fi
    if [ -n "$WHY" ]; then
      say "STOP in $name: $WHY; ending it$(slept "$z0")$(mmc_told)"
      stop_step || CODE=9
      sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"
      quit $CODE "$name ended before its end"
    fi
    [ $((n % 4)) = 0 ] && echo "$EPOCHSECONDS $name $SOC $HOT $HOTZ $(rd "$SYS/devices/system/cpu/cpu4/cpufreq/scaling_cur_freq") $(disk_now) $AVAIL" >> "$OUT/samples.txt"
    [ $((n % 60)) = 59 ] && say "$name: $((SECONDS - end + limit)) s; $(tail -n 1 "$OUT/$name.txt" | cut -c1-150)"
    n=$((n + 1))
    sleep 0.5
  done
  wait $PID; STEPRC=$?
  asker_first "$CG" || { PID= CG=; quit 9 "STOP after $name"; }
  PID= CG=; rm -f "$OUT/step.pid"
  sed 's/^/  | /' "$OUT/$name.txt" >> "$LOG"
  sed 's/^/  | /' "$OUT/$name.txt" 2>/dev/null
  for d in $DISKS; do read -r r w < <(sectors "$d"); s+="; $d read $(((r - r0[$d]) / 2000)) MB, wrote $(((w - w0[$d]) / 2000)) MB"; done
  s+=$(slept "$z0")$(mmc_told)
  temps; avail
  say "$name: rc $STEPRC in $(awk -v a="$t0" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }') s; SoC $SOC C, hottest $HOT C ($HOTZ); MemAvailable $AVAIL MiB$s"
  look all
  [ -n "$WHY" ] && quit $CODE "STOP after $name: $WHY"
  [ $STEPRC -ne 0 ] && quit 1 "STOP: $name ended with rc $STEPRC"
  return 0
}

# --- the second disk: its temperature and its PCIe link -------------------------------
disk_temp() { # beside the window: the NVMe disk's temperature every 5 s into $OUT/disk.now. A disk that does not answer holds only this up
  local h t
  trap '' INT TERM HUP
  for h in "$SYS"/class/hwmon/hwmon*; do
    [ "$(rd "$h/name")" = nvme ] || continue
    while kill -0 $$ 2>/dev/null; do
      t=; read -r t < "$h/temp1_input" || return
      echo "$EPOCHSECONDS $((t / 1000))" > "$OUT/disk.now"
      sleep 5
    done
    return
  done 2>/dev/null
}
disk_now() { # its last reading, C; "-" when that is older than 12 s
  local a= t=
  { read -r a t < "$OUT/disk.now"; } 2>/dev/null
  if [ -n "$a" ] && [ $((EPOCHSECONDS - a)) -le 12 ]; then echo "$t"; else echo -; fi
}
smart_says() { # NAME: the disk's SMART log into the log, for LINK_OK; a disk that does not answer holds nobody up for more than 5 s
  [ -r optane.py ] && [ -n "$LINK_OK" ] && [ "$LINKRC" = 0 ] || return 0
  local p i l
  SYS=$SYS python3 -I optane.py all > "$OUT/smart-${1##* }.txt" 2>&1 & p=$!
  for ((i = 0; i < 50; i++)); do kill -0 $p 2>/dev/null || break; sleep 0.1; done
  while read -r l; do say "$1: $l"; done < <(grep '^SMART' "$OUT/smart-${1##* }.txt")
}
disk_look() { # with every look at the kernel's log, for LINK_OK: the disk has answered lately. The kernel gives a lost disk up after 30 s only. This
  # asks nothing of the PCIe port: its registers are not read while a run is on, as a board may hang when they are read at the moment the link goes
  [ -n "$LINK_OK" ] && [ -e "$OUT/disk.now" ] || return 0
  local a= t=
  { read -r a t < "$OUT/disk.now"; } 2>/dev/null
  [ -n "$a" ] && [ $((EPOCHSECONDS - a)) -gt "${SILENT:-15}" ] && { WHY="the Optane has not answered for $((EPOCHSECONDS - a)) s"; CODE=3; }
}
link_says() { # NAME [clear]: the link's state and the port's error counters into the log, if the disk answers (optane.py asks it first); clear: they start from 0
  [ -r optane.py ] || return 0
  LINK=$(SYS=$SYS python3 -I optane.py line 2>&1); LINKRC=$?
  say "$1: $LINK; the disk $(disk_now) C"
  [ "$2" = clear ] && [ $LINKRC = 0 ] && say "the port's counters set to 0: $(SYS=$SYS python3 -I optane.py clear 2>&1 | sed "s/.*counters: //")"
  return 0
}

# --- the files of a window, and its end --------------------------------------------
own() { MINE=("$@"); printf '%s\n' "$@" > "$OUT/made"; }   # FILE...: they go when the window ends, however it ends
theirs() { MINE=(); rm -f "$OUT/made"; }                  # they are right: they stay
drop() { # removes the window's files, only them, by their exact paths
  local f rc=0
  for f in "${MINE[@]}"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rm -f -- "$f"
    if [ -e "$f" ] || [ -L "$f" ]; then say "$f IS STILL THERE: remove it by hand"; rc=1; else say "$f ${DROPPED:-is not finished}: removed"; fi
  done
  theirs
  return $rc
}
the_end() {
  local rc=$?
  trap '' INT TERM HUP
  stop_step || rc=9
  link_says "at the end"; smart_says "at the end"
  [ -z "$LAST" ] || $LAST || rc=9
  drop || rc=1
  as_it_was || rc=1
  speed_back || rc=1
  swap_off || rc=1
  net_off || rc=1
  if [ -n "$WATCH" ]; then              # (a connection that hangs does not hold the window)
    kill "$WATCH" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$WATCH" 2>/dev/null || break; sleep 0.2; done
    kill -KILL "$WATCH" 2>/dev/null; wait "$WATCH" 2>/dev/null
  fi
  [ -n "$KEEPER" ] && kill -KILL "$KEEPER" 2>/dev/null
  [ -n "$DISKT" ] && kill -KILL "$DISKT" 2>/dev/null
  say "window over in $SECONDS s, exit code $rc; results in $OUT"
  exit "$rc"
}
traps() {
  trap the_end EXIT
  trap '' PIPE                          # the terminal gone: goes on to the end
  trap 'say "stopped by INT"; exit 130' INT
  trap 'say "stopped by TERM"; exit 143' TERM
  trap 'say "stopped by HUP"; exit 129' HUP
}
keeper() { # the script killed outright (KILL): its trap does not run, so this does what the_end would
  trap '' INT TERM HUP
  while kill -0 $$ 2>/dev/null; do sleep 1; done
  local p g i f
  read -r p g < "$OUT/step.pid" 2>/dev/null
  asker_first "$g" || g= p=
  if [ -n "$g" ] && [ -r "$g/cgroup.procs" ]; then for i in $(cat "$g/cgroup.procs"); do kill -KILL "$i" 2>/dev/null; done; fi
  [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  [ -n "$LAST" ] && $LAST
  [ -n "$WATCH" ] && kill "$WATCH" 2>/dev/null
  [ -n "$DISKT" ] && kill -KILL "$DISKT" 2>/dev/null
  [ -e "$OUT/made" ] && while read -r f; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rm -f -- "$f"
    if [ -e "$f" ]; then echo "the script was killed; $f IS STILL THERE"; else echo "the script was killed; $f ${DROPPED:-is not finished}: removed"; fi >> "$LOG"
  done < "$OUT/made"
  as_it_was
  speed_back
  swap_off
  net_off
}

# --- before anything is started ------------------------------------------------------
can_start() { # PROGRAM...: root, these programs, the sensors, the kernel's log
  local f
  [ "$EUID" = 0 ] || [ -n "$XSW_TEST" ] || quit 2 "not root: systemd-run and dmesg need it"
  for f in systemd-run taskset dmesg findmnt mountpoint md5sum awk sed grep tail stat "$@"; do command -v "$f" > /dev/null || quit 2 "no $f here"; done
  [ -n "$SOCZ" ] || quit 2 "no soc-thermal sensor"
  klog && [ -n "$KT" ] || quit 2 "dmesg cannot be read or has no time stamps"
  say "the kernel's log is watched from [$KT] on"
}
as_listed() { # FILE...: their md5 is that of md5sums.txt
  local f want have
  [ -r md5sums.txt ] || quit 2 "no md5sums.txt"
  for f in "$@"; do
    want=$(awk -v f="$f" '$2 == f { print $1 }' md5sums.txt); have=$(md5sum "$f" 2>/dev/null); have=${have%% *}
    [ -n "$want" ] && [ "$want" = "$have" ] || quit 2 "md5 of $f: ${have:-no file}, md5sums.txt has ${want:-none}: not started"
  done
  say "md5 of $*: as in md5sums.txt"
}
on_disk() { # MNT DEV: the device is mounted there, alone, by its name and by its number
  local src d
  src=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$1") || src="nothing"
  if [ "${src%% *}" != "$2" ] || [ "$(wc -l <<< "$src")" != 1 ]; then quit 2 "$1 has $src mounted, not $2 alone: not started"; fi
  d=$(mountpoint -d "$1" 2>/dev/null)
  [ -n "$d" ] && [ "$d" = "$(rd "$SYS/class/block/${2##*/}/dev")" ] || quit 2 "$1 is on device ${d:-unknown}, $2 is $(rd "$SYS/class/block/${2##*/}/dev"): not started"
}
free_bytes() { local b; b=$(findmnt -n -b -o AVAIL --mountpoint "$1" 2>/dev/null); b=${b//[^0-9]/}; echo "${b:-0}"; } # MNT: free, as df says
not_there() { # FILE...: none of these exists
  local f
  for f in "$@"; do if [ -e "$f" ] || [ -L "$f" ]; then quit 2 "$f exists already: not touched, not started"; fi; done
}
