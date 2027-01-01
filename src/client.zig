//! One client state machine. Native adapters own process handles, terminal
//! modes and readiness; neither adapter decides whether a command may run.
const std = @import("std");
const routing = @import("route.zig");
const bundle = @import("bundle.zig");
const view = @import("view.zig");
const wire = @import("wire.zig");
const pack = @import("pack.zig");
pub const os = if (@import("builtin").os.tag == .windows) @import("win32.zig") else @import("unix.zig");
const Event = @import("io.zig").Event;
pub const main = os.main;
pub const std_options = os.std_options;
// Ghostty would bring messages for faults that nobody could read.
pub const std_options_debug_io = std.Io.failing;
pub const panic = std.debug.no_panic;
comptime {
    _ = @import("memset.zig");
}

const sync_ms = 12000;
const silence_ms = 3000;
// Input position that already cost a reconnect. A remote program that ignores
// its input looks like a dead link; suspect the link only once for it.
var suspected: ?u64 = null;
var buffers: wire.Wire(.client).Buffers = undefined;
pub var peer: wire.Wire(.client) = .{ .buffers = &buffers };
var command: [65536]u8 = undefined;
pub var route: routing.Route = undefined;
var datagrams = false; // may this session try the fast path?
var agent = false; // does ssh bring one?
pub var lost_at: ?i64 = null; // when it fell silent

// The fast path works again although we were about to use ssh.
pub fn back() bool {
    return os.udp.recent((lost_at orelse return false) - 1);
}

pub fn run(args: []routing.Arg) u8 {
    if (args.len < 2 or !os.tty()) return os.stock(args);
    route = routing.parse(args[1..], &command) orelse return aside(args);
    const config = os.config(args, route.host) orelse return aside(args);
    if (!config.tty) return os.stock(args);
    peer.escapes = config.escapes;
    // On Windows ssh writes to the console itself, where nothing can be left out.
    route.verbose = config.chatty and @import("builtin").os.tag != .windows;
    agent = config.agent;
    datagrams = !config.forwards and !std.mem.eql(u8, os.getenv("ZZH_UDP") orelse "", "no");
    peer.setSize(.{ .rows = 24, .cols = 80, .x = 0, .y = 0 });
    var id: [16]u8 = undefined;
    const err = os.setup(&id);
    if (err != 0) return err;
    // Only an explicit refusal before submission permits a stock SSH retry.
    return session(&id) orelse os.stock(args);
}

// Whoever typed zzh expects to reconnect.
fn aside(args: []routing.Arg) u8 {
    var buf: [160]u8 = undefined;
    const why = routing.because[0..@min(routing.because.len, 80)];
    if (why.len != 0) os.report(std.fmt.bufPrintSentinel(&buf, "plain ssh, because of {s}. No reconnect.", .{why}, 0) catch "plain ssh", .terminal);
    return os.stock(args);
}

