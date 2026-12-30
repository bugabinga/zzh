const std = @import("std");
const vt = @import("ghostty-vt");

pub const std_options = vt.std_options;
pub const std_options_debug_io = std.Io.failing;
pub const panic = vt.panic;

// Freestanding Zig cannot assume an OS page allocator. Let Cosmo reclaim
// old pages after each restore, including over-aligned Ghostty allocations.
extern fn posix_memalign(out: *?[*]u8, alignment: usize, n: usize) c_int;
extern fn free(p: [*]u8) void;
fn allocate(_: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    var p: ?[*]u8 = null;
    if (posix_memalign(&p, @max(alignment.toByteUnits(), @sizeOf(usize)), n) != 0) return null;
    return p;
}
fn release(_: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
    free(bytes.ptr);
}
const alloc: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = allocate,
    .free = release,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
} };
const capacity = 1024 * 1024;
var payload: [capacity + 1]u8 = undefined;
const max_pending = 4096;
extern fn receive(fd: c_int, buf: [*]u8, cap: usize) isize;
extern fn emit(data: [*]const u8, len: usize) c_int;

fn send(bytes: []const u8) !void {
    if (emit(bytes.ptr, bytes.len) != 0) return error.Output;
}

fn exact(buf: []u8) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        const n = receive(0, buf[pos..].ptr, buf.len - pos);
        if (n <= 0) return error.Truncated;
        pos += @intCast(n);
    }
}

const Stream = vt.TerminalStream;
fn watch(t: *vt.Terminal) Stream {
    return .init(.{ .allocator = t.gpa(), .handler = t.vtHandler(), .continuation_max_bytes = max_pending });
}

fn checkpoint(t: *vt.Terminal, stream: *Stream) ![]const u8 {
    var pending: [max_pending]u8 = undefined;
    var suffix = std.Io.Writer.fixed(&pending);
    // A long unfinished control string cannot be reconstructed yet. An empty
    // response requests another attempt after more input, never a partial save.
    stream.writeContinuation(&suffix) catch |err| switch (err) {
        error.ContinuationUnavailable => return "",
        else => return err,
    };
    var out = std.Io.Writer.fixed(payload[1..]);
    vt.snapshot.encode(t.gpa(), &out, t, .{ .continuation = if (stream.ground()) .ground else .{ .bytes = suffix.buffered() } }) catch |err| switch (err) {
        error.WriteFailed => return error.CheckpointTooLarge,
        else => return err,
    };
    return out.buffered();
}

fn view(t: *vt.Terminal, ansi: bool) ![]const u8 {
    var f: vt.formatter.TerminalFormatter = .init(t, if (ansi) .vt else .plain);
    f.extra.palette = false;
    f.extra.screen.cursor = true;
    var out = std.Io.Writer.fixed(payload[1..]);
    try f.format(&out);
    return out.buffered();
}

// Lossless delta of consecutive PTY byte blocks. Never patch a VT projection.
const Block = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,

    fn remember(self: *Block, data: []const u8) void {
        self.len = if (data.len <= self.bytes.len) data.len else 0;
        @memcpy(self.bytes[0..self.len], data[0..self.len]);
    }

    fn encode(self: *Block, data: []const u8) []const u8 {
        defer self.remember(data);
        const end = @min(self.len, data.len);
        var a: usize = 0;
        var b: usize = 0;
        while (a < end and self.bytes[a] == data[a]) a += 1;
        while (b < end - a and self.bytes[self.len - 1 - b] == data[data.len - 1 - b]) b += 1;
        if (a + b <= 4) {
            payload[0] = 'F';
            @memcpy(payload[1..][0..data.len], data);
            return payload[0 .. 1 + data.len];
        }
        payload[0] = 'B';
        std.mem.writeInt(u16, payload[1..3], @intCast(a), .big);
        std.mem.writeInt(u16, payload[3..5], @intCast(b), .big);
        const middle = data[a .. data.len - b];
        @memcpy(payload[5..][0..middle.len], middle);
        return payload[0 .. 5 + middle.len];
    }

    fn apply(self: *Block, diff: []const u8) ![]const u8 {
        if (diff.len < 4) return error.BadPatch;
        const a: usize = std.mem.readInt(u16, diff[0..2], .big);
        const b: usize = std.mem.readInt(u16, diff[2..4], .big);
        const middle = diff[4..];
        const n = a + middle.len + b;
        if (a + b > self.len or n > self.bytes.len) return error.BadPatch;
        @memmove(self.bytes[n - b .. n], self.bytes[self.len - b .. self.len]);
        @memcpy(self.bytes[a .. n - b], middle);
        self.len = n;
        return self.bytes[0..n];
    }
};

