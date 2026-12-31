//! Descriptors and processes for both Unix roles. Linux makes raw system calls;
//! macOS and the BSDs only promise a stable ABI through their own libc.
const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");
const posix = std.posix;
// The simulator (sim.zig) answers these calls itself.
pub const sys = if (@hasDecl(@import("root"), "fake_sys")) @import("root").fake_sys else posix.system;

// Zig's startup would raise the inherited stack limit and install handlers.
// Every shell and delegated ssh descends from us: leave their world alone.
// build.zig requests the zero stack size that disables the first of these.
pub const options: std.Options = .{ .logFn = quiet, .enable_segfault_handler = false, .signal_stack_size = null };
pub fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub fn check(result: anytype) error{ Interrupted, WouldBlock, HungUp, Failed }!usize {
    return switch (posix.errno(result)) {
        .SUCCESS => @intCast(result),
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        .IO => error.HungUp,
        else => error.Failed,
    };
}
pub fn ok(result: anytype) bool {
    return posix.errno(result) == .SUCCESS;
}

pub fn exit(code: u8) noreturn {
    if (builtin.link_libc) sys._exit(code) else sys.exit_group(code);
}
pub fn close(fd: *i32) void {
    if (fd.* >= 0) _ = sys.close(fd.*);
    fd.* = -1;
}
pub fn open(path: [*:0]const u8, flags: posix.O) !i32 {
    return @intCast(try check(sys.open(path, flags, @as(c_uint, 0))));
}
pub fn nonblock(fd: i32) !void {
    const flags = try check(sys.fcntl(fd, posix.F.GETFL, @as(usize, 0)));
    const bit: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    _ = try check(sys.fcntl(fd, posix.F.SETFL, flags | bit));
}
pub fn ioctl(fd: i32, request: u32, arg: usize) !void {
    _ = try check(sys.ioctl(fd, if (builtin.link_libc) @as(c_int, @bitCast(request)) else request, arg));
}
// One value on macOS and every BSD; std omits both for macOS.
pub const set_controlling: u32 = if (builtin.os.tag == .linux) posix.T.IOCSCTTY else 0x20007461;
pub const set_window: u32 = if (builtin.os.tag == .linux) posix.T.IOCSWINSZ else 0x80087467;
// Time asleep counts, setting the clock does not. FreeBSD's monotonic clock does
// both. macOS derives its own from the wall clock, but the raw one is right.
const clock: posix.clockid_t = switch (builtin.os.tag) {
    .linux => .BOOTTIME,
    .macos => .MONOTONIC_RAW,
    else => .MONOTONIC,
};
pub fn millis() i64 {
    var ts: sys.timespec = undefined;
    _ = sys.clock_gettime(clock, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1000000);
}
pub fn poll(fds: []posix.pollfd, timeout: i32) !usize {
    return check(sys.poll(fds.ptr, @intCast(fds.len), timeout));
}
pub fn readAll(fd: i32, buf: []u8) !void {
    var n: usize = 0;
    while (n < buf.len) {
        const got = check(sys.read(fd, buf[n..].ptr, buf.len - n)) catch |err|
            if (err == error.Interrupted) continue else return err;
        if (got == 0) return error.Failed;
        n += got;
    }
}
pub fn writeAll(fd: i32, buf: []const u8) !void {
    var n: usize = 0;
    while (n < buf.len) n += check(sys.write(fd, buf[n..].ptr, buf.len - n)) catch |err|
        if (err == error.Interrupted) continue else return err;
}

pub fn signal(sig: posix.SIG, handler: ?posix.Sigaction.handler_fn) void {
    posix.sigaction(sig, &.{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 }, null);
}

pub fn fork() !i32 {
    return @intCast(try check(sys.fork()));
}
// Null while the child runs. Signals report as 255, like ssh.
pub fn reap(pid: i32, wait: bool) !?u8 {
    const flags: u8 = if (wait) 0 else posix.W.NOHANG;
    if (!builtin.link_libc and !@hasField(sys.SYS, "wait4")) {
        // riscv32 postdates wait4.
        var info: posix.siginfo_t = undefined;
        info.fields.common.first.piduid.pid = 0;
        _ = try check(sys.waitid(.PID, pid, &info, flags | posix.W.EXITED, null));
        if (info.fields.common.first.piduid.pid == 0) return null;
        return if (info.code == @backingInt(sys.CLD.EXITED)) @truncate(@as(u32, @bitCast(info.fields.common.second.sigchld.status))) else 255;
    }
    var status: i32 = 0;
    if (try check(sys.waitpid(pid, &status, flags)) == 0) return null;
    const s: u32 = @bitCast(status);
    return if (posix.W.IFEXITED(s)) posix.W.EXITSTATUS(s) else 255;
}
pub fn reapAll(pid: i32) u8 {
    while (true) return (reap(pid, true) catch |err| if (err == error.Interrupted) continue else return 255) orelse continue;
}

