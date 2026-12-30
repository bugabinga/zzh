# Ghostty integration experiment

Can one file own a remote PTY, outlive SSH, and resume the same terminal on another CPU architecture?

```nu
cd /home/me/Workspace/zzh; zig build proof
```

This is a falsifiable integration probe, **not an interactive shell**.
No Make, system Ghostty, system APE loader, system sshd service, root or external login required.
Build host: x86-64 Linux, Zig 0.17.1, sh, GNU coreutils/find, curl, unzip.
First build downloads the pinned Ghostty source and a SHA-256 verified 444 MB Cosmopolitan toolchain, expanding the latter to ≈1.4 GB in Zig's cache.
`zig build proof` installs `zig-out/bin/zzh.com`.
The executable includes both architectures; don't double-click it or assume `execve` understands APE.

## Proof before benchmarks

`zig build proof` requires Python ≥3.11, QEMU user `qemu-aarch64`, OpenSSH client/server, util-linux, iproute2, unprivileged user + network namespaces and executable temporary storage.
Runs as an ordinary user against a private loopback sshd, not any configured host.

1. Upload one unmodified APE via `ssh -CT` into an empty private directory.
2. Launch it without an SSH PTY, create a controlling PTY, start `/bin/sh` and feed two digits through it.
3. Read the shell PID, **SIGKILL the local SSH client** and wait for server-side EOF.
4. Only then let the shell overwrite a line 2,048 times (130 KiB).
   The test waits for a local barrier written after the helper's VT consumed the `offline` line, before opening another connection.
5. Reattach through a private Unix socket, feed another input and verify the same shell PID.
   The fixture exits on the alternate screen halfway through UTF-8 `🦊`.
6. Ship Ghostty's binary checkpoint over SSH to the other ISA, feed the remaining two bytes, assert `alt:🦊`, then leave the alternate screen.
   Assert the **exact** primary screen: original PID line, offline marker and second input with matching PID.
7. Reverse architectures, reusing the same uploaded file.
   Then stress queue overflow, 64 mid-CSI restores, oversized OSC deferral and 800 lines of truecolor output.

Native x86-64 uses `/bin/sh /absolute/path/zzh.com`.
ARM64 uses QEMU user mode with the toolchain's ARM64 APE loader and the **same fat file**, not its ELF sidecar.
The guest helper forks and operates the PTY; `/bin/sh` is the Linux host's shell.
This tests neither ARM hardware nor native ARM loader bootstrap.
The 15 s owner timeout and two shell barriers bound this experiment.
The owner blocks waiting for the second attachment once the scripted offline burst has drained.
It sends the final snapshot after the shell exits, not a stream of interactive frames.

## Fault lab

```nu
zig build test
zig build lab
```

`test` also runs the interactive client gate.
Both run `proof` first, then eight trials using the APE as the terminal engine.
`test` uses clean loopback; `lab` requires `sch_netem` in the **running** kernel.
The latter checks queued packets actually disappear on outage before benchmarking.
It never silently substitutes a clean link.
The transport trials also need `socat` to bridge the private SSH channel to the Python fixture.
The trial driver, not a deployed daemon, owns the timing, simulated application, test PTY and credit window.
`link.py` uses disposable keys, a pinned host key and fixed commands; accepted sockets belong to the isolated namespace even though unprivileged `sshd -i` runs outside it.
Networking isolation ≠ filesystem sandbox.

`lab.py`: 80×24, 240 synchronized updates at 120 Hz, one input at 750 ms.
Full redraws repeat a 700-byte body; sparse updates change only the header after frame one.
WAN profile: shared 512 kbit/s queue, 45 ± 12 ms each traversal, 2% random loss, complete outage from 450 to 1,150 ms.
The final frame waits for the key if necessary.

| Row | What crosses the link |
|---|---|
| `ssh` / `ssh -C` | Original PTY bytes, without / with OpenSSH compression. |
| `zzh/ssh` | Ordered bytes or lossless prefix/suffix patches; overflow → binary checkpoint. Eight credits, four returned per ACK. |
| `UDP/plain` | Independent sequenced VT projections ≤1,200 bytes at 30 Hz; one deduplicated test key. No encryption or congestion control. Not QUIC. |

`lo bytes` and `pkts` count loopback transmissions in both directions after setup until the final view, excluding qdisc drops and teardown.
`views` counts accepted updates, not GPU frames.
`end s` is time to final view; `key ms` includes the remaining blackout.
`live ms` is restoration → first view produced after restoration, not necessarily caught up.
Repeat trials before drawing conclusions; random loss, payload redundancy, ACKs and unequal view rates matter.

See [architecture and evidence](DESIGN.md) for what broke, what changed and what the proof cannot establish.
