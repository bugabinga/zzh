//! Decides what the user gets: exact output, or a patch that skips to the newest
//! screen. No OS here. PTY output waits behind the journal until it enters it, or
//! a patch from src/companion.zig enters in its place. What is in the journal
//! never changes, so receipts, replay and both paths know nothing of patches.
const std = @import("std");
const mem = std.mem;
const wire = @import("wire.zig");
const Owner = wire.Wire(.owner);

const patience = 100; // ms without a word from the companion while we need it
const outdated = 200; // ms that output may wait before we skip it
const least = 2048; // bytes on their way, on the slowest line
const few = 1024; // bytes that are never worth a patch
const usual = 1 << 16; // the same, before we know the line
const none = 255; // no reason: there is a patch

pub const Skip = struct {
    buffer: *[1 << 20]u8, // for an answer. A larger one ends the companion.
    have: usize = 0,

    on: bool = false, // the companion reads along
    over: bool = false, // it never will again
    ready: bool = false, // and has answered
    // Offsets in the journal: which output it has, and what it knows that the
    // user was given.
    fed: u64 = 0,
    told: u64 = 0,
    place: u64 = 0, // what the companion calls `next`
    sizes: [8]struct { at: u64, size: wire.Window } = undefined,
    changes: usize = 0,
    // The rest of a frame: first a few bytes of its own, then output.
    head: [512]u8 = undefined,
    pending: []const u8 = "",
    left: u64 = 0,
    telling: bool = false,
    wish: Question = .no,
    asked: Question = .no,
    moved_at: i64 = 0, // the companion did something, or nobody waited for it
    restoring: bool = false, // the user has an empty terminal

    behind: bool = false,
    waiting: ?i64 = null, // since when the line has not caught up
    until: u64 = 0, // no patch before this offset
    soon_at: ?i64 = null, // since when the output stops at awkward points
    anyway: bool = false, // an incomplete frame will do
    pause: i64 = 0, // no patch before this time
    spacing: i64 = 0, // what the line needs for one
    // How much may be on its way. More would only wait in socket buffers, where
    // nothing can be skipped.
    window: u64 = usual,
    full: bool = false,
    round_trip: i64 = 100,
    probe: ?struct { end: u64, size: u64, at: i64, alone: bool } = null,

    const Question = enum { no, hello, patch, whole };

    // Everything that the program wrote must still be in the journal.
    pub fn start(self: *Skip, w: *Owner, now: i64) bool {
        if (self.over or w.read > w.buffers.log.len) return false;
        self.on = true;
        w.held = 0;
        self.moved_at = now;
        return true;
    }
    // Exact bytes from now on. A returning user gets those only that come next.
    pub fn stop(self: *Skip, w: *Owner) void {
        self.on = false;
        self.over = true;
        self.ready = false;
        w.holds = false;
        w.held = null;
        w.much = 16384;
        w.ahead = usual;
        if (self.restoring) w.read = w.next else w.next = w.read;
    }
    pub fn resize(self: *Skip, w: *Owner, size: wire.Window) void {
        if (self.over) return;
        if (self.changes == 0 or self.sizes[self.changes - 1].at != w.read) {
            if (self.changes == self.sizes.len) return self.stop(w);
            self.changes += 1;
        }
        self.sizes[self.changes - 1] = .{ .at = w.read, .size = size };
    }
    // Another client has an empty terminal and has seen nothing of the journal.
    pub fn adopt(self: *Skip, w: *Owner) bool {
        const from = w.next;
        if (!self.ready or self.fed < from) return false;
        mem.rotate(u8, &w.buffers.log, @intCast(from % w.buffers.log.len));
        w.* = .{ .buffers = w.buffers, .read = w.read - from, .holds = true };
        self.fed -= from;
        for (self.sizes[0..self.changes]) |*change| change.at -= from;
        self.told -%= from; // the end of a frame may still need them
        w.held = self.told;
        self.until = 0;
        self.waiting = null;
        self.restoring = true;
        if (self.asked == .no) self.wish = .no;
        return true;
    }

    // What the companion should read next. Report what it took.
    pub fn output(self: *Skip, w: *Owner) []const u8 {
        if (!self.on) return "";
        if (self.pending.len == 0 and self.left == 0) self.frame(w);
        if (self.pending.len != 0) return self.pending;
        const at: usize = @intCast((if (self.telling) self.told else self.fed) % w.buffers.log.len);
        return w.buffers.log[at..][0..@intCast(@min(self.left, w.buffers.log.len - at))];
    }
    pub fn took(self: *Skip, n: usize, now: i64) void {
        self.moved_at = now;
        if (self.pending.len != 0) {
            self.pending = self.pending[n..];
            return;
        }
        self.left -= n;
        if (self.telling) self.told +%= n else self.fed += n;
    }
    fn begin(self: *Skip, kind: u8, own: usize, output_too: u64) void {
        self.head[0] = kind;
        mem.writeInt(u32, self.head[1..5], @intCast(own + output_too), .big);
        self.pending = self.head[0 .. 5 + own];
        self.left = output_too;
    }
    fn frame(self: *Skip, w: *Owner) void {
        const change = self.changes != 0 and self.sizes[0].at <= self.fed;
        const to = if (self.changes != 0) self.sizes[0].at else w.read;
        const given = @min(w.next, self.fed);
        if (change) {
            mem.writeInt(u16, self.head[5..7], self.sizes[0].size.cols, .big);
            mem.writeInt(u16, self.head[7..9], self.sizes[0].size.rows, .big);
            self.changes -= 1;
            mem.copyForwards(@TypeOf(self.sizes[0]), self.sizes[0..self.changes], self.sizes[1..][0..self.changes]);
            self.begin('w', 4, 0);
        } else if (!self.ready) {
            // Nothing to catch up with, so any answer means that it works.
            if (self.asked != .no) return;
            self.asked = .hello;
            self.head[5] = 0;
            self.begin('c', 1, 0);
        } else if (self.fed < to) {
            self.telling = false;
            self.begin('o', 0, to - self.fed);
        } else if (self.told < given) {
            self.telling = true;
            self.begin('s', 0, given - self.told);
        } else if (self.wish != .no and self.asked == .no) {
            self.asked = self.wish;
            self.wish = .no;
            if (self.asked == .whole) return self.begin('r', 0, 0);
            // It may need the end of a sequence that the user has in part.
            const next = @min(w.read - w.next, 400);
            self.head[5] = @intFromBool(self.anyway);
            for (0..@intCast(next)) |i| self.head[6 + i] = w.buffers.log[@intCast((w.next + i) % w.buffers.log.len)];
            self.begin('c', 1 + @as(usize, @intCast(next)), 0);
        }
    }

    // Read its answer here, then report how much came.
    pub fn answerBuf(self: *Skip) []u8 {
        return self.buffer[self.have..];
    }
    pub fn answered(self: *Skip, w: *Owner, n: usize, now: i64) void {
        self.moved_at = now;
        self.have += n;
        if (self.have < 22) return;
        const size = 5 + @as(usize, mem.readInt(u32, self.buffer[1..5], .big));
        if (self.asked == .no or size > self.buffer.len or self.have > size) return self.stop(w);
        if (self.have < size) return;
        self.have = 0;
        const question = self.asked;
        self.asked = .no;
        if (question == .hello) {
            self.ready = true;
            w.holds = true;
            self.place = w.next;
            return;
        }
        const position = mem.readInt(u64, self.buffer[5..13], .big);
        const again = mem.readInt(u64, self.buffer[13..21], .big);
        const reason = self.buffer[21];
        // A patch for someone who has left helps nobody.
        const patch: []const u8 = if (self.restoring and question == .patch) "" else self.buffer[22..size];
        const count = position -% self.place;
        if (count > self.fed - w.next or (question == .whole and reason != none) or !w.replace(count, patch)) return self.stop(w);
        self.fed = self.fed + patch.len - count;
        for (self.sizes[0..self.changes]) |*change| change.at = change.at + patch.len - count;
        self.told = w.next;
        self.place = position;
        self.until = w.next + (again -| position);
        if (question == .whole) self.restoring = false;
        if (patch.len != 0) {
            self.watch(w, patch.len, now);
            self.pause = now + self.spacing;
        }
        if (reason != 0) {
            self.soon_at = null;
            // Without any progress, let some output pass.
            if (count == 0 and patch.len == 0) self.until = @max(self.until, w.next + few);
        } else if (self.anyway) {
            self.soon_at = null;
            self.until = w.next + few;
        } else {
            self.soon_at = self.soon_at orelse now;
            self.pause = @max(self.pause, now + 10);
        }
    }

    // Measure how long bytes take that enter the journal now.
    fn watch(self: *Skip, w: *Owner, size: u64, now: i64) void {
        const flying = w.next - w.base;
        if (self.probe == null) self.probe = .{ .end = w.next, .size = flying, .at = now, .alone = flying == size };
    }

    fn catchUp(self: *Skip, w: *Owner, now: i64, limit: i64, wait: *i32) void {
        // One after the other as the line gets rid of them. But not if receipts are
        // late: then it has become slower.
        if (self.probe) |p| if (now - p.at >= limit) return;
        self.anyway = if (self.soon_at) |at| now - at >= patience or w.sourceBuf().len == 0 else false;
        if (now >= self.pause) self.wish = .patch else wait.* = @intCast(@min(wait.*, self.pause - now));
    }

    // Call before every wait. It moves output into the journal, or asks.
    pub fn turn(self: *Skip, w: *Owner, now: i64, wait: *i32) void {
        if (!self.on) return;
        w.held = self.told;
        // Nobody minds a slow companion before we need it.
        const needed = self.wish != .no or self.asked == .patch or self.asked == .whole or w.read -% self.told >= w.buffers.log.len;
        if (!needed and self.asked == .no) self.moved_at = now;
        const end = self.moved_at + if (needed) @as(i64, patience) else 5000;
        if (now >= end) return self.stop(w);
        wait.* = @intCast(@min(wait.*, end - now));
        if (!self.ready) return;
        const limit = @max(outdated, 2 * self.round_trip);
        if (w.next != w.read) {
            self.waiting = self.waiting orelse now;
            self.behind = self.behind or now - self.waiting.? >= limit;
        } else {
            self.waiting = null;
            self.behind = self.behind and w.base != w.next;
        }
        // The kernel's TCP is better at filling a slow line.
        w.much = if (self.behind) 4096 else 16384;
        w.ahead = if (self.behind and w.next >= self.until) 1 << 18 else usual;
        if (!w.synced) {
            self.probe = null;
            self.window = usual;
            return;
        }
        if (self.probe) |p| if (w.base >= p.end) {
            const time = @max(1, now - p.at);
            // Only a few bytes alone can show that the way became longer.
            if (time < self.round_trip) self.round_trip = time else if (p.alone and p.size <= least)
                self.round_trip += @divTrunc(time - self.round_trip, 4);
            // As much as the line has just taken, for the limit.
            const size = @min(p.size * @as(u64, @intCast(limit)) / @as(u64, @intCast(time)), w.buffers.log.len);
            if (time > limit) self.window = @max(least, @min(size, self.window)) else if (self.full) self.window = @max(size, self.window);
            self.full = false;
            self.spacing = @min(limit, @max(time - self.round_trip, @divTrunc(time, 4)));
            self.probe = null;
        };
        if (self.wish != .no or self.asked != .no) return;
        if (self.restoring) {
            // The size comes first, or all would be painted twice.
            if (w.size.rows != 0) self.wish = .whole;
            return;
        }
        if (self.waiting) |since| if (!self.behind) {
            wait.* = @intCast(@min(wait.*, since + limit - now));
        };
        while (w.next != w.read) {
            const flying = w.next - w.base;
            if (self.behind and w.next >= self.until) {
                // A patch for a few bytes is longer than they are, and would spoil
                // the last line of a flood. Wait whether there are more.
                if (w.read - w.next <= few) {
                    if (flying > few) return;
                } else return self.catchUp(w, now, limit, wait);
            }
            // What cannot be skipped has no reason to wait.
            const room = if (w.next < self.until) usual else self.window -| flying;
            if (room == 0) {
                self.full = true;
                return;
            }
            // The path takes little at a time. The rest could still be skipped.
            var size = @min(w.read - w.next, room, @as(u64, usual) -| (w.next - w.transmitted_end));
            if (self.behind and w.next < self.until) size = @min(size, self.until - w.next);
            if (size == 0) return;
            w.next += size;
            self.place += size;
            self.watch(w, size, now);
        }
    }
};

