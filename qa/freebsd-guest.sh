#!/bin/bash
# Private FreeBSD amd64 guest for zzh runtime QA.
# Verified 2026-12-30: FreeBSD 15.2-RELEASE, QEMU 11.2.0 + libslirp, /dev/kvm 0666, no sudo.
# Network: user-mode slirp, SSH forwarded to 127.0.0.1 only. No host network changes, no public listener.
# Disk: base image read-only under a -snapshot overlay in WORK; every boot is a pristine first boot
# (new host key: the per-guest known_hosts is accepted once by this script, then pinned).
# Footprint: ≈636 MiB download, ≈2.5 GiB actual after sparse decompression. Official artifacts only.
#
# usage: qa/freebsd-guest.sh up | ssh CMD... | down
# env:   FREEBSD_RELEASE=15.2-RELEASE   PORT=2222
# state: $XDG_RUNTIME_DIR/zzh-freebsd-guest.state (WORK, TOKEN). `down` removes only a marked WORK dir.

set -euo pipefail
RELEASE=${FREEBSD_RELEASE:-15.2-RELEASE}
PORT=${PORT:-2222}
NAME="FreeBSD-$RELEASE-amd64-BASIC-CLOUDINIT-ufs.raw.xz"
BASE="https://download.freebsd.org/releases/VM-IMAGES/$RELEASE/amd64/Latest"
STATE="${XDG_RUNTIME_DIR:?private runtime directory required}/zzh-freebsd-guest.state"

need() { command -v "$1" >/dev/null || { echo "missing: $1" >&2; exit 1; }; }
state_get() { [ -f "$STATE" ] && sed -n "s/^$1=//p" "$STATE" | head -1; }
load_state() {
    WORK=$(state_get WORK); TOKEN=$(state_get TOKEN)
    [ -n "$WORK" ] && [ -n "$TOKEN" ] && [ -f "$WORK/.zzg-mark" ] && [ "$(cat "$WORK/.zzg-mark")" = "$TOKEN" ] \
        || { echo "no guest state; run: $0 up" >&2; exit 1; }
    [[ $WORK =~ ^/tmp/zzh-freebsd\.[A-Za-z0-9]{12}$ && -O $WORK && ! -L $WORK ]] || exit 1
    PORT=$(state_get PORT || echo "$PORT")
}
qemu_pid() { [ -f "$WORK/qemu.pid" ] && kill -0 "$(cat "$WORK/qemu.pid")" 2>/dev/null && cat "$WORK/qemu.pid"; }
qemu_ours() { [ -r "/proc/$1/cmdline" ] && grep -aFq -- "file=$WORK/freebsd.raw," "/proc/$1/cmdline"; }
port_busy() { [ -n "$(ss -Hltn "sport = :$PORT")" ]; }
guest_ssh() { # strict host pinning to the per-guest known_hosts; no user ssh config
    ssh -F /dev/null -T -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o "UserKnownHostsFile=$WORK/known_hosts" -o "StrictHostKeyChecking=$1" \
        -i "$WORK/id_throwaway" -p "$PORT" tester@127.0.0.1 "${@:2}"
}

