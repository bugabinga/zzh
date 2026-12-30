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
The following notes describe **the separate research proof**, not the installed interactive protocol.

# Research: where the state lives

Optimize for one deliverable, recovery of terminal semantics, then wire cost, in that order.
Do not confuse a portable executable with a portable session, or a reconstructed display with a restorable terminal.

## Build boundary

```text
Zig + ghostty-vt (freestanding, twice)   pty.c (Cosmo headers, twice)
                  └────────────── cosmocc ───────────────┘
                          two static links → apelink
                               zzh.com
```

| Decision | Evidence |
|---|---|
| Pin Zig 0.17.1 and upstream `vt-1.1.0` by commit and package hash. | [Ghostty Zig example](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/example/zig-vt/build.zig) exposes `ghostty-vt` directly. The Zig module API is not stable. The parent package's version is **not** the VT release number. |
| No host libc, C++ SIMD libraries or Zig host OS calls in the VT objects. | [Zig C ABI](https://ziglang.org/documentation/0.17.1/#C) and [Ghostty's freestanding options](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/src/lib_vt.zig#L419-L515). Using default logging pulled `std.Io.Threaded` into freestanding Zig and failed on `getrandom` / `IOV_MAX`. Use the module's options and panic handler, `std.Io.failing`, no SIMD. |
| Keep all OS-specific structures and PTY calls in the Cosmo-compiled C translation unit. | [Cosmocc 5.1.0](https://github.com/jart/cosmopolitan/blob/5.1.0/tool/cosmocc/README.md) supplies its own ABI. `build.zig` disables the red zone, reserves ARM x18/x28, pairs `helper.o` with `.aarch64/helper.o`, and delegates the final links to the wrapper. |
| Reclaim allocations on replacement, don't just grow the arena. | A 16 MiB fixed allocator failed on the fifth repeated restore. Cosmo `posix_memalign` + `free` through Zig's allocator vtable survived 500 repetitions in a local probe. This is not a total memory cap. |

## Launch and lifetime

This machine registers `MZ` binaries with Wine.
Direct toolchain execution launched Wine, not the intended compiler tools.
`cosmocc.sh` verifies the archive, then uses its explicit x86-64 ELF loader and `assimilate` on private build tools only.
On the remote side use an executable file, `sh` with a real path and a private executable `TMPDIR` for the extracted loader, not `curl | sh` or a shared loader cache.
Keep the upload and protocol streams separate.
Linux bootstrap still needs ordinary shell tools, writable executable storage and PTY permission.
[Loader source](https://github.com/jart/cosmopolitan/blob/5.1.0/ape/loader.c) and [toolchain caveats](https://github.com/jart/cosmopolitan/blob/5.1.0/tool/cosmocc/README.md#gotchas) explain why noexec, Wine and Apple Silicon loader availability are independent problems.

The first native PTY probe passed directly and died under `ssh -T`.
`setsid` + `strace` reproduced `openat(... /dev/pts/..., O_RDWR)` → child `TIOCSCTTY = EPERM` → parent `SIGHUP`.
[Cosmo openpty](https://github.com/jart/cosmopolitan/blob/5.1.0/libc/calls/openpty.c#L49-L76) and [forkpty](https://github.com/jart/cosmopolitan/blob/5.1.0/third_party/musl/forkpty.c#L40-L87) make the ordering material.
Fork a non-leader → create PTY → detach owner with `setsid`.
The child must actually read `/dev/tty`; `isatty` alone would have missed it.
`setsid` does not escape a login cgroup or a host policy that kills processes on logout.

## Replication boundary

**One owner** drains the PTY and interprets every byte.
**One replica** advances by contiguous bytes or replaces its terminal from a complete checkpoint.
The probe uses a single ordered connection; a replacement connection must start from a checkpoint, never an old delta base.

- Fast path: retain at most 4 KiB of unsent PTY bytes.
  A block is literal `F` or `B` with the previous block's unchanged prefix/suffix lengths and a new middle.
  Use `B` only when it is shorter.
  The replica reconstructs the original bytes **before** feeding the parser.
- Backpressure: discard an overflowing unsent tail, keep interpreting the PTY, and wait for credit.
  Send one `R` snapshot of current state and invalidate the block dictionary on both ends.
  This cannot retract stale bytes already inside SSH/TCP.
- Recovery: [Ghostty snapshots](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/dist/doxygen/pages/guides/snapshots.md) preserve both screens and a [parser continuation](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/src/terminal/stream.zig#L644-L707).
  Track before the first byte; replay once after the restored terminal reaches its final address.
  Pin identical builds: snapshot v1 has no cross-version stability guarantee.
- Limits: 80×24, no scrollback, 4 KiB continuation, 1 MiB checkpoint.
  A longer unfinished OSC previously killed the helper; now the driver gets an empty response and can retry after more input.
  A never-terminated string can defer forever.
  Oversize returns `!`, not a truncated snapshot; forcing 1,900 long hyperlinks reproduced this and reset restored progress.
  Disabling history avoids multi-megabyte truecolor scrollback at the cost of losing history on recovery.
  For history support, use the codec's incremental `READY` boundary and stream history after it, not full synchronous snapshots every frame.

## Presentation is separate

`TerminalFormatter` defaults to emitting the palette, costing 5,534 bytes for the `ready:42` projection here.
The probe suppresses palette emission.
[Formatter source](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/src/terminal/formatter.zig#L302-L365) describes why it paints only the active screen.
The visible VT comparison passed even when leaving the alternate screen lost the primary shell.
Use VT for a presentation experiment, **not** recovery.
Dirty render state could reduce painting work; it does not contain a recoverable parser.

[Freestanding Ghostty disables Kitty graphics](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/src/terminal/build_options.zig#L269-L277).
The generated Zig options confirm `kitty_graphics = false` for this build.
Neither the native terminal's graphics support nor a successful snapshot test fixes that.
[The default stream handler](https://github.com/ghostty-org/ghostty/blob/58deb5fb92503433c9da25047f9e7932b0ef1a2c/src/terminal/Terminal.zig#L410-L435) also ignores output-producing queries.
Clipboard, bells and notifications are events, not state to replay on every redraw.
Do not promise transparent arbitrary terminal protocols with this architecture.

## Remaining gates

1. Replace the scripted drain/attach barriers with a live PTY + listener event loop, repeated reconnects and resize.
   Verify the client can detach while the owner is blocked on an old transport.
2. Test a genuine ARM host, hardened SSH/session policies and a clean macOS host before expanding support claims.
3. Decide whether transparent stream fallback is mandatory for unsupported features before investing in prediction, graphics or alternative transports.
   No QUIC, authenticated UDP, production reconnect protocol or physical terminal renderer is claimed here.
