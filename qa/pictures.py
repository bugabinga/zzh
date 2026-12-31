"""What does the user see, and how old is it? Real programs that outrun the line."""

import os
import re
import select
import shlex
import shutil
import signal
import statistics
import struct
import subprocess as sp
import time
from contextlib import suppress
from pathlib import Path
from random import Random

from live import until

# A picture of many colors, 30 times a second, and last the time of its making.
MOVIE = r"""import sys, time
from math import sin
out = sys.stdout.buffer
out.write(b"\x1b[?1049h\x1b[?25l\x1b[2J")
start = time.monotonic()
for t in range(int(30 * float(sys.argv[1]))):
    text = ["\x1b[?2026h"]
    for y in range(int(sys.argv[3])):
        text.append(f"\x1b[{y + 2};1H")
        for x in range(int(sys.argv[2])):
            v = sin(x / 6 + t / 9) + sin(y / 4 - t / 7)
            text.append("\x1b[48;2;%d;%d;%dm " % tuple(int(127 + 40 * (v + k)) for k in (-1, 0, 1)))
    text.append(f"\x1b[m\x1b[HT{time.monotonic():.3f}.\x1b[?2026l")
    out.write("".join(text).encode())
    out.flush()
    time.sleep(max(0, start + t / 30 - time.monotonic()))
out.write(b"\x1b[2;1Hthe end")
out.flush()
time.sleep(1)
out.write(b"\x1b[?25h\x1b[?1049l")
"""


class Screen:
    """Ghostty's terminal: the companion itself, which tells what it has read."""

    def __init__(self, program, rows=36, cols=112):
        self.process = sp.Popen(
            program if isinstance(program, list) else [program],
            stdin=sp.PIPE,
            stdout=sp.PIPE,
        )
        self.send(b"w", struct.pack(">HH", cols, rows))

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.wait(timeout=5)

    def send(self, kind, data=b""):
        self.process.stdin.write(kind + struct.pack(">I", len(data)) + data)
        self.process.stdin.flush()

    def picture(self):
        self.send(b"r")
        head = self.process.stdout.read(22)
        data = self.process.stdout.read(struct.unpack(">I", head[1:5])[0] - 17)
        return data if head[21] == 255 else None


def helpers(d):
    cache = os.fsencode(d / "home/.cache/zzh/h-")
    for path in Path("/proc").glob("[0-9]*/cmdline"):
        try:
            if path.read_bytes().startswith(cache):
                yield int(path.parent.name)
        except OSError:
            pass


def children(pid):
    path = Path(f"/proc/{pid}/task/{pid}/children")
    return map(int, path.read_text().split()) if path.exists() else ()


def zombies(pid):
    states = (Path(f"/proc/{c}/stat").read_text() for c in children(pid))
    return [s for s in states if s.rsplit(")", 1)[1].split()[0] == "Z"]


def mates(d):
    """The companions that run."""
    for helper in helpers(d):
        for pid in children(helper):
            for child in (pid, *children(pid)):
                with suppress(OSError):
                    if Path(f"/proc/{child}/cmdline").read_bytes().startswith(b"c-"):
                        yield child


def strike(d, fault):
    for pid in until(lambda: list(mates(d))):
        os.kill(pid, fault)


def companion(d):
    return next((d / "home/.cache/zzh").glob("c-*"), None)


def copy(d):
    """A companion of our own, to look at screens. The first login brings it."""
    ours = d / "screen"
    ours.mkdir()
    return Path(shutil.copy(until(lambda: companion(d)), ours))


def drain(app, screen, seconds, sample=None):
    """Read for a while, and look at the screen 20 times a second."""
    end = look = time.monotonic()
    end += seconds
    while (now := time.monotonic()) < end:
        if app.pending:
            screen.send(b"o", app.pending)
            app.pending = b""
        if select.select([app.fd], [], [], max(0, min(look, end) - now))[0]:
            app.pending = os.read(app.fd, 65536)
        elif sample and now >= look:
            look = now + 0.05
            sample(screen.picture() or b"")
    screen.send(b"o", app.pending)
    app.pending = b""


