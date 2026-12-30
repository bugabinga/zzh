//! One client state machine. Native adapters own process handles, terminal
//! modes and readiness; neither adapter decides whether a command may run.
const std = @import("std");
const routing = @import("route.zig");
const bundle = @import("bundle.zig");
const wire = @import("wire.zig");
const os = if (@import("builtin").os.tag == .windows) @import("win32.zig") else @import("unix.zig");
const Event = @import("io.zig").Event;
pub const main = os.main;
pub const std_options = os.std_options;

const sync_ms = 12000;
const silence_ms = 3000;
// Input position that already cost a reconnect. A remote program that ignores
// its input looks like a dead link; suspect the link only once for it.
var suspected: ?u64 = null;
var buffers: wire.Wire(.client).Buffers = undefined;
pub var peer: wire.Wire(.client) = .{ .buffers = &buffers };
var command: [65536]u8 = undefined;
var route: routing.Route = undefined;

pub fn run(args: []routing.Arg) u8 {
    if (args.len < 2 or !os.tty()) return os.stock(args);
    route = routing.parse(args[1..], &command) orelse return os.stock(args);
    const config = os.config(args, route.host) orelse return os.stock(args);
    if (!config.tty) return os.stock(args);
    peer.escapes = config.escapes;
    peer.setSize(.{ .rows = 24, .cols = 80, .x = 0, .y = 0 });
    var id: [16]u8 = undefined;
    const err = os.setup(&id);
    if (err != 0) return err;
    // Only an explicit refusal before submission permits a stock SSH retry.
    return session(&id) orelse os.stock(args);
}

fn measure() void {
    peer.setSize(os.geometry() orelse peer.size);
}

fn field(dest: []u8, key: [:0]const u8, fallback: []const u8) void {
    const value = os.getenv(key) orelse "";
    const src = if (value.len == 0) fallback else value;
    const n = @min(src.len, dest.len - 1);
    @memcpy(dest[0..n], src[0..n]);
}

fn submit() bool {
    var header = wire.Startup.init(peer.size, route.command.len);
    header.modes = os.modes() orelse return false;
    field(&header.term, "TERM", "xterm-256color");
    field(&header.color, "COLORTERM", "");
    return os.write(std.mem.asBytes(&header)) and os.write(route.command);
}

const Reply = enum { ready, failed, refused, gone, forced };

fn handshake(resuming: bool, helper: *?*const bundle.Image) Reply {
    var banner: [4096]u8 = undefined;
    var used: usize = 0;
    var ours = false; // our script answered, not a forced command
    const deadline = os.millis() + @as(i64, if (resuming) sync_ms else 120000);
    while (!os.stopped()) {
        // Never eat the first binary frame. Preserve split markers and the
        // output of forced commands without ever running them a second time.
        const passthrough = os.inspects_config and !resuming and !ours;
        if (used == banner.len) {
            if (passthrough and !os.output(banner[0 .. used - 9])) return .failed;
            @memcpy(banner[0..9], banner[used - 9 .. used]);
            used = 9;
        }
        const left = deadline - os.millis();
        if (left <= 0) return .failed;
        const got = os.wait(&banner[used], @intCast(left)) orelse return .failed;
        if (got == 0) return if (passthrough and os.output(banner[0..used])) .forced else .failed;
        used += 1;
        if (used < 10) continue;
        const last = banner[used - 10 .. used];
        if (std.mem.eql(u8, last, "ZZH1:skip\n")) return .refused;
        if (std.mem.eql(u8, last, "ZZH1:gone\n")) return .gone;
        if (bundle.announced(last)) |image| {
            helper.* = image;
            ours = true;
        }
        if (!ours) if (bundle.requested(last)) |data| {
            if (!os.write(data)) return .failed;
            ours = true;
        };
        if (resuming and std.mem.eql(u8, last, "ZZH1:live\n")) return .ready;
        if (!resuming and std.mem.eql(u8, last, "ZZH1:init\n"))
            return if (submit()) .ready else .failed;
    }
    return .failed;
}

const Failure = enum { unreachable_host, interrupted, denied };
var printed: [65536]u8 = undefined;

// Why ssh could not resume. Only a known network failure may retry freely.
fn failure() Failure {
    const text = os.diagnostics(&printed);
    // Order matters: a dead jump host also reports the target as closed.
    inline for (.{
        .{ Failure.denied, .{ "Permission denied", "Too many authentication failures", "verification failed", "Not allowed at this time" } },
        .{ Failure.unreachable_host, .{ "connect to host", "resolve hostname", "connect failed", "timed out" } },
    }) |row| inline for (row[1]) |phrase|
        if (std.mem.find(u8, text, phrase) != null) return row[0];
    return .interrupted;
}

