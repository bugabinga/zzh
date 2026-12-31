"""Exercise Linux clients and their matching embedded helpers. Linking alone is not runtime."""

import hashlib
import os
import subprocess as sp
import sys
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from live import ROOT


def helpers(binary, count):
    # Inspect the linked artifact, not the build graph. Gzip magic alone can
    # occur inside compressed data; require valid ELF or Mach-O images.
    data = binary.read_bytes()
    hashes = []
    pos = 0
    while (pos := data.find(b"\x1f\x8b\x08", pos)) >= 0:
        stream = zlib.decompressobj(31)
        try:
            owner = stream.decompress(data[pos:])
            if stream.eof and owner.startswith((b"\x7fELF", b"\xcf\xfa\xed\xfe")):
                hashes.append(hashlib.sha256(owner).hexdigest())
        except zlib.error:
            pass
        pos += 3
    assert len(hashes) == len(set(hashes)) == count, (binary, hashes)
    return tuple(sorted(hashes))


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
    count = int(sys.argv[1])
    clients = list(zip(sys.argv[2::2], map(Path, sys.argv[3::2]), strict=True))
    assert count == 26 and len({name for name, _ in clients}) == len(clients) == 28
    assert len({helpers(path, count) for _, path in clients}) == 1, "helper sets differ"
    print(f"{count} identical helper hashes across {len(clients)} clients", flush=True)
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
