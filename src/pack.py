"""Pack the programs for all remotes into one solid stream for src/pack.zig.

Relatives next to each other share most of their code. A big-endian program does
that too, once its words are turned around.
"""

import array
import hashlib
import lzma
import struct
import sys
from pathlib import Path

FAMILIES = (
    "x86",
    "aarch64",
    "arm",
    "riscv",
    "powerpc",
    "mips",
    "s390x",
    "loong",
    "hex",
)
TURNED = ("powerpc64-linux", "powerpc-linux", "mips-linux", "mips64-linux")
SETTINGS = {"preset": 9 | lzma.PRESET_EXTREME, "lc": 0, "lp": 2, "dict_size": 1 << 24}


def name(data):
    return hashlib.sha256(data).digest()[:8]


def order(entry):
    cpu = entry[1].split("-")[0]
    family = next(i for i, family in enumerate(FAMILIES) if cpu.startswith(family))
    return family, "64" not in cpu, cpu


def pack(out, targets, *files):
    """`files` are the helpers of all targets, then their companions."""
    targets = targets.split(",")
    index, stream = b"", b""
    # A login waits for the helper, so all of them come first.
    for kind in range(2):
        for number, target in sorted(enumerate(targets), key=order):
            data = Path(files[kind * len(targets) + number]).read_bytes()
            turned = target in TURNED
            index += name(data) + struct.pack(">IBBB", len(data), kind, number, turned)
            if turned:
                words = array.array("I", data[: len(data) & ~3])
                assert words.itemsize == 4
                words.byteswap()
                data = words.tobytes() + data[len(words) * 4 :]
            stream += data
    filters = [{"id": lzma.FILTER_LZMA1, **SETTINGS}]
    out.joinpath("index").write_bytes(index)
    out.joinpath("stream").write_bytes(
        lzma.compress(stream, lzma.FORMAT_ALONE, filters=filters)
    )


def names(out, *files):
    """Every helper knows its companion by name."""
    for number, file in enumerate(files):
        out.joinpath(str(number)).write_bytes(name(Path(file).read_bytes()))


if __name__ == "__main__":
    directory = Path(sys.argv[2])
    directory.mkdir(parents=True, exist_ok=True)
    {"pack": pack, "names": names}[sys.argv[1]](directory, *sys.argv[3:])
