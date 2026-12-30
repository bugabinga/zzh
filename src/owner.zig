//! The only executable uploaded. No network listener, protocol interpreter for
//! shell commands, or installed service. The user's login shell owns argv policy.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const io = @import("io.zig");
const wire = @import("wire.zig");
const posix = std.posix;
const sys = io.sys;
const mem = std.mem;
const lease = 30 * 60 * 1000;
pub const std_options = io.options;

var buffers: wire.Wire(.owner).Buffers = undefined;
var peer: wire.Wire(.owner) = .{ .buffers = &buffers };
var link: io.Link = .{ .rx = 0, .tx = 1 };
var attachment: i32 = -1;
var command: [65537]u8 = undefined;

// Pass the new SSH pipes to the existing owner. The attendant waits on the
// control socket so sshd keeps this channel alive. No relay in the data path.
fn pipes(socket: i32, comptime sending: bool, fds: *[2]i32) !void {
    const start = comptime mem.alignForward(usize, @sizeOf(sys.cmsghdr), sys.cmsg_align);
    const len = start + @sizeOf([2]i32);
    var control: [mem.alignForward(usize, len, sys.cmsg_align)]u8 align(@alignOf(sys.cmsghdr)) = @splat(0);
    const head: *sys.cmsghdr = @ptrCast(&control);
    const expected: sys.cmsghdr = .{ .len = len, .level = posix.SOL.SOCKET, .type = posix.SCM.RIGHTS };
    var byte: [1]u8 = "Z".*; // rights need a payload
    var vec = [_]posix.iovec{.{ .base = &byte, .len = 1 }};
    var message: posix.msghdr = .{ .name = null, .namelen = 0, .iov = &vec, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    if (sending) {
        head.* = expected;
        @memcpy(control[start..len], mem.asBytes(fds));
        if (try io.check(sys.sendmsg(socket, @ptrCast(&message), 0)) != 1) return error.Failed;
    } else {
        if (try io.check(sys.recvmsg(socket, &message, 0)) != 1 or !std.meta.eql(head.*, expected)) return error.Failed;
        @memcpy(mem.asBytes(fds), control[start..len]);
    }
}

fn drop() void {
    for ([_]*i32{ &link.rx, &link.tx, &attachment }) |fd| io.close(fd);
    peer.reconnect();
}

fn attach(listener: i32) void {
    var client: i32 = @intCast(io.check(sys.accept(listener, null, null)) catch return);
    var ready = [_]posix.pollfd{.{ .fd = client, .events = posix.POLL.IN, .revents = 0 }};
    var fds: [2]i32 = undefined;
    if ((io.poll(&ready, 2000) catch 0) == 0) return io.close(&client);
    pipes(client, false, &fds) catch return io.close(&client);
    drop();
    link = .{ .rx = fds[0], .tx = fds[1] };
    attachment = client;
    for (fds) |fd| io.nonblock(fd) catch return drop();
}

fn onChild(_: posix.SIG) callconv(.c) void {}

fn run(listener: i32, pty: i32, pid: i32) !void {
    var master = pty;
    var child: ?i32 = pid;
    defer {
        io.close(&master);
        drop();
        // Closing the master sends HUP. Do not kill an editor during recovery.
        if (child) |c| _ = sys.kill(c, .HUP);
    }
    for ([_]i32{ master, 0, 1 }) |fd| try io.nonblock(fd);
    var deadline: i64 = 0;
    var status: u8 = 0;
    var tail: usize = 0;
    while (deadline == 0 or io.millis() < deadline) {
        if (child) |c| if (io.reap(c, false) catch null) |code| {
            status = code;
            child = null;
        };
        if (child == null and master >= 0) {
            // A background descendant may keep the slave open indefinitely.
            // Drain the foreground child's queued tail, not future writes.
            const buf = peer.sourceBuf();
            if (buf.len != 0) {
                const n = io.check(sys.read(master, buf.ptr, buf.len)) catch |err|
                    if (err == error.Interrupted) continue else 0;
                peer.sourced(n);
                tail += n;
                if (n != 0 and tail < 131072) continue;
                io.close(&master);
            }
        }
        if (child == null and master < 0) peer.status = status;
        const end = if (child != null) master else -1;
        switch (io.pump(&peer, link, end, end, listener, 500)) {
            .ok => {},
            .accept => {
                attach(listener);
                deadline = if (link.rx >= 0) 0 else io.millis() + lease;
            },
            .invalid, .lost => {
                drop();
                deadline = io.millis() + lease;
            },
            .eof => io.close(&master),
            .end, .failure => return,
        }
    }
}

const libc = struct {
    extern "c" fn posix_openpt(flags: posix.O) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
};
const both: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };

