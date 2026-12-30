"""Run installed zzh over guest netem without moving sshd into a user namespace."""

import os
import subprocess as sp
import sys
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path

from live import Session, lab, now, until


@contextmanager
def running(*cmd):
    p = sp.Popen(cmd)
    try:
        yield p
    finally:
        p.terminate()
        p.wait(timeout=5)


def bridge(d):
    peer = os.environ["NETEM_PEER"]
    ns = os.environ["NETEM_CLIENT_NS"]
    with (
        running(
            "socat",
            f"TCP4-LISTEN:2200,bind={peer},reuseaddr,fork",
            f"UNIX-CONNECT:{d}/server.sock",
        ) as server,
        running(
            "nsenter",
            f"--net={ns}",
            "socat",
            f"UNIX-LISTEN:{d}/client.sock,fork",
            f"TCP4:{peer}:2200,nodelay",
        ) as client,
    ):
        while (
            not (d / "done").exists()
            and server.poll() is None
            and client.poll() is None
        ):
            time.sleep(0.1)


def test(d):
    with Session(d, "stty raw -echo; echo online; exec cat") as app:
        start = now()
        app.read(b"online\n", timeout=40)
        print(f"cold: {now() - start:.3f}s", flush=True)
        for trial in ["echo", "resume", "echo"]:
            payload = os.urandom(128)
            start = now()
            if trial == "resume":
                app.cut()
            app.send(payload)
            assert app.read(length=len(payload), timeout=40) == payload
            print(f"{trial}: {now() - start:.3f}s", flush=True)


def main():
    with lab() as d, ExitStack() as stack:
        cfg = d / "cfg"
        original = next(
            line for line in cfg.read_text().splitlines() if "ProxyCommand" in line
        )
        stack.enter_context(
            running(
                "socat",
                f"UNIX-LISTEN:{d}/server.sock,fork",
                f"EXEC:{original.split('ProxyCommand ')[1]}",
            )
        )
        cfg.write_text(
            cfg.read_text().replace(
                original, f" ProxyCommand socat - UNIX-CONNECT:{d}/client.sock"
            )
        )
        guest = sp.Popen(
            [
                sys.executable,
                "-B",
                Path(__file__).with_name("netem.py"),
                "--delay",
                "40ms",
                "--loss",
                "1%",
                "run",
                "--",
                sys.executable,
                "-B",
                __file__,
                "bridge",
                d,
            ]
        )
        try:
            until(lambda: (d / "client.sock").exists() or guest.poll() is not None, 30)
            assert guest.poll() is None
            test(d)
        finally:
            (d / "done").touch()
            guest.wait(timeout=15)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        bridge(Path(sys.argv[2]))
    else:
        main()
