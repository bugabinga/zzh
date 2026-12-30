const std = @import("std");

const RemoteOS = enum { linux, macos, freebsd, netbsd, openbsd };

pub fn build(b: *std.Build) void {
    const setup = b.addSystemCommand(&.{"sh"});
    setup.addFileArg2(b.path("cosmocc.sh"), .{});
    const cc = setup.addOutputDirectoryArg2("cosmo", .{});
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const remote = b.option(std.Target.Cpu.Arch, "remote", "Embed a native owner for this CPU instead of the portable APE");
    const os = b.option(RemoteOS, "remote-os", "Native owner OS for -Dremote (default: linux)");
    if (os != null and remote == null) @panic("-Dremote-os requires -Dremote=<cpu>");
    const owner = if (remote) |arch| nativeOwner(b, arch, os orelse .linux) else portable(b, cc, false);
    const main_image = compressed(b, owner);
    const images = Images{
        .main = main_image,
        .amd64 = if (remote != null) main_image else compressed(b, nativeOwner(b, .x86_64, .freebsd)),
        .arm64 = if (remote != null) main_image else compressed(b, nativeOwner(b, .aarch64, .freebsd)),
    };
    const compat = gate(b, "compat");
    b.step("compat", "Compare the ssh alias with the installed OpenSSH").dependOn(&compat.step);
    const client = executable(b, target, "zzh", "src/bundle.zig", if (target.result.os.tag == .windows) "src/win32.c" else "src/client.c", images);
    client.root_module.addCSourceFile(.{ .file = b.path("src/ssh.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    if (target.result.os.tag == .windows) client.root_module.linkSystemLibrary("bcrypt", .{});
    if (remote != null) client.root_module.addCMacro("ZZH_NATIVE_OWNER", "1");
    b.installArtifact(client);
    const live = gate(b, "live");
    b.step("live", "Exercise installed client through private SSH").dependOn(&live.step);
    const arm = gate(b, "live");
    arm.addFileArg2(cc.path(b, "bin/ape-arm64.elf"), .{});
    b.step("live-arm", "Exercise the uploaded ARM64 owner under QEMU").dependOn(&arm.step);
    inline for (.{
        .{ "hangup", "Check terminal closure over private TCP SSH" },
        .{ "bench", "Compare installed PTY client with ssh and ssh -C" },
        .{ "impaired", "Test real SSH loss and delay via private KVM router" },
    }) |qa| {
        const run = gate(b, qa[0]);
        b.step(qa[0], qa[1]).dependOn(&run.step);
    }
    const codec = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/block.zig"), .target = b.graph.host }) });
    live.step.dependOn(&b.addRunArtifact(codec).step);
    live.step.dependOn(&compat.step);
    const ape = portable(b, cc, true);
    const proof_install = b.addInstallBinFile(ape, "zzh.com");
    inline for (.{
        .{ "proof", "Deploy APE through SSH and exchange snapshots across ISAs" },
        .{ "test", "Proof plus clean loopback transport trials" },
        .{ "lab", "Proof plus impaired netem transport trials" },
    }) |step| {
        const name, const description = step;
        const run = b.addSystemCommand(&.{ "python", "-B", "lab.py", name });
        run.step.dependOn(&proof_install.step);
        run.addFileArg2(cc.path(b, "bin/ape-arm64.elf"), .{});
        b.step(name, description).dependOn(&run.step);
        if (comptime std.mem.eql(u8, name, "test")) run.step.dependOn(&live.step);
    }
}

fn portable(b: *std.Build, cc: std.Build.LazyPath, proof: bool) std.Build.LazyPath {
    const pair = b.addWriteFiles();
    const link = b.addSystemCommand(&.{"sh"});
    link.addFileArg2(cc.path(b, "bin/cosmocc"), .{});
    link.addFileInput(b.path("cosmocc.sh"));
    link.addArgs(&.{ "-Os", "-Wall", "-Werror" });
    if (!proof) {
        link.addArg("-mtiny");
        link.addFileInput(b.path("src/io.h"));
    }
    link.addFileArg2(b.path(if (proof) "pty.c" else "src/owner.c"), .{});
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const arm = arch == .aarch64;
        const target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .freestanding,
            .cpu_features_add = if (arm) std.Target.aarch64.featureSet(&.{ .reserve_x18, .reserve_x28 }) else .empty,
        });
        const mod = b.createModule(.{
            .root_source_file = b.path(if (proof) "helper.zig" else "src/wire.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .red_zone = false,
            .stack_check = false,
        });
        if (proof) {
            const dep = b.dependency("ghostty", .{ .target = target, .optimize = .ReleaseSmall, .simd = false, .@"emit-lib-vt" = true });
            mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
        }
        const obj = b.addObject(.{ .name = "helper", .root_module = mod, .use_llvm = true });
        const path = pair.addCopyFile(obj.getEmittedBin(), if (arm) ".aarch64/helper.o" else "helper.o");
        if (arm) link.addFileInput(path) else link.addFileArg2(path, .{});
    }
    link.addArg("-o");
    return link.addOutputFileArg2(if (proof) "zzh.com" else "owner.com", .{});
}

const Images = struct { main: std.Build.LazyPath, amd64: std.Build.LazyPath, arm64: std.Build.LazyPath };

fn compressed(b: *std.Build, owner: std.Build.LazyPath) std.Build.LazyPath {
    const gzip = b.addSystemCommand(&.{ "gzip", "-nc9" });
    gzip.addFileArg2(owner, .{});
    return gzip.captureStdOut(.{});
}

fn executable(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, zig: []const u8, c: []const u8, images: ?Images) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseSmall, .strip = true, .link_libc = true, .pic = if (target.result.cpu.arch == .mips64 or target.result.cpu.arch == .mips64el) true else null });
    const obj = b.addObject(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = b.path(zig), .target = target, .optimize = .ReleaseSmall, .pic = true }), .use_llvm = true });
    if (images) |files| {
        obj.root_module.addAnonymousImport("owner.gz", .{ .root_source_file = files.main });
        obj.root_module.addAnonymousImport("freebsd-amd64.gz", .{ .root_source_file = files.amd64 });
        obj.root_module.addAnonymousImport("freebsd-arm64.gz", .{ .root_source_file = files.arm64 });
    }
    mod.addObject(obj);
    mod.addCSourceFile(.{ .file = b.path(c), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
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

fn gate(b: *std.Build, comptime name: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"env"});
    run.addFileArg2(.{ .relative = .{ .base = .install_bin, .sub_path = "zzh" } }, .{ .prefix = "ZZH_BIN=" });
    run.addArgs(&.{ "python", "-B", "qa/" ++ name ++ ".py" });
    run.step.dependOn(b.getInstallStep());
    return run;
}
