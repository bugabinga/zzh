"""Record real programs for qa/screen.zig, and check that it notices faults.

Recordings stay in the build cache: `top` shows the processes of this machine.
"""

import fcntl
import math
import os
import pty
import select
import shutil
import signal
import struct
import subprocess as sp
import sys
import termios
import time
from contextlib import suppress
from pathlib import Path
from random import Random
from threading import Thread

COLS, ROWS = 160, 50


def play(argv, keys, seconds):
    """Yield (seconds since the last piece, bytes). `keys` is [(time, bytes)]."""
    pid, fd = pty.fork()
    if pid == 0:
        os.environ.update(TERM="xterm-256color", COLORTERM="truecolor", LANG="C.UTF-8")
        for name in ("LESS", "NVIM", "TMUX"):
            os.environ.pop(name, None)
        # The first output waits until the size below is set.
        time.sleep(0.2)
        os.execvp(argv[0], argv)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
    keys = list(keys)
    begin = last = time.monotonic()
    try:
        while (now := time.monotonic()) < begin + seconds:
            while keys and begin + keys[0][0] <= now:
                os.write(fd, keys.pop(0)[1])
            due = begin + (keys[0][0] if keys else seconds) - now
            if not select.select([fd], [], [], max(0, min(due, 0.2)))[0]:
                continue
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            now = time.monotonic()
            yield now - last, data
            last = now
    finally:
        os.close(fd)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)


def held(key, first, rate, count):
    return [(first + i / rate, key) for i in range(count)]


def plasma():
    """A small truecolor picture that moves over a still text screen."""
    out = ["\x1b[?1049h\x1b[?25l\x1b[2J"]
    out += [f"\x1b[{y + 1};1H{y:3} still text " + "." * 60 for y in range(ROWS)]
    yield 0, "".join(out).encode()
    for t in range(150):
        out = ["\x1b[?2026h"]
        for y in range(20):
            out.append(f"\x1b[{y + 5};90H")
            for x in range(40):
                v = math.sin(x / 6 + t / 9) + math.sin(y / 4 - t / 7)
                r, g, b = (int(127 + 40 * (v + k)) for k in (-1, 0, 1))
                out.append(f"\x1b[48;2;{r};{g};{b}m ")
        out.append("\x1b[m\x1b[?2026l")
        yield 1 / 30, "".join(out).encode()
    yield 1 / 30, b"\x1b[?25h\x1b[?1049l"


