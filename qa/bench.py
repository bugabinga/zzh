"""Compare PTY streams over private SSH; include setup, verify every output byte."""

import random
import re
import select
import statistics

from live import BIN, Session, lab, now


def trial(d, tool, payload):
    start = now()
    argv = [*tool, "-tt", "-F", d / "cfg", "lab", "stty raw -echo; exec cat stream"]
    with Session(d, None, argv=argv) as app:
        view = memoryview(payload)
        while view:
            n = min(len(view), 65536)
            assert app.read(length=n) == view[:n]
            view = view[n:]
        app.finish()
        elapsed = now() - start
        assert not app.pending and not select.select([app.fd], [], [], 0)[0]
        err = app.app.stderr.read()
        stats = re.search(rb"Transferred: sent (\d+), received (\d+)", err)
        assert stats, err[-512:]
    if tool[0] == BIN:
        assert any((d / "home/.cache/zzh").glob("h-*"))
    return round(elapsed * 1000, 1), int(stats[1]), int(stats[2])


def main():
    with lab() as d:
        with (d / "cfg").open("a") as f:
            f.write(" LogLevel VERBOSE\n")
        target = d / "home/stream"
        target.touch()
        print("elapsed ms, sent B, received B (OpenSSH counters)")
        print("cold zzh", trial(d, [BIN], b""))
        frame = b"\x1b[H" + (b"status: " + b"0123456789" * 7 + b"\r\n") * 24
        for name, data in [
            ("warm", b""),
            ("redraw", b"".join(frame + f"{i:05d}".encode() for i in range(1024))),
            ("noise", random.Random(42).randbytes(8 << 20)),
        ]:
            target.write_bytes(data)
            for title, tool in [
                ("ssh", ["ssh"]),
                ("ssh -C", ["ssh", "-C"]),
                ("zzh", [BIN]),
                ("zzh -C", [BIN, "-C"]),
            ]:
                runs = [trial(d, tool, data) for _ in range(5)]
                print(
                    name,
                    len(data),
                    title,
                    *map(statistics.median, zip(*runs, strict=True)),
                    flush=True,
                )


if __name__ == "__main__":
    main()
