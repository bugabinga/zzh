//! Client adapter: names the C functions in win32.c and lends them the wire.
//! Experimental and untested on native consoles, so it keeps its C.
const std = @import("std");
const client = @import("client.zig");
const routing = @import("route.zig");
const wire = @import("wire.zig");
const Event = @import("io.zig").Event;
const peer = &client.peer;
const Arg = routing.Arg;
pub const std_options: std.Options = .{};
// Windows OpenSSH settings are not inspected: explicit -o is delegated instead.
pub const inspects_config = false;
pub const can_ask = false;

const c = struct {
    extern fn os_tty() bool;
    extern fn os_setup(*[16]u8, *Arg) c_int;
    extern fn os_spawn(Arg, [*:0]u8, bool) bool;
    extern fn os_wait(?*u8, c_int) c_int;
    extern fn os_write([*]const u8, usize) bool;
    extern fn os_geometry(*wire.Window) void;
    extern fn os_pump(bool, c_int) c_int;
    extern fn os_finish(bool) void;
    extern fn os_report(Arg, bool) void;
    extern fn os_raw() bool;
    extern fn os_stopped() bool;
    extern fn os_millis() i64;
    extern fn os_hangup() void;
    extern fn os_errors([*]u8, usize) usize;
    extern fn stock_ssh() c_int;
    extern fn getenv(Arg) ?Arg;
};
pub const tty = c.os_tty;
pub const raw = c.os_raw;
pub const stopped = c.os_stopped;
pub const millis = c.os_millis;
pub const hangup = c.os_hangup;
pub const finish = c.os_finish;
var exe: Arg = undefined;

// The C runtime already split the command line. std leaves a C main alone.
pub fn main(argc: c_int, argv: [*]Arg) callconv(.c) c_int {
    return client.run(argv[0..@intCast(argc)]);
}
comptime {
    @export(&main, .{ .name = "main" });
}

pub fn getenv(key: [*:0]const u8) ?[]const u8 {
    return std.mem.span(c.getenv(key) orelse return null);
}
pub fn report(comptime text: [:0]const u8, quiet: bool) void {
    c.os_report(text, quiet);
}
pub fn stock(_: []Arg) u8 {
    return @truncate(@as(c_uint, @bitCast(c.stock_ssh())));
}
pub fn config(_: []const Arg, host: Arg) ?routing.Config {
    if (std.mem.cutScalar(u8, std.mem.span(host), '@')) |login| if (routing.shellless(login[0])) return null;
    return .{ .tty = true, .escapes = true };
}
pub fn setup(id: *[16]u8) u8 {
    return @intCast(c.os_setup(id, &exe));
}
pub fn connect(route: *const routing.Route, script: Arg, resuming: bool) bool {
    var args: [routing.transport_args]?Arg = undefined;
    const count = route.transport(&args, exe, script, resuming);
    var line: [32768]u8 = undefined;
    const cmd = routing.windowsLine(&line, args[0..count]) catch return false;
    return c.os_spawn(exe, cmd.ptr, resuming);
}
pub fn wait(byte: ?*u8, timeout: i32) ?usize {
    return std.math.cast(usize, c.os_wait(byte, timeout));
}
pub fn write(data: []const u8) bool {
    return c.os_write(data.ptr, data.len);
}
pub fn confirm(_: []const u8) bool {
    return false;
}
pub fn output(_: []const u8) bool {
    return false;
}
pub fn diagnostics(buf: []u8) []const u8 {
    return buf[0..c.os_errors(buf.ptr, buf.len)];
}
pub fn exitStatus() u8 {
    return 255;
}
pub fn modes() ?[9]u8 {
    return @splat(0);
}
pub fn nonblock() bool {
    return true;
}
pub fn geometry() ?wire.Window {
    var size: wire.Window = undefined;
    c.os_geometry(&size);
    return size;
}
pub fn pump(active: bool, timeout: i32) Event {
    return @fromBackingInt(@as(@typeInfo(Event).@"enum".tag_type, @intCast(c.os_pump(active, timeout))));
}

export fn set_size(size: *const wire.Window) void {
    peer.setSize(size.*);
}
export fn source_buf(p: *[*]u8) usize {
    const buf = peer.sourceBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn sourced(n: usize) void {
    peer.sourced(n);
}
export fn sink_buf(p: *[*]const u8) usize {
    const buf = peer.sinkBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn consumed(n: usize) void {
    peer.consumed(n);
}
export fn receive_buf(p: *[*]u8) usize {
    const buf = peer.receiveBuf();
    p.* = buf.ptr;
    return buf.len;
}
export fn received(n: usize, size: *wire.Window) wire.Result {
    return peer.received(n, size);
}
export fn poll_transmit(p: *[*]const u8, now: i64, timeout: *i32) usize {
    const buf = peer.pollTransmit(now, timeout);
    p.* = buf.ptr;
    return buf.len;
}
export fn transmitted(n: usize) void {
    peer.transmitted(n);
}
export fn disconnect_requested() bool {
    return peer.closing;
}
