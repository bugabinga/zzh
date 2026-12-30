//! Client adapter: terminal, signals and the ssh child on Linux, macOS and BSD.
const std = @import("std");
const client = @import("client.zig");
const io = @import("io.zig");
const routing = @import("route.zig");
const wire = @import("wire.zig");
const posix = std.posix;
const sys = io.sys;
const mem = std.mem;
pub const std_options = io.options;
pub const inspects_config = true;
pub const millis = io.millis;
const peer = &client.peer;

var environ: std.process.Environ = undefined;
var stop: bool = false;
var resized: bool = false;
var ssh: i32 = -1;
var channel: i32 = -1;
var original: ?posix.termios = null;
var raw_mode = false;

fn onSignal(sig: posix.SIG) callconv(.c) void {
    if (sig == .WINCH) @atomicStore(bool, &resized, true, .monotonic) else quit();
}
fn quit() void {
    @atomicStore(bool, &stop, true, .monotonic);
}
pub fn stopped() bool {
    return @atomicLoad(bool, &stop, .monotonic);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    environ = init.environ;
    return client.run(@constCast(init.args.vector));
}

fn isatty(fd: i32) bool {
    var t: posix.termios = undefined;
    return io.ok(sys.tcgetattr(fd, &t));
}
pub fn tty() bool {
    return isatty(0) and isatty(1);
}
pub fn getenv(key: []const u8) ?[]const u8 {
    return environ.getPosix(key);
}

pub fn report(comptime text: []const u8, quiet: bool) void {
    if (!quiet or !isatty(2)) io.writeAll(2, "zzh: " ++ text ++ "\n") catch {};
}

// The delegated path must not reinterpret even one SSH option. A shell alias
// is expanded before exec; PATH lookup here cannot re-expand it.
pub fn stock(args: []routing.Arg) u8 {
    if (args.len == 0 or mem.eql(u8, mem.span(args[0]), "ssh")) {
        report("keep the original ssh executable on PATH; use a shell alias, not a symlink named ssh", false);
        return 126;
    }
    io.setSignal(.PIPE, .default);
    args[0] = "ssh";
    // The kernel terminates argv with null.
    return exec(@ptrCast(args.ptr));
}

fn exec(args: [*:null]const ?[*:0]const u8) u8 {
    var status: u8 = 127;
    var directories = mem.splitScalar(u8, getenv("PATH") orelse "/usr/local/bin:/bin:/usr/bin", ':');
    while (directories.next()) |dir| {
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/ssh", .{if (dir.len == 0) "." else dir}, 0) catch continue;
        switch (posix.errno(sys.execve(path, args, environ.block.slice.ptr))) {
            .NOENT, .NOTDIR => {},
            else => status = 126,
        }
    }
    if (status == 127) report("ssh: not found on PATH", false) else report("ssh: cannot execute", false);
    return status;
}

fn redirect(from: i32, to: i32) void {
    if (!io.ok(sys.dup2(from, to))) io.exit(126);
}
fn discard(fd: i32) void {
    var null_fd = io.open("/dev/null", .{ .ACCMODE = .WRONLY }) catch io.exit(126);
    redirect(null_fd, fd);
    io.close(&null_fd);
}

// Ask OpenSSH to resolve Include, Host and Match instead of copying its
// config grammar. Only inspect candidates that already have a local tty.
pub fn config(args: []const routing.Arg, host: routing.Arg) ?routing.Config {
    var argv: [routing.max_options + 4:null]?routing.Arg = @splat(null);
    argv[0..2].* = .{ "ssh", "-G" };
    var n: usize = 2;
    for (args[1..]) |arg| {
        if (n == argv.len) return null;
        argv[n] = arg;
        n += 1;
        if (arg == host) break;
    }
    var fds: [2]i32 = undefined;
    if (!io.ok(sys.pipe(&fds))) return null;
    defer io.close(&fds[0]);
    const child = io.fork() catch {
        io.close(&fds[1]);
        return null;
    };
    if (child == 0) {
        redirect(fds[1], 1);
        for (&fds) |*fd| io.close(fd);
        discard(2);
        io.exit(exec(&argv));
    }
    io.close(&fds[1]);
    var result: routing.Config = .{};
    var accepted = true;
    var buf: [4096]u8 = undefined;
    var used: usize = 0;
    while (accepted) {
        const got = io.check(sys.read(fds[0], buf[used..].ptr, buf.len - used)) catch |err| {
            if (err == error.Interrupted) continue;
            accepted = false;
            break;
        };
        if (got == 0) break;
        used += got;
        while (mem.findScalar(u8, buf[0..used], '\n')) |end| {
            accepted = accepted and result.line(buf[0 .. end + 1]);
            used -= end + 1;
            @memmove(buf[0..used], buf[end + 1 ..][0..used]);
        }
        accepted = accepted and used < buf.len;
    }
    io.close(&fds[0]);
    return if (io.reapAll(child) == 0 and accepted) result else null;
}

pub fn setup(id: *[16]u8) u8 {
    var random = io.open("/dev/urandom", .{}) catch return 1;
    defer io.close(&random);
    io.readAll(random, id) catch return 1;
    for ([_]posix.SIG{ .WINCH, .INT, .TERM, .HUP }) |sig| io.handle(sig, onSignal);
    io.setSignal(.PIPE, .ignore);
    return 0;
}

