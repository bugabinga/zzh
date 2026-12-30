"""Cold deployment and recovery on an ephemeral FreeBSD amd64 guest."""

import hashlib
import os
import re
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

from live import BIN, Session, until

IMAGE = "FreeBSD-15.2-RELEASE-amd64-BASIC-CLOUDINIT-ufs.raw.xz"
URL = (
    f"https://download.freebsd.org/releases/VM-IMAGES/15.2-RELEASE/amd64/Latest/{IMAGE}"
)
SHA256 = "0a163002c31149591c02e95eafa1c6ef72578f2f51cce79d466d321140669c0d"


def prepare(d):
    print("Downloading", IMAGE, flush=True)
    sp.run(
        [
            "curl",
            "-fsS",
            "--retry",
            "4",
            "--retry-all-errors",
            "--max-time",
            "900",
            "-o",
            d / IMAGE,
            URL,
        ],
        check=True,
    )
    with (d / IMAGE).open("rb") as image:
        if hashlib.file_digest(image, "sha256").hexdigest() != SHA256:
            raise ValueError("FreeBSD image checksum mismatch")
    sp.run(
        [
            "bash",
            "-o",
            "pipefail",
            "-c",
            'xz -dc "$1" | dd of=disk bs=4M conv=sparse status=none',
            "sh",
            IMAGE,
        ],
        cwd=d,
        check=True,
    )
    (d / IMAGE).unlink()
    sp.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", "key"], cwd=d, check=True
    )
    # FreeBSD rejects public keys for locked accounts.
    (d / "user-data").write_text(f"""#cloud-config
ssh_pwauth: false
disable_root: true
package_update: false
package_upgrade: false
users:
  - name: tester
    shell: /bin/sh
    lock_passwd: false
    ssh_authorized_keys:
      - {(d / "key.pub").read_text().strip()}
runcmd:
  - pw unlock tester || true
""")
    (d / "meta-data").write_text("instance-id: zzh\nlocal-hostname: zzh\n")
    sp.run(
        [
            "genisoimage",
            "-quiet",
            "-output",
            "seed.iso",
            "-volid",
            "cidata",
            "-joliet",
            "-rock",
            "user-data",
            "meta-data",
        ],
        cwd=d,
        check=True,
    )
    (d / "cfg").write_text(f"""Host lab
 HostName 127.0.0.1
 Port 2222
 User tester
 IdentityFile {d}/key
 IdentitiesOnly yes
 IdentityAgent none
 BatchMode yes
 ConnectTimeout 3
 UserKnownHostsFile {d}/known
 GlobalKnownHostsFile none
 StrictHostKeyChecking yes
""")


def exercise(d, vm):
    flags = ["-F", d / "cfg", "lab"]

    def ssh(cmd):
        return sp.check_output(["ssh", *flags, cmd], timeout=15, text=True).strip()

    def ready():
        time.sleep(1)
        if vm.poll() is not None:
            raise RuntimeError("FreeBSD guest exited before SSH became available")
        return (
            sp.run(
                ["ssh", "-oStrictHostKeyChecking=accept-new", *flags, "true"],
                stderr=sp.DEVNULL,
                timeout=8,
                check=False,
            ).returncode
            == 0
        )

    until(ready, 120)
    with Session(d, None, argv=[BIN, *flags]) as app:

        def identity():
            app.send(b"echo SESSION-$$-$(tty)-$(uname -srm)-$(id -un)\r")
            out = app.read(b"-tester\r\n")
            match = re.search(
                rb"SESSION-(\d+)-(/dev/pts/\d+)-FreeBSD 15\.2-RELEASE amd64-tester", out
            )
            assert match, out
            return match.groups()

        before = identity()
        image = ssh("sha256 -q ~/.cache/zzh/h-*")
        assert image == hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest(), (
            image
        )
        stamp = 'stat -f "%i %m %z" ~/.cache/zzh/h-*'
        cached = ssh(stamp)
        killed = app.cut()
        assert identity() == before
        replacement = app.child()
        assert replacement and replacement != killed
        assert ssh(stamp) == cached
        print(
            f"FreeBSD SSH {killed} → {replacement}, same PID and PTY {before}, warm cache: {image}"
        )
        app.send(b"exit\r")
        app.finish()
    ssh('cd ~/.cache/zzh && test -z "$(find . -type s)" && ! pgrep -l "^h-"')


def main():
    if not __debug__ or os.getuid() == 0:
        raise SystemExit("Run as an ordinary user with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="zzh-freebsd-", dir="/tmp") as tmp:
        d = Path(tmp)
        prepare(d)
        # Never daemonize. Reap our own child before removing its disk.
        vm = sp.Popen(
            [
                "qemu-system-x86_64",
                "-machine",
                "q35",
                "-accel",
                "kvm",
                "-cpu",
                "host",
                "-m",
                "1024",
                "-smp",
                "2",
                "-drive",
                "file=disk,format=raw,if=virtio,cache=unsafe",
                "-drive",
                "file=seed.iso,format=raw,if=virtio,media=cdrom,readonly=on",
                "-netdev",
                "user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22",
                "-device",
                "virtio-net-pci,netdev=n0",
                "-display",
                "none",
                "-serial",
                "file:serial.log",
            ],
            cwd=d,
        )
        try:
            exercise(d, vm)
        finally:
            vm.terminate()
            try:
                vm.wait(5)
            except sp.TimeoutExpired:
                vm.kill()
                vm.wait()


if __name__ == "__main__":
    main()
