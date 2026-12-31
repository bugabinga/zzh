"""Random ssh configs: does zzh keep their meaning? ssh -G is the judge."""

import os
import pty
import random
import shutil
import subprocess as sp
import sys
import tempfile
from collections import Counter
from pathlib import Path

from live import BIN

SSH = shutil.which("ssh")
# Settings zzh pins for its own connection. Everything else must survive.
PINNED = {
    *("remotecommand", "controlpath", "controlmaster", "controlpersist"),
    *("requesttty", "escapechar", "serveraliveinterval", "serveralivecountmax"),
}
# A reconnect would break or repeat these: README, known limitations. zzh must
# step aside for them, and for nothing else.
UNSAFE = {
    "forwardagent": lambda v: v != "no",
    "sessiontype": lambda v: v != "default",
    "channeltimeout": lambda v: v != "none",
    "updatehostkeys": lambda v: v == "ask",
    "tunnel": lambda v: v not in ("no", "false"),
    "escapechar": lambda v: v not in ("~", "none"),
    "requesttty": lambda v: v in ("no", "false"),
    "userknownhostsfile": lambda v: v in ("/dev/null", "none"),
    **dict.fromkeys(
        (
            "forwardx11",
            "stdinnull",
            "forkafterauthentication",
            "gssapidelegatecredentials",
        ),
        lambda v: v == "yes",
    ),
    **dict.fromkeys(
        ["remotecommand", "localcommand", "remoteforward"],
        lambda v: v != "none",
    ),
}
FLAG = ["yes", "no"]
VALUES = {
    "User": ["me", "root", "git", "a.b-c", '"with space"', "%u"],
    "HostName": ["10.0.0.1", "::1", "example.com", "%h.example.com", "UPPER.example"],
    "Port": ["22", "2222", "65535"],
    "IdentityFile": ["~/.ssh/k", '"/a b/k"', "%d/%r", "none"],
    "IdentityAgent": ["none", "/run/agent", "SSH_AUTH_SOCK", "$FOO"],
    "ProxyJump": ["j", "u@j:22,k", "none"],
    "ProxyCommand": ["nc %h %p", 'sh -c "echo a  b"', "none"],
    "ForwardAgent": [*FLAG, "/run/a", "$SSH_AUTH_SOCK"],
    "LocalForward": ["8080 h:80", "/tmp/s h:80", "[::1]:1 h:2"],
    "RemoteForward": ["1080", "8080 h:80"],
    "DynamicForward": ["1080", "*:1080"],
    "ControlMaster": [*FLAG, "auto", "ask"],
    "ControlPath": ["none", "~/.ssh/%C", "/tmp/a b"],
    "ControlPersist": [*FLAG, "10m"],
    "RemoteCommand": ["none", "tmux new -A", "echo '%n'"],
    "LocalCommand": ["none", "true"],
    "SessionType": ["none", "subsystem", "default"],
    "RequestTTY": [*FLAG, "force", "auto"],
    "EscapeChar": ["none", "~", "^A", "%"],
    "UserKnownHostsFile": ["/dev/null", "none", "~/k1 ~/k2", '"/a b"'],
    "StrictHostKeyChecking": [*FLAG, "ask", "accept-new", "off"],
    "SendEnv": ["LANG LC_*", "-LC_*", "FOO"],
    "SetEnv": ["FOO=1", 'FOO="a b" BAR=2'],
    "ServerAliveInterval": ["0", "60"],
    "LogLevel": ["QUIET", "DEBUG3", "INFO"],
    "IPQoS": ["none", "lowdelay throughput"],
    "Ciphers": ["+aes128-ctr", "^aes256-ctr"],
    "Tunnel": ["no", "yes", "ethernet"],
    "GSSAPIDelegateCredentials": FLAG,
    "ChannelTimeout": ["none", "session=5m", "global=1h"],
    "AddressFamily": ["any", "inet", "inet6"],
    "BindAddress": ["::1", "10.0.0.2"],
    "BindInterface": ["eth0"],
    "CanonicalDomains": ["example.com example.org"],
    "CanonicalizeHostname": ["no"],  # anything else asks the real DNS
    "CanonicalizeMaxDots": ["0", "2"],
    "CanonicalizePermittedCNAMEs": ["none"],  # same
    "CASignatureAlgorithms": ["ssh-ed25519"],
    "CertificateFile": ["~/.ssh/k-cert.pub", "none"],
    "ConnectionAttempts": ["1", "3"],
    "ConnectTimeout": ["none", "30"],
    "FingerprintHash": ["md5", "sha256"],
    "ForwardX11Timeout": ["0", "20m"],
    "GlobalKnownHostsFile": ["/etc/a /etc/b", "none"],
    "HostbasedAcceptedAlgorithms": ["ssh-ed25519"],
    "HostKeyAlgorithms": ["ssh-ed25519", "-ssh-rsa"],
    "HostKeyAlias": ["alias", '"with space"'],
    "IgnoreUnknown": ["UseKeychain,Foo*"],
    "KbdInteractiveDevices": ["pam"],
    "KexAlgorithms": ["curve25519-sha256"],
    "KnownHostsCommand": ["none", "/bin/cat /k %H"],
    "LogVerbose": ["kex.c:*"],
    "MACs": ["hmac-sha2-256"],
    "NumberOfPasswordPrompts": ["0", "1"],
    "ObscureKeystrokeTiming": [*FLAG, "interval:80"],
    "PermitRemoteOpen": ["any", "none", "h:1"],
    "PKCS11Provider": ["none", "/lib/p.so"],
    "PreferredAuthentications": ["publickey,password"],
    "PubkeyAcceptedAlgorithms": ["ssh-ed25519"],
    "PubkeyAuthentication": [*FLAG, "unbound", "host-bound"],
    "RefuseConnection": ['"not today"'],
    "RekeyLimit": ["1G 1h", "default none"],
    "RequiredRSASize": ["3072"],
    "RevokedHostKeys": ["~/.ssh/revoked"],
    "SecurityKeyProvider": ["internal"],
    "ServerAliveCountMax": ["1", "9"],
    "StreamLocalBindMask": ["0177"],
    "SyslogFacility": ["USER", "AUTH"],
    "Tag": ["work"],
    "TunnelDevice": ["any:any", "1:2"],
    "UpdateHostKeys": [*FLAG, "ask"],
    "VerifyHostKeyDNS": [*FLAG, "ask"],
    "VersionAddendum": ["none", "hello there"],
    "WarnWeakCrypto": [*FLAG, "no-pq-kex"],
    "XAuthLocation": ["/usr/bin/xauth"],
    # Vendor patches: Debian, Apple.
    "GSSAPIKexAlgorithms": ["gss-group14-sha256-"],
    "UseKeychain": FLAG,
    "AppleMultiPath": FLAG,
    "NoHostAuthenticationForProxyCommand": FLAG,
    "AddKeysToAgent": [*FLAG, "ask", "1h"],
    **dict.fromkeys(
        [
            "ForwardX11",
            "StdinNull",
            "ForkAfterAuthentication",
            "Compression",
            "BatchMode",
            "IdentitiesOnly",
            "PermitLocalCommand",
            "GSSAPIAuthentication",
            "VisualHostKey",
            "HashKnownHosts",
            "TCPKeepAlive",
            "GSSAPIKeyExchange",
            "GSSAPIRenewalForcesRekey",
            "GSSAPITrustDns",
            "CanonicalizeFallbackLocal",
            "CheckHostIP",
            "ClearAllForwardings",
            "EnableEscapeCommandline",
            "EnableSSHKeysign",
            "ExitOnForwardFailure",
            "ForwardX11Trusted",
            "GatewayPorts",
            "HostbasedAuthentication",
            "KbdInteractiveAuthentication",
            "NoHostAuthenticationForLocalhost",
            "PasswordAuthentication",
            "ProxyUseFdpass",
            "StreamLocalBindUnlink",
        ],
        FLAG,
    ),
}


