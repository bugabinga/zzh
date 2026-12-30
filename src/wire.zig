//! One process, one PTY, many ordered SSH connections. No OS dependencies.
//! Each record carries the cumulative offset delivered to the local sink.
//! An attachment starts with two independent sync records; the peer's offset
//! selects the first byte to replay. Undelivered receives die with the link.
const std = @import("std");
const mem = std.mem;
const codec = @import("block.zig");
const block = 16384;
const owner = @import("root") == @This();
const journal = if (owner) 4 << 20 else 64 << 10;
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

// Persistent state. Protection against offset rollback is also protection
// against retyping a command whose last ACK disappeared with the connection.
var log: [journal]u8 = undefined;
var base: u64 = 0;
var next: u64 = 0;
// A peer cannot have delivered an incomplete frame or offline type-ahead.
// Keep the high-water mark across reconnects, including a lost receipt.
var transmitted_end: u64 = 0;
var delivered: u64 = 0;
var status: c_int = -1;
var size: Window = .{ .rows = 0, .cols = 0, .x = 0, .y = 0 };
var closing = false;

// Connection state. At most one partially serialized and one partially
// consumed record. No queue of already-encoded copies on a slow link.
var sent: u64 = 0;
var reported: u64 = 0;
var synced = false;
var greeting = true;
var ack_at: i64 = 0;
var resize = false;
var finished = false;
var final_sent = false;
var outgoing: [header + block]u8 = undefined;
var pending: []const u8 = "";
var incoming: [header + block]u8 = undefined;
var have: usize = 0;
var want: usize = header;
var ready: []const u8 = "";
var decoded: [block]u8 = undefined;

pub export fn reconnect() void {
    ack_at = 0;
    greeting = true;
    synced = false;
    resize = size.rows != 0;
    finished = false;
    final_sent = false;
    pending = "";
    ready = "";
    have = 0;
    want = header;
}

pub export fn start_close() void {
    closing = true;
}
export fn exited(code: c_int) void {
    status = code;
}
pub export fn set_size(value: *const Window) void {
    size = value.*;
    resize = size.rows != 0;
}

// An interactive PTY recognizes SSH's line-start ~. and ~~ across arbitrary
// read boundaries. Keep a pending tilde outside the committed journal.
var escapes = false;
var line_start = true;
var tilde = false;
var keys: [block]u8 = undefined;
pub export fn enable_escapes() void {
    escapes = true;
}
pub export fn disconnect_requested() bool {
    return closing;
}

// C borrows these slices for exactly one read/write. Completion is reported
// separately because even a writable PTY can accept just one byte.
export fn source_buf(p: *[*]u8) usize {
    const space = journal - (next - base);
    if (!owner and escapes) {
        p.* = &keys;
        return @intCast(@min(space - @as(u64, @intFromBool(tilde)), block));
    }
    const pos: usize = @intCast(next % journal);
    p.* = log[pos..].ptr;
    return @intCast(@min(space, journal - pos, block));
}
fn key(c: u8) void {
    log[@intCast(next % journal)] = c;
    next += 1;
}
export fn sourced(n: usize) void {
    if (owner or !escapes) {
        next += n;
        return;
    }
    for (keys[0..n]) |c| {
        if (tilde) {
            tilde = false;
            if (c == '.') {
                closing = true;
                return;
            }
            if (c != '~') key('~');
        } else if (line_start and c == '~') {
            tilde = true;
            continue;
        }
        key(c);
        line_start = c == '\n' or c == '\r';
    }
}
export fn sink_buf(p: *[*]const u8) usize {
    p.* = ready.ptr;
    return ready.len;
}
export fn consumed(n: usize) void {
    ready = ready[n..];
    delivered += n;
}
export fn receive_buf(p: *[*]u8) usize {
    p.* = incoming[have..].ptr;
    return if (ready.len == 0) want - have else 0;
}

// Return 1 for a resize, 2 for peer termination and -1 for a protocol error.
export fn received(n: usize, window: *Window) c_int {
    have += n;
    if (have < header) return 0;
    want = header + @as(usize, mem.readInt(u16, incoming[1..3], .big));
    if (want > incoming.len) return -1;
    if (have < want) return 0;
    const ack = mem.readInt(u64, incoming[3..11], .big);
    const kind = std.enums.fromInt(Kind, incoming[0]) orelse return -1;
    if ((kind == .sync) == synced or ack < base or ack > transmitted_end) return -1;
    if (synced and ack > sent) return -1;
    const data = incoming[header..want];
    // Validate the entire record before committing a persistent receipt.
    switch (kind) {
        .sync => {
            if (data.len != 0) return -1;
            sent = ack;
            synced = true;
        },
        .ack => if (data.len != 0) return -1,
        .bytes => {
            if (data.len == 0) return -1;
            ready = data;
        },
        .compressed => {
            if (owner) return -1;
            const len = codec.decode(&decoded, data) orelse return -1;
            ready = decoded[0..len];
        },
        .resize => {
            if (!owner or data.len != 8) return -1;
            inline for (@typeInfo(Window).@"struct".field_names, 0..) |field, i| {
                @field(window, field) = mem.readInt(u16, data[i * 2 ..][0..2], .big);
            }
        },
        .exit => {
            if (owner or data.len != 1) return -1;
            status = data[0];
            finished = true;
        },
        .finished => if (!owner or data.len != 0 or !final_sent or ack != next) return -1,
        .stop => if (!owner or data.len != 0) return -1,
    }
    base = ack;
    have = 0;
    want = header;
    return switch (kind) {
        .resize => 1,
        .finished, .stop => 2,
        else => 0,
    };
}

