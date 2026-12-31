//! A terminal for the gates: it shows what zzh writes, answers its questions
//! and says what is on its screen. This is Ghostty as published.
//!
//! Frames both ways: kind, length (u32), payload.
//!   o  output for the screen; the answer is what the terminal says to it
//!   w  columns, rows (u16 each)
//!   s  the state: everything that a user or a program could notice
//!   t  the text, with the lines that scrolled away
const std = @import("std");
const vt = @import("ghostty-vt");
const mem = std.mem;
pub const std_options: std.Options = .{ .logFn = quiet };
fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

const gpa = std.heap.smp_allocator;
var terminal: vt.Terminal = undefined;
var stream: vt.TerminalStream = undefined;
var answer: std.Io.Writer.Allocating = .init(gpa);

fn say(_: *vt.TerminalStream.Handler, bytes: []const u8) void {
    answer.writer.writeAll(bytes) catch unreachable;
}
fn attributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
    return .{};
}

pub fn main(init: std.process.Init) !void {
    var in_buf: [65536]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buf);
    var out_buf: [65536]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    terminal = try .init(std.Io.failing, gpa, .{ .cols = 112, .rows = 36, .max_scrollback_bytes = 50_000_000 });
    stream = terminal.vtStream();
    stream.handler.effects.write_pty = &say;
    stream.handler.effects.device_attributes = &attributes;
    while (true) {
        const kind = in.interface.takeByte() catch return;
        const payload = try in.interface.readAlloc(gpa, try in.interface.takeInt(u32, .big));
        defer gpa.free(payload);
        answer.clearRetainingCapacity();
        const s = terminal.screens.active;
        switch (kind) {
            'o' => stream.nextSlice(payload),
            'w' => try terminal.resize(gpa, .{ .cols = mem.readInt(u16, payload[0..2], .big), .rows = mem.readInt(u16, payload[2..4], .big) }),
            's' => {
                inline for (.{ "g0", "g1", "g2", "g3" }) |slot| {
                    const set = &@field(s.charset.charsets, slot);
                    if (set.* == .ascii) set.* = .utf8; // the same set
                }
                var f: vt.formatter.TerminalFormatter = .init(&terminal, .{ .emit = .vt, .trim = false });
                f.extra = .all;
                f.extra.palette = false;
                f.content = .{ .selection = .init(s.pages.getTopLeft(.active), s.pages.getBottomRight(.active).?, false) };
                try f.format(&answer.writer);
                try answer.writer.print("\n{t} {t} keys {d}", .{ terminal.screens.active_key, terminal.flags.mouse_event, s.kitty_keyboard.current().int() });
            },
            't' => {
                const text = try s.dumpStringAlloc(gpa, .{ .screen = .{} });
                defer gpa.free(text);
                try answer.writer.writeAll(text);
            },
            else => return error.Unknown,
        }
        try out.interface.writeByte(kind);
        try out.interface.writeInt(u32, @intCast(answer.written().len), .big);
        try out.interface.writeAll(answer.written());
        try out.interface.flush();
    }
}
