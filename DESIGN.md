# How zzh keeps a shell alive

```text
terminal ↔ zzh ↔ ssh -tt ↔ owner ↔ PTY ↔ shell
                  ↑ replace only this connection, or go around it by UDP
```

[Routing](src/route.zig) recognizes interactive requests without changing the original arguments.
OpenSSH handles everything else.
Both adapters, [Unix](src/unix.zig) and [Windows](src/win32.zig), run `ssh -G` so Zig can check effective settings before opting in.
On resume, both clients put batch authentication and strict host-key checking before user options so those settings take precedence.
Windows needs a VT console and the OpenSSH client that comes with it.

## Layers

The [client](src/client.zig) owns the handshake, command submission, reconnect deadline, backoff and shutdown order on every platform.
The [wire engine](src/wire.zig) owns startup encoding, framing, replay and receipt timing, and touches no operating system.
[Descriptors and processes](src/io.zig) are shared by the Unix client and the remote helper.

Linux builds make raw system calls and link no libc.
macOS and the BSDs promise a stable interface only through their own libc, so those builds call it.
Windows builds call its system libraries directly.

Every client carries the same set of native helpers, built from one source tree.
OpenBSD builds [opt out of branch-target enforcement](src/openbsd.zig), because Zig emits no landing pads.
ssh runs a terminal session (`-tt`) so that it hides the rhythm of typing; the bootstrap sets that terminal to raw, and the owner gives the shell another one.
Shells inherit the limits, umask and signals that stock SSH would give them; `compat` compares the two.
[All programs for remotes](src/pack.py), 26 helpers and 26 companions, form one LZMA stream.
Relatives share most of their code there, and big-endian programs do so once their words are turned around.
The [client unpacks it](src/pack.zig) up to the one that a server lacks, in small steps, and sends that as gzip.
Unpacking and gzip cost 19 kB of client code.
The build rejects a stream of 2 MB or more; with Zig 0.17.1 it has 1,920,491 bytes.
A server receives 22 kB, packed, before the first login and 118 kB during it (Linux x86-64).

## Start once, attach many times

1. The [bootstrap](src/bundle.zig) requests the matching compressed helper if the cached copy is missing or fails a startup probe.
   Linux checks the ELF class, byte order and machine of `/bin/sh`; other systems use `uname`.
   The script contains a random session ID, not the user command.
   Only an explicit refusal before submission permits a stock SSH retry.
2. The [owner](src/owner.zig) receives the terminal settings and command through SSH and keeps the PTY master open.
   Only the shell's process claims the terminal; an owner that did so would receive its signals.
3. A replacement SSH connection passes its descriptors to the owner via `SCM_RIGHTS` on a private Unix socket.
   No relay is needed.
   Another client that takes an abandoned session gets the whole screen from the companion.
   Without one the program is made to redraw by a smaller window size.
   Resume never starts a replacement shell.
   It runs the helper the first login chose and repeats the bootstrap checks only if that file is gone.

## Replay rules

[The wire engine](src/wire.zig) runs in both processes.
Each direction has a bounded journal with 64-bit byte offsets.
Each record carries a kind, payload length and cumulative receipt for the opposite direction.
All integers are big-endian.

- Advance delivery by successful **sink writes**, not network reads.
  A PTY accepting keys does not prove a program acted on them.
- Validate the entire record before retiring bytes.
  Reject receipts below the previous receipt or beyond the last fully transmitted record.
- On reconnect, discard partial records, exchange delivered offsets and replay the missing suffix.
  A lost receipt must not repeat a keystroke.
- While connected, read at most 64 KiB more from the PTY than was sent.
  Whatever waits here would still be printed after Ctrl-C.
  While patches skip it, 256 KiB: a large picture should be whole.
- After PTY closure, discard undeliverable type-ahead so the exit handshake can finish.
  The client reports the exit status only after writing the final receipt.

[Compression](src/block.zig) uses independent output blocks only when smaller than raw bytes.
No dictionary crosses a disconnect; encrypted lengths can still reveal repetition.
The local terminal retains scrollback, graphics and partial escape sequences, so exact output needs no redraw.

## The fast path

