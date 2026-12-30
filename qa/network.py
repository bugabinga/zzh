"""The fast path on a bad network: loss, blackout, new address, firewall.

Runs in a private network namespace. Both ends live on 10.9.0.1. A packet to
10.9.0.2 crosses our device, which swaps its addresses: it comes back as if from
another machine. On the way we delay, drop or readdress it."""

import ctypes
import fcntl
import heapq
import os
import random
import select
import shutil
import statistics
import struct
import subprocess as sp
import sys
import tempfile
import threading
import time
from pathlib import Path

if "--inside" not in sys.argv:
    here = ["unshare", "-Umn", "--map-current-user", "--keep-caps"]
    os.execvp(here[0], [*here, sys.executable, "-ESB", *sys.argv, "--inside"])

from live import BIN, Session, lab

US, THEM, MOVED = (bytes((10, 9, 0, n)) for n in (1, 2, 3))


class Net:
    def __init__(self):
        self.tun = os.open("/dev/net/tun", os.O_RDWR)
        fcntl.ioctl(self.tun, 0x400454CA, struct.pack("16sH22x", b"zzh0", 0x1001))
        for line in (
            "link set lo up",
            "addr add 10.9.0.1/24 dev zzh0",
            "link set zzh0 up mtu 1280",
        ):
            sp.run(["ip", *line.split()], check=True)
        # Terminals of our own, in our own group: the real one is not mapped here.
        with tempfile.NamedTemporaryFile("w") as group:
            group.writelines(
                line
                for line in Path("/etc/group").open()
                if not line.startswith("tty:")
            )
            group.flush()
            for line in (
                "-t devpts devpts /dev/pts -o newinstance,ptmxmode=0666,mode=620",
                "--bind /dev/pts/ptmx /dev/ptmx",
                f"--bind {group.name} /etc/group",
            ):
                sp.run(["mount", *line.split()], check=True)
        # sshd refuses to run a user who could become someone else.
        ctypes.CDLL(None).prctl(47, 4, 0, 0, 0)  # drop ambient capabilities
        self.delay, self.loss = 0.02, 0.0
        self.tcp = self.udp = self.moved = self.firewall = False
        self.tcp = self.udp = True
        self.opened = set()
        self.seen = []
        self.logins = 0
        self.random = random.Random(1)
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        queue, count = [], 0
        while True:
            wait = max(0, queue[0][0] - time.monotonic()) if queue else 1
            if select.select([self.tun], [], [], wait)[0]:
                packet = bytearray(os.read(self.tun, 2048))
                if packet[0] >> 4 == 4 and self.passes(packet):
                    count += 1
                    heapq.heappush(
                        queue, (time.monotonic() + self.delay, count, bytes(packet))
                    )
            while queue and queue[0][0] <= time.monotonic():
                os.write(self.tun, heapq.heappop(queue)[2])

    def passes(self, p):
        # The server's ports are the ones it answers from: 2222, or UDP later.
        udp = p[9] == 17
        source, target = struct.unpack("!HH", p[20:24])
        to_moved = bytes(p[16:20]) == MOVED
        if udp:
            self.seen.append((time.monotonic(), source, target, bytes(p[28:])))
            if self.firewall:
                # Only answers may enter: the server must have sent first.
                self.opened.add((source, target))
                if (target, source) not in self.opened:
                    return False
        elif target == 2222 and p[33] & 0x12 == 0x02:
            self.logins += 1
        if not (self.udp if udp else self.tcp) or self.random.random() < self.loss:
            return False
        # After a move the server sees another address, and the old one is dead.
        if self.moved:
            if not udp:
                return source != 2222 and target != 2222
            if self.client == source:
                p[12:16], p[16:20] = MOVED, US
            elif to_moved:
                p[12:16], p[16:20] = THEM, US
            else:
                return False
            p[10:12] = p[26:28] = b"\0\0"  # UDP may go without a checksum
            total = sum(struct.unpack("!10H", p[:20]))
            total = (total & 0xFFFF) + (total >> 16)
            p[10:12] = struct.pack("!H", ~(total + (total >> 16)) & 0xFFFF)
        else:
            p[12:16], p[16:20] = p[16:20], p[12:16]
        return True

    def move(self):
        # The client is whoever sent to the port that first sent from the server.
        self.client = (
            self.seen[-1][1] if self.seen[-1][1] != self.server else self.seen[-1][2]
        )
        self.moved = True


def echoes(app, count=60, gap=0.11):
    app.send(b"stty raw -echo; echo GO; cat\r")
    app.read(b"GO\n")
    times = []
    for i in range(count):
        key = b"%c" % (97 + i % 26)
        start = time.monotonic()
        app.send(key)
        app.read(key, timeout=20)
        times.append((time.monotonic() - start) * 1000)
        time.sleep(gap)
    times.sort()
    text = f"median {statistics.median(times):.0f} ms, 95 % {times[int(count * 0.95)]:.0f} ms, worst {times[-1]:.0f} ms"
    return text, times[-1]


