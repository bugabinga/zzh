"""zzh: last screen wins. Linux-only, local fault lab, never a remote login."""

import asyncio as a
import os
import pty
import socket
import struct
import subprocess as sp
import sys
import time
import tty
from contextlib import AsyncExitStack, closing
from pathlib import Path

from link import PEER, Link, launch

now = time.monotonic
APE = Path("zig-out/bin/zzh.com").resolve()


class VT:
    """The lab talks to the shipped executable, never a host libghostty."""

    def __init__(self, arm=False):
        loader = ["qemu-aarch64", sys.argv[2]] if arm else ["/bin/sh"]
        self.proc = sp.Popen([*loader, APE, "vt"], stdin=sp.PIPE, stdout=sp.PIPE)

    def close(self):
        self.proc.stdin.close()
        self.proc.stdout.close()
        assert self.proc.wait(timeout=3) == 0

    def request(self, op, data=b""):
        self.proc.stdin.write(struct.pack("!cI", op, len(data)) + data)
        self.proc.stdin.flush()
        length = self.proc.stdout.read(4)
        assert len(length) == 4, f"helper exited during {op!r}"
        n = int.from_bytes(length)
        assert n <= 1024 * 1024 + 1
        result = self.proc.stdout.read(n)
        assert len(result) == n
        if op in (b"S", b"D") and result == b"!":
            raise OverflowError("Ghostty checkpoint exceeds 1 MiB")
        return result

    def feed(self, data):
        self.request(b"F", data)

    def screen(self, vt=False):
        return self.request(b"V" if vt else b"P")


async def proof(link):
    async def remote(cmd, data=b""):
        proc = await link.ssh(command=cmd, compress=cmd == "upload")
        try:
            out, _ = await proc.communicate(data)
            assert proc.returncode == 0, f"{cmd}: ssh exit {proc.returncode}"
            return out
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()

    image = APE.read_bytes()
    directory = link.dir / "remote"
    assert not list(directory.iterdir())
    before, _ = link.counters()
    await remote("upload", image)
    uploaded = link.counters()[0] - before
    assert (directory / "zzh.com").read_bytes() == image
    print(
        f"APE  {len(image):,} B → {uploaded:,} loopback bytes via ssh -C, cold upload"
    )
    for cmd in ("native", "arm"):
        key = b"42" if cmd == "native" else b"73"
        ssh = await link.ssh(command=cmd)
        try:
            ssh.stdin.write(key + b"\n")
            first = (await ssh.stdout.readline()).strip()
            pid = first.removeprefix(b"ready:" + key + b":")
            assert pid.isdigit(), f"{cmd}: no shell PID"
        finally:
            if ssh.returncode is None:
                ssh.kill()
            await ssh.wait()
        assert ssh.returncode == -9
        marker = directory / "drained"
        async with a.timeout(5):
            while not marker.exists():
                await a.sleep(0.01)
        marker.unlink()
        snapshot = await remote("resume" if cmd == "native" else "arm-resume", b"19\n")
        assert snapshot.startswith(b"GHOSTSNP")
        with closing(VT(arm=cmd == "native")) as replica:
            replica.request(b"R", snapshot)
            replica.feed(b"\xa6\x8a")
            assert replica.screen() == "alt:🦊".encode()
            replica.feed(b"\x1b[?1049l")
            assert replica.screen() == first + b"\noffline\nkey:19:" + pid, (
                replica.screen()
            )
        direction = "x86_64 → ARM64" if cmd == "native" else "ARM64 → x86_64"
        print(
            f"PTY  {direction} (ARM via QEMU): {len(snapshot):,} B snapshot after SSH kill + 130 KiB offline → alt:🦊 → same shell PID {pid.decode()}"
        )
    assert (directory / "zzh.com").read_bytes() == image
    # Replay under credit, replace on overflow. Interrupt a control sequence
    # and keep the peer alive across more restores than the old arena survived.
    with closing(VT()) as src, closing(VT()) as dst:
        for i in range(64):
            src.request(b"Q", b"\x1b[H" + (b"stale\r" * 800) + b"\x1b[2J\x1b[H\x1b[3")
            packet = src.request(b"D")
            assert packet[:1] == b"R"
            dst.request(packet[:1], packet[1:])
            tail = f"1mframe {i}".encode()
            src.request(b"Q", tail)
            packet = src.request(b"D")
            assert packet == b"F" + tail
            dst.request(packet[:1], packet[1:])
            assert (
                src.screen(True) == dst.screen(True)
                and dst.screen() == f"frame {i}".encode()
            )
        print("SYNC 64 queue overflows + mid-CSI restores + ordered tails: OK")
        src.request(b"Q", b"\x1b]52;c;" + b"A" * 5000)
        assert not src.request(b"D") and not src.request(b"S")
        src.request(b"Q", b"\x07\x1b[2J\x1b[Hdone")
        packet = src.request(b"D")
        assert packet[:1] == b"R"
        dst.request(b"R", packet[1:])
        assert dst.screen() == b"done"
        row = b"".join(f"\x1b[38;2;{i};0;1mX".encode() for i in range(80)) + b"\r\n"
        for _ in range(8):
            src.request(b"Q", row * 100)
        packet = src.request(b"D")
        assert packet[:1] == b"R"
        dst.request(b"R", packet[1:])
        assert dst.screen() == src.screen() and b"X" * 80 in dst.screen()
        print(
            f"SYNC long OSC deferred, 800 truecolor lines → {len(packet) - 1:,} B checkpoint (history off)"
        )


