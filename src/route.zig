//! Routing policy: recognize the interactive OpenSSH subset zzh transports.
//! Not a validator; on any ambiguity OpenSSH gets the original, untouched argv.
//! No OS dependencies: callers own argv, exec and the `ssh -G` stream.
const std = @import("std");
const mem = std.mem;
const windows = @import("builtin").os.tag == .windows;
const testing = std.testing;

pub const Arg = [*:0]const u8;
pub const max_options = 100;
pub const transport_args = max_options + 16;

fn eq(arg: Arg, text: []const u8) bool {
    return mem.eql(u8, mem.span(arg), text);
}

fn among(text: []const u8, set: []const []const u8) bool {
    for (set) |s| if (mem.eql(u8, text, s)) return true;
    return false;
}

pub const Route = struct {
    host: Arg,
    command: []const u8,
    options: [max_options]Arg,
    count: usize,

    // OpenSSH uses the first value per setting: transport requirements precede
    // user options; noninteractive pinned retries are forced only on resume.
    pub fn transport(self: *const Route, out: *[transport_args]?Arg, exe: Arg, script: Arg, resuming: bool) usize {
        var n: usize = 0;
        emit(out, &n, &.{ exe, "-T", "-e", "none", "-oRemoteCommand=none" });
        // Windows OpenSSH rejects multiplexing options.
        if (!windows) emit(out, &n, &.{ "-oControlPath=none", "-oControlMaster=no" });
        emit(out, &n, &.{ "-oServerAliveInterval=3", "-oServerAliveCountMax=3" });
        if (resuming) emit(out, &n, &.{
            "-oBatchMode=yes", "-oConnectTimeout=5", "-oStrictHostKeyChecking=yes",
        });
        emit(out, &n, self.options[0..self.count]);
        emit(out, &n, &.{ "--", self.host, script });
        out[n] = null;
        return n;
    }
};

fn emit(out: *[transport_args]?Arg, n: *usize, group: []const Arg) void {
    for (group) |arg| {
        out[n.*] = arg;
        n.* += 1;
    }
}

// Recognize only the interactive subset we can transport. OpenSSH owns every
// special input (notably -F -); never consume one twice during inspection.
pub fn parse(args: []const Arg, storage: *[65536]u8) ?Route {
    var options: [max_options]Arg = undefined;
    var count: usize = 0;
    var tty = false;
    var i: usize = 0;
    while (i < args.len and args[i][0] == '-') {
        const arg = args[i];
        i += 1;
        if (eq(arg, "--")) break;
        if (arg[1] == 0 or count > max_options - 2) return null;
        if (eq(arg, "-t") or eq(arg, "-tt")) {
            tty = true;
            continue;
        }
        // POSIX: -e none is the transport's, never the user's.
        if (!windows and eq(arg, "-enone")) continue;
        if (!windows and eq(arg, "-e") and i < args.len and eq(args[i], "none")) {
            i += 1;
            continue;
        }
        options[count] = arg;
        count += 1;
        var p: usize = 1;
        while (arg[p] != 0) : (p += 1) {
            const c = arg[p];
            if (mem.indexOfScalar(u8, "46aCkqx", c) != null) continue;
            if (mem.indexOfScalar(u8, "BbcFIiJlmopP", c) == null) return null;
            var value: Arg = arg + p + 1;
            if (value[0] == 0) {
                if (i == args.len) return null;
                value = args[i];
                i += 1;
                options[count] = value;
                count += 1;
            }
            if (value[0] == 0 or eq(value, "-")) return null;
            if (windows and c == 'o') return null;
            break;
        }
    }
    if (i == args.len or args[i][0] == 0 or args[i][0] == '-') return null;
    const host = args[i];
    i += 1;
    // OpenSSH also parses switches after the destination; never turn one into
    // remote shell text. Ordinary commands do not allocate a PTY.
    if (i < args.len and (!tty or args[i][0] == '-' or args[i][0] == 0)) return null;
    var n: usize = 0;
    for (args[i..]) |a| n += mem.len(a) + 1;
    if (n > storage.len + 1) return null;
    var tail: usize = 0;
    for (args[i..], 0..) |a, j| {
        if (j != 0) {
            storage[tail] = ' ';
            tail += 1;
        }
        const s = mem.span(a);
        @memcpy(storage[tail..][0..s.len], s);
        tail += s.len;
    }
    return .{ .host = host, .command = storage[0..tail], .options = options, .count = count };
}

