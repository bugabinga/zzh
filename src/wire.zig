//! One process, one PTY, many ordered SSH connections. No OS dependencies.
//! Each record carries the cumulative offset delivered to the local sink.
//! An attachment starts with two independent sync records; the peer's offset
//! selects the first byte to replay. Undelivered receives die with the link.
const std = @import("std");
const mem = std.mem;
const codec = @import("block.zig");
const block = 16384;
const header = 11;
const Kind = enum(u8) { sync = 1, bytes, ack, resize, exit, finished, stop, compressed };
pub const Window = extern struct { rows: u16, cols: u16, x: u16, y: u16 };

// Before the first frame both sides exchange one byte-aligned little-endian
// header. Never cast its unaligned length field to a native integer.
pub const Startup = extern struct {
    dimensions: [8]u8,
    modes: [9]u8 = @splat(0),
    term: [128]u8 = @splat(0),
    color: [64]u8 = @splat(0),
    length: [4]u8,

    pub fn init(window: Window, len: usize) Startup {
        var result: Startup = .{ .dimensions = undefined, .length = undefined };
        inline for (@typeInfo(Window).@"struct".field_names, 0..) |name, i|
            mem.writeInt(u16, result.dimensions[i * 2 ..][0..2], @field(window, name), .little);
        mem.writeInt(u32, &result.length, @intCast(len), .little);
        return result;
    }
};

export fn decode_start(header_bytes: *const Startup, window: *Window) c_int {
    const len = mem.readInt(u32, &header_bytes.length, .little);
    if (len > 65536 or header_bytes.term[0] == 0 or header_bytes.term[127] != 0 or header_bytes.color[63] != 0) return -1;
    inline for (@typeInfo(Window).@"struct".field_names, 0..) |name, i|
        @field(window, name) = mem.readInt(u16, header_bytes.dimensions[i * 2 ..][0..2], .little);
    return @intCast(len);
}

