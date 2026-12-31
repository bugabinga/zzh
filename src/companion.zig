//! Runs beside the owner and tells it how to skip outdated output. It touches
//! nothing but its two pipes. If it dies, the owner sends exact bytes.
//!
//! Frames: kind, length (u32), payload. All integers are big-endian.
//!   in   w  columns, rows (u16 each): first, and after every resize
//!        o  PTY output
//!        s  exact bytes that the user's terminal has been given
//!        c  flags (bit 0: an incomplete frame will do), then up to 64 KiB of
//!           the output that follows the served bytes: catch up
//!        x  row (u16): somebody wrote there and moved the cursor
//!        f  repair such rows and nothing else
//!        r  paint everything for a new, empty terminal
//!   out  a  position (u64), again (u64), reason (u8, 255: none), bytes
//! Every c, f and r gets one answer, and it is binding: the owner sends its
//! bytes and then exact output from `position`. It reports none of these bytes
//! as served. With a reason there was nothing to skip: ask again at `again`.
const std = @import("std");
const mirror = @import("screen.zig");
const mem = std.mem;
const sys = std.posix.system;

fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}
pub const std_options: std.Options = .{ .logFn = quiet, .enable_segfault_handler = false, .signal_stack_size = null };
pub const std_options_debug_io = std.Io.failing;
pub const panic = std.debug.no_panic;

// Larger windows cost memory that nobody expects a helper to use.
const largest = 1000;
var buffer: [65537]u8 = undefined;

fn read(buf: []u8) !void {
    var n: usize = 0;
    while (n < buf.len) {
        const got = sys.read(0, buf[n..].ptr, buf.len - n);
        switch (std.posix.errno(got)) {
            .SUCCESS => if (got == 0) return error.End,
            .INTR => continue,
            else => return error.End,
        }
        n += @intCast(got);
    }
}
fn write(buf: []const u8) !void {
    var n: usize = 0;
    while (n < buf.len) {
        const put = sys.write(1, buf[n..].ptr, buf.len - n);
        switch (std.posix.errno(put)) {
            .SUCCESS => n += @intCast(put),
            .INTR => {},
            else => return error.End,
        }
    }
}
fn reply(answer: mirror.Answer, bytes: []const u8) !void {
    var head: [22]u8 = undefined;
    head[0] = 'a';
    mem.writeInt(u32, head[1..5], @intCast(17 + bytes.len), .big);
    mem.writeInt(u64, head[5..13], answer.position, .big);
    mem.writeInt(u64, head[13..21], answer.again, .big);
    head[21] = if (answer.refused) |reason| @backingInt(reason) else 255;
    try write(&head);
    try write(bytes);
}

pub fn main() void {
    serve() catch {};
}
fn serve() !void {
    var screen: ?*mirror.Mirror = null;
    while (true) {
        var head: [5]u8 = undefined;
        try read(&head);
        var left: usize = mem.readInt(u32, head[1..5], .big);
        if (head[0] == 'w') {
            if (left != 4) return error.Invalid;
            try read(buffer[0..4]);
            const cols = mem.readInt(u16, buffer[0..2], .big);
            const rows = mem.readInt(u16, buffer[2..4], .big);
            if (cols == 0 or rows == 0 or cols > largest or rows > largest) return error.Invalid;
            if (screen) |s| try s.resize(cols, rows) else screen = try .create(std.heap.page_allocator, cols, rows);
            continue;
        }
        const s = screen orelse return error.Invalid;
        switch (head[0]) {
            'o', 's' => while (left != 0) {
                const piece = buffer[0..@min(left, buffer.len)];
                try read(piece);
                if (head[0] == 'o') s.feed(piece) else s.served(piece);
                left -= piece.len;
            },
            'c' => {
                if (left == 0 or left > buffer.len) return error.Invalid;
                try read(buffer[0..left]);
                try reply(s.catchUp(buffer[1..left], buffer[0] & 1 != 0), s.user.out.items);
            },
            'x' => {
                if (left != 2) return error.Invalid;
                try read(buffer[0..2]);
                s.user.disturb(mem.readInt(u16, buffer[0..2], .big));
            },
            'f' => {
                if (left != 0) return error.Invalid;
                const refused = s.user.repair();
                try reply(.{ .position = s.user.side.at, .refused = refused }, s.user.out.items);
            },
            'r' => {
                if (left != 0) return error.Invalid;
                try reply(try s.restore(), s.user.out.items);
            },
            else => return error.Invalid,
        }
    }
}
