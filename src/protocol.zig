//! Drive independent endpoints without clocks, SSH, or a reference encoder.
const std = @import("std");
const wire = @import("wire.zig");
const skipping = @import("skip.zig");
const Client = wire.Wire(.client);
const Owner = wire.Wire(.owner);
const expect = std.testing.expect;
const mem = std.mem;
const block = 16384;
const default_seed = 0x7a7a68;

// Protocol constants and byte layout are expectations, not imports from wire.
fn header(kind: u8, len: u16, receipt: u64) [11]u8 {
    var h: [11]u8 = undefined;
    h[0] = kind;
    mem.writeInt(u16, h[1..3], len, .big);
    mem.writeInt(u64, h[3..11], receipt, .big);
    return h;
}

fn equal(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, actual);
}

fn source(peer: anytype, data: []const u8) !usize {
    const buf = peer.sourceBuf();
    try expect(buf.len <= block);
    const n = @min(buf.len, data.len);
    if (n != 0) {
        @memcpy(buf[0..n], data[0..n]);
        peer.sourced(n);
    }
    return n;
}

fn feed(peer: anytype, data: []const u8) !wire.Result {
    var window: wire.Window = undefined;
    return feedWindow(peer, data, &window);
}

fn feedWindow(peer: anytype, data: []const u8, window: *wire.Window) !wire.Result {
    var rest = data;
    while (rest.len > 0) {
        const buf = peer.receiveBuf();
        try expect(buf.len > 0 and buf.len <= block + 11);
        const n = @min(buf.len, rest.len);
        @memcpy(buf[0..n], rest[0..n]);
        rest = rest[n..];
        const result = peer.received(n, window);
        if (result != .ok) {
            try expect(rest.len == 0);
            return result;
        }
    }
    return .ok;
}

fn send(peer: anytype, expected: []const u8) !void {
    try equal(expected, peer.transmitBuf(true));
    peer.transmitted(expected.len);
}

fn sync(peer: anytype, delivered: u64, receipt: u64) !void {
    peer.reconnect();
    try send(peer, &header(1, 0, delivered));
    try expect(try feed(peer, &header(1, 0, receipt)) == .ok and peer.synced);
}

fn snapshots(client: *Client, owner: *Owner) !void {
    errdefer std.debug.print("protocol snapshots\n", .{});
    try sync(client, 0, 0);
    try sync(owner, 0, 0);
    const size: wire.Window = .{ .rows = 24, .cols = 132, .x = 800, .y = 600 };
    client.setSize(size);
    const resize = header(4, 8, 0) ++ "\x00\x18\x00\x84\x03\x20\x02\x58";
    try send(client, resize);
    var window: wire.Window = undefined;
    try expect(try feedWindow(owner, resize, &window) == .resize);
    try std.testing.expectEqual(size, window);
    client.escapes = true;
    for ("~~x\r~q\n") |ch| try expect(try source(client, &.{ch}) == 1);
    const keys = header(2, 6, 0) ++ "~x\r~q\n";
    try send(client, keys);
    try expect(try feed(owner, keys) == .ok);
    try equal("~x\r~q\n", owner.sinkBuf());
    owner.consumed(2);
    try expect(owner.ackNeeded() and owner.transmitBuf(false).len == 0);
    const ack = header(3, 0, 2);
    try send(owner, &ack);
    try expect(!owner.ackNeeded());
    try expect(try feed(client, &ack) == .ok);
    try expect(try feed(client, &header(3, 0, 1)) == .invalid); // rollback
    try sync(client, 0, 2);
    try send(client, resize);
    try send(client, header(2, 4, 0) ++ "\r~q\n");
    try expect(try source(client, "~") == 1 and !client.closing);
    try expect(try source(client, ".") == 1 and client.closing);
    try send(client, &header(7, 0, 0));
    try expect(client.completion() == 255);
}