def options(r, name):
    value = r.choice(VALUES[name])
    name = r.choice([name, name.lower(), name.upper()])
    return r.choice([f"{name} {value}", f"{name}={value}", f"  {name}   =  {value} "])


def generate(r):
    lines = []
    for _ in range(r.randrange(4)):
        lines.append(
            r.choice(
                [
                    "Host target",
                    "Host *",
                    "Host !target *",
                    "Host other",
                    "Host t?rget x",
                ]
                + ["Match all", "Match originalhost target", "Match exec true"]
                + ["Match user me", "# comment", "", "Include missing-*"]
            )
        )
        lines += [options(r, r.choice([*VALUES])) for _ in range(r.randrange(4))]
    args = []
    for _ in range(r.randrange(4)):
        args += r.choice(
            [["-p", "2200"], ["-p2201"], ["-l", "me"], ["-C"], ["-4"], ["-q"], ["-t"]]
            + [["-tt"], ["-J", "j"], ["-i", "/a b"], ["-Cq"], ["-A"], ["-a"], ["-x"]]
            + [
                ["-e", "none"],
                ["-enone"],
                ["-e", "^B"],
                ["-L", "1:h:1"],
                ["-D", "1080"],
                ["-R", "1080"],
                ["-T"],
                ["-v"],
                ["-N"],
            ]
            + [
                ["-o", options(r, r.choice([*VALUES])).strip()],
                ["-4p2202"],
                ["-b", "::1"],
            ]
        )
    target = r.choice(["target"] * 4 + ["me@target", "ssh://me@target:23", "-- target"])
    command = r.choice([[]] * 3 + [["echo", "a  b"], ["-p", "1"]])
    return lines, args + target.split() + command


