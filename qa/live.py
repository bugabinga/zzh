"""Black-box gates for the installed program. No real host, port or user config."""

import errno
import os
import pty
import random
import re
import select
import shlex
import shutil
import signal
import socket
import subprocess as sp
import sys
import tempfile
import termios
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, suppress
from itertools import count
from pathlib import Path


def qemu(cpu):
    emulator = shutil.which(f"qemu-{cpu}-static") or shutil.which(f"qemu-{cpu}")
    if not emulator or not all(c.isalnum() or c in "/.-_" for c in emulator):
        raise ValueError(f"missing emulator or unsafe path for {cpu}: {emulator}")
    return emulator


ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get("ZZH_BIN", ROOT / "zig-out/bin/zzh")).resolve()
now = time.monotonic


@contextmanager
def lab():
    if os.getuid() == 0 or not __debug__:
        sys.exit("Run as an ordinary user with Python assertions enabled")
    with tempfile.TemporaryDirectory(prefix="zzh-", dir="/tmp") as tmp:
        d = Path(tmp)
        home = d / "home"
        home.mkdir(mode=0o700)
        for key in ("host", "id"):
            sp.run(
                ["ssh-keygen", "-q", "-N", "", "-t", "ed25519", "-f", d / key],
                check=True,
            )
        (d / "known").write_text("lab " + (d / "host.pub").read_text())
        (d / "server").write_text(f"""HostKey {d}/host
AuthorizedKeysFile {d}/id.pub
StrictModes no
UsePAM no
AuthenticationMethods publickey
DisableForwarding yes
PermitUserRC no
ForceCommand /bin/sh {d}/run
LogLevel ERROR
""")
        (d / "run").write_text(f"""cd {home} || exit 1
exec env -i HOME={home} SHELL=/bin/sh USER="$(id -un)" PATH=/usr/bin:/bin LANG=C.UTF-8 /bin/sh -c "$SSH_ORIGINAL_COMMAND"
""")
        if cpu := os.getenv("ZZH_OWNER_QEMU"):
            # Probe an actual ELF of the requested ABI and run the uploaded
            # image via QEMU. The SSH daemon and shell remain host-native.
            emulator = qemu(cpu)
            abi = Path(os.getenv("ZZH_ABI", os.environ["ZZH_BIN"])).resolve()
            (d / "abi").write_bytes(abi.read_bytes()[:20])
            run = d / "run"
            replace = f'sed \'s|tu1 /bin/sh|tu1 {d}/abi|; s|[.]/[$]1 probe|{emulator} ./$1 probe|; s|"[.]/[$]f"|{emulator} &|g; s|exec "[$]PWD/|exec {emulator} "$PWD/|\''
            run.write_text(
                run.read_text().replace(
                    "exec env -i",
                    f'original=$SSH_ORIGINAL_COMMAND; SSH_ORIGINAL_COMMAND=$(printf %s "$original" | {replace}); '
                    'case "$original" in *ZZH1:skip*) test "$original" != "$SSH_ORIGINAL_COMMAND" || exit 78;; esac; exec env -i',
                )
            )
        # ProxyCommand gives each connection a private sshd over stdio. No port.
        # macOS audits every login by peer address, so it needs loopback TCP.
        sshd = shutil.which("sshd")
        proxy = f"{sshd} -i -f {d}/server"
        server = None
        if sys.platform == "darwin":
            with socket.create_server(("127.0.0.1", 0)) as free:
                port = free.getsockname()[1]
            address = f"-oListenAddress=127.0.0.1:{port}"
            server = sp.Popen(
                [sshd, "-D", "-f", d / "server", "-oPidFile=none", address]
            )
            proxy = f"nc 127.0.0.1 {port}"
            until(
                lambda: (
                    sp.run(
                        ["nc", "-z", *proxy.split()[1:]], check=False, stderr=sp.DEVNULL
                    ).returncode
                    == 0
                )
            )
        (d / "cfg").write_text(f"""Host lab
 ProxyCommand {proxy}
 UserKnownHostsFile {d}/known
 GlobalKnownHostsFile none
 IdentityFile {d}/id
 IdentitiesOnly yes
 IdentityAgent none
 BatchMode yes
 StrictHostKeyChecking yes
""")
        try:
            global BIN
            saved = BIN
            if cpu := os.getenv("ZZH_CLIENT_QEMU"):
                wrapper = d / "emulated"
                wrapper.write_text(
                    "#!/bin/sh\nexec " + shlex.join([qemu(cpu), str(BIN)]) + ' "$@"\n'
                )
                wrapper.chmod(0o700)
                BIN = wrapper
            yield d
        finally:
            BIN = saved
            if server:
                server.terminate()
                server.wait()
            # Never signal unrelated sessions, even if a test failed.
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                try:
                    args = path.read_bytes().split(b"\0")
                    if any(
                        arg.startswith(os.fsencode(home / ".cache/zzh/h-"))
                        for arg in args
                    ):
                        os.kill(int(path.parent.name), signal.SIGTERM)
                except (ProcessLookupError, PermissionError, FileNotFoundError):
                    pass


