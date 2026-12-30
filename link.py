"""Private IP link. No routes, keys or listeners in the host network."""

import asyncio as a
import getpass
import os
import shutil
import socket
import subprocess as sp
import sys
import tempfile
from pathlib import Path

PEER = "127.0.0.1"


def launch():
    if os.getuid() == 0:
        sys.exit("Run as an ordinary user, not root")
    with tempfile.TemporaryDirectory(prefix="zzh-", dir="/tmp") as tmp:
        d = Path(tmp)
        for key in ("host", "client"):
            sp.run(
                ["ssh-keygen", "-q", "-N", "", "-t", "ed25519", "-f", d / key],
                check=True,
            )
        (d / "known").write_text("lab " + (d / "host.pub").read_text())
        # Only the ARM test uses a host-side emulator. The native cold start
        # gets a private empty directory and no preinstalled APE loader.
        (d / "arm-loader").symlink_to(Path(sys.argv[2]).resolve())
        (d / "remote").mkdir(mode=0o700)
        (d / "run").write_text(f"""set -eu
umask 077
cd {d}/remote
export HOME="$PWD" TMPDIR="$PWD"
case "$SSH_ORIGINAL_COMMAND" in
    upload) cat > incoming && chmod 700 incoming && mv incoming zzh.com ;;
    native) exec /bin/sh "$PWD/zzh.com" start ;;
    resume) exec /bin/sh "$PWD/zzh.com" resume ;;
    arm-resume) exec qemu-aarch64 {d}/arm-loader "$PWD/zzh.com" resume ;;
    arm) exec qemu-aarch64 {d}/arm-loader "$PWD/zzh.com" start ;;
    attach) exec socat STDIO UNIX-CONNECT:{d}/app ;;
    *) exit 64 ;;
esac
""")
        (d / "config").write_text(f"""HostKey {d}/host
AuthorizedKeysFile {d}/client.pub
StrictModes no
UsePAM no
AuthenticationMethods publickey
DisableForwarding yes
PermitUserRC no
PermitTTY no
ForceCommand /bin/sh {d}/run
LogLevel ERROR
""")
        # Only the packet lab needs namespace capabilities. Keep sshd unprivileged.
        parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        env = dict(
            os.environ,
            ZZH_FD=str(child.fileno()),
            ZZH_HOST_NS=str(os.stat("/proc/self/ns/net").st_ino),
            ZZH_DIR=tmp,
            ZZH_USER=getpass.getuser(),
        )
        proc = sp.Popen(
            ["unshare", "-Urn", sys.executable, *sys.argv],
            env=env,
            pass_fds=[child.fileno()],
        )
        child.close()
        servers = []
        try:
            while True:
                _, fds, *_ = socket.recv_fds(parent, 1, 1)
                if not fds:
                    break
                with socket.socket(fileno=fds[0]) as conn:
                    servers.append(
                        sp.Popen(
                            [shutil.which("sshd"), "-i", "-e", "-f", d / "config"],
                            stdin=conn,
                            stdout=conn,
                        )
                    )
            sys.exit(proc.wait())
        finally:
            parent.close()
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            for server in servers:
                try:
                    server.wait(timeout=2)
                except sp.TimeoutExpired:
                    server.kill()
                    server.wait()


class Link:
    def __init__(self):
        # Never configure networking unless invoked inside the isolated lab.
        self.broker = socket.socket(fileno=int(os.environ["ZZH_FD"]))
        self.dir = Path(os.environ["ZZH_DIR"])
        if str(os.stat("/proc/self/ns/net").st_ino) == os.environ["ZZH_HOST_NS"]:
            sys.exit("refusing to shape host networking")
        sp.run(
            [
                "ip",
                "link",
                "set",
                "lo",
                "up",
                "mtu",
                "1500",
                "gso_max_segs",
                "1",
                "gso_ipv4_max_size",
                "1500",
            ],
            check=True,
        )
        self.handle = 0
        self.loop = a.get_running_loop()
        self.listener = socket.socket()
        self.listener.bind((PEER, 0))
        self.listener.listen()
        self.listener.setblocking(False)

    def shape(self, *args):
        # A new handle replaces the entire queue, including packets in flight.
        self.handle += 1
        sp.run(
            [
                "tc",
                "qdisc",
                "replace",
                "dev",
                "lo",
                "root",
                "handle",
                f"{self.handle}:",
                "netem",
                *args,
            ],
            check=True,
        )

    def counters(self):
        fields = Path("/proc/net/dev").read_text().split("lo:")[1].split()
        return int(fields[8]), int(fields[9])

    async def ssh(self, compress=False, command="attach"):
        d = self.dir
        args = [
            "ssh",
            "-F",
            "none",
            "-T",
            "-oBatchMode=yes",
            "-oIdentitiesOnly=yes",
            "-oIdentityAgent=none",
            "-oStrictHostKeyChecking=yes",
            "-oHostKeyAlias=lab",
            "-oGlobalKnownHostsFile=none",
            f"-oUserKnownHostsFile={d}/known",
            "-i",
            str(d / "client"),
            "-l",
            os.environ["ZZH_USER"],
            "-p",
            str(self.listener.getsockname()[1]),
            "-oCompression=" + ("yes" if compress else "no"),
            PEER,
            command,
        ]
        proc = await a.create_subprocess_exec(*args, stdin=sp.PIPE, stdout=sp.PIPE)
        try:
            conn, _ = await self.loop.sock_accept(self.listener)
            with conn:
                conn.setblocking(True)
                socket.send_fds(self.broker, [b"s"], [conn.fileno()])
            return proc
        except BaseException:
            proc.kill()
            await proc.wait()
            raise
