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
import signal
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

import notice
import pictures
from live import BIN, Session, lab, until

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
                for line in Path("/etc/group").read_text().splitlines(True)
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
        self.rate = None  # bytes per second
        self.queue = 0.05  # seconds that packets may wait for the line
        self.line = {}  # when each direction is free again
        self.tcp = self.udp = self.moved = self.firewall = False
        self.tcp = self.udp = True
        self.opened = set()
        self.seen = []
        self.logins = 0
        self.server = None
        self.random = random.Random(1)
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        queue, count = [], 0
        while True:
            wait = max(0, queue[0][0] - time.monotonic()) if queue else 1
            if select.select([self.tun], [], [], wait)[0]:
                packet = bytearray(os.read(self.tun, 2048))
                if packet[0] >> 4 != 4 or not self.passes(packet):
                    continue
                at = time.monotonic()
                if self.rate:
                    # The server sends from its port, whoever its peer is.
                    down = len(packet) > 28 and self.downwards(packet)
                    at = max(at, self.line.get(down, 0)) + len(packet) / self.rate
                    if at - time.monotonic() > self.queue:
                        continue
                    self.line[down] = at
                count += 1
                heapq.heappush(queue, (at + self.delay, count, bytes(packet)))
            while queue and queue[0][0] <= time.monotonic():
                os.write(self.tun, heapq.heappop(queue)[2])

    def downwards(self, p):
        source = struct.unpack("!H", p[20:22])[0]
        return source == (self.server if p[9] == 17 else 2222)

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


def bulk(app, blob, during=None):
    """How long the server's bytes take, and the longest silence among them."""
    app.send(b"cat blob; echo do''ne\r")
    start = last = time.monotonic()
    got, longest = bytearray(app.pending), 0
    app.pending = b""
    while not got.endswith(b"done\n"):
        assert select.select([app.fd], [], [], 20)[0], len(got)
        got += os.read(app.fd, 65536)
        longest, last = max(longest, time.monotonic() - last), time.monotonic()
        if during and len(got) > len(blob) // 3:
            during()
            during = None
    assert got.endswith(blob + b"done\n"), "output is not what the server sent"
    return last - start, longest


