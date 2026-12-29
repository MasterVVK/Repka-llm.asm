#!/usr/bin/env python3
"""live.py look | go: the Optane's PCIe line from 8 to 5 GT/s while the board runs. No setting of the start is changed: the next start of
the board, a plain restart too, brings 8 GT/s back. This script knows no way back.

ONLY WITH THE OWNER'S WORD AND THE OWNER BESIDE THE POWER PLUG: if the line does not come up again, whoever asks the disk may hang the whole board.

  look  reads the port's and the disk's configuration and says whether go would start; nothing is written
  go    look; everything known goes to a file on the main disk (and is synced) before the first write; then two writes to the PORT's registers, none to
        the disk's: the target speed (Link Control 2) = 5 GT/s, and the bit "retrain" (Link Control). Then the port alone is asked, and only when it
        says that the line is up, the disk, once.
Exit code: 0 done, the disk answers at 5 GT/s; 1 it does not: nothing more is done, switch the power off; 2 not started, nothing written."""
import os, struct, sys, time

SYS, PROC, OUT = os.environ.get("SYS", "/sys"), os.environ.get("PROC", "/proc"), os.environ.get("OUT", os.path.dirname(os.path.abspath(__file__)))
PORT, DISK, NVME = "0000:00:00.0", "0000:01:00.0", "nvme0"
D = SYS + "/bus/pci/devices/"
log = None


def say(s):
    s = time.strftime("%H:%M:%S ", time.gmtime()) + s; print(s, flush=True)
    if log: log.write(s + "\n"); log.flush(); os.fsync(log.fileno())


def no(s): say(s + ": not started, nothing written"); sys.exit(2)


def config(dev):
    with open(D + dev + "/config", "rb") as f: return f.read(256)


def express(c):
    p, n = c[0x34], 0
    while p and n < 48:
        if c[p] == 0x10: return p
        p, n = c[p + 1], n + 1
    return None


def u16(c, a): return struct.unpack_from("<H", c, a)[0]


def line(c, e):                                       # speed, width, training, up
    s = u16(c, e + 0x12); return s & 15, s >> 4 & 63, s >> 11 & 1, s >> 13 & 1


def rd(p):
    try:
        with open(p) as f: return f.read().strip()
    except OSError: return None


def look():
    c, d = config(PORT), config(DISK)
    if rd(D + PORT + "/class") != "0x060400" or rd(D + DISK + "/class") != "0x010802": no("the port or the disk is not where it was")
    e = express(c)
    if e is None or c[:4] == b"\xff" * 4 or d[:4] == b"\xff" * 4: no("the port or the disk does not answer")
    s = line(c, e)
    say(f"the port {c[:4].hex()}, PCI Express capability at {e:#x}: speed {s[0]}, width x{s[1]}, training {s[2]}, line up {s[3]}; Link Control {u16(c, e + 0x10):#06x}, Link Control 2 {u16(c, e + 0x30):#06x}")
    if s[:3] != (3, 1, 0): no("the line is not at 8 GT/s x1")
    if u16(c, e + 0x30) & 15 != 3: no("the target speed is not 8 GT/s")
    if not struct.unpack_from("<I", c, e + 0x0c)[0] >> 20 & 1 or not s[3]: no("the port does not tell whether the line is up: it could not be seen afterwards")
    if rd(f"{SYS}/class/nvme/{NVME}/state") != "live": no("the disk is not live")
    if NVME in open(PROC + "/mounts").read(): no("the disk is mounted")
    if NVME in (rd(PROC + "/swaps") or ""): no("there is swap on the disk")
    a = rd(f"{SYS}/class/block/{NVME}n1/stat"); time.sleep(3); b = rd(f"{SYS}/class/block/{NVME}n1/stat")
    if a is None or a != b: no("the disk is at work")
    if float(rd(PROC + "/loadavg").split()[0]) > 1.5: no("the board is at work: " + rd(PROC + "/loadavg"))
    return c, d, e


def go():
    global log
    log = open(f"{OUT}/live-{time.strftime('%Y%m%d-%H%M%S', time.gmtime())}.log", "w")
    c, d, e = look()
    say("the port's registers: " + c.hex()); say("the disk's registers: " + d.hex())
    for f in sorted(os.listdir(SYS + "/kernel/debug")) if os.path.isdir(SYS + "/kernel/debug") else []:
        if f.endswith(".pcie"): say(f"{f}: " + "; ".join((rd(f"{SYS}/kernel/debug/{f}/err_event") or "?").splitlines()))
    os.sync()
    fd = os.open(D + PORT + "/config", os.O_RDWR)
    say("writes: Link Control 2, target speed 5 GT/s; then Link Control, retrain"); os.sync()
    os.pwrite(fd, struct.pack("<H", u16(c, e + 0x30) & ~15 | 2), e + 0x30)
    os.pwrite(fd, struct.pack("<H", u16(c, e + 0x10) | 0x20), e + 0x10)
    os.close(fd)
    end = time.monotonic() + 2
    while True:                                       # the port's own registers: they answer without the line too
        time.sleep(0.1); s = line(config(PORT), e)
        if s == (2, 1, 0, 1) or time.monotonic() > end: break
    say(f"the port says: speed {s[0]}, width x{s[1]}, training {s[2]}, line up {s[3]}")
    if s != (2, 1, 0, 1): say("THE LINE IS NOT AT 5 GT/s x1: the disk is not asked, nothing more is done; switch the power off"); return 1
    time.sleep(1); d = config(DISK)                   # the one question to the disk
    if d[:4] == b"\xff" * 4: say("THE DISK DOES NOT ANSWER: nothing more is done; switch the power off"); return 1
    say(f"the disk answers, its driver says {rd(f'{SYS}/class/nvme/{NVME}/state')}: 5 GT/s x1"); return 0


if __name__ == "__main__":
    w = sys.argv[1:]
    if w == ["look"]: look(); say("go would start")
    elif w == ["go"]: sys.exit(go())
    else: sys.exit(__doc__)