// Read effective settings from `ssh -G`, not the user's ssh_config syntax.
// Feed one fgets line per call (newline included); false rejects the candidate.
pub const Config = struct {
    tty: bool = false,
    escapes: bool = false,

    pub fn line(self: *Config, raw: []const u8) bool {
        // Same bound as fgets(key, 4096, ..): longer lines split without '\n'.
        if (raw.len >= 4096) return false;
        const space = mem.indexOfScalar(u8, raw, ' ') orelse return false;
        const key = raw[0..space];
        const rest = raw[space + 1 ..];
        if (mem.indexOfScalar(u8, rest, '\n') == null) return false;
        const value = rest[0..mem.indexOfAny(u8, rest, "\r\n").?];
        if (mem.eql(u8, key, "requesttty")) self.tty = among(value, &.{ "auto", "true", "force", "yes" });
        if (mem.eql(u8, key, "escapechar")) {
            self.escapes = mem.eql(u8, value, "~");
            if (!self.escapes and !mem.eql(u8, value, "none")) return false;
        }
        if (among(key, &.{ "remotecommand", "localcommand", "controlpath", "localforward", "remoteforward", "dynamicforward" }))
            return false;
        if ((mem.eql(u8, key, "sessiontype") and !mem.eql(u8, value, "default")) or
            (mem.eql(u8, key, "forwardagent") and !mem.eql(u8, value, "no")) or
            (mem.eql(u8, key, "userknownhostsfile") and among(value, &.{ "/dev/null", "none" }))) return false;
        if (mem.eql(u8, value, "yes") and among(key, &.{ "stdinnull", "forkafterauthentication", "forwardx11" }))
            return false;
        return true;
    }
};

fn span(arg: ?Arg) []const u8 {
    return mem.span(arg).?;
}

fn seq(rest: *[]const ?Arg, want: []const []const u8) !void {
    for (want, rest.*[0..want.len]) |w, got| try testing.expectEqualStrings(w, span(got));
    rest.* = rest.*[want.len..];
}

fn head(rest: *[]const ?Arg, resuming: bool) !void {
    try seq(rest, &.{ "ssh", "-T", "-e", "none", "-oRemoteCommand=none" });
    if (!windows) try seq(rest, &.{ "-oControlPath=none", "-oControlMaster=no" });
    try seq(rest, &.{ "-oServerAliveInterval=3", "-oServerAliveCountMax=3" });
    if (resuming) try seq(rest, &.{ "-oBatchMode=yes", "-oConnectTimeout=5", "-oStrictHostKeyChecking=yes" });
}

test "delegation, quoting, option and command boundaries" {
    var storage: [65536]u8 = undefined;
    const plain = parse(&.{"host"}, &storage).?;
    try testing.expectEqualStrings("host", mem.span(plain.host));
    try testing.expectEqualStrings("", plain.command);
    const r = parse(&.{ "-tt", "-F", "a b", "-p2222", "--", "user@host", "printf", "'%s'", "'a b'" }, &storage).?;
    try testing.expectEqual(3, r.count);
    try testing.expectEqualStrings("-F", mem.span(r.options[0]));
    try testing.expectEqualStrings("a b", mem.span(r.options[1]));
    try testing.expectEqualStrings("-p2222", mem.span(r.options[2]));
    try testing.expectEqualStrings("user@host", mem.span(r.host));
    try testing.expectEqualStrings("printf '%s' 'a b'", r.command);

    for ([_][]const Arg{
        &.{ "host", "echo" }, &.{ "-tt", "host", "-N" }, &.{ "-F", "-", "host" },
        &.{"-p"},             &.{"--"},                  &.{""},
    }) |args| try testing.expect(parse(args, &storage) == null);
    for ("AGKLMNOQRSTVWXYfgnsvw") |c| {
        const opt: [2:0]u8 = .{ '-', c };
        try testing.expect(parse(&.{ &opt, "host" }, &storage) == null);
    }
    var many: [101]Arg = @splat("-q");
    many[99] = "host";
    try testing.expectEqual(99, parse(many[0..100], &storage).?.count);
    many[99] = "-q";
    many[100] = "host";
    try testing.expect(parse(&many, &storage) == null);
    var text: [65538:0]u8 = @splat('x');
    text[65537] = 0;
    try testing.expect(parse(&.{ "-t", "host", &text }, &storage) == null);
    text[65536] = 0;
    try testing.expectEqual(65536, parse(&.{ "-t", "host", &text }, &storage).?.command.len);
}