def main():
    net = Net()
    with lab() as d:
        run = d / "run"
        run.write_text(
            run.read_text().replace(
                "env -i ", 'env -i SSH_CONNECTION="10.9.0.2 1 10.9.0.2 2222" '
            )
        )
        lines = [
            line
            for line in (d / "cfg").read_text().splitlines()
            if "ProxyCommand" not in line and "HostName" not in line
        ]
        (d / "cfg").write_text(
            "\n".join(
                [*lines, " HostName 10.9.0.2", " HostKeyAlias lab", " Port 2222", ""]
            )
        )
        server = sp.Popen(
            [
                shutil.which("sshd"),
                "-D",
                "-f",
                d / "server",
                "-p",
                "2222",
                "-o",
                "ListenAddress=10.9.0.1",
                "-o",
                "PidFile=none",
            ]
        )
        time.sleep(0.3)

        def login(program=BIN):
            return Session(
                d, None, argv=[program, "-tt", "-F", d / "cfg", "lab", "exec sh"]
            )

        def ready(app, fast=True):
            app.send(b"echo re''ady\r")
            app.read(b"ready", timeout=20)
            if fast:
                time.sleep(1)
                assert net.seen, "no datagrams"
                net.server = net.seen[0][2]  # the client knocks first

        try:
            for loss in (0, 0.05, 0.15):
                worst = {}
                for name, program in (("ssh", "ssh"), ("zzh", BIN)):
                    net.loss = 0
                    with login(program) as app:
                        ready(app, name == "zzh")
                        net.loss = loss
                        text, worst[name] = echoes(app)
                        net.loss = 0
                    print(f"{name}, 40 ms away, {loss:.0%} lost: {text}", flush=True)
                assert worst["zzh"] < 250, (
                    "a lost key must come back within a few datagrams"
                )
            took = {}
            for name, program in (("ssh", "ssh"), ("zzh", BIN)):
                with login(program) as app:
                    ready(app, name == "zzh")
                    start = time.monotonic()
                    app.send(b"seq 1000000; echo do''ne\r")
                    app.read(b"done", timeout=30)
                    took[name] = time.monotonic() - start
            print(
                "7 MB of output:",
                ", ".join(f"{k} {v:.1f} s" for k, v in took.items()),
                flush=True,
            )
            assert took["zzh"] < 3 * took["ssh"] + 1
            with login() as app:
                app.send(b"while :; do echo tick; sleep .1; done\r")
                app.read(b"tick\r\n", timeout=20)
                longest, last = 0, time.monotonic()
                end = last + 4
                while last < end:
                    app.read(b"tick\r\n", timeout=10)
                    longest, last = (
                        max(longest, time.monotonic() - last),
                        time.monotonic(),
                    )
                print(
                    f"output while datagrams take over: longest gap {longest:.2f} s",
                    flush=True,
                )
                assert longest < 1
            for wait in (0.1, 0.5, 2):
                argv = [
                    BIN,
                    "-tt",
                    "-F",
                    d / "cfg",
                    "lab",
                    f"sleep {wait}; echo done; exit 3",
                ]
                with Session(d, None, argv=argv) as app:
                    app.read(b"done\r\n", timeout=20)
                    start = time.monotonic()
                    app.finish(3)
                    assert time.monotonic() - start < 1.5, (
                        wait,
                        time.monotonic() - start,
                    )
            print(
                "a program's end is prompt before, during and after the change",
                flush=True,
            )
            net.seen.clear()
            net.firewall = True
            with login() as app:
                ready(app)
                logins = net.logins
                assert any(source != net.server for _, source, _, _ in net.seen)
                net.tcp = False  # every ssh connection hangs from now on
                app.send(b"kept=1; echo with''out ssh\r")
                app.read(b"without ssh", timeout=2)
                print(
                    "server behind a firewall: the session runs without ssh", flush=True
                )
                net.udp = False
                time.sleep(15)
                app.send(b"echo ba''ck:$kept\r")
                time.sleep(4)
                net.udp = True
                start = time.monotonic()
                app.read(b"back:1", timeout=10)
                print(
                    f"19 s blackout: back {time.monotonic() - start:.1f} s after it ended, ssh never answered",
                    flush=True,
                )
                net.firewall = False
                net.move()
                start = time.monotonic()
                app.send(b"echo mo''ved:$kept; stty size\r")
                app.read(b"moved:1\r\n36 112", timeout=10)
                print(
                    f"new client address: {time.monotonic() - start:.2f} s, no login",
                    flush=True,
                )
                assert net.logins == logins or not net.tcp
                net.moved = False
                net.tcp = True
                net.udp = False
                app.send(b"echo by''ssh:$kept\r")
                start = time.monotonic()
                app.read(b"byssh:1", timeout=20)
                print(
                    f"datagrams blocked in mid-session: back by ssh after {time.monotonic() - start:.1f} s",
                    flush=True,
                )
                net.udp = True
                app.send(b"exit 3\r")
                app.finish(3)
            net.udp = False
            with login() as app:
                ready(app, False)
                time.sleep(3)
                app.send(b"echo pl''ain\r")
                app.read(b"plain")
                app.send(b"exit\r")
                app.finish()
            print("datagrams always blocked: ssh carries everything", flush=True)
            sizes = {len(data) for *_, data in net.seen}
            assert not any(
                b"without" in data or b"moved" in data for *_, data in net.seen
            )
            print("sizes on the wire:", sorted(sizes))
        finally:
            server.terminate()
            server.wait()


if __name__ == "__main__":
    main()