def fidelity():
    with closing(VT()) as src, closing(VT()) as dst:
        data = (
            "PRIMARY\x1b[?1049h\x1b[38;2;17;34;51m界 é 🦊\x1b[0m\x1b[4;6Htail".encode()
        )
        for b in data:
            src.feed(bytes([b]))
        checkpoint = src.screen(True)
        dst.feed(checkpoint)
        assert b"tail" in src.screen() and dst.screen() == src.screen()
        for vt in (src, dst):
            vt.feed(b"!")
        assert dst.screen() == src.screen() and b"tail!" in dst.screen()
        assert src.screen(True) == dst.screen(True)
        print("VT   fragmented UTF-8, visible VT + cursor continuation: OK")
        for vt in (src, dst):
            vt.feed(b"\x1b[?1049l")
        assert src.screen() == b"PRIMARY"
        print(
            "VT   projection only, alternate screen exit:",
            "restored" if src.screen() == dst.screen() else "primary screen LOST",
        )
        for name, data, token in [
            (
                "hyperlink",
                b"\x1b]8;;https://example.org\x1b\\x\x1b]8;;\x1b\\",
                b"example.org",
            ),
            ("Kitty RGB", b"\x1b_Ga=T,f=24,s=1,v=1,i=9;////\x1b\\", b"\x1b_G"),
            ("OSC 52", b"\x1b]52;c;eA==\x07", b"]52;"),
        ]:
            src.feed(data)
            print(
                f"VT   {name}: marker "
                + ("present" if token in src.screen(True) else "absent")
                + " in checkpoint"
            )


# A synchronized update is the fixture's frame boundary, not a general VT parser.
END = b"\x1b[?2026l"
N = 240
DOWN, UP = 0.45, 1.15
WAN = ["limit", "60", "delay", "45ms", "12ms", "loss", "2%", "rate", "512kbit"]


def frame(n, keys, sparse):
    header = f"\x1b[?2026h\x1b[H{n:04} keys={keys}".encode()
    body = b"" if sparse and n > 1 else b"\r\n" + b"0123456789" * 70
    return header + body + END


async def stream(link, stack, compressed):
    ready = a.get_running_loop().create_future()
    path = link.dir / "app"
    path.unlink(missing_ok=True)
    server = await a.start_unix_server(lambda r, w: ready.set_result((r, w)), path)
    stack.callback(server.close)
    proc = await link.ssh(compressed)

    async def stop():
        if proc.returncode is None:
            proc.kill()
        await proc.wait()

    stack.push_async_callback(stop)
    reader, writer = await ready
    stack.callback(writer.close)
    # Exclude handshake traffic from the measurement.
    writer.write(b"!")
    assert await proc.stdout.readexactly(1) == b"!"
    return reader, writer, proc.stdout, proc.stdin


def datagrams(stack):
    pair = [
        stack.enter_context(closing(socket.socket(type=socket.SOCK_DGRAM)))
        for _ in range(2)
    ]
    for s in pair:
        s.bind((PEER, 0))
        s.setblocking(False)
    for s in pair:
        s.connect(pair[1 - pair.index(s)].getsockname())
    return pair


