"""Recover on a real Windows console: zzh.exe → Windows OpenSSH → sshd in WSL."""

import ctypes as c
import faulthandler
import os
import re
import socket
import subprocess as sp
import sys
import tempfile
import threading
import time
from ctypes import wintypes as w
from pathlib import Path

K = c.WinDLL("kernel32", use_last_error=True)
SSH = Path(os.environ["SystemRoot"], "System32/OpenSSH")
PORT = 2222


class Startup(c.Structure):
    _fields_ = [
        ("cb", w.DWORD),
        *[(name, w.LPWSTR) for name in ("reserved", "desktop", "title")],
        *[
            (name, w.DWORD)
            for name in ("x", "y", "cx", "cy", "cols", "rows", "fill", "flags")
        ],
        ("show", w.WORD),
        ("cb2", w.WORD),
        ("reserved2", c.c_void_p),
        *[(name, w.HANDLE) for name in ("stdin", "stdout", "stderr")],
        ("attributes", c.c_void_p),
    ]


class Process(c.Structure):
    _fields_ = [
        ("process", w.HANDLE),
        ("thread", w.HANDLE),
        ("pid", w.DWORD),
        ("tid", w.DWORD),
    ]


def check(ok):
    if not ok:
        raise c.WinError(c.get_last_error())


