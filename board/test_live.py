"""test_live.py: live.py on made-up registers; a thread plays the port"""
import os, struct, subprocess, sys, tempfile, threading, time
S = os.path.join(os.path.dirname(os.path.abspath(__file__)), "live.py"); E = 0x70
def put(p, b):
    os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "wb").write(b if isinstance(b, bytes) else b.encode())
def case(name, code, want, what="go", speed=3, mounted=False, load="0.10", state="live", busy=False, tells=True, after=(2, 1, 0, 1), disk=True, writes=2):
    t = tempfile.mkdtemp(); D = t + "/sys/bus/pci/devices/"; P, N = D + "0000:00:00.0/", D + "0000:01:00.0/"
    c = bytearray(256); struct.pack_into("<I", c, 0, 0x35881d87); c[0x34] = 0x40; c[0x40:0x42] = b"\x01\x70"; c[0x70:0x72] = b"\x10\x00"
    st = lambda s, w, tr, up: s | w << 4 | tr << 11 | up << 13
    struct.pack_into("<I", c, E + 0x0c, 0x413 | tells << 20); struct.pack_into("<H", c, E + 0x10, 0x40); struct.pack_into("<H", c, E + 0x12, st(speed, 1, 0, 1)); struct.pack_into("<H", c, E + 0x30, 3)
    put(P + "config", bytes(c)); put(P + "class", "0x060400\n"); put(N + "class", "0x010802\n"); put(N + "config", struct.pack("<I", 0x27808086) + bytes(252))
    put(t + "/sys/class/nvme/nvme0/state", state + "\n"); put(t + "/sys/class/block/nvme0n1/stat", "1 2 3\n"); put(t + "/sys/kernel/debug/fe150000.pcie/err_event", "Receiver Error: 0x0\n")
    put(t + "/proc/mounts", "/dev/nvme0n1p1 /x ext4 ro\n" if mounted else "/dev/mmcblk0p1 / ext4 rw\n"); put(t + "/proc/swaps", "Filename\n"); put(t + "/proc/loadavg", load + " 0 0 1/2 3\n"); os.makedirs(t + "/out")
    stop = []
    def play():
        n = 0
        while not stop:
            time.sleep(0.02); n += 1
            if busy: put(t + "/sys/class/block/nvme0n1/stat", f"{n} 2 3\n")
            x = open(P + "config", "rb").read()
            if len(x) == 256 and x[E + 0x10] & 0x20:
                seen.append(x[E + 0x30] & 15)
                if not disk: put(N + "config", b"\xff" * 256)
                y = bytearray(x); y[E + 0x10] &= ~0x20; struct.pack_into("<H", y, E + 0x12, st(*after))
                f = os.open(P + "config", os.O_WRONLY); os.pwrite(f, bytes(y), 0); os.close(f)
    seen = []; th = threading.Thread(target=play); th.start()
    r = subprocess.run([sys.executable, "-I", S, what], env=dict(os.environ, SYS=t + "/sys", PROC=t + "/proc", OUT=t + "/out"), capture_output=True, text=True); stop.append(1); th.join()
    n = open(P + "config", "rb").read(); touched = 2 if seen else 0
    bad = [] if r.returncode == code and want in r.stdout and touched == writes and (not seen or seen == [2]) and (writes or n == bytes(c)) else [r.returncode, r.stdout[-300:], r.stderr[-300:], seen]
    if what == "go":
        L = open(t + "/out/" + os.listdir(t + "/out")[0]).read()
        if writes and not L.index("the port's registers") < L.index("err_event" if "err_event" in L else "fe150000.pcie") < L.index("writes:"): bad.append("log order")
    print("ok  " if not bad else "FAIL", name, bad or ""); return not bad
R = [case("done", 0, "the disk answers"), case("look", 0, "go would start", "look", writes=0), case("line lost", 1, "THE LINE IS NOT", after=(1, 0, 1, 0)), case("stays at 8", 1, "THE LINE IS NOT", after=(3, 1, 0, 1)),
     case("falls to 2.5", 1, "THE LINE IS NOT", after=(1, 1, 0, 1)), case("disk lost", 1, "THE DISK DOES NOT ANSWER", disk=False), case("mounted", 2, "is mounted", mounted=True, writes=0), case("busy board", 2, "at work", load="3.2", writes=0),
     case("busy disk", 2, "the disk is at work", busy=True, writes=0), case("dead", 2, "not live", state="dead", writes=0), case("slow already", 2, "not at 8 GT/s", speed=1, writes=0), case("does not tell", 2, "does not tell", tells=False, writes=0)]
print(sum(R), "of", len(R), "right"); sys.exit(not all(R))
