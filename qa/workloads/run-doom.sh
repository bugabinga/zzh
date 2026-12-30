#!/bin/sh
# real terminal DOOM engine (doom-ascii, a doomgeneric port) on Freedoom data. No audio path exists.
# Extra args are forwarded, e.g. -nograd, -chars block, -scaling 4.
set -eu
ROOT=${ZZH_QA_ROOT:-${TMPDIR:-/tmp}/zzh-qa-workloads}
case "$ROOT" in /*/zzh-qa-workloads) ;; *) exit 2 ;; esac
case "$ROOT" in *[!a-zA-Z0-9_./-]*) exit 2 ;; esac
[ ! -L "$ROOT" ] && [ "$(stat -c %u:%a "$ROOT")" = "$(id -u):700" ] && [ -f "$ROOT/.fixture" ] || {
  echo "Missing or unsafe fixture directory: $ROOT" >&2; exit 2
}
[ -f "$ROOT/env.sh" ] || {
  echo "run qa/workloads/provision.sh first" >&2; exit 2
}
# shellcheck source=/dev/null
. "$ROOT/env.sh"
cd "$ROOT/doom" || exit 2
exec ./doom-ascii -iwad "$FREEDOOM_WAD" "$@"