[Datagrams](src/fast.zig) take over from the ssh stream once they have proved that they get through both ways.
ssh stays the login, the introduction, the way back and, as long as it works, the road for much output.

- Over ssh the owner names its address, from `SSH_CONNECTION`, and a UDP port.
  The client answers with its own port and a fresh 256-bit key.
  The owner sends first, which opens a stateful firewall in front of the server.
  It fails behind address translation on the server's side, jump hosts and firewalls that drop UDP; then nothing changes.
  A hostile server can name any address and so make the client send it up to 20 sealed datagrams of 149 bytes; ssh alone allows no such thing.
- Each datagram is sealed with ChaCha20-Poly1305 under a number that never repeats.
  Anything else is dropped without an answer.
  Only the newest number can change the address, size or state, so a replay moves nothing.
  An owner that has given up a client's ssh follows only a datagram from a client that has heard it since, or a goodbye:
  an older one may still be on its way from a client that has closed its socket.
  A login makes the owner forget the client that way, so the client asks every half second while one runs and shortly after.
- A datagram holds the sender's state and a piece of its journal at an absolute offset.
  Losing, repeating or reordering one is harmless, and changing paths needs no handshake.
  Unconfirmed input is repeated in every datagram while it is short, so a lost key does not wait for a timeout.
- While you type, datagrams of one size leave every 20 ms, and for 1 to 3 seconds after; the owner answers each.
  An observer sees that you type, not when you press a key.
- Longer output is paced like TCP: slow start, then one more datagram per round trip, less after a loss.
- From 16 KiB of unconfirmed output on, the owner hands all of it to ssh, because the kernel's TCP is better at bulk.
  It returns to datagrams once the client has confirmed everything that ssh was given.
  Keys and all receipts keep going by datagram.
  Bytes on ssh have no offset of their own: they follow the last record, or a record that says where they go on.
  Whatever datagrams delivered first is cut off.
- A frozen ssh takes bytes without complaint.
  After 0.6 seconds without a receipt the owner asks by datagram, and asks again every 0.2 seconds.
  If the client answers that ssh brought nothing, not even a part of a record, datagrams stand in until ssh brings something again.
- If a new login asks for abandoned sessions, the owner asks its client up to four times, every 250 ms.
  A client without any answer in that second counts as gone; one with a paused terminal still answers.
- Every datagram of the client says whether it still reads ssh.
  Clients before 0.0.7 never say so, and get everything by datagram.
- After 3 seconds without an answer to typing, or 12 while idle, the client logs in by ssh again.
  Meanwhile it keeps knocking, and the first path to answer wins.
- The key lives in both processes as long as the session, up to 24 hours.
  A client that returns to someone else's abandoned session gets a new one and the old key is worthless.

## Skipping outdated output

While the line keeps up, exact bytes flow and nothing here matters.
When it does not, zzh sends a patch that turns what the user sees into the newest screen, and skips the bytes between.

**The journal carries what is sent**, exact bytes or patches.
PTY output waits behind it in the same ring until [the owner](src/skip.zig) lets it in, or a patch takes its place.
What is in the journal never changes, so offsets, receipts, replay, ssh and datagrams know nothing of patches.

- Receipts tell what arrived, socket buffers do not.
  As much may be on its way as the line delivers in 200 ms or two round trips.
- If output has waited that long, the line is behind.
  Then the owner asks for a patch as often as the line gets rid of one, until the user has seen everything.
- Up to 1 KiB goes out as it is: a patch would be longer, and the last line of a flood stays intact.
- The companion must answer within 100 ms when the owner waits for it.
  If it is silent, dies or talks nonsense, the owner ends it and sends what waits.
- The companion reads all output, and once more what the user was given.
  That caps floods at about 60 MB/s; only a line of more than 500 Mbit/s notices.

**Where it comes from.**
The owner knows the name of its companion, a hash, and starts it from the cache before the shell says anything.
If it is not there, the owner asks the client for it by ssh, 16 KiB at a time, and offers datagrams afterwards.
Only the client that started the session is ever asked, and that one is as old as its owner.
So no peer sees a record that it does not know, and nobody can bring a companion that speaks another language.
A piece that takes longer than a second from a client that still speaks ends the upload: the line has better things to do.
Silence is an outage instead, and the client that comes back goes on where it was.
What was printed meanwhile is still in the journal, unless it was more than 4 MiB.
A companion that does not work is removed, and the next login brings another.

