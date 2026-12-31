//! What the user's terminal shows, and the notice that says why nothing moves.
//! Without a model there is no notice, and everything else works as before.
const std = @import("std");
const client = @import("client.zig");
const Model = @import("screen.zig").Model;
const os = client.os;
const mem = std.mem;

const patience_ms = 2000;
var model: Model = undefined;
var ready = false;
var buffer: [96]u8 = undefined;
var said: []const u8 = ""; // the notice on the screen
/// Since when the server owes us an answer.
pub var since: ?i64 = null;

pub fn start() void {
    if (ready) return;
    model.start(std.heap.page_allocator, client.peer.size.cols, client.peer.size.rows) catch return;
    ready = true;
    client.peer.tap = feed;
}
fn feed(bytes: []const u8) void {
    model.feed(bytes);
}

/// Call before every wait, and before output is written.
pub fn tick(timeout: *i32) void {
    client.measure();
    const size = client.peer.size;
    if (ready and (size.cols != model.terminal.cols or size.rows != model.terminal.rows)) {
        ready = if (model.resize(size.cols, size.rows)) true else |_| false;
        if (!ready) client.peer.tap = null;
        hide(); // the terminal may have wrapped it
    }
    const late = os.millis() - (since orelse return hide());
    timeout.* = @intCast(@min(timeout.*, if (late < patience_ms) patience_ms - late else 1000 - @mod(late, 1000)));
    if (late < patience_ms or client.peer.sinkBuf().len != 0) return hide();
    var next: [buffer.len]u8 = undefined;
    const text = words(&next, @intCast(@divTrunc(late, 1000)), size.cols);
    if (!ready or !model.calm() or mem.eql(u8, text, said)) return;
    client.peer.offline = true;
    model.notice(text);
    // `said` stays what is on the screen.
    if (!os.show(model.out.items, false)) return;
    said = buffer[0..text.len];
    @memcpy(buffer[0..text.len], text);
}
fn words(buf: []u8, seconds: u64, cols: usize) []const u8 {
    const n, const unit = if (seconds < 100) .{ seconds, "s" } else if (seconds < 6000) .{ seconds / 60, "min" } else .{ seconds / 3600, "h" };
    inline for (.{ "zzh: no connection for {d} {s} · typing is kept · Ctrl-] quits", "zzh: no connection for {d} {s} · Ctrl-] quits", "zzh: offline {d} {s}", "" }, 0..) |format, i| {
        const text = std.fmt.bufPrint(buf, format, if (i < 3) .{ n, unit } else .{}) catch unreachable;
        if ((std.unicode.utf8CountCodepoints(text) catch unreachable) <= cols) return text;
    }
    unreachable;
}
pub fn hide() void {
    client.peer.offline = client.lost_at != null;
    if (said.len == 0) return;
    // In a terminal that became narrow it may take several rows.
    const rows = said.len / client.peer.size.cols + 1;
    said = "";
    if (!ready) return;
    model.repair(rows);
    _ = os.show(model.out.items, true);
}

/// After ssh has asked something on this screen.
pub fn redraw() void {
    if (!ready) return;
    model.redraw();
    _ = os.show(model.out.items, true);
}
/// The session is over for us, and its program cannot clean up.
pub fn leave() void {
    hide();
    if (!ready) return;
    model.quit() catch return;
    _ = os.show(model.out.items, true);
}
