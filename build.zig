const std = @import("std");

const cflags = &.{ "-Wall", "-Wextra", "-Werror" };

pub fn build(b: *std.Build) void {
    const setup = b.addSystemCommand(&.{"sh"});
    setup.addFileArg2(b.path("cosmocc.sh"), .{});
    const cc = setup.addOutputDirectoryArg2("cosmo", .{});
    var query = b.standardTargetOptionsQueryOnly(.{ .default_target = .{ .cpu_model = .baseline } });
    // Zig's MIPS baseline is hard-float, but musleabi uses soft-float libc.
    if ((query.cpu_arch == .mips or query.cpu_arch == .mipsel) and query.abi == .musleabi)
        query.cpu_features_add.addFeature(@backingInt(std.Target.mips.Feature.soft_float));
    const target = b.resolveTargetQuery(query);
    const owner = portable(b, cc);
    const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
    gzip.addFileArg2(owner, .{});
    const core = b.createModule(.{
        .root_source_file = b.path("src/client.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    core.addAnonymousImport("owner.gz", .{ .root_source_file = gzip.captureStdOut(.{}) });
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
    freebsd.addFileArg2(owner, .{});
    b.step("freebsd", "Recover a FreeBSD login in KVM (636 MiB download)").dependOn(&freebsd.step);
    const arm = installed(b, "live");
    arm.addFileArg2(cc.path(b, "bin/ape-arm64.elf"), .{});
    b.step("live-arm", "Run the portable owner under QEMU ARM64").dependOn(&arm.step);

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

fn portable(b: *std.Build, cc: std.Build.LazyPath) std.Build.LazyPath {
    const pair = b.addWriteFiles();
    const link = b.addSystemCommand(&.{"sh"});
    link.addFileArg2(cc.path(b, "bin/cosmocc"), .{});
    link.addFileInput(b.path("cosmocc.sh"));
    link.addArgs(&.{ "-Os", "-Wall", "-Werror", "-mtiny", "-D_COSMO_SOURCE", "-Wl,--wrap=posix_openpt" });
    link.addFileInput(b.path("src/io.h"));
    link.addFileInput(b.path("src/bridge.h"));
    link.addFileArg2(b.path("src/owner.c"), .{});
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const arm = arch == .aarch64;
        const target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .freestanding,
            .cpu_features_add = if (arm) std.Target.aarch64.featureSet(&.{ .reserve_x18, .reserve_x28 }) else .empty,
        });
        const mod = b.createModule(.{
            .root_source_file = b.path("src/wire.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .red_zone = false,
            .stack_check = false,
        });
        const obj = b.addObject(.{ .name = "helper", .root_module = mod, .use_llvm = true });
        // Cosmocc discovers the ARM object by its path relative to the x86 object.
        const path = pair.addCopyFile(obj.getEmittedBin(), if (arm) ".aarch64/helper.o" else "helper.o");
        if (arm) link.addFileInput(path) else link.addFileArg2(path, .{});
    }
    link.addArg("-o");
    return link.addOutputFileArg2("owner.com", .{});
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
