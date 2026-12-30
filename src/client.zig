//! One client state machine. Native adapters own process handles, terminal
//! modes and readiness; neither adapter decides whether a command may run.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const routing = @import("route.zig");
const Arg = routing.Arg;
const bundle = @import("bundle.zig");
const wire = @import("wire.zig");

// The result values match enum result in bridge.h.
const Event = enum(c_int) { ok, lost, invalid, end, eof, failure };
extern fn stock_ssh(c_int, [*]Arg) c_int;
extern fn os_tty() bool;
extern fn os_setup(*[16]u8, *Arg) c_int;
extern fn os_restore_signals() void;
extern fn os_config([*]const Arg, Arg) bool;
extern fn os_connect([*]const ?Arg, bool) bool;
extern fn os_spawn(Arg, [*:0]u8, bool) bool;
extern fn os_hangup() void;
extern fn os_stopped() bool;
extern fn os_millis() i64;
extern fn os_wait(?*u8, c_int) c_int;
extern fn os_write([*]const u8, usize) bool;
extern fn os_output([*]const u8, usize) bool;
extern fn os_exit_status() c_int;
extern fn os_modes(*[9]u8) bool;
extern fn os_nonblock() bool;
extern fn os_raw() bool;
extern fn os_geometry(*wire.Window) void;
extern fn os_pump(bool, c_int) Event;
extern fn os_finish(bool) void;
extern fn os_report(Arg, bool) void;
extern fn getenv(Arg) ?Arg;

const sync_ms = 12000;
var config: routing.Config = .{};
var command: [65536]u8 = undefined;
var route: routing.Route = undefined;
var size: wire.Window = .{ .rows = 24, .cols = 80, .x = 0, .y = 0 };

export fn config_line(line: Arg) bool {
    return config.line(std.mem.span(line));
}

export fn main(argc: c_int, argv: [*]Arg) c_int {
    if (argc < 2 or !os_tty()) return stock_ssh(argc, argv);
    route = routing.parse(argv[1..@intCast(argc)], &command) orelse return stock_ssh(argc, argv);
    if (!windows and (!os_config(argv, route.host) or !config.tty)) return stock_ssh(argc, argv);
    if (windows or config.escapes) wire.endpoint.enableEscapes();
    var id: [16]u8 = undefined;
    var exe: Arg = undefined;
    const err = os_setup(&id, &exe);
    if (err != 0) return err;
    if (session(&id, exe)) |code| return code;
    // Only an explicit refusal before submission permits a stock SSH retry.
    os_restore_signals();
    return stock_ssh(argc, argv);
}

fn field(dest: []u8, key: Arg, fallback: Arg) void {
    const value = getenv(key) orelse fallback;
    const src = std.mem.span(if (value[0] == 0) fallback else value);
    const n = @min(src.len, dest.len - 1);
    @memcpy(dest[0..n], src[0..n]);
}

fn submit() bool {
    var header = wire.Startup.init(size, route.command.len);
    if (!windows and !os_modes(&header.modes)) return false;
    field(&header.term, "TERM", "xterm-256color");
    field(&header.color, "COLORTERM", "");
    const bytes = std.mem.asBytes(&header);
    return os_write(bytes, bytes.len) and os_write(route.command.ptr, route.command.len);
}

const Reply = enum { ready, failed, refused, gone, forced };

fn handshake(resuming: bool) Reply {
    var banner: [4096]u8 = undefined;
    var used: usize = 0;
    var sent = false;
    const deadline = os_millis() + @as(i64, if (resuming) sync_ms else 120000);
    while (!os_stopped()) {
        // Never eat the first binary frame. Preserve split markers and the
        // output of forced commands without ever running them a second time.
        const passthrough = !windows and !resuming and !sent;
        if (used == banner.len) {
            if (passthrough and !os_output(&banner, used - 9)) return .failed;
            @memcpy(banner[0..9], banner[used - 9 .. used]);
            used = 9;
        }
        const left = deadline - os_millis();
        if (left <= 0) return .failed;
        const got = os_wait(&banner[used], @intCast(left));
        if (got == 0 and passthrough and os_output(&banner, used)) return .forced;
        if (got != 1) return .failed;
        used += 1;
        if (used < 10) continue;
        const last = banner[used - 10 .. used];
        if (!resuming and std.mem.eql(u8, last, "ZZH1:skip\n")) return .refused;
        if (std.mem.eql(u8, last, "ZZH1:gone\n")) return .gone;
        if (!sent) if (bundle.requested(last)) |data| {
            if (!os_write(data.ptr, data.len)) return .failed;
            sent = true;
        };
        if (resuming and std.mem.eql(u8, last, "ZZH1:live\n")) return .ready;
        if (!resuming and std.mem.eql(u8, last, "ZZH1:init\n"))
            return if (submit()) .ready else .failed;
    }
    return .failed;
}

