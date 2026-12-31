//! Both ends of a session in one process, with invented time. The real Unix
//! client and helper run unchanged. Each process is a thread; one runs at a
//! time and the clock moves only when all of them wait. Pipes and sockets are
//! the kernel's own; only time, processes, datagrams and terminals are made up.
//! A seed is a world: `sim SEED 1 verbose` tells its story.
const std = @import("std");
const linux = std.os.linux;
const client = @import("client.zig");
const owner = @import("owner.zig");
const unix = @import("unix.zig");
const IN: i16 = linux.POLL.IN;
const OUT: i16 = linux.POLL.OUT;
const AF = linux.AF.UNIX;
const STREAM = linux.SOCK.STREAM;
const forever = std.math.maxInt(i64);

pub const fake_sys = Fake;
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };
var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
const gpa = arena.allocator();
fn oom() noreturn {
    @panic("out of memory");
}
fn add(list: anytype, item: anytype) void {
    list.append(gpa, item) catch oom();
}

// ---------------------------------------------------------------- processes

const Proc = struct {
    name: enum { client, ssh, helper, program, user, misfortune },
    main: *const fn () void,
    turn: std.atomic.Value(u32) = .init(0), // the baton
    stdio: [3]i32 = @splat(-1), // what it calls 0, 1 and 2
    owned: std.StaticBitSet(512) = .empty, // one table for all: who has what
    dead: bool = false,
    doomed: bool = false, // killed, and about to notice
    status: u8 = 0,
    wants: []linux.pollfd = &.{},
    deadline: i64 = 0,
    asleep: i64 = 0, // the whole computer, until then
    interrupted: bool = false,
    made: [3][2]i32 = undefined, // pipes and socket pairs since the last fork
    pipes: u8 = 0,
    udp: i32 = -1,
    port: u16 = 0,
    frozen: bool = false, // ssh: takes bytes, brings none

    fn own(p: *Proc, fd: usize) i32 {
        p.owned.set(fd);
        return @intCast(fd);
    }
    fn real(p: *const Proc, fd: i32) i32 {
        return if (fd >= 0 and fd < 3) p.stdio[@intCast(fd)] else fd;
    }
    fn close(p: *Proc, fd: i32) void {
        if (fd < 0 or !p.owned.isSet(@intCast(fd))) return;
        p.owned.unset(@intCast(fd));
        _ = linux.close(fd);
        if (fd == p.udp) p.udp = -1;
    }
};

var procs: std.ArrayList(*Proc) = .empty;
threadlocal var me: *Proc = undefined;

fn spawn(name: @FieldType(Proc, "name"), main_fn: *const fn () void, stdio: [3]i32) *Proc {
    const p = gpa.create(Proc) catch oom();
    p.* = .{ .name = name, .main = main_fn, .stdio = stdio };
    for (stdio) |fd| if (fd >= 0) p.owned.set(@intCast(fd));
    add(&procs, p);
    const start = struct {
        fn start(q: *Proc) void {
            me = q;
            park();
            me.main();
            exit(0);
        }
    }.start;
    (std.Thread.spawn(.{ .stack_size = 1 << 19 }, start, .{p}) catch oom()).detach();
    return p;
}
fn find(name: @FieldType(Proc, "name")) ?*Proc {
    var found: ?*Proc = null; // the newest still running
    for (procs.items) |p| if (p.name == name and !p.dead) {
        found = p;
    };
    return found;
}
fn hand(to: *Proc) void {
    to.turn.store(1, .release);
    _ = linux.syscall3(.futex, @intFromPtr(&to.turn), 1 | 128, 1); // wake one
}
fn park() void {
    while (me.turn.swap(0, .acquire) == 0) _ = linux.syscall4(.futex, @intFromPtr(&me.turn), 0 | 128, 0, 0);
}
fn yield() void {
    const to = pick();
    if (to != me) {
        hand(to);
        park();
    }
    if (me.doomed) exit(255);
}
fn exit(status: u8) noreturn {
    me.dead = true;
    me.status = status;
    var it = me.owned.iterator(.{});
    while (it.next()) |fd| _ = linux.close(@intCast(fd));
    hand(pick());
    while (true) park();
}
fn wait(fds: []linux.pollfd, deadline: i64) void {
    me.wants = fds;
    me.deadline = deadline;
    yield();
    me.wants = &.{};
    me.deadline = 0;
}
fn waitFor(fd: i32, events: i16) void {
    var one = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    wait(&one, forever);
}
fn sleep(ms: i64) void {
    const until = now +| ms;
    while (now < until) wait(&.{}, until);
}

// ---------------------------------------------------------------- the clock

var now: i64 = 1000;
var steps: u32 = 0; // since the clock last moved
var random: std.Random.DefaultPrng = undefined;