async def trial(link, mode, sparse, impaired):
    udp = mode == "UDP/plain"
    raw = mode.startswith("ssh")
    adaptive = mode == "zzh/ssh"
    loop = a.get_running_loop()
    async with AsyncExitStack() as stack:
        src, dst = [stack.enter_context(closing(VT())) for _ in range(2)]
        if udp:
            server, client = datagrams(stack)
        else:
            rx, tx, output, keyboard = await stream(link, stack, mode == "ssh -C")
        master, slave = pty.openpty()
        for fd in (master, slave):
            stack.callback(os.close, fd)
        tty.setraw(slave)
        os.set_blocking(slave, False)
        keys = seen = rendered = ack = 0
        produced = {}
        latest = b""
        recovery = echo = typed = None
        if impaired:
            link.shape(*WAN)
        before = link.counters()
        start = now()
        restored = float("inf")

        async def outage():
            nonlocal restored
            await a.sleep(DOWN)
            link.shape("loss", "100%")
            await a.sleep(UP - DOWN)
            link.shape(*WAN)
            restored = now()

        async def input_path():
            nonlocal ack
            while True:
                msg = (
                    await loop.sock_recv(server, 32) if udp else await rx.readexactly(1)
                )
                if msg == b"k" and not ack:
                    os.write(master, msg)
                    ack = 1
                if msg == b"+":
                    for _ in range(4):
                        credit.release()

        async def type_key():
            nonlocal typed
            await a.sleep(0.75)
            typed = now()
            if not udp:
                keyboard.write(b"k")
            else:
                while echo is None:
                    client.send(b"k")
                    await a.sleep(0.05)

        credit = a.Semaphore(8)
        changed = a.Event()

        async def produce():
            nonlocal keys, latest
            for i in range(1, N + 1):
                await a.sleep(max(0, start + i / 120 - now()))
                while True:
                    try:
                        keys += len(os.read(slave, 1024))
                    except BlockingIOError:
                        pass
                    if i < N or keys:
                        break
                    await a.sleep(0.005)
                produced[i] = now()
                data = frame(i, keys, sparse)
                written = os.write(slave, data)
                assert written == len(data)
                chunk = b""
                while not chunk.endswith(END):
                    chunk += os.read(master, 4096)
                if raw:
                    tx.write(chunk)
                elif adaptive:
                    src.request(b"Q", chunk)
                    changed.set()
                else:
                    src.feed(chunk)
                    latest = src.screen(True)
                    changed.set()
            if raw:
                await tx.drain()

        async def replicate():
            while True:
                if udp:
                    await a.sleep(1 / 30)
                    if latest:
                        assert len(latest) <= 1200
                        server.send(struct.pack("!I", len(produced)) + latest)
                else:
                    await credit.acquire()
                    await changed.wait()
                    changed.clear()
                    packet = src.request(b"D")
                    if not packet:
                        credit.release()
                        continue
                    tx.write(struct.pack("!I", len(packet)) + packet)

        async def consume():
            nonlocal seen, rendered, recovery, echo
            while seen < N:
                if raw:
                    dst.feed(await output.readuntil(END))
                elif adaptive:
                    size = int.from_bytes(await output.readexactly(4))
                    assert 1 <= size <= 1024 * 1024 + 1
                    packet = await output.readexactly(size)
                    assert packet[:1] in (b"F", b"B", b"R")
                    dst.request(packet[:1], packet[1:])
                    if (rendered + 1) % 4 == 0:
                        keyboard.write(b"+")
                else:
                    packet = await loop.sock_recv(client, 1500)
                    seq = int.from_bytes(packet[:4])
                    if seq <= seen:
                        continue
                    dst.feed(b"\x1bc" + packet[4:])
                text = dst.screen()
                n = int(text[:4])
                if udp:
                    assert n == seq
                assert n > seen
                seen = n
                rendered += 1
                if recovery is None and produced[n] >= restored:
                    recovery = now() - restored
                if echo is None and b"keys=1" in text:
                    echo = now() - typed

        async with a.TaskGroup() as group:
            tasks = [group.create_task(fn()) for fn in (input_path, type_key, produce)]
            if not raw:
                tasks.append(group.create_task(replicate()))
            if impaired:
                tasks.append(group.create_task(outage()))
            await consume()
            for task in tasks:
                task.cancel()
        elapsed = now() - start
        after = link.counters()
        if impaired:
            link.shape("delay", "0ms")
        assert not impaired or recovery is not None
        assert keys == 1 and echo is not None, f"input applied {keys} times"
        assert (
            dst.screen()
            == b"0240 keys=1\n" + (b"0123456789" * 8 + b"\n") * 8 + b"0123456789" * 6
        )
        if not raw:
            assert src.screen(True) == dst.screen(True)
        if adaptive:
            assert src.request(b"S") == dst.request(b"S")
        print(
            f"{mode:9} {after[0] - before[0]:9} {after[1] - before[1]:6} {rendered:6} {elapsed:7.2f} {echo * 1000:8.0f} "
            + (f"{recovery * 1000:8.0f}" if impaired else "       -"),
            flush=True,
        )


async def check_blackout(link):
    async with AsyncExitStack() as stack:
        sender, receiver = datagrams(stack)
        link.shape("delay", "250ms")
        sender.send(b"queued")
        link.shape("loss", "100%")
        sender.send(b"blackout")
        await a.sleep(0.32)
        link.shape("delay", "0ms")
        sender.send(b"restored")
        async with a.timeout(1):
            assert await a.get_running_loop().sock_recv(receiver, 32) == b"restored"
        print("netem: queued + blackout probes dropped, restored probe delivered")


async def main():
    link = Link()
    os.environ["TMPDIR"] = str(link.dir)
    async with a.timeout(30):
        await proof(link)
    if sys.argv[1] == "proof":
        return
    fidelity()
    impaired = sys.argv[1] == "lab"
    if impaired:
        await check_blackout(link)
    for sparse in (False, True):
        print(
            "\n"
            + ("cursor updates" if sparse else "full redraws")
            + (" / WAN + blackout" if impaired else " / loopback")
        )
        print("transport  lo bytes   pkts  views   end s  key ms  live ms")
        for mode in ("ssh", "ssh -C", "zzh/ssh", "UDP/plain"):
            async with a.timeout(30):
                await trial(link, mode, sparse, impaired)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("zzh requires Python assertions")
    if "ZZH_FD" not in os.environ:
        launch()
    a.run(main())
