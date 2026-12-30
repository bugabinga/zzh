"""POSIX adapter coverage with the production Zig object and embedded helpers."""

import os
import subprocess as sp
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
SOURCES = ["client.c", "ssh.c", "io.h"]


def build(tmp):
    output = tmp / "zzh"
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
    sp.run(
        cmd
        + ["-fpie", "-pie", SRC / "client.c", SRC / "ssh.c", sys.argv[1], "-o", output],
        check=True,
    )


def gates(tmp):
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