def movie(app, program, cols, rows, seconds=8):
    """Return the ages of the picture in ms, and how many there were a second."""
    made = shlex.join(
        ["python3", "-ISB", "-c", MOVIE, str(seconds), str(cols), str(rows)]
    )
    app.pending = b""
    seen, ages = set(), []

    def sample(picture):
        if found := re.search(rb"T(\d+\.\d+)\.", picture):
            ages.append((time.monotonic() - float(found[1])) * 1000)
            seen.add(found[1])

    with Screen(program) as screen:
        app.send(made.encode() + b"\r")
        drain(app, screen, seconds, sample)
    ages = ages[20:]  # the first second is still about finding out
    return statistics.median(ages), max(ages), len(seen) / seconds


# Runs a program in a terminal of its own and notes what it writes.
WITNESS = r"""import os, pty, select, sys, termios, tty
size = termios.tcgetwinsize(0)
log = open(sys.argv[1], "wb", buffering=0)
pid, program = pty.fork()
if pid == 0:
    termios.tcsetwinsize(0, size)
    os.execvp(sys.argv[2], sys.argv[2:])
tty.setraw(0)
os.write(1, b"\x1b[m")
while True:
    ready = select.select([0, program], [], [])[0]
    if 0 in ready:
        os.write(program, os.read(0, 4096))
    if program in ready:
        data = os.read(program, 65536)
        log.write(data)
        while data:
            data = data[os.write(1, data):]
"""


def witnessed(log, *argv):
    return shlex.join(["python3", "-ISB", "-c", WITNESS, str(log), *argv]).encode()


def same(user, truth, name):
    for screen in (truth, user):
        screen.send(b"o", b"\x1b7\x1b[Hx\x1b8")  # the last character counts, too
    wanted, got = truth.picture(), user.picture()
    at = len(os.path.commonprefix([wanted or b"", got or b""]))
    around = slice(max(0, at - 60), at + 90)
    assert wanted and got == wanted, (name, at, wanted[around], got[around])


def compare(user, log, program, name):
    """The user has to see what the program drew."""
    with Screen(program) as truth:
        truth.send(b"o", b"\x1b[m" + log.read_bytes())
        same(user, truth, name)


def movies(net, d, login, ready, spare):
    """An animation that outruns the line, next to ssh and to zzh without companion."""
    old = {}
    for rate, cols, rows in ((1, 40, 20), (5, 110, 34)):
        for name in ("ssh", "exact", "zzh"):
            if name == "exact":
                companion(d).unlink()
                broken = d / "home/.cache/zzh" / spare.name
                broken.write_text("#!/bin/sh\n")
                broken.chmod(0o700)
            with login("ssh") if name == "ssh" else login() as app:
                ready(app, name != "ssh")
                net.rate, net.queue = rate * 125_000, 0.2
                median, worst, pictures = movie(app, spare, cols, rows)
                net.rate, net.queue = None, 0.05
            for pid in helpers(d):  # its goodbye may have been lost
                os.kill(pid, signal.SIGKILL)
            old[name] = median
            print(
                f"{rate} Mbit/s, {name}: picture {median:.0f} ms old, at most {worst:.0f}, {pictures:.1f} a second",
                flush=True,
            )
        assert old["zzh"] < 400 and old["zzh"] < old["exact"] / 3, old


def programs(net, d, login, ready, spare):
    """Real programs on a slow line: in the end the user sees what they drew."""
    text = d / "home/text"
    text.write_text("".join(f"{i} " + "word " * (i % 17) + "\n" for i in range(9000)))
    page = [b" "] * 40 + [b"b"] * 9 + [b"/8800 \r"]
    scroll = [b"\x06"] * 40 + [b"\x15"] * 9 + [b":set nu\r", b"8800G"]
    shell = [b"seq 3000\r", b"cat text\r", b"\x03", b"echo $((6*7))\r"]
    editor = shutil.which("nvim", path="/usr/bin") or "vim"
    edit = [editor, "--clean", "-n", str(text)]
    for argv, keys, fault in (
        (["less", str(text)], page, None),
        (edit, scroll, None),
        (["sh"], shell, None),
        (edit, scroll, signal.SIGKILL),
        (edit, scroll, signal.SIGSTOP),
    ):
        log = d / "home/log"
        with login() as app, Screen(spare) as user:
            ready(app)
            app.send(b"stty -echo\r")
            time.sleep(0.3)
            app.pending = b""
            # What the shell says must not count.
            app.send(b"clear; exec " + witnessed(log, *argv) + b"\r")
            app.read(b"\x1b[m")
            net.rate, net.queue = 60_000, 0.2
            drain(app, user, 1)
            for i, key in enumerate(keys):
                if fault and i == 20:
                    strike(d, fault)
                app.send(key)
                drain(app, user, 0.05)
            drain(app, user, 3)
            net.rate, net.queue = None, 0.05
            compare(user, log, spare, argv[0])
            assert not fault or not list(mates(d)), "a companion that failed must go"
            app.app.kill()
        for pid in helpers(d):
            os.kill(pid, signal.SIGKILL)
        what = f", companion hit by {fault.name}" if fault else ""
        print(
            f"{Path(argv[0]).name} at 0.5 Mbit/s{what}: same screen in the end",
            flush=True,
        )


