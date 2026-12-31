"""Check where zzh delegates, refuses deployment or resumes a login. Trust SSH itself."""

import os
import re
import shutil
import signal
import subprocess as sp
import termios
import time
from pathlib import Path

from live import BIN, Session, lab, until


def delegation(d):
    # Record the exec boundary instead of testing OpenSSH forwarding and multiplexing.
    ssh = d / "ssh"
    ssh.write_text(r"""#!/bin/sh
printf '%s\0' "$$" "$@" >> "$CALLS"
printf diagnostic >&2
if ! test -t 0; then cat; fi
exit 37
""")
    ssh.chmod(0o700)
    calls = d / "calls"
    env = dict(os.environ, PATH=f"{d}:/usr/bin:/bin", CALLS=str(calls))
    for args in [
        ["-V"],
        ["-G", "lab"],
        ["-s", "lab", "sftp"],
        ["-R", "1234:host:80", "lab"],
        ["-S", "a b", "-O", "exit", "lab"],
        ["-Z", "lab"],
        ["lab", "printf", "'%s'", "'a b $c; !'"],
    ]:
        with Session(d, None, argv=[BIN, *args], env=env) as app:
            app.finish(37)
            assert app.app.stderr.read() == b"diagnostic"
            assert calls.read_bytes().split(b"\0") == [
                str(app.app.pid).encode(),
                *map(os.fsencode, args),
                b"",
            ]
        calls.unlink()
    # An ignored SIGPIPE is the caller's choice; delegation must not undo it.
    ssh.write_text("#!/bin/sh\nkill -PIPE $$\nexit 37\n")
    argv = ["sh", "-c", f"trap '' PIPE; exec {BIN} -V"]
    assert sp.run(argv, env=env, timeout=5, check=False).returncode == 37
    ssh.write_text("#!/bin/sh\nprintf diagnostic >&2\ncat\nexit 37\n")
    blob = bytes(range(256)) * 1024
    result = sp.run(
        [BIN, "-tt", "lab"],
        input=blob,
        env=env,
        capture_output=True,
        timeout=5,
        check=False,
    )
    assert (result.returncode, result.stdout, result.stderr) == (
        37,
        blob,
        b"diagnostic",
    )
    ssh.unlink()
    print("delegation: same PID, exact argv, binary pipe, stderr and status")


