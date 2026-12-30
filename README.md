# zzh

Run `zzh user@host` instead of `ssh user@host` to keep the same remote shell when your Wi-Fi drops.

![Two SSH connections separated by a Wi-Fi outage share one uninterrupted remote shell, PID 1545.](docs/connection.svg)

[Download v0.0.1 for Linux, macOS, BSD or Windows](https://github.com/bugabinga/zzh/releases/tag/v0.0.1) · [Try it](https://bugabinga.github.io/zzh/) · [Build from source](DESIGN.md#build-and-test)

zzh uses your OpenSSH client and uploads a small helper on first login.
Choose the download for your computer, not the server.
The client carries [26 helpers](DESIGN.md#platform-evidence) and sends only the one your host needs.
No root, extra ports or server setup.
Keep the terminal open and use a known host that accepts key login without a prompt.

To keep typing `ssh`, use `alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash.
Pipes, forwarding, shared connections and ordinary remote commands use plain OpenSSH without recovery.
After about 30 minutes offline the helper closes the remote terminal.

[Recovery limits and exceptions](DESIGN.md#keep-typing-ssh) · [MIT](LICENSE)
