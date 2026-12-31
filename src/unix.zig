//! Client adapter: terminal, signals and the ssh child on Linux, macOS and BSD.
const std = @import("std");
const client = @import("client.zig");
const io = @import("io.zig");
const routing = @import("route.zig");
const view = @import("view.zig");
const wire = @import("wire.zig");
const Udp = @import("udp.zig").Udp;
const posix = std.posix;
const linux = @import("builtin").os.tag == .linux;
const sys = io.sys;
const mem = std.mem;
pub const std_options = io.options;
pub const millis = io.millis;
const peer = &client.peer;

pub var udp: Udp(.client) = .{};

var environ: std.process.Environ = undefined;
var stop: bool = false;
var ssh: i32 = -1;
var channel: i32 = -1;
var errors: i32 = -1; // what ssh prints
var original: ?posix.termios = null;
var raw_mode = false;
var inherited_pipe: ?posix.Sigaction = null;
var settings: [65536]u8 = undefined;

fn onSignal(sig: posix.SIG) callconv(.c) void {
    if (sig != .WINCH) quit(); // a new size only has to interrupt a wait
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

pub fn report(text: [:0]const u8, where: enum { always, terminal, log }) void {
    if (where != .always and isatty(2) != (where == .terminal)) return;
    for ([_][]const u8{ if (text[0] == '\r') "" else "zzh: ", text, "\n" }) |part| io.writeAll(2, part) catch {};
}

// The delegated path must not reinterpret even one SSH option. A shell alias
// is expanded before exec; PATH lookup here cannot re-expand it.
pub fn stock(args: []routing.Arg) u8 {
    if (args.len == 0 or mem.eql(u8, mem.span(args[0]), "ssh")) {
        report("keep the original ssh executable on PATH; use a shell alias, not a symlink named ssh", .always);
        return 126;
    }
    restorePipe();
    args[0] = "ssh";
    // The kernel terminates argv with null.
    return exec(@ptrCast(args.ptr));
}

fn restorePipe() void {
    if (inherited_pipe) |*action| posix.sigaction(.PIPE, action, null);
}

fn exec(args: [*:null]const ?[*:0]const u8) u8 {
    var status: u8 = 127;
    var directories = mem.splitScalar(u8, getenv("PATH") orelse "/usr/local/bin:/bin:/usr/bin", ':');
    while (directories.next()) |dir| {
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/ssh", .{if (dir.len == 0) "." else dir}, 0) catch continue;
        switch (posix.errno(sys.execve(path, args, environ.block.slice.ptr))) {
            .NOENT, .NOTDIR => {},
            .ACCES => status = 126,
            else => { // found it; never fall through to a different ssh
                status = 126;
                break;
            },
        }
    }
    if (status == 127) report("ssh: not found on PATH", .always) else report("ssh: cannot execute", .always);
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
    var used: usize = 0;
    // A partial answer could hide a setting that needs stock ssh.
    const complete = while (used < settings.len) {
        const got = io.check(sys.read(fds[0], settings[used..].ptr, settings.len - used)) catch |err|
            if (err == error.Interrupted) continue else break false;
        if (got == 0) break true;
        used += got;
    } else false;
    io.close(&fds[0]);
    return if (io.reapAll(child) == 0 and complete) .parse(settings[0..used]) else null;
}

pub fn random(buf: []u8) bool {
    var source = io.open("/dev/urandom", .{}) catch return false;
    defer io.close(&source);
    io.readAll(source, buf) catch return false;
    return true;
}

pub fn setup(id: *[16]u8) u8 {
    if (!random(id)) return 1;
    for ([_]posix.SIG{ .WINCH, .INT, .TERM, .HUP }) |sig| io.signal(sig, onSignal);
    var action: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &action);
    inherited_pipe = action;
    io.signal(.PIPE, posix.SIG.IGN);
    return 0;
}

