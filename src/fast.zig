//! The fast path: one session's state in sealed UDP datagrams. No OS here.
//! ssh logs in, carries the key and stays the fallback. A datagram repeats the
//! sender's whole state and a piece of its journal at an absolute offset, so a
//! lost, repeated or reordered one does no harm and a new address needs no login.
const std = @import("std");
const mem = std.mem;
const wire = @import("wire.zig");
const codec = @import("block");
const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const key_length = Aead.key_length;
const head = 45;
// Two sizes only: length must not tell keys from pastes, or keys from nothing.
const small = 80;
const large = 1140; // fits the smallest IPv6 path
const seal = 8 + Aead.tag_length;
pub const max = seal + head + large;
// While someone types, datagrams leave by the clock, and for a random while
// after. The other side answers each one. What was typed when stays private.
const tick = 20;
const settle = 4; // lets an echo ride on the answer
const most = 512;
const most_at_once = 16; // per millisecond

const Flags = packed struct(u8) { live: bool = false, ask: bool = false, typing: bool = false, compressed: bool = false, exited: bool = false, final: bool = false, unused: u2 = 0 };

pub fn Fast(comptime role: wire.Role) type {
    const owner = role == .owner;
    return struct {
        const Self = @This();
        const Peer = wire.Wire(role);

        key: [key_length]u8,
        random: u64 = 0, // jitter only
        live: bool = false, // the data path. Before, only probes.
        joined: bool = false, // client: the owner has changed over too
        told: bool = false,
        reached: bool = false, // the other side has heard us
        sent: u64 = 0, // datagrams, and the nonce: never reset under one key
        seen: u64 = 0, // the newest datagram from the other side
        seen_at: i64 = 0,
        done: u64 = 0, // the newest whose content reached the sink
        done_at: i64 = 0,
        // Datagrams on their way. Like TCP: double each round trip up to the
        // threshold, then one more per round trip; give way when one is lost.
        window: u64 = 10,
        threshold: u64 = most,
        grown: u64 = 0,
        burst: u32 = 0,
        burst_at: i64 = 0,
        arrived: u64 = 0, // the newest of ours the other side has seen
        rtt: i64 = 200,
        jitter: i64 = 100,
        timeout: i64 = 400,
        resend_at: ?i64 = null,
        probe: ?struct { number: u64, end: u64, at: i64 } = null,
        ack_at: ?i64 = null,
        answer_at: ?i64 = null,
        tick_at: i64 = 0,
        typing_until: i64 = 0,
        typed: u64 = 0,
        spoke_at: i64 = 0,
        unreported: usize = 0,
        their_size: wire.Window = .{ .rows = 0, .cols = 0, .x = 0, .y = 0 },
        our_size: wire.Window = .{ .rows = 0, .cols = 0, .x = 0, .y = 0 },
        finals: u8 = 0,
        ending: bool = false, // the client is done; first deliver what came along
        exit_told: ?u64 = null, // the datagram that first carried the exit status
        exit_known: bool = false,
        plain: [head + large]u8 = undefined,
        out: [max]u8 = undefined,
        plain_out: [head + large]u8 = undefined,

        fn nonce(number: u64, from_owner: bool) [Aead.nonce_length]u8 {
            var n: [Aead.nonce_length]u8 = @splat(0);
            n[0] = @intFromBool(from_owner);
            mem.writeInt(u64, n[4..], number, .big);
            return n;
        }

        // From here on the journal moves by datagram. Bytes still inside ssh are
        // never read again; their offsets are below what gets repeated here.
        pub fn start(self: *Self, w: *Peer, now: i64) void {
            self.live = true;
            self.joined = false;
            self.told = false;
            self.seen_at = now;
            self.typed = w.next;
            w.reconnect();
            w.greeting = false;
            w.sent = w.base;
            w.synced = true;
            self.probe = null;
            self.resend_at = null;
        }

        // Null: not from the other side, or nothing in it for us.
        pub fn received(self: *Self, w: *Peer, datagram: []const u8, now: i64) ?struct { newest: bool, result: wire.Result } {
            if (datagram.len < seal + head or datagram.len > max) return null;
            const number = mem.readInt(u64, datagram[0..8], .big);
            const text = datagram[8 .. datagram.len - Aead.tag_length];
            const plain = self.plain[0..text.len];
            Aead.decrypt(plain, text, datagram[8 + text.len ..][0..Aead.tag_length].*, "", nonce(number, !owner), self.key) catch return null;
            const newest = number > self.seen;
            const flags: Flags = @bitCast(plain[0]);
            const len = mem.readInt(u16, plain[2..4], .big);
            const hold = mem.readInt(u16, plain[4..6], .big);
            const seen = mem.readInt(u64, plain[6..14], .big);
            const ack = mem.readInt(u64, plain[14..22], .big);
            const offset = mem.readInt(u64, plain[22..30], .big);
            if (len > plain.len - head or seen > self.sent) return null;
            if (newest) {
                self.seen = number;
                self.seen_at = now;
                self.reached = self.reached or seen != 0;
            }
            if (owner and flags.live and !self.live and newest) self.start(w, now);
            if (!self.live) {
                if (newest and flags.ask) self.answer_at = now;
                return .{ .newest = newest, .result = .ok };
            }
            w.heard = true;
            if (ack > w.transmitted_end) return .{ .newest = newest, .result = .invalid };
            if (ack > w.base) {
                w.base = ack;
                w.sent = @max(w.sent, ack);
                self.resend_at = if (w.sent > w.base) now + self.timeout else null;
            }
            if (seen > self.arrived) {
                self.grown += seen - self.arrived;
                self.arrived = seen;
                if (self.window < self.threshold) {
                    self.window += self.grown;
                    self.grown = 0;
                } else if (self.grown >= self.window) {
                    self.window += 1;
                    self.grown = 0;
                }
                self.window = @min(self.window, most);
            }
            if (self.probe) |p| if (seen >= p.number) {
                // A sink that paused for longer than the field can say tells nothing.
                if (hold < 65535) self.measure(@max(1, now - p.at - hold));
                self.probe = null;
                if (ack < p.end) self.lost(w);
            };
            if (newest) {
                if (owner) {
                    if (flags.ask) self.answer_at = self.answer_at orelse now + settle;
                    self.typing_until = if (flags.typing) now + 3 * tick else 0;
                    self.their_size = .decode(plain[37..45]);
                    if (flags.final) self.ending = true;
                    if (self.exit_told) |told| if (seen >= told) {
                        self.exit_known = true;
                    };
                } else {
                    if (flags.live) self.joined = true;
                    if (flags.exited) {
                        w.status = plain[1];
                        w.finished = true;
                    }
                }
            }
            if (len != 0) {
                self.unreported += 1;
                self.ack_at = self.ack_at orelse now + 15;
                // Repeats, and anything after a gap, only cost an answer.
                if (offset <= w.delivered and w.ready.len == 0) {
                    const piece = plain[head..][0..len];
                    const data = if (!flags.compressed) piece else if (owner) return .{ .newest = newest, .result = .invalid } else w.buffers.decoded[0 .. codec.decode(&w.buffers.decoded, piece) orelse return .{ .newest = newest, .result = .invalid }];
                    const old = w.delivered - offset;
                    if (old < data.len) w.ready = data[@intCast(old)..];
                }
            }
            return .{ .newest = newest, .result = .ok };
        }

        fn measure(self: *Self, sample: i64) void {
            self.jitter = @divTrunc(3 * self.jitter + @as(i64, @intCast(@abs(self.rtt - sample))), 4);
            self.rtt = @divTrunc(7 * self.rtt + sample, 8);
            self.timeout = std.math.clamp(self.rtt + 4 * self.jitter + tick, 60, 2000);
        }

        fn lost(self: *Self, w: *Peer) void {
            w.sent = w.base;
            self.window = @max(4, self.window * 7 / 10);
            self.threshold = self.window;
            self.grown = 0;
        }

        // Call until it returns null. The wait shrinks to when it next has a say.
        pub fn transmit(self: *Self, w: *Peer, now: i64, wait: *i32) ?[]const u8 {
            if (!self.live) {
                if (self.answer_at == null) return null;
                self.answer_at = null;
                return self.build(w, now, .{}, false);
            }
            if (self.resend_at) |at| if (now >= at) {
                self.lost(w);
                self.window = 4;
                self.arrived = self.sent; // whatever was on its way is gone
                self.probe = null;
                self.timeout = @min(2000, self.timeout * 2);
                self.resend_at = null;
            };
            if (!owner and w.next != self.typed) {
                if (now >= self.typing_until) self.tick_at = now;
                self.typed = w.next;
                self.random = self.random *% 6364136223846793005 +% 1442695040888963407;
                self.typing_until = now + 1000 + @as(i64, @intCast(self.random >> 53));
            }
            const typing = now < self.typing_until;
            const waiting = w.next - w.sent;
            // More than a small piece is output or a paste, and no secret rhythm.
            const bulk = w.next - w.base > small and waiting != 0 and self.sent - self.arrived < self.window;
            if (bulk) {
                if (now != self.burst_at) {
                    // What the line could take before a pause says little about now.
                    if (now - self.burst_at > self.timeout) self.window = @min(self.window, 10);
                    self.burst_at = now;
                    self.burst = 0;
                }
                self.burst += 1;
                if (self.burst <= most_at_once) return self.build(w, now, .{ .typing = typing and !owner }, true);
            }

            var due: ?i64 = if (bulk) now + 1 else null;
            const first = struct {
                fn first(a: ?i64, b: i64) i64 {
                    return @min(a orelse b, b);
                }
            }.first;
            const final = if (owner) false else w.finished or w.closing;
            const news = waiting != 0 and w.next - w.base <= small;
            if (owner) {
                if (self.answer_at) |at| due = at;
                if (news) due = first(due, if (typing) self.typing_until else now);
                // Nothing else would repeat a lost exit notice.
                if (w.status != null and w.base == w.next and !self.exit_known)
                    due = first(due, if (self.exit_told == null) now else self.spoke_at + self.timeout);
            } else {
                if (typing or news) due = self.tick_at;
                if (!std.meta.eql(self.our_size, w.size)) due = first(due, now);
                due = first(due, self.spoke_at + if (now - self.seen_at > wire.heartbeat_ms) @as(i64, 1000) else wire.heartbeat_ms);
                // The owner stays with ssh, which we no longer read, until it hears this.
                if (!self.joined) due = first(due, if (self.told) self.spoke_at + 50 else now);
                if (final) due = if (self.finals == 0) now else self.spoke_at + tick;
            }
            // A receipt waits until the sink has taken the content. While someone
            // types, it rides on the clocked datagrams.
            if (self.ack_at) |at| if (w.ready.len == 0 and (!typing or self.unreported > 2)) {
                due = first(due, if (self.unreported > 2) now else at);
            };
            if (due != null and now >= due.?) {
                if (final) self.finals +|= 1;
                if (!owner and self.finals >= 5) w.final_sent = true;
                if (!owner and typing) self.tick_at = @max(self.tick_at + tick, now + 1);
                self.told = true;
                const ask = !owner and (typing or !self.joined or now - self.spoke_at >= 1000 or self.unreported == 0);
                return self.build(w, now, .{ .ask = ask, .typing = typing and !owner, .final = final }, false);
            }
            if (self.resend_at) |at| due = first(due, at);
            if (due) |at| wait.* = @intCast(std.math.clamp(at - now, 0, wait.*));
            return null;
        }

        // A first word to a new address: opens the way through a firewall.
        pub fn hello(self: *Self, w: *Peer, now: i64) []const u8 {
            return self.build(w, now, .{ .ask = !owner }, false);
        }

        fn build(self: *Self, w: *Peer, now: i64, given: Flags, big: bool) []const u8 {
            var flags = given;
            flags.live = self.live;
            const plain = &self.plain_out;
            const room: usize = if (big) large else small;
            @memset(plain[0 .. head + room], 0);
            var len: usize = 0;
            var from = w.sent;
            if (self.live) {
                // Repeat what is not confirmed yet as long as it is short: a lost
                // key comes back with the next datagram, not after a timeout.
                if (w.next - w.base <= room) from = w.base;
                const journal = w.buffers.log.len;
                const pos: usize = @intCast(from % journal);
                const there: usize = @intCast(@min(w.next - from, journal - pos));
                var taken: usize = @intCast(@min(w.next - from, room));
                if (owner and big) {
                    var n = @min(there, 8192);
                    while (n > room / 2) : (n /= 2) if (codec.encode(&w.buffers.outgoing, w.buffers.log[pos..][0..n])) |size| if (size <= room and n > taken / 2) {
                        @memcpy(plain[head..][0..size], w.buffers.outgoing[0..size]);
                        flags.compressed = true;
                        len = size;
                        taken = n;
                        break;
                    };
                }
                if (!flags.compressed) {
                    len = taken;
                    // Across the end of the ring: a repeated piece that stops there
                    // would never get to the rest.
                    const straight = @min(len, there);
                    @memcpy(plain[head..][0..straight], w.buffers.log[pos..][0..straight]);
                    @memcpy(plain[head + straight ..][0 .. len - straight], w.buffers.log[0 .. len - straight]);
                }
                const end = from + taken;
                w.sent = @max(w.sent, end);
                w.transmitted_end = @max(w.transmitted_end, w.sent);
                if (taken != 0) {
                    if (self.probe == null) self.probe = .{ .number = self.sent + 1, .end = end, .at = now };
                    self.resend_at = self.resend_at orelse now + self.timeout;
                }
                if (owner and w.status != null and w.base == w.next) {
                    flags.exited = true;
                    self.exit_told = self.exit_told orelse self.sent + 1;
                    plain[1] = w.status.?;
                }
            }
            if (w.ready.len == 0) {
                self.done = self.seen;
                self.done_at = self.seen_at;
            }
            self.sent += 1;
            plain[0] = @bitCast(flags);
            mem.writeInt(u16, plain[2..4], @intCast(len), .big);
            mem.writeInt(u16, plain[4..6], @intCast(std.math.clamp(now - self.done_at, 0, 65535)), .big);
            mem.writeInt(u64, plain[6..14], self.done, .big);
            mem.writeInt(u64, plain[14..22], w.delivered, .big);
            mem.writeInt(u64, plain[22..30], from, .big);
            w.size.encode(plain[37..45]);
            self.our_size = w.size;
            w.reported = w.delivered;
            self.spoke_at = now;
            self.answer_at = null;
            if (w.ready.len == 0) {
                self.ack_at = null;
                self.unreported = 0;
            }
            const text = self.out[8..][0 .. head + room];
            mem.writeInt(u64, self.out[0..8], self.sent, .big);
            Aead.encrypt(text, self.out[8 + text.len ..][0..Aead.tag_length], plain[0..text.len], "", nonce(self.sent, owner), self.key);
            return self.out[0 .. seal + text.len];
        }
    };
}

