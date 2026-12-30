"""Would the protocol oracle notice these plausible mistakes? Never edit the checkout."""

import shutil
import subprocess as sp
import sys
import tempfile
from pathlib import Path

from protocol import build

# Single substitutions, each naming the guarantee at risk. Stale sites fail loudly.
FAULTS = [
    ("offline receipt", "ack > transmitted_end", "ack > next"),
    ("partial write", "synced and pending.len == 0", "synced"),
    ("rollback", "ack < base", "ack < 0"),
    ("lost receipt", "sent = ack;", "sent = next;"),
    ("duplicate delivery", "delivered += n;", "delivered += n - 1;"),
    ("stale decode", 'ready = "";', "// missing reset"),
    ("early exit", "!final_sent or pending.len != 0", "!final_sent"),
    ("resize order", "field(size, field), .big", "field(size, field), .little"),
    ("escape", "c == '.'", "c == '!'"),
    ("distance", "i - dist]", "i - 1]"),
    ("short run", "count < 4", "count < 3"),
    ("bad direction", "if (owner or data.len != 1)", "if (data.len != 1)"),
]


def trial(name, old="", new=""):
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        src = shutil.copytree(Path(__file__).resolve().parents[1] / "src", d / "src")
        if old:
            sites = [
                p for p in (src / "wire.zig", src / "block.zig") if old in p.read_text()
            ]
            if len(sites) != 1 or sites[0].read_text().count(old) != 1:
                raise ValueError(f"{name}: stale mutation site")
            p = sites[0]
            p.write_text(p.read_text().replace(old, new))
        build(src, d)
        # Only an assertion counts. A compiler failure, timeout or harness crash
        # is a broken experiment, not evidence that the suite detects a fault.
        cmd = "import sys, pathlib, protocol; protocol.check(pathlib.Path(sys.argv[1]))"
        result = sp.run(
            [sys.executable, "-B", "-c", cmd, tmp],
            cwd=Path(__file__).parent,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if not result.returncode:
            return False
        if not old or not result.stderr.strip().splitlines()[-1].startswith(
            "AssertionError"
        ):
            raise RuntimeError(f"{name}: {result.returncode} {result.stderr}")
        return True


if __name__ == "__main__":
    trial("baseline")
    survivors = []
    for fault in FAULTS:
        killed = trial(*fault)
        print("killed" if killed else "SURVIVED", fault[0], flush=True)
        if not killed:
            survivors.append(fault[0])
    if survivors:
        sys.exit(f"Survivors: {survivors}")
