//! One process, one PTY, many ordered SSH connections. No OS dependencies.
//! Each record carries the cumulative offset delivered to the local sink.
//! An attachment starts with two independent sync records; the peer's offset
//! selects the first byte to replay. Undelivered receives die with the link.
const std = @import("std");
const mem = std.mem;
const codec = @import("block");
const block = 16384;
const header = 11;
// How long both sides keep an interrupted session: a laptop closed overnight.
pub const patience_ms = 24 * 60 * 60 * 1000;
// A client says something at least this often. Without a word for four times as
// long the owner counts it as gone: a dead laptop sends no goodbye.
pub const heartbeat_ms = 5000;
const Kind = enum(u8) { sync = 1, bytes, ack, resize, exit, finished, stop, compressed, note, skip, want, piece };
// Introduces the two ends of the fast path. Only between equal versions.
pub const Note = [35]u8;
// Asks for a program that the server lacks: its name, and from where on. Goes only
// to the client that started the session, which is always as old as its owner.
pub const Want = struct { name: u64, from: u32 };
pub const piece_size = block; // delays a key by 0.13 s at 1 Mbit/s
pub const Window = extern struct {
    rows: u16,
    cols: u16,
    x: u16,
    y: u16,

    pub fn encode(self: Window, out: *[8]u8) void {
        inline for (@typeInfo(Window).@"struct".field_names, 0..) |name, i|
            mem.writeInt(u16, out[i * 2 ..][0..2], @field(self, name), .big);
    }
    pub fn decode(in: *const [8]u8) Window {
        var self: Window = undefined;
        inline for (@typeInfo(Window).@"struct".field_names, 0..) |name, i|
            @field(self, name) = mem.readInt(u16, in[i * 2 ..][0..2], .big);
        return self;
    }
};

// Precedes the first frame. Byte-aligned: never cast length to an integer.
pub const Startup = extern struct {
    dimensions: [8]u8,
    modes: [9]u8 = @splat(0),
    term: [128]u8 = @splat(0),
    color: [64]u8 = @splat(0),
    length: [4]u8,

    pub fn init(window: Window, len: usize) Startup {
        var result: Startup = .{ .dimensions = undefined, .length = undefined };
        window.encode(&result.dimensions);
        mem.writeInt(u32, &result.length, @intCast(len), .big);
        return result;
    }

    pub fn decode(self: *const Startup) ?struct { Window, usize } {
        const len = mem.readInt(u32, &self.length, .big);
        if (len > 65536 or self.term[0] == 0 or self.term[127] != 0 or self.color[63] != 0) return null;
        return .{ .decode(&self.dimensions), len };
    }
};

pub const Role = enum { client, owner };
pub const Result = enum(c_int) { invalid = -1, ok, resize, end };