def until(fn, seconds=5):
    end = now() + seconds
    while now() < end:
        value = fn()
        if value:
            return value
        time.sleep(0.005)
    raise TimeoutError(fn)


class Session:
    def __init__(self, d, cmd, *, argv=None, env=None, stty=()):
        self.argv = argv or [BIN, "-tt", "-F", d / "cfg", "lab", cmd]
        self.env = env or os.environ
        self.stty = stty
        self.pending = b""
        self.total = 0
        self.killed = set()

    def __enter__(self):
        self.fd, self.tty = pty.openpty()
        os.set_blocking(self.fd, False)
        if self.stty:
            sp.run(["stty", *self.stty], stdin=self.tty, check=True)
        self.saved = termios.tcgetattr(self.tty)
        termios.tcsetwinsize(self.tty, (36, 112))
        self.app = sp.Popen(
            self.argv,
            stdin=self.tty,
            stdout=self.tty,
            stderr=sp.PIPE,
            env=dict(self.env, TERM="xterm-256color"),
        )
        return self

    def __exit__(self, *_):
        if self.app.poll() is None:
            self.app.terminate()
            try:
                self.app.wait(timeout=3)
            except sp.TimeoutExpired:
                self.app.kill()
                self.app.wait()
        os.close(self.fd)
        os.close(self.tty)
        self.app.stderr.close()

    def finish(self, code=0):
        actual = self.app.wait(timeout=8)
        assert actual == code, (actual, self.app.stderr.read(1024))
        restored = termios.tcgetattr(self.tty)
        if sys.platform == "darwin":
            restored[3] &= ~0x20000000  # PENDIN: set for anyone leaving raw mode
        assert self.saved == restored, "local termios not restored"

    def child(self, pid=None):
        pid = pid or self.app.pid
        path = Path(f"/proc/{pid}/task/{pid}/children")
        if sys.platform == "darwin":
            children = sp.run(
                ["pgrep", "-P", str(pid)], capture_output=True, check=False
            )
            ids = children.stdout.split()
        else:
            ids = path.read_text().split()
        return int(ids[0]) if ids else None

    def cut(self):
        def strike():
            pid = self.child()
            if not pid or pid in self.killed:
                return None
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                return None  # it was about to end by itself; zzh starts another
            self.killed.add(pid)
            return pid

        return until(strike)

    def freeze(self):
        pid = until(self.child)
        os.kill(pid, signal.SIGSTOP)
        state = ["ps", "-o", "stat=", "-p", str(pid)]
        until(lambda: sp.check_output(state).startswith(b"T"))
        return pid

    def send(self, data):
        end = now() + 5
        while data:
            if not select.select([], [self.fd], [], max(0, end - now()))[1]:
                raise TimeoutError(f"{len(data)} bytes pending on PTY")
            try:
                data = data[os.write(self.fd, data[:4096]) :]
            except BlockingIOError:
                continue

    def read(self, token=None, length=None, timeout=10):
        end = now() + timeout
        while True:
            if token is not None:
                pos = self.pending.find(token)
                if pos >= 0:
                    length = pos + len(token)
            if length is not None and len(self.pending) >= length:
                result, self.pending = self.pending[:length], self.pending[length:]
                return result
            if (
                self.app.poll() is not None
                and not select.select([self.fd], [], [], 0)[0]
            ):
                raise AssertionError(
                    (
                        self.app.returncode,
                        self.app.stderr.read(512),
                        self.pending[-100:],
                    )
                )
            if now() >= end:
                raise TimeoutError((token, length, self.total, self.pending[-100:]))
            if select.select([self.fd], [], [], 0.2)[0]:
                data = os.read(self.fd, 65536)
                self.total += len(data)
                if token is not None and len(self.pending) > 131072:
                    self.pending = self.pending[-4096:]
                self.pending += data


