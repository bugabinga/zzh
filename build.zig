const std = @import("std");
const targets = @import("src/bundle.zig").targets;
const Images = [targets.len]std.Build.LazyPath;
const python = &.{ "python3", "-ESB" };

// The codec is the only hot loop; everything else is built for size.
fn codec(b: *std.Build, m: *std.Build.Module, source: std.Build.LazyPath) *std.Build.Module {
    m.addImport("block", b.createModule(.{ .root_source_file = source, .target = m.resolved_target, .optimize = .ReleaseFast }));
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const mates = companions(b);
    const names = pack(b, "names", &mates);
    var helpers: Images = undefined;
    for (targets, &helpers, 0..) |entry, *image, i| {
        const os, const arch, _ = entry;
        const owner = program(b, "owner", remote(b, os, arch));
        owner.root_module.addAnonymousImport("companion.name", .{ .root_source_file = names.path(b, b.fmt("{d}", .{i})) });
        image.* = finished(b, owner);
    }
    const images = pack(b, "pack", &(helpers ++ mates));
    const name = if (target.result.os.tag == .windows) "zzh.exe" else "zzh";
    b.getInstallStep().dependOn(&b.addInstallBinFile(nativeClient(b, target, images), name).step);
    const fast = b.step("fast", "Routing, codec and deterministic replay without SSH");
    const test_step = b.step("test", "fast + configs + live + compat");
    test_step.dependOn(fast);
    test_step.dependOn(gate(b, "configs", "Compare random ssh configs and options with ssh -G"));
    test_step.dependOn(gate(b, "live", "Cut SSH and verify the installed client's PTY and byte streams"));
    test_step.dependOn(gate(b, "compat", "Check SSH delegation, fallback and alias recovery"));
    if (b.graph.host.result.os.tag == .linux) test_step.dependOn(gate(b, "network", "Lose, delay and readdress packets in a private network namespace"));
    _ = gate(b, "hangup", "Check terminal closure over private TCP SSH");
    _ = gate(b, "bench", "Compare PTY streams with ssh and ssh -C");
    const server = installed(b, "server");
    server.addPassthruArgs();
    b.step("server", "Before a release: log in, cut, crash and return on a real server (-- HOST)").dependOn(&server.step);

    for ([_][]const u8{ "route", "block", "wire", "fast", "udp" }) |unit| {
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
    platforms(b, images, helpers);
    screen(b);
    simulation(b, test_step);
}

// The real client and helper with invented time and network. A seed is a world.
fn simulation(b: *std.Build, test_step: *std.Build.Step) void {
    const step = b.step("sim", "Run both ends over an invented network and clock");
    if (b.graph.host.result.os.tag != .linux) return;
    const vt = terminal(b, b.graph.host, .ReleaseSafe, true) orelse return;
    // Programs for the remotes that only have to arrive whole. The helper of the
    // simulator asks for a companion that is packed with its words turned.
    const asked = 8;
    const files = b.addWriteFiles();
    var dummies: [2 * targets.len]std.Build.LazyPath = undefined;
    for (&dummies, 0..) |*file, i| {
        const bytes = b.allocator.alloc(u8, if (i == targets.len + asked) 50_000 else 100) catch @panic("OOM");
        var random = std.Random.DefaultPrng.init(i);
        random.random().bytes(bytes);
        file.* = files.add(b.fmt("program{d}", .{i}), bytes);
    }
    const images = pack(b, "pack", &dummies);
    const root = b.createModule(.{ .root_source_file = b.path("src/sim.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    root.addAnonymousImport("companion.name", .{ .root_source_file = pack(b, "names", dummies[targets.len..]).path(b, b.fmt("{d}", .{asked})) });
    root.addAnonymousImport("companion.expected", .{ .root_source_file = dummies[targets.len + asked] });
    // The client that comes back is a copy, for globals of its own.
    const copy = b.addWriteFiles();
    _ = copy.addCopyDirectory(b.path("src"), "", .{ .exclude_extensions = &.{"memset.zig"} });
    _ = copy.add("memset.zig", ""); // one program exports it once
    const again = b.createModule(.{ .root_source_file = copy.getDirectory().path(b, "client.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    root.addImport("second", again);
    for ([_]*std.Build.Module{ codec(b, root, b.path("src/block.zig")), again }) |m| {
        if (m == again) m.addImport("block", root.import_table.get("block").?);
        m.addImport("ghostty-vt", vt);
        m.addAnonymousImport("programs", .{ .root_source_file = images.path(b, "stream") });
        m.addAnonymousImport("programs.index", .{ .root_source_file = images.path(b, "index") });
    }
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "sim", .use_llvm = true, .root_module = root }));
    run.addPassthruArgs(); // first seed, count, anything to tell its story
    step.dependOn(&run.step);
    test_step.dependOn(step);
}

// Runs the step below only when a companion may have changed.
fn companions(b: *std.Build) Images {
    const make = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-Dghostty", "companions", "-p" });
    make.setCwd(b.path("."));
    const made = make.addOutputDirectoryArg2("made", .{});
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |file| make.addFileInput(b.path(file));
    for ([_][]const u8{ "bundle.zig", "openbsd.zig", "companion.zig", "screen.zig", "io.zig", "wire.zig", "udp.zig", "fast.zig", "block.zig", "ghostty-osc.patch", "ghostty-print.patch" }) |file| make.addFileInput(b.path(b.fmt("src/{s}", .{file})));
    var result: Images = undefined;
    for (targets, &result) |entry, *image| image.* = made.path(b, b.fmt("companions/{s}/companion", .{title(b, entry)}));
    return result;
}

fn title(b: *std.Build, target: anytype) []const u8 {
    return b.fmt("{s}-{s}", .{ @tagName(target[1]), @tagName(target[0]) });
}

fn pack(b: *std.Build, mode: []const u8, files: []const std.Build.LazyPath) std.Build.LazyPath {
    const run = b.addSystemCommand(python);
    run.addFileArg2(b.path("src/pack.py"), .{});
    run.addArg(mode);
    const result = run.addOutputDirectoryArg2(mode, .{});
    if (files.len != targets.len) {
        var titles: [targets.len][]const u8 = undefined;
        for (targets, &titles) |entry, *text| text.* = title(b, entry);
        run.addArg(std.mem.join(b.allocator, ",", &titles) catch @panic("OOM"));
    }
    for (files) |file| run.addFileArg2(file, .{});
    return result;
}

// Ghostty is fetched and configured only in a build of its own.
fn screen(b: *std.Build) void {
    const tests = b.step("screen", "Test skipping of outdated output (downloads Ghostty, records nvim, top and less)");
    const faults = b.step("screen-faults", "Check that the screen tests notice deliberate faults");
    const bench = b.step("screen-bench", "Measure skipping on simulated slow lines");
    const all = b.step("companions", "Build the screen companion for every remote into zig-out/companions");
    if (!(b.option(bool, "ghostty", "Used by the four steps about the screen") orelse false)) {
        for ([_]*std.Build.Step{ tests, faults, bench, all }) |step| {
            const again = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-Dghostty", step.name });
            again.setCwd(b.path("."));
            again.has_side_effects = true;
            step.dependOn(&again.step);
        }
        return;
    }
    const source = b.path("src/screen.zig");
    const script = b.path("qa/screen.py");
    const record = b.addSystemCommand(python);
    record.addFileArg2(script, .{});
    record.addArg("record");
    const recordings = record.addOutputDirectoryArg2("recordings", .{});

    const units = b.addTest(.{ .name = "screen", .use_llvm = true, .root_module = library(b, source, .Debug) orelse return });
    tests.dependOn(&b.addRunArtifact(units).step);
    const property = b.addRunArtifact(judge(b, source, .ReleaseSafe) orelse return);
    property.addArg("property");
    property.addDirectoryArg2(recordings, .{});
    tests.dependOn(&property.step);
    const pipes = b.addSystemCommand(python);
    pipes.addFileArg2(script, .{});
    pipes.addArg("pipes");
    pipes.addArtifactArg2(companion(b, b.graph.host) orelse return, .{});
    pipes.addDirectoryArg2(recordings, .{});
    tests.dependOn(&pipes.step);

    const measure = b.addRunArtifact(judge(b, source, .ReleaseSmall) orelse return);
    measure.addArg("measure");
    measure.addDirectoryArg2(recordings, .{});
    measure.has_side_effects = true;
    bench.dependOn(&measure.step);

    const prepare = b.addSystemCommand(python);
    prepare.addFileArg2(script, .{});
    prepare.addArg("faults");
    const broken = prepare.addOutputDirectoryArg2("broken", .{});
    prepare.addFileArg2(source, .{});
    const check = b.addSystemCommand(python);
    check.addFileArg2(script, .{});
    check.addArg("check");
    check.addDirectoryArg2(recordings, .{});
    for (0..22) |i| check.addArtifactArg2(judge(b, broken.path(b, b.fmt("{d}/screen.zig", .{i})), .ReleaseSafe) orelse return, .{});
    faults.dependOn(&check.step);

    for (targets) |entry| {
        const os, const arch, _ = entry;
        const exe = companion(b, remote(b, os, arch)) orelse return;
        all.dependOn(&b.addInstallFile(finished(b, exe), b.fmt("companions/{s}/companion", .{title(b, entry)})).step);
    }
}

fn companion(b: *std.Build, target: std.Build.ResolvedTarget) ?*std.Build.Step.Compile {
    const exe = program(b, "companion", target);
    const vt = terminal(b, target, .ReleaseSmall, true) orelse return null;
    exe.root_module.addImport("ghostty-vt", vt);
    for ([_]*std.Build.Module{ exe.root_module, vt }) |m| {
        m.omit_frame_pointer = true;
        m.error_tracing = false;
        m.stack_check = false;
    }
    return exe;
}

// Two terminals of Ghostty's own judge the patches of src/screen.zig.
fn judge(b: *std.Build, source: std.Build.LazyPath, optimize: std.lang.OptimizeMode) ?*std.Build.Step.Compile {
    const target = b.graph.host;
    const root = b.createModule(.{ .root_source_file = b.path("qa/screen.zig"), .target = target, .optimize = optimize, .strip = false });
    const tested = library(b, source, optimize) orelse return null;
    root.addImport("ghostty-vt", terminal(b, target, optimize, false) orelse return null);
    root.addImport("screen", tested);
    return b.addExecutable(.{ .name = "judge", .use_llvm = true, .root_module = codec(b, root, b.path("src/block.zig")) });
}

// Shows the gates what a user would see.
fn screenOf(b: *std.Build) ?*std.Build.Step.Compile {
    const root = b.createModule(.{ .root_source_file = b.path("qa/terminal.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    root.addImport("ghostty-vt", terminal(b, b.graph.host, .ReleaseSafe, false) orelse return null);
    return b.addExecutable(.{ .name = "terminal", .use_llvm = true, .root_module = root });
}

fn library(b: *std.Build, source: std.Build.LazyPath, optimize: std.lang.OptimizeMode) ?*std.Build.Module {
    const m = b.createModule(.{ .root_source_file = source, .target = b.graph.host, .optimize = optimize });
    m.addImport("ghostty-vt", terminal(b, b.graph.host, optimize, true) orelse return null);
    return m;
}

// Ghostty as published for the judge, without what we do not need for us.
fn terminal(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.OptimizeMode, patched: bool) ?*std.Build.Module {
    const dep = b.lazyDependency("ghostty", .{ .target = target, .optimize = optimize, .simd = false, .@"app-runtime" = .none, .@"emit-lib-vt" = true, .@"vt-features" = @as([]const u8, "-all") }) orelse return null;
    const m = dep.module("ghostty-vt");
    if (!patched) return m;
    const changed: []const []const u8 = &.{ "terminal/osc.zig", "terminal/Terminal.zig" };
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(dep.path("src"), "", .{ .include_extensions = &.{".zig"}, .exclude_extensions = changed });
    for (changed, [_][]const u8{ "osc", "print" }) |path, name| {
        // Without fuzz a patch that no longer fits stops the build.
        const patch = b.addSystemCommand(&.{ "patch", "--silent", "--fuzz=0", "-o" });
        const result = patch.addOutputFileArg2("patched.zig", .{});
        patch.addFileArg2(dep.path(b.fmt("src/{s}", .{path})), .{});
        patch.addFileArg2(b.path(b.fmt("src/ghostty-{s}.patch", .{name})), .{});
        _ = files.addCopyFile(result, path);
    }
    const ours = b.allocator.create(std.Build.Module) catch @panic("OOM");
    ours.* = m.*;
    ours.root_source_file = files.getDirectory().path(b, "lib_vt.zig");
    return ours;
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
            .link_libc = !linux and target.result.os.tag != .windows,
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

fn nativeClient(b: *std.Build, target: std.Build.ResolvedTarget, images: std.Build.LazyPath) std.Build.LazyPath {
    const exe = program(b, "client", target);
    // Null: Zig fetches Ghostty and starts over.
    if (terminal(b, target, .ReleaseSmall, true)) |vt| exe.root_module.addImport("ghostty-vt", vt);
    exe.root_module.addAnonymousImport("programs", .{ .root_source_file = images.path(b, "stream") });
    exe.root_module.addAnonymousImport("programs.index", .{ .root_source_file = images.path(b, "index") });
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
    const count = 25;
    prepare.addArg(b.fmt("{d}", .{count}));
    const dir = prepare.addOutputDirectoryArg2("mutants", .{});
    for ([_][]const u8{ "wire", "block", "skip", "protocol" }) |name| prepare.addFileArg2(b.path(b.fmt("src/{s}.zig", .{name})), .{});
    prepare.step.dependOn(baseline);
    const check = b.addSystemCommand(python);
    check.addArg("qa/mutate.py");
    check.addArg("--check");
    for (0..count) |i| check.addArtifactArg2(oracle(b, dir.path(b, b.fmt("{d}", .{i}))), .{});
    b.step("mutate", "Check the protocol oracle against deliberate faults").dependOn(&check.step);
}

fn platforms(b: *std.Build, images: std.Build.LazyPath, helpers: Images) void {
    const run = b.addSystemCommand(python);
    run.addArg("qa/platforms.py");
    run.addFileArg2(images.path(b, "index"), .{});
    const clients = b.step("clients", "Cross-link all clients into zig-out/platforms");
    for (targets, 0..) |entry, i| {
        const os, const arch, _ = entry;
        const exe = addPlatform(b, clients, run, images, remote(b, os, arch));
        if (os == .freebsd) {
            const guest = installed(b, "freebsd");
            guest.addArg(@tagName(arch));
            guest.addFileArg2(helpers[i], .{});
            guest.addFileArg2(exe, .{});
            b.step(if (arch == .aarch64) "freebsd-arm" else "freebsd", "Recover both SSH roles in a FreeBSD VM (≈600 MiB download)").dependOn(&guest.step);
        }
    }
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        _ = addPlatform(b, clients, run, images, b.resolveTargetQuery(.{ .os_tag = .windows, .cpu_arch = arch, .abi = .gnu }));
    }
    b.step("platforms", "Compare client payloads and exercise Linux pairs under QEMU").dependOn(&run.step);
}

fn addPlatform(b: *std.Build, clients: *std.Build.Step, run: *std.Build.Step.Run, images: std.Build.LazyPath, target: std.Build.ResolvedTarget) std.Build.LazyPath {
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
    if (comptime std.mem.eql(u8, name, "live") or std.mem.eql(u8, name, "network")) if (screenOf(b)) |tool| run.addArtifactArg2(tool, .{ .prefix = "ZZH_TERMINAL=" });
    run.addArgs(python);
    run.addArg("qa/" ++ name ++ ".py");
    run.step.dependOn(b.getInstallStep());
    return run;
}
