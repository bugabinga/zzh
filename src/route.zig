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
// Why the last parse left the login to ssh. Empty: nothing the user would miss.
pub var because: []const u8 = "";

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
    verbose: bool = false, // ssh may tell which address it reached

    // OpenSSH uses the first value per setting: transport requirements precede
    // user options. A silent retry must not prompt or trust a new host key.
    pub fn transport(self: *const Route, out: *[transport_args]?Arg, exe: Arg, script: Arg, silent: bool) usize {
        var n: usize = 0;
        // A terminal session, so that ssh hides the rhythm of typing.
        emit(out, &n, &.{ exe, "-tt", "-e", "none", "-oRemoteCommand=none" });
        // Windows OpenSSH rejects multiplexing options.
        if (!windows) emit(out, &n, &.{ "-oControlPath=none", "-oControlMaster=no" });
        emit(out, &n, &.{ "-oServerAliveInterval=3", "-oServerAliveCountMax=3" });
        if (self.verbose) emit(out, &n, &.{"-oLogLevel=VERBOSE"});
        if (silent) emit(out, &n, &.{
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
        // -e none is the transport's, never the user's.
        if (eq(arg, "-enone")) continue;
        if (eq(arg, "-e") and i < args.len and eq(args[i], "none")) {
            i += 1;
            continue;
        }
        options[count] = arg;
        count += 1;
        var p: usize = 1;
        while (arg[p] != 0) : (p += 1) {
            const c = arg[p];
            if (mem.indexOfScalar(u8, "46AaCkqx", c) != null) continue;
            if (mem.indexOfScalar(u8, "BbcDFIiJLlmopP", c) == null) {
                if (mem.indexOfScalar(u8, "KMRSXYevw", c) != null) because = mem.span(arg);
                return null;
            }
            var value: Arg = arg + p + 1;
            if (value[0] == 0) {
                if (i == args.len) return null;
                value = args[i];
                i += 1;
                options[count] = value;
                count += 1;
            }
            if (value[0] == 0 or eq(value, "-")) return null;
            break;
        }
    }
    if (i == args.len or args[i][0] == 0 or args[i][0] == '-') return null;
    const host = args[i];
    i += 1;
    // OpenSSH also parses switches after the destination; never turn one into
    // remote shell text. Ordinary commands do not allocate a PTY.
    if (i < args.len and (!tty or args[i][0] == '-' or args[i][0] == 0)) return null;
    var text = std.Io.Writer.fixed(storage);
    for (args[i..], 0..) |a, j| {
        if (j != 0) text.writeByte(' ') catch return null;
        text.writeAll(mem.span(a)) catch return null;
    }
    return .{ .host = host, .command = text.buffered(), .options = options, .count = count };
}

// Effective settings from `ssh -G`, not the user's ssh_config syntax.
pub const Config = struct {
    tty: bool = false,
    escapes: bool = false,
    forwards: bool = false, // they live and die with ssh
    agent: bool = false, // one of these
    chatty: bool = false, // the usual log level: nobody asked for more or less

    // Null: something only stock ssh should handle.
    pub fn parse(text: []const u8) ?Config {
        var config: Config = .{};
        var lines = mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            because = line;
            const key, const value = mem.cutScalar(u8, line, ' ') orelse return null;
            if (mem.eql(u8, key, "requesttty")) config.tty = among(value, &.{ "auto", "true", "force", "yes" });
            if (mem.eql(u8, key, "forwardagent")) config.agent = !mem.eql(u8, value, "no");
            if (config.agent or among(key, &.{ "localforward", "dynamicforward" })) config.forwards = true;
            if (mem.eql(u8, key, "loglevel")) config.chatty = mem.eql(u8, value, "INFO");
            if (mem.eql(u8, key, "escapechar")) {
                config.escapes = mem.eql(u8, value, "~");
                if (!config.escapes and !mem.eql(u8, value, "none")) return null;
            }
            if (among(key, &.{ "remotecommand", "localcommand", "remoteforward" }) or
                (mem.eql(u8, key, "sessiontype") and !mem.eql(u8, value, "default")) or
                (mem.eql(u8, key, "channeltimeout") and !mem.eql(u8, value, "none")) or // an idle logout we would undo
                (mem.eql(u8, key, "updatehostkeys") and mem.eql(u8, value, "ask")) or // it would ask in mid-session
                (mem.eql(u8, key, "tunnel") and !among(value, &.{ "no", "false" })) or
                (mem.eql(u8, key, "userknownhostsfile") and among(value, &.{ "/dev/null", "none" })) or
                (mem.eql(u8, value, "yes") and among(key, &.{ "stdinnull", "forkafterauthentication", "forwardx11", "gssapidelegatecredentials" })))
                return null;
        }
        because = "";
        return config;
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
    try seq(rest, &.{ "ssh", "-tt", "-e", "none", "-oRemoteCommand=none" });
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
    for ("GKMNOQRSTVWXYfgnsvw") |c| {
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
    var asked = r;
    asked.verbose = true;
    const k = asked.transport(&out, "ssh", "bootstrap", false);
    var said: []const ?Arg = out[0..k];
    try head(&said, false);
    try seq(&said, &.{"-oLogLevel=VERBOSE"});
    try seq(&said, tail);
    // OpenSSH takes the first -o value.
    const pinned = parse(&.{ "-oStrictHostKeyChecking=no", "host" }, &storage).?;
    const m = pinned.transport(&out, "ssh", "bootstrap", true);
    try testing.expect(out[m] == null);
    var rest: []const ?Arg = out[0..m];
    try head(&rest, true);
    try seq(&rest, &.{ "-oStrictHostKeyChecking=no", "--", "host", "bootstrap" });
    try testing.expect(rest.len == 0);
}

test "the transport owns -e none" {
    var storage: [65536]u8 = undefined;
    for ([_][]const Arg{ &.{"-enone"}, &.{ "-e", "none" } }) |pre| {
        var args: [3]Arg = undefined;
        @memcpy(args[0..pre.len], pre);
        args[pre.len] = "host";
        try testing.expectEqual(0, parse(args[0 .. pre.len + 1], &storage).?.count);
    }
    for ([_][]const Arg{ &.{ "-e", "^U", "host" }, &.{ "-e^U", "host" }, &.{"-e"} }) |args|
        try testing.expect(parse(args, &storage) == null);
}

test "config opts in only on an effective tty and owned escapes" {
    const accepted =
        \\requesttty auto
        \\escapechar ~
        \\sessiontype default
        \\forwardagent no
        \\userknownhostsfile ~/.ssh/known_hosts
        \\forwardx11 no
        \\stdinnull no
        \\forkafterauthentication no
        \\controlmaster false
        \\port 22
        \\tunnel false
        \\loglevel QUIET
        \\updatehostkeys true
        \\channeltimeout none
        \\user git
        \\controlpath /tmp/mux
        \\localforward 8080 localhost:80
        \\dynamicforward 1080
        \\
    ;
    try testing.expectEqual(Config{ .tty = true, .escapes = true, .forwards = true }, Config.parse(accepted));
    try testing.expectEqual(Config{ .tty = true, .forwards = true }, Config.parse(accepted ++ "escapechar none\n"));
    for ([_][]const u8{ "yes", "true", "force" }) |value| {
        var buf: [32]u8 = undefined;
        try testing.expect(Config.parse(try std.fmt.bufPrint(&buf, "requesttty {s}\n", .{value})).?.tty);
    }
    try testing.expectEqual(Config{ .escapes = true, .forwards = true }, Config.parse(accepted ++ "requesttty no\n"));
    try testing.expect(Config.parse(accepted ++ "loglevel INFO\n").?.chatty);
    try testing.expectEqual(Config{}, Config.parse("forwardagent no\n"));
    try testing.expectEqual(Config{ .forwards = true, .agent = true }, Config.parse("forwardagent /run/agent\n"));
    try testing.expectEqual(Config{}, Config.parse(""));
    inline for (.{
        "requesttty", // no value
        "requesttty\tauto",
        "escapechar ^]",
        "remotecommand echo hi",
        "localcommand x",
        "remoteforward 8080 localhost:80",
        "sessiontype subprocess",
        "userknownhostsfile /dev/null",
        "userknownhostsfile none",
        "stdinnull yes",
        "forkafterauthentication yes",
        "forwardx11 yes",
        "gssapidelegatecredentials yes",
        "tunnel point-to-point",
        "updatehostkeys ask",
        "channeltimeout session=5m",
    }) |line| try testing.expectEqual(null, Config.parse(accepted ++ line ++ "\n"));
}

test "any arguments and settings stay in bounds, and options are only passed on" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var text: [512]u8 = undefined;
            const len = smith.slice(&text);
            _ = Config.parse(text[0..len]);
            // The same bytes as arguments, one per zero.
            text[@min(len, text.len - 1)] = 0;
            var args: [128]Arg = undefined;
            var n: usize = 0;
            var rest: []u8 = text[0..@min(len + 1, text.len)];
            while (std.mem.findScalar(u8, rest, 0)) |end| : (rest = rest[end + 1 ..]) {
                if (n == args.len) break;
                args[n] = rest[0..end :0];
                n += 1;
            }
            var storage: [65536]u8 = undefined;
            const route = parse(args[0..n], &storage) orelse return;
            try testing.expect(route.count <= n and route.command.len <= len);
            var next: usize = 0;
            for (route.options[0..route.count]) |option| {
                while (args[next] != option) next += 1;
                next += 1;
            }
            var out: [transport_args]?Arg = undefined;
            const total = route.transport(&out, "ssh", "script", true);
            try testing.expect(out[total] == null and out[total - 2].? == route.host);
        }
    }.one, .{ .corpus = &.{
        "-tt\x00-F\x00a b\x00-4p22\x00--\x00me@host\x00echo\x00a  b",
        "requesttty auto\nescapechar ~\ncontrolpath none\nuser me\n",
    } });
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
