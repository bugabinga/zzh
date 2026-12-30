"""Exercise terminal destruction with a separate TCP sshd, not a child proxy."""

import os
import pty
import select
import shlex
import shutil
import socket
import subprocess as sp
import sys

from live import BIN, lab, until


def trial(d, listener, action):
    flood = action != "idle"
    command = "echo $$ >pid; " + ("exec yes READY" if flood else "echo READY; exec cat")
    argv = [str(BIN), "-tt", "-F", str(d / "cfg"), "lab", command]
    if not flood:
        argv = ["bash", "--noprofile", "--norc", "-ic", shlex.join(argv) + "; exit"]
    pid, master = pty.fork()
    if not pid:
        os.execvp(argv[0], argv)
    child = None
    server = None
    try:
        with listener.accept()[0] as conn:
            server = sp.Popen(
                [shutil.which("sshd"), "-i", "-f", d / "server"],
                stdin=conn,
                stdout=conn,
                start_new_session=True,
            )
        output = b""
        while b"READY" not in output:
            assert select.select([master], [], [], 5)[0], output[-300:]
            output += os.read(master, 4096)
        child = int((d / "home/pid").read_text())
        if action == "term":
            os.kill(pid, 15)
        else:
            os.close(master)
            master = -1
        until(lambda: os.waitpid(pid, os.WNOHANG)[0])
        pid = None
        server.wait(timeout=4)
        until(lambda: not any(p.is_socket() for p in (d / "home/.cache/zzh").iterdir()))
        until(lambda: not os.path.exists(f"/proc/{child}"))
    finally:
        if master >= 0:
            os.close(master)
        if pid:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
        if server and server.poll() is None:
            server.terminate()
            server.wait(timeout=4)


def main(rounds):
    with lab() as d, socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(4)
        cfg = d / "cfg"
        cfg.write_text(
            "\n".join(
                line
                for line in cfg.read_text().splitlines()
                if "ProxyCommand" not in line
            )
            + f"\n HostName 127.0.0.1\n HostKeyAlias lab\n Port {listener.getsockname()[1]}\n"
        )
        for action in ["idle", "flood", "term"]:
            for _ in range(rounds):
                trial(d, listener, action)
            print(action, rounds, "clean exits", flush=True)


if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 20)
