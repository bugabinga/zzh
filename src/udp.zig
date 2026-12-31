//! Sockets for the fast path. ssh introduces the two ends to each other: the
//! server names its address, the client its port and a fresh key.
const std = @import("std");
const mem = std.mem;
const wire = @import("wire.zig");
const fast = @import("fast.zig");
const posix = std.posix;
const net = if (@import("builtin").os.tag == .windows) @import("win32.zig").net else @import("io.zig").net;

const Address = struct {
    v6: bool,
    ip: [16]u8 = @splat(0), // the first four for IPv4
    port: u16 = 0,

    // As sshd prints them. Not for people: no names, no zones.
    fn parse(text: []const u8) !Address {
        var self: Address = .{ .v6 = mem.findScalar(u8, text, ':') != null };
        if (!self.v6) {
            var parts = mem.splitScalar(u8, text, '.');
            for (self.ip[0..4]) |*byte| byte.* = try std.fmt.parseInt(u8, parts.next() orelse return error.Failed, 10);
            return if (parts.next() == null) self else error.Failed;
        }
        const left, const right = mem.cut(u8, text, "::") orelse .{ text, null };
        const n = try groups(left, &self.ip);
        if (right) |rest| {
            var tail: [16]u8 = undefined;
            const m = try groups(rest, &tail);
            if (n + m > 14) return error.Failed;
            @memcpy(self.ip[16 - m ..], tail[0..m]);
        } else if (n != 16) return error.Failed;
        return self;
    }
    fn groups(text: []const u8, out: *[16]u8) !usize {
        if (text.len == 0) return 0;
        var n: usize = 0;
        var parts = mem.splitScalar(u8, text, ':');
        while (parts.next()) |part| : (n += 2) {
            if (n == 16) return error.Failed;
            mem.writeInt(u16, out[n..][0..2], try std.fmt.parseInt(u16, part, 16), .big);
        }
        return n;
    }

    fn native(self: *const Address) Storage {
        var storage = mem.zeroes(Storage);
        const port = mem.nativeToBig(u16, self.port);
        if (self.v6) storage.in6 = .{ .port = port, .flowinfo = 0, .addr = self.ip, .scope_id = 0 } else storage.in = .{ .port = port, .addr = @bitCast(self.ip[0..4].*) };
        return storage;
    }
    fn from(storage: *const Storage) Address {
        if (storage.any.family == posix.AF.INET6)
            return .{ .v6 = true, .ip = storage.in6.addr, .port = mem.bigToNative(u16, storage.in6.port) };
        var self: Address = .{ .v6 = false, .port = mem.bigToNative(u16, storage.in.port) };
        self.ip[0..4].* = @bitCast(storage.in.addr);
        return self;
    }
};
pub const Storage = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,

    pub fn len(self: *const Storage) u8 {
        return if (self.any.family == posix.AF.INET6) @sizeOf(posix.sockaddr.in6) else @sizeOf(posix.sockaddr.in);
    }
};

test "addresses as sshd prints them" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "192.168.0.7", "c0a80007000000000000000000000000" },
        .{ "2001:db8::1234", "20010db8000000000000000000001234" },
        .{ "2001:db8::", "20010db8000000000000000000000000" },
        .{ "::1", "00000000000000000000000000000001" },
        .{ "1:2:3:4:5:6:7:8", "00010002000300040005000600070008" },
    }) |case| {
        const got = try Address.parse(case[0]);
        try std.testing.expectEqualStrings(case[1], &std.fmt.bytesToHex(got.ip, .lower));
        try std.testing.expectEqual(mem.findScalar(u8, case[0], ':') != null, got.v6);
    }
    for ([_][]const u8{ "", "UNKNOWN", "1.2.3", "1.2.3.4.5", "1.2.3.256", "1:2", "1:2:3:4:5:6:7:8:9", "1:2:3:4::5:6:7:8:9", "fe80::1%eth0", ":::" }) |bad|
        try std.testing.expect(std.meta.isError(Address.parse(bad)));
}

