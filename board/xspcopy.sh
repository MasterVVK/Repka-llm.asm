#!/bin/bash
# xspcopy.sh: the pipe of xspwin.sh's step "pack": xs_send.py and the recipe go to the other board through ssh's
# standard input and stay in its memory; the pieces come back into xspack-arm64. By the environment that xspwin.sh sets.
set -o pipefail
BOOT='import os,sys
b=sys.stdin.buffer
p=b.read(int(sys.argv[1]))
r=memoryview(b.read())
f=os.memfd_create("recipe")
while r: r=r[os.write(f,r):]
sys.argv=["xs_send.py","/proc/self/fd/%d"%f]+sys.argv[2:]
exec(compile(p,"xs_send.py","exec"),{"__name__":"__main__"})'
cat xs_send.py "$RECIPE" |
  $SSH "$SRC" "exec nice -n 10 taskset -c 0-3 python3 -I -c '$BOOT' $(stat -c %s xs_send.py) '$MODEL' --only xs0 --rate $RATE" |
  ./xspack-arm64 --recipe "$RECIPE" --xs0 "$FILE"
