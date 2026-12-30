const std = @import("std");

const cflags = &.{ "-Wall", "-Wextra", "-Werror" };

pub fn build(b: *std.Build) void {
    var query = b.standardTargetOptionsQueryOnly(.{ .default_target = .{ .cpu_model = .baseline } });
    // Zig's MIPS baseline is hard-float, but musleabi uses soft-float libc.
    if ((query.cpu_arch == .mips or query.cpu_arch == .mipsel) and query.abi == .musleabi)
        query.cpu_features_add.addFeature(@backingInt(std.Target.mips.Feature.soft_float));
    const target = b.resolveTargetQuery(query);
    const core = b.createModule(.{
        .root_source_file = b.path("src/client.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    var arm_owner: std.Build.LazyPath = undefined;
    var freebsd_owner: std.Build.LazyPath = undefined;
    for (@import("src/bundle.zig").targets, 0..) |entry, i| {
        const os, const arch, _ = entry;
        const image = owner(b, os, arch);
        if (os == .linux and arch == .aarch64) arm_owner = image;
        if (os == .freebsd and arch == .x86_64) freebsd_owner = image;
        const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
        gzip.addFileArg2(image, .{});
        core.addAnonymousImport(b.fmt("owner{d}.gz", .{i}), .{ .root_source_file = gzip.captureStdOut(.{}) });
    }
    const object = b.addObject(.{ .name = "client", .root_module = core, .use_llvm = true });
    const mod = b.createModule(.{
        .target = target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .link_libc = true,
        .pic = switch (target.result.cpu.arch) {
            .mips64, .mips64el => true,
            else => null,
        },
    });
    mod.addObject(object);
    const windows = target.result.os.tag == .windows;
    mod.addCSourceFile(.{ .file = b.path(if (windows) "src/win32.c" else "src/client.c"), .flags = cflags });
    mod.addCSourceFile(.{ .file = b.path("src/ssh.c"), .flags = cflags });
    if (windows) mod.linkSystemLibrary("bcrypt", .{});
    const client = b.addExecutable(.{ .name = "zzh", .root_module = mod, .use_llvm = true });
    if (target.result.os.tag == .linux and target.result.abi.isGnu()) client.pie = true;
    b.installArtifact(client);

    const fast = b.step("fast", "Routing, codec and deterministic replay without SSH");
    const test_step = b.step("test", "fast + live + compat");
    test_step.dependOn(fast);
    test_step.dependOn(gate(b, "live", "Cut SSH and verify the installed client's PTY and byte streams"));
    test_step.dependOn(gate(b, "compat", "Check SSH delegation, fallback and alias recovery"));
    _ = gate(b, "hangup", "Check terminal closure over private TCP SSH");
    _ = gate(b, "bench", "Compare PTY streams with ssh and ssh -C");
    _ = gate(b, "impaired", "Test loss and delay via a private KVM router");
    const freebsd = installed(b, "freebsd");
    freebsd.addFileArg2(freebsd_owner, .{});
    b.step("freebsd", "Recover a FreeBSD login in KVM (636 MiB download)").dependOn(&freebsd.step);
    const arm = installed(b, "live");
    arm.addFileArg2(arm_owner, .{});
    b.step("live-arm", "Run the Linux owner under QEMU ARM64").dependOn(&arm.step);

    // Zig 0.17.1's native x86 backend produces no PC table for --fuzz.
    const units = b.addTest(.{
        .use_llvm = true,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/wire.zig"), .target = b.graph.host }),
    });
    const route = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/route.zig"), .target = b.graph.host }),
    });
    fast.dependOn(&b.addRunArtifact(route).step);
    fast.dependOn(&b.addRunArtifact(units).step);
    fast.dependOn(&b.addSystemCommand(&.{ "python", "-B", "qa/protocol.py" }).step);
    b.step("fuzz", "Run 16 deterministic replay schedules and 16,384 compressed record cases").dependOn(
        &b.addSystemCommand(&.{ "python", "-B", "qa/protocol.py", "--fuzz" }).step,
    );
    b.step("mutate", "Check the protocol oracle against deliberate faults").dependOn(
        &b.addSystemCommand(&.{ "python", "-B", "qa/mutate.py" }).step,
    );
    const coverage = b.addSystemCommand(&.{ "python", "-B", "qa/coverage.py" });
    coverage.addFileArg2(object.getEmittedBin(), .{});
    b.step("coverage", "Measure POSIX client C coverage under real SSH").dependOn(&coverage.step);
}

fn owner(b: *std.Build, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) std.Build.LazyPath {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = os,
        .cpu_features_add = if (arch == .mips or arch == .mipsel) std.Target.mips.featureSet(&.{.soft_float}) else .empty,
        .abi = if (os == .linux) switch (arch) {
            .arm, .armeb => .musleabihf,
            .mips, .mipsel, .powerpc => .musleabi,
            .mips64, .mips64el => .muslabi64,
            else => .musl,
        } else null,
    });
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseSmall, .link_libc = true, .strip = true, .pic = switch (arch) {
        .mips64, .mips64el => true,
        else => null,
    } });
    const wire = b.createModule(.{ .root_source_file = b.path("src/wire.zig"), .target = target, .optimize = .ReleaseSmall, .pic = true });
    mod.addObject(b.addObject(.{ .name = "wire", .root_module = wire, .use_llvm = true }));
    mod.addCSourceFile(.{ .file = b.path("src/owner.c"), .flags = cflags });
    if (os == .openbsd or os == .netbsd) mod.linkSystemLibrary("util", .{});
    return b.addExecutable(.{ .name = "owner", .root_module = mod, .use_llvm = true }).getEmittedBin();
}

fn gate(b: *std.Build, comptime name: []const u8, description: []const u8) *std.Build.Step {
    const step = b.step(name, description);
    step.dependOn(&installed(b, name).step);
    return step;
}

fn installed(b: *std.Build, comptime name: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"env"});
    run.addFileArg2(.{ .relative = .{ .base = .install_bin, .sub_path = "zzh" } }, .{ .prefix = "ZZH_BIN=" });
    run.addArgs(&.{ "python", "-B", "qa/" ++ name ++ ".py" });
    run.step.dependOn(b.getInstallStep());
    return run;
}