pub fn Wire(comptime role: Role) type {
    const owner = role == .owner;
    const journal = if (owner) 4 << 20 else 64 << 10;
    return struct {
        const Self = @This();

        // Keep bulk storage uninitialized even when the endpoint has nonzero defaults.
        // Each endpoint borrows exclusive, stable storage for its lifetime.
        pub const Buffers = struct {
            log: [journal]u8,
            outgoing: [header + block]u8,
            incoming: [header + block]u8,
            decoded: [if (owner) 0 else block]u8,
            keys: [if (owner) 0 else block]u8,
        };
        buffers: *Buffers,

        // Persistent state. Protection against offset rollback is also protection
        // against retyping a command whose last ACK disappeared with the connection.
        base: u64 = 0,
        next: u64 = 0,
        // Owner: PTY output up to `read` waits behind the journal, in the same
        // ring. While `holds`, src/skip.zig decides what becomes of it. It still
        // needs the bytes from `held` on.
        read: u64 = 0,
        holds: bool = false,
        held: ?u64 = null,
        // While connected the owner reads only this far ahead of what it sends. The
        // rest waits in the program: anything here would still be printed after Ctrl-C.
        ahead: u64 = 1 << 16,
        // Beside datagrams, ssh takes output as soon as this much is unconfirmed.
        much: u64 = 16384,
        // A peer cannot have delivered an incomplete frame or offline type-ahead.
        // Keep the high-water mark across reconnects, including a lost receipt.
        transmitted_end: u64 = 0,
        delivered: u64 = 0,
        status: ?u8 = null,
        size: Window = .{ .rows = 0, .cols = 0, .x = 0, .y = 0 },
        closing: bool = false,

        // Connection state. At most one partially serialized and one partially
        // consumed record. No queue of already-encoded copies on a slow link.
        sent: u64 = 0,
        place: u64 = 0, // where the next bytes from ssh belong
        beside: bool = false, // datagrams are live, ssh only brings more output
        moved: bool = false, // it did, since the last datagram
        stuck: bool = false, // ssh brings nothing just now: datagrams stand in
        reported: u64 = 0,
        synced: bool = false,
        heard: bool = false, // set by any received byte, cleared by the caller
        greeting: bool = true,
        ack_at: i64 = 0,
        spoke_at: i64 = 0,
        resize: bool = false,
        note: ?Note = null, // to send
        noted: ?Note = null, // received
        lack: ?Want = null, // to send, or received
        piece: ?[]const u8 = null, // the same. Received ones are valid until the next call.
        finished: bool = false,
        final_sent: bool = false,
        pending: []const u8 = "",
        have: usize = 0,
        want: usize = header,
        ready: []const u8 = "",
        tap: ?*const fn ([]const u8) void = null, // sees what the sink has taken
        offline: bool = false, // Ctrl-] quits

        // An interactive PTY recognizes SSH's line-start ~. and ~~ across arbitrary
        // read boundaries. Keep a pending tilde outside the committed journal.
        escapes: bool = false,
        line_start: bool = true,
        tilde: bool = false,

        pub fn reconnect(self: *Self) void {
            self.ack_at = 0;
            self.greeting = true;
            self.synced = false;
            self.beside = false;
            self.resize = !owner and self.size.rows != 0;
            self.note = null;
            self.noted = null;
            self.lack = null;
            self.piece = null;
            self.finished = false;
            self.final_sent = false;
            self.pending = "";
            self.ready = "";
            self.have = 0;
            self.want = header;
        }

        // Datagrams take over. The client says no more by ssh and the owner stops
        // listening there, so what the client had half sent does not matter.
        // The owner finishes its record and may go on with output.
        pub fn join(self: *Self) void {
            if (!self.synced) self.reconnect();
            self.beside = self.synced;
            self.stuck = false;
            self.synced = true;
            self.greeting = false;
            self.final_sent = false;
            if (!owner) self.pending = "";
        }
        // From here on ssh is of no use. Datagrams repeat what it still held.
        pub fn leave(self: *Self) void {
            self.beside = false;
            self.pending = "";
        }
        // Output stays with ssh until the client has all that ssh was given. A
        // record is finished even if datagrams were faster.
        pub fn streaming(self: *const Self) bool {
            return self.beside and !self.stuck and (self.next - self.base >= self.much or self.sent > self.base or self.pending.len != 0);
        }

        pub fn setSize(self: *Self, value: Window) void {
            self.size = value;
            self.resize = value.rows != 0;
        }

        // Callers borrow these slices for exactly one read/write. Completion is reported
        // separately because even a writable PTY can accept just one byte.
        pub fn sourceBuf(self: *Self) []u8 {
            const end = if (owner) self.read else self.next;
            const free = journal - @max(end - self.base, if (owner) end -% (self.held orelse end) else 0);
            const space = if (owner and self.synced) @min(free, self.ahead -| (end - self.transmitted_end)) else free;
            if (!owner and self.escapes) {
                const n: usize = @intCast(@min(space - @as(u64, @intFromBool(self.tilde)), block));
                return self.buffers.keys[0..n];
            }
            const pos: usize = @intCast(end % journal);
            const n: usize = @intCast(@min(space, journal - pos, block));
            return self.buffers.log[pos..][0..n];
        }
        // Owner: `patch` enters the journal instead of the first `count` bytes that
        // wait. The others move. False: there is no room.
        pub fn replace(self: *Self, count: u64, patch: []const u8) bool {
            const log = &self.buffers.log;
            const from = self.next + count;
            const to = self.next + patch.len;
            const rest = self.read - from;
            if (to + rest - self.base > journal) return false;
            for (0..@intCast(rest)) |i| {
                const n = if (to < from) i else rest - 1 - i;
                log[@intCast((to + n) % journal)] = log[@intCast((from + n) % journal)];
            }
            for (patch, 0..) |c, i| log[@intCast((self.next + i) % journal)] = c;
            self.next = to;
            self.read = to + rest;
            return true;
        }
        fn key(self: *Self, c: u8) void {
            self.buffers.log[@intCast(self.next % journal)] = c;
            self.next += 1;
        }
        pub fn sourced(self: *Self, n: usize) void {
            if (owner) {
                self.read += n;
                if (!self.holds) self.next = self.read;
                return;
            }
            if (self.offline and quits(self.sourceBuf()[0..n])) {
                self.closing = true;
                return;
            }
            if (!self.escapes) {
                self.next += n;
                return;
            }
            for (self.buffers.keys[0..n]) |c| {
                if (self.tilde) {
                    self.tilde = false;
                    if (c == '.') {
                        self.closing = true;
                        return;
                    }
                    if (c != '~') self.key('~');
                } else if (self.line_start and c == '~') {
                    self.tilde = true;
                    continue;
                }
                self.key(c);
                self.line_start = c == '\n' or c == '\r';
            }
        }
        pub fn sinkBuf(self: *Self) []const u8 {
            return self.ready;
        }
        pub fn consumed(self: *Self, n: usize) void {
            if (self.tap) |tap| tap(self.ready[0..n]);
            self.ready = self.ready[n..];
            self.delivered += n;
        }
        pub fn receiveBuf(self: *Self) []u8 {
            const incoming = &self.buffers.incoming;
            return if (self.ready.len == 0 and !(owner and self.beside)) incoming[self.have..self.want] else incoming[0..0];
        }

        // Datagrams may have been faster: keep only what is new.
        fn arrived(self: *Self, data: []const u8) bool {
            if (self.place > self.delivered) return false;
            self.ready = data[@intCast(@min(data.len, self.delivered - self.place))..];
            self.place += data.len;
            return true;
        }

        // Fills window only for .resize. An .end means the peer is done.
        pub fn received(self: *Self, n: usize, window: *Window) Result {
            const incoming = &self.buffers.incoming;
            // Only datagrams show that datagrams still get through.
            if (self.beside) self.moved = true else self.heard = true;
            self.have += n;
            if (self.have < header) return .ok;
            self.want = header + @as(usize, mem.readInt(u16, incoming[1..3], .big));
            if (self.want > incoming.len) return .invalid;
            if (self.have < self.want) return .ok;
            const ack = mem.readInt(u64, incoming[3..11], .big);
            const kind = std.enums.fromInt(Kind, incoming[0]) orelse return .invalid;
            if ((kind == .sync) == self.synced or ack > self.transmitted_end) return .invalid;
            // Beside datagrams the receipts come with those. Here they may be old.
            if (!self.beside and (ack < self.base or (self.synced and ack > self.sent))) return .invalid;
            const data = incoming[header..self.want];
            // Validate the entire record before committing a persistent receipt.
            switch (kind) {
                .sync => {
                    if (data.len != 0) return .invalid;
                    self.sent = ack;
                    self.place = self.delivered;
                    self.synced = true;
                },
                .ack => if (data.len != 0) return .invalid,
                .bytes => {
                    if (data.len == 0 or !self.arrived(data)) return .invalid;
                },
                .compressed => {
                    if (owner) return .invalid;
                    const len = codec.decode(&self.buffers.decoded, data) orelse return .invalid;
                    if (!self.arrived(self.buffers.decoded[0..len])) return .invalid;
                },
                .resize => {
                    if (!owner or data.len != 8) return .invalid;
                    window.* = .decode(data[0..8]);
                },
                .note => {
                    if (data.len != @sizeOf(Note)) return .invalid;
                    self.noted = data[0..@sizeOf(Note)].*;
                },
                .exit => {
                    if (owner or data.len != 1) return .invalid;
                    self.status = data[0];
                    self.finished = true;
                },
                .finished => if (!owner or data.len != 0 or !self.final_sent or ack != self.next) return .invalid,
                .skip => {
                    if (owner or data.len != 8) return .invalid;
                    const place = mem.readInt(u64, data[0..8], .big);
                    if (place < self.place or place > self.delivered) return .invalid;
                    self.place = place;
                },
                .want => {
                    if (owner or data.len != 12) return .invalid;
                    self.lack = .{ .name = mem.readInt(u64, data[0..8], .big), .from = mem.readInt(u32, data[8..12], .big) };
                },
                .piece => {
                    if (!owner or data.len > piece_size) return .invalid;
                    self.piece = data;
                },
                .stop => if (!owner or data.len != 0) return .invalid,
            }
            if (!self.beside) self.base = ack;
            self.have = 0;
            self.want = header;
            return switch (kind) {
                .resize => .resize,
                .finished, .stop => .end,
                else => .ok,
            };
        }

        fn frame(self: *Self, kind: Kind, len: usize) void {
            const outgoing = &self.buffers.outgoing;
            outgoing[0] = @backingInt(kind);
            mem.writeInt(u16, outgoing[1..3], @intCast(len), .big);
            mem.writeInt(u64, outgoing[3..11], self.delivered, .big);
            self.reported = self.delivered;
            self.pending = outgoing[0 .. header + len];
        }

        fn bytes(self: *Self) void {
            const pos: usize = @intCast(self.sent % journal);
            // Small client records keep receipts flowing on a slow uplink, so a
            // long paste never looks like silence. Output prefers compression.
            const limit = if (owner) block else 1024;
            const len: usize = @intCast(@min(self.next - self.sent, limit, journal - pos));
            const data = self.buffers.log[pos..][0..len];
            const dest = self.buffers.outgoing[header..];
            if (if (owner) codec.encode(dest, data) else null) |n| {
                self.frame(.compressed, n);
            } else {
                @memcpy(dest[0..len], data);
                self.frame(.bytes, len);
            }
            self.sent += len;
        }

        fn schedule(self: *Self, ack_due: bool) void {
            if (self.pending.len != 0 or self.final_sent) return;
            if (self.beside) {
                if (!owner or !self.streaming()) return;
                if (self.sent < self.base) {
                    // Datagrams have delivered some meanwhile.
                    self.sent = self.base;
                    mem.writeInt(u64, self.buffers.outgoing[header..][0..8], self.sent, .big);
                    self.frame(.skip, 8);
                } else if (self.sent < self.next) self.bytes();
            } else if (self.greeting) {
                self.greeting = false;
                self.frame(.sync, 0);
            } else if (!self.synced) return else if (self.finished or self.closing) {
                self.frame(if (self.finished) .finished else .stop, 0);
                self.final_sent = true;
            } else if (self.resize) {
                self.size.encode(self.buffers.outgoing[header..][0..8]);
                self.resize = false;
                self.frame(.resize, 8);
            } else if (self.note) |note| {
                self.buffers.outgoing[header..][0..note.len].* = note;
                self.note = null;
                self.frame(.note, note.len);
            } else if (if (owner) self.lack else null) |want| {
                mem.writeInt(u64, self.buffers.outgoing[header..][0..8], want.name, .big);
                mem.writeInt(u32, self.buffers.outgoing[header + 8 ..][0..4], want.from, .big);
                self.lack = null;
                self.frame(.want, 12);
            } else if (self.sent < self.next) {
                self.bytes();
            } else if (if (owner) null else self.piece) |piece| {
                @memcpy(self.buffers.outgoing[header..][0..piece.len], piece);
                self.piece = null;
                self.frame(.piece, piece.len);
            } else if (self.status) |code| {
                self.buffers.outgoing[header] = code;
                self.frame(.exit, 1);
                self.final_sent = true;
            } else if (self.reported != self.delivered and (ack_due or self.delivered - self.reported >= 32768)) self.frame(.ack, 0);
        }
        pub fn transmitBuf(self: *Self, due: bool) []const u8 {
            self.schedule(due);
            return self.pending;
        }
        // A receipt can ride on another frame. Bound the wait for an otherwise
        // idle connection without delaying the caller's own earlier deadline.
        pub fn pollTransmit(self: *Self, now: i64, timeout: *i32) []const u8 {
            if (self.beside) return self.transmitBuf(false);
            if (self.ack_at == 0 and self.ackNeeded()) self.ack_at = now + 15;
            const beat = !owner and now - self.spoke_at >= heartbeat_ms;
            const buf = self.transmitBuf(self.ack_at != 0 and now >= self.ack_at);
            if (beat and self.synced and buf.len == 0 and !self.final_sent) self.frame(.ack, 0);
            if (self.pending.len != 0) self.spoke_at = now;
            if (!self.ackNeeded()) self.ack_at = 0;
            if (self.ack_at > now and self.ack_at - now < timeout.*) timeout.* = @intCast(self.ack_at - now);
            return self.pending;
        }
        pub fn transmitted(self: *Self, n: usize) void {
            self.pending = self.pending[n..];
            if (self.synced and self.pending.len == 0) self.transmitted_end = @max(self.transmitted_end, self.sent);
        }
        pub fn ackNeeded(self: *Self) bool {
            return self.delivered != self.reported;
        }
        pub fn completion(self: *Self) ?u8 {
            if (!self.final_sent or self.pending.len != 0) return null;
            if (self.finished) return self.status;
            return if (self.closing) 255 else null;
        }
    };
}

