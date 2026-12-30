const std = @import("std");
const targets = @import("src/bundle.zig").targets;
const Bundle = [targets.len]std.Build.LazyPath;
const python = &.{ "python3", "-ESB" };
const cflags = &.{ "-Wall", "-Wextra", "-Werror" };

pub fn build(b: *std.Build) void {
    var query = b.standardTargetOptionsQueryOnly(.{ .default_target = .{ .cpu_model = .baseline } });
    // Zig's MIPS baseline is hard-float, but musleabi uses soft-float libc.
    if ((query.cpu_arch == .mips or query.cpu_arch == .mipsel) and query.abi == .musleabi)
        query.cpu_features_add.addFeature(@backingInt(std.Target.mips.Feature.soft_float));
    const target = b.resolveTargetQuery(query);
    var images: Bundle = undefined;
    var arm_owner: std.Build.LazyPath = undefined;
    for (targets, 0..) |entry, i| {
        const os, const arch, _ = entry;
        const image = owner(b, os, arch);
        if (os == .linux and arch == .aarch64) arm_owner = image;
        const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
        gzip.addFileArg2(image, .{});
        images[i] = gzip.captureStdOut(.{});
    }
    const client = nativeClient(b, target, images);
    b.installArtifact(client.exe);
    const fast = b.step("fast", "Routing, codec and deterministic replay without SSH");
    const test_step = b.step("test", "fast + live + compat");
    test_step.dependOn(fast);
    test_step.dependOn(gate(b, "live", "Cut SSH and verify the installed client's PTY and byte streams"));
    test_step.dependOn(gate(b, "compat", "Check SSH delegation, fallback and alias recovery"));
    _ = gate(b, "hangup", "Check terminal closure over private TCP SSH");
    _ = gate(b, "bench", "Compare PTY streams with ssh and ssh -C");
    _ = gate(b, "impaired", "Test loss and delay via a private KVM router");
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
    const replay = oracle(b, b.path("src/protocol.zig"));
    const baseline = b.addRunArtifact(replay);
    fast.dependOn(&baseline.step);
    const fuzz = b.addRunArtifact(replay);
    fuzz.addArg("--fuzz");
    b.step("fuzz", "Run 16 replay schedules and 16,384 compressed record cases").dependOn(&fuzz.step);
    mutations(b, &baseline.step);
    coverage(b, client.object);
    platforms(b, images);
}

const Client = struct { exe: *std.Build.Step.Compile, object: std.Build.LazyPath };

fn nativeClient(b: *std.Build, target: std.Build.ResolvedTarget, images: Bundle) Client {
    const core = b.createModule(.{
        .root_source_file = b.path("src/client.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .pic = true,
    });
    for (images, 0..) |image, i| core.addAnonymousImport(b.fmt("owner{d}.gz", .{i}), .{ .root_source_file = image });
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
    return .{ .exe = client, .object = object.getEmittedBin() };
}

fn remote(b: *std.Build, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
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
}

fn owner(b: *std.Build, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) std.Build.LazyPath {
    const target = remote(b, os, arch);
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

fn oracle(b: *std.Build, root: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "protocol", .root_module = b.createModule(.{ .root_source_file = root, .target = b.graph.host, .optimize = .ReleaseSmall }) });
}

fn mutations(b: *std.Build, baseline: *std.Build.Step) void {
    const prepare = b.addSystemCommand(python);
    prepare.addFileArg2(b.path("qa/mutate.py"), .{});
    const count = 12;
    prepare.addArg(b.fmt("{d}", .{count}));
    const dir = prepare.addOutputDirectoryArg2("mutants", .{});
    for ([_][]const u8{ "wire", "block", "protocol" }) |name| prepare.addFileArg2(b.path(b.fmt("src/{s}.zig", .{name})), .{});
    prepare.step.dependOn(baseline);
    const check = b.addSystemCommand(python);
    check.addArg("qa/mutate.py");
    check.addArg("--check");
    for (0..count) |i| check.addArtifactArg2(oracle(b, dir.path(b, b.fmt("{d}/protocol.zig", .{i}))), .{});
    b.step("mutate", "Check the protocol oracle against deliberate faults").dependOn(&check.step);
}