// Nine bytes cross ABIs: present, disabled, utf8, ixon, erase, intr, kill, eof,
// susp. A zero first byte requests PTY defaults. std lacks FreeBSD's IUTF8.
const Input = @FieldType(posix.termios, "iflag");
const InputBits = @typeInfo(Input).@"struct".backing_integer.?;
const utf8: InputBits = switch (builtin.os.tag) {
    .netbsd, .openbsd => 0,
    else => 0x4000,
};
const disabled: u8 = if (builtin.os.tag == .linux) 0 else 0xff;
const special = [_]posix.V{ .ERASE, .INTR, .KILL, .EOF, .SUSP };

pub fn getModes(t: *const posix.termios) [9]u8 {
    var modes: [9]u8 = .{ 1, disabled, @intFromBool(@as(InputBits, @bitCast(t.iflag)) & utf8 != 0), @intFromBool(t.iflag.IXON) } ++ @as([5]u8, undefined);
    for (special, modes[4..]) |key, *mode| mode.* = t.cc[@backingInt(key)];
    return modes;
}
pub fn setModes(modes: *const [9]u8) !void {
    if (modes[0] == 0) return;
    var t: posix.termios = undefined;
    _ = try check(sys.tcgetattr(0, &t));
    t.iflag.IXON = modes[3] != 0;
    const bits: InputBits = @bitCast(t.iflag);
    t.iflag = @bitCast(if (modes[2] != 0) bits | utf8 else bits & ~utf8);
    for (special, modes[4..]) |key, mode| t.cc[@backingInt(key)] = if (mode == modes[1]) disabled else mode;
    _ = try check(sys.tcsetattr(0, .NOW, &t));
}

// Sockets of the fast path.
pub const net = struct {
    const Storage = @import("udp.zig").Storage;
    pub const Socket = i32;
    pub const none = -1;
    pub const millis = @import("io.zig").millis;

    pub fn open(v6: bool) !Socket {
        var fd: i32 = @intCast(try check(sys.socket(if (v6) posix.AF.INET6 else posix.AF.INET, posix.SOCK.DGRAM, 0)));
        errdefer net.close(&fd);
        try nonblock(fd);
        _ = sys.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
        const room: c_int = 1 << 20;
        _ = sys.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVBUF, @ptrCast(&room), @sizeOf(c_int));
        return fd;
    }
    pub fn close(fd: *Socket) void {
        @import("io.zig").close(fd);
    }
    pub fn bind(fd: Socket, to: *const Storage) !void {
        _ = try check(sys.bind(fd, &to.any, to.len()));
    }
    pub fn name(fd: Socket, storage: *Storage) !void {
        var len: posix.socklen_t = @sizeOf(Storage);
        _ = try check(sys.getsockname(fd, &storage.any, &len));
    }
    pub fn send(fd: Socket, data: []const u8, to: *const Storage) void {
        _ = sys.sendto(fd, data.ptr, data.len, 0, &to.any, to.len());
    }
    pub fn receive(fd: Socket, buf: []u8, from: *Storage) !usize {
        var len: posix.socklen_t = @sizeOf(Storage);
        return check(sys.recvfrom(fd, buf.ptr, buf.len, 0, &from.any, &len));
    }
};

pub const Link = struct { rx: i32, tx: i32 };
pub const Event = enum { ok, lost, invalid, end, eof, failure, accept };

// Beside datagrams a dead ssh is no news.
pub fn gone(w: anytype, event: Event) Event {
    if (!w.beside) return event;
    w.leave();
    return .ok;
}