// Both ends over a simulated network. Every byte must arrive once, in order,
// whatever the network does.
const Net = struct {
    const Packet = struct { at: i64, len: usize, data: [max]u8 };
    a: *wire.Wire(.client),
    b: *wire.Wire(.owner),
    fa: Fast(.client),
    fb: Fast(.owner),
    to: [2][2 * most]Packet = undefined,
    count: [2]usize = .{ 0, 0 },
    now: i64 = 1000,
    random: std.Random.DefaultPrng,
    loss: u8 = 0,
    delay: i64 = 20,
    burst: usize = 0, // datagrams of the owner in this millisecond
    worst: usize = 0,
    jitter: u8 = 0,
    log: std.ArrayList(struct { from: u8, at: i64, len: usize }) = .empty,
    got: [2]std.ArrayList(u8) = .{ .empty, .empty },

    const gpa = std.testing.allocator;
    fn init(seed: u64) !*Net {
        const n = try gpa.create(Net);
        const a = try gpa.create(wire.Wire(.client));
        const b = try gpa.create(wire.Wire(.owner));
        a.* = .{ .buffers = try gpa.create(wire.Wire(.client).Buffers), .size = .{ .rows = 24, .cols = 80, .x = 0, .y = 0 } };
        b.* = .{ .buffers = try gpa.create(wire.Wire(.owner).Buffers) };
        const key: [key_length]u8 = @splat(7);
        n.* = .{ .a = a, .b = b, .fa = .{ .key = key, .random = seed }, .fb = .{ .key = key }, .random = .init(seed) };
        // Both rings are about to wrap.
        const typed = a.buffers.log.len - 40;
        const shown = 3 * b.buffers.log.len - 100;
        inline for (.{ &a.base, &a.next, &a.transmitted_end, &b.delivered }) |x| x.* = typed;
        inline for (.{ &b.base, &b.next, &b.transmitted_end, &a.delivered }) |x| x.* = shown;
        n.fa.start(a, n.now);
        return n;
    }
    fn deinit(n: *Net) void {
        gpa.destroy(n.a.buffers);
        gpa.destroy(n.b.buffers);
        gpa.destroy(n.a);
        gpa.destroy(n.b);
        n.log.deinit(gpa);
        for (&n.got) |*g| g.deinit(gpa);
        gpa.destroy(n);
    }
    fn put(n: *Net, side: usize, data: []const u8) void {
        const r = n.random.random();
        for (0..if (n.loss != 0 and r.uintLessThan(u8, 100) < 3) 2 else 1) |_| {
            if (r.uintLessThan(u8, 100) < n.loss or n.count[side] == n.to[side].len) continue;
            const p = &n.to[side][n.count[side]];
            p.* = .{ .at = n.now + n.delay + r.uintAtMost(u8, n.jitter), .len = data.len, .data = undefined };
            @memcpy(p.data[0..data.len], data);
            n.count[side] += 1;
        }
    }
    fn step(n: *Net) !void {
        for (0..64) |_| try n.turn();
        n.worst = @max(n.worst, n.burst);
        n.burst = 0;
        n.now += 1;
    }
    fn turn(n: *Net) !void {
        for (0..2) |side| {
            var i: usize = 0;
            if ((if (side == 0) n.a.sinkBuf() else n.b.sinkBuf()).len == 0) while (i < n.count[side]) {
                const p = &n.to[side][i];
                if (p.at > n.now) {
                    i += 1;
                    continue;
                }
                const result = if (side == 0) n.fa.received(n.a, p.data[0..p.len], n.now) else n.fb.received(n.b, p.data[0..p.len], n.now);
                try std.testing.expect(result == null or result.?.result != .invalid);
                n.count[side] -= 1;
                std.mem.copyForwards(Packet, n.to[side][i..n.count[side]], n.to[side][i + 1 .. n.count[side] + 1]);
                break; // like a socket: the rest waits until the sink is free
            };
        }
        var wait: i32 = 500;
        var spin: usize = 0;
        while (n.fa.transmit(n.a, n.now, &wait)) |data| {
            spin += 1;
            if (spin > most) return error.Spinning;
            try n.log.append(gpa, .{ .from = 'c', .at = n.now, .len = data.len });
            n.put(1, data);
        }
        while (n.fb.transmit(n.b, n.now, &wait)) |data| {
            spin += 1;
            if (spin > most) return error.Spinning;
            try n.log.append(gpa, .{ .from = 's', .at = n.now, .len = data.len });
            n.put(0, data);
            n.burst += 1;
        }
        // As in the real loop, the sink takes its bytes after we have spoken.
        for (0..2) |side| {
            const ready = if (side == 0) n.a.sinkBuf() else n.b.sinkBuf();
            try n.got[side].appendSlice(gpa, ready);
            if (side == 0) n.a.consumed(ready.len) else n.b.consumed(ready.len);
        }
    }
    fn feed(w: anytype, data: []const u8) usize {
        const buf = w.sourceBuf();
        const len = @min(buf.len, data.len);
        @memcpy(buf[0..len], data[0..len]);
        w.sourced(len);
        return len;
    }
};

