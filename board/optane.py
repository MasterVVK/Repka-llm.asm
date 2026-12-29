#!/usr/bin/env python3
"""optane.py [line | all | clear]: the Optane and its PCIe link. Nothing is written to the disk and no setting is changed.

  line    one line: the link's speed and width, MaxPayload, the errors that the board's port remembers and has counted.
          The disk is asked for its SMART log first: when it does not answer within 2 s, the registers of the port are
          left alone, for the whole board may hang when they are read while the link is going
  all     that line, the disk's SMART log, its power states and which of them it may take by itself (NVMe admin commands
          02h page 02h, 06h, 0Ah: they only read)
  clear   sets the port's event counters to 0 (the word "clear" into the driver's own debugfs file), then the line

The counters of the port (Rockchip's driver, debugfs err_event) have 8 bits, some 4: 255 and 15 mean "so many or more".
OPTANE_DEVS in the environment ("/dev/nvme0 /dev/nvme1 ..."): a board with several such disks, each on a port of its own. Every
one of them is asked before any port is read, each has its part of the line, and the counters are those of their ports alone,
told port by port (fe150000 Receiver Error ...). Then the links have to be x1 at 8 GT/s with one MaxPayload at both ends.
Exit code: 0 the link is as after a boot (8 GT/s, or the generation in OPTANE_GEN; MaxPayload 256) and the disk is there,
1 it is not."""
import errno, fcntl, glob, os, signal, struct, sys, time

SYS = os.environ.get("SYS", "/sys")
DEV, GEN = os.environ.get("OPTANE_DEV", "/dev/nvme0"), int(os.environ.get("OPTANE_GEN", 3))
UE = {4: "DLP", 5: "SDES", 12: "PoisonedTLP", 13: "FCP", 14: "CmpltTO", 15: "CmpltAbrt", 16: "UnxCmplt", 17: "RxOF", 18: "MalfTLP", 19: "ECRC", 20: "UnsupReq"}
CE = {0: "RxErr", 6: "BadTLP", 7: "BadDLLP", 8: "Rollover", 12: "Timeout", 13: "AdvNonFatal", 14: "CorrInt", 15: "HeaderOF"}
FULL = {"SKP OS Parity Error": 15, "SYNC Header Error": 15, "CTL SKP OS Parity Error": 15}
DEVS = os.environ.get("OPTANE_DEVS", "").split()


def full(k):
    """the number at which the counter of this name stands still"""
    return FULL.get(k.split(" ", 1)[1] if DEVS and " " in k else k, 255)


def pci(dev):
    """the PCI device of the NVMe disk /dev/nvmeN, as the kernel has it"""
    return os.path.realpath(f"{SYS}/class/nvme/{os.path.basename(dev)}/device")


def port_of(dev):
    """the board's PCIe port above it by its name, fe150000.pcie; '' when the path does not tell"""
    return next((x for x in pci(dev).split("/") if x.endswith(".pcie")), "")


def events():
    """the files of the counters: of the ports of DEVS, else of every port"""
    if not DEVS: return sorted(glob.glob(SYS + "/kernel/debug/*.pcie/err_event"))
    return [f"{SYS}/kernel/debug/{p}/err_event" for p in sorted({port_of(d) for d in DEVS}) if p]


def clear():
    """the counters to 0, by the driver's own word for it"""
    for f in events():
        with open(f, "w") as o: o.write("clear")


def rd(path, no="?"):
    try:
        with open(path) as f: return f.read().strip()
    except OSError: return no


def port(path):
    """what the configuration space of a device says of its link; None when it cannot be read"""
    try: c = open(path + "/config", "rb").read()
    except OSError: return None
    if len(c) < 256 or c[:4] == b"\xff" * 4: return None
    u16, u32 = lambda a: struct.unpack_from("<H", c, a)[0], lambda a: struct.unpack_from("<I", c, a)[0]
    r, p, seen = {}, c[0x34], 0
    while p and seen < 48:
        if c[p] == 0x10:
            r["payload"], r["may"] = 128 << (u16(p + 8) >> 5 & 7), 128 << (u32(p + 4) & 7)
            r["gen"], r["width"], r["aspm"] = u16(p + 18) & 15, u16(p + 18) >> 4 & 63, u16(p + 16) & 3
        p, seen = c[p + 1], seen + 1
    p, seen = (0x100 if len(c) >= 4096 else 0), 0
    while p and seen < 48:
        h = u32(p)
        if h in (0, 0xffffffff): break
        if h & 0xffff == 1: r["ue"], r["ce"] = u32(p + 4), u32(p + 16)
        if h & 0xffff == 0x19: r["lanes"] = u32(p + 8) & 0xffff
        p, seen = h >> 20, seen + 1
    return r


def counters():
    """the port's event counters, name -> number; {} without the driver's file"""
    r = {}
    for f in events():
        for l in rd(f, "").splitlines():
            name, _, v = l.rpartition(":")
            if v.strip().startswith("0x"):
                try: r[(f.split("/")[-2].split(".")[0] + " " if DEVS else "") + name.strip()] = int(v, 16)
                except ValueError: pass
    return r