extern fn detached(fd: c_int) c_int;
extern fn reattach(fd: c_int, listener: c_int) c_int;

fn session(fd: c_int, listener: c_int) !void {
    var t = try vt.Terminal.init(std.Io.failing, alloc, .{ .cols = 80, .rows = 24, .max_scrollback_bytes = 0 });
    defer t.deinit(alloc);
    var stream = watch(&t);
    defer stream.deinit();
    if (fd != 0) {
        var chunk: [4096]u8 = undefined;
        var phase: enum { online, offline, resumed } = .online;
        while (true) {
            const n = receive(fd, &chunk, chunk.len);
            if (n < 0) return error.Pty;
            if (n == 0) break;
            const bytes = chunk[0..@intCast(n)];
            stream.nextSlice(bytes);
            switch (phase) {
                .online => {
                    try send(bytes);
                    if (bytes[bytes.len - 1] == '\n') {
                        if (detached(fd) != 0) return error.Detach;
                        phase = .offline;
                    }
                },
                .offline => if (bytes[bytes.len - 1] == '\n') {
                    if (reattach(fd, listener) != 0) return error.Reattach;
                    phase = .resumed;
                },
                .resumed => {},
            }
        }
        const snapshot = try checkpoint(&t, &stream);
        if (snapshot.len == 0) return error.NoCheckpoint;
        return send(snapshot);
    }

    // One strictly ordered peer. Once the unsent tail overflows, none of it
    // is replayable on its own. Wait for credit, then snapshot exactly once.
    var previous: Block = .{};
    var tail: [4096]u8 = undefined;
    var queued: ?usize = 0;
    // Test driver: opcode + big-endian length + bytes. One reply per request.
    while (true) {
        var op: [1]u8 = undefined;
        switch (receive(0, &op, 1)) {
            0 => return,
            1 => {},
            else => return error.Input,
        }
        var len: [4]u8 = undefined;
        try exact(&len);
        const n = std.mem.readInt(u32, &len, .big);
        if (n > capacity) return error.TooLarge;
        try exact(payload[0..n]);
        const result: []const u8 = switch (op[0]) {
            'B' => blk: {
                stream.nextSlice(try previous.apply(payload[0..n]));
                break :blk "";
            },
            'F', 'Q' => blk: {
                if (op[0] == 'F') previous.remember(payload[0..n]);
                stream.nextSlice(payload[0..n]);
                if (op[0] == 'Q') {
                    if (queued) |k| {
                        if (n <= tail.len - k) {
                            @memcpy(tail[k..][0..n], payload[0..n]);
                            queued = k + n;
                        } else queued = null;
                    }
                }
                break :blk "";
            },
            'D' => blk: {
                if (queued) |k| {
                    queued = 0;
                    break :blk previous.encode(tail[0..k]);
                }
                const snapshot = checkpoint(&t, &stream) catch |err| switch (err) {
                    error.CheckpointTooLarge => break :blk "!",
                    else => return err,
                };
                if (snapshot.len == 0) break :blk "";
                queued = 0;
                previous.len = 0;
                payload[0] = 'R';
                break :blk payload[0 .. snapshot.len + 1];
            },
            'P', 'V' => try view(&t, op[0] == 'V'),
            'S' => checkpoint(&t, &stream) catch |err| switch (err) {
                error.CheckpointTooLarge => "!",
                else => return err,
            },
            'R' => blk: {
                var reader = std.Io.Reader.fixed(payload[0..n]);
                var decoded = try vt.snapshot.decodeExact(alloc, std.Io.failing, &reader, .{ .max_continuation_bytes = max_pending });
                defer decoded.deinit(alloc);
                stream.deinit();
                t.deinit(alloc);
                previous.len = 0;
                queued = 0;
                t = decoded.toOwned();
                stream = watch(&t);
                if (decoded.continuation == .bytes) stream.nextSlice(decoded.continuation.bytes);
                break :blk "";
            },
            else => return error.BadOperation,
        };
        std.mem.writeInt(u32, &len, @intCast(result.len), .big);
        try send(&len);
        try send(result);
    }
}

export fn render(fd: c_int, listener: c_int) c_int {
    session(fd, listener) catch return 10;
    return 0;
}
