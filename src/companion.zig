//! Runs beside the owner and tells it how to skip outdated output. It touches
//! nothing but its two pipes. If it dies, the owner sends exact bytes.
//!
//! Frames: kind, length (u32), payload. All integers are big-endian.
//!   in   w  columns, rows (u16 each): first, and after every resize
//!        o  PTY output
//!        s  exact bytes that the user's terminal has been given
//!        c  flags (bit 0: an incomplete frame will do), then up to 64 KiB of
//!           the output that follows the served bytes: catch up
//!        r  paint everything for a new, empty terminal
//!   out  a  position (u64), again (u64), reason (u8, 255: none), bytes
//! Every c and r gets one answer, and it is binding: the owner sends its bytes
//! and then exact output from `position`. It reports none of these bytes as
//! served. With a reason there was nothing to skip: ask again at `again`.
const std = @import("std");
const io = @import("io.zig");
const screen = @import("screen.zig");
const mem = std.mem;

fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}
pub const std_options: std.Options = .{ .logFn = quiet, .enable_segfault_handler = false, .signal_stack_size = null };
pub const std_options_debug_io = std.Io.failing;
pub const panic = std.debug.no_panic;

const largest = 1000; // columns or rows: more would cost too much memory
var buffer: [65537]u8 = undefined;
var pair: screen.Pair = undefined;

fn reply(answer: screen.Answer) !void {
    const bytes = pair.shown.out.items;
    var head: [22]u8 = undefined;
    head[0] = 'a';
    mem.writeInt(u32, head[1..5], @intCast(17 + bytes.len), .big);
    mem.writeInt(u64, head[5..13], answer.position, .big);
    mem.writeInt(u64, head[13..21], answer.again, .big);
    head[21] = if (answer.refused) |reason| @backingInt(reason) else 255;
    try io.writeAll(1, &head);
    try io.writeAll(1, bytes);
}

pub fn main() void {
    serve() catch {};
}
fn serve() !void {
    var started = false;
    while (true) {
        try io.readAll(0, buffer[0..5]);
        const kind = buffer[0];
        var left: usize = mem.readInt(u32, buffer[1..5], .big);
        if (!started and kind != 'w') return error.Failed;
        // Only these two may be longer than the buffer.
        if (kind == 'o' or kind == 's') {
            // Painting the shown screen anew is faster than reading this much twice.
            if (kind == 's' and left > 1 << 16) pair.stale = true;
            while (left != 0) {
                const piece = buffer[0..@min(left, buffer.len)];
                try io.readAll(0, piece);
                if (kind == 'o') pair.feed(piece) else pair.served(piece);
                left -= piece.len;
            }
            continue;
        }
        if (left > buffer.len) return error.Failed;
        try io.readAll(0, buffer[0..left]);
        if (kind == 'w' and left == 4) {
            const cols = mem.readInt(u16, buffer[0..2], .big);
            const rows = mem.readInt(u16, buffer[2..4], .big);
            if (@min(cols, rows) == 0 or @max(cols, rows) > largest) return error.Failed;
            try if (started) pair.resize(cols, rows) else pair.start(std.heap.page_allocator, cols, rows);
            started = true;
        } else if (kind == 'c' and left != 0) {
            try reply(pair.catchUp(buffer[1..left], buffer[0] & 1 != 0));
        } else if (kind == 'r' and left == 0) try reply(try pair.restore()) else return error.Failed;
    }
}