def doom():
    """Every cell changes in every frame, like Doom drawn with half blocks."""
    yield 0, b"\x1b[m\x1b[?1049h\x1b[?25l"
    for t in range(140):
        out = ["\x1b[H"]
        for y in range(ROWS):
            out.append(f"\x1b[{y + 1};1H")
            for x in range(COLS):
                pair = []
                for row in (2 * y, 2 * y + 1):
                    depth = 60 / (abs(row - 50) + 2)
                    u = int((x - 80) * depth / 4 + t * 3)
                    v = int(depth * 24 + t * 5)
                    shade = 40 + ((u ^ v) & 31) * 5 - min(30, int(depth))
                    pair += [shade + (t + x) % 3, shade * 3 // 4, shade // 2]
                out.append("\x1b[38;2;{};{};{};48;2;{};{};{}m▀".format(*pair))
        yield 1 / 35, "".join(out).encode()
    yield 1 / 35, b"\x1b[?25h\x1b[?1049l"


def record(directory):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    source = str(Path(__file__).resolve().parent.parent / "src" / "win32.zig")
    down = held(b"\x05", 1.5, 30, 150)
    programs = {
        "nvim": (["nvim", "--clean", "-n", "-R", "+set number", source], down, 7),
        "nvim-edit": (
            ["nvim", "--clean", "-n", source],
            [
                *held(b"j", 1, 20, 20),
                *held(b"x", 2.5, 10, 5),
                *((3 + i / 15, bytes([c])) for i, c in enumerate(b"oHello world")),
                (4.5, b"\x1b:vsplit\r"),
                *held(b"\x04", 5, 5, 8),
                (6.8, b":qa!\r"),
            ],
            8,
        ),
        "top": (["top", "-d", "0.2"], [], 6),
        "less": (
            ["less", source],
            [*held(b" ", 0.6, 8, 12), *held(b"k", 2.5, 25, 40)],
            5,
        ),
    }
    if shutil.which("htop"):
        programs["htop"] = (["htop", "-d", "2"], [], 6)
    made = {"plasma": plasma(), "doom": doom()}
    for name, (argv, keys, seconds) in programs.items():
        if shutil.which(argv[0]):
            made[name] = play(argv, keys, seconds)
        else:
            print(f"{argv[0]} is not installed, skipped", file=sys.stderr)
    for name, pieces in made.items():
        with (directory / f"{name}.rec").open("wb") as file:
            for wait, data in pieces:
                file.write(struct.pack(">II", round(wait * 1e6), len(data)) + data)


# The library checks its own patches and refuses bad ones. To see whether the
# judge notices them too, this check goes first. Stale sites fail loudly.
TRUST = [
    ("self.stale = c.broken or !self.same();", "self.stale = false;"),
    ("self.stale = n.broken or c.broken or !self.same();", "self.stale = false;"),
]
FAULTS = {
    "cursor": ("self.go(c.y, c.x);", "self.go(c.y, c.x + 1);"),
    "pen": ("        self.sgr(c.style);\n", ""),
    "colors": ("a.style(p).eql(b.style(q)) and ", ""),
    "accents": ("mem.eql(u21, a.accents(p), b.accents(q)) and ", ""),
    "links": (" and a.link(p).eql(b.link(q));", ";"),
    "background": (" and a.background(p).eql(b.background(q));", ";"),
    "modes": (
        "const changed = (new ^ old) & ~separate;",
        "const changed = (new ^ old) & mouse;",
    ),
    "mouse": ("if (@hasField(ghostty.Mode, name))", "if (false)"),
    "keyboard": ("\\x1b[<8u\\x1b[={d}u", "\\x1b[={d}u"),
    "margins": ("if (region.top != 0 or", "if (false and region.top != 0 or"),
    "full line": ("(c.pending_wrap or beside)", "(beside)"),
    "last character": (
        "(c.pending_wrap or beside)",
        "(c.pending_wrap or (beside and c.x > 999))",
    ),
    "line drawing": ("result[i * 3 + 2] = '0'", "result[i * 3 + 2] = 'A'"),
    "verbatim": ("if (repeats) c.put(n.verbatim.items);", ""),
    "scrollback": (
        "if (top.node != now.node or",
        "if (top.y > 9999 and top.node != now.node or",
    ),
    "saved cursor": ('self.put("\\x1b7");', ""),
    "repair": ("for (from..to) |row|", "for (from + 1..to) |row|"),
    "half sequence": ("self.shown.put(n.pending.items);", ""),
    "wrapped return": (
        "wrapping and a.head.wrap",
        "false and wrapping and a.head.wrap",
    ),
    "scrolling": ("{d}{c}\\x1b[r", "{d}{c}"),
    "joined characters": ("const other = !safe(cell) and", "const other = false and"),
    "tab stops": ('if (tabs) self.put("\\x1b[3g");', ""),
}


def faults(directory, source):
    text = Path(source).read_text()
    for i, (name, change) in enumerate(FAULTS.items()):
        broken = text
        for old, new in (*TRUST, change):
            if broken.count(old) != 1:
                raise ValueError(f"{name}: {broken.count(old)} places to change")
            broken = broken.replace(old, new)
        (Path(directory) / str(i)).mkdir(parents=True, exist_ok=True)
        (Path(directory) / str(i) / "screen.zig").write_text(broken)


def check(recordings, *judges):
    survivors = []
    for name, judge in zip(FAULTS, judges, strict=True):
        result = sp.run(
            [judge, "property", recordings, "1", "2000"],
            timeout=300,
            capture_output=True,
            check=False,
        )
        # A crash or a stopped library is no proof that the judge can see.
        if result.returncode == 1 and any(
            sign in result.stderr for sign in (b" differs at byte ", b"NotQuit")
        ):
            print("noticed", name, flush=True)
        else:
            survivors.append(f"{name} ({result.returncode})")
    if survivors:
        sys.exit(f"Not noticed: {survivors}")


class Companion:
    """The real program on the other end of two pipes."""

    def __init__(self, path):
        self.process = sp.Popen([path], stdin=sp.PIPE, stdout=sp.PIPE)
        self.send(b"w", struct.pack(">HH", COLS, ROWS))

    def send(self, kind, payload=b""):
        self.process.stdin.write(kind + struct.pack(">I", len(payload)) + payload)

    def ask(self, kind, payload=b""):
        """Return (position, reason or None, bytes)."""
        self.send(kind, payload)
        self.process.stdin.flush()
        head = self.process.stdout.read(22)
        kind, size, position, _, reason = struct.unpack(">cIQQB", head)
        assert kind == b"a"
        data = self.process.stdout.read(size - 17)
        return position, None if reason == 255 else reason, data

    def memory(self):
        status = Path(f"/proc/{self.process.pid}/status").read_text()
        return next(
            int(line.split()[1])
            for line in status.splitlines()
            if line.startswith("VmHWM")
        )

    def close(self):
        self.process.stdin.close()
        code = self.process.wait(timeout=20)
        self.process.stdout.close()
        return code


def pipes(path, recordings):
    """What reached the user has to look like the whole output."""
    for file in sorted(Path(recordings).glob("*.rec")):
        raw, output, i = file.read_bytes(), [], 0
        while i < len(raw):
            size = struct.unpack_from(">I", raw, i + 4)[0]
            output.append(raw[i + 8 : i + 8 + size])
            i += 8 + size
        output = b"".join(output)[:3_000_000]
        server, user, whole = (Companion(path) for _ in range(3))
        at = patches = 0
        for end in range(0, len(output), 50_021):
            server.send(b"o", output[end : end + 50_021])
            made = min(len(output), end + 50_021)
            exact = output[at : at + 1000]
            server.send(b"s", exact)
            user.send(b"o", exact)
            at += len(exact)
            position, reason, data = server.ask(
                b"c", b"\1" + output[at : min(made, at + 65536)]
            )
            user.send(b"o", data)
            at = position
            if reason is not None:
                server.send(b"s", output[at:made])
                user.send(b"o", output[at:made])
                at = made
            else:
                patches += 1
        user.send(b"o", output[at:])
        whole.send(b"o", output)
        assert user.ask(b"r")[2] == whole.ask(b"r")[2], file.name
        print(
            f"{file.stem}: {patches} patches, {server.memory()} KiB at most", flush=True
        )
        assert [c.close() for c in (server, user, whole)] == [0, 0, 0]
    # Nonsense ends the program, but never with a crash, and never hangs it.
    random = Random(7)
    for _ in range(300):
        junk = Companion(path)
        try:
            for _ in range(random.randrange(12)):
                size = random.choice((0, 1, 2, 4, 300, 70_000))
                junk.send(
                    random.choice((b"o", b"s", b"c", b"f", b"r", b"w", b"x", b"?")),
                    random.randbytes(size),
                )
            junk.process.stdin.write(random.randbytes(random.randrange(9)))
            junk.process.stdin.flush()
            junk.process.stdin.close()
        except BrokenPipeError:
            with suppress(BrokenPipeError):
                junk.process.stdin.close()
        reader = Thread(target=junk.process.stdout.read)
        reader.start()
        assert junk.process.wait(timeout=20) == 0
        reader.join()
        junk.process.stdout.close()
    print("300 nonsensical conversations ended without a crash")


if __name__ == "__main__":
    {"record": record, "faults": faults, "check": check, "pipes": pipes}[sys.argv[1]](
        *sys.argv[2:]
    )
