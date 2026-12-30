#!/bin/sh
# zzh live-terminal QA fixtures: vim + htop + terminal DOOM, provisioned into OS temp.
# No sudo, no system changes, no user files touched. Idempotent.
set -eu

ROOT=${ZZH_QA_ROOT:-${TMPDIR:-/tmp}/zzh-qa-workloads}
case "$ROOT" in /*/zzh-qa-workloads) ;; *) exit 2 ;; esac
case "$ROOT" in *[!a-zA-Z0-9_./-]*) exit 2 ;; esac
umask 077
if mkdir -m 700 "$ROOT" 2>/dev/null; then : >"$ROOT/.fixture"; fi
[ ! -L "$ROOT" ] && [ "$(stat -c %u:%a "$ROOT")" = "$(id -u):700" ] && [ -f "$ROOT/.fixture" ] || {
  echo "Missing or unsafe fixture directory: $ROOT" >&2; exit 2
}
DL=$ROOT/dl
FS=$ROOT/root
GPGHOME=$ROOT/gnupg
DOOMDIR=$ROOT/doom
DOOM_ZIP_URL=https://github.com/wojciech-graj/doom-ascii/releases/download/0.3.1/doom-ascii-0.3.1-x86_64-linux.zip
# sha256 as published in the AUR doom_ascii-bin 0.3.1-1 PKGBUILD (maintainer-pinned, not upstream-signed).
DOOM_ZIP_SHA=1dfb81d3b86ab42738f6c93eb7293001945a04a0185b9d2df0832d5162d95102
FREE_URL=https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip
FREE_SHA=3f9b264f3e3ce503b4fb7f6bdcb1f419d93c7b546f4df3e874dd878db9688f59
PKGS="vim vim-runtime htop"

mkdir -p "$DL" "$FS" "$GPGHOME" "$DOOMDIR" "$ROOT/config/htop" "$ROOT/scratch"
chmod 700 "$GPGHOME"

say() { printf '%s\n' "$*"; }
fail() {
  printf 'BLOCKER: %s\n' "$*" >&2; exit 1
}

# --- distro packages: pacman-resolved URL + detached .sig checked against the system keyring ---
KEYRING=/etc/pacman.d/gnupg/pubring.kbx
[ -r "$KEYRING" ] || fail "cannot read $KEYRING (cannot verify distro packages without sudo)"
gpgv_keyring() {
  LC_ALL=C gpg --homedir "$GPGHOME" --batch --no-default-keyring --keyring "$KEYRING" --verify "$1" "$2" 2>"$3"
}

for p in $PKGS; do
  if [ -x "$FS/usr/bin/$p" ] || [ -f "$FS/.stamp-$p" ]; then
    say "have $p"; continue
  fi
  url=$(pacman -Sp --print-format '%n %l' "$p" | sed 's/\\n$//' | awk -v n="$p" '$1==n{print $2; exit}')
  [ -n "$url" ] || fail "pacman cannot resolve $p"
  case $url in https://*) ;; *) fail "non-https url for $p: $url" ;; esac
  case ${url##*/} in
  "$p"-*) ;;
  *) fail "pacman resolved $p to an unexpected file: ${url##*/}" ;;
  esac
  say "fetch $p <- $url"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$DL/$p.pkg.tar.zst" "$url"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$DL/$p.pkg.tar.zst.sig" "$url.sig"
  if ! gpgv_keyring "$DL/$p.pkg.tar.zst.sig" "$DL/$p.pkg.tar.zst" "$ROOT/log-$p.gpg" ||
    ! grep -q 'Good signature' "$ROOT/log-$p.gpg"; then
    fail "signature check failed for $p (see $ROOT/log-$p.gpg)"
  fi
  bsdtar -xpf "$DL/$p.pkg.tar.zst" -C "$FS"
  : >"$FS/.stamp-$p"
done

