"""Drive a zzh client against the qa/freebsd-guest.sh guest from a real PTY.

Gates: command output from the FreeBSD PTY, SIGKILL of the local ssh child, automatic
reconnect, same shell PID and tty name afterwards, clean exit, owner socket removed.
usage: python3 qa/freebsd-drive.py ZZH_BIN WORK_DIR [PORT]
WORK_DIR comes from `qa/freebsd-guest.sh up`. Use the default build to exercise automatic selection.
"""

import os
import re
import signal
import subprocess as sp
import sys
import time
from pathlib import Path

import pexpect

ZZH, WORK = sys.argv[1], Path(sys.argv[2])
PORT = sys.argv[3] if len(sys.argv) > 3 else "2222"
HOST = "tester@127.0.0.1"
KEY = WORK / "id_throwaway"
KNOWN = WORK / "known_hosts"
SSH = [
    "ssh",
    "-F",
    "/dev/null",
    "-T",
    "-o",
    "IdentitiesOnly=yes",
    "-o",
    "BatchMode=yes",
    "-o",
    f"UserKnownHostsFile={KNOWN}",
    "-o",
    "StrictHostKeyChecking=yes",
    "-i",
    str(KEY),
    "-p",
    PORT,
    HOST,
]
T0 = time.monotonic()
LOG = (WORK / "client.log").open("w", encoding="utf-8", errors="replace")


def say(msg):
    line = f"### {time.monotonic() - T0:6.1f}s {msg}"
    LOG.write(line + "\n")
    LOG.flush()
    print(line, flush=True)


def ssh_child(pid, skip=()):
    for _ in range(200):  # up to 10 s for a (re)connect to fork ssh
        found = [
            p
            for p in children(pid)
            if Path(f"/proc/{p}/comm").read_text().strip() == "ssh" and p not in skip
        ]
        if found:
            return found[0]
        time.sleep(0.05)
    raise AssertionError("client did not fork ssh")


def children(pid):
    return [
        int(p) for p in Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    ]


def guest(cmd):
    return sp.run(
        SSH + [cmd], capture_output=True, text=True, check=True, timeout=15
    ).stdout.strip()


def guest_grep(cmd):
    out = guest(cmd)
    return "\n".join("    " + l for l in out.splitlines() if l.strip())


app = pexpect.spawn(
    ZZH,
    [
        "-F",
        "/dev/null",
        "-i",
        str(KEY),
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        f"UserKnownHostsFile={KNOWN}",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "BatchMode=yes",
        "-p",
        PORT,
        HOST,
    ],
    encoding="utf-8",
    codec_errors="replace",
    dimensions=(24, 80),
    timeout=120,
)
app.logfile_read = LOG
try:
    say(f"spawned {ZZH} pid={app.pid}")
    app.sendline("echo M1-$$-$(uname -srm | tr ' ' _)-$(id -un); tty")
    app.expect(r"M1-(\d+)-(FreeBSD_[\d.]+-RELEASE_amd64)-(\w+)")
    pid1 = int(app.match.group(1))
    say(
        f"VERIFIED command over PTY: shell pid={pid1} {app.match.group(2)} user={app.match.group(3)}"
    )
    app.expect(r"(/dev/(pts/\d+|tty\w*))\s*\r?\n")
    tty1 = app.match.group(1)
    app.sendline("echo M2-$$-$(tty)")
    app.expect(rf"M2-{pid1}-(\S+)")
    assert app.match.group(1) == tty1, f"tty changed: {app.match.group(1)} != {tty1}"
    say(f"VERIFIED stable PTY: pid={pid1} tty={tty1}")

    image = guest("file ~/.cache/zzh/h-*")
    assert "ELF 64-bit" in image and "FreeBSD" in image, image
    stamp = guest('stat -f "%i %m %z" ~/.cache/zzh/h-*')
    say(f"VERIFIED native FreeBSD payload: {image}")
    ssh1 = ssh_child(app.pid)
    say(f"guest before kill:{guest_grep('ps -o pid,ppid,tty,comm -U tester -t pts/0')}")
    os.kill(ssh1, signal.SIGKILL)
    say(f"SIGKILLed local ssh pid {ssh1}")
    ssh2 = ssh_child(app.pid, skip=(ssh1,))
    say(
        f"VERIFIED reconnect: new local ssh pid {ssh2} (was {ssh1}); guest now:{guest_grep('ps -o pid,ppid,tty,comm -U tester -t pts/0')}"
    )

    # The client emits no status into the TTY during resume; input is queued and replayed after reattach.
    app.sendline("echo M3-$$-$(tty)")
    app.expect(rf"M3-(\d+)-({re.escape(tty1)}|\S+)", timeout=90)
    pid3, tty3 = int(app.match.group(1)), app.match.group(2)
    assert (pid3, tty3) == (pid1, tty1), (
        f"after reconnect pid/tty=({pid3},{tty3}) != ({pid1},{tty1})"
    )
    say(f"VERIFIED reconnect: same shell pid={pid3} same tty={tty3}")

    assert guest('stat -f "%i %m %z" ~/.cache/zzh/h-*') == stamp, (
        "helper replaced on resume"
    )
    app.sendline("exit")
    app.expect(pexpect.EOF, timeout=60)
    status = app.wait()
    say(f"{'VERIFIED' if status == 0 else 'UNEXPECTED'} exit: client status={status}")
finally:
    if app.status is None:
        app.close(force=True)

left = guest(
    "cd ~/.cache/zzh 2>/dev/null && ls -la | sed 1d | awk '{print $1, $NF}'; pgrep -l '^h-' || echo 'no owner process'"
)
say(
    f"guest after exit (socket must be gone, h-<hash> upload is the warm cache by design):\n{left}"
)
assert not any(
    re.fullmatch(r"[0-9a-f]{32}", l.split()[-1]) for l in left.splitlines()
), "session socket left behind"
assert "no owner process" in left, "owner process left behind"
say(
    f"VERIFIED cleanup: socket unlinked, no owner process; total {time.monotonic() - T0:.1f}s"
)
LOG.close()
sys.exit(0 if status == 0 else 4)
