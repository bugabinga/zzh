"""What the user sees while there is no connection, judged by a real terminal."""

import os
import re
import select
import shutil
import signal
import struct
import subprocess as sp
import termios
import time

from live import BIN, Session, until

NOTICE = re.compile(rb"zzh: no connection for (\d+) s \xc2\xb7 typing is kept")
QUIT = {
    "plain": (b"", b"\x1d"),
    "kitty": (b"\\033[>1u", b"\x1b[93;5u"),
    "kitty, Num Lock": (b"\\033[>1u", b"\x1b[93;133u"),
    "kitty, all events": (b"\\033[>15u", b"\x1b[57442;5u\x1b[93;5:1u"),
    "modifyOtherKeys": (b"\\033[>4;2m", b"\x1b[27;5;93~"),
}
PROGRAM = (
    b"\\033[?1049h\\033[?1000h\\033[?1006h\\033[?2004h\\033[?25l\\033[5 q\\033[31m"
)


class Watched(Session):
    """A session whose terminal is Ghostty: qa/terminal.zig."""

    def __init__(self, *args, before=b"", size=(36, 112), **kw):
        super().__init__(*args, **kw)
        self.before = before
        self.size = size

    def __enter__(self):
        self.tool = sp.Popen(
            [os.environ["ZZH_TERMINAL"]], stdin=sp.PIPE, stdout=sp.PIPE
        )
        self.ask(b"w", struct.pack(">HH", *reversed(self.size)))
        self.ask(b"o", self.before)
        super().__enter__()
        termios.tcsetwinsize(self.tty, self.size)
        return self

    def __exit__(self, *_):
        super().__exit__()
        self.tool.stdin.close()
        self.tool.wait(timeout=5)
        self.tool.stdout.close()

    def ask(self, kind, payload=b""):
        self.tool.stdin.write(kind + struct.pack(">I", len(payload)) + payload)
        self.tool.stdin.flush()
        size = struct.unpack(">xI", self.tool.stdout.read(5))[0]
        return self.tool.stdout.read(size)

    def step(self, wait=0.05):
        """Show what zzh writes. False if there was nothing."""
        if not select.select([self.fd], [], [], wait)[0]:
            return False
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            return False
        self.total += len(data)
        if said := self.ask(b"o", data):
            os.write(self.fd, said)
        return True

    def run(self, seconds):
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0:
            self.step(min(left, 0.05))

    def settle(self, quiet=0.4):
        last = time.monotonic()
        while time.monotonic() - last < quiet:
            if self.step():
                last = time.monotonic()

    def state(self):
        return self.ask(b"s")

    def text(self):
        return self.ask(b"t")

    def shows(self, text, timeout=10):
        def seen():
            self.step()
            return text in self.text()

        until(seen, timeout)

    def notice(self):
        found = NOTICE.findall(self.text())
        assert len(found) < 2, "more than one notice"
        return int(found[0]) if found else None

    def resize(self, rows, cols):
        self.ask(b"w", struct.pack(">HH", cols, rows))
        termios.tcsetwinsize(self.tty, (rows, cols))
        self.app.send_signal(signal.SIGWINCH)

    def cursor(self):
        return re.findall(rb"\x1b\[\d+;\d+H", self.state())[-1]


def wait_for(app, soonest=1.5, latest=3.2, seconds=4):
    """The notice comes, counts and leaves the cursor alone."""
    start = time.monotonic()
    cursor = app.cursor()
    until(lambda: app.step() and app.notice() is not None, latest + 1)
    took = time.monotonic() - start
    assert soonest < took < latest, took
    seen = set()
    while time.monotonic() < start + took + seconds:
        app.step()
        seen.add(app.notice())
    assert None not in seen and len(seen) >= seconds, seen
    assert app.cursor() == cursor, (cursor, app.state()[-600:])
    return took


def gone(app, before):
    until(lambda: app.step() and app.notice() is None, 15)
    app.settle()
    after = app.state()
    # Where a shell erased a key there is a space instead of nothing.
    before, after = (re.sub(rb" +(?=\r\n)", b"", x) for x in (before, after))
    assert after == before, difference(before, after)
    assert b"zzh: no conn" not in app.text(), "a copy went into the scrollback"


def clean(app, before):
    """Everything that the program switched on is off again."""
    app.settle(0.8)
    app.finish(255)
    app.settle(0.1)
    state = app.state()
    assert state.endswith(b"\nprimary none keys 0"), state[-80:]
    for mode in (b"[?1000", b"[?2004", b"[?25l", b" q", b"[>4", b"[0;31m"):
        assert mode not in state, (mode, state[-300:])
    assert app.text().strip() == before.replace(b"\r", b"").strip()


def difference(a, b):
    i = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    return a[max(0, i - 200) : i + 200], b[max(0, i - 200) : i + 200]