pub fn connect(route: *const routing.Route, script: routing.Arg, silent: bool) bool {
    var args: [routing.transport_args]?routing.Arg = undefined;
    _ = route.transport(&args, "ssh", script, silent);
    var pair: [2]i32 = undefined;
    if (!io.ok(sys.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair))) return false;
    // Text from ssh reaches the terminal only while no program owns the screen.
    // A full pipe drops text, never stalls ssh.
    io.close(&errors);
    var log: [2]i32 = .{ -1, -1 };
    if (io.ok(sys.pipe(&log))) for (log) |fd| io.nonblock(fd) catch {};
    address_len = 0;
    ssh = io.fork() catch -1;
    if (ssh == 0) {
        for (0..2) |fd| redirect(pair[1], @intCast(fd));
        for (&pair) |*fd| io.close(fd);
        if (log[1] >= 0) redirect(log[1], 2) else if (raw_mode) discard(2);
        for (&log) |*fd| io.close(fd);
        // Should zzh be killed, ssh must not linger. Elsewhere the owner notices.
        if (linux) _ = sys.prctl(@backingInt(posix.PR.SET_PDEATHSIG), @backingInt(posix.SIG.TERM), 0, 0, 0);
        io.signal(.HUP, posix.SIG.IGN); // Keep the channel open to deliver stop on terminal loss.
        restorePipe();
        io.exit(exec(@ptrCast(&args)));
    }
    io.close(&pair[1]);
    io.close(&log[1]);
    errors = log[0];
    channel = pair[0];
    if (ssh < 0) io.close(&channel);
    return ssh > 0;
}