fn openPty(name: *[64:0]u8) !struct { i32, i32 } {
    const master = if (linux) try io.open("/dev/ptmx", both) else @as(i32, @intCast(try io.check(libc.posix_openpt(both))));
    if (linux) {
        var number: c_uint = 0;
        try io.ioctl(master, posix.T.IOCSPTLCK, @intFromPtr(&number));
        try io.ioctl(master, posix.T.IOCGPTN, @intFromPtr(&number));
        _ = try std.fmt.bufPrintSentinel(name, "/dev/pts/{d}", .{number}, 0);
    } else {
        if (libc.grantpt(master) != 0 or libc.unlockpt(master) != 0) return error.Failed;
        _ = try std.fmt.bufPrintSentinel(name, "{s}", .{libc.ptsname(master) orelse return error.Failed}, 0);
    }
    return .{ master, try io.open(name, both) };
}

// What the bootstrap exported, edited for the one shell we start.
const Environment = struct {
    list: [4096:null]?[*:0]const u8 = @splat(null),
    text: [512]u8 = undefined, // SSH_TTY, TERM and COLORTERM, all bounded
    used: usize = 0,

    fn find(self: *const Environment, key: []const u8) usize {
        for (&self.list, 0..) |entry, i|
            if (entry == null or mem.eql(u8, mem.sliceTo(mem.span(entry.?), '='), key)) return i;
        unreachable; // serve leaves room for every key we add
    }
    fn get(self: *const Environment, key: []const u8) ?[:0]const u8 {
        const entry = self.list[self.find(key)] orelse return null;
        return mem.span(entry)[key.len + 1 ..];
    }
    fn set(self: *Environment, key: []const u8, value: []const u8) !void {
        const line = try std.fmt.bufPrintSentinel(self.text[self.used..], "{s}={s}", .{ key, value }, 0);
        self.used += line.len + 1;
        self.list[self.find(key)] = line.ptr;
    }
    fn remove(self: *Environment, key: []const u8) void {
        var i = self.find(key);
        while (self.list[i] != null) : (i += 1) self.list[i] = self.list[i + 1];
    }
};
var environment: Environment = .{};

