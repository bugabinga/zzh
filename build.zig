const std = @import("std");

const cflags = &.{ "-Wall", "-Wextra", "-Werror" };
const RemoteOS = enum { linux, macos, freebsd, netbsd, openbsd };

pub fn build(b: *std.Build) void {
    const setup = b.addSystemCommand(&.{"sh"});
    setup.addFileArg2(b.path("cosmocc.sh"), .{});
    const cc = setup.addOutputDirectoryArg2("cosmo", .{});
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const remote = b.option(std.Target.Cpu.Arch, "remote", "Embed only this remote CPU instead of selecting automatically");
    const os = b.option(RemoteOS, "remote-os", "Native owner OS for -Dremote (default: linux)");
    if (os != null and remote == null) @panic("-Dremote-os requires -Dremote=<cpu>");
    const owner = if (remote) |arch| nativeOwner(b, arch, os orelse .linux) else portable(b, cc);
    const main_image = compressed(b, owner);
    const images = Images{
        .main = main_image,
        .amd64 = if (remote != null) main_image else compressed(b, nativeOwner(b, .x86_64, .freebsd)),
        .arm64 = if (remote != null) main_image else compressed(b, nativeOwner(b, .aarch64, .freebsd)),
    };
    const source = if (target.result.os.tag == .windows) "src/win32.c" else "src/client.c";
    const client = executable(b, target, "zzh", "src/bundle.zig", source, images);
    client.root_module.addCSourceFile(.{ .file = b.path("src/ssh.c"), .flags = cflags });
    if (target.result.os.tag == .windows) client.root_module.linkSystemLibrary("bcrypt", .{});
    if (remote != null) client.root_module.addCMacro("ZZH_NATIVE_OWNER", "1");
    b.installArtifact(client);

    const fast = b.step("fast", "Routing, codec and deterministic replay without SSH");
    const test_step = b.step("test", "fast + live + compat");
    test_step.dependOn(fast);
    test_step.dependOn(gate(b, "live", "Cut SSH and verify the installed client's PTY and byte streams"));
    test_step.dependOn(gate(b, "compat", "Check SSH delegation, fallback and alias recovery"));
    _ = gate(b, "hangup", "Check terminal closure over private TCP SSH");
    _ = gate(b, "bench", "Compare PTY streams with ssh and ssh -C");
    _ = gate(b, "impaired", "Test loss and delay via a private KVM router");
    if (remote == null or (remote == .x86_64 and os == .freebsd))
        _ = gate(b, "freebsd", "Recover a FreeBSD login in KVM (636 MiB download)");
    if (remote == null) {
        const arm = installed(b, "live");
        arm.addFileArg2(cc.path(b, "bin/ape-arm64.elf"), .{});
        b.step("live-arm", "Run the portable owner under QEMU ARM64").dependOn(&arm.step);
    }

    // Zig 0.17.1's native x86 backend produces no PC table for --fuzz.
    const units = b.addTest(.{
        .use_llvm = true,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/wire.zig"), .target = b.graph.host }),
    });
    const route = b.addExecutable(.{
        .name = "route-test",
        .root_module = b.createModule(.{ .target = b.graph.host, .link_libc = true }),
    });
    route.root_module.addCSourceFile(.{ .file = b.path("qa/route.c"), .flags = cflags });
    fast.dependOn(&b.addRunArtifact(route).step);
    fast.dependOn(&b.addRunArtifact(units).step);
    fast.dependOn(&b.addSystemCommand(&.{ "python", "-B", "qa/protocol.py" }).step);
    b.step("fuzz", "Run 16 deterministic replay schedules and 16,384 compressed record cases").dependOn(
        &b.addSystemCommand(&.{ "python", "-B", "qa/protocol.py", "--fuzz" }).step,
    );
    b.step("mutate", "Check the protocol oracle against deliberate faults").dependOn(
        &b.addSystemCommand(&.{ "python", "-B", "qa/mutate.py" }).step,
    );
    b.step("coverage", "Measure POSIX C coverage under real SSH with LLVM").dependOn(
        &b.addSystemCommand(&.{ "python", "-B", "qa/coverage.py" }).step,
    );
}

fn portable(b: *std.Build, cc: std.Build.LazyPath) std.Build.LazyPath {
    const pair = b.addWriteFiles();
    const link = b.addSystemCommand(&.{"sh"});
    link.addFileArg2(cc.path(b, "bin/cosmocc"), .{});
    link.addFileInput(b.path("cosmocc.sh"));
    link.addArgs(&.{ "-Os", "-Wall", "-Werror", "-mtiny" });
    link.addFileInput(b.path("src/io.h"));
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

const Images = struct { main: std.Build.LazyPath, amd64: std.Build.LazyPath, arm64: std.Build.LazyPath };

fn compressed(b: *std.Build, owner: std.Build.LazyPath) std.Build.LazyPath {
    const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
    gzip.addFileArg2(owner, .{});
    return gzip.captureStdOut(.{});
}

fn executable(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, zig: []const u8, c: []const u8, images: ?Images) *std.Build.Step.Compile {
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
    const core = b.createModule(.{
        .root_source_file = b.path(zig),
        .target = target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    if (images) |files| {
        core.addAnonymousImport("owner.gz", .{ .root_source_file = files.main });
        core.addAnonymousImport("freebsd-amd64.gz", .{ .root_source_file = files.amd64 });
        core.addAnonymousImport("freebsd-arm64.gz", .{ .root_source_file = files.arm64 });
    }
    mod.addObject(b.addObject(.{ .name = name, .root_module = core, .use_llvm = true }));
    mod.addCSourceFile(.{ .file = b.path(c), .flags = cflags });
    const exe = b.addExecutable(.{ .name = name, .root_module = mod, .use_llvm = true });
    if (target.result.os.tag == .linux and target.result.abi.isGnu()) exe.pie = true;
    return exe;
}

fn nativeOwner(b: *std.Build, arch: std.Target.Cpu.Arch, os: RemoteOS) std.Build.LazyPath {
    const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = std.meta.stringToEnum(std.Target.Os.Tag, @tagName(os)).?, .abi = if (os == .linux) switch (arch) {
        .arm, .armeb => .musleabihf,
        .mips, .mipsel, .powerpc => .musleabi,
        .mips64, .mips64el => .muslabi64,
        else => .musl,
    } else null });
    const exe = executable(b, target, "owner", "src/wire.zig", "src/owner.c", null);
    if (os == .openbsd or os == .netbsd) exe.root_module.linkSystemLibrary("util", .{});
    return exe.getEmittedBin();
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