[The library](src/screen.zig) paints the difference between two Ghostty terminals: the newest has read all PTY output, the shown one is what the user's terminal was given.
[The companion](src/companion.zig) wraps it in a program with two pipes, so that the owner stays small and survives its death.
The library makes no system call.
A single `Model` also works in the [client](src/view.zig): it draws a notice and removes it, and undoes a program's modes when the user quits offline.

- **One way to paint.**
  A skip, a repair, a return with another terminal and the end of a program differ only in where they start.
- **Every patch is tried first.**
  The shown terminal executes it, and both must be equal before the bytes leave.
  So rare cases need no code: a patch that does not work is refused.
  After that, exact bytes flow until the user has seen everything.
- **Positions are absolute.**
  After a character whose width terminals dispute, the next one gets its own position.
  Only a return lets lines wrap, so that they stay whole.
- **An answer is binding.**
  The owner sends its bytes, then exact output from its position.
  If the owner gives up waiting, it must end the companion.

| In the skipped range | What happens |
|---|---|
| Bell, title, directory, notification, progress, clipboard, colors, pointer shape, modifyOtherKeys, `CSI 3 J` on the primary screen, questions about the terminal's type, size or colors | Sent as they are, in their order, up to 64 KiB. |
| Links, wide characters, accents, emoji, top and bottom margin, tab stops, modes, mouse, keyboard protocols, cursor shape, saved cursor | Part of the comparison. |
| Entering or leaving the alternate screen with mode 1049 | Repeated. What changed on the primary screen is painted too. |
| A line that enters the scrollback, `CSI 2 J` on the primary screen | Refused. Several terminals save the screen on `CSI 2 J`. |
| Questions about the cursor, a mode or the keyboard; DCS, APC, unknown sequences, resets, saved modes, shell prompt marks, a cursor saved while a line is about to wrap | Refused. |
| An image on the screen, a character repeated beyond a full screen, a prompt mark (`OSC 133;A`) within a line | Refused until the program clears the screen, or until the primary screen has scrolled by twice its height. Terminals place these differently. |
| A line on the primary screen begins or ceases to wrap | Refused. It would break in two when the window grows. |
| The output stops within a frame, a sequence, a link, line drawing, insert or origin mode or side margins | Refused. Ask again after more output. |
| A resize | The alternate screen is painted from nothing. The primary screen is refused like after an image. |

A refusal says from which position asking again makes sense.
Until then exact bytes flow.

Known losses: a line that wrapped on the alternate screen is copied with a line break.
A link without an id may become several links with the same address.
What a program leaves behind on the alternate screen, such as a keyboard mode, may be gone for the next one.
Attributes that Ghostty ignores, such as superscript, are lost, and so is the difference between color 1 and color 1 of 256.

**Return with another terminal.**
The local text moves into the local scrollback first.
Title, directory, foreground, background and cursor color, cursor shape and saved cursor come back.
Lost are the scrollback, images, prompt marks and changes to the 256 colors.

**Ghostty.**
Two [small](src/ghostty-osc.patch) [patches](src/ghostty-print.patch) leave out parts of it that we do not use.
The build applies them without fuzz and stops when they no longer fit.
Every step but `fast`, `fuzz` and `mutate` downloads it once.

`zig build screen` compares patches with two terminals of the unchanged Ghostty: one reads everything, the other exact bytes, patches, notices and repairs.
It uses random streams, arbitrary bytes and recordings of nvim, top and less, and needs those programs for the last part.
`zig build screen-faults` plants [22 faults](qa/screen.py) and expects each to be noticed.
`zig build screen-bench` simulates slow lines.
The judge is Ghostty too, so a mistake of Ghostty itself stays invisible.

## Verification

Treat OpenSSH as the transport, not the subject of the tests.
Run `zig build --help` for the available steps.
Use Linux and executable temporary space.
`fast` and `fuzz` need only Zig.

