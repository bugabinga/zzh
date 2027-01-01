# zzh

Run `zzh user@host` instead of `ssh user@host` to keep the same remote shell when your Wi-Fi drops.
The shell waits on the server for up to 24 hours, even if your laptop dies.

![Two SSH connections separated by a Wi-Fi outage share one uninterrupted remote shell, PID 1545.](docs/connection.svg)

[Download for Linux, macOS, BSD or Windows](https://github.com/bugabinga/zzh/releases/latest) · [Try it](https://bugabinga.github.io/zzh/) · [Build from source](DESIGN.md#build-and-test)

zzh uses your OpenSSH client and uploads a small helper on first login, and a second one while you already work.
Choose the download for your computer, not the server.
The client carries both for [26 systems](DESIGN.md#platform-evidence) and sends only what your host needs.
No root, no server setup, no port to open.
Keep the terminal open and use a known host that accepts key login without a prompt.

ssh logs you in. After that zzh also tries encrypted UDP datagrams, which survive lost packets, a new network and sleep without logging in again.
Where they do not get through, everything stays inside ssh.
Large output keeps using ssh as long as ssh keeps up.
On a slow line zzh skips pictures that are already outdated, so that you see [the newest screen](DESIGN.md#skipping-outdated-output); lines that scroll by all arrive.
You need no setting for that. Only where a locked-down server must not even see an attempt, set `ZZH_UDP=no`.

When the connection is gone, one line tells you: `zzh: no connection for 12 s · typing is kept · Ctrl-] quits`.
It disappears when the server answers.

If your fingers type `ssh` anyway, use `alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash.
That comes close to ssh but is not a replacement; see the [known limitations](#known-limitations).
`^ssh` or `command ssh` always reaches the original.
After 24 hours offline the helper closes the remote terminal.
If your computer died meanwhile, log in again and zzh offers to return you to that shell, with its screen.

## Known limitations

### Works as in ssh, but does not reconnect

zzh hands these logins to plain ssh and names the setting.

| You use | Why zzh steps aside |
|---|---|
| X11 forwarding (`-X`, `-Y`, `ForwardX11`) | Each connection gives the server a new address for your windows. Your old shell would keep the dead one. |
| Kerberos ticket forwarding, `Tunnel` | The tickets or the tunnel belong to one connection. |
| Remote port forwarding (`-R`, `RemoteForward`) | After a silent drop the server still holds the port, and the new connection cannot get it. |
| `RemoteCommand`, `LocalCommand` | They would run again on every reconnect. |
| Remote commands without `-t`, pipes, `-N`, `-f` | There is no terminal to keep. |
| `ChannelTimeout` | You asked to be logged out when idle. zzh would log in again. |
| `UpdateHostKeys ask` | ssh would ask in the middle of your session. |
| `-M`, `-S`, `-v` and other options about one connection | zzh uses several. |
| Your own escape character (`-e`, `EscapeChar`) | zzh only knows `~`. |

Local and SOCKS forwards (`-L`, `-D`) come back with the connection; what was open inside them breaks.
With agent forwarding (`-A`) the shell reaches the keys of whoever is connected, and none while nobody is.
All these logins do without UDP.
With connection sharing (`ControlPath`) zzh opens a connection of its own and leaves the shared one alone.

### Different, for security reasons

| ssh can | zzh |
|---|---|
| Ask for a password, code or key touch | At login, yes. A reconnect first tries without asking. If the server refuses, ssh asks once, then zzh ends. |
| Accept an unknown or changed host key | Never without asking you. With `UserKnownHostsFile /dev/null` it steps aside. |
| End the session when the connection ends | **A lost connection is not a logout.** The shell and its programs stay for up to 24 hours, and whoever can log in to the account can return to them. Type `exit` when you are done. |

### Different, because zzh reconnects

| In ssh | In zzh |
|---|---|
| Any server that accepts a login | The server must run a script. Switches, restricted accounts and similar may answer differently or not at all. |
| `SSH_CONNECTION` and `SSH_CLIENT` are current | They describe the first connection, even after you change networks. |
| An administrator or a server limit can cut you off | Ending the ssh connection is not enough. zzh logs in again, or goes on by UDP. End the `h-…` process or the shell. |
| No other traffic | A UDP port on the server while you are connected. It answers only datagrams sealed with a key that ssh carried. |
| "Last login" and other login messages | Missing. |
| Escapes such as `~?`, `~C` and `~^Z` | Only `~.` to quit and `~~` for a tilde. |
| Leaves nothing behind | Keeps two small programs (360 kB) in `~/.cache/zzh` on the server, per zzh version. |

[How it works, and what a server needs](DESIGN.md) · [MIT](LICENSE), with parts of [Ghostty](LICENSE.ghostty)
