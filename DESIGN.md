# Interactive terminal transport

`src/route.h` recognizes a narrow subset of terminal invocations without modifying argv.
The POSIX client checks the resolved configuration before opting in.
`src/ssh.c` gives everything else to the original SSH client, including future options the router does not know.

For eligible sessions, `src/client.c` or `src/win32.c` starts system OpenSSH without an SSH PTY.
`src/bootstrap.h` sends a cache key and a fresh random session ID, never the command in the deployment script.
The remote bootstrap selects one of three independently hashed payloads by OS and CPU.
FreeBSD amd64 and arm64 use native owners because the APE loader ran on FreeBSD 15.2 but Cosmopolitan could not allocate its PTY.
On a cache miss the bootstrap requests only that image; the client never uploads the whole bundle.
The helper and initial terminal configuration travel over the authenticated channel.
The owner uses `forkpty` and retains the master across SSH connections.
A new attachment passes SSH descriptors via `SCM_RIGHTS` to the same owner instead of relaying another copy of the data.
The session socket is private to the remote account, not a network service.

## Delivery invariant

Each direction has an independent bounded journal, with 64-bit monotonically increasing byte positions.
A record carries its kind, payload size and the opposite direction’s cumulative sink offset.
Advance that offset only for successful writes, including short writes, not successful network reads.
A closed PTY is exceptional: discard residual type-ahead to reach the final receipt.
After a lost link, discard incomplete frames, exchange offsets and replay starting at the first unconsumed byte.
The old SSH transport may lose an ACK without causing a command to be typed twice.
A receipt must never go backwards or exceed the last fully transmitted record, even on a fresh attachment.
Queued input is not evidence that the peer could have received it.
[Protocol checks](qa/protocol.py) split records, interrupt the exit handshake and compare both sinks with the original streams.
A local terminal driver accepting bytes does not prove they were displayed; a remote PTY accepting keys does not prove the application acted on them.

`src/wire.zig` owns framing, resize, exit and journal state.
The owner is built with that module as the root; the client imports it from `bundle.zig`.
The bootstrap uses little-endian configuration fields; all framed integers are big-endian.
`src/block.zig` compresses individual output blocks using literal runs and backreferences only if shorter than raw bytes.
Independent blocks avoid carrying a dictionary over a disconnect.
As with SSH compression, encrypted lengths can reveal redundancy; do not treat compression as hiding secret-dependent lengths.

## Why not ship the emulator?

A live physical terminal already owns scrollback, modes, partial escape strings, graphics and replies.
Replaying only missing bytes preserves that state without reconstructing it or inserting status text into an interrupted sequence.
This deliberately trades arbitrary reattachment and stale-frame deletion for transparency and a smaller owner.
The retired Ghostty experiment is preserved in Git at `c0b7088`.

## Build and PTY traps

Cosmocc compiles `owner.c` against its own libc and links the freestanding Zig objects for both CPUs.
Keep `.aarch64/helper.o` beside `helper.o`, reserve ARM x18/x28 and disable the red zone.
Run the uploaded APE via `/bin/sh` with an absolute path and a private executable `TMPDIR`.
Otherwise a host’s `MZ` handler can launch Wine instead.

The first native PTY probe passed directly and died under `ssh -T`.
`setsid` + `strace` reproduced `openat(... /dev/pts/..., O_RDWR)` → child `TIOCSCTTY = EPERM` → parent `SIGHUP`.
[Cosmo openpty](https://github.com/jart/cosmopolitan/blob/5.1.0/libc/calls/openpty.c#L49-L76) and [forkpty](https://github.com/jart/cosmopolitan/blob/5.1.0/third_party/musl/forkpty.c#L40-L87) make the ordering material.
Fork a non-leader → create PTY → detach owner with `setsid`.
The child must actually read `/dev/tty`; `isatty` alone would have missed it.
`setsid` does not escape a login cgroup or a host policy that kills processes on logout.