def configured(d):
    with Session(
        d, None, argv=[BIN, "-F", d / "cfg", "-oRemoteCommand=echo configured", "lab"]
    ) as app:
        app.read(b"configured")
        app.finish()
    # Just past our 64 KiB limit ssh -G still exits 0. The unread rest might hide
    # a setting that needs stock ssh, so an incomplete answer must delegate.
    dump = sp.check_output(["ssh", "-G", "-F", d / "cfg", "lab"], stderr=sp.DEVNULL)
    names = range((65536 + 200 - len(dump)) // len("sendenv V0000\n"))
    huge = "SendEnv=" + " ".join(f"V{i:04}" for i in names)
    for option in ["ForwardAgent=yes", "EscapeChar=^]", "RemoteForward=1 h:1", huge]:
        argv = [BIN, "-F", d / "cfg", "-tt", "-o", option, "lab", "echo delegated"]
        with Session(d, None, argv=argv) as app:
            app.read(b"delegated")
            app.finish()
        assert not (d / "home/.cache/zzh").exists(), option[:40]
    # Refusing a deployment before any command is sent must not break SSH
    # or result in the command being run twice.
    cache = d / "home/.cache/zzh"
    cache.mkdir(parents=True, mode=0o755)
    cache.chmod(0o755)
    with Session(d, "echo ran >> log; echo fallback") as s:
        s.read(b"fallback")
        s.finish()
    assert (d / "home/log").read_bytes() == b"ran\n"
    cache.rmdir()


def inheritance(d):
    # A language runtime may adjust limits or signals at startup. The shell must
    # get exactly what stock ssh gives it. Read signals from the child: dash
    # blocks them all for a moment while it forks.
    cmd = "echo START; ulimit -a; umask; grep Sig[BI] /proc/self/status; echo END"
    results = []
    for binary in ("ssh", BIN):
        with Session(d, None, argv=[binary, "-tt", "-F", d / "cfg", "lab", cmd]) as app:
            app.read(b"START")
            results.append(app.read(b"END"))
            app.finish()
    assert results[0] == results[1], results
    print("shell inherits stock limits, umask and signals", flush=True)


def policies(d):
    run = d / "run"
    original = run.read_text()
    run.write_text(
        f"cd {d}/home; echo forced >> calls; head -c 6000 /dev/zero; echo greeting; exit 1\n"
    )
    with Session(d, "not-run") as app:
        assert app.read(b"greeting") == bytes(6000) + b"greeting"
        app.finish(1)
    assert (d / "home/calls").read_bytes() == b"forced\n"

    # Fail after upload, before submission. Only the stock invocation may run it.
    for tool, status in [("gzip", 1), ("chmod", 0)]:
        # A successful chmod without execute permission models a noexec cache.
        stub = d / tool
        stub.write_text(f"#!/bin/sh\nexit {status}\n")
        stub.chmod(0o700)
        run.write_text(original.replace("PATH=", f"PATH={d}:"))
        with Session(d, "echo once >> calls; echo fallback") as app:
            app.read(b"fallback")
            app.finish()
        stub.unlink()
    assert (d / "home/calls").read_bytes() == b"forced\nonce\nonce\n"
    # BusyBox head takes more from the terminal than it was asked for.
    stub = d / "head"
    stub.write_text(
        "#!/bin/sh\nexec python3 -ISc 'import sys; "
        'sys.stdout.buffer.write(sys.stdin.buffer.read(int(sys.argv[2])))\' "$@"\n'
    )
    stub.chmod(0o700)
    for helper in (d / "home/.cache/zzh").glob("h-*"):
        helper.unlink()
    with Session(d, "echo greedy") as app:
        app.read(b"greedy")
        app.finish()
    assert list((d / "home/.cache/zzh").glob("h-*")), "upload"
    stub.unlink()
    long = "/tmp" + "/" * 9000
    run.write_text(original.replace("PATH=", f"TMPDIR={long} PATH="))
    cmd = 'test ${#TMPDIR} = 9004 && test "$SSH_TTY" = "$(tty)" && stty -a && echo END; kill -9 $$'
    with Session(d, cmd, stty=("erase", "^H", "iutf8", "-ixon")) as app:
        modes = app.read(b"END\r\n")
        assert b"erase = ^H" in modes and b"-ixon" in modes and b" iutf8" in modes, (
            modes
        )
        app.finish(255)
    run.write_text(original)
    (cached,) = (d / "home/.cache/zzh").glob("h-*")
    owner = cached.read_bytes()
    cached.write_bytes(b"#!/bin/sh\nexit 127\n")
    # Repair on systems like OpenBSD where head does not take -c.
    head = d / "head"
    head.write_text("#!/bin/sh\nexit 1\n")
    head.chmod(0o700)
    run.write_text(original.replace("PATH=", f"PATH={d}:"))
    with Session(d, "echo once >> repaired; echo READY; read x; echo back:$x") as app:
        app.read(b"READY")
        # Reconnects skip these checks, until the cached helper stops working.
        cached.unlink()
        cached.write_text("#!/nonexistent\n")
        cached.chmod(0o700)
        app.cut()
        app.send(b"yes\r")
        app.read(b"back:yes")
        app.finish()
    run.write_text(original)
    head.unlink()
    assert cached.read_bytes() == owner
    assert (d / "home/repaired").read_bytes() == b"once\n"
    print(
        "forced command once · failed upload · SSH_TTY · TMPDIR · tty modes · signal exit",
        flush=True,
    )


def patience(d):
    # Typed keys, a paused terminal or an ssh without explanations must not
    # turn into needless logins: servers ban addresses for those.
    cfg = d / "cfg"
    original = cfg.read_text()
    proxy = original.split("ProxyCommand ")[1].splitlines()[0]
    (d / "counted").write_text(f"echo >>{d}/attempts\nexec {proxy}\n")
    counted = original.replace(proxy, f"/bin/sh {d}/counted")
    cfg.write_text(counted + " LogLevel QUIET\n")
    with Session(d, "echo online; read x") as app:
        app.read(b"online")
        (d / "id").rename(d / "locked")
        app.cut()
        try:
            for _ in range(30):
                time.sleep(0.1)
                app.send(b"k")
        except OSError:
            pass  # it has ended
        app.finish(255)
        (d / "locked").rename(d / "id")
    assert (d / "attempts").read_text() == "\n" * 3, "login, then two refusals"
    (d / "attempts").unlink()
    cfg.write_text(counted)
    reply = "while :; do head -c 1 >/dev/null; echo hi; done"
    with Session(d, f"stty raw -echo; echo online; {reply}") as app:
        app.read(b"online")
        termios.tcflow(app.tty, termios.TCOOFF)
        app.send(b"1")
        time.sleep(1)
        app.send(b"2")  # its receipt waits behind output nobody takes
        time.sleep(4)
        termios.tcflow(app.tty, termios.TCOON)
    assert (d / "attempts").read_text() == "\n", "paused output is not a dead link"
    cfg.write_text(original)
    print("no needless logins while typing or paused", flush=True)


def interactive(d):
    # Use the user's exact alias with no command and no zzh-specific switches.
    # Do not let a real login shell source unrelated profiles in this fixture.
    login = d / "login"
    login.write_text(
        "#!/bin/sh\nexec env PS1=ALIAS-READY: /bin/bash --noprofile --norc -i\n"
    )
    login.chmod(0o700)
    run = d / "run"
    run.write_text(run.read_text().replace("SHELL=/bin/sh", f"SHELL={login}"))
    env = dict(
        os.environ, PATH=f"{BIN.parent}:{os.environ['PATH']}", CFG=str(d / "cfg")
    )
    for name, argv in [
        (
            "nu",
            ["nu", "--no-config-file", "-c", "alias ssh = zzh; ssh -F $env.CFG lab"],
        ),
        (
            "bash",
            [
                "bash",
                "--noprofile",
                "--norc",
                "-O",
                "expand_aliases",
                "-c",
                'alias ssh=zzh\nssh -F "$CFG" lab',
            ],
        ),
    ]:
        with Session(d, None, argv=argv, env=env) as s:
            s.read(b"ALIAS-READY:")
            s.send(b'printf "before:%d\\n" $$\r')
            before = s.read(b"ALIAS-READY:")
            match = re.search(rb"before:(\d+)\r\n", before)
            assert match, before
            pid = match[1]
            # Nu can keep a parent process. Verify the exact process before signalling it.
            parent = s.app.pid
            while Path(f"/proc/{parent}/exe").resolve() != BIN:
                parent = s.child(parent)
                assert parent, "alias never launched zzh"
            transport = s.child(parent)
            assert (
                Path(f"/proc/{transport}/exe").resolve()
                == Path(shutil.which("ssh")).resolve()
            )
            os.kill(transport, signal.SIGKILL)
            s.send(b'printf "after:%d\\n" $$\r')
            s.read(b"after:" + pid + b"\r\n")
            s.send(b"exit\r")
            s.finish()
            until(
                lambda d=d: (
                    not any(p.is_socket() for p in (d / "home/.cache/zzh").iterdir())
                )
            )
            print(f"{name} alias: same remote PID {pid.decode()} after SSH kill")


if __name__ == "__main__":
    with lab() as directory:
        delegation(directory)
        configured(directory)
        inheritance(directory)
        policies(directory)
        interactive(directory)
    with lab() as directory:
        patience(directory)
