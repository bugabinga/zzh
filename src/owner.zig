//! The only executable uploaded. No network listener, protocol interpreter for
//! shell commands, or installed service. The user's login shell owns argv policy.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const io = @import("io.zig");
const wire = @import("wire.zig");
const Udp = @import("udp.zig").Udp;
const Skip = @import("skip.zig").Skip;
const posix = std.posix;
const sys = io.sys;
const mem = std.mem;
pub const std_options = io.options;

var buffers: wire.Wire(.owner).Buffers = undefined;
pub var peer: wire.Wire(.owner) = .{ .buffers = &buffers };
var link: io.Link = .{ .rx = 0, .tx = 1 };
pub var udp: Udp(.owner) = .{};
var attachment: i32 = -1;
// SSH_CONNECTION of the current client, as whoever brought it read it.
var connection: []const u8 = "";
var brought: [384]u8 = undefined;
var chatty = true; // the client speaks every few seconds, since 0.0.6
// Every connection brings another address for the user's agent. The shell gets
// one that stays: this link beside our socket. Empty if it had none to begin with.
var agent: [:0]const u8 = "";
var agent_name: [19]u8 = undefined;
var command: [65537]u8 = undefined;
var address: posix.sockaddr.un = .{ .path = @splat(0) };
var left_at: ?i64 = null; // when the last client went away
var window: wire.Window = undefined; // of the PTY

// The companion: src/companion.zig in a process of its own. Without it, or if it
// fails, the session goes on with exact bytes.
const Mate = struct {
    skip: Skip = .{ .buffer = &answer },
    pid: ?i32 = null,
    in: i32 = -1,
    out: i32 = -1,
    // The first client may have to bring it. Datagrams wait for that, because
    // they end what the client says by ssh.
    stage: enum { new, loading, unpacking, settled } = .new,
    have: usize = 0,
    due: i64 = 0,

    var answer: [1 << 20]u8 = undefined;
    pub var image: [1 << 18]u8 = undefined;
    const name = "c-" ++ std.fmt.bytesToHex(@embedFile("companion.name")[0..8], .lower);

    fn start(self: *Mate, now: i64) !void {
        var to: [2]i32 = undefined;
        var from: [2]i32 = undefined;
        if (!self.skip.start(&peer, now)) return;
        errdefer self.skip.stop(&peer);
        _ = try io.check(sys.pipe(&to));
        _ = try io.check(sys.pipe(&from));
        self.in = to[1];
        self.out = from[0];
        const pid = try io.fork();
        if (pid == 0) {
            _ = sys.dup2(to[0], 0);
            _ = sys.dup2(from[1], 1);
            // An ssh connection ends only when nobody holds its descriptors.
            for (2..64) |fd| _ = sys.close(@intCast(fd));
            _ = sys.execve(name, &[_:null]?[*:0]const u8{name}, &[_:null]?[*:0]const u8{});
            io.exit(127);
        }
        self.pid = pid;
        io.close(&to[0]);
        io.close(&from[1]);
        try io.nonblock(self.in);
        try io.nonblock(self.out);
    }
    fn ask(self: *Mate, due: i64) void {
        peer.lack = .{ .name = mem.readInt(u64, @embedFile("companion.name")[0..8], .big), .from = @intCast(self.have) };
        self.due = due;
    }
    fn unpack(self: *Mate) !void {
        const pid = try io.fork();
        if (pid == 0) {
            var buf: [32]u8 = undefined;
            const temporary = std.fmt.bufPrintSentinel(&buf, "incoming-{d}", .{sys.getpid()}, 0) catch io.exit(1);
            const fd = io.check(sys.open(temporary, posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c_uint, 0o600))) catch io.exit(1);
            io.writeAll(@intCast(fd), image[0..self.have]) catch {};
            const script = "gzip -dc <$0 >$0.x && chmod 700 $0.x && mv -f $0.x " ++ name ++ "; s=$?; rm -f $0 $0.x; exit $s";
            _ = sys.execve("/bin/sh", &[_:null]?[*:0]const u8{ "sh", "-c", script, temporary }, &environment.list);
            io.exit(127);
        }
        self.pid = pid;
        self.stage = .unpacking;
    }
    fn turn(self: *Mate, now: i64) void {
        const status = if (self.pid) |pid| io.reap(pid, false) catch null else null;
        if (status != null) self.pid = null;
        const running = self.in >= 0;
        if (running and !self.skip.on) {
            for ([_]*i32{ &self.in, &self.out }) |fd| io.close(fd);
            if (self.pid) |pid| _ = sys.kill(pid, .KILL);
            // One that never worked must not stay in the cache.
            if (self.stage == .new or self.stage == .unpacking) _ = sys.unlink(name);
        }
        const settled = switch (self.stage) {
            .new => if (running) self.skip.ready or !self.skip.on else blk: {
                if (io.ok(sys.access(name, posix.X_OK))) self.start(now) catch {} else {
                    self.stage = .loading;
                    // The client has just come and has to unpack them all.
                    self.ask(now + 10_000);
                }
                break :blk false;
            },
            .loading => if (peer.piece) |piece| blk: {
                peer.piece = null;
                const room = image[self.have..];
                if (piece.len > room.len) break :blk true;
                @memcpy(room[0..piece.len], piece);
                self.have += piece.len;
                // A line that needs longer for a piece has better things to do.
                if (piece.len == wire.piece_size) self.ask(now + 1000) else if (self.have != 0) self.unpack() catch break :blk true;
                break :blk self.have == 0;
            } else peer.heard and now >= self.due, // a silent line is down, not slow
            .unpacking => if (running) self.skip.ready or !self.skip.on else if (status) |code| blk: {
                if (code == 0) self.start(now) catch {};
                break :blk !self.skip.on;
            } else false,
            .settled => false,
        };
        if (!settled) return;
        self.stage = .settled;
        udp.offer(&peer, connection) catch {};
    }
};
pub var mate: Mate = .{};