test "bytes arrive once and in order over lossy, repeating, reordering networks" {
    for (0..24) |seed| {
        const n = try Net.init(seed);
        defer n.deinit();
        n.loss = @intCast(seed % 4 * 12);
        n.jitter = @intCast(seed % 3 * 15);
        var text: [2][]u8 = .{ try Net.gpa.alloc(u8, 60_000), try Net.gpa.alloc(u8, 5_000) };
        defer for (text) |t| Net.gpa.free(t);
        const r = n.random.random();
        for (&text) |t| for (t, 0..) |*c, i| {
            c.* = if (i % 200 < 120) 'a' + @as(u8, @intCast(i % 7)) else r.int(u8);
        };
        var fed: [2]usize = .{ 0, 0 };
        while (n.got[0].items.len < text[0].len or n.got[1].items.len < text[1].len) {
            if (n.now > 200_000) return error.Stalled;
            if (r.uintLessThan(u8, 10) == 0) fed[0] += Net.feed(n.b, text[0][fed[0]..][0..@min(text[0].len - fed[0], r.uintAtMost(usize, 5000))]);
            if (r.uintLessThan(u8, 40) == 0) fed[1] += Net.feed(n.a, text[1][fed[1]..][0..@min(text[1].len - fed[1], r.uintAtMost(usize, 90))]);
            try n.step();
        }
        try std.testing.expectEqualSlices(u8, text[0], n.got[0].items);
        try std.testing.expectEqualSlices(u8, text[1], n.got[1].items);
        try std.testing.expectEqual(80, n.fb.their_size.cols);
        n.b.status = 7;
        n.loss = 0;
        while (n.a.completion() == null) : (try n.step()) if (n.now > 300_000) return error.Stalled;
        try std.testing.expectEqual(7, n.a.completion());
    }
}

