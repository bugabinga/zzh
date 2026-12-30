#!/bin/sh
# full-screen editor workload. Editable fixture lives under $ZZH_QA_ROOT, never in the repo.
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
exec "$ROOT/root/usr/bin/vim" -u "$ROOT/vimrc" "${1:-$ROOT/scratch/notes.txt}"