// A reader can stall independently of the opposite direction. A full journal
// disables only source reads: peer receipts and keypresses still flow.
// The owner has a `mate`, the companion, which may move output while we wait.
pub fn pump(w: anytype, udp: anytype, ssh: Link, src: i32, dst: i32, listener: i32, limit: i32, mate: anytype) Event {
    const paired = @TypeOf(mate) != @TypeOf(null);
    const IN = posix.POLL.IN;
    const OUT = posix.POLL.OUT;
    var timeout = limit;
    // After PTY exit there is no sink. Retire queued type-ahead so that it
    // cannot obscure the final receipt or EOF behind a full record.
    if (dst < 0) w.consumed(w.sinkBuf().len);
    const idle = w.sinkBuf().len == 0;
    switch (udp.turn(w, &timeout)) {
        .ok => {},
        .end => return .end,
        .resize, .invalid => return .invalid,
    }
    if (idle and w.sinkBuf().len != 0) return .ok; // the caller looks before we write
    var output: []const u8 = "";
    if (paired) {
        const before = w.next;
        mate.skip.turn(w, millis(), &timeout);
        if (w.next != before and udp.live()) timeout = 0; // a datagram can take it
        output = mate.skip.output(w);
    }
    const source = w.sourceBuf();
    const link: Link = if (udp.live() and !w.beside) .{ .rx = -1, .tx = -1 } else ssh;
    const sink = w.sinkBuf();
    const rx = w.receiveBuf();
    const tx: []const u8 = if (link.tx >= 0) w.pollTransmit(millis(), &timeout) else "";
    var fds = [_]posix.pollfd{
        .{ .fd = if (source.len != 0) src else -1, .events = IN, .revents = 0 },
        .{ .fd = if (sink.len != 0) dst else -1, .events = OUT, .revents = 0 },
        .{ .fd = link.rx, .events = if (rx.len != 0) IN else 0, .revents = 0 },
        .{ .fd = if (tx.len != 0) link.tx else -1, .events = OUT, .revents = 0 },
        .{ .fd = listener, .events = IN, .revents = 0 },
        .{ .fd = if ((sink.len == 0 or !paired) and udp.state != null) udp.fd else -1, .events = IN, .revents = 0 },
        .{ .fd = if (paired and output.len != 0) mate.in else -1, .events = OUT, .revents = 0 },
        .{ .fd = if (paired) mate.out else -1, .events = IN, .revents = 0 },
    };
    _ = poll(&fds, timeout) catch |err| return if (err == error.Interrupted) .ok else .failure;
    if (paired) {
        const now = millis();
        if (fds[6].revents != 0) {
            if (check(sys.write(mate.in, output.ptr, output.len))) |n| mate.skip.took(n, now) else |err| if (!retry(err)) mate.skip.stop(w);
        }
        if (fds[7].revents != 0 and mate.skip.on) {
            const buf = mate.skip.answerBuf();
            const got: ?usize = check(sys.read(mate.out, buf.ptr, buf.len)) catch |err| if (retry(err)) null else 0;
            if (got) |n| if (n == 0) mate.skip.stop(w) else mate.skip.answered(w, n, now);
        }
    }
    if (fds[4].revents != 0) return .accept;
    if (rx.len == 0 and fds[2].revents != 0) return gone(w, .lost);
    if (fds[1].revents != 0) {
        if (check(sys.write(dst, sink.ptr, sink.len))) |n| {
            if (n == 0) return .failure;
            w.consumed(n);
        } else |err| switch (err) {
            error.Interrupted, error.WouldBlock => {},
            error.HungUp => return if (listener >= 0) .eof else .failure,
            error.Failed => return .failure,
        }
    }
    if (fds[3].revents != 0) {
        if (check(sys.write(link.tx, tx.ptr, tx.len))) |n| {
            if (n == 0) return gone(w, .lost);
            w.transmitted(n);
        } else |err| if (!retry(err)) return gone(w, .lost);
    }
    if (fds[2].revents != 0) {
        if (check(sys.read(link.rx, rx.ptr, rx.len))) |n| {
            if (n == 0) return gone(w, .lost);
            var size: wire.Window = undefined;
            switch (w.received(n, &size)) {
                .ok => {},
                .resize => w.size = size,
                .end => return .end,
                .invalid => return gone(w, .invalid),
            }
        } else |err| if (!retry(err)) return gone(w, .lost);
    }
    if (fds[0].revents != 0) {
        // A PTY master yields at most 4 KiB per read. Gather a whole record:
        // fewer wakeups, better compression. A terminal's stdin may block.
        var buf = w.sourceBuf(); // the companion may have moved it
        var room: usize = if (listener >= 0) buf.len else 0;
        // A client that has just come back may leave no room. An empty read would
        // look like the end of the program.
        while (buf.len != 0) {
            const n = check(sys.read(src, buf.ptr, buf.len)) catch |err|
                return if (retry(err)) .ok else if (err == error.HungUp) .eof else .failure;
            if (n == 0) return .eof;
            w.sourced(n);
            room -|= n;
            buf = w.sourceBuf();
            buf = buf[0..@min(buf.len, room)];
        }
    }
    return .ok;
}
pub fn retry(err: anyerror) bool {
    return err == error.Interrupted or err == error.WouldBlock;
}
