#!/bin/sh
# Optional x86-64 Arch fixtures. Keep executables, state and saves in one private tree.
set -eu
umask 077
action=${1:-}
case $action in
  setup|clean|vim|htop|doom) shift ;;
  *) echo "usage: $0 setup | clean | vim | htop | doom [args...]" >&2; exit 64 ;;
esac
root=${ZZH_QA_ROOT:-${TMPDIR:-/tmp}/zzh-qa-workloads}
case $root in /*/zzh-qa-workloads) ;; *) exit 2 ;; esac
if [ "$action" = setup ] && mkdir -m 700 "$root" 2>/dev/null; then
  : >"$root/.fixture"
fi
if [ "$action" = clean ] && [ ! -e "$root" ]; then exit 0; fi
[ ! -L "$root" ] && [ "$(stat -c %u:%a "$root")" = "$(id -u):700" ] && [ -f "$root/.fixture" ] || {
  echo "Missing or unsafe fixture directory: $root" >&2; exit 2
}
cd "$root"
export HOME="$root" XDG_CONFIG_HOME="$root/config"
case $action in
  clean) rm -rf -- "$root"; exit ;;
  vim) exec usr/bin/vim -Nu NONE -i NONE -c 'set number ruler' notes.txt "$@" ;;
  htop) exec usr/bin/htop "$@" ;;
  doom) exec ./doom-ascii -iwad freedoom1.wad "$@" ;;
esac

fetch() {
  curl -fsSL --retry 2 --proto '=https' -o "$1" "$2"
  printf '%s  %s\n' "$3" "$1" | sha256sum -c -
}

# Use the local package database for both the URL and the expected digest.
# Verify the detached signature independently before extracting anything.
mkdir -p config gnupg
for pkg in vim vim-runtime htop; do
  spec=$(pacman -Sp --print-format '%n %h %l' "$pkg" | awk -v n="$pkg" '$1==n {print $2,$3}')
  url=${spec#* }
  case ${url##*/} in "$pkg"-*.pkg.tar.zst) ;; *) echo "Cannot resolve $pkg" >&2; exit 1 ;; esac
  fetch "$pkg.pkg" "$url" "${spec%% *}"
  curl -fsSL --retry 2 --proto '=https' -o "$pkg.sig" "$url.sig"
  gpg --homedir "$root/gnupg" --batch --no-default-keyring --keyring /etc/pacman.d/gnupg/pubring.kbx --verify "$pkg.sig" "$pkg.pkg"
  bsdtar -xf "$pkg.pkg" usr
  rm "$pkg.pkg" "$pkg.sig"
done

# Pins: doom_ascii-bin PKGBUILD and Freedoom's release CHECKSUM.
fetch doom.zip https://github.com/wojciech-graj/doom-ascii/releases/download/0.3.1/doom-ascii-0.3.1-x86_64-linux.zip \
  1dfb81d3b86ab42738f6c93eb7293001945a04a0185b9d2df0832d5162d95102
fetch wad.zip https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip \
  3f9b264f3e3ce503b4fb7f6bdcb1f419d93c7b546f4df3e874dd878db9688f59
unzip -oq doom.zip doom-ascii
unzip -ojq wad.zip '*/freedoom1.wad'
chmod 700 doom-ascii
rm doom.zip wad.zip
usr/bin/vim --version >/dev/null
usr/bin/htop --version
printf 'Fixtures ready in %s\n' "$root"