// Ctrl-] as a byte of its own, or as programs may ask for it: CSI 93;5u from the
// kitty protocol, with locks and event types, and CSI 27;5;93~.
fn quits(typed: []const u8) bool {
    if (typed.len == 1) return typed[0] == 29;
    var rest = typed;
    while (mem.find(u8, rest, "\x1b[")) |i| {
        rest = rest[i + 2 ..];
        const end = mem.findNone(u8, rest, "0123456789:;") orelse return false;
        var fields = mem.splitScalar(u8, rest[0..end], ';');
        const first = fields.next().?;
        var modifiers = mem.splitScalar(u8, fields.next() orelse continue, ':');
        const key = if (rest[end] == 'u') first else if (rest[end] == '~' and mem.eql(u8, first, "27")) fields.next() orelse continue else continue;
        const held = std.fmt.parseInt(u8, modifiers.next().?, 10) catch continue;
        // Caps Lock is 64 and Num Lock 128. The third event is the release.
        if ((held -% 1) & 63 != 4 or mem.eql(u8, modifiers.next() orelse "", "3")) continue;
        var layouts = mem.splitScalar(u8, key, ':');
        while (layouts.next()) |code| if (mem.eql(u8, code, "93")) return true;
    }
    return false;
}

test "Ctrl-] in every form, and nothing like it" {
    for ([_][]const u8{ "\x1d", "\x1b[93;5u", "\x1b[93;69u", "\x1b[93;133u", "\x1b[93;197:1u", "\x1b[93;5:2u", "\x1b[93:125;5u", "\x1b[1098::93;5u", "\x1b[93;5;93u", "\x1b[27;5;93~", "\x1b[57442;5u\x1b[93;5u\x1b[93;5:3u", "\x1b[Ax\x1b[93;5u" }) |typed|
        try std.testing.expect(quits(typed));
    for ([_][]const u8{ "", "]", "a\x1d", "\x1b[93;5:3u", "\x1b[93u", "\x1b[93;1u", "\x1b[93;6u", "\x1b[93;13u", "\x1b[92;5u", "\x1b[93;5~", "\x1b[27;5;92~", "\x1b[93;5", "\x1b[", "\x1b[;;u", "\x1b[93;999u", "\x1b[1;5A" }) |typed|
        try std.testing.expect(!quits(typed));
}

