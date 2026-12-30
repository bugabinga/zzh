"""Would the protocol oracle notice these plausible mistakes? Never edit the checkout."""

import subprocess as sp
import sys
import tempfile
from pathlib import Path

from protocol import build, check

DETECTED = 42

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
        src = Path(__file__).resolve().parents[1] / "src"
        hits = 0
        for file in ("wire.zig", "block.zig"):
            text = (src / file).read_text()
            if old:
                hits += text.count(old)
                text = text.replace(old, new)
            (d / file).write_text(text)
        if old and hits != 1:
            raise ValueError(f"{name}: expected one mutation site, found {hits}")
        build(d, d)
        # Only an assertion counts. A compiler failure, timeout or harness crash
        # is a broken experiment, not evidence that the suite detects a fault.
        result = sp.run(
            [sys.executable, "-B", __file__, "--worker", tmp], timeout=10, check=False
        )
        if result.returncode == 0:
            return False
        if old and result.returncode == DETECTED:
            return True
        raise RuntimeError(f"{name}: worker exited {result.returncode}")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Python assertions required")
    if sys.argv[1:2] == ["--worker"]:
        try:
            check(Path(sys.argv[2]))
        except AssertionError:
            sys.exit(DETECTED)
        sys.exit(0)
    trial("baseline")
    survivors = []
    for fault in FAULTS:
        killed = trial(*fault)
        print("killed" if killed else "SURVIVED", fault[0], flush=True)
        if not killed:
            survivors.append(fault[0])
    if survivors:
        sys.exit(f"Survivors: {survivors}")
