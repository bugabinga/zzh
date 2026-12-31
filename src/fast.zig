//! The fast path: one session's state in sealed UDP datagrams. No OS here.
//! ssh logs in, carries the key and stays the fallback. A datagram repeats the
//! sender's whole state and a piece of its journal at an absolute offset, so a
//! lost, repeated or reordered one does no harm and a new address needs no login.
const std = @import("std");
const mem = std.mem;
const wire = @import("wire.zig");
const codec = @import("block");
const skipping = @import("skip.zig");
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
// A frozen ssh takes bytes without complaint. If no receipt comes for this long,
// ask, and repeat the question. An answer without news from ssh decides.
const stalled = 600;
const again = 200;

const Flags = packed struct(u8) { live: bool = false, ask: bool = false, typing: bool = false, compressed: bool = false, exited: bool = false, final: bool = false, stream: bool = false, moved: bool = false };

pub fn Fast(comptime role: wire.Role) type {
    const owner = role == .owner;
    return struct {
        const Self = @This();
        const Peer = wire.Wire(role);

        key: [key_length]u8,
        random: u64 = 0, // jitter only
        live: bool = false, // the data path. Before, only probes.
        joined: bool = false, // client: the owner has changed over too
        // Client: a login makes the owner forget us, also one that we gave up.
        seek_until: i64 = 0,
        since: u64 = 0, // owner: a client must have heard this datagram or a later one
        told: bool = false,
        reached: bool = false, // the other side has heard us
        at: u64 = 0, // the first byte of the journal not yet in a datagram
        repeat: ?struct { from: u64, at: i64 } = null, // owner: the end of output, once more
        flowed_at: ?i64 = null, // owner: ssh brought something, or got its first
        question: ?struct { number: u64, at: i64 } = null, // did it bring more?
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
        // Only large ones count. The clocked small ones would fill the window on a
        // long line and leave no room for output.
        big: std.StaticBitSet(most) = .empty, // of the last ones sent
        flight: u64 = 0,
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
        asked_at: ?i64 = null, // client: the first question without an answer since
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

        // From here on the journal moves by datagram, and much output by ssh.
        pub fn start(self: *Self, w: *Peer, now: i64) void {
            self.live = true;
            self.joined = false;
            self.told = false;
            self.seen_at = now;
            self.typed = w.next;
            w.join();
            self.at = w.base;
            self.probe = null;
            self.resend_at = null;
        }

        // Null: not from the other side, or nothing in it for us.
        pub fn received(self: *Self, w: *Peer, datagram: []const u8, now: i64) ?struct { newest: bool, result: wire.Result } {
            if (datagram.len < seal + head or datagram.len > max) return null;
            const number = mem.readInt(u64, datagram[0..8], .big);
            const text = datagram[8 .. datagram.len - Aead.tag_length];
            // What the sink has not taken yet lies in `plain`. Beside it only the
            // state of a datagram counts, its data comes again.
            var beside: [head + large]u8 = undefined;
            const plain = (if (w.ready.len == 0) &self.plain else &beside)[0..text.len];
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
                self.asked_at = null;
                self.reached = self.reached or seen != 0;
            }
            // A client that has not heard us since we dropped it may have closed
            // its socket: stay with ssh. A goodbye counts either way.
            if (owner and flags.live and !self.live and newest and (seen >= self.since or flags.final)) self.start(w, now);
            if (!self.live) {
                // Also a datagram we do not follow: its sender must learn that.
                if (newest and (flags.ask or flags.live)) self.answer_at = now;
                return .{ .newest = newest, .result = .ok };
            }
            w.heard = true;
            if (ack > w.transmitted_end) return .{ .newest = newest, .result = .invalid };
            const news = ack > w.base;
            if (news) {
                w.base = ack;
                self.at = @max(self.at, ack);
                // Also for what still waits: the receipt that would let it go may be lost.
                self.resend_at = if (w.next > w.base) now + self.timeout else null;
            }
            if (seen > self.arrived) {
                while (self.arrived < seen) {
                    self.arrived += 1;
                    if (!self.big.isSet(@intCast(self.arrived % most))) continue;
                    self.flight -|= 1;
                    self.grown += 1;
                }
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
                    if (news) {
                        self.flowed_at = now;
                        self.question = null;
                    } else if (flags.moved) {
                        // A part of a record, on a slow line.
                        self.flowed_at = @max(self.flowed_at orelse now, now - (stalled - again));
                        self.question = null;
                    } else if (self.question) |q| if (seen >= q.number) {
                        w.stuck = true;
                    };
                    if (flags.moved) w.stuck = false;
                    // Clients before 0.0.7 never say so.
                    if (w.beside and !flags.stream) w.leave();
                    if (flags.ask) self.answer_at = self.answer_at orelse now + settle;
                    self.typing_until = if (flags.typing) now + 3 * tick else 0;
                    self.their_size = .decode(plain[37..45]);
                    if (flags.final) self.ending = true;
                    if (self.exit_told) |told| if (seen >= told) {
                        self.exit_known = true;
                    };
                } else {
                    self.joined = flags.live;
                    if (flags.ask) self.ack_at = now;
                    if (flags.typing) self.answer_at = now;
                    if (flags.exited) {
                        w.status = plain[1];
                        w.finished = true;
                    }
                }
            }
            if (len != 0) {
                // Delivered and an old number: a replay, which buys no answer. With a
                // new number the other side still waits for our receipt.
                if (newest or offset + len > w.delivered) {
                    self.unreported += 1;
                    self.ack_at = self.ack_at orelse now + 15;
                }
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
            self.at = w.base;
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
            // Until ssh has brought all it was given, datagrams bring no output.
            const streaming = owner and w.streaming();
            if (streaming) {
                self.at = w.base;
                self.probe = null;
                self.resend_at = null;
                self.flowed_at = self.flowed_at orelse now;
            } else {
                self.flowed_at = null;
                self.question = null;
            }
            if (self.resend_at) |at| if (now >= at) {
                self.lost(w);
                self.window = 4;
                self.arrived = self.sent; // whatever was on its way is gone
                self.flight = 0;
                self.probe = null;
                // A few bytes burden no line. Only much output has to wait longer.
                if (w.next - w.base > small) self.timeout = @min(2000, self.timeout * 2);
                self.resend_at = null;
            };
            if (!owner and w.next != self.typed) {
                if (now >= self.typing_until) self.tick_at = now;
                self.typed = w.next;
                self.random = self.random *% 6364136223846793005 +% 1442695040888963407;
                self.typing_until = now + 1000 + @as(i64, @intCast(self.random >> 53));
            }
            const typing = now < self.typing_until;
            const waiting = if (streaming) 0 else w.next - self.at;
            // More than a small piece is output or a paste, and no secret rhythm.
            const bulk = w.next - w.base > small and waiting != 0 and self.flight < self.window;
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

            // Nothing follows the end of output that could show it was lost.
            if (self.repeat) |last| if (now >= last.at) {
                const at = self.at;
                self.at = @max(w.base, last.from);
                const data: ?[]const u8 = if (self.at < at and !streaming) self.build(w, now, .{}, at - self.at > small) else null;
                self.at = @max(at, self.at);
                self.repeat = null;
                if (data != null) return data;
            };

            var due: ?i64 = if (bulk) now + 1 else null;
            const first = struct {
                fn first(a: ?i64, b: i64) i64 {
                    return @min(a orelse b, b);
                }
            }.first;
            const final = if (owner) false else w.finished or w.closing;
            const news = waiting != 0 and w.next - w.base <= small;
            var asking = false;
            if (owner) {
                if (self.answer_at) |at| due = at;
                if (streaming) {
                    const at = if (self.question) |q| q.at + again else self.flowed_at.? + stalled;
                    asking = now >= at;
                    due = first(due, at);
                }
                if (news) due = first(due, if (typing) self.typing_until else now);
                // Nothing else would repeat a lost exit notice.
                if (w.status != null and w.base == w.next and !self.exit_known)
                    due = first(due, if (self.exit_told == null) now else self.spoke_at + @min(self.timeout, 250));
            } else {
                if (typing or news) due = self.tick_at;
                if (self.answer_at) |at| due = first(due, at);
                if (!std.meta.eql(self.our_size, w.size)) due = first(due, now);
                // Without an answer ask again soon, but not all night.
                due = first(due, self.spoke_at + if (self.asked_at) |at|
                    @max(self.timeout, if (now - at < 60_000) @as(i64, 250) else 1000)
                else if (now < self.seek_until)
                    @as(i64, 500)
                else
                    wire.heartbeat_ms);
                // The owner stays with ssh, which we no longer read, until it hears this.
                if (!self.joined) due = first(due, if (self.told) self.spoke_at + 50 else now);
                if (final) due = if (self.finals == 0) now else self.spoke_at + tick;
            }
            // What ssh brought needs a receipt, too.
            if (w.delivered != w.reported) self.ack_at = self.ack_at orelse now + 15;
            const many = self.unreported > 2 or w.delivered - w.reported >= 32768;
            // A receipt waits until the sink has taken the content. While someone
            // types, it rides on the clocked datagrams.
            if (self.ack_at) |at| if (w.ready.len == 0 and (!typing or many)) {
                due = first(due, if (many) now else at);
            };
            if (due != null and now >= due.?) {
                if (final) self.finals +|= 1;
                if (!owner and self.finals >= 5) w.final_sent = true;
                // Receipts for bulk come between the ticks and must not delay them.
                if (!owner and typing and now >= self.tick_at) self.tick_at = @max(self.tick_at + tick, now + 1);
                self.told = true;
                if (asking) self.question = .{ .number = if (self.question) |q| q.number else self.sent + 1, .at = now };
                // While ssh brings output, only answers show that datagrams get through.
                const ask = if (owner) asking else typing or !self.joined or now - self.seen_at >= 1000 or (self.unreported == 0 and w.delivered == w.reported);
                return self.build(w, now, .{ .ask = ask, .typing = typing and !owner, .final = final }, false);
            }
            if (self.resend_at) |at| due = first(due, at);
            if (self.repeat) |last| due = first(due, last.at);
            if (due) |at| wait.* = @intCast(std.math.clamp(at - now, 0, wait.*));
            return null;
        }

        // A first word to a new address: opens the way through a firewall.
        pub fn hello(self: *Self, w: *Peer, now: i64) []const u8 {
            return self.build(w, now, .{ .ask = !owner }, false);
        }

        // Is anybody there? From the owner `typing` means that also a client whose
        // terminal takes nothing has to answer.
        pub fn inquire(self: *Self, w: *Peer, now: i64) []const u8 {
            return self.build(w, now, .{ .ask = true, .typing = true }, false);
        }

        fn build(self: *Self, w: *Peer, now: i64, given: Flags, big: bool) []const u8 {
            var flags = given;
            flags.live = self.live;
            const plain = &self.plain_out;
            const room: usize = if (big) large else small;
            @memset(plain[0 .. head + room], 0);
            var len: usize = 0;
            var from = self.at;
            if (!owner) {
                flags.stream = w.beside;
                flags.moved = w.moved;
                w.moved = false;
            }
            if (self.live and !(owner and w.streaming())) {
                // Repeat what is not confirmed yet as long as it is short: a lost
                // key comes back with the next datagram, not after a timeout.
                if (w.next - w.base <= room) from = w.base;
                const journal = w.buffers.log.len;
                const pos: usize = @intCast(from % journal);
                const there: usize = @intCast(@min(w.next - from, journal - pos));
                var taken: usize = @intCast(@min(w.next - from, room));
                // A half sent record of ssh may still lie where we compress.
                if (owner and big and w.pending.len == 0) {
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
                // Not for echoes: the clock already repeats those.
                if (owner and end == w.next and end > self.at and (big or now >= self.typing_until))
                    self.repeat = .{ .from = self.at, .at = now + tick };
                self.at = @max(self.at, end);
                w.transmitted_end = @max(w.transmitted_end, self.at);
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
            // The client's receipt for a later datagram must not stand for one
            // that carried the exit status.
            if (owner and !flags.exited) self.exit_told = null;
            if (w.ready.len == 0) {
                self.done = self.seen;
                self.done_at = self.seen_at;
            }
            self.sent += 1;
            self.big.setValue(@intCast(self.sent % most), big);
            self.flight += @intFromBool(big);
            plain[0] = @bitCast(flags);
            mem.writeInt(u16, plain[2..4], @intCast(len), .big);
            mem.writeInt(u16, plain[4..6], @intCast(std.math.clamp(now - self.done_at, 0, 65535)), .big);
            mem.writeInt(u64, plain[6..14], self.done, .big);
            mem.writeInt(u64, plain[14..22], w.delivered, .big);
            mem.writeInt(u64, plain[22..30], from, .big);
            w.size.encode(plain[37..45]);
            self.our_size = w.size;
            if (self.live) w.reported = w.delivered; // before, only ssh can tell
            self.spoke_at = now;
            if (!owner and flags.ask) self.asked_at = self.asked_at orelse now;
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
pub const Net = struct {
    // Each direction of an ssh connection. A frozen one still takes bytes.
    const Pipe = struct {
        const room = 200_000;
        data: [room]u8 = undefined,
        at: [room]i64 = undefined,
        in: usize = 0,
        out: usize = 0,
    };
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
    ssh: ?*[2]Pipe = null, // read by a, read by b
    speed: usize = 100_000, // bytes per millisecond
    budget: usize = 0,
    holds: usize = Pipe.room, // bytes that fit into ssh
    frozen: bool = false,
    brought: usize = 0, // by ssh, beside datagrams
    log: std.ArrayList(struct { from: u8, at: i64, len: usize }) = .empty,
    got: [2]std.ArrayList(u8) = .{ .empty, .empty },
    skip: ?*skipping.Skip = null,
    toy: skipping.Toy = undefined,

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
        inline for (.{ &b.base, &b.next, &b.read, &b.transmitted_end, &a.delivered }) |x| x.* = shown;
        n.fa.start(a, n.now);
        return n;
    }
    // Both ends begin inside ssh, with half records wherever the change comes.
    fn initSsh(seed: u64) !*Net {
        const n = try init(seed);
        n.ssh = try gpa.create([2]Pipe);
        n.ssh.?.* = @splat(.{});
        n.fa.live = false;
        n.a.reconnect();
        n.b.reconnect();
        return n;
    }
    fn deinit(n: *Net) void {
        if (n.ssh) |p| gpa.destroy(p);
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
        n.budget = n.speed;
        for (0..64) |_| try n.turn();
        n.worst = @max(n.worst, n.burst);
        n.burst = 0;
        n.now += 1;
    }
    fn stream(n: *Net, w: anytype, live: bool, from: *Pipe, to: *Pipe) !void {
        if (live and !w.beside) return; // as the loops do
        const r = n.random.random();
        var wait: i32 = 500;
        const data = w.pollTransmit(n.now, &wait);
        const len = @min(data.len, n.holds - (to.in - to.out), r.uintAtMost(usize, 20_000));
        for (data[0..len]) |c| {
            to.data[to.in % Pipe.room] = c;
            to.at[to.in % Pipe.room] = n.now + n.delay;
            to.in += 1;
        }
        if (len != 0) w.transmitted(len);
        if (n.frozen) return;
        const buf = w.receiveBuf();
        var got: usize = 0;
        while (got < buf.len and from.out < from.in and from.at[from.out % Pipe.room] <= n.now and n.budget != 0) : (got += 1) {
            n.budget -= 1;
            buf[got] = from.data[from.out % Pipe.room];
            from.out += 1;
        }
        if (got == 0) return;
        if (live) n.brought += got;
        var size: wire.Window = undefined;
        try std.testing.expect(w.received(got, &size) != .invalid);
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
        if (n.skip) |s| {
            s.turn(n.b, n.now, &wait);
            try n.toy.turn(s, n.b, n.now);
        }
        while (n.fb.transmit(n.b, n.now, &wait)) |data| {
            spin += 1;
            if (spin > most) return error.Spinning;
            try n.log.append(gpa, .{ .from = 's', .at = n.now, .len = data.len });
            n.put(0, data);
            n.burst += 1;
        }
        if (n.ssh) |p| {
            try n.stream(n.a, n.fa.live, &p[0], &p[1]);
            try n.stream(n.b, n.fb.live, &p[1], &p[0]);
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

test "output is whole whichever way it comes, and whatever happens to ssh" {
    var both: usize = 0;
    for (0..32) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const n = try Net.initSsh(seed);
        defer n.deinit();
        n.loss = @intCast(seed % 4 * 10);
        n.jitter = @intCast(seed % 3 * 15);
        const r = n.random.random();
        n.speed = ([_]usize{ 30, 300, 3000, 100_000 })[r.uintLessThan(usize, 4)];
        // A full terminal takes a part of a record.
        if (r.boolean()) n.holds = 3000;
        const text: [2][]u8 = .{ try Net.gpa.alloc(u8, 200_000), try Net.gpa.alloc(u8, 3_000) };
        defer for (text) |t| Net.gpa.free(t);
        for (text) |t| for (t, 0..) |*c, i| {
            c.* = if (i % 200 < 120) 'a' + @as(u8, @intCast(i % 7)) else r.int(u8);
        };
        const change = n.now + r.uintAtMost(u16, 200);
        // It goes on, freezes, breaks for the client or breaks for both.
        const fate = seed / 4 % 4;
        const end = change + r.uintAtMost(u16, 1500);
        var fed: [2]usize = .{ 0, 0 };
        var pause: i64 = 0;
        while (n.got[0].items.len < text[0].len or n.got[1].items.len < text[1].len) {
            if (n.now > 200_000) return error.Stalled;
            if (n.now >= change and !n.fa.live and n.a.synced and n.b.synced) n.fa.start(n.a, n.now);
            if (n.now >= end and fate != 0 and n.fa.live) {
                n.frozen = true;
                if (fate > 1) n.a.leave();
                if (fate > 2 and n.fb.live) n.b.leave();
            }
            // Bulk and trickles in turn, so that the path changes often.
            if (n.now >= pause and fed[0] < text[0].len) {
                const most_now: usize = if (r.boolean()) 100 else 30_000;
                fed[0] += Net.feed(n.b, text[0][fed[0]..][0..@min(text[0].len - fed[0], r.uintAtMost(usize, most_now))]);
                pause = n.now + r.uintAtMost(u8, if (fed[0] % 3 == 0) 150 else 5);
            }
            if (r.uintLessThan(u8, 40) == 0) fed[1] += Net.feed(n.a, text[1][fed[1]..][0..@min(text[1].len - fed[1], r.uintAtMost(usize, 90))]);
            try n.step();
        }
        try std.testing.expectEqualSlices(u8, text[0], n.got[0].items);
        try std.testing.expectEqualSlices(u8, text[1], n.got[1].items);
        if (n.brought > 20_000 and n.brought < 180_000) both += 1;
        n.b.status = 7;
        n.loss = 0;
        while (n.a.completion() == null) : (try n.step()) if (n.now > 300_000) return error.Stalled;
        try std.testing.expectEqual(7, n.a.completion());
    }
    try std.testing.expect(both > 10);
}

// A program that outruns the line, with a companion. Whatever the network, ssh
// and the companion do, the user sees every byte that was not skipped, once.
fn outrun(seed: u64, fate: enum { none, death, storm }, times: []i64) !void {
    errdefer std.debug.print("seed {d}, {t}\n", .{ seed, fate });
    const n = try Net.initSsh(seed);
    defer n.deinit();
    inline for (.{ &n.b.base, &n.b.next, &n.b.read, &n.b.transmitted_end, &n.a.delivered }) |x| x.* = 0;
    n.a.reconnect();
    n.b.reconnect();
    var skip: skipping.Skip = .{ .buffer = try Net.gpa.create([1 << 20]u8) };
    defer Net.gpa.destroy(skip.buffer);
    const r = n.random.random();
    skip.resize(n.b, n.a.size);
    n.toy = .{ .random = r, .willing = fate == .none };
    n.skip = &skip;
    n.speed = 125;
    n.holds = 100_000;
    if (fate == .storm) {
        n.loss = @intCast(seed % 4 * 10);
        n.jitter = @intCast(seed % 3 * 15);
        n.speed = ([_]usize{ 60, 125, 600, 3000 })[r.uintLessThan(usize, 4)];
    }
    const death = if (fate == .death) 700 + r.uintLessThan(u32, 1500) else 1 << 30;
    const cut = if (fate == .storm) 700 + r.uintLessThan(u32, 1500) else 1 << 30;
    var user: skipping.Reader = .{};
    const made_at = try Net.gpa.alloc(u64, 6000);
    defer Net.gpa.free(made_at);
    var made: u64 = 0;
    const begin = n.now;
    var next: usize = 0;
    while (true) {
        const now: usize = @intCast(n.now - begin);
        if (now == 5) try std.testing.expect(skip.start(n.b, n.now));
        if (now == 300) n.fa.start(n.a, n.now);
        if (now == death) if (seed % 2 == 0) {
            n.toy.dead = true;
        } else {
            n.toy.silent = true;
        };
        if (now == cut) switch (seed % 3) {
            0 => n.frozen = true,
            1 => n.a.leave(),
            else => if (n.b.beside) n.b.leave(),
        };
        if (now < made_at.len) {
            var left: usize = 1000;
            while (left != 0) {
                const buf = n.b.sourceBuf();
                const size = @min(buf.len, left);
                if (size == 0) break;
                for (buf[0..size], made..) |*byte, i| byte.* = skipping.Toy.byte(i);
                n.b.sourced(size);
                made += size;
                left -= size;
            }
            made_at[now] = made;
        } else {
            n.loss = 0;
            if (n.b.base == n.b.read) break;
        }
        try n.step();
        try user.read(n.got[0].items);
        n.got[0].clearRetainingCapacity();
        // When was that made which the user sees now?
        while (next < @min(now, made_at.len) and made_at[next] <= user.at) next += 1;
        if (now >= 1000 and now < 1000 + times.len) times[now - 1000] = @intCast(now - next);
        if (now > 400_000) return error.Stalled;
    }
    try std.testing.expectEqual(made, user.at);
    if (fate == .none) try std.testing.expect(user.skipped > made / 2);
    std.mem.sort(i64, times, {}, std.sort.asc(i64));
}

test "a program that outruns the line: outdated output is skipped, nothing else is lost" {
    var times: [4000]i64 = undefined;
    for (0..4) |seed| {
        try outrun(seed, .none, &times);
        // The way there takes 20 ms. Without skipping it is seconds.
        try std.testing.expect(times[2000] < 100 and times[3960] < 200);
    }
    for (0..12) |seed| try outrun(seed, .death, &times);
    for (0..24) |seed| try outrun(seed, .storm, &times);
}

test "output that cannot be skipped does not wait for the line" {
    const n = try Net.init(1);
    defer n.deinit();
    const w = n.b;
    w.synced = true;
    w.holds = true;
    const from = w.next;
    const text: [20_000]u8 = @splat('x');
    var fed: usize = 0; // the ring wraps
    while (fed < text.len) fed += Net.feed(w, text[fed..]);
    const buffer = try Net.gpa.create([1 << 20]u8);
    defer Net.gpa.destroy(buffer);
    var s: skipping.Skip = .{ .buffer = buffer, .on = true, .ready = true, .behind = true, .window = 4096, .told = from, .until = from + 15_000 };
    var wait: i32 = 500;
    s.turn(w, n.now, &wait);
    try std.testing.expectEqual(from + 15_000, w.next); // the rest may be skipped
    try std.testing.expectEqual(.patch, s.wish);
}

test "much output stays with ssh, also on a slow line, until ssh freezes" {
    for ([_]usize{ 100_000, 1000, 12 }, [_]usize{ 3_000_000, 3_000_000, 60_000 }) |speed, much| {
        const n = try Net.initSsh(9);
        defer n.deinit();
        n.speed = speed;
        var output: [16384]u8 = undefined;
        n.random.random().bytes(&output);
        for (0..200) |_| try n.step();
        n.fa.start(n.a, n.now);
        for (0..200) |_| try n.step();
        while (n.brought < much) : (try n.step()) {
            if (n.now > 40_000) return error.Stalled;
            while (Net.feed(n.b, &output) != 0) {}
            try std.testing.expect(n.a.beside and n.b.beside);
            // Without answers the client would give up datagrams.
            try std.testing.expect(n.now - n.fa.seen_at < 1200);
        }
        // Nothing but receipts, a few hundred for the fast line.
        for (n.log.items) |p| try std.testing.expect(p.len < 200);
        n.frozen = true;
        const begin = n.now;
        const had = n.got[0].items.len;
        while (n.got[0].items.len < had + 100_000) : (try n.step()) if (n.now - begin > 1200) return error.Frozen;
        try std.testing.expect(n.b.stuck);
    }
}

test "a command's output is confirmed at once, by ssh, without it and by clients that leave it" {
    for (0..6) |case| {
        const way = case % 3;
        errdefer std.debug.print("case {d}\n", .{case});
        const n = try if (way == 0) Net.init(2) else Net.initSsh(2);
        defer n.deinit();
        for (0..200) |_| try n.step();
        if (way != 0) n.fa.start(n.a, n.now);
        if (way == 2) n.a.leave(); // clients before 0.0.7
        for (0..200) |_| try n.step();
        var output: [16384]u8 = undefined;
        n.random.random().bytes(&output);
        // Receipts must not wait for the typing clock, nor push it ahead.
        if (case < 3) _ = Net.feed(n.a, "k");
        const begin = n.now;
        var left: usize = 1_000_000;
        while (left != 0 or n.b.base != n.b.next) : (try n.step()) {
            if (n.now - begin > 400) return error.Late;
            left -= Net.feed(n.b, output[0..@min(left, output.len)]);
        }
        try std.testing.expectEqual(way == 1, n.brought != 0);
    }
}

test "a burst of losses does not silence output" {
    for ([_]u64{ 4, 17, 29, 30 }) |seed| { // the first three once froze for 5 s
        const n = try Net.init(seed);
        defer n.deinit();
        for (0..100) |_| try n.step();
        var output: [16384]u8 = undefined;
        n.random.random().bytes(&output);
        const begin = n.now;
        var left: usize = 1_000_000;
        var had: usize = 0;
        var last = n.now;
        while (left != 0 or n.b.base != n.b.next) : (try n.step()) {
            n.loss = if (n.now - begin > 60 and n.now - begin < 80) 60 else @intCast(seed % 6);
            left -= Net.feed(n.b, output[0..@min(left, output.len)]);
            if (n.got[0].items.len != had) last = n.now;
            had = n.got[0].items.len;
            if (n.now - last > 2500) return error.Frozen;
        }
    }
}

// Milliseconds until each redraw of 600 bytes has arrived whole, sorted.
fn redraws(seed: u64, delay: i64, loss: u8, pause: usize, typing: bool, times: *[60]i64) !void {
    const n = try Net.init(seed);
    defer n.deinit();
    n.loss = loss;
    n.delay = delay;
    for (0..300) |_| try n.step();
    var due: [60]i64 = undefined;
    var drawn: usize = 0;
    var next = n.now;
    var seen: usize = 0;
    var picture: [600]u8 = undefined;
    while (seen < times.len) {
        if (n.now > 200_000) return error.Stalled;
        if (drawn < times.len and n.now >= next) {
            n.random.random().bytes(&picture);
            if (typing) _ = Net.feed(n.a, "k");
            var fed: usize = 0;
            while (fed < picture.len) fed += Net.feed(n.b, picture[fed..]); // across the end of the ring
            due[drawn] = n.now;
            drawn += 1;
            next += @intCast(pause);
        }
        try n.step();
        while (seen < n.got[0].items.len / picture.len) : (seen += 1) times[seen] = n.now - due[seen];
    }
    std.mem.sort(i64, times, {}, std.sort.asc(i64));
}

test "redraws stay quick on lines that lose packets" {
    var typed: i64 = 0;
    var alone: i64 = 0;
    for (0..8) |seed| {
        var times: [60]i64 = undefined;
        try redraws(seed, 150, 10, 120, true, &times);
        typed += times[54];
        try redraws(seed, 50, 10, 400, false, &times);
        alone += times[56];
    }
    // The way there takes 150 and 50. Nine of ten, and 19 of 20.
    try std.testing.expect(@divTrunc(typed, 8) < 700);
    try std.testing.expect(@divTrunc(alone, 8) < 150);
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
    for ([_]i64{ 0, 1, 7, 33, 180, 33 }, 0..) |slow, round| {
        var traffic: [2]std.ArrayList(u8) = .{ .empty, .empty };
        defer for (&traffic) |*t| t.deinit(Net.gpa);
        for ([_][]const i64{ &.{ 0, 90, 130, 400, 410, 900 }, &.{ 0, 300, 520, 640, 811, 877 } }, &traffic) |keys, *seen| {
            const n = try if (round == 5) Net.initSsh(1) else Net.init(1);
            defer n.deinit();
            for (0..200) |_| try n.step();
            if (!n.fa.live) n.fa.start(n.a, n.now);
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
            try std.testing.expectEqual(0, n.brought);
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
    var times: [200]i64 = undefined;
    for (&times, 0..) |*time, seed| {
        const n = try Net.init(seed);
        defer n.deinit();
        n.loss = if (seed == 0) 0 else 30;
        for (0..500) |_| try n.step();
        _ = Net.feed(n.b, "done");
        n.b.status = 3;
        const begin = n.now;
        while (n.a.completion() == null) : (try n.step()) if (n.now - begin > 20_000) return error.Stalled;
        try std.testing.expectEqualStrings("done", n.got[0].items);
        time.* = n.now - begin;
        if (seed == 0) try std.testing.expect(time.* <= 200);
    }
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    try std.testing.expect(times[100] < 300);
    try std.testing.expect(times[190] < 1500);
}

test "output after typing goes on at once, also far away" {
    for (0..20) |seed| {
        const n = try Net.init(seed);
        defer n.deinit();
        n.delay = 300; // 30 answers are on their way whenever typing stops
        for (0..3000) |_| try n.step();
        for (0..30) |k| {
            _ = Net.feed(n.a, "k");
            _ = Net.feed(n.b, if (k % 7 == 0) &@as([3000]u8, @splat('s')) else "k");
            for (0..200) |_| try n.step();
        }
        for (0..3500) |_| try n.step();
        const want = n.got[0].items.len + 200;
        _ = Net.feed(n.b, &@as([200]u8, @splat('o')));
        const begin = n.now;
        while (n.got[0].items.len < want) : (try n.step()) if (n.now - begin > 1000) return error.Frozen;
    }
}

test "a dropped owner follows only a client that has heard it since" {
    const n = try Net.init(8);
    defer n.deinit();
    for (0..6000) |_| try n.step();
    _ = Net.feed(n.b, "news");
    while (n.got[0].items.len == 0) try n.step();
    n.fb.live = false; // as owner.drop does
    n.fb.since = n.fb.sent + 1;
    // The receipt on its way is from before, and asks nothing.
    for (0..40) |_| try n.step();
    try std.testing.expect(!n.fb.live);
    const begin = n.now;
    while (!n.fb.live) : (try n.step()) if (n.now - begin > 200) return error.Deaf;
}

test "an exit status that did not arrive does not count as known" {
    const n = try Net.init(11);
    defer n.deinit();
    for (0..300) |_| try n.step();
    n.b.status = 7;
    var wait: i32 = 0;
    _ = n.fb.transmit(n.b, n.now, &wait).?; // lost
    n.fb.live = false; // as owner.drop does
    n.fb.since = n.fb.sent + 1;
    // What the owner answers now has higher numbers and says nothing of an exit.
    for (0..12000) |_| {
        try n.step();
        if (n.fb.exit_known) try std.testing.expect(n.a.finished);
    }
    try std.testing.expect(n.fb.exit_known);
}

test "a client that is logging in again soon learns that it was dropped" {
    const n = try Net.init(10);
    defer n.deinit();
    for (0..6000) |_| try n.step();
    n.fa.seek_until = n.now + 1000;
    n.fb.live = false; // as owner.drop does, when the new ssh arrives
    n.fb.since = n.fb.sent + 1;
    const begin = n.now;
    // That ssh may stall now: datagrams have to find back without it.
    while (!n.fb.live) : (try n.step()) if (n.now - begin > 700) return error.Unheard;
}

test "a client whose terminal takes nothing answers, and loses nothing" {
    const n = try Net.init(9);
    defer n.deinit();
    for (0..300) |_| try n.step();
    _ = Net.feed(n.b, "first");
    var wait: i32 = 0;
    const first = n.fb.transmit(n.b, n.now, &wait).?;
    _ = n.fa.received(n.a, first, n.now);
    try std.testing.expectEqualStrings("first", n.a.sinkBuf());
    _ = n.fa.transmit(n.a, n.now + 1, &wait);
    // Nobody takes it. More arrives, and the owner asks whether we are there.
    _ = Net.feed(n.b, "second");
    _ = n.fa.received(n.a, n.fb.inquire(n.b, n.now + 2), n.now + 2);
    try std.testing.expectEqualStrings("first", n.a.sinkBuf());
    try std.testing.expect(n.fa.transmit(n.a, n.now + 2, &wait) != null);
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
    // A replay must not move the session to the attacker's address, nor buy an
    // answer.
    while (n.fb.transmit(n.b, n.now, &wait) != null) {}
    const answers = n.fb.sent;
    try std.testing.expect(!n.fb.received(n.b, packet, n.now).?.newest);
    try std.testing.expectEqualStrings("", n.b.sinkBuf());
    for (0..5) |_| try std.testing.expect(n.fb.received(n.b, packet, n.now) != null);
    try std.testing.expectEqual(null, n.fb.transmit(n.b, n.now + 16, &wait));
    try std.testing.expectEqual(answers, n.fb.sent);
}