# --- terminal DOOM engine: doom-ascii (doomgeneric port, GPL-2.0-or-later, no sound) ---
if [ ! -x "$DOOMDIR/doom-ascii" ]; then
  say "fetch doom-ascii 0.3.1 (prebuilt x86_64 linux)"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$DL/doom-ascii.zip" "$DOOM_ZIP_URL"
  got=$(sha256sum "$DL/doom-ascii.zip" | cut -d' ' -f1)
  [ "$got" = "$DOOM_ZIP_SHA" ] || fail "doom-ascii sha256 mismatch: $got"
  unzip -o -q "$DL/doom-ascii.zip" -d "$DOOMDIR"
  chmod +x "$DOOMDIR/doom-ascii" 2>/dev/null || true
fi

# --- Freedoom WAD (BSD-licensed assets, upstream release + its own CHECKSUM file) ---
if [ ! -f "$DOOMDIR/freedoom1.wad" ]; then
  say "fetch freedoom 0.13.0"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$DL/freedoom.zip" "$FREE_URL"
  want=$FREE_SHA
  got=$(sha256sum "$DL/freedoom.zip" | cut -d' ' -f1)
  [ -n "$want" ] && [ "$want" = "$got" ] || fail "freedoom checksum mismatch (want '$want' got '$got')"
  unzip -o -j -q "$DL/freedoom.zip" '*/freedoom1.wad' -d "$DOOMDIR"
fi

# --- fixtures for the tools themselves (all inside $ROOT) ---
[ -f "$ROOT/vimrc" ] || cat >"$ROOT/vimrc" <<'EOF'
set nocompatible
set number ruler laststatus=2 showcmd
set scrolloff=3
syntax on
silent! colorscheme habamax
set statusline=%f\ %y\ %=%l:%c\ %P
EOF
[ -f "$ROOT/scratch/notes.txt" ] || printf 'zzh qa fixture\nline %s\n' 1 2 3 4 5 6 7 8 9 10 >"$ROOT/scratch/notes.txt"
[ -f "$ROOT/config/htop/htoprc" ] || cat >"$ROOT/config/htop/htoprc" <<'EOF'
fields=0 48 17 18 38 39 40 2 46 47 49 1
sort_key=46
sort_direction=-1
hide_threads=0
highlight_megabytes=1
tree_view=0
EOF
cat >"$ROOT/env.sh" <<EOF
export ZZH_QA_ROOT='$ROOT'
export PATH="$FS/usr/bin:\$PATH"
export LD_LIBRARY_PATH='$FS/usr/lib'
export VIMRUNTIME='$FS/usr/share/vim/vim92'
export XDG_CONFIG_HOME='$ROOT/config'
export DOOM_ASCII='$DOOMDIR/doom-ascii'
export FREEDOOM_WAD='$DOOMDIR/freedoom1.wad'
EOF

# --- evidence that each executable actually starts ---
say "--- startup ---"
VIMRUNTIME=$FS/usr/share/vim/vim92 "$FS/usr/bin/vim" --version | head -1 || fail "vim does not start"
LD_LIBRARY_PATH=$FS/usr/lib "$FS/usr/bin/htop" --version | head -1 || fail "htop does not start"
if command -v script >/dev/null 2>&1; then
  # 4 s on a real PTY: a still-running engine (exit 124) that emitted frames counts as started.
  (cd "$DOOMDIR" && timeout 4 script -qec "./doom-ascii -iwad $DOOMDIR/freedoom1.wad" /dev/null \
    >"$ROOT/log-doom.startup" 2>&1) || true
  if grep -q "IWAD file .* not found\|No IWAD file" "$ROOT/log-doom.startup" ||
    [ ! -s "$ROOT/log-doom.startup" ]; then
    fail "doom-ascii did not start (see $ROOT/log-doom.startup)"
  fi
  say "doom-ascii started on freedoom1.wad (evidence: $ROOT/log-doom.startup, $(wc -c <"$ROOT/log-doom.startup") bytes)"
  # keep a small tail as evidence instead of megabytes of frames
  tail -c 4096 "$ROOT/log-doom.startup" >"$ROOT/log-doom.tail" && rm -f "$ROOT/log-doom.startup"
else
  say "no script(1): skipped PTY startup for doom-ascii"
fi
say "root=$ROOT"
say "next: . $ROOT/env.sh; then qa/workloads/run-{vim,htop,doom}.sh"