const TestWire = Wire(.client);

test "malformed sync cannot retire journal bytes before the next attachment" {
    var buffers: TestWire.Buffers = undefined;
    var w: TestWire = .{ .buffers = &buffers };
    const testing = std.testing;
    var window: Window = undefined;
    w.next = 1;
    w.transmitted_end = 1;
    w.reconnect();
    // A sync cannot carry data, even if its receipt falls inside the journal.
    buffers.incoming[0..12].* = .{ 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 'x' };
    try testing.expectEqual(.invalid, w.received(12, &window));
    w.reconnect();
    buffers.incoming[2] = 0;
    buffers.incoming[10] = 0;
    try testing.expectEqual(.ok, w.received(header, &window));
    try testing.expectEqual(0, w.base);
}

test "64-bit offsets survive ring wrap and a missing receipt at 4 GiB" {
    try checkWrap(Wire(.client));
    try checkWrap(Wire(.owner));
}

fn checkWrap(comptime W: type) !void {
    const buffers = try std.testing.allocator.create(W.Buffers);
    defer std.testing.allocator.destroy(buffers);
    var w: W = .{ .buffers = buffers };
    const expectEqual = std.testing.expectEqual;
    const start = (@as(u64, 1) << 32) - 1;
    w.base = start;
    w.next = start;
    w.read = start;
    w.transmitted_end = start;
    var ptr = w.sourceBuf();
    try expectEqual(1, ptr.len);
    ptr[0] = 'a';
    w.sourced(1);
    ptr = w.sourceBuf();
    try expectEqual(block, ptr.len);
    ptr[0] = 'b';
    w.sourced(1);
    var window: Window = undefined;

    for (0..2) |i| {
        w.reconnect();
        w.delivered = start + i;
        const hello = w.transmitBuf(true);
        try expectEqual(header, hello.len);
        try expectEqual(start + i, mem.readInt(u64, hello[3..11], .big));
        w.transmitted(hello.len);
        buffers.incoming[0..3].* = .{ 1, 0, 0 };
        mem.writeInt(u64, buffers.incoming[3..11], start + i, .big);
        try expectEqual(.ok, w.received(header, &window));
        const tx = w.transmitBuf(true);
        try expectEqual(header + 1, tx.len);
        try expectEqual("ab"[i], tx[header]);
        w.transmitted(header + 1);
    }
}