fn frame(kind: Kind, len: usize) void {
    outgoing[0] = @backingInt(kind);
    mem.writeInt(u16, outgoing[1..3], @intCast(len), .big);
    mem.writeInt(u64, outgoing[3..11], delivered, .big);
    reported = delivered;
    pending = outgoing[0 .. header + len];
}

fn bytes() void {
    const pos: usize = @intCast(sent % journal);
    const len: usize = @intCast(@min(next - sent, block, journal - pos));
    const data = log[pos..][0..len];
    const dest = outgoing[header..];
    if (if (owner) codec.encode(dest, data) else null) |n| {
        frame(.compressed, n);
    } else {
        @memcpy(dest[0..len], data);
        frame(.bytes, len);
    }
    sent += len;
}

fn schedule(ack_due: bool) void {
    if (pending.len != 0 or final_sent) return;
    if (greeting) {
        greeting = false;
        frame(.sync, 0);
    } else if (!synced) return else if (finished or closing) {
        frame(if (finished) .finished else .stop, 0);
        final_sent = true;
    } else if (resize) {
        inline for (@typeInfo(Window).@"struct".field_names, 0..) |field, i| mem.writeInt(u16, outgoing[header + i * 2 ..][0..2], @field(size, field), .big);
        resize = false;
        frame(.resize, 8);
    } else if (sent < next) {
        bytes();
    } else if (status >= 0) {
        outgoing[header] = @intCast(status);
        frame(.exit, 1);
        final_sent = true;
    } else if (reported != delivered and (ack_due or delivered - reported >= 32768)) frame(.ack, 0);
}
export fn transmit_buf(p: *[*]const u8, due: bool) usize {
    schedule(due);
    p.* = pending.ptr;
    return pending.len;
}
// A receipt can ride on another frame. Bound the wait for an otherwise
// idle connection without delaying the caller's own earlier deadline.
export fn poll_transmit(p: *[*]const u8, now: i64, timeout: *c_int) usize {
    if (ack_at == 0 and ack_needed()) ack_at = now + 15;
    const n = transmit_buf(p, ack_at != 0 and now >= ack_at);
    if (!ack_needed()) ack_at = 0;
    if (ack_at > now and ack_at - now < timeout.*) timeout.* = @intCast(ack_at - now);
    return n;
}
export fn transmitted(n: usize) void {
    pending = pending[n..];
    if (synced and pending.len == 0) transmitted_end = @max(transmitted_end, sent);
}
pub export fn peer_synced() bool {
    return synced;
}
export fn ack_needed() bool {
    return delivered != reported;
}
pub export fn completion() c_int {
    if (!final_sent or pending.len != 0) return -1;
    if (finished) return status;
    if (closing) return 255;
    return -1;
}

test "malformed sync cannot retire journal bytes before the next attachment" {
    const testing = std.testing;
    var window: Window = undefined;
    next = 1;
    transmitted_end = 1;
    defer {
        next = 0;
        transmitted_end = 0;
        reconnect();
    }
    reconnect();
    // A sync cannot carry data, even if its receipt falls inside the journal.
    incoming[0..12].* = .{ 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 'x' };
    try testing.expectEqual(-1, received(12, &window));
    reconnect();
    incoming[2] = 0;
    incoming[10] = 0;
    try testing.expectEqual(0, received(header, &window));
    try testing.expectEqual(0, base);
}

test "64-bit offsets survive ring wrap and a missing receipt at 4 GiB" {
    const expectEqual = std.testing.expectEqual;
    const start = (@as(u64, 1) << 32) - 1;
    defer {
        base = 0;
        next = 0;
        transmitted_end = 0;
        reconnect();
    }
    base = start;
    next = start;
    transmitted_end = start;
    var ptr: [*]u8 = undefined;
    try expectEqual(1, source_buf(&ptr));
    ptr[0] = 'a';
    sourced(1);
    try expectEqual(block, source_buf(&ptr));
    ptr[0] = 'b';
    sourced(1);
    var window: Window = undefined;
    var tx: [*]const u8 = undefined;
    for (0..2) |i| {
        reconnect();
        transmitted(transmit_buf(&tx, true));
        incoming[0..3].* = .{ 1, 0, 0 };
        mem.writeInt(u64, incoming[3..11], start + i, .big);
        try expectEqual(0, received(header, &window));
        try expectEqual(header + 1, transmit_buf(&tx, true));
        try expectEqual("ab"[i], tx[header]);
        transmitted(header + 1);
    }
}

test "a delayed receipt bounds sleep, but cannot outlive its attachment" {
    defer {
        delivered = 0;
        reported = 0;
        reconnect();
    }
    var p: [*]const u8 = undefined;
    var timeout: c_int = 500;
    for ([_]i64{ 100, 103 }) |now| {
        reconnect();
        reported = 0;
        delivered = 1;
        greeting = false;
        synced = true;
        timeout = 500;
        try std.testing.expectEqual(0, poll_transmit(&p, now, &timeout));
        try std.testing.expectEqual(15, timeout);
    }
    timeout = 2;
    try std.testing.expectEqual(0, poll_transmit(&p, 110, &timeout));
    try std.testing.expectEqual(2, timeout);
    try std.testing.expectEqual(header, poll_transmit(&p, 118, &timeout));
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