def live(d):
    if "ZZH_TERMINAL" not in os.environ:
        return print("no terminal to look at: notices not checked", flush=True)
    cfg = d / "cfg"
    original = cfg.read_text()
    proxy = original.split("ProxyCommand ")[1].splitlines()[0]
    down = d / "down"
    (d / "line").write_text(f"while test -e {down}; do sleep .05; done\nexec {proxy}\n")
    cfg.write_text(original.replace(proxy, f"/bin/sh {d}/line"))
    text = d / "home/text"
    text.write_text(
        "".join(f"line {i} \u4f60\u597d \u2500\u2500 text\n" for i in range(999))
    )
    local = b"".join(b"local %d\r\n" % i for i in range(5))

    def login(command=None, **kw):
        argv = [BIN, "-F", cfg, *(["-t"] if command else []), "lab"]
        if command:
            argv.append(command)
        return Watched(d, None, argv=argv, before=local, **kw)

    programs = {
        "a shell prompt": (None, b"echo one; echo two\r", b"two\n"),
        "a first line": ("exec sh", b"", b"$ "),
        "a full screen": (None, b"tail -60 text\r", b"line 998"),
        "less": ("less text", b"  ", b"line 80"),
        "half a sequence": (r"printf 'half\n\033[31'; read x", b"", b"half"),
    }
    if shutil.which("nvim"):
        nvim = shutil.which("nvim")
        programs["nvim"] = (f"{nvim} --clean +'set number' text", b"\x06jj", b"line 40")
    for name, (command, keys, sign) in programs.items():
        with login(command) as app:
            app.settle(0.8)
            app.send(keys)
            app.shows(sign)
            app.settle(0.8)
            before = app.state()
            down.touch()
            app.cut()
            took = wait_for(app)
            down.unlink()
            gone(app, before)
            for i in range(5) if command is None or "read" in command else ():
                assert b"local %d\n" % i in app.text(), i
            print(f"{name}: notice after {took:.1f} s, screen as before", flush=True)
    # The first line in the last row: the screen has to scroll for the notice.
    with login("exec sh", size=(6, 80)) as app:
        app.settle(0.8)
        down.touch()
        app.cut()
        app.run(3.5)
        assert app.notice() is not None
        lines = app.text().splitlines()
        assert lines[4] == b"local 4" and lines[5].endswith(b"$ "), lines
        down.unlink()
        app.send(b"echo a''gain\r")
        app.shows(b"\nagain\n")
        assert b"zzh:" not in app.text()
    # A new size moves the text, and the notice with it.
    for command, keys, sign in (
        ("less text", b" ", b"line 40"),
        (None, b"echo one; echo two\r", b"two\n"),
        (None, b"tail -60 text\r", b"line 998"),
    ):
        for size in ((20, 60), (50, 150)):
            with login(command) as app:
                app.settle(0.8)
                app.send(keys)
                app.shows(sign)
                app.settle()
                down.touch()
                app.cut()
                wait_for(app, seconds=1)
                app.resize(*size)
                app.run(1.5)
                assert app.notice() is not None
                down.unlink()
                until(lambda app=app: app.step() and app.notice() is None, 15)
                app.settle(0.8)
                assert b"zzh: no conn" not in app.text(), app.text()[-1500:]
                app.send(b"q" if command else b"echo a''gain\r")
                app.shows(b"local 4" if command else b"\nagain\n")
                if not command:
                    lines = app.text().splitlines()
                    assert sum(line.rstrip().endswith(b"$") for line in lines) == 1, (
                        lines
                    )
                    assert (
                        lines.count(b"two")
                        + sum(line.startswith(b"line 998 ") for line in lines)
                        < 2
                    )
                    for i in range(5):
                        assert lines.count(b"local %d" % i) == 1, lines
    print("resized under the notice: it is gone, all lines are there", flush=True)
    # Output scrolls the screen right after the return.
    with login("i=0; while :; do echo tick $i; i=$((i+1)); sleep .2; done") as app:
        app.shows(b"tick 40", 20)
        down.touch()
        app.cut()
        wait_for(app)
        down.unlink()
        until(lambda: app.step() and app.notice() is None, 15)
        app.run(1)
        ticks = [int(n) for n in re.findall(rb"^tick (\d+)$", app.text(), re.MULTILINE)]
        assert ticks == list(range(len(ticks))) and b"zzh:" not in app.text()
    # A frozen ssh cannot notice anything, but what is typed gets no receipt.
    with login() as app:
        app.settle(0.8)
        down.touch()
        app.freeze()
        app.run(3)
        assert app.notice() is None, "nobody asked"
        app.send(b"x")
        wait_for(app)
        down.unlink()
        app.shows(b"$ x", 20)
        assert b"zzh:" not in app.text()
    # A terminal that takes nothing just then still gets the notice removed.
    with login("exec sh") as app:
        app.settle(0.8)
        before = app.state()
        down.touch()
        app.cut()
        wait_for(app, seconds=1)
        termios.tcflow(app.tty, termios.TCOOFF)
        down.unlink()
        time.sleep(3)
        termios.tcflow(app.tty, termios.TCOON)
        gone(app, before)
    print("a busy terminal: the notice still goes", flush=True)
    # A few bytes of output that keep a model busy must not keep keys waiting.
    work = "printf '\\033[?69h\\033[3;70s\\033[99;9H'; read x; yes '' | head -n 700000; echo done"
    with Session(d, work) as app:
        app.read(b"\x1b[99;9H")
        app.send(b"\n")
        start = time.monotonic()
        app.read(b"done", timeout=30)
        took = time.monotonic() - start
        assert took < 4, took
    print(f"output that is hard to follow: {took:.1f} s", flush=True)
    # A terminal of 30 columns, and one that says nothing at login.
    with login("read x", size=(8, 30)) as app:
        app.settle(1)
        assert b"zzh:" not in app.text()
        down.touch()
        app.cut()
        app.shows(b"zzh: offline 3 s")
        down.unlink()
    print("ticks in order · narrow terminal", flush=True)
    for name, (ask, key) in QUIT.items():
        command = f"printf '{(PROGRAM + ask).decode()}'; echo screen; read x"
        for wait in (0.7, 3):  # before and with the notice
            with login(command) as app:
                app.shows(b"screen")
                app.settle()
                down.touch()
                app.cut()
                app.run(wait)
                assert (app.notice() is not None) == (wait > 2)
                app.send(key)
                clean(app, local)
            down.unlink()
    print("Ctrl-] offline: " + " · ".join(QUIT) + " · all modes off", flush=True)
    # ssh asks on the same screen. The program is not told and need not redraw.
    key = ["ssh-keygen", "-q", "-p", "-f", d / "id"]
    sp.run([*key, "-P", "", "-N", "secret"], check=True, stdout=sp.DEVNULL)
    ask = d / "ask"
    cfg.write_text(cfg.read_text().replace(" BatchMode yes\n", ""))
    env = dict(os.environ, SSH_ASKPASS=str(ask), SSH_ASKPASS_REQUIRE="force")
    for command, sign in (("less text", b"line 30"), ("exec sh", b"$")):
        ask.write_text("#!/bin/sh\necho secret\n")
        ask.chmod(0o700)
        with login(command, env=env) as app:
            app.shows(sign)
            app.settle()
            before = app.state()
            column = app.cursor().split(b";")[1]
            tty = os.ttyname(app.tty)
            ask.write_text(
                f"#!/bin/sh\nprintf '\\r\\nPassword:\\r\\nagain:' >{tty}\necho secret\n"
            )
            app.cut()
            app.shows(b"again:")
            until(lambda app=app: not app.step() and b"again:" not in app.state(), 10)
            app.settle(1)
            if command == "less text":
                assert app.state() == before, difference(before, app.state())
            else:  # what was there is in the scrollback, the prompt on top
                assert app.cursor() == b"\x1b[1;" + column, app.cursor()
                assert app.text().splitlines()[-1].endswith(b"$ ")
                assert b"local 4\n" in app.text()
    sp.run([*key, "-P", "secret", "-N", ""], check=True, stdout=sp.DEVNULL)
    cfg.write_text(original)
    print("ssh asked for a password: the screen came back", flush=True)


