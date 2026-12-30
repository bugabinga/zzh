const std = @import("std");

pub fn build(b: *std.Build) void {
    const pair = b.addWriteFiles();
    const setup = b.addSystemCommand(&.{"sh"});
    setup.addFileArg2(b.path("cosmocc.sh"), .{});
    const cc = setup.addOutputDirectoryArg2("cosmo", .{});
    const link = b.addSystemCommand(&.{"sh"});
    link.addFileArg2(cc.path(b, "bin/cosmocc"), .{});
    link.addFileInput(b.path("cosmocc.sh"));
    link.addArgs(&.{ "-Os", "-Wall", "-Werror" });
    link.addFileArg2(b.path("pty.c"), .{});
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const arm = arch == .aarch64;
        const target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .freestanding,
            .cpu_features_add = if (arm) std.Target.aarch64.featureSet(&.{ .reserve_x18, .reserve_x28 }) else .empty,
        });
        const dep = b.dependency("ghostty", .{ .target = target, .optimize = .ReleaseSmall, .simd = false, .@"emit-lib-vt" = true });
        const mod = b.createModule(.{
            .root_source_file = b.path("helper.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .red_zone = false,
            .stack_check = false,
        });
        mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
        const obj = b.addObject(.{ .name = "helper", .root_module = mod, .use_llvm = true });
        const path = pair.addCopyFile(obj.getEmittedBin(), if (arm) ".aarch64/helper.o" else "helper.o");
        if (arm) link.addFileInput(path) else link.addFileArg2(path, .{});
    }
    link.addArg("-o");
    const ape = link.addOutputFileArg2("zzh.com", .{});
    b.getInstallStep().dependOn(&b.addInstallBinFile(ape, "zzh.com").step);
    inline for (.{
        .{ "proof", "Deploy APE through SSH and exchange snapshots across ISAs" },
        .{ "test", "Proof plus clean loopback transport trials" },
        .{ "lab", "Proof plus impaired netem transport trials" },
    }) |step| {
        const name, const description = step;
        const run = b.addSystemCommand(&.{ "python", "-B", "lab.py", name });
        run.step.dependOn(b.getInstallStep());
        run.addFileArg2(cc.path(b, "bin/ape-arm64.elf"), .{});
        b.step(name, description).dependOn(&run.step);
    }
}
