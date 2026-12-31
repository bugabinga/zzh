//! The programs for all remotes, in one LZMA stream from src/pack.py. A server
//! gets one of them as gzip, which it can unpack itself. All in small steps: the
//! last companion takes most of a second, and meanwhile someone types.
const std = @import("std");
const wire = @import("wire.zig");
const mem = std.mem;
const lzma = std.compress.lzma;
const flate = std.compress.flate;

const stream = @embedFile("programs");
const index: []align(1) const [15]u8 = @ptrCast(@embedFile("programs.index"));
pub const Kind = enum(u8) { helper, companion };
const Program = struct { name: u64, size: usize, kind: Kind, target: u8, turned: bool };
const programs = blk: {
    if (stream.len >= 2_000_000) @compileError("the programs for remotes exceed the 2 MB budget");
    var result: [index.len]Program = undefined;
    for (index, &result) |entry, *p| p.* = .{
        .name = mem.readInt(u64, entry[0..8], .big),
        .size = mem.readInt(u32, entry[8..12], .big),
        .kind = @fromBackingInt(entry[12]),
        .target = entry[13],
        .turned = entry[14] != 0,
    };
    break :blk result;
};
const total = blk: {
    var sum: usize = 0;
    for (programs) |p| sum += p.size;
    break :blk sum;
};
pub fn helper(comptime target: usize) u64 {
    for (programs) |p| if (p.kind == .helper and p.target == target) return p.name;
}

// Unpacked, all of them stay in memory: later ones refer to earlier ones.
const Plain = struct {
    len: usize = 0,

    pub fn appendLiteral(self: *Plain, _: mem.Allocator, c: u8, _: *std.Io.Writer) !void {
        if (self.len == plain.len) return error.CorruptInput;
        plain[self.len] = c;
        self.len += 1;
    }
    pub fn appendLz(self: *Plain, gpa: mem.Allocator, len: usize, distance: usize, w: *std.Io.Writer) !void {
        for (0..len) |_| try self.appendLiteral(gpa, try self.lastN(distance), w);
    }
    pub fn lastOr(self: *const Plain, other: u8) u8 {
        return if (self.len == 0) other else plain[self.len - 1];
    }
    pub fn lastN(self: *const Plain, distance: usize) !u8 {
        return if (distance > self.len) error.CorruptInput else plain[self.len - distance];
    }
};
var plain: [total]u8 = undefined;
var out: Plain = .{};
var in: std.Io.Reader = .fixed(stream);
var range: lzma.RangeDecoder = undefined;
var decoder: ?lzma.Decode = null;
var memory: [8192]u8 = undefined; // probabilities of literals

// The one that was asked for last, compressed.
var name: ?u64 = null;
var image: [1 << 18]u8 = undefined;
var writer: std.Io.Writer = undefined;
var history: [flate.max_window_len]u8 = undefined;
var gzip: flate.Compress = undefined;
var used: usize = 0;
var ready = false;

// Null while it needs more steps. Empty: we have nothing by that name.
pub fn piece(want: wire.Want) ?[]const u8 {
    if (!ready or name != want.name) {
        ready = step(want.name) catch return "";
        if (!ready) return null;
    }
    const rest = writer.buffered()[@min(want.from, writer.end)..];
    return rest[0..@min(rest.len, wire.piece_size)];
}
pub fn whole(wanted: u64) []const u8 {
    while (piece(.{ .name = wanted, .from = 0 }) == null) {}
    return writer.buffered();
}

fn step(wanted: u64) !bool {
    var start: usize = 0;
    const program = for (&programs) |*p| {
        if (p.name == wanted) break p;
        start += p.size;
    } else return error.Unknown;
    const end = start + program.size;
    if (name != wanted) {
        name = wanted;
        used = 0;
        writer = .fixed(&image);
        gzip = try .init(&writer, &history, .gzip, .default);
    }
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    if (decoder == null) {
        const params = try lzma.Decode.Params.readHeader(&in, .{});
        range = try .init(&in);
        decoder = try .init(fixed.allocator(), params.properties);
    }
    if (out.len < end) {
        var unused: std.Io.Writer.Allocating = .init(fixed.allocator());
        var read: u64 = 0;
        const until = @min(end, out.len + (1 << 15));
        while (out.len < until) _ = try decoder.?.process(&in, &unused, &out, &range, &read);
        return false;
    }
    var words: [1 << 14]u8 align(4) = undefined;
    const data = words[0..@min(words.len, program.size - used)];
    @memcpy(data, plain[start + used ..][0..data.len]);
    if (program.turned) for (mem.bytesAsSlice(u32, data[0 .. data.len & ~@as(usize, 3)])) |*word| {
        word.* = @byteSwap(word.*);
    };
    try gzip.writer.writeAll(data);
    used += data.len;
    if (used < program.size) return false;
    try gzip.finish();
    return true;
}
