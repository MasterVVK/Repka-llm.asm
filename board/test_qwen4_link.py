#!/usr/bin/env python3
"""test_qwen4_link.py: qwen4.sh start with LINK_GEN=2 on a made-up board: it refuses unless the Optane's PCIe line is at 5 GT/s, and never
asks a disk whose line did not come up. Nothing is started: the first file of SIZES is missing on purpose."""
import os, subprocess, sys, tempfile, shutil
B = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, B); from fakeboard import Board
def case(name, gen, state, want, conf="LINK_GEN=2"):
    t = tempfile.mkdtemp(); a = Board(t + "/a"); a.link(gen=gen); os.makedirs(t + "/pkg")
    for f in ("qwen4.sh", "optane.py"): shutil.copy(f"{B}/{f}", t + "/pkg")
    open(t + "/pkg/qwen4.conf", "w").write(f"SIZES='1 /nonexistent/file'\nMEM=100 TALK=8099 {conf}\n")
    if state: open(t + "/state", "w").write(state + "\n")
    open(t + "/q.sh", "w").write(f"SYS={a.d}/sys PROC={a.d}/proc MNT0=/ GEN2_STATE={t}/state SYSTEMD=(--user) UNIT=qwen4-test-{os.getpid()}\n")
    r = subprocess.run(["bash", t + "/pkg/qwen4.sh", "start"], env=dict(os.environ, QWEN4_TEST=t + "/q.sh", OPTANE_DEV="/dev/null"), capture_output=True, text=True)
    s = subprocess.run(["bash", t + "/pkg/qwen4.sh", "status"], env=dict(os.environ, QWEN4_TEST=t + "/q.sh", OPTANE_DEV="/dev/null"), capture_output=True, text=True)
    ok = r.returncode == 1 and want in r.stderr and (("Линия Optane после загрузки" in s.stdout) == bool(conf))
    print("ok  " if ok else "FAIL", name, "" if ok else [r.returncode, r.stderr[-400:], s.stdout[-300:]]); return ok
R = [case("at 8, wanted 5", 3, "8 not switched in 300 s, nothing written: the board is at work", "линия Optane не на 5 GT/s. Сейчас: the disk: on the bus, driver's state live; link 8 GT/s x1"),
     case("at 8, no service", 3, "", "Служба optane-gen2: после загрузки не работала"),
     case("down", 2, "down THE LINE DID NOT COME UP", "Диск трогать нельзя"),
     case("at 5", 2, "5 after 20 s of waiting", "файл /nonexistent/file отсутствует"),
     case("no LINK_GEN at 8", 3, "", "файл /nonexistent/file отсутствует", conf="")]
print(sum(R), "of", len(R), "right"); sys.exit(not all(R))