def recovery(d):
    with Session(
        d, "stty size; echo READY; read x; stty size; echo status:$x; exit 37"
    ) as app:
        assert app.read(b"READY\r\n") == b"36 112\r\nREADY\r\n"
        termios.tcsetwinsize(app.tty, (41, 130))
        app.app.send_signal(signal.SIGWINCH)
        app.cut()
        app.send(b"resume\r")
        assert b"41 130\r\nstatus:resume" in app.read(b"status:resume\r\n")
        app.finish(37)
    cache = d / "home/.cache/zzh"
    files = list(cache.glob("h-*"))
    assert len(files) == 1
    if os.getenv("ZZH_OWNER_QEMU"):
        assert files[0].read_bytes()[4:6] == (d / "abi").read_bytes()[4:6]
        assert files[0].read_bytes()[18:20] == (d / "abi").read_bytes()[18:20]
    stamp = files[0].stat().st_mtime_ns
    print(
        f"deployed helper {files[0].stat().st_size:,} B · SIGWINCH · disconnect · input · exit status · tty restored",
        flush=True,
    )
    return files[0], stamp


def gate(d, rounds):
    rng = random.Random(42)
    cfg = d / "cfg"
    image, stamp = recovery(d)
    cache = image.parent
    # The remote reader verifies the exact byte count; the local one verifies
    # the complete echo including escape strings, NUL, ^C and arbitrary UTF-8.
    count = rounds * 4097
    code = f"""import os
left={count}
os.write(1,b'GO')
while left:
 data=os.read(0,min(left,4096)); assert data
 while data:
  n=os.write(1,data); left-=n; data=data[n:]
os.write(1,b'DONE')"""
    start = now()
    cmd = "stty raw -echo; exec python3 -ISB -c " + shlex.quote(code)
    # Binary data can contain SSH's line-start ~. and ~~ escapes.
    with Session(
        d, None, argv=[BIN, "-e", "none", "-tt", "-F", cfg, "lab", cmd]
    ) as app:
        assert app.read(length=2) == b"GO"
        for i in range(rounds):
            data = i.to_bytes(4) + rng.randbytes(4092)
            if i % 2 == 0:
                app.cut()
            app.send(data)
            if i % 2:
                assert app.read(length=1) == data[:1]
                data = data[1:]
                app.cut()
            assert app.read(length=len(data)) == data, i
            app.send(b"!")
            assert app.read(length=1) == b"!"
        assert len(app.killed) == rounds
        assert app.read(length=4) == b"DONE"
        app.finish()
    print(
        f"{rounds} forced cuts · {count:,} input bytes echoed exactly · {now() - start:.2f} s",
        flush=True,
    )
    for binary in ("ssh", str(BIN)):
        cmd = shlex.join([binary, "-tt", "-F", str(cfg), "lab", 'printf "nested-ok"'])
        with Session(d, cmd) as app:
            app.read(b"nested-ok")
            app.finish()
    assert stamp == image.stat().st_mtime_ns, "warm session uploaded again"
    print("nested ssh · nested zzh · warm cache unchanged", flush=True)
    # An incompressible flood exceeds the journal. Suspend the client side
    # mid-transfer, then cut it. Full input/output equality, not just a marker.
    data = rng.randbytes(12 << 20)
    (d / "home/blob").write_bytes(data)
    start = now()

    # Several at once: only on a busy machine does the program get ahead of us.
    def flood(_):
        with Session(d, "stty raw -echo; cat blob") as app:
            for i in range(0, len(data), 65536):
                if i == 65536:
                    os.kill(app.freeze(), signal.SIGKILL)
                assert app.read(length=65536, timeout=20) == data[i : i + 65536], i
            app.finish()

    many = 2 * (os.cpu_count() or 4) if not os.getenv("ZZH_OWNER_QEMU") else 1
    with ThreadPoolExecutor(many) as pool:
        list(pool.map(flood, range(many)))
    print(
        f"{many} x 12 MiB random flood · stalled then killed SSH · byte-identical · {now() - start:.2f} s",
        flush=True,
    )

    def idle():
        until(lambda: not any(p.is_socket() for p in cache.iterdir()))

    idle()
    # Synchronize with the remote shell through a private FIFO, independent
    # of the PTY and SSH. Closing the writer also unblocks readers on failure.
    release = d / "home/release"
    os.mkfifo(release)
    with os.fdopen(os.open(release, os.O_RDWR), "wb", buffering=0) as control:
        # Wait for actual unread input at the slave and for the sender to finish.
        blocked = r"""import select
print('hungry',flush=True)
assert select.select([0],[],[],5)[0]
assert open('release').readline() == 'exit\n'
print('bye')
raise SystemExit(5)"""
        with Session(
            d, "stty raw -echo; exec python3 -ISB -c " + shlex.quote(blocked)
        ) as app:
            app.read(b"hungry")
            app.send(b"x" * 60000)
            control.write(b"exit\n")
            app.read(b"bye")
            app.finish(5)
        idle()
        # A background PTY holder must not delay the foreground exit status.
        cmd = "(trap '' HUP; echo holding; read x <release; echo done >held) & read x; echo tail; exit 6"
        with Session(d, cmd) as app:
            app.read(b"holding")
            app.send(b"exit\r")
            app.read(b"tail")
            app.finish(6)
            control.write(b"release\n")
            until((d / "home/held").exists)
        idle()
        # Recovery must survive the owner itself. Release the HUP handler
        # only after the client exits and the owner removes its socket.
        # A shell blocked in read can observe EOF and exit before handling HUP.
        editor = r"""import signal
hup = {signal.SIGHUP}
signal.pthread_sigmask(signal.SIG_BLOCK, hup)
with open('release') as control:
 print('editing',flush=True)
 signal.alarm(10)
 signal.sigwait(hup)
 assert control.readline() == 'save\n'
open('recover','x').close()"""
        with Session(d, "exec python3 -ISB -c " + shlex.quote(editor)) as app:
            app.read(b"editing")
            app.app.terminate()
            app.finish(255)
            idle()
            control.write(b"save\n")
            until((d / "home/recover").exists)
    print(
        "unread input at exit · background PTY holder · editor HUP recovery", flush=True
    )
    # Terminal events are opaque. Cut in the middle of clipboard, graphics and
    # split Unicode sequences. Capture bytes, never render them in the QA tty.
    blob = b"\x1b]52;c;eA==\x07\x1b_Gf=24,s=1,v=1;////\x1b\\" + "🦊界".encode()
    path = d / "home/events"
    path.write_bytes(b"")
    with Session(d, "stty raw -echo; echo GO; exec tail -f events") as app:
        app.read(b"GO\n")
        with path.open("ab", buffering=0) as f:
            for i, j in [
                (0, 6),
                (6, 23),
                (23, len(blob) - 5),
                (len(blob) - 5, len(blob)),
            ]:
                f.write(blob[i:j])
                assert app.read(length=j - i) == blob[i:j]
                if j < len(blob):
                    app.cut()
    idle()
    print(
        "tail -f · cuts inside OSC 52, Kitty graphics and UTF-8 · byte-identical",
        flush=True,
    )
    # A dead network says nothing. A frozen ssh cannot notice by keepalive, so
    # only typing into the silence can bring the shell back.
    with Session(d, "echo online; read x; echo back:$x") as app:
        app.read(b"online")
        app.freeze()
        start = now()
        app.send(b"typed\r")
        app.read(b"back:typed", timeout=15)
        print(f"silent link · typed input back after {now() - start:.1f} s", flush=True)
        app.finish()
    with Session(d, "echo online; read x") as app:
        app.read(b"online")
        app.freeze()
        app.send(b"~.")
        app.finish(255)
    original = cfg.read_text()
    for escape in (b"\x1d", b"~."):
        with Session(d, "echo online; read x") as app:
            app.read(b"online")
            marker = d / "retry"
            cfg.write_text(f"Host lab\n ProxyCommand touch {marker}\n")
            app.cut()
            until(marker.exists)
            app.send(escape)
            app.finish(255)
            marker.unlink()
            cfg.write_text(original)
    # Repeated refusals get an address banned. A refused reconnect earns one more
    # attempt in which ssh may ask and explain, then zzh ends as ssh would.
    attempts = d / "attempts"
    proxy = original.split("ProxyCommand ")[1].splitlines()[0]
    (d / "counted").write_text(f"echo >>{attempts}\nexec {proxy}\n")
    counted = original.replace(proxy, f"/bin/sh {d}/counted")
    cfg.write_text(counted)
    with Session(d, "echo online; read x") as app:
        app.read(b"online")
        (d / "id").rename(d / "locked")
        app.cut()
        app.finish(255)
        said = app.app.stderr.read()
        assert b"Permission denied" in said and b"Log in again to return" in said, said
        (d / "locked").rename(d / "id")
    assert attempts.read_text() == "\n\n\n", "login, silent refusal, visible refusal"
    # The same, but ssh gets its answer: back in the same shell.
    sp.run(
        ["ssh-keygen", "-q", "-p", "-P", "", "-N", "secret", "-f", d / "id"],
        check=True,
        stdout=sp.DEVNULL,
    )
    ask = d / "ask"
    ask.write_text(f"#!/bin/sh\necho >>{d}/asked\necho secret\n")
    ask.chmod(0o700)
    cfg.write_text(original.replace(" BatchMode yes\n", ""))
    env = dict(os.environ, SSH_ASKPASS=str(ask), SSH_ASKPASS_REQUIRE="force")
    with Session(
        d, "echo online; read x; sleep .7; echo back:$x:$(stty size)", env=env
    ) as app:
        app.read(b"online")
        app.cut()
        app.send(b"typed\r")
        app.read(b"back:typed:36 112")
        app.finish()
    assert (d / "asked").read_text() == "\n\n", "asked at login and once more"
    sp.run(
        ["ssh-keygen", "-q", "-p", "-P", "secret", "-N", "", "-f", d / "id"],
        check=True,
        stdout=sp.DEVNULL,
    )
    cfg.write_text(original)
    print(
        "cancel offline · refused: ssh asks once, then ends · terminal restored",
        flush=True,
    )