// Pass the new SSH pipes to the existing owner. The attendant waits on the
// control socket so sshd keeps this channel alive. No relay in the data path.
// The payload names the client, then says where it is (SSH_CONNECTION) and, on a
// second line, where its agent is.
// The socket carries the name of its current one.
fn pipes(socket: i32, comptime sending: bool, fds: *[2]i32, payload: []u8) !usize {
    const start = comptime mem.alignForward(usize, @sizeOf(sys.cmsghdr), sys.cmsg_align);
    const len = start + @sizeOf([2]i32);
    var control: [mem.alignForward(usize, len, sys.cmsg_align)]u8 align(@alignOf(sys.cmsghdr)) = @splat(0);
    const head: *sys.cmsghdr = @ptrCast(&control);
    const expected: sys.cmsghdr = .{ .len = len, .level = posix.SOL.SOCKET, .type = posix.SCM.RIGHTS };
    var vec = [_]posix.iovec{.{ .base = payload.ptr, .len = payload.len }};
    var message: posix.msghdr = .{ .name = null, .namelen = 0, .iov = &vec, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    if (sending) {
        head.* = expected;
        @memcpy(control[start..len], mem.asBytes(fds));
        if (try io.check(sys.sendmsg(socket, @ptrCast(&message), 0)) != payload.len) return error.Failed;
        return payload.len;
    } else {
        const got = try io.check(sys.recvmsg(socket, &message, 0));
        if (!std.meta.eql(head.*, expected)) return error.Failed;
        @memcpy(mem.asBytes(fds), control[start..len]);
        if (got >= 32) return got;
        for (fds) |*fd| io.close(fd);
        return error.Failed;
    }
}

fn lend(socket: []const u8) void {
    if (agent.len == 0) return;
    var path: [posix.PATH_MAX]u8 = undefined;
    _ = sys.unlink(agent);
    if (socket.len != 0) _ = sys.symlink(std.fmt.bufPrintSentinel(&path, "{s}", .{socket}, 0) catch return, agent);
}

fn drop() void {
    lend(""); // nobody else may take the place of an agent that is gone
    for ([_]*i32{ &link.rx, &link.tx, &attachment }) |fd| io.close(fd);
    left_at = left_at orelse io.millis();
    if (udp.state) |*s| { // until the client speaks again
        s.live = false;
        s.since = s.sent + 1;
    }
    peer.reconnect();
    // The client that comes back may go on with the upload.
    if (mate.stage == .loading) mate.stage = .new;
}

fn attach(listener: i32, master: i32) !void {
    var client: i32 = @intCast(try io.check(sys.accept(listener, null, null)));
    errdefer io.close(&client);
    var ready = [_]posix.pollfd{.{ .fd = client, .events = posix.POLL.IN, .revents = 0 }};
    if (try io.poll(&ready, 2000) == 0) return error.Failed;
    var fds: [2]i32 = undefined;
    var payload: [384]u8 = undefined;
    const length = pipes(client, false, &fds, &payload) catch |err| {
        // Someone only asks whether this session waits, and since when. The client
        // may be gone; its ssh can outlive it, and says nothing about it.
        if (udp.live() and !udp.answers(&peer)) drop();
        if (master < 0) return err;
        const minutes: u32 = @intCast(@divTrunc(io.millis() - (left_at orelse return err), 60_000));
        io.writeAll(client, mem.asBytes(&minutes)) catch {};
        return err;
    };
    errdefer for (&fds) |*fd| io.close(fd);
    const name = payload[0..32].*;
    const known = mem.eql(u8, &name, address.path[0..name.len]);
    if (!known) {
        // Another client may only take what nobody uses. The new name keeps
        // the old client out, should it wake up later.
        if (left_at == null or master < 0) return error.Failed;
        var renamed = address;
        renamed.path[0..name.len].* = name;
        _ = try io.check(sys.rename(@ptrCast(&address.path), @ptrCast(&renamed.path)));
        address = renamed;
    }
    try io.writeAll(fds[1], "ZZH1:live\n");
    try io.writeAll(client, "!");
    for (fds) |fd| try io.nonblock(fd);
    drop();
    if (!known) {
        if (mate.stage == .new) mate.stage = .settled; // it may not know what we ask for
        udp.close(); // the old client keeps a key
        if (!mate.skip.adopt(&peer)) {
            mate.skip.stop(&peer);
            peer = .{ .buffers = &buffers }; // it never saw the old stream
            redraw(master);
        }
    }
    const ends, const socket = mem.cutScalar(u8, payload[name.len..length], '\n') orelse .{ payload[name.len..length], "" };
    lend(socket);
    chatty = ends.len != 0;
    @memcpy(brought[0..ends.len], ends);
    connection = brought[0..ends.len];
    // While the companion is on its way only ssh can carry it, and a second offer
    // to a client that has left ssh would never be answered.
    if (mate.stage == .settled) udp.offer(&peer, connection) catch {};
    link = .{ .rx = fds[0], .tx = fds[1] };
    attachment = client;
    left_at = null;
}

// A client with an empty screen, and no companion to fill it: have the program
// redraw. The real size comes later; both changes at once would go unnoticed.
fn redraw(master: i32) void {
    window.cols -|= 1;
    io.ioctl(master, io.set_window, @intFromPtr(&window)) catch {};
    _ = io.poll(&.{}, 250) catch 0; // NetBSD vi looks after 0.1 s
    window.cols = 0;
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
    connection = environment.get("SSH_CONNECTION") orelse "";
    for ([_]i32{ master, 0, 1 }) |fd| try io.nonblock(fd);
    var status: u8 = 0;
    var tail: usize = 0;
    var heard_at = io.millis();
    while (left_at == null or io.millis() - left_at.? < wire.patience_ms) {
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
        // A returning client gets its screen first, also from an ended program.
        const owed = mate.skip.restoring and mate.skip.on;
        if (child == null and master < 0 and !owed and peer.next == peer.read) peer.status = status;
        const end = if (child != null) master else -1;
        const event = io.pump(&peer, &udp, link, end, end, listener, 500, &mate);
        const now = io.millis();
        mate.turn(now);
        udp.noted(&peer, undefined, "", now) catch {};
        if (udp.live()) {
            // The attendant keeps ssh open, but it carries nothing more.
            if (!peer.beside) for ([_]*i32{ &link.rx, &link.tx }) |fd| io.close(fd);
            left_at = null;
            if (udp.state.?.their_size.rows != 0) peer.size = udp.state.?.their_size;
        }
        if (mate.skip.restoring and !mate.skip.on) {
            mate.skip.restoring = false;
            redraw(end);
        }
        if (peer.size.rows != 0 and !std.meta.eql(peer.size, window)) {
            if (peer.size.rows != window.rows or peer.size.cols != window.cols) mate.skip.resize(&peer, peer.size);
            window = peer.size;
            if (end >= 0) io.ioctl(end, io.set_window, @intFromPtr(&window)) catch {};
        }
        if (peer.heard or left_at != null) heard_at = now;
        peer.heard = false;
        if (chatty and now - heard_at > 4 * wire.heartbeat_ms) {
            // It has everything, only its goodbye got lost.
            if (udp.live() and udp.state.?.exit_known) return;
            drop();
        }
        switch (event) {
            .ok => {},
            .accept => attach(listener, end) catch {},
            .invalid, .lost => drop(),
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
    text: [640]u8 = undefined, // SSH_TTY, TERM, COLORTERM and SSH_AUTH_SOCK, all bounded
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

fn own(listener: i32, start: *const wire.Startup, cmd: [:0]const u8) !void {
    // Stay a non-leader while opening the slave. Only the child should own it.
    var name: [64:0]u8 = undefined;
    var master, var slave = try openPty(&name);
    try io.ioctl(slave, io.set_window, @intFromPtr(&window));
    mate.skip.resize(&peer, window);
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
    if (args.len < 3) return error.Failed;
    for (args[2..]) |arg| if (mem.len(arg) != 32 or mem.findNone(u8, mem.span(arg), "0123456789abcdef") != null) return error.Failed;
    const id = mem.span(args[2]);
    if (@hasField(posix.sockaddr.un, "len")) address.len = @sizeOf(posix.sockaddr.un);
    @memcpy(address.path[0..id.len], id);
    const socket: i32 = @intCast(try io.check(sys.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0)));
    if (mem.eql(u8, mode, "ask")) {
        // One stuck session must not hold up a login.
        try io.nonblock(socket);
        _ = try io.check(sys.connect(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un)));
        try io.writeAll(socket, "?");
        var answer = [_]posix.pollfd{.{ .fd = socket, .events = posix.POLL.IN, .revents = 0 }};
        // Longer than Udp.answers takes, also on a slow machine.
        if (try io.poll(&answer, 1500) == 0) return error.Failed;
        var minutes: u32 = undefined;
        try io.readAll(socket, mem.asBytes(&minutes));
        var line: [64]u8 = undefined;
        return io.writeAll(1, try std.fmt.bufPrint(&line, "ZZH1:old {s} {d}\n", .{ id, minutes }));
    }
    const adopting = mem.eql(u8, mode, "adopt"); // and a second name: ours
    if (adopting or mem.eql(u8, mode, "resume")) {
        if (!io.ok(sys.connect(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un))))
            return if (adopting) error.Failed else io.writeAll(1, "ZZH1:gone\n");
        var fds = [_]i32{ 0, 1 };
        var payload: [384]u8 = undefined;
        const ends = init.environ.getPosix("SSH_CONNECTION") orelse "";
        const lent = init.environ.getPosix("SSH_AUTH_SOCK") orelse "";
        const text = try std.fmt.bufPrint(&payload, "{s} {s}\n{s}", .{ mem.span(args[args.len - 1]), ends[0..@min(ends.len, 128)], if (lent.len < 200) lent else "" });
        _ = try pipes(socket, true, &fds, text);
        // The owner itself says live. It hangs up at once if it refuses.
        var byte: [1]u8 = undefined;
        try io.readAll(socket, &byte);
        io.readAll(socket, &byte) catch {}; // until the owner drops us
        return;
    }
    const sharing = mem.eql(u8, mode, "share"); // the client brings its agent
    if (!sharing and !mem.eql(u8, mode, "start")) return error.Failed;
    try io.writeAll(1, "ZZH1:init\n");
    // Command contents never pass through the bootstrap shell.
    var start: wire.Startup = undefined;
    try io.readAll(0, mem.asBytes(&start));
    window, const len = start.decode() orelse return error.Failed;
    try io.readAll(0, command[0..len]);
    command[len] = 0;
    const env = init.environ.block.slice;
    if (env.len + 8 > environment.list.len) return error.Failed;
    @memcpy(environment.list[0..env.len], env);
    umask(0o77);
    _ = try io.check(sys.bind(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un)));
    errdefer _ = sys.unlink(@ptrCast(&address.path));
    const lent = environment.get("SSH_AUTH_SOCK") orelse "";
    if (sharing and lent.len != 0) if (environment.get("TMPDIR")) |here| {
        var path: [104]u8 = undefined; // no longer one fits into an address
        if (std.fmt.bufPrintSentinel(&path, "{s}/a-{s}", .{ here, id[0..16] }, 0) catch null) |stable| {
            agent = try std.fmt.bufPrintSentinel(&agent_name, "a-{s}", .{id[0..16]}, 0);
            lend(lent);
            try environment.set("SSH_AUTH_SOCK", stable);
        }
    };
    _ = try io.check(sys.listen(socket, 2));
    const worker = try io.fork();
    if (worker == 0) {
        defer _ = sys.unlink(@ptrCast(&address.path));
        return own(socket, &start, command[0..len :0]) catch io.writeAll(2, "zzh: cannot create PTY\n");
    }
    // sshd holds the channel open until this attendant exits.
    for ([_]i32{ socket, 0, 1, 2 }) |fd| _ = sys.close(fd);
    _ = io.reapAll(worker);
}
