const std = @import("std");
const targets = @import("src/bundle.zig").targets;
const Bundle = [targets.len]std.Build.LazyPath;
const python = &.{ "python3", "-ESB" };

// The codec is the only hot loop; everything else is built for size.
fn codec(b: *std.Build, m: *std.Build.Module, source: std.Build.LazyPath) *std.Build.Module {
    m.addImport("block", b.createModule(.{ .root_source_file = source, .target = m.resolved_target, .optimize = .ReleaseFast }));
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    var images: Bundle = undefined;
    for (targets, &images) |entry, *image| {
        const os, const arch, _ = entry;
        const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
        gzip.addFileArg2(finished(b, program(b, "owner", remote(b, os, arch))), .{});
        image.* = gzip.captureStdOut(.{});
    }
    const name = if (target.result.os.tag == .windows) "zzh.exe" else "zzh";
    b.getInstallStep().dependOn(&b.addInstallBinFile(nativeClient(b, target, images), name).step);
    const fast = b.step("fast", "Routing, codec and deterministic replay without SSH");
    const test_step = b.step("test", "fast + configs + live + compat");
    test_step.dependOn(fast);
    test_step.dependOn(gate(b, "configs", "Compare random ssh configs and options with ssh -G"));
    test_step.dependOn(gate(b, "live", "Cut SSH and verify the installed client's PTY and byte streams"));
    test_step.dependOn(gate(b, "compat", "Check SSH delegation, fallback and alias recovery"));
    _ = gate(b, "hangup", "Check terminal closure over private TCP SSH");
    _ = gate(b, "bench", "Compare PTY streams with ssh and ssh -C");

    for ([_][]const u8{ "route", "block", "wire" }) |unit| {
        const root = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{unit})), .target = b.graph.host });
        // Zig 0.17.1's native x86 backend produces no PC table for --fuzz.
        const tests = b.addTest(.{ .name = unit, .use_llvm = true, .root_module = codec(b, root, b.path("src/block.zig")) });
        fast.dependOn(&b.addRunArtifact(tests).step);
    }
    const replay = oracle(b, b.path("src"));
    const baseline = b.addRunArtifact(replay);
    fast.dependOn(&baseline.step);
    const fuzz = b.addRunArtifact(replay);
    fuzz.addArg("--fuzz");
    b.step("fuzz", "Run 16 replay schedules and 16,384 compressed record cases").dependOn(&fuzz.step);
    mutations(b, &baseline.step);
    platforms(b, images);
}

// Linux needs no libc. Elsewhere it is the only stable system interface.
fn program(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const linux = target.result.os.tag == .linux;
    const exe = b.addExecutable(.{
        .name = name,
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            // LLVM's Hexagon size optimizer calls outlined prologues Zig does not ship.
            .optimize = if (target.result.cpu.arch == .hexagon) .ReleaseFast else .ReleaseSmall,
            .strip = true,
            .single_threaded = true,
            .unwind_tables = if (target.result.os.tag == .windows) null else .none,
            .link_libc = !linux,
        }),
    });
    // Zig would otherwise raise the stack limit that every shell inherits.
    if (linux) exe.stack_size = 0;
    _ = codec(b, exe.root_module, b.path("src/block.zig"));
    return exe;
}

fn finished(b: *std.Build, exe: *std.Build.Step.Compile) std.Build.LazyPath {
    if (exe.root_module.resolved_target.?.result.os.tag != .openbsd) return exe.getEmittedBin();
    const mark = b.addRunArtifact(b.addExecutable(.{ .name = "openbsd", .root_module = b.createModule(.{
        .root_source_file = b.path("src/openbsd.zig"),
        .target = b.graph.host,
    }) }));
    mark.addArtifactArg2(exe, .{});
    return mark.addOutputFileArg2(exe.name, .{});
}

fn nativeClient(b: *std.Build, target: std.Build.ResolvedTarget, images: Bundle) std.Build.LazyPath {
    const exe = program(b, "client", target);
    for (images, 0..) |image, i| exe.root_module.addAnonymousImport(b.fmt("owner{d}.gz", .{i}), .{ .root_source_file = image });
    if (target.result.os.tag == .windows) {
        exe.root_module.addCSourceFile(.{ .file = b.path("src/win32.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
        exe.root_module.linkSystemLibrary("bcrypt", .{});
    }
    return finished(b, exe);
}

fn remote(b: *std.Build, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = os,
        // Zig's MIPS baseline is hard-float; many routers have no FPU.
        .cpu_features_add = if (arch == .mips or arch == .mipsel) std.Target.mips.featureSet(&.{.soft_float}) else .empty,
    });
}

fn oracle(b: *std.Build, source: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "protocol", .root_module = codec(b, b.createModule(.{ .root_source_file = source.path(b, "protocol.zig"), .target = b.graph.host, .optimize = .ReleaseSmall }), source.path(b, "block.zig")) });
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
    for (0..count) |i| check.addArtifactArg2(oracle(b, dir.path(b, b.fmt("{d}", .{i}))), .{});
    b.step("mutate", "Check the protocol oracle against deliberate faults").dependOn(&check.step);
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
            guest.addFileArg2(exe, .{});
            b.step(if (arch == .aarch64) "freebsd-arm" else "freebsd", "Recover both SSH roles in a FreeBSD VM (≈600 MiB download)").dependOn(&guest.step);
        }
    }
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        _ = addPlatform(b, clients, run, images, b.resolveTargetQuery(.{ .os_tag = .windows, .cpu_arch = arch, .abi = .gnu }));
    }
    b.step("platforms", "Compare client payloads and exercise Linux pairs under QEMU").dependOn(&run.step);
}

fn addPlatform(b: *std.Build, clients: *std.Build.Step, run: *std.Build.Step.Run, images: Bundle, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const os = target.result.os.tag;
    const name = b.fmt("{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(os) });
    const exe = nativeClient(b, target, images);
    clients.dependOn(&b.addInstallFile(exe, b.fmt("platforms/{s}{s}", .{ name, if (os == .windows) ".exe" else "" })).step);
    run.addArg(name);
    run.addFileArg2(exe, .{});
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
