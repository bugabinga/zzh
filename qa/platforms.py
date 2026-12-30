"""Exercise Linux clients against the one embedded APE. Linking alone is not runtime."""

import argparse
import hashlib
import os
import subprocess as sp
import sys
import tempfile
import zlib
from pathlib import Path

from live import ROOT

# Zig CPU, user-mode emulator suffix, musl ABI suffix. Keep 32/64 and
# little/big endian variants distinct even when they share an ISA family.
LINUX = {
    "x86_64": ("", ""),
    "x86": ("i386", ""),
    "arm": ("arm", "eabihf"),
    "armeb": ("armeb", "eabihf"),
    "aarch64": ("aarch64", ""),
    "aarch64_be": ("aarch64_be", ""),
    "riscv32": ("riscv32", ""),
    "riscv64": ("riscv64", ""),
    "powerpc": ("ppc", "eabi"),
    "powerpc64": ("ppc64", ""),
    "powerpc64le": ("ppc64le", ""),
    "mips": ("mips", "eabi"),
    "mipsel": ("mipsel", "eabi"),
    "mips64": ("mips64", "abi64"),
    "mips64el": ("mips64el", "abi64"),
    "s390x": ("s390x", ""),
    "loongarch64": ("loongarch64", ""),
    "hexagon": ("hexagon", ""),
}


def build(prefix, target):
    sp.run(
        ["zig", "build", "-j4", f"-Dtarget={target}", "-p", prefix],
        cwd=ROOT,
        check=True,
    )
    binary = prefix / "bin" / ("zzh.exe" if "windows" in target else "zzh")
    # Inspect the linked artifact, not the build graph. Gzip magic alone can
    # occur inside compressed data; require a valid stream containing an APE.
    data = binary.read_bytes()
    hashes = []
    pos = 0
    while (pos := data.find(b"\x1f\x8b\x08", pos)) >= 0:
        stream = zlib.decompressobj(31)
        try:
            owner = stream.decompress(data[pos:])
            if stream.eof and owner.startswith(b"MZ"):
                hashes.append(hashlib.sha256(owner).hexdigest())
        except zlib.error:
            pass
        pos += 3
    assert len(hashes) == 1, (target, hashes)
    return hashes[0]


def exercise(prefix, emulator):
    env = dict(
        os.environ,
        ZZH_BIN=str(prefix / "bin/zzh"),
        ZZH_CLIENT_QEMU=emulator,
        ZZH_ARM_LOADER="",
    )
    sp.run(
        [sys.executable, "-B", "qa/live.py"], cwd=ROOT, env=env, check=True, timeout=90
    )


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--cross",
        action="store_true",
        help="Also link desktop targets without running them",
    )
    ap.add_argument("cpu", nargs="*")
    args = ap.parse_args()
    with tempfile.TemporaryDirectory(prefix="zzh-platforms-") as tmp:
        prefix = Path(tmp)
        hashes = set()
        for cpu in args.cpu or LINUX:
            if cpu not in LINUX:
                ap.error(f"unknown CPU {cpu}")
            emulator, abi = LINUX[cpu]
            target = f"{cpu}-linux-musl{abi}"
            print(f"{target} → x86-64 APE", flush=True)
            hashes.add(build(prefix, target))
            exercise(prefix, emulator)
        if args.cross:
            for system in ["macos", "freebsd", "netbsd", "openbsd", "windows"]:
                for cpu in ["x86_64", "aarch64"]:
                    target = f"{cpu}-{system}" + ("-gnu" if system == "windows" else "")
                    hashes.add(build(prefix, target))
                    print("linked only:", target, flush=True)
        assert len(hashes) == 1, hashes
        print("Shared helper SHA-256:", hashes.pop())


if __name__ == "__main__":
    main()