// Pass on what ssh says, unless a program owns the screen. We asked for more
// than usual: keep the address for ourselves and drop the rest of that.
fn relay() void {
    var buf: [16384]u8 = undefined;
    while (true) {
        const got = io.check(sys.read(errors, &buf, buf.len)) catch |err|
            if (err == error.Interrupted) continue else return;
        if (got == 0) return io.close(&errors);
        if (!pass(buf[0..got])) return;
    }
}
fn pass(text: []const u8) bool {
    const hidden = raw_mode and isatty(2);
    var rest = text;
    while (rest.len != 0) {
        const line = rest[0..if (mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len];
        rest = rest[line.len..];
        if (client.route.verbose) {
            if (mem.startsWith(u8, line, "Authenticated to ")) {
                const from = (mem.find(u8, line, " ([") orelse continue) + 3;
                const to = mem.findScalarPos(u8, line, from, ']') orelse continue;
                address_len = @min(to - from, address.len);
                @memcpy(address[0..address_len], line[from..][0..address_len]);
                continue;
            }
            if (mem.startsWith(u8, line, "Transferred: sent ") or mem.startsWith(u8, line, "Bytes per second: sent ")) continue;
        }
        if (!hidden and !send(2, line)) return false;
    }
    return true;
}
var address: [64]u8 = undefined;
var address_len: usize = 0;
// The address at which ssh found the server. Empty behind a proxy.
pub fn reached() []const u8 {
    relay();
    return address[0..address_len];
}

pub fn hangup() void {
    io.close(&channel);
    if (ssh <= 0) return;
    defer ssh = -1;
    defer if (!raw_mode) relay();
    _ = sys.kill(ssh, .TERM);
    for (0..20) |_| {
        if (io.reap(ssh, false) catch null != null) return;
        _ = io.poll(&.{}, 5) catch 0;
    }
    _ = sys.kill(ssh, .KILL);
    _ = io.reapAll(ssh);
}

// Wait for one handshake byte, or without one for time or a key to pass. Queue input meanwhile,
// even during authentication and backoff. Ctrl-] cancels only here; do not
// steal an application key on a healthy link. Null: timeout or cancelled.
pub fn wait(byte: ?*u8, timeout: i32) ?usize {
    const end = millis() + timeout;
    while (!stopped()) {
        const buf = peer.sourceBuf();
        var fds = [_]posix.pollfd{
            .{ .fd = if (byte != null) channel else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (raw_mode and buf.len != 0) 0 else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (raw_mode) -1 else errors, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (raw_mode and udp.live() and peer.sinkBuf().len == 0) udp.fd else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const before = millis();
        if (end <= before) return null;
        // Datagrams may find the way back before ssh does.
        var left: i32 = @intCast(end - before);
        view.tick(&left);
        if (raw_mode and udp.live()) {
            _ = udp.turn(peer, &left);
            if (client.back()) return null;
        }
        const n = io.poll(&fds, left) catch |err|
            if (err == error.Interrupted) continue else return null;
        if (n == 0) continue;
        if (fds[2].revents != 0) relay();
        if (fds[0].revents != 0) return io.check(sys.read(channel, @ptrCast(byte.?), 1)) catch null;
        if (fds[1].revents == 0) continue;
        const got = io.check(sys.read(0, buf.ptr, buf.len)) catch |err|
            if (io.retry(err)) continue else 0;
        if (got == 0) return cancel();
        peer.sourced(got);
        if (peer.closing) return cancel();
        if (byte == null) return 0;
    }
    return null;
}
fn cancel() ?usize {
    quit();
    return null;
}

// A paused terminal or stalled ssh must not outlive a request to stop.
fn send(fd: i32, data: []const u8) bool {
    var rest = data;
    while (rest.len != 0 and !stopped()) rest = rest[io.check(sys.write(fd, rest.ptr, rest.len)) catch |err|
        if (err == error.Interrupted) continue else return false ..];
    return rest.len == 0;
}
// The terminal still edits and echoes the line. Enter alone means yes, but only
// if pressed after the question: discard what was typed before.
pub fn confirm(text: []const u8) bool {
    var t: posix.termios = undefined;
    if (!io.ok(sys.tcgetattr(0, &t)) or !io.ok(sys.tcsetattr(0, .FLUSH, &t)) or !output(text)) return false;
    var line: [256]u8 = undefined;
    while (!stopped()) {
        const got = io.check(sys.read(0, &line, line.len)) catch |err|
            if (err == error.Interrupted) continue else 0;
        if (got == 0 or line[0] == 29) break;
        return line[0] == '\n' or line[0] == 'y' or line[0] == 'Y';
    }
    quit(); // Ctrl-D, Ctrl-] or a closed terminal: neither shell is wanted
    return false;
}
pub fn output(data: []const u8) bool {
    return send(1, data);
}
// Also when we are about to stop. A notice may be skipped while the terminal is
// paused; what removes it must arrive, or it stays for good. False: not written.
pub fn show(data: []const u8, must: bool) bool {
    var end = [_]posix.pollfd{.{ .fd = 1, .events = posix.POLL.OUT, .revents = 0 }};
    while ((io.poll(&end, 100) catch 0) == 0) if (!must or stopped()) return false;
    io.writeAll(1, data) catch return false;
    return true;
}
pub fn write(data: []const u8) bool {
    return send(channel, data);
}
pub fn diagnostics(buf: []u8) []const u8 {
    var used: usize = 0;
    while (used < buf.len) {
        const got = io.check(sys.read(errors, buf[used..].ptr, buf.len - used)) catch |err|
            if (err == error.Interrupted) continue else break;
        if (got == 0) break;
        used += got;
    }
    _ = pass(buf[0..used]);
    return buf[0..used];
}
pub fn exitStatus() u8 {
    io.close(&channel);
    defer relay();
    while (true) return (io.reap(ssh, true) catch |err|
        if (err == error.Interrupted and !stopped()) continue else null) orelse 255;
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
const libc = struct {
    extern "c" fn cfmakeraw(t: *posix.termios) void;
    extern "c" fn ttyname(fd: c_int) ?[*:0]const u8;
};
// The terminal, opened once more: a write to it must never wait, but the mode
// of descriptor 1 also belongs to the shell that started us.
var screen: i32 = 1;

pub fn raw() bool {
    if (screen == 1) {
        const path = if (linux) "/proc/self/fd/1" else libc.ttyname(1) orelse "";
        screen = io.open(path, .{ .ACCMODE = .WRONLY, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true }) catch 1;
    }
    var t = original.?;
    if (@import("builtin").link_libc) libc.cfmakeraw(&t) else {
        inline for (.{ "IGNBRK", "BRKINT", "PARMRK", "ISTRIP", "INLCR", "IGNCR", "ICRNL", "IXON" }) |flag| @field(t.iflag, flag) = false;
        inline for (.{ "ECHO", "ECHONL", "ICANON", "ISIG", "IEXTEN" }) |flag| @field(t.lflag, flag) = false;
        t.oflag.OPOST = false;
        t.cflag.CSIZE = .CS8;
        t.cflag.PARENB = false;
        t.cc[@backingInt(posix.V.MIN)] = 1;
        t.cc[@backingInt(posix.V.TIME)] = 0;
    }
    raw_mode = io.ok(sys.tcsetattr(0, .NOW, &t));
    return raw_mode;
}

// Give the terminal back, to ssh's questions or to the user.
pub fn cooked() void {
    if (raw_mode) while (posix.errno(sys.tcsetattr(0, .NOW, &original.?)) == .INTR) {};
    raw_mode = false;
}

pub fn geometry() ?wire.Window {
    var size: wire.Window = undefined;
    io.ioctl(0, posix.T.IOCGWINSZ, @intFromPtr(&size)) catch return null;
    return if (size.rows != 0 and size.cols != 0) size else null;
}
pub fn pump(active: bool, timeout: i32) io.Event {
    return io.pump(peer, &udp, .{ .rx = channel, .tx = channel }, if (active) 0 else -1, if (active) screen else -1, -1, timeout, null);
}

pub fn finish(drain: bool) void {
    if (udp.live()) io.close(&errors); // that ssh failed is no news
    cooked();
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