fn dice(n: anytype) @TypeOf(n) {
    return random.random().uintLessThan(@TypeOf(n), n);
}
fn arrives(p: *const Proc) i64 {
    var at: i64 = forever;
    for (datagrams.items) |d| if (d.to == p.port) {
        at = @min(at, d.at);
    };
    return at;
}
// A real descriptor of `p`, whoever asks.
fn revents(p: *const Proc, fd: i32, events: i16) i16 {
    if (fd < 0) return 0;
    if (fd == p.udp) return if (events & IN != 0 and arrives(p) <= now) IN else 0;
    var one = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    _ = linux.poll(&one, 1, 0);
    return one[0].revents;
}
fn runnable(p: *const Proc) bool {
    if (p.dead or now < p.asleep) return false;
    if (p.interrupted or p.doomed or now >= p.deadline) return true;
    for (p.wants) |fd| if (revents(p, fd.fd, fd.events) != 0) return true;
    return false;
}
fn pick() *Proc {
    while (true) {
        var ready: [32]*Proc = undefined;
        var n: usize = 0;
        for (procs.items) |p| if (n < ready.len and runnable(p)) {
            ready[n] = p;
            n += 1;
        };
        if (n != 0) {
            spin();
            return ready[dice(n)];
        }
        judge();
        var next: i64 = forever;
        for (procs.items) |p| if (!p.dead) {
            var at = p.deadline;
            for (p.wants) |fd| if (fd.fd == p.udp and fd.fd >= 0) {
                at = @min(at, arrives(p));
            };
            next = @min(next, @max(at, p.asleep));
        };
        if (next == forever) fail("everyone waits forever", .{});
        now = @max(now + 1, next);
        steps = 0;
    }
}
fn spin() void {
    steps += 1;
    if (steps > 100_000) fail("SPIN: {s} keeps busy and time stands still", .{@tagName(me.name)});
}

// ---------------------------------------------------------------- the calls

const Datagram = struct { at: i64, to: u16, from: u16, data: []const u8 };
var datagrams: std.ArrayList(Datagram) = .empty;
var ports: u16 = 40000;
var urandom: std.Random.DefaultPrng = undefined;
var master: i32 = -1; // the helper's end of the program's terminal

fn err(e: linux.E) usize {
    return @bitCast(-@as(isize, @backingInt(e)));
}
fn pair(buffer: u32) [2]i32 {
    var fds: [2]i32 = undefined;
    _ = linux.socketpair(AF, STREAM, 0, &fds);
    for (fds) |fd| _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&buffer), 4);
    return fds;
}
fn dup(fd: i32) i32 {
    return @intCast(linux.dup(fd));
}
fn devnull() i32 {
    return @intCast(linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0));
}
fn keep(result: usize) usize {
    if (linux.errno(result) == .SUCCESS) _ = me.own(result);
    return result;
}
fn made(fds: *[2]i32) usize {
    me.made[me.pipes] = .{ me.own(@intCast(fds[0])), me.own(@intCast(fds[1])) };
    me.pipes += 1;
    return 0;
}
// Control sockets live in the abstract namespace, apart for each world.
fn abstract(fd: i32, addr: *const anyopaque, comptime call: anytype) usize {
    var un: linux.sockaddr.un = .{ .path = @splat(0) };
    const theirs: *const linux.sockaddr.un = @ptrCast(@alignCast(addr));
    _ = std.fmt.bufPrint(un.path[1..], "zzh-sim-{d}-{s}", .{ linux.getpid(), std.mem.sliceTo(&theirs.path, 0) }) catch unreachable;
    return call(fd, @ptrCast(&un), @as(linux.socklen_t, @sizeOf(linux.sockaddr.un)));
}
fn inet(ptr: *const linux.sockaddr) *linux.sockaddr.in {
    return @ptrCast(@alignCast(@constCast(ptr)));
}
// Descriptors in a message: translate what goes, keep what comes.
fn rights(msg: anytype, comptime sending: bool) void {
    const at = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
    const bytes: [*]u8 = @ptrCast(@constCast(msg.control.?));
    for (0..2) |i| {
        const slot: *align(1) i32 = @ptrCast(bytes + at + 4 * i);
        if (sending) slot.* = me.real(slot.*) else _ = me.own(@intCast(slot.*));
    }
}
fn zero1(_: anytype) usize {
    return 0;
}
fn zero2(_: anytype, _: anytype) usize {
    return 0;
}