test "a perfect network never looks lossy" {
    const n = try Net.init(5);
    defer n.deinit();
    var output: [16384]u8 = undefined;
    n.random.random().bytes(&output);
    const begin = n.now;
    while (n.got[0].items.len < 4_000_000) {
        if (n.now > 60_000) return error.Stalled;
        while (Net.feed(n.b, &output) != 0) {}
        try n.step();
    }
    try std.testing.expectEqual(most, n.fb.threshold);
    try std.testing.expect(n.now - begin < 1000); // 40 ms away
    try std.testing.expect(n.worst <= 20); // no thousandfold bursts
}

test "a terminal paused for minutes does not slow recovery afterwards" {
    const n = try Net.init(6);
    defer n.deinit();
    for (0..300) |_| {
        _ = Net.feed(n.b, "x");
        try n.step();
    }
    n.fa.done_at = n.now - 200_000; // the last sink write was long ago
    n.fb.probe = .{ .number = 1, .end = 0, .at = n.now - 200_000 };
    for (0..100) |_| {
        _ = Net.feed(n.b, "x");
        try n.step();
    }
    try std.testing.expect(n.fb.timeout <= 2000);
}

test "the network sees when typing starts, not the keys nor their echoes" {
    // Two rhythms, the same first key: equal traffic in both directions, also
    // when the program is slow to answer.
    for ([_]i64{ 0, 1, 7, 33, 180 }) |slow| {
        var traffic: [2]std.ArrayList(u8) = .{ .empty, .empty };
        defer for (&traffic) |*t| t.deinit(Net.gpa);
        for ([_][]const i64{ &.{ 0, 90, 130, 400, 410, 900 }, &.{ 0, 300, 520, 640, 811, 877 } }, &traffic) |keys, *seen| {
            const n = try Net.init(1);
            defer n.deinit();
            for (0..200) |_| try n.step();
            n.log.clearRetainingCapacity();
            const begin = n.now;
            while (n.now < begin + 1400) {
                for (keys, 0..) |at, k| {
                    if (begin + at == n.now) _ = Net.feed(n.a, "k");
                    // The echo of the first key is as visible as its start.
                    if (k != 0 and begin + at + n.delay + slow == n.now) _ = Net.feed(n.b, "k");
                }
                try n.step();
            }
            for (n.log.items) |p| try seen.print(Net.gpa, "{d}:{d}:{d} ", .{ p.from, p.at - begin, p.len });
            try std.testing.expectEqual(keys.len, n.got[1].items.len);
            try std.testing.expectEqual(keys.len - 1, n.got[0].items.len);
        }
        try std.testing.expectEqualStrings(traffic[0].items, traffic[1].items);
    }
}