def told(c):
    """the counters that are not 0"""
    return ", ".join(f"{k} {v}{'+' if v >= full(k) else ''}" for k, v in c.items() if v) or "none"


def grown(a, b):
    """what counters b have more than a"""
    d = {k: v - a.get(k, 0) for k, v in b.items() if v != a.get(k, 0)}
    return ", ".join(f"{k} +{v}{' (full)' if b[k] >= full(k) else ''}" for k, v in d.items()) or "none"


def devices():
    """(the disk's PCI device, the port above it), by the disk's class; '' when there is none"""
    for d in sorted(glob.glob(SYS + "/bus/pci/devices/*")):
        if rd(d + "/class").startswith("0x0108"):
            up = os.path.dirname(os.path.realpath(d))
            return d, up if os.path.exists(up + "/config") else ""
    for d in sorted(glob.glob(SYS + "/bus/pci/devices/*")):
        if rd(d + "/class").startswith("0x0604"): return "", d
    return "", ""


def names(v, table):
    return " ".join(n for b, n in table.items() if v >> b & 1)


def answers(limit=2.0):
    """every disk answers a command in time"""
    return all(answers1(d, limit) for d in DEVS or [DEV])


def answers1(dev, limit):
    """this disk answers a command in time; asked by a child, which may hang"""
    child = os.fork()
    if not child:
        try: admin(os.open(dev, os.O_RDONLY), 0x02, 512, 0xffffffff, 127 << 16 | 2); r = 0
        except OSError as e: r = 0 if e.errno == errno.ENOTTY else 1             # (ENOTTY: not an NVMe disk: the tests)
        except BaseException: r = 1
        os._exit(r)
    end = time.monotonic() + limit
    while time.monotonic() < end:
        p, status = os.waitpid(child, os.WNOHANG)
        if p: return status == 0
        time.sleep(0.01)
    os.kill(child, signal.SIGKILL)                                               # (it ends when the kernel lets it go)
    return False


def lines():
    """line() of a board with several disks"""
    if not answers(): return "A DISK DOES NOT ANSWER (" + ", ".join(f"{os.path.basename(d)}: {rd(SYS + '/class/nvme/' + os.path.basename(d) + '/state', 'none')}" for d in DEVS) + "): the ports' registers are left alone", False
    s, right = [], True
    for dev in DEVS:
        name, disk = os.path.basename(dev), pci(dev)
        u, d, state = port(os.path.dirname(disk)), port(disk), rd(f"{SYS}/class/nvme/{name}/state", "none")
        if not (u and d): s.append(f"{name} on {port_of(dev) or 'no port'}: NOT on the bus, driver's state {state}"); right = False; continue
        e = " ".join(x for x in (names(u.get("ce", 0), CE), names(u.get("ue", 0), UE)) if x)
        s.append(f"{name} on {port_of(dev) or 'no port'}: driver's state {state}, link {({1: '2.5', 2: '5', 3: '8', 4: '16'}).get(u.get('gen'), '?')} GT/s x{u.get('width', '?')}, MaxPayload {u.get('payload', '?')}/{d.get('payload', '?')}"
                 + (", ASPM ON" if u.get("aspm") or d.get("aspm") else "") + f", the port remembers: {e or 'no error'}")
        right &= bool(port_of(dev)) and state == "live" and u.get("gen") == GEN and u.get("width") == 1 and u.get("payload") == d.get("payload")
    s.append(f"the ports' counters: {told(counters())}")
    return "; ".join(s), right


def line():
    """-> (the line, True when all is as after a boot)"""
    if DEVS: return lines()
    if not answers(): return f"the disk DOES NOT ANSWER, driver's state {rd(SYS + '/class/nvme/nvme0/state', 'none')}: the port's registers are left alone", False
    disk, up = devices()
    u, d = port(up) if up else None, port(disk) if disk else None
    state = rd(SYS + "/class/nvme/nvme0/state", "none")
    s = [f"the disk: {'on the bus' if d else 'NOT on the bus'}, driver's state {state}"]
    if u:
        s.append(f"link {({1: '2.5', 2: '5', 3: '8', 4: '16'}).get(u.get('gen'), '?')} GT/s x{u.get('width', '?')}, MaxPayload {u.get('payload', '?')}/{d.get('payload', '?') if d else '-'}"
                 + (", ASPM ON" if u.get("aspm") or (d or {}).get("aspm") else ""))
        e = " ".join(x for x in (names(u.get("ce", 0), CE), names(u.get("ue", 0), UE)) if x)
        s.append(f"the port remembers: {e or 'no error'}" + (f", errors on lane mask {u['lanes']:#x}" if u.get("lanes") else ""))
    s.append(f"the port's counters: {told(counters())}")
    return "; ".join(s), bool(u and d and state == "live" and u.get("gen") == GEN and u.get("payload") == d.get("payload") == 256)


