"""Private client TAP → KVM router → private server TAP. No host shaping.

Only run inside unshare -Urn, via impaired.py. The installed kernel provides
sch_netem even when the running kernel no longer has matching modules.
"""

import fcntl
import glob
import os
import shutil
import struct
import subprocess as sp
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

PEER, SERVER_GW = "10.237.1.1", "10.237.1.2"
CLIENT, CLIENT_GW = "10.237.9.1", "10.237.9.2"
BINS = [
    "/usr/bin/bash",
    "/usr/bin/ip",
    "/usr/bin/tc",
    "/usr/bin/kmod",
    "/usr/bin/modprobe",
    "/usr/bin/mount",
    "/usr/bin/sleep",
]
MODULES = ("virtio_net", "net_failover", "failover", "sch_netem")

INIT = f"""#!/bin/sh
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
exec >/dev/console 2>&1
set -e
modprobe -q virtio_net; modprobe -q sch_netem
ip addr add {SERVER_GW}/24 dev eth0
ip addr add {CLIENT_GW}/24 dev eth1
echo 1 > /proc/sys/net/ipv4/ip_forward
for dev in eth0 eth1; do
  ip link set "$dev" up
  tc qdisc replace dev "$dev" root netem delay 40ms loss 1%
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
        dst.chmod(0o755)  # Never copy setuid into the guest.
    link = root / str(src).lstrip("/")
    if link != dst and not link.exists():
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(os.path.relpath(real, start=os.path.dirname(src)))


def build(directory):
    newest = max(glob.glob("/usr/lib/modules/*/vmlinuz"), key=os.path.getmtime)
    ver = newest.split("/")[4]
    mods = Path(newest).parent
    cache = directory / "initrd.gz"
    root = directory / "root"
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
            [
                "bash",
                "-o",
                "pipefail",
                "-c",
                "find . | cpio -o -H newc --quiet | gzip -1",
            ],
            cwd=root,
            stdout=fh,
            check=True,
        )
    return newest, cache


def tap(ip, gateway):
    fd = os.open("/dev/net/tun", os.O_RDWR)
    # TUNSETIFF: IFF_TAP | IFF_NO_PI. Each namespace owns one tap0.
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH", b"tap0", 0x1002))
    sh("ip", "link", "set", "tap0", "up")
    sh("ip", "addr", "add", f"{ip}/24", "dev", "tap0")
    sh("ip", "route", "add", "default", "via", gateway)
    return fd


@contextmanager
def router(directory, server, client):
    kernel, initrd = build(directory)
    log = directory / "console"
    proc = sp.Popen(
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
            f"file:{log}",
            "-kernel",
            kernel,
            "-initrd",
            str(initrd),
            "-append",
            "console=ttyS0 quiet net.ifnames=0 panic=-1",
            "-netdev",
            f"tap,fd={server},id=n0",
            "-device",
            "virtio-net-pci,netdev=n0",
            "-netdev",
            f"tap,fd={client},id=n1",
            "-device",
            "virtio-net-pci,netdev=n1",
        ],
        pass_fds=(server, client),
    )
    try:
        for _ in range(150):
            if log.exists() and "NETEM-READY" in log.read_text(errors="replace"):
                yield
                return
            if proc.poll() is not None:
                break
            time.sleep(0.1)
        raise RuntimeError(
            log.read_text(errors="replace")[-800:] if log.exists() else "no console"
        )
    finally:
        proc.terminate()
        try:
            proc.wait(3)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()


def isolated():
    # Keep both namespaces alive by descriptor, not by a sleeping process.
    original = os.open("/proc/self/ns/net", os.O_RDONLY)
    server = tap(PEER, SERVER_GW)
    os.unshare(os.CLONE_NEWNET)
    client = tap(CLIENT, CLIENT_GW)
    ns = os.open("/proc/self/ns/net", os.O_RDONLY)
    os.setns(original, os.CLONE_NEWNET)
    os.environ.update(NETEM_PEER=PEER, NETEM_CLIENT_NS=f"/proc/{os.getpid()}/fd/{ns}")
    with (
        tempfile.TemporaryDirectory(prefix="zzh-netem-") as tmp,
        router(Path(tmp), server, client),
    ):
        return sp.call(sys.argv[1:])


if __name__ == "__main__":
    # No environment flag can bypass isolation. Only the child of unshare
    # imports the module to enter isolated, never recurse via __main__.
    code = "import sys;sys.path.insert(0,sys.argv.pop(1));import netem;sys.exit(netem.isolated())"
    os.execvp(
        "unshare",
        [
            "unshare",
            "-Urn",
            sys.executable,
            "-ISB",
            "-c",
            code,
            str(Path(__file__).resolve().parent),
            *sys.argv[1:],
        ],
    )
