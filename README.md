# zzh

Lose the connection, not the shell.

```text
zig build
zig-out/bin/zzh user@host
```

OpenSSH logs you in.
zzh uploads a small PTY owner on the first visit and reconnects to that same process after a cut.
No root, daemon install, new port or terminal emulator.

**Alpha.** Keep this client and terminal open.
Closing the terminal is not detach.
A new invocation starts a new session.

## Keep typing `ssh`

Put `zig-out/bin` on `PATH` and use `alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash.
Keep the real `ssh` on `PATH` too.
Never rename or symlink zzh to `ssh`.

| On a terminal | Who handles it? |
|---|---|
| `ssh host` | zzh login if eligible |
| `ssh -t host vim notes.txt` | zzh PTY if eligible |
| `ssh host uptime`, pipes, redirected output | OpenSSH |
| `ssh -T`, `-N`, `-s`, `-O`, `-G`, forwarding flags, unknown options | OpenSSH |
| `^ssh host` in Nu or `command ssh host` in Bash | Explicit bypass |

On POSIX, zzh checks interactive candidates with `ssh -G` and delegates incompatible settings such as `RemoteCommand`, agent forwarding or multiplexing.
That check can run `Match exec` twice.
Delegation passes the original arguments to OpenSSH.
Reconnection uses `ssh -T` and a helper-owned PTY instead of sshd’s PTY.
Expect differences in login messages, terminal modes, session accounting and escapes.
Forced-command accounts may reject the bootstrap instead of greeting you, or wait up to two minutes without showing a menu.
Use the bypass there: retrying an unknown forced command could run it twice.

## What survives a cut?

- Same shell, running programs and terminal state.
  The client queues 64 KiB of input and the owner queues 4 MiB of output.
  Full queues apply backpressure, not frame skipping.
- SSH keepalives detect a dead link.
  Retries are silent on the terminal so they cannot corrupt a partial escape sequence.
  Both sides give up after about 30 minutes offline.
- Press Enter then `~.` to quit, or type `~~` at line start for a literal tilde.
  POSIX `-e none` disables those escapes.
  During retry, Ctrl-] alone also cancels while input space remains.
  An offline quit cannot notify the owner; its lease still applies.

Resume needs a known host key and noninteractive authentication, typically an agent.
A password, touch prompt or changed backend can make a successful login impossible to resume.
The server must allow background processes to survive disconnects.

The remote needs a Unix shell, `sh`, `gzip`, `head -c`, `stat`, PTYs, Unix sockets and an executable, account-owned `~/.cache/zzh` (0700).
A cache refusal may cause a second login **before** command submission.
On a `noexec` cache this costs an upload and a second login on every visit.
Once submitted, commands are never resubmitted to recover a connection.

## Build

Tested on Linux x86-64 with Zig 0.17.1 and gzip.
`zig build` also uses sh, curl, unzip, flock, GNU coreutils and find to fetch and verify Cosmocc 5.1.0 once (444 MB).
Only the matching helper crosses SSH: ≈168 kB for the x86-64 + ARM64 Cosmopolitan executable or ≈7 kB for native FreeBSD.

```text
zig build test -Dremote=x86_64
zig build -Dtarget=aarch64-linux-musl
zig build -Dremote=x86_64 -Dremote-os=freebsd
```

`-Dtarget` selects the local client.
`-Dremote` embeds **one** native CPU instead of automatic selection, skipping Cosmocc entirely.
`-Dremote-os` defaults to Linux.
Use the first command for offline Linux x86-64 integration tests.
Run `zig build` again to install the multi-platform client.

| Platform | Evidence |
|---|---|
| Linux x86-64 | Native client and owner, real OpenSSH |
| Other Linux CPUs | [ABI matrix](qa/platforms.py): QEMU user-mode clients and owners, host kernel, shell and SSH |
| FreeBSD | Linux → FreeBSD 15.2 amd64 KVM guest, automatic native owner, same PID and PTY after a cut; ARM64 owner and both clients linked only |
| macOS, NetBSD, OpenBSD | x86-64 and ARM64 cross-links only; Apple Silicon’s APE loader may need a compiler |
| Windows | Experimental x86-64 and ARM64 client builds, no Windows owner or native runtime certification |

Windows needs a VT console and system OpenSSH.
It delegates explicit `-o` but does not check effective configuration; use stock SSH for configured forwarding or remote commands.

## Change it

Start with [the delivery invariant](DESIGN.md).
`zig build fast` needs Zig, Python and executable temp space, not keys, a network or Cosmocc.
It drives both compiled protocol roles with short writes, stalled sinks, full journals and lost connections.
The oracle compares delivered bytes with the original input, not with another implementation of the protocol.

Set `ZZH_SEED` to replay a schedule (decimal or hex, default `0x7a7a68`).
The deterministic suite fixes payloads and schedules, not cryptographic keys, real process timing or kernel packet loss.
`zig build fast --fuzz=100000` additionally runs Zig’s coverage-guided codec fuzzer with a bounded budget.
Unlike the fixed schedules, that search evolves with the local fuzz corpus.

Run tests as an ordinary Linux user with Python 3.11+, executable temporary space and OpenSSH client and server on `PATH`.
`zig build test` also needs Bash, Nushell and strace.
The tests supply disposable keys, host configuration and home directories.

| Command | What it proves |
|---|---|
| `zig build fast` | Routing, codec, wire snapshots, rejected frames, byte cuts, 4 GiB offset boundary and seeded duplex replay |
| `zig build test` | `fast` + `live` + `compat` against the installed client |
| `zig build fuzz` | 16 seeded schedules and 16,384 generated compressed records with independently checked expansions or rejections |
| `zig build mutate` | Rebuild temporary copies with [deliberate faults](qa/mutate.py); only assertion failures count as detections |
| `zig build coverage` | Native Linux C line, branch and function coverage via Clang, llvm-profdata and llvm-cov; excludes Zig, Windows and the portable build |
| `zig build live` | Cold/warm upload, resize, SSH kills, exact replay, nested sessions, terminal restoration; set `ZZH_CUTS` for more cuts |
| `zig build compat` | Real Bash and Nushell aliases, `strace`, stock SSH comparisons, forwarding, multiplexing and recovery |
| `zig build hangup` | 60 terminal closure and signal cases over loopback TCP |
| `zig build bench` | Five-trial medians with byte checks and OpenSSH counters |
| `zig build live-arm` | Default ARM64 payload via `qemu-aarch64` and the APE loader |
| `python -B qa/platforms.py --cross` | Static Linux pairs, mixed endianness and desktop links; needs QEMU user binaries |
| `zig build impaired` | 40 ms delay and 1% loss each way via a private KVM router; needs Python 3.12+, TAP, namespaces, iproute2, socat, cpio and an installed kernel with netem modules |
| `zig build freebsd` | Cold boot, login, SSH kill, same shell, cleanup; needs KVM, QEMU, genisoimage, xz, loopback port 2222 and ≈3 GiB free in `/tmp` (636 MiB download) |

For hands-on testing on x86-64 Arch, run `qa/workloads.sh setup` on the test host.
Run the script through `zzh -t` with `vim`, `htop` or `doom`, then `qa/workloads.sh clean`.
Vim and htop follow the local pacman database and require its readable keyring.
The soundless Doom engine and Freedoom data use pinned hashes.