**No SSH required.**
`zig build fast` checks routing, compression, frame snapshots, rejection rules and journal wrap at 4 GiB.
[Replay tests](src/protocol.zig) interrupt data and exit records at every byte boundary and compare both sinks with the original input streams.
A toy companion patches, refuses, falls silent and dies at random, while the line is cut and users come and go.
Its patches only name a position, so one wrong, lost or repeated byte is noticed.
[The same toy](src/fast.zig) runs over datagrams and ssh that lose, reorder and freeze.

- `zig build fuzz` expands the run to 16 schedules and 16,384 compressed record cases.
  Set `ZZH_SEED` to replay a schedule (decimal or hex, default `0x7a7a68`).
- `zig build fast --fuzz=100000` runs Zig’s coverage-guided search on the codec and on option and config parsing.
  Its results depend on the local corpus.
- `zig build mutate` checks [deliberate faults](qa/mutate.py) against a passing baseline.
  Only assertion failures count as detections, never crashes, timeouts or build errors.

**Real `ssh -G`, no server.**
`zig build configs` writes random ssh configs and options and compares what zzh does with what ssh says they mean.
It must either keep every setting or hand over the untouched command line, and only for a listed reason; the run counts those reasons.
It fails when ssh reports a setting the test does not know, so that a new one gets a decision.
`ZZH_SEED=4 python3 -ESB qa/configs.py 20000` runs other or more cases.
CI runs it with Ubuntu’s ssh on every push, and with Apple’s and the newest OpenSSH release weekly.
It does not judge whether a listed limitation could be lifted, or what a reconnect does to a setting.

**No SSH, no network, invented time.**
`zig build sim` (part of `test`, Linux) runs the real Unix client and helper in one process: [sim.zig](src/sim.zig) makes up their processes, clock, datagrams and terminals.
Each seed is a world with its own delay, loss, typing, output and misfortunes.
Output that stands still, wrong or lost bytes, a late exit, a busy loop or a needless login fails it.
In most worlds a fake companion patches, refuses, lags, falls silent, dies or talks nonsense; in some the real one runs.
Lines are slow, the user quits under a notice, and a lost computer's owner returns at another terminal, which is a second copy of the client.
The judge follows output byte by byte with the `Reader` of [skip.zig](src/skip.zig) and, in two Ghostty terminals, expects the screen as if the client had never drawn on it.
It runs 3,000 worlds; before a release run `zig build sim -- 0 20000`, which finds rarer faults.
`zig build sim -- SEED 1 verbose` tells one world's story; a change of the simulator changes what a seed means.
A new kind of child process goes into `fork` there.

**Real SSH.**
Run as an ordinary user with `ssh`, `sshd` and `ssh-keygen` on `PATH`.
The fixtures supply disposable keys and private homes.

- `zig build test` adds `configs`, `live` (PTY recovery, resize, exact bytes and nested sessions) and `compat` (aliases, delegation and deployment refusal).
  `compat` checks the PID, arguments and streams handed to a stand-in `ssh`, then uses real OpenSSH for configuration, fallback and alias recovery.
  It needs Bash and Nushell.
  Set `ZZH_CUTS` for more disconnects; process timing and packet loss are not deterministic.
  `live` also kills, stops, damages and removes the companion, and compares the [screen after a return](qa/pictures.py) with the one before.
- `zig build network` puts client, sshd and server into a namespace behind a [device that loses, delays and readdresses packets](qa/network.py).
  It compares echo times, large output, Ctrl-C and the age of an animation with ssh, compares the user's screen after less, nvim and a shell with what they drew, blocks each path in turn, freezes and kills ssh in the middle of output, and moves the client to another address.
  It needs unprivileged user namespaces and `/dev/net/tun`.
- `zig build hangup` exercises terminal loss over TCP; `zig build bench` reports byte-checked five-trial medians.

## Platform evidence

The client target does not determine the remote target.
The [platform matrix](qa/platforms.py) unpacks each linked client and checks all 52 programs in it by SHA-256.
The companions of all 18 Linux targets draw a test picture under QEMU, but recovery there runs without them.