pub const Role = enum { client, owner };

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
        // A peer cannot have delivered an incomplete frame or offline type-ahead.
        // Keep the high-water mark across reconnects, including a lost receipt.
        transmitted_end: u64 = 0,
        delivered: u64 = 0,
        status: c_int = -1,
        size: Window = .{ .rows = 0, .cols = 0, .x = 0, .y = 0 },
        closing: bool = false,

        // Connection state. At most one partially serialized and one partially
        // consumed record. No queue of already-encoded copies on a slow link.
        sent: u64 = 0,
        reported: u64 = 0,
        synced: bool = false,
        greeting: bool = true,
        ack_at: i64 = 0,
        resize: bool = false,
        finished: bool = false,
        final_sent: bool = false,
        pending: []const u8 = "",
        have: usize = 0,
        want: usize = header,
        ready: []const u8 = "",

        // An interactive PTY recognizes SSH's line-start ~. and ~~ across arbitrary
        // read boundaries. Keep a pending tilde outside the committed journal.
        escapes: bool = false,
        line_start: bool = true,
        tilde: bool = false,

        pub fn reconnect(self: *Self) void {
            self.ack_at = 0;
            self.greeting = true;
            self.synced = false;
            self.resize = self.size.rows != 0;
            self.finished = false;
            self.final_sent = false;
            self.pending = "";
            self.ready = "";
            self.have = 0;
            self.want = header;
        }

        pub fn startClose(self: *Self) void {
            self.closing = true;
        }
        pub fn exited(self: *Self, code: c_int) void {
            self.status = code;
        }
        pub fn setSize(self: *Self, value: *const Window) void {
            self.size = value.*;
            self.resize = self.size.rows != 0;
        }

        pub fn enableEscapes(self: *Self) void {
            self.escapes = true;
        }
        pub fn disconnectRequested(self: *Self) bool {
            return self.closing;
        }

        // C borrows these slices for exactly one read/write. Completion is reported
        // separately because even a writable PTY can accept just one byte.
        pub fn sourceBuf(self: *Self) []u8 {
            const space = journal - (self.next - self.base);
            if (!owner and self.escapes) {
                const n: usize = @intCast(@min(space - @as(u64, @intFromBool(self.tilde)), block));
                return self.buffers.keys[0..n];
            }
            const pos: usize = @intCast(self.next % journal);
            const n: usize = @intCast(@min(space, journal - pos, block));
            return self.buffers.log[pos..][0..n];
        }
        fn key(self: *Self, c: u8) void {
            self.buffers.log[@intCast(self.next % journal)] = c;
            self.next += 1;
        }
        pub fn sourced(self: *Self, n: usize) void {
            if (owner or !self.escapes) {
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
            self.ready = self.ready[n..];
            self.delivered += n;
        }
        pub fn receiveBuf(self: *Self) []u8 {
            const incoming = &self.buffers.incoming;
            return if (self.ready.len == 0) incoming[self.have..self.want] else incoming[0..0];
        }

        // Return 1 for a resize, 2 for peer termination and -1 for a protocol error.
        pub fn received(self: *Self, n: usize, window: *Window) c_int {
            const incoming = &self.buffers.incoming;
            self.have += n;
            if (self.have < header) return 0;
            self.want = header + @as(usize, mem.readInt(u16, incoming[1..3], .big));
            if (self.want > incoming.len) return -1;
            if (self.have < self.want) return 0;
            const ack = mem.readInt(u64, incoming[3..11], .big);
            const kind = std.enums.fromInt(Kind, incoming[0]) orelse return -1;
            if ((kind == .sync) == self.synced or ack < self.base or ack > self.transmitted_end) return -1;
            if (self.synced and ack > self.sent) return -1;
            const data = incoming[header..self.want];
            // Validate the entire record before committing a persistent receipt.
            switch (kind) {
                .sync => {
                    if (data.len != 0) return -1;
                    self.sent = ack;
                    self.synced = true;
                },
                .ack => if (data.len != 0) return -1,
                .bytes => {
                    if (data.len == 0) return -1;
                    self.ready = data;
                },
                .compressed => {
                    if (owner) return -1;
                    const len = codec.decode(&self.buffers.decoded, data) orelse return -1;
                    self.ready = self.buffers.decoded[0..len];
                },
                .resize => {
                    if (!owner or data.len != 8) return -1;
                    inline for (@typeInfo(Window).@"struct".field_names, 0..) |field, i| {
                        @field(window, field) = mem.readInt(u16, data[i * 2 ..][0..2], .big);
                    }
                },
                .exit => {
                    if (owner or data.len != 1) return -1;
                    self.status = data[0];
                    self.finished = true;
                },
                .finished => if (!owner or data.len != 0 or !self.final_sent or ack != self.next) return -1,
                .stop => if (!owner or data.len != 0) return -1,
            }
            self.base = ack;
            self.have = 0;
            self.want = header;
            return switch (kind) {
                .resize => 1,
                .finished, .stop => 2,
                else => 0,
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
            const len: usize = @intCast(@min(self.next - self.sent, block, journal - pos));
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
            if (self.greeting) {
                self.greeting = false;
                self.frame(.sync, 0);
            } else if (!self.synced) return else if (self.finished or self.closing) {
                self.frame(if (self.finished) .finished else .stop, 0);
                self.final_sent = true;
            } else if (self.resize) {
                inline for (@typeInfo(Window).@"struct".field_names, 0..) |field, i| {
                    mem.writeInt(u16, self.buffers.outgoing[header + i * 2 ..][0..2], @field(self.size, field), .big);
                }
                self.resize = false;
                self.frame(.resize, 8);
            } else if (self.sent < self.next) {
                self.bytes();
            } else if (self.status >= 0) {
                self.buffers.outgoing[header] = @intCast(self.status);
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
        pub fn pollTransmit(self: *Self, now: i64, timeout: *c_int) []const u8 {
            if (self.ack_at == 0 and self.ackNeeded()) self.ack_at = now + 15;
            const buf = self.transmitBuf(self.ack_at != 0 and now >= self.ack_at);
            if (!self.ackNeeded()) self.ack_at = 0;
            if (self.ack_at > now and self.ack_at - now < timeout.*) timeout.* = @intCast(self.ack_at - now);
            return buf;
        }
        pub fn transmitted(self: *Self, n: usize) void {
            self.pending = self.pending[n..];
            if (self.synced and self.pending.len == 0) self.transmitted_end = @max(self.transmitted_end, self.sent);
        }
        pub fn peerSynced(self: *Self) bool {
            return self.synced;
        }
        pub fn ackNeeded(self: *Self) bool {
            return self.delivered != self.reported;
        }
        pub fn completion(self: *Self) c_int {
            if (!self.final_sent or self.pending.len != 0) return -1;
            if (self.finished) return self.status;
            if (self.closing) return 255;
            return -1;
        }
    };
}

// The owner builds this file as its root; the client imports it.
const ProcessWire = Wire(if (@import("root") == @This()) .owner else .client);
var storage: ProcessWire.Buffers = undefined;
pub var endpoint: ProcessWire = .{ .buffers = &storage };

pub export fn reconnect() void {
    endpoint.reconnect();
}
export fn exited(code: c_int) void {
    endpoint.exited(code);
}
pub export fn set_size(value: *const Window) void {
    endpoint.setSize(value);
}
pub export fn disconnect_requested() bool {
    return endpoint.disconnectRequested();
}
export fn source_buf(p: *[*]u8) usize {
    const buf = endpoint.sourceBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn sourced(n: usize) void {
    endpoint.sourced(n);
}
export fn sink_buf(p: *[*]const u8) usize {
    const buf = endpoint.sinkBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn consumed(n: usize) void {
    endpoint.consumed(n);
}
export fn receive_buf(p: *[*]u8) usize {
    const buf = endpoint.receiveBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn received(n: usize, window: *Window) c_int {
    return endpoint.received(n, window);
}
export fn poll_transmit(p: *[*]const u8, now: i64, timeout: *c_int) usize {
    const buf = endpoint.pollTransmit(now, timeout);
    p.* = buf.ptr;
    return buf.len;
}
export fn transmitted(n: usize) void {
    endpoint.transmitted(n);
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
    try testing.expectEqual(-1, w.received(12, &window));
    w.reconnect();
    buffers.incoming[2] = 0;
    buffers.incoming[10] = 0;
    try testing.expectEqual(0, w.received(header, &window));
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
        try expectEqual(0, w.received(header, &window));
        const tx = w.transmitBuf(true);
        try expectEqual(header + 1, tx.len);
        try expectEqual("ab"[i], tx[header]);
        w.transmitted(header + 1);
    }
}

test "a delayed receipt bounds sleep, but cannot outlive its attachment" {
    var buffers: TestWire.Buffers = undefined;
    var w: TestWire = .{ .buffers = &buffers };

    var timeout: c_int = 500;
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

test "startup is byte aligned and little endian, with bounded command and environment" {
    const expect = std.testing.expectEqual;
    try expect(213, @sizeOf(Startup));
    var start = Startup.init(.{ .rows = 24, .cols = 300, .x = 0, .y = 7 }, 65536);
    var w: Window = undefined;
    try expect([_]u8{ 24, 0, 44, 1, 0, 0, 7, 0 }, start.dimensions);
    try expect([_]u8{ 0, 0, 1, 0 }, start.length);
    try expect(-1, decode_start(&start, &w));
    start.term[0] = 'x';
    try expect(65536, decode_start(&start, &w));
    try expect(300, w.cols);
    start.length[0] = 1;
    try expect(-1, decode_start(&start, &w));
    start.length[0] = 0;
    start.color[63] = 'x';
    try expect(-1, decode_start(&start, &w));
}