test "output goes on when the path changes and nobody types" {
    for (0..20) |seed| {
        const n = try Net.init(seed);
        defer n.deinit();
        n.loss = if (seed == 0) 0 else 40;
        // The knocking has just told the owner everything else.
        n.fa.our_size = n.a.size;
        n.fa.spoke_at = n.now;
        const begin = n.now;
        while (n.got[0].items.len == 0) {
            if (n.now - begin > 1500) return error.Frozen;
            if (n.b.next == n.b.base) _ = Net.feed(n.b, "tick");
            try n.step();
        }
    }
}

test "the end of a program arrives promptly, also right behind its output" {
    for (0..20) |seed| {
        const n = try Net.init(seed);
        defer n.deinit();
        n.loss = if (seed == 0) 0 else 30;
        for (0..500) |_| try n.step();
        _ = Net.feed(n.b, "done");
        n.b.status = 3;
        const begin = n.now;
        while (n.a.completion() == null) : (try n.step())
            if (n.now - begin > @as(i64, if (seed == 0) 200 else 3000)) return error.Late;
        try std.testing.expectEqualStrings("done", n.got[0].items);
    }
}

test "keys that arrive with the goodbye are delivered first" {
    const n = try Net.init(4);
    defer n.deinit();
    _ = Net.feed(n.a, "last");
    n.a.closing = true;
    var wait: i32 = 0;
    const data = n.fa.transmit(n.a, n.now, &wait).?;
    try std.testing.expectEqual(.ok, n.fb.received(n.b, data, n.now).?.result);
    try std.testing.expect(n.fb.ending);
    try std.testing.expectEqualStrings("last", n.b.sinkBuf());
}

test "forged, foreign and replayed datagrams change nothing" {
    const n = try Net.init(3);
    defer n.deinit();
    _ = Net.feed(n.a, "secret");
    var wait: i32 = 0;
    var first: [max]u8 = undefined;
    const data = n.fa.transmit(n.a, n.now, &wait).?;
    @memcpy(first[0..data.len], data);
    const packet = first[0..data.len];
    try std.testing.expect(std.mem.find(u8, packet, "secret") == null);
    // The sender's own direction is not accepted back.
    try std.testing.expect(n.fa.received(n.a, packet, n.now) == null);
    for (0..packet.len) |i| {
        packet[i] ^= 1;
        try std.testing.expect(n.fb.received(n.b, packet, n.now) == null);
        packet[i] ^= 1;
    }
    try std.testing.expect(!n.fb.live);
    try std.testing.expect(n.fb.received(n.b, packet, n.now).?.newest);
    try std.testing.expectEqualStrings("secret", n.b.sinkBuf());
    n.b.consumed(6);
    // A replay must not move the session to the attacker's address.
    try std.testing.expect(!n.fb.received(n.b, packet, n.now).?.newest);
    try std.testing.expectEqualStrings("", n.b.sinkBuf());
}