- Linux x86-64: native client and real SSH to the x86-64 helper.
- `zig build platforms -j4` exercises 18 Linux client targets, including 17 under QEMU user emulation, with matching Linux helpers using the host kernel, shell and OpenSSH.
  It ends with a little-endian client against a big-endian helper.
- `zig build freebsd` (amd64, KVM) and `zig build freebsd-arm` (ARM64, QEMU TCG) boot FreeBSD 15.2 guests.
  Each checks both the uploaded helper and the guest-native client, killing SSH and checking PID, PTY, resize and exit status.
  Allow ≈600 MiB download and 3 GiB temporary space per guest, QEMU, genisoimage, xz, loopback ports 2222/2223 and EDK2 firmware for ARM64.
- NetBSD 10.2 and OpenBSD 8.0 on amd64: manual KVM checks of both roles.
  No OpenBSD check has run on a CPU that enforces branch targets.
  OpenBSD needs the `dd` upload path because its `head` lacks `-c`.
  Neither BSD was run on ARM64.
- Windows Server 2025 on x86-64: [recovery in a pseudoconsole](qa/windows.py) with the system's OpenSSH and a Linux server in WSL 2.
  On Windows ARM64 only the handover to plain ssh was checked.
- macOS 15 on Intel and Apple Silicon: both roles recover on GitHub's native runners over loopback TCP.

`zig build clients` writes all 28 clients to `zig-out/platforms`.
[CI](.github/workflows/ci.yml) builds them on Linux and runs the Linux replay matrix on pushes and pull requests.
Weekly and manual runs reuse those binaries for native Linux ARM64, macOS and Windows recovery.
Cross-linking and plain SSH delegation are not recovery tests.

Unrecognized remote ABIs use plain SSH when the bootstrap can run.
The helper needs Unix PTYs and descriptor passing, so Windows is not a supported remote.
A matching CPU does not guarantee a compatible OS version, loader or instruction set.

For hands-on checks on x86-64 Arch, run `qa/workloads.sh setup` on the test host, then run that script through `zzh -t` with `vim`, `htop` or `doom`.
Finish with `qa/workloads.sh clean`.
Vim and htop use the local pacman database and readable keyring; Doom and Freedoom use pinned hashes.

## Keep typing `ssh`

Put `zig-out/bin` on `PATH` alongside the original OpenSSH client.
Use a shell alias, never a replacement executable named `ssh`.
The alias is for muscle memory.
It is close to ssh, not identical: ssh asks the server for a shell, zzh asks it to run a script that starts the helper.

| Shell | Alias | Bypass |
|---|---|---|
| Nushell | `alias ssh = zzh` | `^ssh host` |
| Bash | `alias ssh=zzh` | `command ssh host` |

`ssh host` and `ssh -t host vim notes.txt` request reconnecting sessions on a terminal.
Ordinary remote commands, pipes, redirected output, forwarding switches and unknown options go straight to OpenSSH.
On POSIX, zzh asks `ssh -G` about interactive candidates and defers to OpenSSH for settings such as X11 forwarding, `RemoteForward` or `RemoteCommand`.
This can evaluate `Match exec` twice.

