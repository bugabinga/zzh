"""Native Linux C coverage. Zig code is linked but not instrumented."""

import gzip
import os
import subprocess as sp
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
SOURCES = ["client.c", "owner.c", "ssh.c", "io.h", "bootstrap.h", "route.h"]
ZIG = ["zig", "build-obj", "-OReleaseSmall", "-fPIC"]


def clang(output, *sources):
    # The remote login runs under env -i, so every profile path is baked in.
    # Continuous counters survive execvp, _exit and transport kills.
    cmd = [
        "clang",
        "-Os",
        "-g",
        "-Wall",
        "-Wextra",
        "-Werror",
        f"-fprofile-instr-generate={output}-%p%c.profraw",
        "-fcoverage-mapping",
        "-mllvm",
        "-runtime-counter-relocation",
    ]
    sp.run(cmd + list(sources) + ["-o", output], check=True)


def build(tmp):
    clang(tmp / "route", ROOT / "qa/route.c")
    sp.run([*ZIG, SRC / "wire.zig", f"-femit-bin={tmp}/wire.o"], check=True)
    clang(tmp / "owner", SRC / "owner.c", tmp / "wire.o", "-lutil")
    image = tmp / "owner.gz"
    image.write_bytes(gzip.compress((tmp / "owner").read_bytes(), 9, mtime=0))
    # Match the native build: all embed names refer to the same payload.
    names = ["owner.gz", "freebsd-amd64.gz", "freebsd-arm64.gz"]
    deps = [arg for name in names for arg in ("--dep", name)]
    sp.run(
        [
            *ZIG,
            *deps,
            f"-Mroot={SRC}/bundle.zig",
            *(f"-M{name}={image}" for name in names),
            f"-femit-bin={tmp}/bundle.o",
        ],
        check=True,
    )
    clang(
        tmp / "zzh",
        "-DZZH_NATIVE_OWNER",
        "-fpie",
        "-pie",
        SRC / "client.c",
        SRC / "ssh.c",
        tmp / "bundle.o",
    )


def gates(tmp):
    sp.run([tmp / "route"], check=True)
    env = dict(os.environ, ZZH_BIN=tmp / "zzh")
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
    os.environ.pop("LLVM_PROFILE_FILE", None)
    with tempfile.TemporaryDirectory(prefix="zzh-cov-", dir="/tmp") as tmp:
        build(Path(tmp))
        gates(Path(tmp))
        report(Path(tmp))
