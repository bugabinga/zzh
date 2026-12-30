"""Drive both shipping wire roles through their public C ABI, without clocks or SSH."""

import ctypes as c
import os
import random
import shutil
import struct
import subprocess as sp
import sys
import tempfile
from pathlib import Path

SEED = int(os.getenv("ZZH_SEED", "0x7A7A68"), 0)
SYNC = bytes.fromhex("01 0000 0000000000000000")
BLOCK = 16384


def build(src, d):
    # wire.zig is the owner's root and an import on the client.
    root = d / "client.zig"
    root.write_text('comptime { _ = @import("wire"); }\n')
    wire = src / "wire.zig"
    for role, files in [
        ("owner", [wire]),
        ("client", ["--dep", "wire", f"-Mroot={root}", f"-Mwire={wire}"]),
    ]:
        sp.run(
            [
                "zig",
                "build-lib",
                "-dynamic",
                "-OReleaseSmall",
                f"-femit-bin={d}/{role}.so",
                *files,
            ],
            check=True,
        )


class Peer:
    def __init__(self, d, role, case):
        # Separate library copies give each endpoint fresh process-global state.
        self.lib = c.CDLL(shutil.copyfile(d / f"{role}.so", d / f"{role}-{case}.so"))
        self.window = (c.c_uint16 * 4)()
        for name in ["disconnect_requested", "peer_synced", "ack_needed"]:
            getattr(self.lib, name).restype = c.c_bool
        for name in ["source_buf", "receive_buf", "transmit_buf", "sink_buf"]:
            getattr(self.lib, name).restype = c.c_size_t

    def buf(self, fn, *args):
        ptr = c.c_void_p()
        n = fn(c.byref(ptr), *args)
        assert n <= BLOCK + 11
        return ptr, n

    def source(self, data):
        ptr, space = self.buf(self.lib.source_buf)
        n = min(space, len(data))
        if n:
            c.memmove(ptr, data, n)
            self.lib.sourced(c.c_size_t(n))
        return n

    def tx(self, due=True):
        ptr, n = self.buf(self.lib.transmit_buf, c.c_bool(due))
        return c.string_at(ptr, n)

    def send(self, n):
        self.lib.transmitted(c.c_size_t(n))

    def feed(self, data):
        # The receiver borrows the header and payload separately.
        while data:
            ptr, cap = self.buf(self.lib.receive_buf)
            assert cap > 0, "peer blocked while receiving a record"
            n = min(len(data), cap)
            c.memmove(ptr, data, n)
            result = self.lib.received(c.c_size_t(n), self.window)
            data = data[n:]
            if result:
                assert not data
                return result
        return 0

    def sync(self, receipt=SYNC):
        self.lib.reconnect()
        hello = self.tx()
        self.send(len(hello))
        assert self.feed(receipt) == 0 and self.lib.peer_synced()
        return hello


def snapshots(d):
    client = Peer(d, "client", "examples")
    owner = Peer(d, "owner", "examples")
    assert client.sync() == owner.sync() == SYNC
    client.lib.set_size((c.c_uint16 * 4)(24, 132, 800, 600))
    resize = bytes.fromhex("04 0008 0000000000000000 0018 0084 0320 0258")
    assert client.tx() == resize
    client.send(len(resize))
    assert owner.feed(resize) == 1 and list(owner.window) == [24, 132, 800, 600]
    client.lib.enable_escapes()
    for ch in b"~~x\r~q\n":
        assert client.source(bytes([ch])) == 1
    keys = bytes.fromhex("02 0006 0000000000000000") + b"~x\r~q\n"
    assert client.tx() == keys
    client.send(len(keys))
    assert owner.feed(keys) == 0
    owner.lib.consumed(c.c_size_t(2))
    assert owner.lib.ack_needed() and not owner.tx(False)
    ack = bytes.fromhex("03 0000 0000000000000002")
    assert owner.tx() == ack
    owner.send(len(ack))
    assert not owner.lib.ack_needed()
    assert client.feed(ack) == 0
    assert client.feed(ack[:-1] + b"\1") == -1  # rollback
    assert client.sync(SYNC[:-1] + b"\2") == SYNC
    assert client.tx() == resize
    client.send(len(resize))
    assert client.tx() == bytes.fromhex("02 0004 0000000000000000") + b"\r~q\n"
    client.send(15)
    assert client.source(b"~") == 1
    assert not client.lib.disconnect_requested()
    assert client.source(b".") == 1
    assert client.lib.disconnect_requested()
    assert client.tx() == bytes.fromhex("07 0000 0000000000000000")
    client.send(11)
    assert client.lib.completion() == 255


