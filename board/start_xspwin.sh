#!/bin/bash
# start_xspwin.sh BOARD SOURCE KEY DIR [SCRIPT]: from the host that may log in to both boards: starts DIR/xspwin.sh (or
# SCRIPT, another window that reads from a second board: xsfwin.sh) on BOARD
# (user@address) with an ssh agent that can do one thing there: log in to SOURCE. The agent is this script's own, holds
# only KEY, for 3 minutes, bound to the way BOARD > SOURCE (ssh-add -h; OpenSSH 8.9 or later on all three), and is
# gone as soon as the window says that it is not needed any more. The window goes on without this script.
# With the word "try" for DIR nothing is started: it only shows that the way is open and any other is not.
set -u
[ $# = 4 ] || [ $# = 5 ] || { sed -n '2,8p' "$0"; exit 2; }
BOARD=$1 SOURCE=$2 KEY=$3 DIR=$4 SCRIPT=${5:-xspwin.sh}
eval "$(ssh-agent -s)" > /dev/null || exit 1
trap 'ssh-agent -k > /dev/null; echo "the agent is gone"' EXIT
ssh-add -q -t 180 -h "$BOARD" -h "${BOARD#*@}>$SOURCE" "$KEY" || exit 1
SSH="ssh -A -T -o BatchMode=yes -o ConnectTimeout=10 -o ControlPath=none -i $KEY"
if [ "$DIR" = try ]; then
  $SSH "$BOARD" 'ssh-add -l; O="-T -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ControlPath=none"
    ssh $O '"$SOURCE"' "echo the way to the source is open: \$(hostname)"
    ssh $O '"$BOARD"' true && echo "ANOTHER WAY IS OPEN TOO" || echo "another way (to the board itself) is closed"'
  exit
fi
$SSH "$BOARD" "cd '$DIR' && { nohup bash $SCRIPT > nohup.out 2>&1 < /dev/null & }
  for ((i = 0; i < 100; i++)); do grep -q -E 'the agent is not needed|window over' nohup.out && break; sleep 1; done; cat nohup.out"
