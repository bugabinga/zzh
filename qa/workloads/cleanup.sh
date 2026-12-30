#!/bin/sh
# remove the fixture root. Refuses anything that is not a zzh-qa-workloads directory.
set -eu
ROOT=${ZZH_QA_ROOT:-${TMPDIR:-/tmp}/zzh-qa-workloads}
case "$ROOT" in /*/zzh-qa-workloads) ;; *) exit 2 ;; esac
case "$ROOT" in *[!a-zA-Z0-9_./-]*) exit 2 ;; esac
[ -e "$ROOT" ] || exit 0
[ ! -L "$ROOT" ] && [ "$(stat -c %u:%a "$ROOT")" = "$(id -u):700" ] && [ -f "$ROOT/.fixture" ] || {
  echo "Missing or unsafe fixture directory: $ROOT" >&2; exit 2
}
rm -rf -- "$ROOT"
