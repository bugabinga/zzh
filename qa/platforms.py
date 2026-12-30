"""Build each shipped ABI pair. Execute Linux pairs, never count linking as runtime."""

import argparse
import os
import subprocess as sp
import sys
import tempfile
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


def pair(prefix, client, owner):
    emulator, abi = LINUX[client]
    target = f"{client}-linux-musl{abi}"
    print(f"{target} → {owner}", flush=True)
    sp.run(
        [
            "zig",
            "build",
            "-j4",
            f"-Dtarget={target}",
            f"-Dremote={owner}",
            "-p",
            prefix,
        ],
        cwd=ROOT,
        check=True,
    )
    env = dict(
        os.environ,
        ZZH_BIN=str(prefix / "bin/zzh"),
        ZZH_CLIENT_QEMU=emulator,
        ZZH_OWNER_QEMU=LINUX[owner][0],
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
        for cpu in args.cpu or LINUX:
            if cpu not in LINUX:
                ap.error(f"unknown CPU {cpu}")
            pair(prefix, cpu, cpu)
        if not args.cpu:
            pair(prefix, "s390x", "x86_64")
            pair(prefix, "x86_64", "s390x")
        if args.cross:
            for system in ["macos", "freebsd", "netbsd", "openbsd", "windows"]:
                for cpu in ["x86_64", "aarch64"]:
                    options = (
                        [f"-Dremote={cpu}", f"-Dremote-os={system}"]
                        if system != "windows"
                        else []
                    )
                    target = f"{cpu}-{system}" + ("-gnu" if system == "windows" else "")
                    sp.run(
                        [
                            "zig",
                            "build",
                            "-j4",
                            f"-Dtarget={target}",
                            *options,
                            "-p",
                            prefix,
                        ],
                        cwd=ROOT,
                        check=True,
                    )
                    print("linked only:", target, flush=True)


if __name__ == "__main__":
    main()
