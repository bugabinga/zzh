# How zzh keeps a shell alive

```text
terminal ↔ zzh ↔ ssh -T ↔ owner ↔ PTY ↔ shell
                  ↑ replace only this connection
```

[Routing](src/route.zig) recognizes interactive requests without changing the original arguments.
[OpenSSH](src/ssh.c) handles everything else.
The [POSIX adapter](src/client.c) runs `ssh -G` so Zig can check effective settings before opting in.
On resume, both clients put batch authentication and strict host-key checking before user options so those settings take precedence.
The [Windows adapter](src/win32.c) requires a VT console and system OpenSSH, delegates explicit `-o` and does not inspect effective settings.
Use stock SSH there for configured forwarding or remote commands.

## Language boundary

The [Zig client](src/client.zig) owns the handshake, command submission, reconnect deadline, backoff and shutdown order on both platforms.
The [wire engine](src/wire.zig) owns startup encoding, framing, replay and receipt timing.
Only the adapters touch native handles, terminal modes and OS readiness APIs.
POSIX polls descriptors; Windows must keep buffers alive until overlapped I/O completes or is cancelled.

Every client carries the same set of native helpers, built from one source tree.
Linux helpers link musl statically; macOS and BSD helpers use system libraries.
FreeBSD 14 and 15 have different libutil versions, so the owner resolves `forkpty` at runtime.
Separate gzip streams let the client send one image directly without extracting an archive.
The build rejects a combined compressed payload of 2 MB or more.
In a Zig 0.17.1 build the 26 helpers totalled 624,093 bytes compressed.
The first upload to Linux x86-64 was 25,246 bytes before SSH overhead.

## Start once, attach many times

1. The [bootstrap](src/bundle.zig) requests the matching compressed helper if the cached copy is missing or fails a startup probe.
   Linux checks the ELF class, byte order and machine of `/bin/sh`; other systems use `uname`.
   The script contains a random session ID, not the user command.
   Only an explicit refusal before submission permits a stock SSH retry.
2. The [owner](src/owner.c) receives the terminal settings and command through SSH and keeps the PTY master open.
   Fork a non-leader → `forkpty` → detach the owner with `setsid`.
   Reversing the order can give the owner the controlling terminal instead of the shell.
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
- `zig build coverage` uses Clang, llvm-profdata and llvm-cov to measure the POSIX client adapter on Linux.
  It links the production Zig object and runs the real helper, but neither Zig nor the helper is instrumented.
- `zig build hangup` exercises terminal loss over TCP; `zig build bench` reports byte-checked five-trial medians.

## Platform evidence

The client target does not determine the remote target.
The [platform matrix](qa/platforms.py) checks that each linked client contains the same 26 distinct helpers by SHA-256.

- Linux x86-64: native client and real SSH to the x86-64 helper.
  `zig build impaired` adds 40 ms delay and 1% loss per direction via an isolated KVM router.
  It needs Python 3.12+, QEMU, TAP, namespaces, iproute2, socat, cpio and an installed kernel with netem modules.
- `python -B qa/platforms.py --cross` exercises 18 Linux client targets, including 17 under QEMU user emulation, with matching Linux helpers using the host kernel, shell and OpenSSH.
  `zig build live-arm` runs the ARM64 helper via `qemu-aarch64` with the native client.
- `zig build freebsd` checks the uploaded FreeBSD helper against the build artifact and verifies the same shell PID and PTY after an SSH kill in a FreeBSD 15.2 amd64 guest.
  It needs KVM, QEMU, genisoimage, xz, loopback port 2222 and ≈3 GiB free in `/tmp` (636 MiB download).
- Cross-linked clients only: macOS, FreeBSD, NetBSD, OpenBSD and Windows on x86-64 and ARM64.
  A successful client link says nothing about a remote PTY on that OS.

Other remote CPUs get plain SSH, not recovery.
The helper needs Unix PTYs and descriptor passing, so Windows is not a supported remote.
The macOS, NetBSD, OpenBSD and FreeBSD ARM64 helpers are cross-linked only.
A matching CPU does not guarantee a compatible OS version, loader or instruction set.

For hands-on checks on x86-64 Arch, run `qa/workloads.sh setup` on the test host, then run that script through `zzh -t` with `vim`, `htop` or `doom`.
Finish with `qa/workloads.sh clean`.
Vim and htop use the local pacman database and readable keyring; Doom and Freedoom use pinned hashes.

## Keep typing `ssh`

Put `zig-out/bin` on `PATH` alongside the original OpenSSH client.
Use a shell alias, never a replacement executable named `ssh`.

| Shell | Alias | Bypass |
|---|---|---|
| Nushell | `alias ssh = zzh` | `^ssh host` |
| Bash | `alias ssh=zzh` | `command ssh host` |

`ssh host` and `ssh -t host vim notes.txt` request reconnecting sessions on a terminal.
Ordinary remote commands, pipes, redirected output, forwarding switches and unknown options go straight to OpenSSH.
On POSIX, zzh asks `ssh -G` about interactive candidates and defers to OpenSSH for settings such as agent forwarding, connection sharing or `RemoteCommand`.
This can evaluate `Match exec` twice.

Use the bypass for restricted accounts.
A forced command may reject zzh’s startup script or wait up to two minutes without showing a menu.
The helper supplies the PTY instead of sshd, so login messages, terminal modes, accounting and escapes can differ.

## When the link drops

- **Wait:** SSH keepalives detect the loss.
  Retries stay silent to avoid interrupting terminal escape sequences.
  The client and helper each wait about 30 minutes from detecting the disconnect.
- **Type:** zzh queues up to 64 KiB of input and 4 MiB of output.
  A full queue pauses its producer until space returns.
- **Quit:** press Enter then `~.` while input space remains.
  Type `~~` at line start for a literal tilde, or use `-e none` to disable escapes.
  During retry, Ctrl-] alone also cancels.
  An offline quit cannot notify the helper; its timeout still applies.

Resume requires the same host and account, a known host key and noninteractive authentication.
Password or touch prompts can prevent recovery even after a successful login.
The server must let the helper survive logout.

The remote needs `sh`, `od` (Linux), `gzip`, `head -c`, `stat`, PTYs, Unix sockets and an executable, account-owned `~/.cache/zzh` (0700).
A refused deployment can cost a second login, every time on a `noexec` cache.
zzh never resubmits your command after sending it.

## Build and test

On Linux x86-64 use Zig 0.17.1 and gzip.
Tests use Python 3.11+ and executable temporary space.
No helper download or remote compiler is needed.
The v0.0.0 prerelease predates this packaging change.

| Goal | Command |
|---|---|
| Edit and check locally, no SSH or downloads | `zig build fast` |
| Test the default client | `zig build test` |
| Cross-compile the local client | `zig build -Dtarget=aarch64-linux-musl` |

Builds share `zig-out/bin`; use `-p` for a separate prefix or rerun `zig build` to restore the default client.
