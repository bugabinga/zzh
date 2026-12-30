"""Recover both ways: Linux → FreeBSD and FreeBSD → its own sshd."""

import gzip
import hashlib
import os
import re
import signal
import subprocess as sp
import sys
import tempfile
import termios
import time
from pathlib import Path

from live import BIN, Session, until

ARM = sys.argv[1] == "aarch64"
PORT = 2223 if ARM else 2222
ARCH = "arm64-aarch64" if ARM else "amd64"
IMAGE = f"FreeBSD-15.2-RELEASE-{ARCH}-BASIC-CLOUDINIT-ufs.raw.xz"
URL = f"https://download.freebsd.org/releases/VM-IMAGES/15.2-RELEASE/{'aarch64' if ARM else 'amd64'}/Latest/{IMAGE}"
SHA256 = (
    "1e97e2a124638e1f05fd3e8e766a317daaba829db5479eeebb831089269d361a"
    if ARM
    else "0a163002c31149591c02e95eafa1c6ef72578f2f51cce79d466d321140669c0d"
)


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
 Port {PORT}
 User tester
 IdentityFile {d}/key
 IdentitiesOnly yes
 IdentityAgent none
 BatchMode yes
 ConnectTimeout 10
 UserKnownHostsFile {d}/known
 GlobalKnownHostsFile none
 StrictHostKeyChecking yes
""")


def exercise(d, vm):
    flags = ["-F", d / "cfg", "lab"]

    def ssh(cmd):
        return sp.check_output(["ssh", *flags, cmd], timeout=40, text=True).strip()

    def ready():
        time.sleep(1)
        if vm.poll() is not None:
            raise RuntimeError("FreeBSD guest exited before SSH became available")
        return (
            sp.run(
                ["ssh", "-oStrictHostKeyChecking=accept-new", *flags, "true"],
                stderr=sp.DEVNULL,
                timeout=15,
                check=False,
            ).returncode
            == 0
        )

    until(ready, 420 if ARM else 150)
    assert ssh("uname -srm") == "FreeBSD 15.2-RELEASE " + ("arm64" if ARM else "amd64")

    def recover(argv, guest=False):
        def identity(geometry):
            app.send(b'echo SESSION-$$-$(tty)-$(stty size)-e"nd"\r')
            out = app.read(b"-end\r\n", timeout=50)
            match = re.search(rb"SESSION-(\d+)-(/dev/pts/\d+)-(\d+ \d+)-end", out)
            assert match and match[3] == geometry, out
            return match[1], match[2]

        def transport():
            return int(ssh("pgrep -P $(pgrep -x zzh) -x ssh")) if guest else app.child()

        with Session(d, None, argv=argv) as app:
            before = identity(b"36 112")
            if guest:
                killed = transport()
                ssh(f"kill -9 {killed}")
            else:
                killed = app.cut()
            termios.tcsetwinsize(app.tty, (47, 125))
            app.app.send_signal(signal.SIGWINCH)
            assert identity(b"47 125") == before
            replacement = transport()
            assert replacement and replacement != killed
            print(
                f"{'Guest' if guest else 'Host'} SSH {killed} → {replacement}, same PID and PTY {before}",
                flush=True,
            )
            app.send(b"exit 17\r")
            app.finish(17)

    recover([BIN, *flags])
    image = ssh("sha256 -q ~/.cache/zzh/h-*")
    assert (
        image
        == hashlib.sha256(gzip.decompress(Path(sys.argv[2]).read_bytes())).hexdigest()
    ), image
    stamp = 'stat -f "%i %m %z" ~/.cache/zzh/h-*'
    cached = ssh(stamp)
    with Path(sys.argv[3]).open("rb") as client:
        sp.run(
            ["ssh", *flags, "cat >zzh && chmod 700 zzh"],
            stdin=client,
            timeout=60,
            check=True,
        )
    ssh(
        'ssh-keygen -q -t ed25519 -N "" -f .ssh/local && cat .ssh/local.pub >>.ssh/authorized_keys && ssh -i .ssh/local -oStrictHostKeyChecking=accept-new 127.0.0.1 true'
    )
    recover(["ssh", "-tt", *flags, "exec ./zzh -i .ssh/local 127.0.0.1"], guest=True)
    assert ssh(stamp) == cached
    ssh('cd ~/.cache/zzh && test -z "$(find . -type s)" && ! pgrep -l "^h-"')


def main():
    if not __debug__ or os.getuid() == 0:
        raise SystemExit("Run as an ordinary user with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="zzh-freebsd-", dir=None) as tmp:
        d = Path(tmp)
        prepare(d)
        # Never daemonize. Reap our own child before removing its disk.
        vm = sp.Popen(
            [
                *(
                    [
                        "qemu-system-aarch64",
                        "-machine",
                        "virt",
                        "-cpu",
                        "max",
                        "-accel",
                        "tcg",
                        "-bios",
                        "/usr/share/edk2/aarch64/QEMU_EFI.fd",
                    ]
                    if ARM
                    else [
                        "qemu-system-x86_64",
                        "-machine",
                        "q35",
                        "-accel",
                        "kvm",
                        "-cpu",
                        "host",
                    ]
                ),
                "-m",
                "1024",
                "-smp",
                "2",
                "-drive",
                "file=disk,format=raw,if=virtio,cache=unsafe",
                "-drive",
                "file=seed.iso,format=raw,if=virtio,media=cdrom,readonly=on",
                "-netdev",
                f"user,id=n0,restrict=on,hostfwd=tcp:127.0.0.1:{PORT}-:22",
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
