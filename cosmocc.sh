#!/bin/sh
# Private toolchain, not a system install. Only the build tools become native ELF.
set -eu
version=5.1.0
sha=5b315854a1700760dbb9bd4b0278e924b55cbc368d233cce429c7e6d0ea2ca69
# Zig can rerun this step in an existing output directory. Never prompt,
# expose half-converted tools to a second build, or refetch a complete tree.
mkdir -p "$1"
exec 3<"$1"
flock 3
[ ! -f "$1/.ready" ] || exit 0
zip=$(mktemp)
trap 'rm -f "$zip"' EXIT
curl -fsSL --retry 2 "https://github.com/jart/cosmopolitan/releases/download/$version/cosmocc-$version.zip" -o "$zip"
printf '%s  %s\n' "$sha" "$zip" | sha256sum -c --status -
unzip -oq "$zip" -d "$1"
cd "$1"
# Wine's MZ binfmt handler wins over shell fallback on some Linux hosts.
find bin libexec -type f -executable ! -name assimilate -exec sh -ec '
    for f do
        if [ "$(head -c 2 "$f")" = MZ ]; then
            bin/ape-x86_64.elf bin/assimilate -ce "$f"
        fi
    done
' sh {} +
: >.ready