up() {
    for b in curl xz dd sha256sum genisoimage mktemp qemu-system-x86_64 ssh-keygen python3 ss; do need "$b"; done
    [ -w /dev/kvm ] || { echo "/dev/kvm not writable" >&2; exit 1; }
    if [ -f "$STATE" ] && WORK=$(state_get WORK) && [ -n "$WORK" ] && pid=$(qemu_pid); then
        load_state; qemu_ours "$pid" || exit 1; echo "already running pid $pid ($WORK)"; wait_ssh; return
    fi
    port_busy && { echo "127.0.0.1:$PORT already listening" >&2; exit 1; }
    umask 077
    WORK=$(mktemp -d /tmp/zzh-freebsd.XXXXXXXXXXXX)
    TOKEN=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    printf '%s\n' "$TOKEN" > "$WORK/.zzg-mark"
    printf 'WORK=%s\nTOKEN=%s\nPORT=%s\n' "$WORK" "$TOKEN" "$PORT" > "$STATE"
    cd "$WORK"
    echo "download $NAME"
    curl -fsS --retry 4 --retry-all-errors --max-time 900 -o CHECKSUM.SHA256 "$BASE/CHECKSUM.SHA256"
    curl -fsS --retry 4 --retry-all-errors --max-time 900 -o "$NAME.part" "$BASE/$NAME"
    grep " ($NAME)" CHECKSUM.SHA256 | sed 's/.*) = //' > want.sha256
    got=$(sha256sum "$NAME.part" | cut -d' ' -f1)
    [ "$got" = "$(cat want.sha256)" ] || { echo "SHA256 mismatch: $got" >&2; exit 1; }
    mv "$NAME.part" "$NAME"
    xz -dc "$NAME" | dd of=freebsd.raw bs=4M conv=sparse status=none
    rm -f "$NAME"
    ssh-keygen -q -t ed25519 -N '' -C zzh-freebsd-throwaway -f id_throwaway
    PUB=$(cat id_throwaway.pub)
    # lock_passwd must be false: FreeBSD denies pubkey login for locked accounts.
    cat > user-data <<EOF
#cloud-config
hostname: zzh-fbsd
ssh_pwauth: false
disable_root: true
package_update: false
package_upgrade: false
users:
  - name: tester
    shell: /bin/sh
    lock_passwd: false
    ssh_authorized_keys:
      - $PUB
runcmd:
  - pw unlock tester || true
EOF
    printf 'instance-id: zzh-fbsd-%s\nlocal-hostname: zzh-fbsd\n' "$(date +%s)" > meta-data
    genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data
    : > known_hosts
    # Absolute paths: `down` identifies this guest's qemu by them in /proc/<pid>/cmdline.
    if ! TMPDIR="$WORK" qemu-system-x86_64 -machine q35 -accel kvm -cpu host -m 1024 -smp 2 \
        -drive "file=$WORK/freebsd.raw",format=raw,if=virtio,cache=unsafe \
        -drive "file=$WORK/seed.iso",format=raw,if=virtio,media=cdrom,readonly=on \
        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$PORT"-:22 -device virtio-net-pci,netdev=n0 \
        -display none -chardev "file,id=ser0,path=$WORK/serial.log" -serial chardev:ser0 \
        -monitor "unix:$WORK/mon.sock",server=on,wait=off \
        -snapshot -pidfile "$WORK/qemu.pid" -daemonize 2>"$WORK/qemu.err"; then
        grep -v atspi "$WORK/qemu.err" >&2; tail -5 "$WORK/serial.log" >&2 2>/dev/null; exit 1
    fi
    echo "qemu pid $(cat qemu.pid); waiting for ssh on 127.0.0.1:$PORT"
    wait_ssh
}

wait_ssh() {
    i=0
    until guest_ssh accept-new true 2>/dev/null; do
        i=$((i + 1)); [ "$i" -lt 40 ] || { echo "ssh did not come up; see $WORK/serial.log" >&2; exit 1; }
        sleep 3
    done
    echo "ready: WORK=$WORK PORT=$PORT"
}

down() {
    load_state
    if pid=$(qemu_pid); then
        if qemu_ours "$pid"; then
            printf 'quit\n' | python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.recv(4096); s.sendall(sys.stdin.buffer.read()); time.sleep(1)' "$WORK/mon.sock" || :
            i=0; while kill -0 "$pid" 2>/dev/null && [ $i -lt 20 ]; do i=$((i + 1)); sleep 0.5; done
            if kill -0 "$pid" 2>/dev/null; then kill -TERM "$pid"; sleep 3; fi
            kill -0 "$pid" 2>/dev/null && kill -KILL "$pid"
        else
            echo "pid $pid is alive but not this guest's qemu; not removing $WORK" >&2; exit 1
        fi
    fi
    [ "$(cat "$WORK/.zzg-mark")" = "$TOKEN" ] || { echo "marker mismatch; not removing $WORK" >&2; exit 1; }
    port_busy && { echo "127.0.0.1:$PORT still listening; not removing $WORK" >&2; exit 1; }
    rm -rf -- "$WORK" "$STATE"
    port_busy && { echo "127.0.0.1:$PORT still listening" >&2; exit 1; }
    echo "removed $WORK; 127.0.0.1:$PORT free"
}

case "${1:-}" in
    up) up ;;
    ssh) load_state; shift; exec ssh -F /dev/null -T -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o "UserKnownHostsFile=$WORK/known_hosts" -o StrictHostKeyChecking=yes -i "$WORK/id_throwaway" -p "$PORT" tester@127.0.0.1 "$@" ;;
    down) down ;;
    *) echo "usage: $0 up | ssh CMD... | down" >&2; exit 64 ;;
esac
