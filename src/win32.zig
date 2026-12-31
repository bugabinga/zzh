//! Client adapter: console, pipes and the ssh child on Windows.
//! There is no fork, poll, termios or SIGWINCH. The child is wired to two
//! overlapped named pipes; readiness comes from WaitForMultipleObjects.
const std = @import("std");
const client = @import("client.zig");
const routing = @import("route.zig");
const view = @import("view.zig");
const wire = @import("wire.zig");
const Event = @import("io.zig").Event;
const gone = @import("io.zig").gone;
const Udp = @import("udp.zig").Udp;
const Storage = @import("udp.zig").Storage;
const win = std.os.windows;
const HANDLE = win.HANDLE;
const DWORD = win.DWORD;
const BOOL = win.BOOL;
const L = std.unicode.wtf8ToWtf16LeStringLiteral;
const peer = &client.peer;
const Arg = routing.Arg;
pub const std_options: std.Options = .{ .logFn = @import("io.zig").quiet, .enable_segfault_handler = false, .signal_stack_size = null };

const Overlapped = extern struct { internal: usize = 0, high: usize = 0, offset: u64 = 0, event: ?HANDLE = null };
const Key = extern struct { down: BOOL, repeat: u16, code: u16, scan: u16, char: u16, state: DWORD };
const Record = extern struct { type: u16, key: Key align(4) };
const Screen = extern struct {
    size: win.COORD,
    cursor: win.COORD,
    attributes: u16,
    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
    largest: win.COORD,
};
const Handler = *const fn (DWORD) callconv(.winapi) BOOL;
const Startup = extern struct { base: win.STARTUPINFOW, attributes: ?*anyopaque };
const k = struct {
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(DWORD) callconv(.winapi) void;
    extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetStdHandle(DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetConsoleMode(HANDLE, *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleMode(HANDLE, DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) c_uint;
    extern "kernel32" fn SetConsoleCP(c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) c_uint;
    extern "kernel32" fn SetConsoleOutputCP(c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleCtrlHandler(Handler, BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(HANDLE, *Screen) callconv(.winapi) BOOL;
    extern "kernel32" fn GetNumberOfConsoleInputEvents(HANDLE, *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadConsoleInputW(HANDLE, *Record, DWORD, *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadConsoleW(HANDLE, [*]u16, DWORD, *DWORD, ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushConsoleInputBuffer(HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateEventW(?*anyopaque, BOOL, BOOL, ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn ResetEvent(HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(HANDLE, DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn WaitForMultipleObjects(DWORD, [*]const HANDLE, BOOL, DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn CreateNamedPipeW([*:0]const u16, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, ?*win.SECURITY_ATTRIBUTES) callconv(.winapi) HANDLE;
    extern "kernel32" fn CreateFileW([*:0]const u16, DWORD, DWORD, ?*const win.SECURITY_ATTRIBUTES, DWORD, DWORD, ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(HANDLE, *anyopaque, DWORD, ?*DWORD, ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(HANDLE, *const anyopaque, DWORD, ?*DWORD, ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn SetFilePointer(HANDLE, i32, ?*i32, DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn PeekNamedPipe(HANDLE, ?*anyopaque, DWORD, ?*DWORD, ?*DWORD, ?*DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CancelIoEx(HANDLE, *Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn GetOverlappedResult(HANDLE, *Overlapped, *DWORD, BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn GetTempPathW(DWORD, [*]u16) callconv(.winapi) DWORD;
    extern "kernel32" fn GetTempFileNameW([*:0]const u16, [*:0]const u16, c_uint, [*]u16) callconv(.winapi) c_uint;
    extern "kernel32" fn GetSystemDirectoryW([*]u16, c_uint) callconv(.winapi) c_uint;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) DWORD;
    extern "kernel32" fn SearchPathW(?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, DWORD, [*]u16, ?*anyopaque) callconv(.winapi) DWORD;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, DWORD, DWORD, *usize) callconv(.winapi) BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, DWORD, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) BOOL;
    extern "kernel32" fn SetHandleInformation(HANDLE, DWORD, DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetExitCodeProcess(HANDLE, *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateProcess(HANDLE, c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn ExitProcess(c_uint) callconv(.winapi) noreturn;
    extern "ws2_32" fn WSAStartup(u16, *[512]u8) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAEventSelect(usize, HANDLE, c_long) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.winapi) usize;
    extern "ws2_32" fn closesocket(usize) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(usize, c_int, c_int, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockname(usize, *Storage, *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn sendto(usize, [*]const u8, c_int, c_int, *const Storage, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recvfrom(usize, [*]u8, c_int, c_int, *Storage, *c_int) callconv(.winapi) c_int;
    extern "bcrypt" fn BCryptGenRandom(?*anyopaque, [*]u8, DWORD, DWORD) callconv(.winapi) i32;
};
const generic_read = 0x80000000;
const generic_write = 0x40000000;
const open_existing = 3;
const infinite = 0xffffffff;

fn ok(result: BOOL) bool {
    return result.toBool();
}
fn valid(handle: HANDLE) ?HANDLE {
    return if (handle == win.INVALID_HANDLE_VALUE) null else handle;
}
fn close(handle: *?HANDLE) void {
    if (handle.*) |h| _ = k.CloseHandle(h);
    handle.* = null;
}

// One outstanding operation per direction. The kernel owns the buffer and the
// Overlapped until it completes, even after a cancel.
const Channel = struct {
    ov: Overlapped = .{},
    event: HANDLE = undefined,
    pipe: ?HANDLE = null,
    bytes: DWORD = 0,
    state: enum { idle, pending, done, failed } = .idle,

    fn read(c: *Channel, buf: []u8) bool {
        c.reset();
        return c.started(k.ReadFile(c.pipe.?, buf.ptr, @intCast(buf.len), &c.bytes, &c.ov));
    }
    fn write(c: *Channel, buf: []const u8) bool {
        c.reset();
        return c.started(k.WriteFile(c.pipe.?, buf.ptr, @intCast(buf.len), &c.bytes, &c.ov));
    }
    fn reset(c: *Channel) void {
        _ = k.ResetEvent(c.event);
        c.ov = .{ .event = c.event };
        c.bytes = 0;
    }
    fn started(c: *Channel, now: BOOL) bool {
        c.state = if (ok(now)) .done else if (win.GetLastError() == .IO_PENDING) .pending else .idle;
        return c.state != .idle;
    }
    fn settle(c: *Channel, block: bool) void {
        if (c.state != .pending or (!block and k.WaitForSingleObject(c.event, 0) != 0)) return;
        c.state = if (ok(k.GetOverlappedResult(c.pipe.?, &c.ov, &c.bytes, .fromBool(block)))) .done else .failed;
    }
    // The bytes of a finished operation, once. Null: the pipe is dead.
    fn take(c: *Channel) ?usize {
        defer c.state = .idle;
        return if (c.state == .failed or c.bytes == 0) null else c.bytes;
    }
    fn cancel(c: *Channel) void {
        if (c.state == .pending) {
            _ = k.CancelIoEx(c.pipe.?, &c.ov);
            c.settle(true);
        }
        c.state = .idle;
    }
    fn end(c: *Channel) void {
        c.cancel();
        close(&c.pipe);
    }
};

// Sockets of the fast path.
pub const net = struct {
    pub const Socket = usize;
    pub const none = std.math.maxInt(usize);
    pub const millis = @import("win32.zig").millis;
    var event: ?HANDLE = null; // set while datagrams wait

    pub fn open(v6: bool) !Socket {
        var scrap: [512]u8 align(8) = undefined;
        if (event == null) {
            if (k.WSAStartup(0x202, &scrap) != 0) return error.Failed;
            event = k.CreateEventW(null, .FALSE, .FALSE, null) orelse return error.Failed;
        }
        var fd = k.socket(if (v6) 23 else 2, 2, 0);
        if (fd == none) return error.Failed;
        errdefer net.close(&fd);
        // Also makes the socket nonblocking.
        if (k.WSAEventSelect(fd, event.?, 1) != 0) return error.Failed;
        const room: c_int = 1 << 20;
        _ = k.setsockopt(fd, 0xffff, 0x1002, &room, @sizeOf(c_int));
        return fd;
    }
    pub fn close(fd: *Socket) void {
        if (fd.* != none) _ = k.closesocket(fd.*);
        fd.* = none;
    }
    pub fn name(fd: Socket, storage: *Storage) !void {
        var len: c_int = @sizeOf(Storage);
        if (k.getsockname(fd, storage, &len) != 0) return error.Failed;
    }
    pub fn send(fd: Socket, data: []const u8, to: *const Storage) void {
        _ = k.sendto(fd, data.ptr, @intCast(data.len), 0, to, to.len());
    }
    pub fn receive(fd: Socket, buf: []u8, from: *Storage) !usize {
        var len: c_int = @sizeOf(Storage);
        const n = k.recvfrom(fd, buf.ptr, @intCast(buf.len), 0, from, &len);
        if (n >= 0) return @intCast(n);
        return if (k.WSAGetLastError() == 10035) error.WouldBlock else error.Failed;
    }
};
pub var udp: Udp(.client) = .{};

var rx: Channel = .{};
var tx: Channel = .{};
var first: [1]u8 = undefined; // a handshake byte outlives a timed out wait
var environ: std.process.Environ = undefined;
var stop: bool = false;
var in: HANDLE = undefined;
var out: HANDLE = undefined;
var err: ?HANDLE = null;
var saved: ?struct { in: DWORD, out: DWORD, in_page: c_uint, out_page: c_uint } = null;
var raw_mode = false;
var child: ?HANDLE = null;
var errors: ?HANDLE = null; // file holding what a silent ssh printed
var program: [32768]u16 = undefined;
var settings: [65536]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    environ = init.environ;
    const gpa = std.heap.page_allocator;
    const args = init.args.toSlice(gpa) catch return 1;
    const plain = gpa.alloc(Arg, args.len) catch return 1;
    for (plain, args) |*to, from| to.* = from.ptr;
    return client.run(plain);
}
pub fn millis() i64 {
    return @intCast(k.GetTickCount64());
}
pub fn stopped() bool {
    return @atomicLoad(bool, &stop, .monotonic);
}
fn quit() void {
    @atomicStore(bool, &stop, true, .monotonic);
}
fn onEvent(event: DWORD) callconv(.winapi) BOOL {
    quit();
    // Windows ends us when this returns from a closed window or a logoff.
    // Leave time to tell the server.
    if (event >= 2) k.Sleep(4000);
    return .TRUE;
}
fn ignore(event: DWORD) callconv(.winapi) BOOL {
    return .fromBool(event < 2);
}

fn isConsole(handle: ?HANDLE) bool {
    var mode: DWORD = undefined;
    return ok(k.GetConsoleMode(valid(handle orelse return false) orelse return false, &mode));
}
pub fn tty() bool {
    const input = k.GetStdHandle(@bitCast(@as(i32, -10)));
    const screen = k.GetStdHandle(@bitCast(@as(i32, -11)));
    err = k.GetStdHandle(@bitCast(@as(i32, -12)));
    if (!isConsole(input) or !isConsole(screen)) return false;
    in = input.?;
    out = screen.?;
    return true;
}
pub fn getenv(key: []const u8) ?[]const u8 {
    const text = struct {
        var buf: [512]u8 = undefined;
    };
    var name: [16:0]u16 = @splat(0);
    _ = std.unicode.wtf8ToWtf16Le(&name, key) catch return null;
    const value = environ.getWindows(&name) orelse return null;
    if (value.len > text.buf.len / 3) return null;
    return text.buf[0..std.unicode.wtf16LeToWtf8(&text.buf, value)];
}
fn send(handle: ?HANDLE, data: []const u8) bool {
    var rest = data;
    while (rest.len != 0 and !stopped()) {
        var n: DWORD = 0;
        if (!ok(k.WriteFile(handle orelse return false, rest.ptr, @intCast(rest.len), &n, null)) or n == 0) return false;
        rest = rest[n..];
    }
    return rest.len == 0;
}
pub fn output(data: []const u8) bool {
    return send(out, data);
}
pub fn show(data: []const u8, _: bool) bool {
    var n: DWORD = 0;
    return ok(k.WriteFile(out, data.ptr, @intCast(data.len), &n, null));
}
pub fn report(text: [:0]const u8, where: enum { always, terminal, log }) void {
    if (where != .always and isConsole(err) != (where == .terminal)) return;
    var n: DWORD = 0;
    for ([_][]const u8{ if (text[0] == '\r') "" else "zzh: ", text, "\r\n" }) |part|
        if (err) |handle| if (part.len != 0) {
            _ = k.WriteFile(handle, part.ptr, @intCast(part.len), &n, null);
        };
}

// Use the client that Windows ships. A missing one must not silently become
// something else from PATH.
fn system() ?[*:0]const u16 {
    const tail = L("\\OpenSSH\\ssh.exe");
    const n = k.GetSystemDirectoryW(&program, 260);
    if (n == 0 or n > 260) return null;
    @memcpy(program[n..][0 .. tail.len + 1], tail[0 .. tail.len + 1]);
    return if (k.GetFileAttributesW(program[0 .. n + tail.len :0]) == win.INVALID_FILE_ATTRIBUTES) null else program[0 .. n + tail.len :0];
}

// Exactly these handles reach the child, not whatever else is inheritable.
fn spawn(line: [:0]const u8, handles: [3]HANDLE, interrupts: bool) ?HANDLE {
    var wide: [32768]u16 = undefined;
    if (line.len >= wide.len) return null;
    const length = std.unicode.wtf8ToWtf16Le(&wide, line) catch return null;
    wide[length] = 0;
    var list: [256]u8 align(16) = undefined;
    var size: usize = list.len;
    if (!ok(k.InitializeProcThreadAttributeList(&list, 1, 0, &size))) return null;
    // The list rejects duplicates.
    const unique: usize = if (handles[2] == handles[0]) 2 else 3;
    if (!ok(k.UpdateProcThreadAttribute(&list, 0, 0x20002, &handles, unique * @sizeOf(HANDLE), null, null))) return null;
    var startup = std.mem.zeroes(Startup);
    startup.base.cb = @sizeOf(Startup);
    startup.base.dwFlags = win.STARTF_USESTDHANDLES;
    startup.base.hStdInput = handles[0];
    startup.base.hStdOutput = handles[1];
    startup.base.hStdError = handles[2];
    startup.attributes = &list;
    var process: win.PROCESS.INFORMATION = undefined;
    if (!ok(win.kernel32.CreateProcessW(system() orelse return null, wide[0..length :0], null, null, .TRUE, .{
        .extended_startupinfo_present = true,
        .create_new_process_group = !interrupts,
    }, null, null, &startup.base, &process))) return null;
    _ = k.CloseHandle(process.hThread);
    return process.hProcess;
}

const Pipe = struct { ours: ?HANDLE, theirs: ?HANDLE };

// An anonymous pipe would block the event loop. A named one opens twice:
// overlapped for us, plain and inheritable for the child.
fn pipe(writing: bool) ?Pipe {
    var noise: [16]u8 = undefined;
    if (!random(&noise)) return null;
    var buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "\\\\.\\pipe\\zzh-{x}", .{&noise}) catch return null;
    var wide: [64:0]u16 = @splat(0);
    _ = std.unicode.wtf8ToWtf16Le(&wide, name) catch return null;
    // First instance only, overlapped; bytes, no remote clients.
    const open: DWORD = 0x40080000 | @as(DWORD, if (writing) 2 else 1);
    var pair: Pipe = .{ .ours = valid(k.CreateNamedPipeW(&wide, open, 8, 1, 65536, 65536, 0, null)) orelse return null, .theirs = null };
    pair.theirs = valid(k.CreateFileW(&wide, if (writing) generic_read else generic_write, 0, &inherited, open_existing, 0, null));
    if (pair.theirs == null) {
        close(&pair.ours);
        return null;
    }
    return pair;
}
const inherited: win.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };

fn nothing() ?HANDLE {
    return valid(k.CreateFileW(L("NUL"), generic_read | generic_write, 3, &inherited, open_existing, 0, null));
}
// A file cannot fill up and stall ssh. It vanishes with its last handle.
fn scratch() ?HANDLE {
    var dir: [261:0]u16 = @splat(0);
    var path: [261:0]u16 = @splat(0);
    if (k.GetTempPathW(dir.len, &dir) == 0 or k.GetTempFileNameW(&dir, L("zzh"), 0, &path) == 0) return null;
    return valid(k.CreateFileW(&path, generic_read | generic_write | 0x10000, 7, &inherited, 2, 0x04000100, null));
}

pub fn config(args: []const Arg, host: Arg) ?routing.Config {
    var argv: [routing.max_options + 4]?Arg = undefined;
    argv[0..2].* = .{ "ssh", "-G" };
    var n: usize = 2;
    for (args[1..]) |arg| {
        if (n == argv.len) return null;
        argv[n] = arg;
        n += 1;
        if (arg == host) break;
    }
    var line: [32768]u8 = undefined;
    const text = routing.windowsLine(&line, argv[0..n]) catch return null;
    var answer = pipe(false) orelse return null;
    var quiet = nothing();
    var process = spawn(text, .{ quiet orelse return null, answer.theirs.?, quiet.? }, true);
    close(&answer.theirs);
    close(&quiet);
    rx.event = k.CreateEventW(null, .TRUE, .FALSE, null) orelse return null;
    rx.pipe = answer.ours;
    defer {
        rx.end();
        _ = k.CloseHandle(rx.event);
        close(&process);
    }
    if (process == null) return null;
    var used: usize = 0;
    // A partial answer could hide a setting that needs stock ssh.
    while (used < settings.len and rx.read(settings[used..])) {
        rx.settle(true);
        used += rx.take() orelse break;
    }
    var status: DWORD = 1;
    if (used == settings.len or k.WaitForSingleObject(process.?, 5000) != 0 or
        !ok(k.GetExitCodeProcess(process.?, &status)) or status != 0) return null;
    // This ssh ends its lines like a Windows program.
    std.mem.replaceScalar(u8, settings[0..used], '\r', '\n');
    return .parse(settings[0..used]);
}

pub fn random(buf: []u8) bool {
    return k.BCryptGenRandom(null, buf.ptr, @intCast(buf.len), 2) == 0;
}
pub fn setup(id: *[16]u8) u8 {
    if (!random(id)) return 1;
    for ([_]*Channel{ &rx, &tx }) |c| c.* = .{ .event = k.CreateEventW(null, .TRUE, .FALSE, null) orelse return 1 };
    saved = .{ .in = 0, .out = 0, .in_page = k.GetConsoleCP(), .out_page = k.GetConsoleOutputCP() };
    if (!ok(k.GetConsoleMode(in, &saved.?.in)) or !ok(k.GetConsoleMode(out, &saved.?.out))) return 1;
    _ = k.SetConsoleOutputCP(65001);
    _ = k.SetConsoleCtrlHandler(&onEvent, .TRUE);
    return 0;
}
pub fn connect(route: *const routing.Route, script: Arg, silent: bool) bool {
    var args: [routing.transport_args]?Arg = undefined;
    const count = route.transport(&args, "ssh", script, silent);
    var line: [32768]u8 = undefined;
    const text = routing.windowsLine(&line, args[0..count]) catch return false;
    var from = pipe(false) orelse return false;
    var to = pipe(true) orelse {
        close(&from.ours);
        close(&from.theirs);
        return false;
    };
    // Never splice text from ssh into the screen of a running program.
    close(&errors);
    if (silent) errors = scratch();
    var quiet = if (silent and errors == null or err == null) nothing() else null;
    const messages = quiet orelse errors orelse err.?;
    if (quiet == null and errors == null) _ = k.SetHandleInformation(messages, 1, 1);
    child = spawn(text, .{ to.theirs.?, from.theirs.?, messages }, false);
    // Our copies would hide the end of the pipes.
    close(&quiet);
    close(&from.theirs);
    close(&to.theirs);
    rx.pipe = from.ours;
    tx.pipe = to.ours;
    if (child == null) hangup();
    return child != null;
}
pub fn hangup() void {
    rx.end();
    tx.end();
    const process = child orelse return;
    if (k.WaitForSingleObject(process, 100) != 0) {
        _ = k.TerminateProcess(process, 255);
        _ = k.WaitForSingleObject(process, 2000);
    }
    close(&child);
}
pub fn diagnostics(buf: []u8) []const u8 {
    var n: DWORD = 0;
    const file = errors orelse return "";
    if (k.SetFilePointer(file, 0, null, 0) == 0) _ = k.ReadFile(file, buf.ptr, @intCast(buf.len), &n, null);
    if (!isConsole(err)) _ = send(err, buf[0..n]);
    return buf[0..n];
}
pub fn reached() []const u8 {
    return "";
}
pub fn exitStatus() u8 {
    var status: DWORD = 255;
    rx.end();
    tx.end();
    if (child) |process| {
        while (k.WaitForSingleObject(process, 100) != 0) if (stopped()) return 255;
        _ = k.GetExitCodeProcess(process, &status);
    }
    finish(false);
    return @truncate(status);
}

// Characters from key events, as UTF-8. ReadFile would lose everything beyond
// ASCII, and block on a lone Shift while output waits.
var typed: [1024]u8 = undefined;
var waiting: usize = 0;
var high: u16 = 0; // first half of a surrogate pair

fn keys(buf: []u8) ?usize {
    while (waiting < typed.len - 4 * 64) {
        var n: DWORD = 0;
        var record: Record = undefined;
        if (!ok(k.GetNumberOfConsoleInputEvents(in, &n))) return null;
        if (n == 0) break;
        if (!ok(k.ReadConsoleInputW(in, &record, 1, &n)) or n == 0) return null;
        if (record.type != 1) continue;
        waiting += character(record.key, typed[waiting..]);
    }
    const n = @min(buf.len, waiting);
    @memcpy(buf[0..n], typed[0..n]);
    waiting -= n;
    @memmove(typed[0..waiting], typed[n..][0..waiting]);
    return n;
}
fn character(key: Key, dest: []u8) usize {
    const alt = 0x12;
    // Releasing Alt delivers a character composed on the number pad.
    if (!ok(key.down) and key.code != alt) return 0;
    // Zero is typed as Ctrl-Space or Ctrl-@. Most keys with zero have no text.
    const ctrl = key.state & 0xc != 0;
    const nul = ok(key.down) and (key.code == 0 or (ctrl and (key.code == ' ' or key.code == '2')));
    if (key.char == 0 and !nul) return 0;
    if (std.unicode.utf16IsHighSurrogate(key.char)) {
        high = key.char;
        return 0;
    }
    const point: u21 = if (std.unicode.utf16IsLowSurrogate(key.char))
        std.unicode.utf16DecodeSurrogatePair(&.{ high, key.char }) catch 0xfffd
    else
        key.char;
    high = 0;
    var used: usize = 0;
    for (0..std.math.clamp(key.repeat, 1, 64)) |_| used += std.unicode.utf8Encode(point, dest[used..]) catch 0;
    return used;
}

// Wait for one handshake byte, or without one for time or a key to pass.
// Ctrl-] cancels only here; a healthy link never steals an application key.
pub fn wait(byte: ?*u8, timeout: i32) ?usize {
    const until = millis() + timeout;
    while (!stopped()) {
        if (byte) |b| {
            if (rx.state == .idle and !rx.read(&first)) return 0;
            rx.settle(false);
            if (rx.state != .pending) {
                b.* = first[0];
                return rx.take() orelse 0;
            }
        }
        const buf = peer.sourceBuf();
        if (raw_mode and buf.len != 0) {
            const n = keys(buf) orelse return cancel();
            peer.sourced(n);
            if (peer.closing) return cancel();
            if (n != 0 and byte == null) return 0;
        }
        const left = until - millis();
        if (left <= 0) return null;
        var timeout_ms: i32 = @intCast(@min(left, 100));
        view.tick(&timeout_ms);
        // Datagrams may find the way back before ssh does.
        if (raw_mode and udp.live()) {
            _ = udp.turn(peer, &timeout_ms);
            if (client.back()) return null;
        }
        idle(byte != null, false, raw_mode and buf.len != 0, @intCast(timeout_ms));
    }
    return null;
}
fn cancel() ?usize {
    quit();
    return null;
}
fn idle(reading: bool, writing: bool, typing: bool, timeout: DWORD) void {
    var handles: [4]HANDLE = undefined;
    var n: DWORD = 0;
    for ([_]bool{ reading, writing, typing, udp.fd != net.none }, [_]HANDLE{ rx.event, tx.event, in, net.event orelse in }) |wanted, handle| if (wanted) {
        handles[n] = handle;
        n += 1;
    };
    if (n == 0) k.Sleep(timeout) else _ = k.WaitForMultipleObjects(n, &handles, .FALSE, timeout);
}

// The console still edits and echoes the line. Enter alone means yes, but only
// if pressed after the question.
pub fn confirm(text: []const u8) bool {
    _ = k.FlushConsoleInputBuffer(in);
    if (!output(text)) return false;
    var line: [256]u16 = undefined;
    var n: DWORD = 0;
    if (ok(k.ReadConsoleW(in, &line, line.len, &n, null)) and n != 0 and !stopped() and
        line[0] != 29 and line[0] != 26 and line[0] != 4) return line[0] == '\r' or line[0] == 'y' or line[0] == 'Y';
    quit(); // Ctrl-C, Ctrl-Z or a closed window: neither shell is wanted
    return false;
}
pub fn write(data: []const u8) bool {
    var rest = data;
    const until = millis() + 120000;
    while (rest.len != 0) {
        if (!tx.write(rest)) return false;
        while (tx.state == .pending) {
            if (stopped() or millis() >= until) {
                tx.cancel(); // the buffer is about to go away
                return false;
            }
            idle(false, true, false, 100);
            tx.settle(false);
        }
        rest = rest[tx.take() orelse return false ..];
    }
    return true;
}

pub fn modes() ?[9]u8 {
    return @splat(0);
}
pub fn nonblock() bool {
    return true;
}
pub fn raw() bool {
    // No line editing, echo, Ctrl-C handling or mouse selection; special keys
    // as the sequences a Unix terminal sends.
    if (!ok(k.SetConsoleMode(in, saved.?.in & ~@as(DWORD, 0x67) | 0x280)) or
        !ok(k.SetConsoleMode(out, saved.?.out | 0xd))) return false;
    raw_mode = true;
    return true;
}
pub fn cooked() void {
    raw_mode = false;
    if (saved) |s| {
        _ = k.SetConsoleMode(in, s.in);
        _ = k.SetConsoleMode(out, s.out);
    }
}
pub fn geometry() ?wire.Window {
    var info: Screen = undefined;
    if (!ok(k.GetConsoleScreenBufferInfo(out, &info))) return null;
    return .{
        .rows = std.math.cast(u16, @as(i32, info.bottom) - info.top + 1) orelse return null,
        .cols = std.math.cast(u16, @as(i32, info.right) - info.left + 1) orelse return null,
        .x = 0,
        .y = 0,
    };
}

pub fn pump(active: bool, limit: i32) Event {
    var timeout = limit;
    const source = peer.sourceBuf();
    var worked = false;
    // Everything that can proceed does so before any wait. The sink comes first:
    // while it is busy, datagrams and their receipts have to wait.
    const sink = peer.sinkBuf();
    if (!active) peer.consumed(sink.len) else if (sink.len != 0) {
        // A console has no readiness signal; a slow one is backpressure.
        var n: DWORD = 0;
        if (!ok(k.WriteFile(out, sink.ptr, @intCast(sink.len), &n, null)) or n == 0) return .failure;
        peer.consumed(n);
        worked = true;
    }
    switch (udp.turn(peer, &timeout)) {
        .ok => {},
        .end => return .end,
        .resize, .invalid => return .invalid,
    }
    const writing = !udp.live();
    const reading = writing or peer.beside;
    if (writing) {
        tx.settle(false);
        if (tx.state == .done or tx.state == .failed) {
            peer.transmitted(tx.take() orelse return .lost);
            worked = true;
        }
        if (tx.state == .idle) {
            const buf = peer.pollTransmit(millis(), &timeout);
            if (buf.len != 0 and !tx.write(buf)) return .lost;
        }
    }
    // A finished read waits in its buffer while a datagram has the sink.
    if (reading and peer.sinkBuf().len == 0) {
        rx.settle(false);
        if (rx.state == .done or rx.state == .failed) {
            var size: wire.Window = undefined;
            switch (peer.received(rx.take() orelse return gone(peer, .lost), &size)) {
                .ok => {},
                .end => return .end,
                .resize, .invalid => return gone(peer, .invalid),
            }
            worked = true;
        }
        if (rx.state == .idle) {
            const buf = peer.receiveBuf();
            if (buf.len == 0) {
                if (!ok(k.PeekNamedPipe(rx.pipe.?, null, 0, null, null, null))) return gone(peer, .lost);
            } else if (!rx.read(buf)) return gone(peer, .lost);
        }
    }
    if (active and source.len != 0) {
        const n = keys(source) orelse return .eof;
        peer.sourced(n);
        worked = worked or n != 0;
    }
    if (peer.sinkBuf().len != 0 or (reading and rx.state == .done) or (writing and tx.state == .done)) worked = true;
    if (worked) return .ok;
    idle(reading and rx.state == .pending, writing and tx.state == .pending, active and source.len != 0, @intCast(@max(0, timeout)));
    return .ok;
}

pub fn finish(drain: bool) void {
    cooked();
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (drain and rx.pipe != null) {
        tx.end();
        const until = millis() + 1500;
        var scrap: [16384]u8 = undefined;
        while (millis() < until) {
            if (rx.state == .idle and !rx.read(&scrap)) break;
            idle(true, false, false, 50);
            rx.settle(false);
            if (rx.state != .pending) _ = rx.take() orelse break;
        }
        rx.end(); // before scrap goes away
    }
    hangup();
    if (saved) |s| {
        _ = k.SetConsoleCP(s.in_page);
        _ = k.SetConsoleOutputCP(s.out_page);
    }
}

// Windows has no exec. Keep the original argument tail, console and handles.
// The child handles interrupts and determines the exit code.
pub fn stock(_: []Arg) u8 {
    if (saved != null) finish(false);
    _ = k.SetConsoleCtrlHandler(&onEvent, .FALSE);
    _ = k.SetConsoleCtrlHandler(&ignore, .TRUE);
    const path = environ.getWindows(L("PATH")) orelse return 127;
    const n = k.SearchPathW(path, L("ssh.exe"), null, program.len, &program, null);
    if (n == 0 or n >= program.len) {
        report("ssh.exe not found on PATH", .always);
        return 127;
    }
    const original = win.peb().ProcessParameters.CommandLine.slice();
    var i: usize = 0;
    var quoted = false;
    while (i < original.len and (quoted or (original[i] != ' ' and original[i] != '\t'))) : (i += 1) {
        if (original[i] == '"') quoted = !quoted;
    }
    const tail = original[i..];
    var line: [32768]u16 = undefined;
    if (tail.len + 4 > line.len) return 126;
    line[0..3].* = .{ 's', 's', 'h' };
    @memcpy(line[3..][0..tail.len], tail);
    line[3 + tail.len] = 0;
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var process: win.PROCESS.INFORMATION = undefined;
    if (!ok(win.kernel32.CreateProcessW(program[0..n :0], line[0 .. 3 + tail.len :0], null, null, .TRUE, .{}, null, null, &startup, &process))) return 126;
    var status: DWORD = 126;
    if (k.WaitForSingleObject(process.hProcess, infinite) == 0) _ = k.GetExitCodeProcess(process.hProcess, &status);
    k.ExitProcess(status); // more than a byte
}
