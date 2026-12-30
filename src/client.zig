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
const Old = struct { id: [32]u8, minutes: u32 };

// Newest first, one question each. Only abandoned sessions get here.
fn choose(old: []Old) ?*const [32]u8 {
    for (0..old.len) |i| {
        for (old[i + 1 ..]) |*other| if (other.minutes < old[i].minutes) std.mem.swap(Old, &old[i], other);
        const minutes = old[i].minutes;
        var buf: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "zzh: a session you left {d} {s} ago is still running here. Return to it? [Y/n] ", .{
            if (minutes < 60) @max(minutes, 1) else minutes / 60, if (minutes < 60) "min" else "h",
        }) catch return null;
        if (os.confirm(text)) return &old[i].id;
    }
    return null;
}

fn handshake(resuming: bool, offer: bool, helper: *?*const bundle.Image) Reply {
    var banner: [4096]u8 = undefined;
    var used: usize = 0;
    var ours = false; // our script answered, not a forced command
    var deadline = os.millis() + @as(i64, if (resuming) sync_ms else 120000);
    var old: [8]Old = undefined;
    var found: usize = 0;
    var returning = false;
    while (!os.stopped()) {
        // Never eat the first binary frame. Preserve split markers and the
        // output of forced commands without ever running them a second time.
        const passthrough = os.inspects_config and !resuming and !ours;
        if (used == banner.len) {
            const keep = 64; // more than our longest line
            if (passthrough and !os.output(banner[0 .. used - keep])) return .failed;
            @memcpy(banner[0..keep], banner[used - keep .. used]);
            used = keep;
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
        if (offer and ours and found > 0 and !returning and std.mem.eql(u8, last, "ZZH1:pick\n")) {
            const id = choose(old[0..found]);
            deadline = os.millis() + 120000;
            if (id) |name| {
                if (os.modes() == null or !os.write(name)) return .failed;
                returning = true;
            }
            if (!os.write("\n")) return .failed;
        }
        if (offer and ours and last[9] == '\n' and found < old.len) {
            const line = banner[if (std.mem.findScalarLast(u8, banner[0 .. used - 1], '\n')) |i| i + 1 else 0 .. used - 1];
            if (std.mem.cutPrefix(u8, line, "ZZH1:old ")) |text| if (text.len > 33 and std.mem.findNone(u8, text[0..32], "0123456789abcdef") == null) {
                old[found] = .{ .id = text[0..32].*, .minutes = std.fmt.parseInt(u32, text[33..], 10) catch continue };
                found += 1;
            };
        }
        if ((resuming or returning) and std.mem.eql(u8, last, "ZZH1:live\n")) return .ready;
        if (returning and std.mem.eql(u8, last, "ZZH1:init\n") and
            !os.output("zzh: someone else returned to it, or it just ended. This is a new shell.\n")) return .failed;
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
    typed: u64 = 0, // input position when the last attempt began

    // Banning tools commonly block an address for 3 to 5 refusals in 10 minutes.
    // Attempts that never reach the server are free; refusals get two at most.
    // A closed connection may be either, say sshd restarting behind a forwarder.
    fn wait(self: *Retry, reason: Failure) void {
        const window = 600_000;
        const now = os.millis();
        const first = if (self.refused_at) |at| now - at > window else true;
        if (reason != .unreachable_host) self.refused_at = now;
        switch (reason) {
            .denied => return self.pause(if (first) 60_000 else window),
            .interrupted => if (!first) return self.pause(60_000),
            .unreachable_host => {},
        }
        self.pause(250);
        // Typing, even during the attempt, asks for the next one right away.
        // Input that still waits keeps the pauses short.
        const longest: i32 = if (peer.next != peer.base) 2000 else 8000;
        if (peer.next == self.typed) _ = os.wait(null, @min(self.delay, longest) - 250);
        self.typed = peer.next;
        self.delay = @min(8000, self.delay * 2);
    }

    // Typing cannot shorten this, only cancelling and the overall deadline.
    fn pause(self: *const Retry, ms: i64) void {
        const until = @min(os.millis() + ms, self.deadline);
        while (!os.stopped()) {
            const left = until - os.millis();
            if (left <= 0) return;
            _ = os.wait(null, @intCast(left));
        }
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
        const offer = !resuming and os.can_ask and route.command.len == 0;
        const script = bundle.script(&buf, &name, resuming, helper, offer) catch break;
        if (!os.connect(&route, script.ptr, resuming)) break;
        attached = true;
        const reply = handshake(resuming, offer, &helper);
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
