# zzh

Run `zzh user@host` instead of `ssh user@host` to keep the same remote shell when your Wi-Fi drops.

![Two SSH connections separated by a Wi-Fi outage share one uninterrupted remote shell, PID 1545.](docs/connection.svg)

[Linux x86-64 client · v0.0.0 prerelease](https://github.com/bugabinga/zzh/releases/tag/v0.0.0) · [Try it](https://bugabinga.github.io/zzh/) · [Build from source](DESIGN.md#build-and-test)

zzh uses your OpenSSH client and uploads a small helper on first login.
Build from source for [additional, partly experimental remote platforms](DESIGN.md#platform-evidence).
The client carries the helpers and sends only the one your host needs.
No root, extra ports or server setup.
Keep the terminal open and use a known host that accepts key login without a prompt.

To keep typing `ssh`, use `alias ssh = zzh` in Nushell or `alias ssh=zzh` in Bash.
Pipes, forwarding, shared connections and ordinary remote commands use plain OpenSSH without recovery.
After about 30 minutes offline the helper closes the remote terminal.

[Recovery limits and exceptions](DESIGN.md#keep-typing-ssh) · [MIT](LICENSE)