// Datagrams are live and have delivered some. Records from ssh go on where the
// last one ended, unless one says otherwise.
fn beside(client: *Client, owner: *Owner) !void {
    errdefer std.debug.print("beside datagrams\n", .{});
    try sync(client, 0, 0);
    try sync(owner, 0, 0);
    try expect(try source(client, "key") == 3);
    try send(client, header(2, 3, 0) ++ "key");
    try expect(try source(owner, "abcdef") == 6);
    try send(owner, header(2, 6, 0) ++ "abcdef");
    client.join();
    owner.join();
    try expect(client.transmitBuf(true).len == 0 and owner.receiveBuf().len == 0);
    client.base = 3;
    client.delivered = 4;
    try expect(try feed(client, header(2, 6, 0) ++ "abcdef") == .ok);
    try expect(client.base == 3); // the receipt was older
    try equal("ef", client.sinkBuf());
    client.consumed(2);
    // Little output does not go by ssh, much does, from the first unconfirmed.
    owner.base = 6;
    try expect(try source(owner, "gh") == 2 and owner.transmitBuf(true).len == 0);
    owner.base = 8;
    const much: [block]u8 = @splat('x');
    try expect(try source(owner, &much) == block);
    const skip = header(10, 8, 0) ++ "\x00\x00\x00\x00\x00\x00\x00\x08";
    try equal(skip, owner.transmitBuf(true));
    owner.transmitted(5);
    // Datagrams may confirm everything now, but the half record needs its end.
    owner.base = owner.next;
    try expect(owner.streaming());
    owner.base = 8;
    try send(owner, skip[5..]);
    client.delivered = 8;
    try expect(try feed(client, skip) == .ok);
    try expect(try feed(client, owner.transmitBuf(true)) == .ok);
    try equal(&much, client.sinkBuf());
    client.consumed(block);
    // Neither back nor beyond what was delivered.
    for ([_][]const u8{ "\x00\x07", "\x40\x09", "\x7f\xff" }) |place| {
        client.have = 0;
        client.want = 11;
        try expect(try feed(client, &(header(10, 8, 0) ++ @as([6]u8, @splat(0)) ++ place[0..2].*)) == .invalid);
    }
}

fn reject(peer: anytype) !void {
    const owner = @TypeOf(peer) == *Owner;
    errdefer std.debug.print("rejection checks: {s}\n", .{if (owner) "owner" else "client"});
    for (0..256) |kind| {
        errdefer std.debug.print("kind={d}\n", .{kind});
        const empty = header(@intCast(kind), 0, 0);
        peer.reconnect();
        if (kind != 1) try expect(try feed(peer, &empty) == .invalid);
        try sync(peer, 0, 0);
        const ok = kind == 3 or ((kind == 7 or kind == 12) and owner);
        try expect((try feed(peer, &empty) != .invalid) == ok);
    }
    // Correct payloads in the wrong direction must fail independently of length.
    const zeros: [8]u8 = @splat(0);
    if (owner) {
        try sync(peer, 0, 0);
        try expect(try feed(peer, header(5, 1, 0) ++ "\x25") == .invalid);
        try sync(peer, 0, 0);
        try expect(try feed(peer, header(8, 3, 0) ++ "\x00\x01x") == .invalid);
    } else {
        try sync(peer, 0, 0);
        try expect(try feed(peer, header(4, 8, 0) ++ &zeros) == .invalid);
    }
    for ([_][]const u8{
        &header(2, block + 1, 0),
        &header(2, 65535, 0),
        header(3, 1, 0) ++ zeros[0..1],
        header(4, 7, 0) ++ zeros[0..7],
        header(5, 2, 0) ++ zeros[0..2],
        header(8, 6, 0) ++ zeros[0..6],
        &header(3, 0, 1),
    }) |bad| {
        try sync(peer, 0, 0);
        try expect(try feed(peer, bad) == .invalid);
    }
    peer.reconnect();
    try expect(try source(peer, "queued offline") == 14);
    try expect(try feed(peer, &header(1, 0, 1)) == .invalid);
    try sync(peer, 0, 0);
    const tx = peer.transmitBuf(true);
    try expect(tx.len == 11 + 14);
    peer.transmitted(tx.len - 1);
    peer.reconnect();
    try expect(try feed(peer, &header(1, 0, 1)) == .invalid);
}

fn cuts(buffers: *Client.Buffers) !void {
    const record = header(2, 6, 0) ++ "abcdef";
    for (0..record.len + 1) |cut| {
        errdefer std.debug.print("data cut {d}\n", .{cut});
        var peer: Client = .{ .buffers = buffers };
        try sync(&peer, 0, 0);
        try expect(try feed(&peer, record[0..cut]) == .ok);
        const complete = cut == record.len;
        try equal(if (complete) "abcdef" else "", peer.sinkBuf());
        if (complete) peer.consumed(3);
        try sync(&peer, if (complete) 3 else 0, 0);
        try expect(peer.sinkBuf().len == 0);
    }
}

