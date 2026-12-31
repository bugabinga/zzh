//! In small builds Zig fills memory byte by byte, and Ghostty clears a lot of it.
//! Import this from the root of a program. Where there is a libc, its own is used.
const builtin = @import("builtin");
comptime {
    if (!builtin.link_libc) @export(&memset, .{ .name = "memset" });
}
fn memset(dest: [*]u8, byte: u8, len: usize) callconv(.c) [*]u8 {
    const word = @sizeOf(usize);
    var i: usize = 0;
    // Volatile, or this loop would become a call of memset.
    while (i < len and @intFromPtr(dest + i) % word != 0) : (i += 1) @as(*volatile u8, &dest[i]).* = byte;
    const all = @as(usize, byte) * (~@as(usize, 0) / 255);
    while (i + word <= len) : (i += word) @as(*volatile usize, @ptrCast(@alignCast(dest + i))).* = all;
    while (i < len) : (i += 1) @as(*volatile u8, &dest[i]).* = byte;
    return dest;
}
