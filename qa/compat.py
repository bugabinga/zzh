"""Compare stock SSH with delegated calls, refusal and live PTY recovery."""

import json
import os
import random
import select
import shutil
import signal
import socket
import subprocess as sp
import tempfile
from pathlib import Path

from live import BIN, Session, lab, until

SSH = Path(shutil.which("ssh")).resolve()
ENV = dict(os.environ, PATH=f"{BIN.parent}:{os.environ['PATH']}", LC_ALL="C")


def shell(name, alias, args):
    if name == "bash":
        setup = "alias ssh=zzh\n" if alias else ""
        return [
            "bash",
            "--noprofile",
            "--norc",
            "-O",
            "expand_aliases",
            "-c",
            setup + 'ssh "$@"',
            "probe",
            *args,
        ]
    if name == "nu":
        setup = "alias ssh = zzh; " if alias else ""
        return [
            "nu",
            "--no-config-file",
            "-c",
            setup + "ssh ...($env.PROBE_ARGS | from json)",
        ]
    return [BIN if alias else SSH, *args]


def compare(args, data=b"", code=0, name="direct"):
    args = list(map(str, args))
    env = dict(ENV, PROBE_ARGS=json.dumps(args))

    def run(alias):
        p = sp.run(
            shell(name, alias, args),
            env=env,
            input=data,
            capture_output=True,
            timeout=12,
            check=False,
        )
        return p.returncode, p.stdout, p.stderr

    plain = run(False)
    actual = run(True)
    assert plain[0] == code, (args, plain[0], plain[2][:256])
    assert actual == plain, (
        name,
        args,
        [(r, len(o), e[:256]) for r, o, e in [plain, actual]],
    )
    return plain[1:]


def identity(cfg):
    # Hold the SSH transport open. The launched PID must itself become the
    # system ssh, not a parent that might reinterpret status or signals.
    args = ["-F", str(cfg), "lab", "echo READY; exec cat"]
    with sp.Popen(
        [BIN, *args], stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, env=ENV
    ) as p:
        try:
            proc = Path(f"/proc/{p.pid}")
            until(lambda: (proc / "exe").resolve() == SSH)
            assert (proc / "cmdline").read_bytes().split(b"\0")[:-1] == list(
                map(os.fsencode, ["ssh", *args])
            )
            assert select.select([p.stdout], [], [], 5)[0]
            assert p.stdout.readline() == b"READY\n"
            p.send_signal(signal.SIGTERM)
            result = p.wait(5)
        finally:
            if p.poll() is None:
                p.kill()
    with sp.Popen(
        ["ssh", *args], stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, env=ENV
    ) as p:
        try:
            assert select.select([p.stdout], [], [], 5)[0]
            assert p.stdout.readline() == b"READY\n"
            p.send_signal(signal.SIGTERM)
            assert p.wait(5) == result
        finally:
            if p.poll() is None:
                p.kill()
    print("same PID → system ssh · exact argv · identical SIGTERM result", flush=True)


