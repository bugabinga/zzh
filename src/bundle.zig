//! The bootstrap is shell syntax. Only image hashes, lengths, a random hex ID
//! and the start/resume verb vary. The user's command travels as binary data.
const std = @import("std");
pub const data = @embedFile("owner.gz");

pub fn hash() [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn script(buf: []u8, image: [64]u8, id: [32]u8, resuming: bool) ![:0]const u8 {
    var out = std.Io.Writer.fixed(buf);
    try out.writeAll("exec sh -c 'set -eu; skip() { echo ZZH1:skip; exit 0; }; ");
    try out.writeAll("case $(uname -m) in x86_64|amd64|arm64|aarch64) :;; *) skip;; esac; ");
    try out.print("f=h-{s}; n={d}; ", .{ image, data.len });
    try out.writeAll(
        "for u in head wc gzip stat id chmod mv; do command -v $u >/dev/null || skip; done; " ++
            "export ZZH_UMASK=$(umask); umask 077; d=\"$HOME/.cache/zzh\"; " ++
            "mkdir -p \"$d\" 2>/dev/null || skip; if test -L \"$d\"; then skip; fi; cd \"$d\" || skip; " ++
            "mode=$(stat -c %u:%a . 2>/dev/null || stat -f %u:%Lp .) || skip; " ++
            "test \"$mode\" = \"$(id -u):700\" || skip; test -w . || skip; " ++
            "if test \"${TMPDIR+x}\"; then export ZZH_TMPDIR=\"$TMPDIR\"; else unset ZZH_TMPDIR; fi; " ++
            "export TMPDIR=\"$PWD\"; if test -x \"$f\"; then :; else " ++
            "echo ZZH1:send; t=incoming-$$; trap \"rm -f $t $t.gz; echo ZZH1:skip\" EXIT; " ++
            "head -c $n >$t.gz; test $(wc -c <$t.gz) -eq $n; " ++
            "gzip -dc $t.gz >$t; chmod 700 $t; test -x $t; mv -f $t \"$f\"; rm -f $t.gz; trap - EXIT; fi; set -- ",
    );
    try out.writeAll(if (resuming) "resume " else "start ");
    try out.writeAll(&id);
    try out.writeAll("; exec /bin/sh \"$PWD/$f\" \"$@\"'");
    try out.writeByte(0);
    return buf[0 .. out.end - 1 :0];
}