class Console:
    """A pseudoconsole: what Windows Terminal gives every program it runs."""

    def __init__(self, command, cols=112, rows=36):
        pipes = [w.HANDLE() for _ in range(4)]
        check(K.CreatePipe(c.byref(pipes[0]), c.byref(pipes[1]), None, 0))
        check(K.CreatePipe(c.byref(pipes[2]), c.byref(pipes[3]), None, 0))
        self.input, self.output = pipes[1], pipes[2]
        self.console = c.c_void_p()
        size = w._COORD(cols, rows)
        result = K.CreatePseudoConsole(
            size, pipes[0], pipes[3], 0, c.byref(self.console)
        )
        assert result == 0, hex(result & 0xFFFFFFFF)
        need = c.c_size_t()
        K.InitializeProcThreadAttributeList(None, 1, 0, c.byref(need))
        self.attributes = c.create_string_buffer(need.value)
        check(K.InitializeProcThreadAttributeList(self.attributes, 1, 0, c.byref(need)))
        check(
            K.UpdateProcThreadAttribute(
                self.attributes,
                0,
                c.c_size_t(0x20016),
                self.console,
                c.c_size_t(c.sizeof(c.c_void_p)),
                None,
                None,
            )
        )
        # STARTF_USESTDHANDLES with none: else the child gets our redirected ones.
        startup = Startup(
            cb=c.sizeof(Startup), flags=0x100, attributes=c.addressof(self.attributes)
        )
        self.child = Process()
        line = c.create_unicode_buffer(command)
        check(
            K.CreateProcessW(
                None,
                line,
                None,
                None,
                False,
                0x80000,
                None,
                None,
                c.byref(startup),
                c.byref(self.child),
            )
        )
        for handle in (pipes[0], pipes[3]):
            K.CloseHandle(handle)
        self.seen = b""
        threading.Thread(target=self.collect, daemon=True).start()

    def collect(self):
        buffer = c.create_string_buffer(65536)
        got = w.DWORD()
        while (
            K.ReadFile(self.output, buffer, len(buffer), c.byref(got), None)
            and got.value
        ):
            self.seen += buffer.raw[: got.value]

    def text(self):
        # The console redraws lines as it likes. Compare words, not positions.
        return re.sub(
            rb"\x1b(\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(\x07|\x1b\\))", b"", self.seen
        ).decode(errors="replace")

    def send(self, data):
        done = w.DWORD()
        check(K.WriteFile(self.input, data, len(data), c.byref(done), None))

    def read(self, pattern, seconds=20):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if match := re.search(pattern, self.text()):
                return match
            time.sleep(0.05)
        raise TimeoutError((pattern, self.text()[-600:]))

    def resize(self, cols, rows):
        assert K.ResizePseudoConsole(self.console, w._COORD(cols, rows)) == 0

    def transport(self):
        found = sp.run(
            [
                "powershell",
                "-NoProfile",
                "-Command",
                f"(Get-CimInstance Win32_Process -Filter \"ParentProcessId={self.child.pid} and Name='ssh.exe'\").ProcessId",
            ],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.split()
        return int(found[0]) if found else None

    def kill(self):
        check(K.TerminateProcess(self.child.process, 1))

    def finish(self, code, seconds=15):
        assert K.WaitForSingleObject(self.child.process, seconds * 1000) == 0, (
            self.text()[-600:]
        )
        status = w.DWORD()
        check(K.GetExitCodeProcess(self.child.process, c.byref(status)))
        assert status.value == code, (status.value, self.text()[-600:])


def linux(script, **kwargs):
    return sp.run(
        ["wsl", "-u", "root", "--", "sh", "-ec", script],
        check=True,
        text=True,
        **kwargs,
    )


def main():
    client = os.environ["ZZH_BIN"]
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        sp.run(
            [SSH / "ssh-keygen.exe", "-q", "-t", "ed25519", "-N", "", "-f", d / "id"],
            check=True,
        )
        linux(
            f"mkdir -p /run/sshd ~/.ssh; chmod 700 ~ ~/.ssh; ssh-keygen -A; echo '{(d / 'id.pub').read_text().strip()}' >~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys",
            stdin=sp.DEVNULL,
        )
        print("linux ready", flush=True)
        server = sp.Popen(
            [
                "wsl",
                "-u",
                "root",
                "--",
                "/usr/sbin/sshd",
                "-D",
                "-p",
                str(PORT),
                "-o",
                "PidFile=none",
                "-o",
                "PermitRootLogin=yes",
            ],
            stdin=sp.DEVNULL,
        )
        known = d / "known"
        address = linux("hostname -I", stdin=sp.DEVNULL, stdout=sp.PIPE).stdout.split()[
            0
        ]
        key = linux(
            "cat /etc/ssh/ssh_host_ed25519_key.pub", stdin=sp.DEVNULL, stdout=sp.PIPE
        ).stdout.split()
        known.write_text(f"[{address}]:{PORT} {key[0]} {key[1]}\n", newline="\n")
        for _ in range(60):
            try:
                with socket.create_connection((address, PORT), 2) as link:
                    if link.recv(4) == b"SSH-":
                        break
            except OSError:
                time.sleep(0.5)
        else:
            raise TimeoutError("sshd in WSL does not answer")
        (d / "cfg").write_text(
            f"Host lab\n HostName {address}\n Port {PORT}\n User root\n IdentityFile {(d / 'id').as_posix()}\n UserKnownHostsFile {known.as_posix()}\n IdentitiesOnly yes\n"
        )
        for path in ("ssh", "datagrams"):
            os.environ["ZZH_UDP"] = "no" if path == "ssh" else ""
            app = Console(f'"{client}" -F "{d / "cfg"}" lab')
            app.send(b"PS1=; echo shell=$$=; stty size\r")
            shell = app.read(r"shell=(\d+)=\s+36 112")[1]
            time.sleep(1)  # for datagrams to prove themselves
            for how in ("killed", "silent"):
                old = app.transport()
                assert old, "no ssh.exe below zzh.exe"
                if how == "killed":
                    sp.run(
                        ["taskkill", "/F", "/PID", str(old)],
                        check=True,
                        stdout=sp.DEVNULL,
                    )
                else:
                    process = K.OpenProcess(0x1F0FFF, False, old)
                    assert c.WinDLL("ntdll").NtSuspendProcess(w.HANDLE(process)) == 0
                start = time.monotonic()
                app.send(f"echo {how}=$$=\r".encode())
                app.read(rf"{how}={shell}=", 30)
                took = time.monotonic() - start
                print(
                    f"{path}, {how}: same shell {shell} after {took:.2f} s", flush=True
                )
                if path == "datagrams":
                    assert took < 0.5, "ssh was missed"
                    break  # it does not log in again, so there is no second ssh
            if path == "ssh":
                app.send(b"exit\r")
                app.finish(0)
        app.resize(120, 40)
        app.send(b"sleep 1; stty size\r")
        app.read(r"40 120")
        app.send(
            "echo grüße-🦊 | od -An -tx1; stty -icanon -echo; echo now; head -c 1 | od -An -tx1; stty sane\r".encode()
        )
        app.read("67 72 c3 bc c3 9f 65 2d f0 9f a6 8a 0a")
        app.read(r"now\s")
        app.send(b"\0")
        app.read(r"\s00\s")
        app.send(b"seq 1 30000; echo all=$$=\r")
        app.read(rf"29999\s+30000\s+all={shell}=", 30)
        print("resize · Unicode and Ctrl-Space typed · 30,000 lines", flush=True)
        app.kill()
        time.sleep(25)  # the server counts a silent client as gone after 20 s
        again = Console(f'"{client}" -F "{d / "cfg"}" -o ServerAliveInterval=5 lab')
        again.read(r"Return to it\? \[Y/n\]", 40)
        again.send(b"\r")
        time.sleep(1)
        again.send(b"echo returned=$$=\r")
        again.read(f"returned={shell}=")
        again.send(b"exit 7\r")
        again.finish(7)
        print("returned to the shell of a killed client · exit status 7", flush=True)
        with (d / "cfg").open("a") as f:
            f.write(" ForwardAgent yes\n")
        plain = Console(f'"{client}" -F "{d / "cfg"}" lab')
        plain.read("plain ssh, because of forwardagent yes. No reconnect.")
        plain.send(b"exit 5\r")
        plain.finish(5)
        print("agent forwarding goes to plain ssh, and zzh says so", flush=True)
        text = (d / "cfg").read_text()
        (d / "cfg").write_text(text.replace(" ForwardAgent yes\n", ""))
        # Datagrams off, ssh frozen for good: the notice, and Ctrl-] in kitty form.
        os.environ["ZZH_UDP"] = "no"
        app = Console(f'"{client}" -F "{d / "cfg"}" lab')
        app.send(b"PS1=; echo on''line\r")
        app.read("online")
        linux(
            f"iptables -A INPUT -p tcp --dport {PORT} -j DROP; iptables -A OUTPUT -p tcp --sport {PORT} -j DROP",
            stdin=sp.DEVNULL,
        )
        app.send(b"echo of''fline\r")
        app.read(r"no connection for \d+ s", 20)
        print(
            "notice shown:",
            re.search(r"zzh: no conn[^\r\n]{0,60}", app.text())[0],
            flush=True,
        )
        linux("iptables -F", stdin=sp.DEVNULL)
        app.read(r"offline\s", 40)
        print("back after the notice", flush=True)
        app.send(b"exit\r")
        app.finish(0)
        server.kill()


if __name__ == "__main__":
    faulthandler.dump_traceback_later(360, exit=True)
    sys.stdout.reconfigure(encoding="utf-8")
    main()