Without a shell, a server may refuse the script, hide its greeting or wait up to two minutes without showing a menu.
What differs from ssh, and why, is listed for users under [known limitations](README.md#known-limitations).
Update that list with every change to [routing](src/route.zig).

## When the link drops

- **Wait:** if you type and hear nothing for 3 seconds, zzh reconnects.
  Otherwise SSH keepalives detect the loss after about 12 seconds.
  A program that ignores its input can cause one needless reconnect; nothing is lost.
- **See:** after 2 seconds without an answer, one row says `zzh: no connection for 12 s · typing is kept · Ctrl-] quits`.
  An idle client asks every 5 seconds by datagram; over ssh alone only typing, or the end of ssh, shows an outage.
  The [client](src/view.zig) feeds all it writes to one [`Model`](src/screen.zig), and paints the row again from it before anything else is written.
  A busy terminal may miss a notice, never its removal.
  The notice stands above the cursor, or below it in the first row, and moves only relative to it, because nobody knows where on the screen the session began.
  An unfinished sequence is cancelled for the notice and begun again after it.
  The model costs about 330 KB of program, 1.1 MB of memory and 10 to 40 ms of CPU per MB of output.
  There is no notice while a program uses scroll margins, line drawing or similar, within an unfinished character, in a sixel image, or in more than 64 KiB of another.
  The model may spend 1 ms per KiB of output, many times what it needs, and 250 ms in advance.
  Beyond that the client goes on without it, so that keys and output never wait: no notice then, and no cleanup after quitting.
  A notice that wraps because the window became narrower leaves one line of the screen twice, and wrapped lines under it are no longer one line.
  If ssh had to ask for a password, the screen is painted again; on the primary screen the old text moves into the scrollback.
- **Patience:** the notice counts, the client keeps trying.
  The client and helper each wait 24 hours from detecting the disconnect, so a laptop can sleep overnight.
  Only attempts that never reached a server, or lost one that had let them in, are repeated, because servers ban addresses that keep failing.
  If a server answers but refuses, ssh gets one visible attempt in which it may ask or explain; then zzh ends and the shell waits on the server.
- **Type:** zzh queues up to 64 KiB of input and 4 MiB of output.
  A full queue pauses its producer until space returns.
- **Quit:** press Ctrl-] under the notice or during retry, also after a program has asked for another keyboard protocol.
  Or press Enter then `~.` while input space remains.
  Type `~~` at line start for a literal tilde, or use `-e none` to disable escapes.
  Quitting switches off what the program had switched on: alternate screen, mouse, keyboard, colors, cursor shape.
  An offline quit cannot notify the helper: the remote shell and its programs keep running until the 24 hours are over.
- **Return:** if zzh ended while offline, log in again without a command.
  zzh asks before starting a new shell: `a session you left 9 h ago is still running here. Return to it? [Y/n]`.
  You see the whole screen as it is now.
  Lines that scrolled away meanwhile are gone.
  Without a companion, programs redraw at the new size; press Enter if a shell shows no prompt.
  The client says something every 5 seconds; after 20 seconds of silence, or if it does not answer within a second when you log in, the helper counts it as gone.
  Anyone who logs in to the same account sees the question.
- **Agent:** every connection with agent forwarding brings another socket, but a shell cannot learn a new `SSH_AUTH_SOCK`.
  So it gets a link in the private cache, which the owner points to the socket of the client it has just accepted.
  The client says whether it forwards one: an address that the server itself has set stays as it is.
  When a connection is lost the link goes, so that nobody can take the place of the agent behind it.
  Such sessions do without datagrams: only ssh carries an agent.
  Where the cache has a path too long for a socket address, over 84 bytes, the shell keeps the first one.

Resume requires the same host and account, a known host key and noninteractive authentication.
Password or touch prompts can prevent recovery even after a successful login.
The server must let the helper survive logout.

The remote needs `sh`, `od` (Linux), `gzip`, `dd`, `stat`, PTYs, Unix sockets and an executable, account-owned `~/.cache/zzh` (0700).
A refused deployment can cost a second login, every time on a `noexec` cache.
zzh never resubmits your command after sending it.

## Build and test

On Linux x86-64 use Zig 0.17.1, Python 3.11+ and patch.
All Python must use only the standard library and zzh’s own modules.
The build launches Python with `-ESB` to ignore Python environment overrides, skip site packages and avoid writing bytecode.
No remote compiler is needed.
The first build downloads Ghostty for the companions; they are built again only if their sources change.

| Goal | Command |
|---|---|
| Edit and check locally, no SSH | `zig build fast` |
| Test the default client | `zig build test` |
| Test patches | `zig build screen` |
| Cross-compile the local client | `zig build -Dtarget=aarch64-linux-musl` |

Builds share `zig-out/bin`; use `-p` for a separate prefix or rerun `zig build` to restore the default client.

To release, set the version in `build.zig.zon`, push, then push an annotated tag with the release notes: `git tag -a v0.0.9 && git push origin v0.0.9`.
Before the tag, try exactly that version on a real server: `zig build server -- HOST`.
CI repeats every other check and publishes only the binaries it tested.
Native macOS runs alongside without holding the release, so run it on `trunk` first: `gh workflow run ci.yml`.
The BSD guests are not part of CI; run them first too.
