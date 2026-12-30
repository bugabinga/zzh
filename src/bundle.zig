const std = @import("std");
comptime {
    _ = @import("wire.zig");
}

export fn bundle(index: usize, ptr: *[*]const u8, id: *[64]u8) usize {
    const packed_helper: []const u8 = switch (index) {
        0 => @embedFile("owner.gz"),
        1 => @embedFile("freebsd-amd64.gz"),
        2 => @embedFile("freebsd-arm64.gz"),
        else => unreachable,
    };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(packed_helper, &digest, .{});
    id.* = std.fmt.bytesToHex(digest, .lower);
    ptr.* = packed_helper.ptr;
    return packed_helper.len;
}
