#!/bin/bash
# xspcopy.sh: the pipe of xspwin.sh's step "pack". The sender and its list go to the other board through ssh's standard
# input and stay in its memory; the bytes come back into the program that writes them here. By the environment that
# xspwin.sh sets: KIND=recipe: xs_send.py and xspack-arm64; KIND=files: filecopy.py on both boards.
set -o pipefail
BOOT='import os,sys
b=sys.stdin.buffer
p=b.read(int(sys.argv[2]))
r=memoryview(b.read())
f=os.memfd_create("list")
while r: r=r[os.write(f,r):]
n=sys.argv[1]
sys.argv=[n,"/proc/self/fd/%d"%f]+sys.argv[3:]
exec(compile(p,n,"exec"),{"__name__":"__main__"})'
case $KIND in
  recipe) sender=xs_send.py list=$RECIPE args="'$MODEL' ${OVERLAY:+--overlay '$OVERLAY'} --only $ONLY --rate $RATE";;
  files) sender=filecopy.py list=$LIST args="send $RATE";;
  *) echo "KIND=$KIND"; exit 2;;
esac
writer() {
  if [ "$KIND" = recipe ]; then ./xspack-arm64 --recipe "$RECIPE" $OUTS ${IO:+--io $IO} ${LEAVE:+--leave $LEAVE}
  else python3 -I filecopy.py "$LIST" recv "$DIR"; fi
}
cat $sender "$list" |
  $SSH "$SRC" "exec nice -n 10 taskset -c 0-3 python3 -I -c '$BOOT' $sender $(stat -c %s $sender) $args" |
  writer