pub fn connect(route: *const routing.Route, script: routing.Arg, resuming: bool) bool {
    var args: [routing.transport_args]?routing.Arg = undefined;
    _ = route.transport(&args, "ssh", script, resuming);
    var pair: [2]i32 = undefined;
    if (!io.ok(sys.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair))) return false;
    ssh = io.fork() catch -1;
    if (ssh == 0) {
        for (0..2) |fd| redirect(pair[1], @intCast(fd));
        for (&pair) |*fd| io.close(fd);
        // Never splice diagnostic text into an interrupted VT sequence.
        if (resuming and isatty(2)) discard(2);
        io.setSignal(.HUP, .ignore); // Keep the channel open to deliver stop on terminal loss.
        io.setSignal(.PIPE, .default);
        io.exit(exec(@ptrCast(&args)));
    }
    io.close(&pair[1]);
    channel = pair[0];
    if (ssh < 0) io.close(&channel);
    return ssh > 0;
}

pub fn hangup() void {
    io.close(&channel);
    if (ssh <= 0) return;
    defer ssh = -1;
    _ = sys.kill(ssh, .TERM);
    for (0..20) |_| {
        if (io.reap(ssh, false) catch null != null) return;
        _ = io.poll(&.{}, 5) catch 0;
    }
    _ = sys.kill(ssh, .KILL);
    _ = io.reapAll(ssh);
}

// Wait for one handshake byte, or just for time to pass. Queue input meanwhile,
// even during authentication and backoff. Ctrl-] cancels only here; do not
// steal an application key on a healthy link. Null: timeout or cancelled.
pub fn wait(byte: ?*u8, timeout: i32) ?usize {
    const end = millis() + timeout;
    while (!stopped()) {
        const buf = peer.sourceBuf();
        var fds = [_]posix.pollfd{
            .{ .fd = if (byte != null) channel else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (raw_mode and buf.len != 0) 0 else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const left = end - millis();
        if (left <= 0) return null;
        const n = io.poll(&fds, @intCast(left)) catch |err|
            if (err == error.Interrupted) continue else return null;
        if (n == 0) return null;
        if (fds[0].revents != 0) return io.check(sys.read(channel, @ptrCast(byte.?), 1)) catch null;
        const got = io.check(sys.read(0, buf.ptr, buf.len)) catch |err|
            if (io.retry(err)) continue else 0;
        if (got == 0 or (got == 1 and buf[0] == 29)) return cancel();
        peer.sourced(got);
        if (peer.closing) return cancel();
    }
    return null;
}
fn cancel() ?usize {
    quit();
    return null;
}

pub fn output(data: []const u8) bool {
    io.writeAll(1, data) catch return false;
    return true;
}
pub fn write(data: []const u8) bool {
    io.writeAll(channel, data) catch return false;
    return true;
}
pub fn exitStatus() u8 {
    io.close(&channel);
    defer ssh = -1;
    return io.reapAll(ssh);
}

pub fn modes() ?[9]u8 {
    var t: posix.termios = undefined;
    if (!io.ok(sys.tcgetattr(0, &t))) return null;
    original = t;
    return io.getModes(&t);
}
pub fn nonblock() bool {
    io.nonblock(channel) catch return false;
    return true;
}
pub fn raw() bool {
    var t = original.?;
    inline for (.{ "IGNBRK", "BRKINT", "PARMRK", "ISTRIP", "INLCR", "IGNCR", "ICRNL", "IXON" }) |flag| @field(t.iflag, flag) = false;
    inline for (.{ "ECHO", "ECHONL", "ICANON", "ISIG", "IEXTEN" }) |flag| @field(t.lflag, flag) = false;
    t.oflag.OPOST = false;
    t.cflag.CSIZE = .CS8;
    t.cflag.PARENB = false;
    t.cc[@backingInt(posix.V.MIN)] = 1;
    t.cc[@backingInt(posix.V.TIME)] = 0;
    raw_mode = io.ok(sys.tcsetattr(0, .NOW, &t));
    return raw_mode;
}

pub fn geometry() ?wire.Window {
    @atomicStore(bool, &resized, false, .monotonic);
    var size: wire.Window = undefined;
    io.ioctl(0, posix.T.IOCGWINSZ, @intFromPtr(&size)) catch return null;
    return if (size.rows != 0 and size.cols != 0) size else null;
}
pub fn pump(active: bool, timeout: i32) io.Event {
    if (active and @atomicLoad(bool, &resized, .monotonic)) if (geometry()) |size| peer.setSize(size);
    return io.pump(peer, .{ .rx = channel, .tx = channel }, if (active) 0 else -1, if (active) 1 else -1, -1, timeout);
}

pub fn finish(drain: bool) void {
    if (raw_mode) while (posix.errno(sys.tcsetattr(0, .NOW, &original.?)) == .INTR) {};
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (drain) {
        _ = sys.shutdown(channel, posix.SHUT.WR);
        const until = millis() + 1500;
        while (millis() < until) {
            var end = [_]posix.pollfd{.{ .fd = channel, .events = posix.POLL.IN, .revents = 0 }};
            const n = io.poll(&end, 50) catch |err| if (err == error.Interrupted) continue else break;
            if (n == 0) continue;
            var scrap: [16384]u8 = undefined;
            const got = io.check(sys.read(channel, &scrap, scrap.len)) catch |err|
                if (io.retry(err)) continue else break;
            if (got == 0) break;
        }
    }
    hangup();
}