fn exitCuts(c: *Client.Buffers, o: *Owner.Buffers) !void {
    const end = header(5, 1, 0) ++ "\x25";
    const receipt = header(6, 0, 0);
    const total = end.len + receipt.len;
    for (0..total) |cut| {
        errdefer std.debug.print("exit cut {d}\n", .{cut});
        var client: Client = .{ .buffers = c };
        var owner: Owner = .{ .buffers = o };
        owner.status = 37;
        // Retry on a fresh attachment, retaining only persistent state.
        for ([_]usize{ cut, total }) |limit| {
            try sync(&owner, 0, 0);
            try sync(&client, 0, 0);
            try equal(end, owner.transmitBuf(true));
            const n = @min(limit, end.len);
            owner.transmitted(n);
            try expect(try feed(&client, end[0..n]) == .ok);
            if (n == end.len) {
                try equal(&receipt, client.transmitBuf(true));
                const m = limit - n;
                client.transmitted(m);
                try expect(try feed(&owner, receipt[0..m]) == @as(wire.Result, if (limit == total) .end else .ok));
            }
            try expect(client.completion() == @as(?u8, if (limit == total) 37 else null));
        }
    }
}

fn choose(random: std.Random, choices: []const usize) usize {
    return choices[random.uintLessThan(usize, choices.len)];
}

// Generate compressed records directly. The run repeats the literal suffix,
// including overlaps. Never use the shipping encoder to define valid input.
fn records(client: *Client, seed: u64, trials: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var record: [11 + 2 + 64 + 4]u8 = undefined;
    for (0..trials) |case| {
        const len = random.intRangeAtMost(usize, 1, 64);
        const literal = record[13..][0..len];
        random.bytes(literal);
        var distance = random.intRangeAtMost(usize, 1, len);
        var count = choose(random, &.{ 4, 5, block - len, random.intRangeAtMost(usize, 4, 512) });
        switch (case % 4) {
            0 => distance = choose(random, &.{ 0, len + 1, 65535 }),
            1 => count = choose(random, &.{ 0, 3, block - len + 1, 65535 }),
            else => {},
        }
        errdefer std.debug.print("seed {d}, record {d}, literals {d}, distance {d}, count {d}\n", .{ seed, case, len, distance, count });
        record[0..11].* = header(8, @intCast(len + 6), 0);
        mem.writeInt(u16, record[11..13], @intCast(len), .big);
        mem.writeInt(u16, record[13 + len ..][0..2], @intCast(distance), .big);
        mem.writeInt(u16, record[15 + len ..][0..2], @intCast(count), .big);
        try sync(client, 0, 0);
        const result = try feed(client, record[0 .. 17 + len]);
        if (case % 4 < 2) {
            try expect(result == .invalid);
        } else {
            try expect(result == .ok);
            const out = client.sinkBuf();
            try expect(out.len == len + count);
            try equal(literal, out[0..len]);
            for (out[len..], 0..) |byte, i| try expect(byte == literal[len - distance + i % distance]);
        }
    }
}

const Stream = struct {
    bytes: []const u8,
    supplied: usize = 0,
    delivered: usize = 0,
    remaining: usize = 0,

    fn fill(self: *Stream, sender: anytype) !void {
        while (true) {
            const n = try source(sender, self.bytes[self.supplied..]);
            if (n == 0) break;
            self.supplied += n;
        }
    }
};