def return_to_abandoned(d):
    cache = d / "home/.cache/zzh"
    question = b"Return to it? [Y/n] "

    def login():
        return Session(d, None, argv=[BIN, "-F", d / "cfg", "lab"])

    def sessions():
        return sum(p.is_socket() for p in cache.iterdir())

    def says(app, name):
        # The echoed command line must not count as its output.
        app.send(f"echo {name}-$kept.\r".encode())
        return app.read(f"{name}-".encode() + app.kept + b".")

    def abandon(app):
        app.app.kill()
        app.app.wait()
        # Only Linux takes ssh down with its parent. Else silence tells.
        time.sleep(0.5 if sys.platform == "linux" else 25)

    def shell(app, kept=b""):
        app.kept = kept
        return app

    with login() as app:
        app.send(b"kept=yes\r")
        says(shell(app, b"yes"), "one")
        with login() as other:  # in use since its first login: never offered
            assert question not in says(shell(other), "other")
            other.send(b"exit\r")
            other.finish()
        abandon(app)
    # A greeting that ends just where the client's buffer wraps.
    run = d / "run"
    plain = run.read_text()
    run.write_text(f"head -c 4050 /dev/zero | tr '\\\\0' x\n{plain}")
    with login() as app:
        app.read(question)
        app.send(b"n\r")
        says(shell(app), "greeted")
        app.send(b"exit\r")
        app.finish()
    run.write_text(plain)
    with login() as app:
        app.send(b"\recho early\r")  # typed before the question: no answer
        app.read(question)
        app.send(b"\r")
        assert b"early" not in says(shell(app, b"yes"), "two")
        app.cut()  # an adopted session reconnects like any other
        says(app, "three")
        assert sessions() == 1
        with login() as other:
            assert question not in says(shell(other), "other")
            other.send(b"exit\r")
            other.finish()
        abandon(app)
    with login() as first, login() as second:  # both are offered, one gets it
        for app in (first, second):
            app.read(question)
        first.send(b"y\r")
        says(shell(first, b"yes"), "first")
        second.send(b"y\r")
        second.read(b"This is a new shell.")
        says(shell(second), "second")
        second.send(b"exit\r")
        second.finish()
        abandon(first)
    with login() as app:
        app.read(question)
        app.send(b"n\r")
        says(shell(app), "fresh")
        app.send(b"exit\r")
        app.finish()
    if sys.platform == "linux":
        # Nobody answers here: a stopped helper may delay a login, not block it.
        helpers = []
        for p in Path("/proc").glob("[0-9]*/cmdline"):
            with suppress(OSError):  # others end meanwhile
                if os.fsencode(cache / "h-") in p.read_bytes():
                    helpers.append(int(p.parent.name))
        for pid in helpers:
            os.kill(pid, signal.SIGSTOP)
        with login() as app:
            assert question not in says(shell(app), "stuck")
            app.send(b"exit\r")
            app.finish()
        for pid in helpers:
            os.kill(pid, signal.SIGCONT)
    with login() as app:
        app.read(question)
        app.send(b"y\r")
        says(shell(app, b"yes"), "last")
        app.send(b"(sleep 1; kill -9 $$) &\r")
        says(app, "dying")
        abandon(app)
    time.sleep(1)
    with login() as app:  # its shell is gone: nothing to return to
        assert question not in says(shell(app), "end")
        app.send(b"exit\r")
        app.finish()
    print("abandoned sessions: offered, adopted, declined, never stolen", flush=True)


