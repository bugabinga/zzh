#!/usr/bin/env python3
"""Rootless real netem for zzh: a QEMU guest router built from the installed kernel.

The running host kernel lacks sch_netem (its modules dir was updated away).
The newest /usr/lib/modules/*/vmlinuz ships it. That kernel boots under KVM with
a tiny initramfs assembled from host binaries (bash, iproute2, kmod, mount,
ping). The guest routes between two host taps inside a private user+net
namespace; both guest interfaces carry netem on egress.

No sudo, no downloads, no host network changes. Scratch lives in /tmp only.

  netem.py [--delay 100ms] [--loss 50%] probe
      Boot, ping the guest, print RTT and loss. One netem hop: RTT ≈ delay.
  netem.py [--delay ..] [--loss ..] run -- CMD
      Boot, wire a nested client namespace, run CMD in the namespace that owns
      the server side. Env for CMD: NETEM_PEER (bind servers here, two netem
      hops away), NETEM_CLIENT_NS (netns path for clients). Start clients with
      `netem.py client -- CMD`; forwarded RTT ≈ 2 x delay.
      The client namespace hangs on a third guest interface through a tap whose
      fd is passed to qemu: the host kernel has no veth/macvlan either.

Forwarded traffic crosses eth1 egress then eth0 egress, hence 2 x delay.
"""

import argparse
import fcntl
import glob
import os
import shutil
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

HOST0, GUEST0 = "10.237.0.1", "10.237.0.2"  # client side: tap0 / guest eth0
PEER, GUEST1 = "10.237.1.1", "10.237.1.2"  # server side: tap1 / guest eth1
CLIENT, GUEST2 = "10.237.9.1", "10.237.9.2"  # nested client namespace / guest eth2
IFF_TAP, IFF_NO_PI = 0x0002, 0x1000
TUNSETIFF, TUNSETPERSIST = 0x400454CA, 0x400454CB
BINS = [
    "/usr/bin/bash",
    "/usr/bin/ip",
    "/usr/bin/tc",
    "/usr/bin/kmod",
    "/usr/bin/modprobe",
    "/usr/bin/mount",
    "/usr/bin/ping",
    "/usr/bin/sleep",
]
MODULES = ("virtio_net", "net_failover", "failover", "sch_netem")

INIT = f"""#!/bin/sh
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
exec >/dev/console 2>&1
modprobe -q virtio_net; modprobe -q sch_netem || {{ echo NETEM-MODFAIL; sleep 5; }}
line=$(</proc/cmdline); netem=${{line##*netem=}}
ip link set eth0 up; ip link set eth1 up
ip link set eth2 up 2>/dev/null && ip addr add {GUEST2}/24 dev eth2
ip addr add {GUEST0}/24 dev eth0; ip addr add {GUEST1}/24 dev eth1
echo 1 > /proc/sys/net/ipv4/ip_forward
for d in /sys/class/net/eth*; do
  tc qdisc replace dev ${{d##*/}} root netem $netem || exit 1
done
echo NETEM-READY
while :; do sleep 5; done
"""


def sh(*cmd):
    return sp.run(cmd, check=True, text=True, capture_output=True)


def ldd_paths(bins):
    out = set()
    for b in bins:
        for line in sh("ldd", b).stdout.splitlines():
            parts = line.split()
            if "=>" in parts:
                out.add(parts[parts.index("=>") + 1])
            elif parts and parts[0].startswith("/lib") and "ld-" in parts[0]:
                out.add(parts[0])
    return sorted(out)


def copy_with_libs(src, root):
    """Copy the resolved file and create its soname symlink inside root."""
    real = Path(os.path.realpath(src))
    dst = root / str(real).lstrip("/")
    dst.parent.mkdir(parents=True, exist_ok=True)
    if not dst.exists():
        shutil.copy2(real, dst)
        dst.chmod(
            0o755
        )  # never carry setuid into the guest (mount is setuid on the host)
    link = root / str(src).lstrip("/")
    if link != dst and not link.exists():
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(os.path.relpath(real, start=os.path.dirname(src)))