fn replay(client: *Client, owner: *Owner, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const capacity = [_]usize{ 65536, 4 << 20 };
    const alloc = std.heap.page_allocator;
    const input = try alloc.alloc(u8, 3 * capacity[0] + 1);
    defer alloc.free(input);
    const output = try alloc.alloc(u8, 5 << 20);
    defer alloc.free(output);
    random.bytes(input);
    random.bytes(output[0 .. 2 << 20]);
    for (output[2 << 20 ..], 0..) |*b, i| b.* = "abc"[i % 3];
    var streams = [_]Stream{ .{ .bytes = input }, .{ .bytes = output } };
    const peers = .{ client, owner };
    inline for (peers, 0..) |peer, i| {
        try streams[i].fill(peer);
        try expect(streams[i].supplied == capacity[i]);
    }
    var kinds: [256]bool = @splat(false);
    var attachments: usize = 0;
    for (0..100000) |step| {
        errdefer std.debug.print("seed {d}, step {d}, delivered {d}/{d}\n", .{ seed, step, streams[0].delivered, streams[1].delivered });
        if (step == 0 or random.uintLessThan(u32, 37) == 0) {
            inline for (peers, 0..) |peer, i| {
                streams[i].remaining = 0;
                peer.reconnect();
                try equal(&header(1, 0, streams[1 - i].delivered), peer.transmitBuf(true));
            }
            attachments += 1;
        }
        inline for (peers, 0..) |sender, i| {
            const receiver = peers[1 - i];
            const stream = &streams[i];
            try stream.fill(sender);
            const frame = sender.transmitBuf(true);
            const room = receiver.receiveBuf().len;
            try expect(frame.len <= block + 11 and room <= block + 11);
            if (frame.len != 0 and room != 0) {
                if (stream.remaining == 0) {
                    try expect(frame.len >= 11 and frame.len - 11 == mem.readInt(u16, frame[1..3], .big));
                    kinds[frame[0]] = true;
                } else try expect(frame.len == stream.remaining);
                const n = @min(frame.len, room, choose(random, &.{ 1, 7, 93, 4096, block }));
                stream.remaining = frame.len - n;
                try expect(try feed(receiver, frame[0..n]) == .ok);
                sender.transmitted(n);
            }
            const sink = receiver.sinkBuf();
            if (sink.len != 0) {
                try expect(sink.len <= block and sink.len <= stream.bytes.len - stream.delivered);
                const n = @min(sink.len, choose(random, &.{ 1, 37, 2048, block }));
                try equal(stream.bytes[stream.delivered..][0..n], sink[0..n]);
                receiver.consumed(n);
                stream.delivered += n;
            }
        }
        if (streams[0].delivered == input.len and streams[1].delivered == output.len and
            client.transmitBuf(true).len == 0 and !client.ackNeeded() and
            owner.transmitBuf(true).len == 0 and !owner.ackNeeded()) break;
    } else {
        std.debug.print("seed {d} stalled: delivered {d}/{d}\n", .{ seed, streams[0].delivered, streams[1].delivered });
        return error.TestUnexpectedResult;
    }
    try expect(kinds[1] and kinds[2] and kinds[3] and kinds[8] and attachments > 1);
    owner.status = 37;
    const end = header(5, 1, input.len) ++ "\x25";
    try send(owner, end);
    try expect(try feed(client, end) == .ok);
    const receipt = header(6, 0, output.len);
    try equal(&receipt, client.transmitBuf(true));
    client.transmitted(10);
    try expect(client.completion() == null);
    client.transmitted(1);
    try expect(client.completion() == 37 and try feed(owner, &receipt) == .end);
    std.debug.print("seed {d}: {d} cuts, {d} bytes, both journals wrapped\n", .{ seed, attachments - 1, input.len + output.len });
}