const Retry = struct {
    deadline: i64 = 0,
    delay: i32 = 250,
    refused_at: ?i64 = null,

    // Banning tools commonly block an address for 3 to 5 refusals in 10 minutes.
    // Attempts that never reach the server are free; refusals get two at most.
    // A closed connection may be either, say sshd restarting behind a forwarder.
    fn wait(self: *Retry, reason: Failure) void {
        const window = 600_000;
        const now = os.millis();
        const first = if (self.refused_at) |at| now - at > window else true;
        if (reason != .unreachable_host) self.refused_at = now;
        switch (reason) {
            .denied => {
                _ = self.pause(if (first) 60_000 else window);
                return;
            },
            .interrupted => if (!first) {
                _ = self.pause(60_000);
                return;
            },
            .unreachable_host => {},
        }
        // A keypress ends the rest of the wait.
        if (!self.pause(250)) _ = os.wait(null, self.delay - 250);
        self.delay = @min(8000, self.delay * 2);
    }

    // Typing cannot shorten this, only cancelling and the overall deadline.
    // Tells whether anyone typed.
    fn pause(self: *const Retry, ms: i64) bool {
        var typed = false;
        const until = @min(os.millis() + ms, self.deadline);
        while (!os.stopped()) {
            const left = until - os.millis();
            if (left <= 0) break;
            if (os.wait(null, @intCast(left)) != null) typed = true;
        }
        return typed;
    }
};

fn connected() Event {
    peer.reconnect();
    measure();
    var quiet = os.millis();
    const deadline = quiet + sync_ms;
    while (!os.stopped()) {
        const event = os.pump(true, 500);
        const now = os.millis();
        if (!peer.synced and now >= deadline) return .lost;
        // Typing into silence: act before ssh's keepalives notice, up to 12 s.
        // Output the local terminal has not taken blocks receipts behind it.
        if (peer.heard or peer.base == peer.transmitted_end or peer.sinkBuf().len != 0) quiet = now;
        peer.heard = false;
        if (peer.synced and now - quiet >= silence_ms and suspected != peer.base) {
            suspected = peer.base;
            return .lost;
        }
        if (peer.completion() != null) return .end;
        if (peer.closing) return .eof;
        if (event != .ok) return event;
    }
    return .eof;
}

fn session(id: *const [16]u8) ?u8 {
    var buf: [8192]u8 = undefined;
    const name = std.fmt.bytesToHex(id.*, .lower);
    var helper: ?*const bundle.Image = null;
    measure();
    var retry: Retry = .{};
    var resuming = false;
    var warned = false;
    var attached = false;
    var closing = false;
    var status: ?u8 = null;
    while (!os.stopped()) {
        if (retry.deadline != 0 and os.millis() >= retry.deadline) break;
        const script = bundle.script(&buf, &name, resuming, helper) catch break;
        if (!os.connect(&route, script.ptr, resuming)) break;
        attached = true;
        const reply = handshake(resuming, &helper);
        if (reply == .forced) return os.exitStatus();
        if (reply != .ready or !os.nonblock()) {
            os.hangup();
            attached = false;
            if (reply == .refused and !resuming and !os.stopped()) return null;
            helper = null; // whatever failed, let the next attempt check everything
            if (reply == .gone or !resuming) break;
            retry.wait(failure());
            continue;
        }
        if (!resuming and !os.raw()) break;
        resuming = true;
        switch (connected()) {
            .end => {
                status = peer.completion();
                break;
            },
            .eof, .failure => {
                closing = true;
                break;
            },
            .lost => {
                if (peer.synced) {
                    retry.deadline = 0;
                    retry.delay = 250;
                } else helper = null; // it started but never spoke
                os.hangup();
                attached = false;
                if (retry.deadline == 0) {
                    retry.deadline = os.millis() + wire.patience_ms;
                    if (!warned) os.report("reconnecting (Ctrl-] cancels during retry)", true);
                    warned = true;
                } else retry.wait(.unreachable_host);
            },
            .invalid => break,
            .ok, .accept => unreachable,
        }
    }
    closing = closing or os.stopped();
    if (closing and attached and peer.synced) {
        peer.closing = true;
        const until = os.millis() + 1000;
        while (peer.completion() == null and os.millis() < until)
            if (os.pump(false, 20) != .ok) break;
    }
    os.finish(attached and peer.completion() != null);
    if (status == null and !closing) os.report("session ended or unavailable", false);
    return status orelse 255;
}