pub fn measure() void {
    const size = os.geometry() orelse return;
    if (!std.meta.eql(size, peer.size)) peer.setSize(size);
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

const Reply = enum { ready, failed, late, refused, gone, forced };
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

fn handshake(resuming: bool, silent: bool, offer: bool, helper: *?*const bundle.Image) Reply {
    var banner: [4096]u8 = undefined;
    var used: usize = 0;
    var ours = false; // our script answered, not a forced command
    var deadline = os.millis() + @as(i64, if (silent) sync_ms else 120000);
    var old: [8]Old = undefined;
    var found: usize = 0;
    var returning = false;
    while (!os.stopped()) {
        // Never eat the first binary frame. Preserve split markers and the
        // output of forced commands without ever running them a second time.
        const passthrough = !resuming and !ours;
        if (used == banner.len) {
            const keep = 64; // more than our longest line
            if (passthrough and !os.output(banner[0 .. used - keep])) return .failed;
            @memcpy(banner[0..keep], banner[used - keep .. used]);
            used = keep;
        }
        const left = deadline - os.millis();
        if (left <= 0) return .late;
        const got = os.wait(&banner[used], @intCast(left)) orelse return if (os.millis() < deadline) .failed else .late;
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
        if (!ours) if (bundle.requested(last)) |image| {
            const data = pack.whole(image.name);
            var size: [16]u8 = undefined;
            if (!os.write(std.fmt.bufPrint(&size, "{d:6}", .{data.len}) catch unreachable) or !os.write(data)) return .failed;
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

var printed: [65536]u8 = undefined;

// Did ssh fail before it reached a server? A dead jump host counts, although it
// also reports the target as closed. So does one that let us in and then fell
// silent. Anything else is the server's answer.
fn unreachable_host() bool {
    const text = os.diagnostics(&printed);
    inline for (.{ "connect to host", "resolve hostname", "connect failed", "timed out", "Timeout, server" }) |phrase|
        if (std.mem.find(u8, text, phrase) != null) return true;
    return false;
}

const Retry = struct {
    delay: i32 = 250,
    typed: u64 = 0, // input position when the last attempt began

    fn wait(self: *Retry) void {
        const until = os.millis() + 250; // even while someone types
        while (!os.stopped() and !back() and os.millis() < until) _ = os.wait(null, @intCast(@max(0, until - os.millis())));
        // Typing, even during the attempt, asks for the next one right away.
        // Input that still waits keeps the pauses short.
        const longest: i32 = if (peer.next != peer.base) 2000 else 8000;
        if (peer.next == self.typed and !back()) _ = os.wait(null, @min(self.delay, longest) - 250);
        self.typed = peer.next;
        self.delay = @min(8000, self.delay * 2);
    }
};

fn connected() Event {
    if (!back()) {
        os.udp.close(); // the next one has to prove itself again
        peer.reconnect();
    }
    lost_at = null;
    // A login that datagrams overtook may still arrive at the server.
    if (os.udp.state) |*u| u.seek_until = os.millis() + 3000;
    view.since = null;
    measure();
    var quiet = os.millis();
    var alive = quiet; // when anything last came
    const deadline = quiet + sync_ms;
    while (!os.stopped()) {
        const before = os.millis();
        var wait: i32 = if (peer.lack != null) 0 else 500;
        view.tick(&wait);
        const shown = peer.delivered;
        const event = os.pump(true, wait);
        // Before we look at the line: a loss must not swallow the wish to quit.
        if (peer.completion() != null) return .end;
        if (peer.closing) return .eof;
        // The server lacks its companion. Everything else comes first.
        if (peer.lack) |want| if (peer.delivered == shown) if (pack.piece(want)) |piece| {
            peer.lack = null;
            peer.piece = piece;
        };
        const now = os.millis();
        if (now - before > 2000) {
            // The computer slept. Its silence says nothing about the line: ask first.
            quiet = now;
            alive = now;
            if (os.udp.state) |*u| u.seen_at = now;
        }
        if (peer.noted != null and datagrams) {
            var key: [32]u8 = undefined;
            if (os.random(&key)) os.udp.noted(&peer, key, os.reached(), now) catch {};
        }
        os.udp.knock(&peer, now);
        // Idle datagrams are answered every 5 s.
        if (os.udp.live() and peer.sinkBuf().len == 0 and !os.udp.recent(now - 12000)) return .lost;
        if (!peer.synced and now >= deadline) return .lost;
        // Typing into silence: act before ssh's keepalives notice, up to 12 s.
        // Output the local terminal has not taken blocks receipts behind it.
        if (peer.heard or peer.sinkBuf().len != 0) alive = now;
        if (alive == now or (peer.synced and peer.base == peer.transmitted_end)) quiet = now;
        peer.heard = false;
        view.since = if (os.udp.live()) (if (os.udp.state.?.asked_at) |at| @max(at, alive) else null) else if (suspected == peer.base) null else quiet;
        if (peer.synced and now - quiet >= silence_ms and suspected != peer.base) {
            suspected = peer.base;
            return .lost;
        }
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
    var give_up: ?i64 = null;
    var resuming = false;
    var asking = false; // the server refused a silent login: let ssh ask
    var warned = false;
    var attached = false;
    var closing = false;
    var status: ?u8 = null;
    while (!os.stopped()) {
        if (give_up) |at| if (os.millis() >= at) break;
        const offer = !resuming and route.command.len == 0;
        const silent = resuming and !asking;
        if (back()) {
            attached = false;
        } else {
            const script = bundle.script(&buf, &name, if (resuming) .@"resume" else if (agent) .share else .start, helper, offer) catch break;
            if (!os.connect(&route, script.ptr, silent)) break;
            attached = true;
            const reply = handshake(resuming, silent, offer, &helper);
            if (reply == .forced) return os.exitStatus();
            if (reply != .ready or !os.nonblock()) {
                os.hangup();
                attached = false;
                if (os.stopped()) break;
                if (back()) continue;
                if (reply == .refused and !resuming) {
                    os.report("plain ssh, because the server cannot run the helper. No reconnect.", .terminal);
                    return null;
                }
                helper = null; // whatever failed, let the next attempt check everything
                if (reply == .gone) asking = false;
                if (reply == .gone or !silent) break;
                if (reply == .late or unreachable_host()) {
                    retry.wait();
                    continue;
                }
                // One visible attempt, like typing ssh again. It may ask for a
                // password or explain itself. Never a loop: servers ban for that.
                view.since = null;
                view.hide();
                os.cooked();
                os.report("\r\nzzh: the server refused to reconnect. Trying again with ssh asking:", .always);
                asking = true;
                continue;
            }
        }
        if (!silent and !os.raw()) break;
        resuming = true;
        view.start();
        if (asking) view.redraw();
        asking = false;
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
                lost_at = os.millis();
                if (os.udp.state) |*u| u.seek_until = std.math.maxInt(i64);
                view.since = view.since orelse lost_at;
                if (peer.synced) {
                    give_up = null;
                    retry.delay = 250;
                } else helper = null; // it started but never spoke
                peer.leave();
                os.hangup();
                attached = false;
                if (give_up == null) {
                    give_up = os.millis() + wire.patience_ms;
                    if (!warned) os.report("reconnecting (Ctrl-] cancels during retry)", .log);
                    warned = true;
                } else retry.wait();
            },
            .invalid => break,
            .ok, .accept => unreachable,
        }
    }
    closing = closing or os.stopped();
    if (closing and (attached or os.udp.live()) and peer.synced) {
        peer.closing = true;
        peer.tap = null; // what comes now is not shown
        const until = os.millis() + 1000;
        while (peer.completion() == null and os.millis() < until)
            if (os.pump(false, 20) != .ok) break;
    }
    // An ended program cleans up after itself, but not after our notice.
    if (status == null) view.leave() else view.hide();
    os.finish(attached and !os.udp.live() and peer.completion() != null);
    if (status == null and !closing) os.report(if (asking)
        "your shell keeps running on the server for up to 24 hours. Log in again to return to it."
    else
        "session ended or unavailable", .always);
    return status orelse 255;
}