def output(net, d, login, ready):
    """Much output: as fast as ssh, whole, and never stuck with a dead ssh."""
    blob = d / "home/blob"
    noise = random.Random(2).randbytes(4_000_000)
    text = b"".join(b"%d: a line of text\n" % i for i in range(100_000))
    quiet = {**os.environ, "ZZH_UDP": "no"}
    ways = {"ssh": ("ssh", None), "zzh in ssh": (BIN, quiet), "zzh": (BIN, None)}

    def prepare(app, name):
        ready(app, name == "zzh")
        # No line editor and no prompt between the bytes.
        app.send(b"trap : INT; stty -opost -echo; echo GO; ")
        app.send(b'while read -r x; do eval "$x"; done\r')
        app.read(b"GO\n")

    for rate in (None, 10_000_000):
        line = f"{rate // 10**6} MB/s" if rate else "fast line"
        for kind, data in (("noise", noise), ("text", text)):
            blob.write_bytes(data)
            took = {}
            for name, (program, env) in ways.items():
                with login(program, env) as app:
                    prepare(app, name)
                    net.rate = rate
                    took[name] = statistics.median(bulk(app, data)[0] for _ in range(5))
                    net.rate = None
            times = ", ".join(f"{k} {v:.2f} s" for k, v in took.items())
            print(f"{len(data) / 1e6:.1f} MB of {kind}, {line}: {times}", flush=True)
            assert took["zzh"] < 2 * took["ssh"] + 0.2  # busy machines vary
    blob.write_bytes(noise * 5)
    took = {}
    for name, (program, env) in ways.items():
        with login(program, env) as app:
            prepare(app, name)
            net.rate = 4_000_000
            waits = []
            for i in range(3):
                app.send(b"cat blob\r")
                end = time.monotonic() + 1.5
                while time.monotonic() < end:
                    if select.select([app.fd], [], [], 0.1)[0]:
                        os.read(app.fd, 65536)
                start = time.monotonic()
                app.send(b"\x03")
                app.send(b"echo sto''pped%d\r" % i)
                app.read(b"stopped%d" % i, timeout=20)
                waits.append(time.monotonic() - start)
            net.rate = None
            took[name] = statistics.median(waits)
    times = ", ".join(f"{k} {v:.2f} s" for k, v in took.items())
    print(f"Ctrl-C in 20 MB of output, 4 MB/s: {times}", flush=True)
    # Without the first ssh, datagrams carry all. Once that crawled at 17 KB/s.
    with login() as app:
        ready(app)
        app.cut()
        time.sleep(1)
        for _ in range(2):
            app.pending = b""
            start = time.monotonic()
            app.send(b"seq 370000; echo do''ne\r")
            app.read(b"done", timeout=30)
            took = time.monotonic() - start
            print(f"2.5 MB after a reconnect: {took:.2f} s", flush=True)
            assert took < 3
            time.sleep(1)
    # Loss is not congestion. Our own pacing once took 100 s for this.
    took = {}
    for name, program in (("ssh", "ssh"), ("zzh", BIN)):
        with login(program) as app:
            ready(app, name == "zzh")
            net.loss = 0.05
            times = []  # one unlucky packet can cost either of them 3 s
            for _ in range(3):
                app.pending = b""
                start = time.monotonic()
                app.send(b"seq 100000; echo do''ne\r")
                app.read(b"done", timeout=40)
                times.append(time.monotonic() - start)
            took[name] = statistics.median(times)
            net.loss = 0
    print(
        f"0.7 MB with 5% lost: ssh {took['ssh']:.1f} s, zzh {took['zzh']:.1f} s",
        flush=True,
    )
    assert took["zzh"] < 3 * took["ssh"] + 3
    assert took["zzh"] < 2 * took["ssh"] + 0.2  # busy machines vary
    blob.write_bytes(noise)

    def block(_):
        net.tcp = False

    for name, stop in (
        ("connection frozen", block),
        ("ssh frozen", Session.freeze),
        ("ssh killed", Session.cut),
    ):
        with login() as app:
            prepare(app, "zzh")
            net.rate = 10_000_000
            logins = net.logins
            took, silence = bulk(app, noise, lambda app=app, stop=stop: stop(app))
            net.rate = None
            print(
                f"{name} amid 4 MB: {took:.2f} s, longest silence {silence:.2f} s",
                flush=True,
            )
            assert silence < 1.5
            assert net.logins == logins
            app.send(b"exit 3\r")
            app.finish(3)
        net.tcp = True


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

        def login(program=BIN, env=None):
            argv = [program, "-tt", "-F", d / "cfg", "lab", "exec sh"]
            return Session(d, None, argv=argv, env=env)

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
            if "ZZH_TERMINAL" in os.environ:
                notice.network(net, d)
            output(net, d, login, ready)
            with login():
                spare = pictures.copy(d)
            pictures.programs(net, d, login, ready, spare)
            pictures.movies(net, d, login, ready, spare)
            took = pictures.back(
                d, lambda: Session(d, None, argv=[BIN, "-F", d / "cfg", "lab"]), spare
            )
            assert took < 5, "nobody answers datagrams any more"
            # Without ssh, but alive: the shell must not be offered to others.
            with login() as app:
                ready(app)
                app.cut()
                time.sleep(0.3)
                with Session(d, None, argv=[BIN, "-F", d / "cfg", "lab"]) as other:
                    other.send(b"echo oth''er; exit\r")
                    assert b"Return to it?" not in other.read(b"other")
                    other.finish()
                app.send(b"echo mi''ne; exit\r")
                app.read(b"mine")
                app.finish()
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
            # Nobody else is offered a shell in use, though its terminal takes nothing.
            with login() as app:
                ready(app)
                app.send(b"yes 0123456789 | head -n 1000000; echo fi''nished\r")
                time.sleep(2)
                for _ in range(3):
                    with Session(d, None, argv=[BIN, "-F", d / "cfg", "lab"]) as other:
                        other.send(b"echo mi''ne\r")
                        other.read(b"mine", timeout=9)
                        assert b"Return to it" not in other.pending
                        other.send(b"exit\r")
                        other.finish()
                app.pending = b""
                app.read(b"finished", timeout=40)
                app.send(b"exit\r")
                app.finish()
            print("paused terminal: the shell stays with its user", flush=True)
            # Close the laptop. Its network comes back a moment after it wakes.
            net.seen.clear()
            with login() as app:
                ready(app)
                ssh = app.child()
                for late in (0, 1.5):
                    for pid in (app.app.pid, ssh):
                        os.kill(pid, signal.SIGSTOP)
                    time.sleep(14)
                    net.udp = net.tcp = late == 0
                    net.seen.clear()
                    start = time.monotonic()
                    for pid in (app.app.pid, ssh):
                        os.kill(pid, signal.SIGCONT)
                    time.sleep(late)
                    net.udp = net.tcp = True
                    up = time.monotonic()
                    until(
                        lambda up=up: any(
                            at > up and source == net.server
                            for at, source, *_ in net.seen
                        )
                    )
                    took = time.monotonic() - up
                    print(
                        f"woken, network back after {late} s: in touch {took:.2f} s later",
                        flush=True,
                    )
                    assert took < 0.6 and app.child() == ssh
                app.send(b"exit\r")
                app.finish()
                assert b"reconnecting" not in app.app.stderr.read()
            # A cloud server knows only an inner address nobody can reach.
            outer = run.read_text()
            run.write_text(outer.replace("1 10.9.0.2 2222", "1 172.31.0.5 2222"))
            with login() as app:
                ready(app)
                app.cut()
                app.send(b"echo clo''ud\r")
                app.read(b"cloud", timeout=1)
                app.send(b"exit\r")
                app.finish()
                said = app.app.stderr.read()
                assert b"Authenticated" not in said and b"Transferred" not in said, said
            run.write_text(outer)
            print("server behind address translation: datagrams find it", flush=True)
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
