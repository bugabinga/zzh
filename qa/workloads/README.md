# zzh live-terminal workload fixtures

Interactive full-screen workloads for zzh on x86-64 Arch Linux with a readable pacman keyring.
Fixture files land in OS temp
(`$ZZH_QA_ROOT`, default `${TMPDIR:-/tmp}/zzh-qa-workloads`); nothing is installed system-wide,
no sudo, no user files, no repo files.

```sh
sh qa/workloads/provision.sh          # fetch + verify + extract + check startup (idempotent)
sh qa/workloads/run-vim.sh            # editor, alt screen, cursor addressing, syntax colours
sh qa/workloads/run-htop.sh           # full redraw ~1 Hz, mouse/keypad modes
sh qa/workloads/run-doom.sh           # doom-ascii + Freedoom, no audio path
sh qa/workloads/cleanup.sh            # rm -rf the fixture root
```

Provenance:

| fixture | source | verification |
|---|---|---|
| `vim`, `vim-runtime`, `htop` | distro repo via `pacman -Sp` URL | detached `.sig` + system pacman keyring (`Good signature`) |
| `doom-ascii` 0.3.1 | upstream GitHub release zip, prebuilt static x86-64 | pinned SHA-256 from the AUR `doom_ascii-bin` PKGBUILD (maintainer-pinned, not upstream-signed) |
| `freedoom1.wad` 0.13.0 | upstream Freedoom release | SHA-256 from upstream `freedoom-0.13.0-CHECKSUM` (that file is PGP-signed; its key is not in the pacman keyring, so the signature itself is not checked here) |

Extra doom args are forwarded, e.g. `sh qa/workloads/run-doom.sh -nograd -chars block -scaling 4`.
The engine reads/writes `.default.cfg` and savegames in `$ZZH_QA_ROOT/doom`.