test "a delayed receipt bounds sleep, but cannot outlive its attachment" {
    var buffers: TestWire.Buffers = undefined;
    var w: TestWire = .{ .buffers = &buffers };

    var timeout: i32 = 500;
    for ([_]i64{ 100, 103 }) |now| {
        w.reconnect();
        w.reported = 0;
        w.delivered = 1;
        w.greeting = false;
        w.synced = true;
        timeout = 500;
        try std.testing.expectEqual(0, w.pollTransmit(now, &timeout).len);
        try std.testing.expectEqual(15, timeout);
    }
    timeout = 2;
    try std.testing.expectEqual(0, w.pollTransmit(110, &timeout).len);
    try std.testing.expectEqual(2, timeout);
    const p = w.pollTransmit(118, &timeout);
    try std.testing.expectEqual(header, p.len);
    try std.testing.expectEqual(@backingInt(Kind.ack), p[0]);
}

test "an idle client keeps saying it is there, an idle owner does not" {
    inline for (.{ Role.client, Role.owner }) |role| {
        const buffers = try std.testing.allocator.create(Wire(role).Buffers);
        defer std.testing.allocator.destroy(buffers);
        var w: Wire(role) = .{ .buffers = buffers, .greeting = false, .synced = true, .spoke_at = 1000 };
        var timeout: i32 = 500;
        try std.testing.expectEqual(0, w.pollTransmit(1000 + heartbeat_ms - 1, &timeout).len);
        const beat = w.pollTransmit(1000 + heartbeat_ms, &timeout).len;
        try std.testing.expectEqual(if (role == .client) header else 0, beat);
        w.transmitted(beat);
        try std.testing.expectEqual(0, w.pollTransmit(1000 + heartbeat_ms + 1, &timeout).len);
    }
}

test "startup is byte aligned and big endian, with bounded command and environment" {
    const expect = std.testing.expectEqual;
    try expect(213, @sizeOf(Startup));
    var start = Startup.init(.{ .rows = 24, .cols = 300, .x = 0, .y = 7 }, 65536);
    try expect([_]u8{ 0, 24, 1, 44, 0, 0, 0, 7 }, start.dimensions);
    try expect([_]u8{ 0, 1, 0, 0 }, start.length);
    try expect(null, start.decode());
    start.term[0] = 'x';
    const window, const len = start.decode().?;
    try expect(65536, len);
    try expect(300, window.cols);
    start.length[3] = 1;
    try expect(null, start.decode());
    start.length[3] = 0;
    start.color[63] = 'x';
    try expect(null, start.decode());
}