def reject(d):
    for role in ["client", "owner"]:
        peer = Peer(d, role, "bad")
        for kind in range(256):
            peer.lib.reconnect()
            if kind != 1:
                assert peer.feed(bytes([kind]) + SYNC[1:]) == -1, (role, kind)
        for kind in range(256):
            peer.sync()
            ok = kind == 3 or (kind == 7 and role == "owner")
            assert (peer.feed(bytes([kind]) + SYNC[1:]) >= 0) == ok, (role, kind)
        # Correct shapes sent to the wrong role. Length checks alone cannot reject these.
        wrong_role = (
            [(4, bytes(8))] if role == "client" else [(5, b"\x25"), (8, b"\0\1x")]
        )
        for kind, body in wrong_role:
            peer.sync()
            assert peer.feed(struct.pack(">BHQ", kind, len(body), 0) + body) == -1, (
                role,
                kind,
            )
        for malformed in [
            b"\x02\x40\x01" + bytes(8),
            b"\x02\xff\xff" + bytes(8),
            b"\x03\0\1" + bytes(9),
            b"\x04\0\7" + bytes(15),
            b"\x05\0\2" + bytes(10),
            b"\x08\0\6" + bytes(14),
            b"\x03" + bytes(9) + b"\1",
        ]:
            peer.sync()
            assert peer.feed(malformed) == -1, (role, malformed)
        peer.lib.reconnect()
        assert peer.source(b"queued offline") == 14
        assert peer.feed(SYNC[:-1] + b"\1") == -1, "receipt for never transmitted input"
        peer.sync()
        peer.send(len(peer.tx()) - 1)
        peer.lib.reconnect()
        assert peer.feed(SYNC[:-1] + b"\1") == -1, "receipt for a partial record"


def cuts(d):
    # Every byte boundary: disconnect before, within and just after the frame.
    record = bytes.fromhex("02 0006 0000000000000000") + b"abcdef"
    for offset in range(len(record) + 1):
        peer = Peer(d, "client", f"cut-{offset}")
        peer.sync()
        assert peer.feed(record[:offset]) == 0
        ptr, n = peer.buf(peer.lib.sink_buf)
        assert n == (6 if offset == len(record) else 0)
        if n:
            assert c.string_at(ptr, n) == b"abcdef"
            peer.lib.consumed(c.c_size_t(3))
        assert peer.sync() == SYNC[:-1] + bytes([3 if n else 0])


def exit_cuts(d):
    # The PTY exited. Until the entire final receipt is written the client
    # must still resume and the owner must repeat the original exit status.
    end = bytes.fromhex("05 0001 0000000000000000 25")
    receipt = bytes.fromhex("06 0000 0000000000000000")
    for cut in range(len(end) + len(receipt)):
        owner = Peer(d, "owner", f"exit-{cut}")
        client = Peer(d, "client", f"exit-{cut}")
        owner.lib.exited(37)
        for limit in [cut, len(end) + len(receipt)]:
            assert owner.sync() == client.sync() == SYNC
            assert owner.tx() == end
            n = min(len(end), limit)
            owner.send(n)
            assert client.feed(end[:n]) == 0
            if n == len(end):
                assert client.tx() == receipt
                n = limit - len(end)
                client.send(n)
                assert owner.feed(receipt[:n]) == (2 if n == len(receipt) else 0)
            assert client.lib.completion() == (-1 if limit == cut else 37)


