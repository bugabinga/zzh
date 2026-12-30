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
That comes close to ssh but is not a replacement: zzh starts by running a script on the server.
Servers without a shell, such as switches or restricted accounts, may answer differently or not at all.
Use `^ssh` or `command ssh` there.
Pipes, forwarding, shared connections and ordinary remote commands use plain OpenSSH without recovery.
After 24 hours offline the helper closes the remote terminal.
If your computer died meanwhile, log in again and zzh offers to return you to that shell.

[Recovery limits and exceptions](DESIGN.md#keep-typing-ssh) · [MIT](LICENSE)