def channels(d):
    # Permit only the private loopback endpoint for this test.
    cfg = d / "cfg"
    ctl = d / "ctl"
    forward = d / "link"
    with socket.socket() as endpoint:
        endpoint.settimeout(4)
        endpoint.bind(("127.0.0.1", 0))
        endpoint.listen()
        dest = f"127.0.0.1:{endpoint.getsockname()[1]}"
        server = d / "server"
        server.write_text(
            server.read_text().replace(
                "DisableForwarding yes",
                f"AllowTcpForwarding local\nPermitOpen {dest}\nAllowStreamLocalForwarding no\nAllowAgentForwarding no\nX11Forwarding no",
            )
            + "Subsystem echo /usr/bin/cat\n"
        )
        blob = random.Random(42).randbytes(65536)
        assert compare(["-F", cfg, "-s", "lab", "echo"], blob)[0] == blob
        for binary, other in [(BIN, SSH), (SSH, BIN)]:
            flags = ["-F", cfg, "-S", ctl]
            with sp.Popen(
                [
                    binary,
                    *flags,
                    "-MN",
                    "-oExitOnForwardFailure=yes",
                    "-L",
                    f"{forward}:{dest}",
                    "lab",
                ],
                stdin=sp.DEVNULL,
                stderr=sp.PIPE,
            ) as master:
                try:
                    until(lambda: ctl.is_socket() and forward.is_socket())
                    # No fallback: a new connection would fail its ProxyCommand.
                    result = sp.run(
                        [other, *flags, "-oProxyCommand=false", "lab", "printf shared"],
                        capture_output=True,
                        timeout=5,
                        check=True,
                    )
                    assert result.stdout == b"shared"
                    with socket.socket(socket.AF_UNIX) as channel:
                        channel.settimeout(5)
                        channel.connect(str(forward))
                        with endpoint.accept()[0] as peer:
                            peer.settimeout(5)
                            channel.sendall(b"hello")
                            assert peer.recv(5, socket.MSG_WAITALL) == b"hello"
                            peer.sendall(b"bye")
                            assert channel.recv(3, socket.MSG_WAITALL) == b"bye"
                    sp.run(
                        [other, *flags, "-O", "exit", "lab"],
                        capture_output=True,
                        check=True,
                        timeout=5,
                    )
                    master.wait(5)
                finally:
                    if master.poll() is None:
                        master.kill()
                    forward.unlink(missing_ok=True)
    print(
        "binary subsystem · SSH ↔ zzh ControlMaster · duplex streamlocal forwarding · -O exit",
        flush=True,
    )