def admin(fd, opcode, size, nsid=0, cdw10=0, cdw11=0):
    """an NVMe admin command that reads -> (the data, the result's dword)"""
    if opcode not in (0x02, 0x06, 0x0a): raise ValueError("only commands that read")
    buf = bytearray(max(size, 1))
    adr = (__import__("ctypes").c_char * len(buf)).from_buffer(buf)
    cmd = bytearray(struct.pack("<BBHIIIQQIIIIIIIIII", opcode, 0, 0, nsid, 0, 0, 0, __import__("ctypes").addressof(adr) if size else 0, 0, size, cdw10, cdw11, 0, 0, 0, 0, 30000, 0))
    rc = fcntl.ioctl(fd, 0xC0484E41, cmd)
    if rc: raise OSError(5, f"NVMe status {rc:#x}")
    del adr
    return bytes(buf), struct.unpack_from("<I", cmd, 68)[0]


def smart(b):
    n = lambda a: int.from_bytes(b[a:a + 16], "little")
    t, spare, least, used = struct.unpack_from("<HBBB", b, 1)
    warn, crit = struct.unpack_from("<II", b, 192)
    sensors = [v - 273 for v in struct.unpack_from("<8H", b, 200) if v]
    return dict(warning=b[0], c=t - 273, sensors=sensors, spare=spare, least=least, used=used, read_gb=n(32) * 512000 / 1e9, written_gb=n(48) * 512000 / 1e9, busy_min=n(96), cycles=n(112),
                hours=n(128), unsafe=n(144), media=n(160), errors=n(176), warn_min=warn, crit_min=crit)


def everything(dev=DEV):
    try: fd = os.open(dev, os.O_RDONLY)
    except OSError as e:
        print(f"SMART: {dev}: {e.strerror}"); return
    nvme = os.path.basename(dev)
    if DEVS: print(f"-- {nvme}")
    s = smart(admin(fd, 0x02, 512, 0xffffffff, 127 << 16 | 2)[0])
    print(f"SMART: critical warning {s['warning']:#x}, {s['c']} C{' (sensors ' + ' '.join(map(str, s['sensors'])) + ')' if s['sensors'] else ''}, spare {s['spare']} % (least {s['least']} %), "
          f"used {s['used']} %, read {s['read_gb']:.0f} GB, written {s['written_gb']:.0f} GB, busy {s['busy_min']} min")
    print(f"SMART: switched on {s['cycles']} times, {s['hours']} h; lost its power without a word {s['unsafe']} times; media errors {s['media']}; entries in the error log {s['errors']}; "
          f"minutes above the warning temperature {s['warn_min']}, above the critical one {s['crit_min']}")
    i = admin(fd, 0x06, 4096, 0, 1)[0]
    kelvin = struct.unpack_from("<HH", i, 266)
    print(f"disk: {i[24:64].decode('ascii', 'replace').strip()}, firmware {i[64:72].decode('ascii', 'replace').strip()}; warning at {kelvin[0] - 273 if kelvin[0] else '-'} C, critical at {kelvin[1] - 273 if kelvin[1] else '-'} C")
    for k in range(i[263] + 1):
        p, _, f, enter, leave = struct.unpack_from("<HBBII", i, 2048 + 32 * k)
        print(f"power state {k}: {p * (0.0001 if f & 1 else 0.01):.4g} W at most{', the disk does no work in it' if f & 2 else ''}; {enter} us to enter, {leave} us to leave")
    try: now = str(admin(fd, 0x0a, 0, 0, 2)[1] & 31)
    except OSError as e: now = f"? ({e})"
    s = f"power state now {now}; "
    if not i[265] & 1: s += "the disk changes it by itself never (no APST)"
    else:
        t, on = admin(fd, 0x0a, 256, 0, 0x0c)
        e = [(k, v >> 3 & 31, v >> 8 & 0xffffff) for k, v in enumerate(struct.unpack("<32Q", t)) if v >> 8 & 0xffffff]
        s += ("APST on: " + "; ".join(f"from {k} to {to} after {ms} ms without work" for k, to, ms in e)) if on & 1 else "APST off: the disk does not change it by itself"
    print(s + f"; the kernel's limit {rd(SYS + '/module/nvme_core/parameters/default_ps_max_latency_us')} us, of this disk {rd(SYS + '/class/nvme/' + nvme + '/power/pm_qos_latency_tolerance_us')}")
    os.close(fd)


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) == 2 else "line" if len(sys.argv) == 1 else ""
    if what not in ("line", "all", "clear"): sys.exit(__doc__)
    if what == "clear" and answers(): clear()
    text, right = line()
    print(text, flush=True)
    if what == "all":
        for dev in DEVS or [DEV]:
            try: everything(dev)
            except OSError as e: print("SMART:", e)
    sys.exit(0 if right else 1)