fn coverage(b: *std.Build, object: std.Build.LazyPath) void {
    const cc = b.addSystemCommand(&.{ "clang", "-Os", "-g" });
    cc.addArgs(cflags);
    cc.addArgs(&.{ "-fprofile-instr-generate", "-fcoverage-mapping", "-mllvm", "-runtime-counter-relocation", "-fpie", "-pie" });
    cc.addFileArg2(b.path("src/client.c"), .{});
    cc.addFileArg2(b.path("src/ssh.c"), .{});
    cc.addFileInput(b.path("src/io.h"));
    cc.addFileInput(b.path("src/bridge.h"));
    cc.addFileArg2(object, .{});
    cc.addArg("-o");
    const binary = cc.addOutputFileArg2("zzh", .{});
    const merge = b.addSystemCommand(&.{ "llvm-profdata", "merge", "-sparse" });
    // Continuous counters survive execvp, _exit and transport kills.
    inline for (.{ "live", "compat" }) |name| {
        const run = b.addSystemCommand(&.{"env"});
        run.addFileArg2(binary, .{ .prefix = "ZZH_BIN=" });
        const profiles = run.addOutputDirectoryArg2(name, .{ .prefix = "LLVM_PROFILE_FILE=", .suffix = "/%p%c.profraw", .make_absolute = true });
        run.addArgs(python);
        run.addFileArg2(b.path("qa/" ++ name ++ ".py"), .{});
        run.has_side_effects = true;
        merge.addDirectoryArg2(profiles, .{});
    }
    merge.addArg("-o");
    const profile = merge.addOutputFileArg2("merged.profdata", .{});
    const report = b.addSystemCommand(&.{ "llvm-cov", "report" });
    report.addFileArg2(binary, .{});
    report.addFileArg2(profile, .{ .prefix = "-instr-profile=" });
    report.addArgs(&.{ "src/client.c", "src/ssh.c", "src/io.h" });
    b.step("coverage", "Measure POSIX client C coverage under real SSH").dependOn(&report.step);
}

fn platforms(b: *std.Build, images: Bundle) void {
    const run = b.addSystemCommand(python);
    run.addArg("qa/platforms.py");
    run.addArg(b.fmt("{d}", .{images.len}));
    const clients = b.step("clients", "Cross-link all clients into zig-out/platforms");
    for (targets, 0..) |entry, i| {
        const os, const arch, _ = entry;
        const exe = addPlatform(b, clients, run, images, remote(b, os, arch));
        if (os == .freebsd) {
            const guest = installed(b, "freebsd");
            guest.addArg(@tagName(arch));
            guest.addFileArg2(images[i], .{});
            guest.addArtifactArg2(exe, .{});
            b.step(if (arch == .aarch64) "freebsd-arm" else "freebsd", "Recover both SSH roles in a FreeBSD VM (≈600 MiB download)").dependOn(&guest.step);
        }
    }
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        _ = addPlatform(b, clients, run, images, b.resolveTargetQuery(.{ .os_tag = .windows, .cpu_arch = arch, .abi = .gnu }));
    }
    b.step("platforms", "Compare client payloads and exercise Linux pairs under QEMU").dependOn(&run.step);
}

fn addPlatform(b: *std.Build, clients: *std.Build.Step, run: *std.Build.Step.Run, images: Bundle, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const os = target.result.os.tag;
    const name = b.fmt("{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(os) });
    const exe = nativeClient(b, target, images).exe;
    clients.dependOn(&b.addInstallFile(exe.getEmittedBin(), b.fmt("platforms/{s}{s}", .{ name, if (os == .windows) ".exe" else "" })).step);
    run.addArg(name);
    run.addArtifactArg2(exe, .{});
    return exe;
}

fn gate(b: *std.Build, comptime name: []const u8, description: []const u8) *std.Build.Step {
    const step = b.step(name, description);
    step.dependOn(&installed(b, name).step);
    return step;
}

fn installed(b: *std.Build, comptime name: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"env"});
    run.addFileArg2(.{ .relative = .{ .base = .install_bin, .sub_path = "zzh" } }, .{ .prefix = "ZZH_BIN=" });
    run.addArgs(python);
    run.addArg("qa/" ++ name ++ ".py");
    run.step.dependOn(b.getInstallStep());
    return run;
}
