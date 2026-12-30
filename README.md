# zzh

Run `zzh user@host` instead of `ssh user@host` to keep the same remote shell when your Wi-Fi drops.

![Two SSH connections separated by a Wi-Fi outage share one uninterrupted remote shell, PID 1545.](docs/connection.svg)

[Download for Linux, macOS, BSD or Windows](https://github.com/bugabinga/zzh/releases/latest) · [Try it](https://bugabinga.github.io/zzh/) · [Build from source](DESIGN.md#build-and-test)

zzh uses your OpenSSH client and uploads a small helper on first login.
Choose the download for your computer, not the server.
The client carries [26 helpers](DESIGN.md#platform-evidence) and sends only the one your host needs.
No root, extra ports or server setup.
Keep the terminal open and use a known host that accepts key login without a prompt.

If your fingers type `ssh` anyway, use `alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash.
That comes close to ssh but is not a replacement; see the [known limitations](#known-limitations).
`^ssh` or `command ssh` always reaches the original.
After 24 hours offline the helper closes the remote terminal.
If your computer died meanwhile, log in again and zzh offers to return you to that shell.

## Known limitations

### Works as in ssh, but does not reconnect

zzh hands these logins to plain ssh, currently without telling you.

| You use | Why zzh steps aside |
|---|---|
| Agent forwarding (`-A`, `ForwardAgent`) | Each connection gives the server a new address for your keys. Your old shell would keep the dead one. |
| X11 forwarding (`-X`, `-Y`, `ForwardX11`) | The same, for windows. |
| Port forwarding (`-L`, `-R`, `-D` and their settings) | Not built. Connections inside the tunnel would break anyway. |
| Connection sharing (`-M`, `-S`, `ControlPath`) | Other sessions depend on that connection. zzh must be able to drop it. |
| `RemoteCommand`, `LocalCommand` | They would run again on every reconnect. |
| Remote commands without `-t`, pipes, `-N`, `-f` | There is no terminal to keep. |
| Kerberos ticket forwarding, `Tunnel` | The tickets or the tunnel belong to one connection. |
| `ChannelTimeout` | You asked to be logged out when idle. zzh would log in again. |
| `-v` and other diagnostics | You want to see one connection, not several. |
| Your own escape character (`-e`, `EscapeChar`) | zzh only knows `~`. |
| Logins as `git` or `aur` | Those services have no shell. |

### Different, for security reasons or at a security cost

| ssh can | zzh |
|---|---|
| Ask for a password, code or key touch | At first login, yes. Reconnecting happens unattended and needs a key that works without a prompt. |
| Accept an unknown or changed host key | Never while reconnecting. With `UserKnownHostsFile /dev/null` it steps aside. |
| Hide your typing rhythm from the network | Not built yet. ssh only does this for its own terminal sessions, and zzh uses it as a plain data pipe. What you type stays encrypted. |
| End the session when the connection ends | **A lost connection is not a logout.** The shell and its programs stay for up to 24 hours, and whoever can log in to the account can return to them. Type `exit` when you are done. |

### Different, because zzh reconnects

| In ssh | In zzh |
|---|---|
| Any server that accepts a login | The server must run a script. Switches, restricted accounts and similar may answer differently or not at all. |
| `SSH_CONNECTION` and `SSH_CLIENT` are current | They describe the first connection, even after you change networks. |
| An administrator or a server limit can cut you off | zzh logs in again. |
| "Last login" and other login messages | Missing, and login records can differ: the helper opens the terminal, not the ssh server. |
| Escapes such as `~?`, `~C` and `~^Z` | Only `~.` to quit and `~~` for a tilde. |
| `UpdateHostKeys ask` asks | Never asks. New host keys are not learned. |
| Leaves nothing behind | Keeps a small helper in `~/.cache/zzh` on the server, one per zzh version. |

The Windows client does not read your ssh settings, so it cannot step aside for them. It hands over logins with `-o`, and never offers to return to an old session.

[How it works, and what a server needs](DESIGN.md) · [MIT](LICENSE)
