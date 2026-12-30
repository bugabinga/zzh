//! Build tool: opt our OpenBSD executables out of branch-target enforcement.
//! Zig emits no endbr64 or bti landing pads, so a signal handler would be fatal
//! on CPUs that enforce them, and Zig rejects the linker's -z nobtcfi. OpenBSD
//! ignores PT_GNU_STACK; turn that program header into the marker it looks for.
const std = @import("std");
const elf = std.elf;
const nobtcfi: elf.PT = @fromBackingInt(0x65a3dbe8); // PT_OPENBSD_NOBTCFI

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cwd = std.Io.Dir.cwd();
    const image = try cwd.readFileAlloc(init.io, args[1], init.arena.allocator(), .limited(1 << 24));
    const header: *align(1) const elf.Elf64.Ehdr = @ptrCast(image);
    const segments: []align(1) elf.Elf64.Phdr = @ptrCast(image[header.phoff..][0 .. header.phnum * @sizeOf(elf.Elf64.Phdr)]);
    var marked: usize = 0;
    for (segments) |*segment| if (segment.type == elf.PT.GNU_STACK) {
        segment.type = nobtcfi;
        marked += 1;
    };
    if (marked != 1) return error.UnexpectedProgramHeaders;
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = image, .flags = .{ .permissions = .executable_file } });
}