def fuzz_records(d, seed, trials):
    # Mutate distances and lengths of generated records. Construct the
    # expected expansion from the run itself, never with the shipping encoder.
    rng = random.Random(seed)
    peer = Peer(d, "client", "codec")
    for case in range(trials):
        literal = rng.randbytes(rng.randint(1, 64))
        distance = rng.randint(1, len(literal))
        count = rng.choice([4, 5, BLOCK - len(literal), rng.randint(4, 512)])
        if case % 4 == 0:
            distance = rng.choice([0, len(literal) + 1, 65535])
        elif case % 4 == 1:
            count = rng.choice([0, 3, BLOCK - len(literal) + 1, 65535])
        data = (
            struct.pack(">H", len(literal))
            + literal
            + struct.pack(">HH", distance, count)
        )
        peer.sync()
        result = peer.feed(struct.pack(">BHQ", 8, len(data), 0) + data)
        if case % 4 < 2:
            assert result == -1, (seed, case, data.hex())
        else:
            assert result == 0, (seed, case, data.hex())
            ptr, n = peer.buf(peer.lib.sink_buf)
            repeated = literal[-distance:] * (count // distance + 1)
            assert c.string_at(ptr, n) == literal + repeated[:count], (
                seed,
                case,
                data.hex(),
            )


def replay(d, seed):
    rng = random.Random(seed)
    peers = [Peer(d, role, seed) for role in ["client", "owner"]]
    capacity = [65536, 4 << 20]
    streams = [
        rng.randbytes(3 * capacity[0] + 1),
        rng.randbytes(2 << 20) + b"abc" * (1 << 20),
    ]
    supplied = [0, 0]
    delivered = [0, 0]

    def fill(i):
        while True:
            pos = supplied[i]
            n = peers[i].source(streams[i][pos : pos + BLOCK])
            if not n:
                break
            supplied[i] += n

    for i in [0, 1]:
        fill(i)
        assert supplied[i] == capacity[i]
    kinds = set()
    cuts = 0
    remaining = [0, 0]
    for step in range(100000):
        if step == 0 or rng.randrange(37) == 0:
            for i, peer in enumerate(peers):
                remaining[i] = 0
                peer.lib.reconnect()
                assert peer.tx() == struct.pack(">BHQ", 1, 0, delivered[1 - i])
            cuts += 1
        for i in [0, 1]:
            sender, receiver = peers[i], peers[1 - i]
            fill(i)
            frame = sender.tx()
            ptr, room = receiver.buf(receiver.lib.receive_buf)
            if frame and room:
                n = min(len(frame), room, rng.choice([1, 7, 93, 4096, BLOCK]))
                if remaining[i] == 0:
                    assert len(frame) == 11 + int.from_bytes(frame[1:3], "big")
                    kinds.add(frame[0])
                else:
                    assert len(frame) == remaining[i]
                remaining[i] = len(frame) - n
                sender.send(n)
                assert receiver.feed(frame[:n]) == 0, (seed, step, i)
            ptr, available = receiver.buf(receiver.lib.sink_buf)
            if available:
                n = min(available, rng.choice([1, 37, 2048, BLOCK]))
                pos = delivered[i]
                assert c.string_at(ptr, n) == streams[i][pos : pos + n], (
                    seed,
                    step,
                    i,
                    pos,
                )
                receiver.lib.consumed(c.c_size_t(n))
                delivered[i] += n
        if delivered == list(map(len, streams)) and not any(
            p.tx() or p.lib.ack_needed() for p in peers
        ):
            break
    else:
        raise AssertionError(("stalled", seed, supplied, delivered))
    assert {1, 2, 3, 8} <= kinds and cuts > 1
    client, owner = peers
    owner.lib.exited(37)
    end = struct.pack(">BHQB", 5, 1, delivered[0], 37)
    assert owner.tx() == end
    owner.send(len(end))
    assert client.feed(end) == 0
    receipt = struct.pack(">BHQ", 6, 0, delivered[1])
    assert client.tx() == receipt
    client.send(10)
    assert client.lib.completion() == -1
    client.send(1)
    assert client.lib.completion() == 37 and owner.feed(receipt) == 2
    print(
        f"seed {seed}: {cuts - 1} cuts, {sum(delivered):,} bytes, both journals wrapped"
    )


def check(d, rounds=1):
    snapshots(d)
    reject(d)
    cuts(d)
    exit_cuts(d)
    fuzz_records(d, SEED, 1024 * rounds)
    for seed in range(SEED, SEED + rounds):
        replay(d, seed)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Python assertions required")
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        build(Path(__file__).resolve().parents[1] / "src", directory)
        check(directory, 16 if sys.argv[1:] == ["--fuzz"] else 1)
