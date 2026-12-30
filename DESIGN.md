# How zzh keeps a shell alive

```text
terminal ↔ zzh ↔ ssh -T ↔ owner ↔ PTY ↔ shell
                  ↑ replace only this connection
```

[Routing](src/route.h) recognizes interactive requests without changing the original arguments.
[OpenSSH](src/ssh.c) handles everything else.
The [POSIX client](src/client.c) checks effective configuration before opting in.
On resume, both clients put batch authentication and strict host-key checking before user options so those settings take precedence.
The [Windows client](src/win32.c) requires a VT console and system OpenSSH, delegates explicit `-o` and does not inspect effective settings.
Use stock SSH there for configured forwarding or remote commands.

## Start once, attach many times

1. The [bootstrap](src/bootstrap.h) picks a helper by OS and CPU and requests its compressed image only on a cache miss.
   The script contains a random session ID, not the user command.
   Only an explicit refusal before submission permits a stock SSH retry.
2. The [owner](src/owner.c) receives the terminal settings and command through SSH and keeps the PTY master open.
   Fork a non-leader → `forkpty` → detach the owner with `setsid`.
   Reversing the order can give the owner the controlling terminal instead of the shell under [Cosmopolitan](https://github.com/jart/cosmopolitan/blob/5.1.0/libc/calls/openpty.c).
3. A replacement SSH connection passes its descriptors to the owner via `SCM_RIGHTS` on a private Unix socket.
   No relay or public listener is needed.
   Resume never starts a replacement shell.

## Replay rules

[The wire engine](src/wire.zig) runs in both processes.
Each direction has a bounded journal with 64-bit byte offsets.
Each record carries a kind, payload length and cumulative receipt for the opposite direction.
Bootstrap integers are little-endian; framed integers are big-endian.

- Advance delivery by successful **sink writes**, not network reads.
  A PTY accepting keys does not prove a program acted on them.
- Validate the entire record before retiring bytes.
  Reject receipts below the previous receipt or beyond the last fully transmitted record.
- On reconnect, discard partial records, exchange delivered offsets and replay the missing suffix.
  A lost receipt must not repeat a keystroke.
- After PTY closure, discard undeliverable type-ahead so the exit handshake can finish.
  The client reports the exit status only after writing the final receipt.

[Compression](src/block.zig) uses independent output blocks only when smaller than raw bytes.
No dictionary crosses a disconnect; encrypted lengths can still reveal repetition.
The local terminal retains scrollback, graphics and partial escape sequences, so zzh needs neither a screen replica nor a redraw.
The retired Ghostty experiment is in Git at `c0b7088`.

## Verification

Treat OpenSSH as the transport, not the subject of the tests.
Run `zig build --help` for the available steps.
Use Linux, Python 3.11+ with assertions enabled and executable temporary space.

**No SSH required.**
`zig build fast` checks routing, compression, frame snapshots, rejection rules and journal wrap at 4 GiB.
[Replay tests](qa/protocol.py) interrupt data and exit records at every byte boundary and compare both sinks with the original input streams.

- `zig build fuzz` expands the run to 16 schedules and 16,384 compressed record cases.
  Set `ZZH_SEED` to replay a schedule (decimal or hex, default `0x7a7a68`).
- `zig build fast --fuzz=100000` runs Zig’s coverage-guided codec search instead of relying on fixed cases alone.
  Its results depend on the local corpus.
- `zig build mutate` checks [deliberate faults](qa/mutate.py) against a passing baseline.
  Only assertion failures count as detections, never crashes, timeouts or build errors.

**Real SSH.**
Run as an ordinary user with `ssh`, `sshd` and `ssh-keygen` on `PATH`.
The fixtures supply disposable keys and private homes.

- `zig build test` adds `live` (PTY recovery, resize, exact bytes and nested sessions) and `compat` (aliases, delegation and deployment refusal).
  `compat` checks the PID, arguments and streams handed to a stand-in `ssh`, then uses real OpenSSH for configuration, fallback and alias recovery.
  It needs Bash and Nushell.
  Set `ZZH_CUTS` for more disconnects; process timing and packet loss are not deterministic.
- `zig build coverage` measures native Linux C with Clang, llvm-profdata and llvm-cov, not Zig, Windows or the portable build.
- `zig build hangup` exercises terminal loss over TCP; `zig build bench` reports byte-checked five-trial medians.

## Platform evidence

- Linux x86-64: native client and owner.
  `zig build impaired` adds 40 ms delay and 1% loss per direction via an isolated KVM router.
  It needs Python 3.12+, QEMU, TAP, namespaces, iproute2, socat, cpio and an installed kernel with netem modules.
- Other Linux CPUs: `python -B qa/platforms.py --cross` exercises [static pairs](qa/platforms.py) and mixed endianness using QEMU user binaries, the host kernel, shell and OpenSSH.
  `zig build live-arm` runs the portable payload through `qemu-aarch64` and the ARM64 APE loader.
- FreeBSD: `zig build freebsd` checks the same shell PID and PTY after an SSH kill in a FreeBSD 15.2 amd64 guest.
  It needs KVM, QEMU, genisoimage, xz, loopback port 2222 and ≈3 GiB free in `/tmp` (636 MiB download).
  The portable helper could start there but could not allocate a PTY, so the default bundle includes native FreeBSD helpers.
- Cross-linked only: FreeBSD ARM64 owner, both FreeBSD clients, macOS, NetBSD, OpenBSD and the Windows client (x86-64 and ARM64).
  Windows has no owner; Apple Silicon’s portable loader may need a compiler.

For hands-on checks on x86-64 Arch, run `qa/workloads.sh setup` on the test host, then run that script through `zzh -t` with `vim`, `htop` or `doom`.
Finish with `qa/workloads.sh clean`.
Vim and htop use the local pacman database and readable keyring; Doom and Freedoom use pinned hashes.