def back(d, login, spare):
    """Return to a shell after a crash. Nobody presses a key."""
    go = d / "home/go"
    go.unlink(missing_ok=True)
    with login() as app, Screen(spare) as before, Screen(spare) as after:
        app.send(b"stty -echo; PS1=; echo re''ady\r")
        app.read(b"ready\r\n")
        until(lambda: list(mates(d)))
        app.send(
            f"clear; seq 100; (until test -e {go}; do sleep .05; done; echo late) &\r".encode()
        )
        app.send(b"echo do''ne\r")
        before.send(b"o", app.read(b"done\r\n"))
        drain(app, before, 0.3)
        app.app.kill()
        app.app.wait()
        go.touch()
        before.send(b"o", b"late\r\n")
        killed = time.monotonic()
        with login() as again:
            again.read(b"Return to it? [Y/n] ", timeout=5)
            asked = time.monotonic() - killed
            again.send(b"\r")
            again.read(b"\n")
            answered = time.monotonic()
            while True:
                drain(again, after, 0.05)
                try:
                    same(after, before, "return")
                    break
                except AssertionError:
                    if time.monotonic() - answered > 3:
                        raise
            took = time.monotonic() - answered
            again.send(b"exit\r")
            again.finish()
    print(
        f"client killed: offered {asked:.2f} s later, whole screen back {took:.2f} s after the answer",
        flush=True,
    )
    return asked


def faults(d, session):
    """Whatever becomes of the companion, all bytes arrive."""
    cache = d / "home/.cache/zzh"
    data = Random(5).randbytes(9 << 20)
    (d / "home/bytes").write_bytes(data)
    good = companion(d).read_bytes()
    name = companion(d)

    def lock():
        name.unlink()
        cache.chmod(0o500)

    def garbage():
        name.unlink()
        name.write_bytes(b"#!/bin/sh\necho nonsense nonsense nonsense nonsense\n")
        name.chmod(0o700)

    for what, spoil, during in (
        ("killed", None, signal.SIGKILL),
        ("stopped", None, signal.SIGSTOP),
        ("missing, cache read-only", lock, None),
        ("not executable", lambda: name.chmod(0o600), None),
        ("damaged", garbage, None),
        ("damaged, uploaded again", None, None),
    ):
        with session("stty raw -echo; echo GO; read x; cat bytes; read x") as app:
            app.read(b"GO\n")
            if spoil:
                spoil()
                # The next login has to cope with it.
                with session(
                    "stty raw -echo; echo GO; read x; cat bytes; read x"
                ) as other:
                    cache.chmod(0o700)
                    other.read(b"GO\n")
                    flood(d, other, data, None)
            flood(d, app, data, during)
        print(
            f"companion {what}: {len(data) >> 20} MiB byte-identical, no zombie",
            flush=True,
        )
    until(lambda: name.exists() and name.read_bytes() == good)


def cut_upload(d, session):
    """Whoever comes back goes on with an upload that was cut."""
    cuts = 0
    for _ in range(40):
        for old in (d / "home/.cache/zzh").glob("c-*"):
            old.unlink()
        with session("echo online; exec sh") as app:
            app.read(b"online")
            early = not companion(d)
            app.cut()
            app.send(b"echo ba''ck\r")
            app.read(b"back", timeout=20)
            until(lambda: companion(d), 15)
            app.send(b"exit\r")
            app.finish()
        cuts += early
        if cuts == 5:
            break
    assert cuts, "always too late"
    print(f"upload cut {cuts} times: the next connection completes it", flush=True)


def flood(d, app, data, fault):
    app.send(b"\n")
    for i in range(0, len(data), 65536):
        if fault and i == 1 << 20:
            strike(d, fault)
        assert app.read(length=65536, timeout=20) == data[i : i + 65536], i
    until(lambda: not any(zombies(pid) for pid in helpers(d)))
    app.send(b"\n")
    app.finish()