// Output that a program writes, through a companion that patches, refuses and
// dies, over a slow line that is cut at any byte, to users who come and go.
fn skips(c: *Client.Buffers, o: *Owner.Buffers, seed: u64) !u64 {
    const Line = struct {
        data: [3000]u8 = undefined,
        len: usize = 0,

        fn move(self: *@This(), from: anytype, to: anytype, budget: usize) !wire.Result {
            const tx = from.transmitBuf(true);
            const n = @min(tx.len, self.data.len - self.len);
            @memcpy(self.data[self.len..][0..n], tx[0..n]);
            self.len += n;
            if (n != 0) from.transmitted(n);
            const rx = to.receiveBuf();
            const got = @min(rx.len, self.len, budget);
            if (got == 0) return .ok;
            @memcpy(rx[0..got], self.data[0..got]);
            mem.copyForwards(u8, &self.data, self.data[got..self.len]);
            self.len -= got;
            var window: wire.Window = undefined;
            const result = to.received(got, &window);
            if (result == .resize) to.size = window;
            return result;
        }
    };
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const size: wire.Window = .{ .rows = 24, .cols = 80, .x = 0, .y = 0 };
    var client: Client = .{ .buffers = c, .size = size };
    var owner: Owner = .{ .buffers = o };
    const answer = try std.heap.page_allocator.create([1 << 20]u8);
    defer std.heap.page_allocator.destroy(answer);
    var skip: skipping.Skip = .{ .buffer = answer };
    skip.resize(&owner, size);
    var toy: skipping.Toy = .{ .random = random };
    var user: skipping.Reader = .{};
    var lines: [2]Line = @splat(.{});
    const total = 6 << 20;
    const speed = choose(random, &.{ 100, 300, 3000 });
    // It dies on the way or together with the program.
    const death = @min(total, random.uintAtMost(u64, total * 5 / 4));
    toy.pace = choose(random, &.{ 5000, 200, 20 });
    const calm = random.boolean();
    const steady = random.boolean();
    if (random.boolean()) toy.slow = 90;
    defer toy.sizes.deinit(std.heap.page_allocator);
    try toy.sizes.append(std.heap.page_allocator, 0);
    var well = true;
    var made: u64 = 0;
    var applied = size;
    var offline: i64 = 0;
    var now: i64 = 1;
    client.reconnect();
    owner.reconnect();
    while (user.at != total or owner.base != owner.read) : (now += 1) {
        errdefer std.debug.print("skips: seed {d}, ms {d}, made {d}, seen {d}, on {}\n", .{ seed, now, made, user.at, skip.on });
        try expect(now < 600_000);
        if (now == 40 and !skip.over) try expect(skip.start(&owner, now));
        if (well and made >= death) {
            well = false;
            if (random.boolean()) {
                toy.dead = true;
            } else {
                toy.silent = true;
            }
        }
        // It ends with a line that is good enough, whatever became of the companion.
        const fast = made == total;
        for (0..4) |_| {
            const n = @min(owner.sourceBuf().len, total - made, random.uintAtMost(usize, 3000));
            for (owner.sourceBuf()[0..n], made..) |*byte, i| byte.* = skipping.Toy.byte(i);
            made += n;
            if (n != 0) owner.sourced(n);
        }
        if (owner.size.rows != 0 and !std.meta.eql(owner.size, applied)) {
            applied = owner.size;
            skip.resize(&owner, applied);
            if (toy.sizes.getLast() != made) try toy.sizes.append(std.heap.page_allocator, made);
        }
        var wait: i32 = 500;
        skip.turn(&owner, now, &wait);
        toy.turn(&skip, &owner, now) catch |err| {
            std.debug.print("companion: {t}\n", .{err});
            return error.TestUnexpectedResult;
        };
        // It died before it could paint.
        if (!skip.on and skip.restoring) {
            skip.restoring = false;
            user = .{ .at = made, .skipped = user.skipped };
        }
        if (!steady and random.uintLessThan(u32, 100) == 0) client.setSize(.{ .rows = 24, .cols = random.int(u16), .x = 0, .y = 0 });
        if (!calm and random.uintLessThan(u32, 400) == 0) {
            lines = @splat(.{});
            client.reconnect();
            owner.reconnect();
            offline = now + if (random.boolean()) 0 else random.intRangeAtMost(i64, 0, 1000);
            if (random.boolean()) {
                client = .{ .buffers = c };
                client.setSize(applied);
                if (skip.adopt(&owner)) {
                    user.fresh = true;
                    user.have = 0;
                    user.fill = 0;
                } else {
                    skip.stop(&owner);
                    owner = .{ .buffers = o };
                    user = .{ .at = made, .skipped = user.skipped };
                }
            }
        }
        if (now < offline) continue;
        for (0..if (fast) 40 else 1) |_| {
            try expect(try lines[0].move(&owner, &client, speed) == .ok);
            const sink = client.sinkBuf();
            const n = @min(sink.len, choose(random, &.{ 1, 90, block }));
            user.read(sink[0..n]) catch |err| {
                std.debug.print("user: {t}\n", .{err});
                return error.TestUnexpectedResult;
            };
            client.consumed(n);
            try expect(try lines[1].move(&client, &owner, 100) != .invalid);
        }
    }
    return user.skipped;
}

fn check(seed: u64, rounds: usize) !void {
    var c: Client.Buffers = undefined;
    const o = try std.heap.page_allocator.create(Owner.Buffers);
    defer std.heap.page_allocator.destroy(o);
    var client: Client = .{ .buffers = &c };
    var owner: Owner = .{ .buffers = o };
    try snapshots(&client, &owner);
    client = .{ .buffers = &c };
    owner = .{ .buffers = o };
    try beside(&client, &owner);
    client = .{ .buffers = &c };
    owner = .{ .buffers = o };
    try reject(&client);
    try reject(&owner);
    try cuts(&c);
    try exitCuts(&c, o);
    client = .{ .buffers = &c };
    try records(&client, seed, 1024 * rounds);
    var skipped: u64 = 0;
    for (0..100 * rounds) |i| skipped += try skips(&c, o, seed +% i);
    try expect(skipped > 1 << 20);
    for (0..rounds) |i| {
        client = .{ .buffers = &c };
        owner = .{ .buffers = o };
        try replay(&client, &owner, seed +% i);
    }
}

test "protocol snapshots, rejection, cuts, generated records and replay" {
    try check(default_seed, 1);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const rounds: usize = switch (args.len) {
        1 => 1,
        2 => if (mem.eql(u8, args[1], "--fuzz")) 16 else return error.InvalidArguments,
        else => return error.InvalidArguments,
    };
    const seed = if (init.environ_map.get("ZZH_SEED")) |value|
        try std.fmt.parseInt(u64, value, 0)
    else
        default_seed;
    // Only failed oracle expectations count as detected mutations.
    check(seed, rounds) catch |err| switch (err) {
        error.TestUnexpectedResult, error.TestExpectedEqual => std.process.exit(42),
        else => return err,
    };
}