def network(net, d):
    """The same over datagrams. Called by qa/network.py."""
    local = b"local 1\r\nlocal 2\r\n"

    def login(command):
        net.seen.clear()
        argv = [BIN, "-tt", "-F", d / "cfg", "lab", command]
        app = Watched(d, None, argv=argv, before=local)
        return app

    with login("echo one; sleep 9; exec sh") as app:
        app.shows(b"one")
        app.run(1)
        app.cut()
        app.run(7)
        assert net.seen and b"zzh:" not in app.text(), "silence is not an outage"
        app.shows(b"$ ", 5)
        app.settle()
        before = app.state()
        logins = net.logins
        for typed in (False, True):
            net.udp = net.tcp = False
            if typed:
                app.send(b" \x7f")
            # An idle client asks every 5 s.
            took = wait_for(app, latest=3 if typed else 7.7)
            net.udp = net.tcp = True
            gone(app, before)
            how = "after a key" if typed else "idle"
            assert typed or net.logins == logins, "datagrams were enough"
            print(f"blackout, {how}: notice after {took:.1f} s", flush=True)
        logins = net.logins
        net.udp = False
        wait_for(app, latest=7.7)
        gone(app, before)
        assert net.logins > logins
        net.udp = True
        print("datagrams blocked: notice until ssh is back", flush=True)
    for name, (ask, key) in QUIT.items():
        command = f"printf '{(PROGRAM + ask).decode()}'; echo screen; read x"
        with login(command) as app:
            app.shows(b"screen")
            app.run(1)
            assert net.seen
            net.udp = net.tcp = False
            app.send(b"k")
            wait_for(app, seconds=1)
            app.send(key)
            clean(app, local)
        net.udp = net.tcp = True
        print(f"{name}: Ctrl-] quits under the notice", flush=True)