def exercise(d):
    cfg = d / "cfg"
    flags = ["-F", cfg]
    for name in ["direct", "bash", "nu"]:
        compare(["-V"], name=name)
        compare(["-Q", "cipher"], name=name)
        compare(
            ["-G", *flags, "-J", "jump", "-o", "SendEnv=LANG", "-p", "2233", "lab"],
            name=name,
        )
        out, err = compare(
            [*flags, "-T", "lab", "printf 'ok'; printf 'diagnostic' >&2; exit 37"],
            code=37,
            name=name,
        )
        assert (out, err) == (b"ok", b"diagnostic"), (name, out, err)
        blob = bytes(range(256)) * 1024
        assert compare([*flags, "lab", "cat"], blob, name=name)[0] == blob
        print(
            name,
            "version · algorithms · resolved config · status 37 · stderr · 256 KiB binary",
            flush=True,
        )
    for args in [
        [],
        ["--help"],
        ["-p", "broken", "lab"],
        ["-o", "DefinitelyUnknownOption=yes", "lab"],
    ]:
        compare(args, code=255)
    assert compare([*flags, "-tt", "lab", "test -t 0 && stty size; exit 9"], code=9)[
        0
    ].endswith(b"\r\n")
    assert compare([*flags, "-n", "lab", "wc -c"], b"not delivered")[0].strip() == b"0"
    assert compare([*flags, "-C", "-T", "lab", 'printf "\\000\\377"'])[0] == b"\0\xff"
    assert (
        compare([*flags, "--", "lab", "printf '%s'", "'a b $c; !' "])[0] == b"a b $c; !"
    )
    assert compare([*flags, "lab", "exit 255"], code=255) == (b"", b"")
    print(
        "invalid options · forced PTY · stdin null · compression · quoting · remote status 255",
        flush=True,
    )
    # Exercise policy on an actual terminal, not just the pipe fast path.
    for options in [
        ["-oRemoteCommand=echo configured"],
        ["-T", "-oRemoteCommand=echo configured"],
    ]:
        with Session(d, None, argv=[BIN, *flags, *options, "lab"]) as s:
            s.read(b"configured")
            s.finish()
    for option in ["ForwardAgent=yes", "EscapeChar=^]", f"ControlPath={d}/mux"]:
        argv = [BIN, *flags, "-tt", "-o", option, "lab", "echo delegated"]
        with Session(d, None, argv=argv) as app:
            app.read(b"delegated")
            app.finish()
        assert not (d / "home/.cache/zzh").exists(), option
    identity(cfg)
    channels(d)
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
    assert not (d / "home/.cache/zzh").exists(), "compatibility mode deployed a helper"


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
    run.write_text(original.replace("PATH=", "TMPDIR=/tmp PATH="))
    cmd = 'test "$TMPDIR" = /tmp && test "$SSH_TTY" = "$(tty)" && stty -a; kill -9 $$'
    with Session(d, cmd, stty=("erase", "^H", "iutf8", "-ixon")) as app:
        modes = app.read(b"-ixon")
        assert b"erase = ^H" in modes, modes
        assert b" iutf8" in app.read(b"iutf8"), modes
        app.finish(255)
    run.write_text(original)
    print(
        "forced command once · failed upload · SSH_TTY · TMPDIR · tty modes · signal exit",
        flush=True,
    )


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
    args = ["-F", str(d / "cfg"), "lab"]
    for name in ["nu", "bash"]:
        argv = shell(name, True, args)
        with Session(
            d, None, argv=argv, env=dict(ENV, PROBE_ARGS=json.dumps(args))
        ) as s:
            s.read(b"ALIAS-READY:")
            s.send(b'echo $$ >pid; printf "before:%d\\n" $$\r')
            pid = until(
                lambda d=d: (
                    (d / "home/pid").read_bytes().strip()
                    if (d / "home/pid").exists()
                    else None
                )
            )
            s.read(b"before:" + pid + b"\r\n")
            # Locate the SSH subprocess of the real zzh even if Nu retains a parent.
            parent = s.app.pid
            for _ in range(5):
                if Path(f"/proc/{parent}/exe").resolve() == BIN:
                    break
                parent = int(
                    Path(f"/proc/{parent}/task/{parent}/children")
                    .read_text()
                    .split()[0]
                )
            assert Path(f"/proc/{parent}/exe").resolve() == BIN
            transport = int(
                Path(f"/proc/{parent}/task/{parent}/children").read_text().split()[0]
            )
            assert Path(f"/proc/{transport}/exe").resolve() == SSH
            os.kill(transport, signal.SIGKILL)
            s.send(b'printf "after:%d\\n" $$\r')
            s.read(b"after:" + pid + b"\r\n")
            if name == "nu":
                s.send(b"~.")
                s.finish(255)
            else:
                s.send(b"exit\r")
                s.finish()
            (d / "home/pid").unlink()
            until(
                lambda d=d: (
                    not any(p.is_socket() for p in (d / "home/.cache/zzh").iterdir())
                )
            )
            print(
                f"{name} alias · ordinary login · SSH killed · same remote PID {pid.decode()} · clean exit",
                flush=True,
            )


def trace():
    # Observe the real alias expansion, not merely two equivalent results.
    with tempfile.TemporaryDirectory() as d:
        for name in ["bash", "nu"]:
            path = Path(d) / name
            sp.run(
                [
                    "strace",
                    "-qq",
                    "-f",
                    "-e",
                    "trace=execve",
                    "-o",
                    path,
                    *shell(name, True, ["-V"]),
                ],
                env=dict(ENV, PROBE_ARGS='["-V"]'),
                capture_output=True,
                timeout=8,
                check=True,
            )
            calls = [
                line.split()
                for line in path.read_text().splitlines()
                if "execve(" in line and line.endswith("= 0")
            ]
            assert any(f'"{BIN}"' in " ".join(c) for c in calls), calls
            assert f'"{SSH}"' in " ".join(calls[-1]), calls
            assert calls[-1][0] == calls[-2][0], calls
            print(f"{name} alias: zzh → {SSH} (same PID)", flush=True)


if __name__ == "__main__":
    trace()
    with lab() as directory:
        exercise(directory)
        policies(directory)
        interactive(directory)
