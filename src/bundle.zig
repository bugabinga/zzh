//! One source, compiled for each supported remote ABI. Only one gzip stream
//! crosses SSH. The user command is never interpolated into shell syntax.
const std = @import("std");
const Target = struct { std.Target.Os.Tag, std.Target.Cpu.Arch, []const u8 };

// Linux: ELF class, byte order and both bytes of e_machine from the actual
// userland. uname alone confuses 32-bit userspace and opposite-endian MIPS.
pub const targets = [_]Target{
    .{ .linux, .x86_64, "2:1:62:0" },
    .{ .linux, .x86, "1:1:3:0" },
    .{ .linux, .aarch64, "2:1:183:0" },
    .{ .linux, .aarch64_be, "2:2:0:183" },
    .{ .linux, .arm, "1:1:40:0" },
    .{ .linux, .armeb, "1:2:0:40" },
    .{ .linux, .riscv32, "1:1:243:0" },
    .{ .linux, .riscv64, "2:1:243:0" },
    .{ .linux, .mips, "1:2:0:8" },
    .{ .linux, .mipsel, "1:1:8:0" },
    .{ .linux, .mips64, "2:2:0:8" },
    .{ .linux, .mips64el, "2:1:8:0" },
    .{ .linux, .powerpc, "1:2:0:20" },
    .{ .linux, .powerpc64, "2:2:0:21" },
    .{ .linux, .powerpc64le, "2:1:21:0" },
    .{ .linux, .s390x, "2:2:0:22" },
    .{ .linux, .loongarch64, "2:1:2:1" },
    .{ .linux, .hexagon, "1:1:164:0" },
    .{ .freebsd, .x86_64, "FreeBSD:amd64" },
    .{ .freebsd, .aarch64, "FreeBSD:arm64|FreeBSD:aarch64" },
    .{ .macos, .x86_64, "Darwin:x86_64" },
    .{ .macos, .aarch64, "Darwin:arm64" },
    .{ .netbsd, .x86_64, "NetBSD:x86_64|NetBSD:amd64" },
    .{ .netbsd, .aarch64, "NetBSD:aarch64" },
    .{ .openbsd, .x86_64, "OpenBSD:amd64" },
    .{ .openbsd, .aarch64, "OpenBSD:arm64" },
};

pub const Image = struct {
    pattern: []const u8,
    data: []const u8,

    // Names a version in a private directory. Not a security boundary.
    fn version(self: Image) u64 {
        return std.hash.Wyhash.hash(0, self.data);
    }
};
const images = blk: {
    var result: [targets.len]Image = undefined;
    var total: usize = 0;
    for (targets, 0..) |target, i| {
        const data = @embedFile(std.fmt.comptimePrint("owner{d}.gz", .{i}));
        total += data.len;
        result[i] = .{ .pattern = target[2], .data = data };
    }
    if (total >= 2_000_000) @compileError("remote helpers exceed the 2 MB budget");
    break :blk result;
};

pub fn requested(marker: []const u8) ?[]const u8 {
    const image = indexed(marker, "ZZH1:up") orelse return null;
    return image.data;
}
// The helper this host runs. Null until the first script announces it.
pub fn announced(marker: []const u8) ?*const Image {
    return indexed(marker, "ZZH1:go");
}
fn indexed(marker: []const u8, prefix: []const u8) ?*const Image {
    const digits = std.mem.cutPrefix(u8, std.mem.cutSuffix(u8, marker, "\n") orelse return null, prefix) orelse return null;
    if (digits.len != 2 or !std.ascii.isDigit(digits[0])) return null;
    const i = std.fmt.parseInt(usize, digits, 10) catch return null;
    return if (i < images.len) &images[i] else null;
}

// A reconnect skips every check the first login already made.
pub fn script(buf: []u8, id: []const u8, resuming: bool, known: ?*const Image, offer: bool) ![:0]const u8 {
    var out = std.Io.Writer.fixed(buf);
    // Our bytes must pass the ssh server's terminal untouched.
    try out.writeAll("exec sh -c 'if test -t 0 && ! stty raw -echo; then echo ZZH1:skip; exit; fi; ");
    if (known) |image| {
        try out.print("cd \"$HOME/.cache/zzh\" && f=h-{x:0>16} && test -x $f || {{ echo ZZH1:skip; exit; }}; ", .{image.version()});
    } else try prepare(&out);
    // Name abandoned sessions and let the client pick one. Its owner decides
    // whether we get it; if not, carry on with a new shell.
    if (offer) try out.print("n=; for s in {s}; do if test -S \"$s\" && \"./$f\" ask \"$s\"; then n=1; fi; done; " ++
        "if test \"$n\"; then echo ZZH1:pick; read -r s; if test \"$s\" && \"./$f\" adopt \"$s\" {s}; then exit; fi; fi; ", .{ "????????????????????????????????", id });
    try out.print("exec \"$PWD/$f\" {s} {s}'\x00", .{ if (resuming) "resume" else "start", id });
    return buf[0 .. out.end - 1 :0];
}

// A warm start needs no extra round trip.
fn prepare(out: *std.Io.Writer) !void {
    try out.writeAll("set -eu; skip() { echo ZZH1:skip; exit 0; }; " ++
        "os=$(uname -s) || skip; case $os in " ++
        "Linux) set -- $(od -An -N20 -tu1 /bin/sh 2>/dev/null); test $# = 20 || skip; abi=$5:$6:${19}:${20};; " ++
        "NetBSD) abi=$os:$(uname -p);; *) abi=$os:$(uname -m);; esac; case $abi in ");
    for (&images, 0..) |*image, i| {
        try out.print("{s}) f=h-{x:0>16}; n={d}; u={d:0>2};; ", .{ image.pattern, image.version(), image.data.len, i });
    }
    try out.writeAll("*) skip;; esac; " ++
        "for utool in dd wc gzip stat id chmod mv; do command -v $utool >/dev/null || skip; done; " ++
        "export ZZH_UMASK=$(umask); umask 077; d=\"$HOME/.cache/zzh\"; " ++
        "mkdir -p \"$d\" 2>/dev/null || skip; if test -L \"$d\"; then skip; fi; cd \"$d\" || skip; " ++
        "mode=$(stat -c %u:%a . 2>/dev/null || stat -f %u:%Lp .) || skip; " ++
        "test \"$mode\" = \"$(id -u):700\" || skip; test -w . || skip; " ++
        "if test \"${TMPDIR+x}\"; then export ZZH_TMPDIR=\"$TMPDIR\"; else unset ZZH_TMPDIR; fi; " ++
        "export TMPDIR=\"$PWD\"; probe() { test \"$(./$1 probe 2>/dev/null)\" = zzh; }; " ++
        "if ! probe $f; then " ++
        "echo ZZH1:up$u; t=incoming-$$; trap \"rm -f $t $t.gz; echo ZZH1:skip\" EXIT; " ++
        // OpenBSD head has no -c. dd must count bytes, not short pipe reads.
        "if head -c 0 </dev/null 2>/dev/null; then head -c $n; else dd bs=1 count=$n 2>/dev/null; fi >$t.gz; " ++
        "test $(wc -c <$t.gz) -eq $n; " ++
        "gzip -dc $t.gz >$t; chmod 700 $t; probe $t; mv -f $t \"$f\"; rm -f $t.gz; trap - EXIT; fi; echo ZZH1:go$u; ");
}
