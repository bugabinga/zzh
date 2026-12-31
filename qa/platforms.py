"""Exercise Linux clients and their matching embedded helpers. Linking alone is not runtime."""

import array
import hashlib
import lzma
import os
import struct
import subprocess as sp
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from live import ROOT, qemu
from pictures import Screen


def programs(binary, index):
    # Inspect the linked artifact, not the build graph: unpack its stream and
    # check everything in it against its name.
    data = binary.read_bytes()
    start = data.index(b"\x6c\0\0\0\1" + 8 * b"\xff")
    plain = lzma.LZMADecompressor(lzma.FORMAT_ALONE).decompress(data[start:])
    names, at = [], 0
    for title, size, _, _, turned in struct.iter_unpack(">8sIBBB", index):
        program = plain[at : at + size]
        at += size
        if turned:
            words = array.array("I", program[: size & ~3])
            words.byteswap()
            program = words.tobytes() + program[size & ~3 :]
        assert program.startswith((b"\x7fELF", b"\xcf\xfa\xed\xfe")), title
        assert name(program) == title, title
        assert title in data or title[::-1] in data, title
        names.append((title, program))
    assert at == len(plain) and len(set(names)) == len(names), binary
    return tuple(names)


def name(program):
    return hashlib.sha256(program).digest()[:8]


def companions(index):
    """Where they are in the stream, in the order of the targets."""
    entries = enumerate(struct.iter_unpack(">8sIBBB", index))
    return [i for _, i in sorted((e[3], i) for i, e in entries if e[2] == 1)]


def paint(files, cpus):
    """The companions of all Linux targets have to draw the same picture."""
    text = b"\x1b[?1049h\x1b[2;3H\x1b[1;38;2;9;8;7m" + "wide 你好 ❤️ é".encode()
    pictures = set()
    with tempfile.TemporaryDirectory(prefix="zzh-") as tmp:
        for cpu, file in zip(cpus, files, strict=True):
            path = Path(tmp) / cpu
            path.write_bytes(file)
            path.chmod(0o700)
            native = cpu in ("x86_64", "x86")
            with Screen(
                path if native else [qemu(cpu.replace("powerpc", "ppc")), path]
            ) as screen:
                screen.send(b"o", text)
                pictures.add(screen.picture())
    assert len(pictures) == 1 and b"wide" in min(pictures), pictures
    print(f"companions for {len(cpus)} processors draw the same", flush=True)


def exercise(binary, cpu, **env):
    emulator = {"x86_64": "", "x86": "i386"}.get(cpu, cpu.replace("powerpc", "ppc"))
    env = {
        **os.environ,
        "ZZH_BIN": str(binary),
        "ZZH_CLIENT_QEMU": emulator,
        "ZZH_OWNER_QEMU": emulator,
        **env,
    }
    return sp.run(
        [sys.executable, "-ESB", "qa/live.py"],
        cwd=ROOT,
        env=env,
        check=False,
        timeout=180,
        stdout=sp.PIPE,
        stderr=sp.STDOUT,
        text=True,
    )


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Python assertions required")
    index = Path(sys.argv[1]).read_bytes()
    clients = list(zip(sys.argv[2::2], map(Path, sys.argv[3::2]), strict=True))
    assert (
        len(index) == 52 * 15
        and len({name for name, _ in clients}) == len(clients) == 28
    )
    (packed,) = {programs(path, index) for _, path in clients}
    print(
        f"the same 26 helpers and 26 companions in {len(clients)} clients",
        flush=True,
    )
    cpus = [target.split("-")[0] for target, _ in clients if target.endswith("linux")]
    paint([packed[i][1] for i in companions(index)][: len(cpus)], cpus)
    paths = dict(clients)
    jobs = []
    for target, path in clients:
        cpu, system = target.split("-")
        if system == "linux":
            jobs.append((target + " client + helper", path.resolve(), cpu, {}))
        else:
            print("linked only:", target, flush=True)
    jobs.append(
        (
            "x86_64 client + big-endian s390x helper",
            paths["x86_64-linux"].resolve(),
            "x86_64",
            {"ZZH_OWNER_QEMU": "s390x", "ZZH_ABI": str(paths["s390x-linux"].resolve())},
        )
    )
    # Each run waits more than it works, and has its own lab.
    with ThreadPoolExecutor(8) as pool:
        for name, done in zip(
            (j[0] for j in jobs), pool.map(lambda j: exercise(j[1], j[2], **j[3]), jobs)
        ):
            print(name, done.stdout, sep="\n", end="", flush=True)
            done.check_returncode()