def build(directory):
    newest = max(glob.glob("/usr/lib/modules/*/vmlinuz"), key=os.path.getmtime)
    ver = newest.split("/")[4]
    mods = Path(newest).parent
    cache = directory / "initrd.gz"
    work = Path(sh("mktemp", "-d", "/tmp/netem-build.XXXXXX").stdout.strip())
    root = work / "root"
    try:
        for b in BINS:
            copy_with_libs(b, root)
        for d in ("bin", "proc", "sys", "dev", "etc", f"usr/lib/modules/{ver}"):
            (root / d).mkdir(parents=True, exist_ok=True)
        (root / "bin/sh").symlink_to("/" + str(os.path.realpath(BINS[0])).lstrip("/"))
        (root / "lib").symlink_to("usr/lib")
        (root / "lib64").symlink_to("usr/lib64")
        for lib in ldd_paths(BINS):
            copy_with_libs(lib, root)
        moddir = root / f"usr/lib/modules/{ver}"
        for f in mods.glob("modules.*"):
            shutil.copy2(f, moddir / f.name)
        dep = [
            l
            for l in (mods / "modules.dep").read_text().splitlines()
            if any(l.split(":")[0].endswith(f"/{m}.ko.zst") for m in MODULES)
        ]
        (moddir / "modules.dep").write_text("\n".join(dep) + "\n")
        for line in dep:
            rel = line.split(":")[0]
            (moddir / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(mods / rel, moddir / rel)
        (root / "init").write_text(INIT)
        (root / "init").chmod(0o755)
        with cache.open("wb") as fh:
            sp.run(
                "find . | cpio -o -H newc --quiet | gzip -1",
                shell=True,
                cwd=root,
                stdout=fh,
                check=True,
            )
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return ver, cache


class Guest:
    """Owns taps, qemu and the netem profile for one invocation."""

    def __init__(self, delay, loss, log, extra_fd=None):
        self.delay, self.loss, self.log, self.extra_fd = (
            delay,
            loss,
            Path(log),
            extra_fd,
        )
        self.proc = None

    def __enter__(self):
        sh("ip", "link", "set", "lo", "up")
        for t in ("tap0", "tap1"):
            sh("ip", "tuntap", "add", "dev", t, "mode", "tap")
            sh("ip", "link", "set", t, "up")
        sh("ip", "addr", "add", f"{HOST0}/24", "dev", "tap0")
        sh("ip", "addr", "add", f"{PEER}/24", "dev", "tap1")
        Path("/proc/sys/net/ipv4/ip_forward").write_text("1")
        for t in ("tap0", "tap1"):
            Path(f"/proc/sys/net/ipv4/conf/{t}/rp_filter").write_text(
                "0"
            )  # path back runs via the guest, asymmetric
        Path("/proc/sys/net/ipv4/conf/all/rp_filter").write_text("0")
        ver, initrd = build(self.log.parent)
        self.log.unlink(missing_ok=True)
        self.proc = sp.Popen(
            [
                "qemu-system-x86_64",
                "-enable-kvm",
                "-cpu",
                "host",
                "-m",
                "512M",
                "-display",
                "none",
                "-no-reboot",
                "-serial",
                f"file:{self.log}",
                "-kernel",
                f"/usr/lib/modules/{ver}/vmlinuz",
                "-initrd",
                str(initrd),
                "-append",
                f"console=ttyS0 quiet net.ifnames=0 panic=-1 netem=delay {self.delay} loss {self.loss}",
                "-netdev",
                "tap,ifname=tap0,script=,downscript=,id=n0",
                "-device",
                "virtio-net-pci,netdev=n0",
                "-netdev",
                "tap,ifname=tap1,script=,downscript=,id=n1",
                "-device",
                "virtio-net-pci,netdev=n1",
            ]
            + (
                [
                    "-netdev",
                    f"tap,fd={self.extra_fd},id=n2",
                    "-device",
                    "virtio-net-pci,netdev=n2",
                ]
                if self.extra_fd is not None
                else []
            ),
            pass_fds=[] if self.extra_fd is None else [self.extra_fd],
            stderr=sp.DEVNULL,
        )
        if self.extra_fd is not None:
            os.close(self.extra_fd)
        for _ in range(150):
            if self.log.exists() and "NETEM-READY" in self.log.read_text(
                errors="replace"
            ):
                return self
            if self.proc.poll() is not None:
                break
            time.sleep(0.1)
        self.__exit__()
        raise SystemExit(
            f"netem guest failed: {self.log.read_text(errors='replace')[-800:] if self.log.exists() else 'no console'}"
        )

    def __exit__(self, *exc):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(3)
            except sp.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()


def probe(g):
    for target in (GUEST0, GUEST1):
        out = sp.run(
            ["ping", "-c", "12", "-i", "0.3", "-W", "2", target],
            check=False,
            text=True,
            capture_output=True,
        )
        print(f"ping {target} through guest netem (one hop, expect RTT ≈ {g.delay}):")
        for line in (out.stdout + out.stderr).splitlines():
            if "packets transmitted" in line or "rtt" in line:
                print("  " + line.strip())


def client_ns():
    """Fork a nested netns holding one tap; hand its fd to the caller for qemu.
    The namespace has no veth (host kernel lacks it): its only link is the
    guest's eth2, so client traffic really crosses the netem guest."""
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    pid = os.fork()
    if pid == 0:
        parent.close()
        try:
            os.unshare(os.CLONE_NEWNET)
            fd = os.open("/dev/net/tun", os.O_RDWR)
            fcntl.ioctl(
                fd, TUNSETIFF, struct.pack("16sH", b"tap2", IFF_TAP | IFF_NO_PI)
            )
            fcntl.ioctl(fd, TUNSETPERSIST, 1)
            socket.send_fds(child, [b"t"], [fd])
        except OSError as e:
            child.send(str(e).encode())
        while True:
            time.sleep(60)
    child.close()
    try:
        msg, fds, *_ = socket.recv_fds(parent, 64, 1)
    except ValueError:  # no fd arrived: the child reported an error instead
        msg, fds = parent.recv(64), []
    parent.close()
    if not fds:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        raise SystemExit(f"client tap failed: {msg.decode(errors='replace')}")
    return pid, f"/proc/{pid}/ns/net", fds[0]


def client(cmd):
    ns = os.environ.get("NETEM_CLIENT_NS") or sys.exit(
        "NETEM_CLIENT_NS not set; use `netem.py run`"
    )
    os.execvp("nsenter", ["nsenter", f"--net={ns}", *cmd])


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("--delay", default="100ms")
    ap.add_argument("--loss", default="50%")
    sub = ap.add_subparsers(dest="op", required=True)
    sub.add_parser("probe")

    for name in ("run", "client"):
        sub.add_parser(name).add_argument("cmd", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    cmd = getattr(args, "cmd", [])
    if cmd[:1] == ["--"]:
        cmd = cmd[1:]
    if args.op == "client":
        client(cmd)
    if not cmd and args.op == "run":
        ap.error("run needs a command after --")
    with tempfile.TemporaryDirectory(prefix="zzh-netem-") as tmp:
        return isolated(args, cmd, Path(tmp) / "console")


def isolated(args, cmd, log):
    if args.op == "probe":
        with Guest(args.delay, args.loss, log) as g:
            probe(g)
        return 0
    holder, ns, fd = client_ns()
    try:
        for link_cmd in (
            ["ip", "link", "set", "lo", "up"],
            ["ip", "link", "set", "tap2", "up"],
            ["ip", "addr", "add", f"{CLIENT}/24", "dev", "tap2"],
            ["ip", "route", "add", "default", "via", GUEST2],
        ):
            sh("nsenter", f"--net={ns}", *link_cmd)
        with Guest(args.delay, args.loss, log, extra_fd=fd) as g:
            sh(
                "ip",
                "route",
                "add",
                f"{CLIENT.rsplit('.', 1)[0]}.0/24",
                "via",
                GUEST0,
                "dev",
                "tap0",
            )
            os.environ.update(
                NETEM_PEER=PEER, NETEM_CLIENT_NS=ns, NETEM_CLIENT_PID=str(holder)
            )
            return sp.call(cmd)
    finally:
        os.kill(holder, 9)
        os.waitpid(holder, 0)


if __name__ == "__main__":
    # No environment flag can bypass isolation. Only the child of unshare
    # imports the module to enter main, never recurse via __main__.
    if sys.argv[1:2] == ["client"]:
        sys.exit(main())
    code = "import sys;sys.path.insert(0,sys.argv.pop(1));import netem;sys.exit(netem.main())"
    os.execvp(
        "unshare",
        [
            "unshare",
            "-Urn",
            sys.executable,
            "-IB",
            "-c",
            code,
            str(Path(__file__).resolve().parent),
            *sys.argv[1:],
        ],
    )