def meaning(args):
    out = sp.run([SSH, "-G", *args], capture_output=True, check=False)
    if out.returncode:
        return None
    pairs = [line.partition(" ") for line in out.stdout.decode().splitlines()]
    return [(key, value) for key, _, value in pairs]


def reason(args, settings):
    """What justifies plain ssh. Judged from ssh's view, not zzh's."""
    if settings is None:
        return "ssh rejects it"
    for key, value in settings:
        if key in UNSAFE and UNSAFE[key](value):
            return key
    at = next((i for i, arg in enumerate(args) if "target" in arg), None)
    if at is None:
        return "no host"
    # Not worth telling "-A" from "-A -a", or "-e ^B" from "-e none -e ^B".
    if switches := {"-A", "-R", "-N", "-T", "-v", "^B"} & {*args[:at]}:
        return min(switches)
    command = args[at + 1 :]
    if command and (command[0].startswith("-") or not {"-t", "-tt"} & {*args[:at]}):
        return "command without terminal"
    return None


def verdict(d, tty, lines, args):
    (d / "cfg").write_text("\n".join(lines) + "\n")
    (d / "call").unlink(missing_ok=True)
    args = ["-F", str(d / "cfg"), *args]
    env = {**os.environ, "PATH": f"{d}:{os.environ['PATH']}"}
    wanted = meaning(args)
    done = sp.run(
        [BIN, *args],
        check=False,
        stdin=tty,
        stdout=tty,
        stderr=sp.DEVNULL,
        env=env,
        timeout=20,
    )
    call = (d / "call").read_bytes().split(b"\0")[:-1]
    call = [arg.decode() for arg in call]
    if done.returncode != 7:
        return f"exit status {done.returncode}, ssh returned 7"
    if not call or "ZZH1" not in call[-1]:
        if call != args:
            return f"plain ssh got other arguments: {call}"
        why = reason(args, wanted)
        return f"plain: {why}" if why else "stepped aside without a reason"
    got = meaning(call[:-1])
    if wanted is None or got is None:
        return "took over a login that ssh rejects"
    if why := reason(args, wanted):
        return f"took over despite {why}"
    # From the usual log level zzh goes one up, to learn the server's address. It
    # hides what that adds. Whoever chose a level keeps it.
    if ("loglevel", "INFO") in wanted:
        got = [("loglevel", "INFO") if p == ("loglevel", "VERBOSE") else p for p in got]
    keep = [[p for p in side if p[0] not in PINNED] for side in (wanted, got)]
    if keep[0] != keep[1]:
        return f"changed {set(keep[0]) ^ set(keep[1])}"
    return "reconnects"


def fine(result):
    return result == "reconnects" or result.startswith("plain: ")


def shrink(judge, result, lines, args):
    # Drop whatever does not matter, so that a report fits on a screen.
    for parts in (lines, args):
        i = 0
        while i < len(parts):
            part = parts.pop(i)
            if judge(lines, args) != result:
                parts.insert(i, part)
                i += 1


def main(count, seed):
    master, tty = pty.openpty()
    with tempfile.TemporaryDirectory(prefix="zzh-configs-") as tmp:
        d = Path(tmp)
        (d / "ssh").write_text(
            f'#!/bin/sh\nfor a; do test "$a" = -G && exec {SSH} "$@"; done\n'
            f"printf '%s\\0' \"$@\" >{d}/call\nexit 7\n"
        )
        (d / "ssh").chmod(0o700)

        def judge(lines, args):
            os.set_blocking(master, False)
            try:
                while os.read(master, 65536):
                    pass
            except BlockingIOError:
                pass
            return verdict(d, tty, lines, args)

        os.environ["HOME"] = str(d)
        # A new ssh may bring settings that a reconnect breaks. Decide each one.
        known = {name.lower() for name in VALUES} | {"host"}
        new = {key.lower() for key, _ in meaning(["-F", "none", "target"])} - known
        if new:
            sys.exit(f"ssh knows settings this test does not: {', '.join(sorted(new))}")
        # Versions and vendors differ. Do not waste cases on what this ssh rejects.
        for name in [*VALUES]:
            if (
                meaning(["-F", "none", "-o", f"{name}={VALUES[name][-1]}", "target"])
                is None
            ):
                del VALUES[name]
        seen = Counter()
        for i in range(count):
            lines, args = generate(random.Random(f"{seed}-{i}"))
            result = judge(lines, args)
            if not fine(result):
                shrink(judge, result, lines, args)
                config = "\n".join(lines)
                sys.exit(f"seed {seed}-{i}: {result}\nssh {args}\n{config}")
            seen[result] += 1
    print(
        f"{len(VALUES)} settings of this ssh, {count} configs, {seen.pop('reconnects')} reconnect. Plain ssh because of:"
    )
    print("  " + ", ".join(f"{key[7:]} {n}" for key, n in seen.most_common()))


if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 300, os.getenv("ZZH_SEED", "0"))