def forwarded(d):
    """The keys of whoever is logged in stay within reach, always at one address."""
    for name, old, new in (
        ("server", "DisableForwarding yes", "DisableForwarding no"),
        ("run", "env -i ", 'env -i SSH_AUTH_SOCK="$SSH_AUTH_SOCK" '),
    ):
        text = (d / name).read_text()
        assert old in text
        (d / name).write_text(text.replace(old, new))
    cache = d / "home/.cache/zzh"
    agents = []
    # An sshd that is not root puts its sockets here, and leaves some behind.
    real = Path.home() / ".ssh/agent"
    before = set(real.glob("s.*.sshd.*"))

    def login(owner, option="-A"):
        argv = [BIN, "-F", d / "cfg", "-oIdentityAgent=SSH_AUTH_SOCK", option, "lab"]
        return Session(d, None, argv=argv, env=environ(owner))

    def environ(owner):
        return {**os.environ, "SSH_AUTH_SOCK": str(d / owner)}

    asked = count(1)

    def sees(app, name):
        """Ask until it answers: ssh may still be on its way."""
        n = next(asked)
        ask = f"echo fr''om{n} $SSH_AUTH_SOCK; until ssh-add -l; do sleep .1; done; echo li''sted{n}\r"
        app.send(ask.encode())
        app.read(b"from%d " % n)  # a restored screen shows older answers
        text = app.read(b"listed%d" % n, timeout=15)
        assert b"key-" + name in text and text.count(b"key-") == 1, text
        return re.match(rb"/[\w/.-]+/a-[0-9a-f]{16}", text)[0]

    try:
        for name in ("one", "two"):
            sock = ["-a", d / name]
            agents.append(sp.Popen(["ssh-agent", "-D", *sock], stdout=sp.DEVNULL))
            until((d / name).exists)
            key = ["ssh-keygen", "-q", "-N", "", "-t", "ed25519", "-C", f"key-{name}"]
            sp.run([*key, "-f", d / f"key-{name}"], check=True)
            add = ["ssh-add", "-q", d / f"key-{name}"]
            sp.run(add, env=environ(name), check=True)
        with login("one") as app:
            address = sees(app, b"one")
            for _ in range(3):
                app.cut()
                assert sees(app, b"one") == address
            app.app.kill()
            app.app.wait()
        time.sleep(0.5 if sys.platform == "linux" else 25)
        assert not list(cache.glob("a-*")), "an agent that is gone"
        with login("two") as app:
            app.read(b"[Y/n] ")
            app.send(b"\r")
            time.sleep(1)
            assert sees(app, b"two") == address
            app.send(b"exit 4\r")
            app.finish(4)
        until(lambda: not list(cache.glob("a-*")))
        with login("one", "-a") as app:  # asked for none: gets none
            app.send(b'echo "<$SSH_AUTH_SOCK>"\r')
            app.read(b"<>")
            app.send(b"exit\r")
            app.finish()
        run = d / "run"  # a server with an agent of its own
        text = run.read_text()
        run.write_text(text.replace('"$SSH_AUTH_SOCK"', "/its/own"))
        with login("one", "-a") as app:
            app.send(b'echo "<$SSH_AUTH_SOCK>"\r')
            app.read(b"</its/own>")
            app.send(b"exit\r")
            app.finish()
    finally:
        for agent in agents:
            agent.terminate()
            agent.wait()
        for path in set(real.glob("s.*.sshd.*")) - before:
            with socket.socket(socket.AF_UNIX) as probe:
                if probe.connect_ex(str(path)) == errno.ECONNREFUSED:
                    path.unlink(missing_ok=True)
    print("agent: same address after cuts, a crash and a return", flush=True)


def screens(d):
    import pictures

    def login():
        return Session(d, None, argv=[BIN, "-F", d / "cfg", "lab"])

    with login():
        spare = pictures.copy(d)
    pictures.back(d, login, spare)
    pictures.faults(d, lambda cmd: Session(d, cmd))
    pictures.cut_upload(d, lambda cmd: Session(d, cmd))


if __name__ == "__main__":
    if sys.argv[1:] == ["--recovery"]:
        with lab() as directory:
            recovery(directory)
        sys.exit(0)
    with lab() as directory:
        gate(directory, int(os.environ.get("ZZH_CUTS", "8")))
    with lab() as directory:
        return_to_abandoned(directory)
    with lab() as directory:
        forwarded(directory)
    import notice  # uses this module

    with lab() as directory:
        notice.live(directory)
    if not os.getenv("ZZH_OWNER_QEMU") and sys.platform == "linux":
        with lab() as directory:
            screens(directory)