const Retry = struct {
    deadline: i64 = 0,
    delay: c_int = 250,

    fn wait(self: *Retry) void {
        _ = os_wait(null, self.delay);
        self.delay = @min(8000, self.delay * 2);
    }
};

fn connected() Event {
    wire.reconnect();
    os_geometry(&size);
    const deadline = os_millis() + sync_ms;
    while (!os_stopped()) {
        const event = os_pump(true, 500);
        if (!wire.endpoint.peerSynced() and os_millis() >= deadline) return .lost;
        if (wire.endpoint.completion() >= 0) return .end;
        if (wire.disconnect_requested()) return .eof;
        if (event != .ok) return event;
    }
    return .eof;
}

fn session(id: *const [16]u8, exe: Arg) ?c_int {
    var buf: [8192]u8 = undefined;
    const prefix = bundle.prepare(&buf) catch return 255;
    os_geometry(&size);
    var retry: Retry = .{};
    var resuming = false;
    var warned = false;
    var attached = false;
    var closing = false;
    var status: c_int = -1;
    while (!os_stopped()) {
        if (retry.deadline != 0 and os_millis() >= retry.deadline) break;
        var tail = std.Io.Writer.fixed(buf[prefix.len..]);
        tail.print("{s} {s}'\x00", .{ if (resuming) "resume" else "start", std.fmt.bytesToHex(id.*, .lower) }) catch break;
        const script = buf[0 .. prefix.len + tail.end - 1 :0];
        var args: [routing.transport_args]?Arg = undefined;
        const count = route.transport(&args, exe, script.ptr, resuming);
        if (windows) {
            var line: [32768]u8 = undefined;
            const cmd = routing.windowsLine(&line, args[0..count]) catch break;
            if (!os_spawn(exe, cmd.ptr, resuming)) break;
        } else if (!os_connect(&args, resuming)) break;
        attached = true;
        const reply = handshake(resuming);
        if (!windows and reply == .forced) return os_exit_status();
        if (reply != .ready or (!windows and !os_nonblock())) {
            os_hangup();
            attached = false;
            if (reply == .refused and !os_stopped()) return null;
            if (reply == .gone or !resuming) break;
            retry.wait();
            continue;
        }
        if (!resuming and !os_raw()) break;
        resuming = true;
        switch (connected()) {
            .end => {
                status = wire.endpoint.completion();
                break;
            },
            .eof, .failure => {
                closing = true;
                break;
            },
            .lost => {
                if (wire.endpoint.peerSynced()) retry = .{};
                os_hangup();
                attached = false;
                if (retry.deadline == 0) {
                    retry.deadline = os_millis() + 1800000;
                    if (!warned) os_report("reconnecting (Ctrl-] cancels during retry)", true);
                    warned = true;
                } else retry.wait();
            },
            .invalid => break,
            .ok => unreachable,
        }
    }
    closing = closing or os_stopped();
    if (closing and attached and wire.endpoint.peerSynced()) {
        wire.endpoint.startClose();
        const until = os_millis() + 1000;
        while (wire.endpoint.completion() < 0 and os_millis() < until)
            if (os_pump(false, if (windows) 20 else 50) != .ok) break;
    }
    os_finish(attached and wire.endpoint.completion() >= 0);
    if (status < 0 and !closing) os_report("session ended or unavailable", false);
    return if (status < 0) 255 else status;
}
