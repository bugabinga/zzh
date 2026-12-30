"""Optional: C coverage of the production client and owner under the router, live and alias tests.

Rebuilds the Linux native client and owner (as -Dremote=x86_64 would) with clang source-based
coverage in an OS temp directory, runs the tests against them and prints the
llvm-cov summary per file. Zig code (wire.zig, block.zig) is linked, not measured.
"""

import gzip
import os
import shutil
import subprocess as sp
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
SOURCES = ["client.c", "owner.c", "ssh.c", "io.h", "bootstrap.h", "route.h"]
ZIG = ["zig", "build-obj", "-OReleaseSmall", "-fPIC"]


def clang(profile, sources, output, *flags):
    # The remote login runs under env -i, so every profile path is baked in.
    # Continuous counters survive execvp, _exit and transport kills.
    cmd = [
        "clang",
        "-Os",
        "-g",
        "-Wall",
        "-Wextra",
        "-Werror",
        f"-fprofile-instr-generate={profile}",
        "-fcoverage-mapping",
        "-mllvm",
        "-runtime-counter-relocation",
    ]
    sp.run(cmd + list(flags) + list(sources) + ["-o", output], check=True)


def build(tmp):
    clang(f"{tmp}/route-%p%c.profraw", [ROOT / "qa/route.c"], tmp / "route")
    # @embedFile resolves beside bundle.zig.
    pack = tmp / "pack"
    pack.mkdir()
    for name in ("bundle.zig", "wire.zig", "block.zig"):
        shutil.copy(SRC / name, pack)
    sp.run(ZIG + [SRC / "wire.zig", f"-femit-bin={tmp}/wire.o"], check=True, cwd=ROOT)
    clang(
        f"{tmp}/owner-%p%c.profraw",
        [SRC / "owner.c", tmp / "wire.o"],
        tmp / "owner",
        "-lutil",
    )
    image = gzip.compress((tmp / "owner").read_bytes(), 9, mtime=0)
    for name in ("owner.gz", "freebsd-amd64.gz", "freebsd-arm64.gz"):
        (pack / name).write_bytes(image)
    sp.run(
        ZIG + [pack / "bundle.zig", f"-femit-bin={tmp}/bundle.o"], check=True, cwd=pack
    )
    # Native-owner configuration (-Dremote): the portable APE image is launched through /bin/sh.
    clang(
        f"{tmp}/client-%p%c.profraw",
        [SRC / "client.c", SRC / "ssh.c", tmp / "bundle.o"],
        tmp / "zzh",
        "-DZZH_NATIVE_OWNER",
        "-fpie",
        "-pie",
    )


def gates(tmp):
    sp.run([tmp / "route"], check=True)
    env = dict(os.environ, ZZH_BIN=tmp / "zzh")
    env.pop("LLVM_PROFILE_FILE", None)
    for gate in ("live", "compat"):
        sp.run([sys.executable, "-B", f"qa/{gate}.py"], check=True, cwd=ROOT, env=env)


def report(tmp):
    prof = tmp / "merged.profdata"
    sp.run(
        ["llvm-profdata", "merge", "-sparse", *tmp.glob("*.profraw"), "-o", prof],
        check=True,
    )
    sp.run(
        [
            "llvm-cov",
            "report",
            tmp / "zzh",
            "-object",
            tmp / "owner",
            "-object",
            tmp / "route",
            f"-instr-profile={prof}",
            *(SRC / s for s in SOURCES),
        ],
        check=True,
    )


if __name__ == "__main__":
    if len(sys.argv) > 1:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory(prefix="zzh-cov-", dir="/tmp") as tmp:
        build(Path(tmp))
        gates(Path(tmp))
        report(Path(tmp))
