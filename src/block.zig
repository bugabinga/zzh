//! Independent records: no dictionary to reconstruct on resume. Each run is
//! literal count, literals, then (unless at EOF) a backwards distance and
//! copy count. All integers are big-endian u16. Overlapping copies repeat.
const mem = @import("std").mem;

fn put(p: *[2]u8, n: usize) void {
    mem.writeInt(u16, p, @intCast(n), .big);
}

pub fn encode(out: []u8, data: []const u8) ?usize {
    if (data.len < 64) return null;
    var table: [1024]u16 = @splat(0);
    var i: usize = 1;
    var start: usize = 0;
    var used: usize = 0;
    while (i + 4 <= data.len) {
        const word = mem.readInt(u32, data[i..][0..4], .little);
        const slot = (word *% 2654435761) >> 22;
        const prev: usize = table[slot];
        table[slot] = @intCast(i);
        if (word != mem.readInt(u32, data[prev..][0..4], .little)) {
            // Sample less frequently in long runs of incompressible data.
            i += 1 + (i - start) / 64;
            continue;
        }
        var n: usize = 4;
        while (i + n + 8 <= data.len) : (n += 8) {
            const differ = mem.readInt(u64, data[prev + n ..][0..8], .little) ^ mem.readInt(u64, data[i + n ..][0..8], .little);
            if (differ == 0) continue;
            n += @ctz(differ) / 8;
            break;
        } else while (i + n < data.len and data[prev + n] == data[i + n]) n += 1;
        const literals = i - start;
        if (used + literals + 6 >= data.len) return null;
        put(out[used..][0..2], literals);
        used += 2;
        @memcpy(out[used..][0..literals], data[start..i]);
        used += literals;
        put(out[used..][0..2], i - prev);
        put(out[used + 2 ..][0..2], n);
        used += 4;
        i += n;
        start = i;
    }
    if (start < data.len) {
        const tail = data[start..];
        if (used + tail.len + 2 >= data.len) return null;
        put(out[used..][0..2], tail.len);
        @memcpy(out[used + 2 ..][0..tail.len], tail);
        used += 2 + tail.len;
    }
    return used;
}

pub fn decode(out: []u8, encoded: []const u8) ?usize {
    var src = encoded;
    var i: usize = 0;
    while (src.len != 0) {
        if (src.len < 2) return null;
        const literals: usize = mem.readInt(u16, src[0..2], .big);
        src = src[2..];
        if (literals > src.len or literals > out.len - i) return null;
        @memcpy(out[i..][0..literals], src[0..literals]);
        i += literals;
        src = src[literals..];
        if (src.len == 0) break;
        if (src.len < 4) return null;
        const dist: usize = mem.readInt(u16, src[0..2], .big);
        const count: usize = mem.readInt(u16, src[2..4], .big);
        if (dist == 0 or dist > i or count < 4 or count > out.len - i) return null;
        for (0..count) |_| {
            out[i] = out[i - dist];
            i += 1;
        }
        src = src[4..];
    }
    return if (i == 0) null else i;
}

test "overlap, literal tails and raw fallback across record sizes" {
    const testing = @import("std").testing;
    var data: [16384]u8 = undefined;
    var encoded: [16384]u8 = undefined;
    var decoded: [16384]u8 = undefined;
    var state: u32 = 234;
    for (&data) |*c| {
        state = state *% 1664525 +% 1013904223;
        c.* = @truncate(state >> 24);
    }
    try testing.expect(encode(&encoded, &data) == null);
    for ([_]usize{ 1, 7, 37, 127, 4095 }) |period| {
        for (period..data.len) |i| data[i] = @truncate(i % period);
        var len: usize = 64;
        while (len <= data.len) : (len += 17) {
            if (encode(&encoded, data[0..len])) |n| {
                try testing.expect(n < len);
                try testing.expectEqual(len, decode(&decoded, encoded[0..n]).?);
                try testing.expectEqualSlices(u8, data[0..len], decoded[0..len]);
            }
        }
        try testing.expect(encode(&encoded, &data) != null);
    }
}

test "reject truncation, invalid distances and output overflow" {
    var out: [8]u8 = undefined;
    for ([_][]const u8{ "", "\x00", "\x00\x02a", "\x00\x01a\x00", "\x00\x01a\x00\x00\x00\x04", "\x00\x01a\x00\x02\x00\x04", "\x00\x01a\x00\x01\xff\xff" }) |bad| {
        try @import("std").testing.expect(decode(&out, bad) == null);
    }
}

test "arbitrary records stay bounded; every emitted block round trips" {
    const testing = @import("std").testing;
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            var buf: [16384]u8 = undefined;
            const data = buf[0..smith.slice(&buf)];
            var packed_buf: [16384]u8 = undefined;
            var out: [16384]u8 = undefined;
            if (decode(&out, data)) |n| try testing.expect(n > 0 and n <= out.len);
            if (encode(&packed_buf, data)) |n| {
                try testing.expect(n < data.len);
                const len = decode(&out, packed_buf[0..n]) orelse return error.InvalidEncoding;
                try testing.expectEqualSlices(u8, data, out[0..len]);
            }
        }
    }.check, .{ .corpus = &.{ "", &@as([64]u8, @splat(120)), "\x00\x01z\x00\x01\x3f\xff", "\x00\x01z\x00\x01\x40\x00" } });
}
