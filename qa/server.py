"""What a user does on a real server: log in, lose ssh, print much, crash, return.

Every simulated test passed while output crawled after a reconnect in 0.0.7. So
run this before each release. The server must let ssh in without a prompt.
"""

import subprocess as sp
import sys
import time

from live import BIN, Session

FILES = "cd ~/.cache/zzh 2>/dev/null || exit 0; "
SESSIONS = FILES + "ls | grep -cE '^[0-9a-f]{32}$' || :"


def main(host):
    def on(command):
        argv = ["ssh", "-oBatchMode=yes", host, command]
        return sp.check_output(argv, text=True, stdin=sp.DEVNULL).strip()

    def login(program=BIN):
        return Session(None, None, argv=[program, host])

    def says(app, command, answer, timeout=20):
        """Seconds until the answer. The echo of the command must not match it."""
        start = time.monotonic()
        app.pending = b""
        app.send(command + b"\r")
        app.read(answer, timeout=timeout)
        return time.monotonic() - start

    def text(app, limit, what):
        took = says(app, b"seq 370000; echo do''ne", b"done", 40)
        print(f"2.5 MB {what}: {took:.2f} s", flush=True)
        assert took < limit, f"more than {limit:.1f} s"

    def leave(app, code):
        app.send(b"exit %d\r" % code)
        app.finish(code)

    assert on(SESSIONS) in ("", "0"), "somebody has a zzh session there: not touched"
    on(FILES + "rm -f h-* c-*")
    with login("ssh") as app:
        says(app, b"echo re''ady", b"ready")
        ssh = says(app, b"seq 370000; echo do''ne", b"done", 60)
        print(f"2.5 MB with ssh: {ssh:.2f} s", flush=True)
        leave(app, 0)
    limit = 3 * ssh + 2  # a real line varies
    # Cut while the upload runs, then with everything in place.
    for wait, what in ((0, "during the first upload"), (5, "later")):
        start = time.monotonic()
        with login() as app:
            says(app, b"kept=yes; echo re''ady", b"ready")
            print(f"login: {time.monotonic() - start:.2f} s", flush=True)
            time.sleep(wait)
            if wait:
                text(app, limit, "after login")
            app.cut()
            took = says(app, b'echo "<$kept>"', b"<yes>")
            print(f"ssh killed {what}: same shell after {took:.2f} s", flush=True)
            text(app, limit, "after the cut")
            time.sleep(8)
            text(app, limit, "8 s later")
            leave(app, 7)
    assert "c-" in on(FILES + "ls"), "the companion never arrived"
    with login() as app:
        says(app, b"kept=crash; echo re''ady", b"ready")
        time.sleep(3)
        app.app.kill()
        app.app.wait()
    start = time.monotonic()
    with login() as app:
        app.read(b"[Y/n]", timeout=15)
        print(f"crash: asked after {time.monotonic() - start:.2f} s", flush=True)
        app.send(b"\r")
        time.sleep(1)
        says(app, b'echo "<$kept>"', b"<crash>")
        text(app, limit, "in the shell that came back")
        leave(app, 3)
    time.sleep(1)
    assert on(SESSIONS) == "0", "a session was left behind"
    print("nothing left behind", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: zig build server -- HOST")
    main(sys.argv[1])