pub fn Udp(comptime role: wire.Role) type {
    return struct {
        const Self = @This();
        const Peer = wire.Wire(role);
        fd: net.Socket = net.none,
        v6: bool = false,
        to: Address = undefined,
        state: ?fast.Fast(role) = null,
        busy_since: ?i64 = null, // the sink

        pub fn close(self: *Self) void {
            net.close(&self.fd);
            self.state = null;
        }
        pub fn live(self: *const Self) bool {
            return if (self.state) |*s| s.live else false;
        }
        // The other end spoke within this time.
        pub fn recent(self: *const Self, since: i64) bool {
            return self.live() and self.state.?.seen_at > since;
        }

        fn port(self: *Self) !u16 {
            var storage: Storage = undefined;
            try net.name(self.fd, &storage);
            return Address.from(&storage).port;
        }
        // A lost network looks like any other loss.
        fn send(self: *Self, data: []const u8) void {
            net.send(self.fd, data, &self.to.native());
        }

        // Owner: `ends` is SSH_CONNECTION, client address and port, then ours.
        pub fn offer(self: *Self, w: *Peer, ends: []const u8) !void {
            var it = mem.tokenizeScalar(u8, ends, ' ');
            const theirs: Address = try .parse(it.next() orelse return error.Failed);
            _ = it.next();
            var ours: Address = try .parse(it.next() orelse return error.Failed);
            if (ours.v6 != theirs.v6) return error.Failed;
            self.to = theirs;
            // A client that returns by ssh may still find the old way first: keep
            // socket and key until it sends a new one.
            if (self.fd != net.none and self.v6 != ours.v6) self.close();
            if (self.fd == net.none) {
                self.fd = try net.open(ours.v6);
                errdefer self.close();
                const any: Address = .{ .v6 = ours.v6 };
                try net.bind(self.fd, &any.native());
                self.v6 = ours.v6;
            }
            ours.port = try self.port();
            var note: wire.Note = @splat(0);
            note[0] = if (ours.v6) 6 else 4;
            mem.writeInt(u16, note[1..3], ours.port, .big);
            note[3..19].* = ours.ip;
            w.note = note;
        }

        // The client answers an offer, the owner that answer.
        pub fn noted(self: *Self, w: *Peer, key: [fast.key_length]u8, reached: []const u8, now: i64) !void {
            const note = w.noted orelse return;
            w.noted = null;
            const number = mem.readInt(u16, note[1..3], .big);
            if (role == .owner) {
                if (self.fd == net.none) return;
                self.to.port = number;
                self.state = .{ .key = note[3..][0..fast.key_length].* };
                self.send(self.state.?.hello(w, now)); // opens our firewall
                return;
            }
            self.to = .{ .v6 = note[0] == 6, .ip = note[3..19].*, .port = number };
            // Behind address translation the server knows only its inner address.
            if (Address.parse(reached)) |real| {
                if (real.v6 == self.to.v6) self.to.ip = real.ip;
            } else |_| {}
            // Never a whole network, whatever the server says.
            if (self.to.ip[0] >= @as(u8, if (self.to.v6) 0xff else 224)) return error.Failed;
            self.close();
            self.fd = try net.open(self.to.v6);
            self.state = .{ .key = key, .random = mem.readInt(u64, key[0..8], .little) *% 0x9e3779b97f4a7c15 };
            self.send(self.state.?.hello(w, now)); // also binds a port
            var answer: wire.Note = @splat(0);
            mem.writeInt(u16, answer[1..3], self.port() catch return self.close(), .big);
            answer[3..][0..fast.key_length].* = key;
            w.note = answer;
        }

        // Client: ask a few times whether datagrams get through. Then forget it.
        pub fn knock(self: *Self, w: *Peer, now: i64) void {
            const s = &(self.state orelse return);
            if (s.live) return;
            if (s.reached) return s.start(w, now);
            if (s.sent >= 20) return self.close();
            if (now - s.spoke_at >= 100 + 20 * @as(i64, @intCast(s.sent))) self.send(s.hello(w, now));
        }

        // Owner: does the client answer within about a round trip?
        pub fn answers(self: *Self, w: *Peer) bool {
            const s = &self.state.?;
            const seen = s.seen;
            for (0..4) |_| {
                self.send(s.inquire(w, net.millis()));
                const until = net.millis() + 250;
                while (net.millis() < until) {
                    var ready = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
                    _ = @import("io.zig").poll(&ready, @intCast(@max(0, until - net.millis()))) catch 0;
                    var wait: i32 = 0;
                    _ = self.turn(w, &wait);
                    // Input that the program does not take blocks the answer, too.
                    if (s.seen > seen or w.sinkBuf().len != 0) return true;
                }
            }
            return false;
        }

        // Datagrams wait in the socket while the sink is busy: one that is read then
        // loses its data, which looks like a bad line and slows the owner down. But a
        // client whose terminal is paused must still answer.
        pub fn listens(self: *Self, w: *const Peer, timeout: *i32) bool {
            if (w.ready.len == 0) {
                self.busy_since = null;
                return true;
            }
            if (role == .owner) return false;
            const now = net.millis();
            self.busy_since = self.busy_since orelse now;
            const left = self.busy_since.? + 100 - now;
            if (left > 0) timeout.* = @intCast(@min(timeout.*, left));
            return left <= 0;
        }

        pub fn turn(self: *Self, w: *Peer, timeout: *i32) wire.Result {
            const s = &(self.state orelse return .ok);
            var buf: [2048]u8 = undefined;
            for (0..64) |_| {
                if (!self.listens(w, timeout)) break;
                if (s.ending) return .end;
                var storage: Storage = undefined;
                const got = net.receive(self.fd, &buf, &storage) catch |err|
                    if (err == error.WouldBlock) break else continue; // e.g. port unreachable
                const heard = s.received(w, buf[0..got], net.millis()) orelse continue;
                if (role == .owner and heard.newest) self.to = .from(&storage);
                if (heard.result != .ok) return heard.result;
            }
            while (s.transmit(w, net.millis(), timeout)) |data| self.send(data);
            return .ok;
        }
    };
}
