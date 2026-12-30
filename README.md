# zzh

An interactive SSH client that keeps a remote PTY alive when the connection drops.
Use your existing terminal and OpenSSH configuration.
No remote installation, privileged service, public listener or additional port.

## One SSH command line

`alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash selects the same executable.
Keep the original `ssh` on PATH; do not replace it or install a symlink named `ssh`.

| Invocation | Behavior |
|---|---|
| `ssh host` on a terminal | Reconnecting login when eligible |
| `ssh -t host vim` | Reconnecting PTY when eligible |
| `ssh host command`, stdin pipe, redirected stdout | Stock SSH with unchanged arguments |
| `ssh -G`, `-V`, `-Q`, `-T`, `-N`, `-s`, `-O`, forwarding or unknown switches | Stock SSH |

On POSIX, delegated operations use `execvp`, retaining the PID, streams and exit semantics.
No wrapper-specific option is reserved.
For interactive candidates zzh asks `ssh -G` about effective settings such as `RequestTTY`, `RemoteCommand`, forwarding and connection sharing, and defers to SSH for incompatible configurations.
That inspection can evaluate `Match exec` an extra time.
A preflight refusal, such as an unsafe cache directory, can require a second login; it falls back only before submitting the user command.
After submission zzh never starts a replacement shell to retry a lost connection.
Use `^ssh` in Nushell or `command ssh` in Bash to force stock behavior.

This is command-line compatibility, not indistinguishable session behavior.
The reconnecting path uses a helper-owned PTY, not the SSH server’s PTY.
For login shells it recognizes line-start `~.` to disconnect and `~~` to send a literal tilde, not the full OpenSSH escape menu.
Hosts with forced commands, unusual shell startup output or restricted environments may need plain SSH.

**Alpha:** keep the same client and terminal open.
The remote lease lasts 30 minutes from detected disconnect, not indefinitely.
There is no session picker, crash recovery or reattachment from another machine.

```text
zig build
zig-out/bin/zzh user@host
zig-out/bin/zzh -t -F my-config lab 'exec vim notes.txt'
```

The first eligible login uploads a compressed helper if it is missing from the account’s private `~/.cache/zzh` directory.
Subsequent connections reuse it, including reconnects to the same host and account.
The default client chooses a payload on the remote host before upload.
It sends only the selected image: a two-ISA Cosmopolitan executable (approximately 168 kB compressed) or a native FreeBSD amd64/arm64 executable (approximately 6.6 kB compressed).
FreeBSD needs its native PTY implementation; launching an APE there was not sufficient.
Use a native build below for other CPUs or to minimize deployment size.

## Requirements and failure modes

- Build machine tested: Linux x86-64, Zig 0.17.1 and gzip.
  The default build also needs sh, curl, unzip, GNU coreutils and find for a pinned, SHA-256 checked Cosmocc 5.1.0 download (444 MB, cached).
  A target-specific native owner skips that download.
- Client: OpenSSH `ssh` and an interactive terminal.
  Options such as `-4`, `-6`, `-C`, `-F`, `-i`, `-J`, `-l`, `-o` and `-p` can be used before the destination.
  As with ssh, command words are joined with spaces and interpreted by the remote shell.
  Pipes, binary streams and forwarding-only commands use the original client automatically.
- Remote: an account allowed to execute commands, `/bin/sh`, basic Unix utilities including `stat`, `head -c` and gzip, PTYs, Unix sockets and an executable local cache directory owned by the account (mode 0700).
  Hosts that kill all processes at logout can also kill zzh.
  Trust the account and its home directory as you would with SSH.
- Automatic resume uses batch authentication and strict host-key checking.
  Save the host key first and use a key or agent that does not require interaction.
  A fresh login may prompt; retries cannot.
  Switching backends behind a load balancer will not move the PTY.
- A disconnect can initially look like a frozen terminal.
  The client requests SSH keepalives every three seconds and retries with backoff.
  During retry authentication or backoff, press Ctrl-] alone to cancel when input buffer space is available.
  While connected the key belongs to the application.
  An offline cancellation cannot notify the owner: the lease still applies.
- Up to 64 KiB of client input and 4 MiB of remote output are journaled.
  Full journals apply backpressure rather than silently deleting output or repeating keystrokes.
  Large backlogs replay in order; there is no predictive echo, screen skipping or datagram transport.
  Reconnection cannot undo a remote side effect or guarantee command startup after an interrupted login.

## Target selection

`-Dtarget` selects the local client.
`-Dremote` selects a **single** remote CPU instead of the default automatic selection.
`-Dremote-os` selects its OS, Linux by default.
The remote needs no Zig compiler or installed zzh package.
Examples built on Linux:

```text
zig build -Dtarget=aarch64-linux-musl
zig build -Dremote=riscv64
zig build -Dremote=x86_64 -Dremote-os=freebsd
zig build -Dtarget=aarch64-macos -Dremote=aarch64 -Dremote-os=macos
zig build -Dtarget=x86_64-windows-gnu
```

| Platform | Client | Remote owner | Evidence |
|---|---|---|---|
| Linux x86-64 | yes | APE or static ELF | Native SSH, interactive apps, repeated disconnects, impaired TCP |
| Linux ARM64 | yes | APE or static ELF | QEMU user-mode client and owner; APE via ARM64 loader |
| Other Linux targets below | yes | static ELF | QEMU user-mode SSH and PTY recovery |
| FreeBSD | cross-linked | native | Default Linux client → FreeBSD 15.2 amd64 KVM guest: native helper selected, same PTY and PID after SSH kill, clean exit; ARM64 linked only |
| macOS, NetBSD, OpenBSD | cross-linked | cross-linked | x86-64 and ARM64 builds only |
| Windows | cross-linked | no native owner | x86-64 and ARM64 builds; not runtime certified |

Linux static builds tested with `qa/platforms.py`: `x86_64`, `x86`, `arm`, `armeb`, `aarch64`, `aarch64_be`, `riscv32`, `riscv64`, `powerpc`, `powerpc64`, `powerpc64le`, `mips`, `mipsel`, `mips64`, `mips64el`, `s390x`, `loongarch64`, `hexagon`.
QEMU tests run both zzh endpoints against a Linux host kernel, host shell and real host OpenSSH, not 18 physical machines or distribution installs.
The ARM64 APE test substitutes the loader, not the helper.
Do not infer native boot support for every OS from APE headers.
In particular the APE loader on Apple Silicon can require a local C compiler; prefer the native macOS owner.
On Windows delegation uses a child process rather than POSIX `exec`.
The experimental enhanced path uses Windows OpenSSH and a VT console, does not inspect effective config, and delegates explicit `-o` to SSH.
A Wine fixture checked initial protocol exchange, not ConPTY, native authentication or a complete interactive session.

## Verification

Run as an ordinary user on Linux with Python, OpenSSH client/server, executable temporary space and the dependencies for each gate.
The SSH fixtures use disposable keys, a pinned host key and a private home.

| Command | Gate |
|---|---|
| `zig build compat` | Real Bash and Nushell aliases, `strace` of delegation, stock SSH comparisons, forwarding, multiplexing and same-PID shell after a cut |
| `zig build live` | Codec bounds, installed client, cold/warm deployment, resize, exact bytes, interrupted SSH, nested sessions, exit and cleanup |
| `zig build live-arm` | Same production gate using QEMU ARM64 and the default fat helper |
| `zig build hangup` | 60 native Linux terminal closure and signal cases with a loopback TCP sshd |
| `zig build impaired` | 40 ms delay and 1% loss per direction via an isolated KVM netem router; requires socat, QEMU, TAP, namespaces and installed kernel modules |
| `zig build bench` | Byte-checked PTY comparisons with ssh and ssh -C; five-trial medians including setup |
| `python -B qa/platforms.py --cross` | Static Linux pairs plus mixed-endian trials and desktop cross-links; requires corresponding QEMU user binaries |
| `zig build test` | Production live gate plus the separate cross-ISA Ghostty experiment and clean loopback trials |

For a FreeBSD runtime check, run `qa/freebsd-guest.sh up` on Linux with KVM, QEMU, genisoimage, Python and pexpect.
It downloads the official FreeBSD amd64 image (≈636 MiB) and starts a private guest with loopback-only SSH forwarding.
Run `python -B qa/freebsd-drive.py zig-out/bin/zzh WORK_DIR` with the printed work directory.
The test requires a native FreeBSD ELF, a replacement SSH process, an unchanged shell PID, PTY and cache entry, and no remaining owner or socket.
Always run `qa/freebsd-guest.sh down` for cleanup.

Set `ZZH_CUTS` to change the number of forced disconnects in the live test.
See [design](DESIGN.md), [interactive workloads](qa/workloads/README.md) and [the Ghostty research fixture](PROOF.md).
