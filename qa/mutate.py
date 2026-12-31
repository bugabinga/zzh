"""Would the protocol oracle notice these plausible mistakes? Never edit the checkout."""

import subprocess as sp
import sys
from pathlib import Path

DETECTED = 42

# Single substitutions, each naming the guarantee at risk. Stale sites fail loudly.
FAULTS = [
    ("offline receipt", "ack > self.transmitted_end", "ack > self.next"),
    ("partial write", "synced and self.pending.len == 0", "synced"),
    ("rollback", "ack < self.base", "ack < 0"),
    ("lost receipt", "sent = ack;", "sent = self.next;"),
    ("duplicate delivery", "delivered += n;", "delivered += n - 1;"),
    ("stale decode", 'self.ready = "";', "// missing reset"),
    ("early exit", "!self.final_sent or self.pending.len != 0", "!self.final_sent"),
    (
        "resize order",
        "@field(self, name), .big",
        "@field(self, name), .little",
    ),
    ("escape", "c == '.'", "c == '!'"),
    ("distance", "i - dist]", "i - 1]"),
    ("short run", "count < 4", "count < 3"),
    (
        "repeated by ssh",
        "[@intCast(@min(data.len, self.delivered - self.place))..]",
        "",
    ),
    ("old receipt", "if (!self.beside) self.base = ack;", "self.base = ack;"),
    ("half record", " or self.pending.len != 0);", ");"),
    ("untold jump", "self.frame(.skip, 8);", ""),
    ("jump beyond", "or place > self.delivered", ""),
    ("patch told as output", "self.told = w.next;", ""),
    ("skipped twice", "self.place = position;", ""),
    ("rest behind a long patch", "if (to < from) i else rest - 1 - i", "i"),
    (
        "patch for a newcomer",
        'if (self.restoring and question == .patch) "" else ',
        "",
    ),
    ("companion behind", "end -% (self.held orelse end)", "0"),
    ("size too early", "change.at = change.at + patch.len - count;", "_ = change;"),
    ("silence", "if (now >= end) return self.stop(w);", ""),
    ("companion died", "w.read = w.next else w.next = w.read;", "w.read = w.next;"),
    ("bad direction", "if (owner or data.len != 1)", "if (data.len != 1)"),
]


def prepare(count, directory, sources):
    if int(count) != len(FAULTS):
        raise ValueError("Update mutation count in build.zig")
    files = {path.name: path.read_text() for path in map(Path, sources)}
    for i, (name, old, new) in enumerate(FAULTS):
        hits = sum(
            files[src].count(old) for src in ("wire.zig", "block.zig", "skip.zig")
        )
        if hits != 1:
            raise ValueError(f"{name}: expected one mutation site, found {hits}")
        out = Path(directory) / str(i)
        out.mkdir(parents=True, exist_ok=True)
        for src, text in files.items():
            (out / src).write_text(
                text if src == "protocol.zig" else text.replace(old, new)
            )


def check(binaries):
    survivors = []
    for (name, _, _), binary in zip(FAULTS, binaries, strict=True):
        result = sp.run([binary], timeout=10, capture_output=True, check=False)
        if result.returncode == 0:
            survivors.append(name)
        elif result.returncode == DETECTED:
            print("killed", name, flush=True)
        else:
            sys.stderr.buffer.write(result.stderr)
            raise RuntimeError(f"{name}: worker exited {result.returncode}")
    if survivors:
        sys.exit(f"Survivors: {survivors}")


if __name__ == "__main__":
    if sys.argv[1] == "--check":
        check(sys.argv[2:])
    else:
        prepare(sys.argv[1], sys.argv[2], sys.argv[3:])