fn shell(start: *const wire.Startup, tty: []const u8, cmd: [:0]const u8) !noreturn {
    const env = &environment;
    try io.setModes(&start.modes);
    try env.set("SSH_TTY", tty);
    _ = try io.check(sys.chdir(env.get("HOME") orelse return error.Failed));
    env.remove("TMPDIR");
    const saved = &env.list[env.find("ZZH_TMPDIR")];
    if (saved.*) |entry| saved.* = entry + "ZZH_".len;
    if (env.get("ZZH_UMASK")) |mask| umask(try std.fmt.parseInt(u9, mask, 8));
    env.remove("ZZH_UMASK");
    env.remove("OLDPWD"); // our cd, not the user's
    try env.set("TERM", mem.sliceTo(&start.term, 0));
    const color = mem.sliceTo(&start.color, 0);
    if (color.len != 0) try env.set("COLORTERM", color);
    var path: [:0]const u8 = env.get("SHELL") orelse "";
    if (path.len == 0) path = "/bin/sh";
    const base = path[if (mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0..];
    var login: [256]u8 = undefined;
    const argv: [3:null]?[*:0]const u8 = if (cmd.len != 0)
        .{ base, "-c", cmd }
    else
        .{ try std.fmt.bufPrintSentinel(&login, "-{s}", .{base}, 0), null, null };
    _ = sys.execve(path, &argv, &env.list);
    io.exit(127);
}

fn umask(mask: u9) void {
    _ = if (linux) sys.syscall1(.umask, mask) else sys.umask(mask);
}

fn own(listener: i32, start: *const wire.Startup, window: *const wire.Window, cmd: [:0]const u8) !void {
    // Stay a non-leader while opening the slave. Only the child should own it.
    var name: [64:0]u8 = undefined;
    var master, var slave = try openPty(&name);
    try io.ioctl(slave, io.set_window, @intFromPtr(window));
    const child = try io.fork();
    if (child == 0) {
        _ = sys.close(listener);
        io.close(&master);
        _ = sys.setsid();
        io.ioctl(slave, io.set_controlling, 0) catch io.exit(126);
        for (0..3) |fd| _ = sys.dup2(slave, @intCast(fd));
        if (slave > 2) io.close(&slave);
        shell(start, mem.sliceTo(&name, 0), cmd) catch io.exit(126);
    }
    io.close(&slave);
    posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
    io.signal(.PIPE, posix.SIG.IGN);
    io.signal(.CHLD, onChild);
    _ = sys.close(2);
    _ = sys.setsid();
    try run(listener, master, child);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    serve(init) catch return 1;
    return 0;
}

fn serve(init: std.process.Init.Minimal) !void {
    const args = init.args.vector;
    const mode = if (args.len > 1) mem.span(args[1]) else "";
    if (mem.eql(u8, mode, "probe")) return io.writeAll(1, "zzh");
    if (args.len != 3) return error.Failed;
    const id = mem.span(args[2]);
    if (id.len != 32 or mem.findNone(u8, id, "0123456789abcdef") != null) return error.Failed;
    var address: posix.sockaddr.un = .{ .path = @splat(0) };
    if (@hasField(posix.sockaddr.un, "len")) address.len = @sizeOf(posix.sockaddr.un);
    @memcpy(address.path[0..id.len], id);
    const socket: i32 = @intCast(try io.check(sys.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0)));
    if (mem.eql(u8, mode, "resume")) {
        if (!io.ok(sys.connect(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un)))) return io.writeAll(1, "ZZH1:gone\n");
        var fds = [_]i32{ 0, 1 };
        try io.writeAll(1, "ZZH1:live\n");
        try pipes(socket, true, &fds);
        var byte: [1]u8 = undefined;
        return io.readAll(socket, &byte); // fails once the owner drops us
    }
    if (!mem.eql(u8, mode, "start")) return error.Failed;
    try io.writeAll(1, "ZZH1:init\n");
    // Command contents never pass through the bootstrap shell.
    var start: wire.Startup = undefined;
    try io.readAll(0, mem.asBytes(&start));
    const window, const len = start.decode() orelse return error.Failed;
    try io.readAll(0, command[0..len]);
    command[len] = 0;
    const env = init.environ.block.slice;
    if (env.len + 8 > environment.list.len) return error.Failed;
    @memcpy(environment.list[0..env.len], env);
    umask(0o77);
    _ = try io.check(sys.bind(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un)));
    errdefer _ = sys.unlink(@ptrCast(&address.path));
    _ = try io.check(sys.listen(socket, 2));
    const worker = try io.fork();
    if (worker == 0) {
        defer _ = sys.unlink(@ptrCast(&address.path));
        return own(socket, &start, &window, command[0..len :0]) catch io.writeAll(2, "zzh: cannot create PTY\n");
    }
    // sshd holds the channel open until this attendant exits.
    for ([_]i32{ socket, 0, 1, 2 }) |fd| _ = sys.close(fd);
    _ = io.reapAll(worker);
}