test "transport pins its requirements before user options" {
    var storage: [65536]u8 = undefined;
    var out: [transport_args]?Arg = undefined;
    const r = parse(&.{ "-tt", "-F", "a b", "-p2222", "--", "user@host", "printf" }, &storage).?;
    const tail: []const []const u8 = &.{ "-F", "a b", "-p2222", "--", "user@host", "bootstrap" };
    for ([_]bool{ false, true }) |resuming| {
        const n = r.transport(&out, "ssh", "bootstrap", resuming);
        try testing.expect(out[n] == null);
        var rest: []const ?Arg = out[0..n];
        try head(&rest, resuming);
        try seq(&rest, tail);
        try testing.expect(rest.len == 0);
    }
    // OpenSSH takes the first -o value; Windows forwards no user -o at all.
    if (!windows) {
        const pinned = parse(&.{ "-oStrictHostKeyChecking=no", "host" }, &storage).?;
        const m = pinned.transport(&out, "ssh", "bootstrap", true);
        try testing.expect(out[m] == null);
        var rest: []const ?Arg = out[0..m];
        try head(&rest, true);
        try seq(&rest, &.{ "-oStrictHostKeyChecking=no", "--", "host", "bootstrap" });
        try testing.expect(rest.len == 0);
    }
}

test "the transport owns -e none; Windows OpenSSH also owns -o" {
    var storage: [65536]u8 = undefined;
    for ([_][]const Arg{ &.{"-enone"}, &.{ "-e", "none" } }) |pre| {
        var args: [3]Arg = undefined;
        @memcpy(args[0..pre.len], pre);
        args[pre.len] = "host";
        const r = parse(args[0 .. pre.len + 1], &storage);
        if (windows) try testing.expect(r == null) else try testing.expect(r != null and r.?.count == 0);
    }
    for ([_][]const Arg{ &.{ "-e", "^U", "host" }, &.{ "-e^U", "host" }, &.{"-e"} }) |args|
        try testing.expect(parse(args, &storage) == null);
    const o = parse(&.{ "-oStrictHostKeyChecking=no", "host" }, &storage);
    if (windows) try testing.expect(o == null) else try testing.expect(o != null);
}

test "config opts in only on an effective tty and owned escapes" {
    var c: Config = .{};
    for ([_][]const u8{
        "requesttty auto\n",
        "requesttty yes\n",
        "requesttty true\n",
        "requesttty force\n",
        "escapechar none\n",
        "sessiontype default\n",
        "forwardagent no\n",
        "userknownhostsfile ~/.ssh/known_hosts\n",
        "forwardx11 no\n",
        "stdinnull no\n",
        "forkafterauthentication no\n",
        "controlmaster false\n",
        "port 22\n",
    }) |l| try testing.expect(c.line(l));
    try testing.expect(c.tty and !c.escapes);
    try testing.expect(c.line("escapechar ~\r\n"));
    try testing.expect(c.escapes);
    try testing.expect(c.line("requesttty no\n") and !c.tty);

    c = .{};
    const long: [4096]u8 = @splat('x');
    for ([_][]const u8{
        "requesttty\n", // no space
        "requesttty auto", // no newline
        "requesttty\tauto\n", // no space either
        "",
        "\n",
        long ++ "\n", // fgets(4096) would have split this
        "escapechar ^]\n",
        "remotecommand echo hi\n",
        "localcommand x\n",
        "controlpath /tmp/mux\n",
        "localforward 8080 localhost:80\n",
        "remoteforward 8080 localhost:80\n",
        "dynamicforward 1080\n",
        "sessiontype subprocess\n",
        "forwardagent yes\n",
        "userknownhostsfile /dev/null\n",
        "userknownhostsfile none\n",
        "stdinnull yes\n",
        "forkafterauthentication yes\n",
        "forwardx11 yes\n",
    }) |l| try testing.expect(!c.line(l));
    try testing.expect(!c.tty and !c.escapes);
}

// CreateProcess needs a mutable command line. In a quoted CRT argument,
// double backslashes only before a quote (including the closing one).
pub fn windowsLine(buf: []u8, args: []const ?Arg) ![:0]u8 {
    var w = std.Io.Writer.fixed(buf);
    for (args, 0..) |arg, i| {
        if (i != 0) try w.writeByte(' ');
        const s = std.mem.span(arg.?);
        if (s.len != 0 and std.mem.findAny(u8, s, " \t\"") == null) {
            try w.writeAll(s);
            continue;
        }
        try w.writeByte('"');
        var slashes: usize = 0;
        for (s) |c| {
            if (c == '"') try w.splatByteAll('\\', slashes + 1);
            try w.writeByte(c);
            slashes = if (c == '\\') slashes + 1 else 0;
        }
        try w.splatByteAll('\\', slashes);
        try w.writeByte('"');
    }
    try w.writeByte(0);
    return buf[0 .. w.end - 1 :0];
}

test "Windows empty, quoted and trailing backslashes fit including the terminator" {
    const args = [_]?Arg{ "ssh", "", "a b\\", "\\\"", "c:\\path" };
    const expected =
        \\ssh "" "a b\\" "\\\"" c:\path
    ;
    var buf: [expected.len + 1]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try windowsLine(&buf, &args));
    try std.testing.expectError(error.WriteFailed, windowsLine(buf[0..expected.len], &args));
}
