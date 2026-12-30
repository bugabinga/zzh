# zzh

Lose the connection, not the shell.

```sh
zig build
zig-out/bin/zzh user@host
```

OpenSSH logs you in.
zzh uploads a small helper on the first visit and reconnects to the same remote terminal after a cut.
No root, extra port or preinstalled service.

**Alpha. Keep the client and terminal open.**
Closing the terminal requests shutdown, not detach.
A new invocation cannot reclaim it.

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

The remote needs `sh`, `gzip`, `head -c`, `stat`, PTYs, Unix sockets and an executable, account-owned `~/.cache/zzh` (0700).
A refused deployment can cost a second login, every time on a `noexec` cache.
zzh never resubmits your command after sending it.

## Build and test

On Linux x86-64 use Zig 0.17.1 and gzip.
Tests use Python 3.11+ and executable temporary space.
The default build also uses sh, curl, unzip, flock, GNU coreutils and find for a verified, cached Cosmocc 5.1.0 download (444 MB).
Only the matching helper crosses SSH: ≈168 kB for the x86-64 + ARM64 portable executable or ≈7 kB for FreeBSD.

| Goal | Command |
|---|---|
| Edit and check locally, no SSH or downloads | `zig build fast` |
| Exercise real SSH without Cosmocc on Linux x86-64 | `zig build test -Dremote=x86_64` |
| Test the default client | `zig build test` |
| Cross-compile the local client | `zig build -Dtarget=aarch64-linux-musl` |
| Embed only a native FreeBSD amd64 helper | `zig build -Dremote=x86_64 -Dremote-os=freebsd` |

`-Dremote` replaces automatic selection with one native helper, Linux by default.
Builds share `zig-out/bin`; use `-p` for a separate prefix or rerun `zig build` to restore the default client.

See [design and checks](DESIGN.md) for test dependencies, platform evidence and the replay rules.