const Fake = struct {
    pub const timespec = linux.timespec;
    pub const cmsghdr = linux.cmsghdr;
    pub const cmsg_align = linux.cmsg_align;
    pub const SYS = linux.SYS;
    pub const CLD = linux.CLD;
    pub const listen = linux.listen;
    pub const setsockopt = linux.setsockopt;
    pub const chdir = zero1;
    pub const syscall1 = zero2;
    pub fn dup2(_: i32, _: i32) usize {
        return 0;
    }
    pub fn prctl(_: i32, _: usize, _: usize, _: usize, _: usize) usize {
        return 0;
    }
    pub fn setsid() usize {
        return 1;
    }
    pub fn rename(_: [*:0]const u8, _: [*:0]const u8) usize {
        return 0;
    }
    pub fn unlink(_: [*:0]const u8) usize {
        return 0;
    }
    pub fn execve(_: [*:0]const u8, _: [*:null]const ?[*:0]const u8, _: [*:null]const ?[*:0]const u8) usize {
        fail("execve", .{});
    }
    pub fn exit_group(code: u8) noreturn {
        exit(code);
    }

    pub fn clock_gettime(_: anytype, ts: *linux.timespec) usize {
        ts.* = .{ .sec = @intCast(@divTrunc(now, 1000)), .nsec = @intCast(@mod(now, 1000) * 1_000_000) };
        return 0;
    }
    pub fn poll(fds: [*]linux.pollfd, n: linux.nfds_t, timeout: i32) usize {
        var list: [8]linux.pollfd = undefined;
        const until = if (timeout < 0) forever else now + timeout;
        while (true) {
            var hits: usize = 0;
            for (fds[0..n], list[0..n]) |*theirs, *mine| {
                mine.* = .{ .fd = me.real(theirs.fd), .events = theirs.events, .revents = 0 };
                theirs.revents = revents(me, mine.fd, mine.events);
                hits += @intFromBool(theirs.revents != 0);
            }
            if (me.interrupted) {
                me.interrupted = false;
                return err(.INTR);
            }
            // A poll that returns at once still lets the others run.
            if (hits != 0 or now >= until) {
                yield();
                return hits;
            }
            wait(list[0..n], until);
        }
    }
    fn blocking(fd: i32) bool {
        return linux.fcntl(fd, linux.F.GETFL, 0) & @as(u32, @bitCast(linux.O{ .NONBLOCK = true })) == 0;
    }
    pub fn read(fd: i32, buf: [*]u8, len: usize) usize {
        const real = me.real(fd);
        while (len != 0 and revents(me, real, IN) == 0) {
            if (!blocking(real)) return err(.AGAIN);
            waitFor(real, IN);
        }
        // A terminal hands out little at a time.
        return linux.read(real, buf, if (real == master) @min(len, 4096) else len);
    }
    pub fn write(fd: i32, buf: [*]const u8, len: usize) usize {
        spin();
        if (fd == 2 and me.name == .client) {
            heard_client(buf[0..len]);
            return len;
        }
        const real = me.real(fd);
        while (true) {
            var n = linux.sendto(real, buf, len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
            if (linux.errno(n) == .NOTSOCK) n = linux.write(real, buf, len);
            // Linux takes keys for a program that is gone.
            if (linux.errno(n) == .PIPE and real == master) return len;
            if (linux.errno(n) != .AGAIN or !blocking(real)) return n;
            waitFor(real, OUT);
        }
    }
    pub fn close(fd: i32) usize {
        me.close(me.real(fd));
        return 0;
    }
    pub fn shutdown(fd: i32, how: i32) usize {
        return linux.shutdown(me.real(fd), how);
    }
    pub fn fcntl(fd: i32, cmd: i32, arg: usize) usize {
        return linux.fcntl(me.real(fd), cmd, arg);
    }
    pub fn pipe(fds: *[2]i32) usize {
        _ = linux.pipe(fds);
        return made(fds);
    }
    pub fn socketpair(_: u32, _: u32, _: i32, fds: *[2]i32) usize {
        fds.* = pair(1 << 16);
        return made(fds);
    }
    // There is no child to run the code after fork. Who it would become follows
    // from who forks and what it has just made: a new kind of child goes here.
    pub fn fork() usize {
        const pipes = me.pipes;
        me.pipes = 0;
        const child = switch (me.name) {
            // ssh gets a socket pair and a pipe for what it says, ssh -G a pipe.
            .client => if (pipes == 2) ssh(me.made[0][1], me.made[1][1]) else blk: {
                const text = "requesttty auto\nescapechar ~\nloglevel INFO\n";
                _ = linux.write(me.made[0][1], text, text.len);
                const done = spawn(.ssh, undefined, @splat(-1)); // never runs
                done.dead = true;
                break :blk done;
            },
            .helper => blk: {
                // The first fork: go on as the worker. The second is the shell.
                if (me.status == 0) {
                    me.status = 1;
                    return 0;
                }
                worker = me;
                break :blk spawn(.program, program, .{ program_end, dup(program_end), -1 });
            },
            else => fail("who forks here?", .{}),
        };
        return 100 + std.mem.findScalar(*Proc, procs.items, child).?;
    }
    pub fn waitpid(pid: i32, status: *i32, flags: u32) usize {
        const p = procs.items[@intCast(pid - 100)];
        while (!p.dead) {
            if (flags & linux.W.NOHANG != 0) return 0;
            sleep(1);
        }
        status.* = @as(i32, p.status) << 8;
        return @intCast(pid);
    }
    pub fn kill(pid: i32, sig: linux.SIG) usize {
        const p = procs.items[@intCast(pid - 100)];
        if (p.name == .program and sig == .HUP) hup = true;
        p.doomed = true;
        return 0;
    }
    pub fn tcgetattr(fd: i32, t: *linux.termios) usize {
        if (me.name != .client or fd > 2) return err(.NOTTY);
        t.* = std.mem.zeroes(linux.termios);
        return 0;
    }
    pub fn tcsetattr(fd: i32, when: linux.TCSA, _: *const linux.termios) usize {
        var buf: [256]u8 = undefined;
        if (when == .FLUSH) while (revents(me, me.real(fd), IN) != 0) if (linux.read(me.real(fd), &buf, buf.len) == 0) break;
        return 0;
    }
    pub fn ioctl(_: i32, request: u32, arg: usize) usize {
        if (request == linux.T.IOCGWINSZ) @as(*[4]u16, @ptrFromInt(arg)).* = if (me.name == .client) term else shell_term;
        if (request == linux.T.IOCSWINSZ) shell_term = @as(*const [4]u16, @ptrFromInt(arg)).*;
        if (request == linux.T.IOCGPTN) @as(*c_uint, @ptrFromInt(arg)).* = 0;
        return 0;
    }
    pub fn open(path: [*:0]const u8, _: linux.O, _: anytype) usize {
        const asked = std.mem.span(path);
        if (std.mem.eql(u8, asked, "/dev/ptmx")) {
            const ends = pair(1 << 14);
            master = me.own(@intCast(ends[0]));
            program_end = ends[1];
            return @intCast(master);
        }
        if (!std.mem.eql(u8, asked, "/dev/urandom")) return @intCast(me.own(@intCast(devnull())));
        var fds: [2]i32 = undefined;
        _ = linux.pipe(&fds);
        var bytes: [64]u8 = undefined;
        urandom.random().bytes(&bytes);
        _ = linux.write(fds[1], &bytes, bytes.len);
        _ = linux.close(fds[1]);
        return @intCast(me.own(@intCast(fds[0])));
    }

    pub fn socket(domain: u32, kind: u32, protocol: u32) usize {
        if (domain == AF) return keep(linux.socket(domain, kind, protocol));
        me.udp = me.own(linux.eventfd(0, 0)); // a number to wait on
        me.port = 0;
        return @intCast(me.udp);
    }
    fn assign() void {
        if (me.port != 0) return;
        me.port = ports;
        ports += 1;
    }
    pub fn bind(fd: i32, addr: *const linux.sockaddr, _: linux.socklen_t) usize {
        if (fd != me.udp) return abstract(fd, addr, linux.bind);
        assign();
        return 0;
    }
    pub fn connect(fd: i32, addr: *const anyopaque, _: linux.socklen_t) usize {
        return abstract(fd, addr, linux.connect);
    }
    pub fn accept(fd: i32, _: ?*linux.sockaddr, _: ?*linux.socklen_t) usize {
        return keep(linux.accept4(fd, null, null, 0));
    }
    pub fn sendmsg(fd: i32, msg: *const linux.msghdr_const, flags: u32) usize {
        rights(msg, true);
        return linux.sendmsg(me.real(fd), msg, flags);
    }
    pub fn recvmsg(fd: i32, msg: *linux.msghdr, flags: u32) usize {
        const n = linux.recvmsg(me.real(fd), msg, flags);
        if (linux.errno(n) == .SUCCESS and msg.controllen > @sizeOf(linux.cmsghdr)) rights(msg, false);
        return n;
    }
    pub fn getsockname(_: i32, addr: *linux.sockaddr, _: *linux.socklen_t) usize {
        inet(addr).* = .{ .port = std.mem.nativeToBig(u16, me.port), .addr = 0 };
        return 0;
    }
    pub fn sendto(_: i32, buf: [*]const u8, len: usize, _: u32, addr: *const linux.sockaddr, _: linux.socklen_t) usize {
        spin();
        assign();
        const to = std.mem.bigToNative(u16, inet(addr).port);
        const data = gpa.dupe(u8, buf[0..len]) catch oom();
        if (me.name == .client and dice(@as(u8, 20)) == 0) recorded = .{ .at = 0, .to = to, .from = 9, .data = data };
        if (net.udp and net.reachable and dice(@as(u8, 100)) >= net.loss)
            add(&datagrams, Datagram{ .at = now + net.delay + dice(@as(u8, 4)) + if (dice(@as(u8, 40)) == 0) dice(@as(u8, 100)) else 0, .to = to, .from = me.port, .data = data });
        return len;
    }
    pub fn recvfrom(_: i32, buf: [*]u8, len: usize, _: u32, addr: ?*linux.sockaddr, _: ?*linux.socklen_t) usize {
        for (datagrams.items, 0..) |d, i| if (d.to == me.port and d.at <= now) {
            const n = @min(len, d.data.len);
            @memcpy(buf[0..n], d.data[0..n]);
            if (addr) |a| inet(a).* = .{ .port = std.mem.nativeToBig(u16, d.from), .addr = 0 };
            _ = datagrams.orderedRemove(i);
            return n;
        };
        return err(.AGAIN);
    }
};

// ---------------------------------------------------------------- the actors

// The world, as the dice made it.
var net: struct { delay: i64 = 20, loss: u8 = 0, udp: bool = true, reachable: bool = true } = .{};
var habits: struct { typist: u8, unlucky: bool, output: u8, deaf: bool, quits: bool, acts: u8 } = undefined;
var calm: i64 = 0; // no promise holds before this plus the patience
var faults: u32 = 0;
var recorded: ?Datagram = null;
var id: [32:0]u8 = undefined;
var offsets: [2]u64 = undefined; // both journals begin near the end of their ring
var program_end: i32 = -1;
var worker: ?*Proc = null; // the helper that owns the program, once it has one

// What happened, for the judge.
var term: [4]u16 = .{ 24, 80, 0, 0 };
var shell_term: [4]u16 = .{ 24, 80, 0, 0 };
var typed: std.ArrayList(u8) = .empty;
var heard: std.ArrayList(u8) = .empty; // by the program
var printed: std.ArrayList(u8) = .empty;
var screen: std.ArrayList(u8) = .empty;
var resized_at: ?i64 = null;
var paused_until: i64 = 0;
var quit_at: ?i64 = null;
var exited: ?struct { at: i64, code: u8 } = null;
var hup = false;
var logins: std.ArrayList(i64) = .empty;
var broke: usize = 0; // the login that misfortune broke last
var visible: usize = 0; // the login in which ssh may ask

fn gap() i64 {
    return ([_]i64{ 1, 30, 200, 200, 1500, 7000 })[dice(@as(usize, 6))];
}

fn helper() void {
    const first = logins.items.len == 1;
    if (first) {
        const p = &owner.peer;
        p.delivered = offsets[0];
        inline for (.{ &p.base, &p.next, &p.transmitted_end }) |x| x.* = offsets[1];
    }
    var argv = [_][*:0]const u8{ "h", if (first) "start" else "resume", &id };
    var env = [_:null]?[*:0]const u8{ "HOME=/h", "SHELL=/bin/sh", "SSH_CONNECTION=10.0.0.1 9 10.0.0.2 22" };
    _ = owner.main(.{ .args = .{ .vector = &argv }, .environ = .{ .block = .{ .slice = &env } } });
}

// One login: the client's end is `near`, what ssh says goes to `log`.
fn ssh(near: i32, log: i32) *Proc {
    const server = pair(1 << 16);
    add(&logins, now);
    if (net.reachable and net.udp) calm = @min(calm, now); // no more excuses
    note("login {d}", .{logins.items.len});
    var recent: u32 = 0;
    for (logins.items) |at| recent += @intFromBool(now - at < 60_000);
    if (habits.typist == 0 and recent > 20) fail("HAMMERING: {d} logins in a minute", .{recent});
    const p = spawn(.ssh, relay, .{ dup(near), server[0], dup(log) });
    if (net.reachable) _ = spawn(.helper, helper, .{ server[1], dup(server[1]), devnull() }) else _ = p.own(@intCast(server[1]));
    return p;
}
fn say(text: []const u8) void {
    _ = linux.write(me.stdio[2], text.ptr, text.len);
}
// ssh and sshd in one: bytes cross after the delay, until something breaks.
fn relay() void {
    if (!net.reachable) {
        sleep(5000);
        say("ssh: connect to host lab port 22: Connection timed out\r\n");
        exit(255);
    }
    say("Authenticated to lab ([10.0.0.2]:22) using \"publickey\".\r\n");
    const Held = struct { at: i64, data: []const u8 };
    var held: [2]std.ArrayList(Held) = .{ .empty, .empty }; // on the way to side 0 and 1
    // uname, the cached helper and two round trips of ssh, roughly
    add(&held[0], Held{ .at = now + 4 * net.delay, .data = "ZZH1:go00\n" });
    var ended: [2]bool = .{ false, false };
    while (true) {
        var fds: [2]linux.pollfd = undefined;
        var until: i64 = forever;
        for (0..2) |side| {
            const out = held[side].items;
            var events: i16 = 0;
            if (!me.frozen and !ended[side] and held[1 - side].items.len < 8) events |= IN;
            if (!me.frozen and out.len != 0) {
                if (out[0].at <= now) events |= OUT else until = @min(until, out[0].at);
            }
            fds[side] = .{ .fd = if (events != 0) @intCast(side) else -1, .events = events, .revents = 0 };
        }
        _ = Fake.poll(&fds, 2, if (until == forever) 100 else @intCast(until - now));
        if (me.frozen) continue;
        for (0..2) |side| {
            const out = &held[side];
            if (out.items.len != 0 and out.items[0].at <= now and fds[side].revents & OUT != 0) {
                if (out.items[0].data.len == 0) exit(0); // the end has arrived
                const n = Fake.write(@intCast(side), out.items[0].data.ptr, out.items[0].data.len);
                if (linux.errno(n) != .SUCCESS) exit(255);
                out.items[0].data = out.items[0].data[n..];
                if (out.items[0].data.len == 0) _ = out.orderedRemove(0);
            }
            if (fds[side].events & IN == 0 or fds[side].revents & ~OUT == 0) continue;
            var buf: [16384]u8 = undefined;
            const n = Fake.read(@intCast(side), &buf, buf.len);
            // An empty piece is the end: it travels like the rest.
            ended[side] = linux.errno(n) != .SUCCESS or n == 0;
            const got = if (ended[side]) 0 else n;
            add(&held[1 - side], Held{ .at = now + net.delay, .data = gpa.dupe(u8, buf[0..got]) catch oom() });
        }
    }
}

// Writes what it likes, takes the keys unless deaf, and ends.
fn program() void {
    var out: [120_000]u8 = undefined;
    const unread: i64 = if (habits.deaf) 4096 else forever;
    for (0..habits.acts) |_| {
        take(&heard, gap(), unread);
        const n = 1 + dice(([_]usize{ 8, 200, 3000, 12000, out.len })[habits.output]);
        for (out[0..n], 0..) |*c, i| c.* = if (n > 512 and i % 512 < 200) dice(@as(u8, 255)) else 'a' + @as(u8, @intCast((printed.items.len + i) % 23));
        var sent: usize = 0;
        while (sent < n) {
            const k = Fake.write(1, out[sent..n].ptr, n - sent);
            if (linux.errno(k) != .SUCCESS) exit(1);
            printed.appendSlice(gpa, out[sent..][0..k]) catch oom();
            sent += k;
        }
    }
    take(&heard, if (dice(@as(u8, 2)) == 0) 5 else 40_000, unread);
    if (habits.quits) take(&heard, forever, unread);
    exited = .{ .at = now, .code = dice(@as(u8, 100)) };
    note("program exits {d}", .{exited.?.code});
    worker.?.interrupted = true; // SIGCHLD
    exit(exited.?.code);
}
// Reads fd 0 into `list` for `ms`, but no more than a terminal holds unread.
fn take(list: *std.ArrayList(u8), ms: i64, most: i64) void {
    const until = now +| ms;
    while (now < until) {
        var fd = [_]linux.pollfd{.{ .fd = me.stdio[0], .events = if (list.items.len < most) IN else 0, .revents = 0 }};
        wait(&fd, until);
        if (revents(me, fd[0].fd, fd[0].events) & IN == 0) continue;
        var buf: [16384]u8 = undefined;
        const n = Fake.read(0, &buf, if (list == &heard) 256 else buf.len);
        if (n == 0 or linux.errno(n) != .SUCCESS) return sleep(until - now);
        list.appendSlice(gpa, buf[0..n]) catch oom();
    }
}

// Reads the terminal, types, resizes, looks away and sometimes quits.
fn user() void {
    for (0..habits.acts) |_| {
        take(&screen, gap(), forever);
        if (habits.typist != 0 and dice(@as(u8, if (habits.typist == 1) 8 else 2)) == 0) type_keys("keys\r"[0 .. 1 + dice(@as(usize, 4))]);
        switch (dice(@as(u8, 40))) {
            0 => {
                term[1] = 40 + dice(@as(u16, 100));
                resized_at = now;
                if (find(.client) != null) _ = linux.tgkill(linux.getpid(), client_tid, .WINCH);
            },
            1 => {
                const ms = 500 + dice(@as(u16, 8000));
                note("user looks away for {d} ms", .{ms});
                paused_until = now + ms;
                calm = @max(calm, paused_until);
                sleep(ms / 2);
                if (habits.typist != 0) type_keys("k"); // blind
                sleep(ms - ms / 2);
            },
            else => {},
        }
    }
    if (habits.quits) {
        take(&screen, gap(), forever);
        note("user quits", .{});
        type_keys("\r~."); // ~. counts at the start of a line
        typed.shrinkRetainingCapacity(typed.items.len - 2);
        quit_at = now;
    }
    take(&screen, forever, forever);
}
fn type_keys(keys: []const u8) void {
    typed.appendSlice(gpa, keys) catch oom();
    _ = Fake.write(1, keys.ptr, keys.len);
}

// What ssh says when its keepalives give up.
fn time_out(p: *Proc) void {
    if (p.dead or p.doomed) return;
    const text = "Timeout, server lab not responding.\r\n";
    _ = linux.write(p.stdio[2], text, text.len);
    p.doomed = true;
}
fn misfortune() void {
    while (true) {
        sleep(200 + dice(@as(u16, 4000)));
        // Someone on the path sends an old datagram again, from elsewhere.
        if (recorded) |d| if (dice(@as(u8, 4)) == 0) add(&datagrams, Datagram{ .at = now + 2 * net.delay + 5, .to = d.to, .from = d.from, .data = d.data });
        if (!habits.unlucky or dice(@as(u8, 3)) != 0) continue;
        faults += 1;
        const live = unix.udp.live() and net.udp;
        const long = if (dice(@as(u8, 30)) == 0) 60_000 + @as(i64, dice(@as(u32, 3_600_000))) else 500 + @as(i64, dice(@as(u16, 20_000)));
        const kind = dice(@as(u8, 6));
        note("misfortune {d}, {d} ms", .{ kind, long });
        const c = find(.ssh);
        if (kind < 4 and c != null) broke = logins.items.len;
        switch (kind) {
            // The connection ends; the server may or may not hear of it.
            0, 1 => if (c) |p| {
                const text = "Connection to lab closed by remote host.\r\n";
                _ = linux.write(p.stdio[2], text, text.len);
                // Holding the server's end open, unread, hides the loss from it.
                if (kind == 1) _ = me.own(@intCast(dup(p.stdio[1])));
                p.doomed = true;
                calm = @max(calm, now);
            },
            // It freezes until ssh's keepalives give up on it.
            2 => if (c) |p| {
                p.frozen = true;
                calm = @max(calm, if (live) now else now + 13_000);
                sleep(10_000);
                time_out(p);
            },
            // The network goes away. ssh waits it out, or says so at once.
            3 => {
                net.reachable = false;
                calm = @max(calm, now + long + 13_000);
                if (c) |p| p.frozen = true;
                if (c) |p| if (dice(@as(u8, 3)) == 0) time_out(p);
                sleep(long);
                net.reachable = true;
                if (c) |p| if (long <= 10_000) {
                    p.frozen = false;
                } else time_out(p);
            },
            4 => {
                net.udp = false;
                calm = @max(calm, now + long + 13_000);
                sleep(long);
                net.udp = true;
            },
            else => if (find(.client)) |p| {
                p.asleep = now + long; // a closed laptop
                calm = @max(calm, p.asleep + 13_000);
            },
        }
    }
}

// ---------------------------------------------------------------- the judge

var progress: struct { len: usize = 0, at: i64 = 0, behind: ?i64 = null } = .{};
var client_done = false;
var client_tid: i32 = 0;
var seed: u64 = 0;
var verbose = false;

fn fail(comptime why: []const u8, args: anytype) noreturn {
    std.debug.print("seed {d} at {d} ms: " ++ why ++ " (delay {d}, loss {d}%, udp {}, faults {d}, logins {d}, screen {d}/{d})\n", .{seed} ++ .{now - 1000} ++ args ++ .{ net.delay, net.loss, net.udp, faults, logins.items.len, screen.items.len, printed.items.len });
    linux.exit_group(1);
}
fn note(comptime fmt: []const u8, args: anytype) void {
    if (verbose) std.debug.print("{d:8} " ++ fmt ++ "\n", .{now - 1000} ++ args);
}
fn heard_client(text: []const u8) void {
    note("client says: {s}", .{std.mem.trim(u8, text, "\r\n")});
    if (std.mem.find(u8, text, "ssh asking") != null) visible = logins.items.len + 1;
}
// A working network may take a retransmission timeout at its longest, and
// many of them when datagrams get lost.
fn late(since: i64) bool {
    const slack: i64 = if (net.loss == 0) 2500 else if (net.loss < 10) 9000 else 15_000;
    return net.reachable and now - @max(since, calm) > 12 * net.delay + slack;
}

// Whenever everyone waits and the clock is about to move.
fn judge() void {
    if (!std.mem.startsWith(u8, printed.items, screen.items)) fail("WRONG BYTES on the screen", .{});
    if (!std.mem.startsWith(u8, typed.items, heard.items)) fail("WRONG KEYS at the program", .{});
    if (screen.items.len != progress.len) progress = .{ .len = screen.items.len, .at = now, .behind = progress.behind };
    progress.behind = if (screen.items.len == printed.items.len) null else progress.behind orelse now;
    if (now > 6 * 3_600_000) fail("the world does not end", .{});
    if (quit_at) |at| {
        if (hup) linux.exit_group(0);
        if (late(at)) fail("QUIT never reached the program", .{});
    }
    if (client_done or quit_at != null) return;
    const clean = faults == 0 and net.loss == 0;
    if (clean and net.udp and paused_until == 0 and now > 20_000 and exited == null and !unix.udp.live()) fail("datagrams never took over", .{});
    if (resized_at) |at| if (exited == null and late(at) and shell_term[1] != term[1]) fail("RESIZE lost", .{});
    if (clean and !habits.deaf and paused_until == 0 and logins.items.len > 1) fail("NEEDLESS LOGIN", .{});
    // Slow is allowed, standing still is not.
    if (now < paused_until) return;
    if (progress.behind) |since| if (late(@max(since, progress.at))) fail("STALL: output does not reach the screen", .{});
    if (exited) |x| if (late(@max(x.at, progress.at) + 400)) fail("LATE: exit status", .{});
}

fn run_client() void {
    client_tid = linux.gettid();
    const p = &client.peer;
    p.delivered = offsets[1];
    inline for (.{ &p.base, &p.next, &p.transmitted_end }) |x| x.* = offsets[0];
    var argv = [_][*:0]const u8{ "zzh", "lab" };
    const status = client.run(&argv);
    client_done = true;
    const started = worker != null;
    if (quit_at != null) {
        if (status != 255) fail("status {d} after ~.", .{status});
        // Before the two ends have met there is nothing to tell the server.
        if (!started or !p.synced) linux.exit_group(0);
        exit(status); // the program must still hear of it
    }
    // As ssh would: the login that was to start the program broke, or the one
    // visible attempt to return did.
    if (status == 255 and (broke == logins.items.len and broke == visible or faults != 0 and !started)) linux.exit_group(2);
    const x = exited orelse fail("client ended with {d} although the program lives", .{status});
    if (status != x.code) fail("status {d}, the program said {d}", .{ status, x.code });
    sleep(@max(0, paused_until - now) + 100); // the user reads the rest
    if (!std.mem.eql(u8, screen.items, printed.items)) fail("LOST output at exit", .{});
    linux.exit_group(0);
}
// ---------------------------------------------------------------- a world

fn world() noreturn {
    random = .init(seed);
    urandom = .init(seed ^ 0x5555);
    var copy = urandom;
    var bytes: [16]u8 = undefined;
    copy.random().bytes(&bytes);
    @memcpy(&id, &std.fmt.bytesToHex(bytes, .lower));
    id[32] = 0;

    net.delay = ([_]i64{ 1, 5, 20, 50, 150, 300 })[dice(@as(usize, 6))];
    net.loss = ([_]u8{ 0, 0, 5, 20 })[dice(@as(usize, 4))];
    net.udp = dice(@as(u8, 8)) != 0;
    habits = .{ .typist = dice(@as(u8, 3)), .unlucky = dice(@as(u8, 3)) == 0, .output = dice(@as(u8, 5)), .deaf = dice(@as(u8, 10)) == 0, .quits = false, .acts = 2 + dice(@as(u8, 24)) };
    habits.quits = !habits.unlucky and net.loss == 0 and dice(@as(u8, 6)) == 0;
    offsets = .{ (64 << 10) - 1 - dice(@as(u64, 100)), (4 << 20) - 1 - dice(@as(u64, 100)) };
    note("delay {d}, loss {d}%, udp {}, {any}", .{ net.delay, net.loss, net.udp, habits });

    const terminal = pair(1 << 12);
    _ = spawn(.user, user, .{ terminal[1], dup(terminal[1]), -1 });
    _ = spawn(.misfortune, misfortune, @splat(-1));
    const c = spawn(.client, run_client, .{ terminal[0], dup(terminal[0]), devnull() });
    _ = linux.syscall1(.alarm, 30); // real seconds: a loop that calls nothing
    hand(c);
    while (true) _ = linux.syscall4(.ppoll, 0, 0, 0, 0);
}

// Worlds are independent: one forked process each, as many at once as CPUs.
pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    const first = try std.fmt.parseInt(u64, args.next() orelse "0", 10);
    const end = first + try std.fmt.parseInt(u64, args.next() orelse "3000", 10);
    verbose = args.next() != null;
    const jobs = @min(try std.Thread.getCpuCount(), 64);
    var next = first;
    var running: usize = 0;
    var failed: u64 = 0;
    var gave_up: u64 = 0;
    var seeds: [64]struct { pid: i32 = 0, seed: u64 = 0 } = @splat(.{});
    while (true) {
        while (running < jobs and next < end and failed < 20) : (next += 1) {
            seed = next;
            const child: i32 = @intCast(linux.fork());
            if (child == 0) world();
            for (&seeds) |*slot| if (slot.pid == 0) {
                slot.* = .{ .pid = child, .seed = next };
                break;
            };
            running += 1;
        }
        if (running == 0) break;
        var status: u32 = 0;
        const pid: i32 = @intCast(linux.waitpid(-1, @ptrCast(&status), 0));
        running -= 1;
        failed += @intFromBool(status != 0 and status != 2 << 8);
        gave_up += @intFromBool(status == 2 << 8);
        for (&seeds) |*slot| if (slot.pid == pid) {
            // 6: a panic, printed above. 14: a loop that calls nothing.
            if (status & 0x7f != 0) std.debug.print("seed {d}: died of signal {d}\n", .{ slot.seed, status & 0x7f });
            slot.pid = 0;
        };
    }
    std.debug.print("{d} of {d} worlds failed; in {d} zzh gave up after logins broke\n", .{ failed, next - first, gave_up });
    if (failed != 0) std.process.exit(1);
}