/// A companion for tests. Its screen shows only how much output it has read, so
/// that a wrong byte or position anywhere is noticed at once.
pub const Toy = struct {
    pub fn byte(position: u64) u8 {
        return @intCast(0x20 + (position *% 0x9e3779b97f4a7c15 >> 40) % 0xc0);
    }
    random: std.Random,
    willing: bool = false, // never refuses
    dead: bool = false,
    silent: bool = false,
    head: [512]u8 = undefined,
    have: usize = 0,
    left: usize = 0,
    newest: u64 = 0,
    shown: u64 = 0,
    pace: usize = 5000, // bytes at once
    slow: u8 = 8, // ms for an answer
    sizes: std.ArrayList(u64) = .empty, // how much was written before each resize
    sized: usize = 0,
    answer: [6000]u8 = undefined,
    rest: []const u8 = "",
    at: i64 = 0,

    // Moves some bytes each way.
    pub fn turn(self: *Toy, skip: *Skip, w: *Owner, now: i64) !void {
        if (!skip.on) return;
        if (self.silent) return;
        if (self.dead) return skip.stop(w);
        const r = self.random;
        // Like the real one it reads no more before it has answered.
        if (self.rest.len == 0) for (0..4) |_| {
            const data = skip.output(w);
            const n = @min(data.len, if (r.boolean()) 1 + r.uintLessThan(usize, 7) else self.pace);
            if (n == 0) break;
            for (data[0..n]) |c| try self.read(c, now);
            skip.took(n, now);
        };
        if (self.rest.len != 0 and now >= self.at) {
            const n = @min(self.rest.len, skip.answerBuf().len, 1 + r.uintLessThan(usize, 900));
            @memcpy(skip.answerBuf()[0..n], self.rest[0..n]);
            self.rest = self.rest[n..];
            skip.answered(w, n, now);
        }
    }
    pub fn read(self: *Toy, c: u8, now: i64) !void {
        if (self.left != 0 and (self.head[0] == 'o' or self.head[0] == 's')) {
            const place = if (self.head[0] == 'o') &self.newest else &self.shown;
            if (c != byte(place.*)) return error.WrongOutput;
            place.* += 1;
            self.left -= 1;
            if (self.shown > self.newest) return error.Unread;
            return;
        }
        self.head[self.have] = c;
        self.have += 1;
        if (self.have < 5) return;
        self.left = mem.readInt(u32, self.head[1..5], .big);
        switch (self.head[0]) {
            'o', 's' => {},
            'w' => if (self.have == 9) {
                if (self.sizes.items.len != 0 and mem.findScalar(u64, self.sizes.items, self.newest) == null) return error.WrongPlace;
                self.sized += 1;
            } else return,
            'c', 'r' => if (self.have == 5 + self.left) try self.reply(now) else return,
            else => return error.WrongFrame,
        }
        self.have = 0;
        if (self.head[0] != 'o' and self.head[0] != 's') self.left = 0;
    }
    fn reply(self: *Toy, now: i64) !void {
        const r = self.random;
        if (self.sized == 0 or self.rest.len != 0) return error.WrongQuestion;
        const hello = self.newest == 0;
        const whole = self.head[0] == 'r';
        if (!whole) for (self.head[6..][0 .. self.left - 1], self.shown..) |c, i| if (c != byte(i)) return error.WrongNext;
        var len: usize = 0;
        var reason: u8 = none;
        var again: u64 = 0;
        if (!whole and !hello and !self.willing and r.uintLessThan(u8, 3) == 0) {
            reason = r.uintLessThan(u8, 4);
            again = self.shown + if (reason == 0) 0 else r.uintAtMost(u64, self.newest - self.shown + 50);
            // It may end a sequence although it refuses.
            const some = @min(self.left - 1, r.uintLessThan(usize, 20));
            for (self.answer[22..][0..some]) |*c| {
                c.* = byte(self.shown);
                self.shown += 1;
            }
            len = some;
        } else if (!hello) {
            self.shown = self.newest - if (whole) 0 else @min(self.newest - self.shown, r.uintLessThan(u64, 10));
            len = 11 + r.uintLessThan(usize, 5900);
            self.answer[22] = if (whole) 2 else 1;
            mem.writeInt(u64, self.answer[23..31], self.shown, .big);
            mem.writeInt(u16, self.answer[31..33], @intCast(len - 11), .big);
            @memset(self.answer[33..][0 .. len - 11], 3);
        }
        self.answer[0] = 'a';
        mem.writeInt(u32, self.answer[1..5], @intCast(17 + len), .big);
        mem.writeInt(u64, self.answer[5..13], self.shown, .big);
        mem.writeInt(u64, self.answer[13..21], again, .big);
        self.answer[21] = reason;
        self.rest = self.answer[0 .. 22 + len];
        self.at = now + r.uintLessThan(u8, self.slow);
    }
};

/// What the user of a Toy sees.
pub const Reader = struct {
    at: u64 = 0,
    head: [11]u8 = undefined,
    have: usize = 0,
    fill: usize = 0,
    skipped: u64 = 0,
    fresh: bool = false, // expects everything to be painted first

    pub fn read(self: *Reader, data: []const u8) !void {
        for (data) |c| {
            if (self.fill != 0) {
                if (c != 3) return error.TornPatch;
                self.fill -= 1;
            } else if (self.have != 0 or c < 3) {
                self.head[self.have] = c;
                self.have += 1;
                if (self.have < 11) continue;
                self.have = 0;
                if (self.fresh != (self.head[0] == 2)) return error.WrongPatch;
                self.fresh = false;
                const to = mem.readInt(u64, self.head[1..9], .big);
                if (to < self.at) return error.Backwards;
                self.skipped += to - self.at;
                self.at = to;
                self.fill = mem.readInt(u16, self.head[9..11], .big);
            } else {
                if (self.fresh or c != Toy.byte(self.at)) return error.WrongByte;
                self.at += 1;
            }
        }
    }
};
