//! Judges src/screen.zig with two terminals that it does not know. Both use
//! Ghostty's own stream handler. The reference gets every byte. The client gets
//! exact bytes, answers and notices, and must always end up equal.
const std = @import("std");
const vt = @import("ghostty-vt");
const screen = @import("screen");
const mem = std.mem;
const Pair = screen.Pair;
const Own = @FieldType(screen.Model, "terminal"); // from a changed Ghostty
const reasons = @typeInfo(screen.Reason).@"enum".field_names;

pub const std_options: std.Options = .{ .logFn = quiet };
fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

const say = std.debug.print;

fn open(gpa: mem.Allocator, cols: u16, rows: u16) !*Pair {
    const pair = try gpa.create(Pair);
    errdefer gpa.destroy(pair);
    try pair.start(gpa, cols, rows);
    return pair;
}
fn close(gpa: mem.Allocator, pair: *Pair) void {
    pair.stop();
    gpa.destroy(pair);
}
// The states that a patch does not promise to carry.
fn usual(t: anytype) bool {
    const m = &t.modes.values;
    const s = t.screens.active;
    const c = s.charset;
    return s.cursor.hyperlink == null and !(m.insert or m.origin or m.enable_left_and_right_margin or m.alt_screen_legacy or m.alt_screen or m.@"132_column" or
        m.enable_mode_3 or m.reverse_wrap or m.reverse_wrap_extended) and c.gl == .G0 and c.single_shift == null and
        (c.charsets.g0 == .utf8 or c.charsets.g0 == .ascii) and s.protected_mode == .off and t.status_display == .main;
}

const Tally = struct {
    patches: usize = 0,
    repairs: usize = 0,
    restores: usize = 0,
    inexact: usize = 0,
    refused: [reasons.len]usize = @splat(0),
    skipped: u64 = 0,
    patched: u64 = 0,

    fn show(self: *const Tally, name: []const u8) void {
        say("{s}: {d} patches ({d} bytes for {d}), {d} repairs, {d} restores ({d} inexact); refused:", .{ name, self.patches, self.patched, self.skipped, self.repairs, self.restores, self.inexact });
        for (reasons, self.refused) |reason, n| if (n != 0) say(" {s} {d}", .{ reason, n });
        say("\n", .{});
    }
};

// A terminal with everything that is not on the screen counted.
const Judge = struct {
    terminal: vt.Terminal,
    stream: vt.TerminalStream,
    bells: usize = 0,
    asked: usize = 0,

    fn create(gpa: mem.Allocator, cols: u16, rows: u16) !*Judge {
        const self = try gpa.create(Judge);
        self.* = .{ .terminal = try .init(std.Io.failing, gpa, .{ .cols = cols, .rows = rows }), .stream = undefined };
        self.stream = self.terminal.vtStream();
        self.stream.handler.effects.bell = &bell;
        self.stream.handler.effects.xtversion = &version;
        return self;
    }
    fn destroy(self: *Judge, gpa: mem.Allocator) void {
        self.stream.deinit();
        self.terminal.deinit(gpa);
        gpa.destroy(self);
    }
    fn of(handler: anytype) *Judge {
        const stream: *vt.TerminalStream = @alignCast(@fieldParentPtr("handler", handler));
        return @alignCast(@fieldParentPtr("stream", stream));
    }
    fn bell(handler: *vt.TerminalStream.Handler) void {
        of(handler).bells += 1;
    }
    fn version(handler: *vt.TerminalStream.Handler) []const u8 {
        of(handler).asked += 1;
        return "";
    }

    const View = struct { effects: bool = true, wrapped: bool = true, saved: bool = true, primary: bool = true, alternate: bool = true, hold: bool = true, titles: bool = true };
    // One line for each fact, so that a difference explains itself.
    fn dump(t: anytype, w: *std.Io.Writer, view: View) !void {
        const key = t.screens.active_key;
        try w.print("active {t} margins {any}\n", .{ key, t.scrolling_region });
        inline for (@typeInfo(vt.ModePacked).@"struct".field_names) |name| {
            if (comptime mem.startsWith(u8, name, "alt_screen") or mem.eql(u8, name, "save_cursor")) continue;
            const seen = view.hold or comptime !mem.eql(u8, name, "synchronized_output");
            if (seen and @field(t.modes.values, name)) try w.print("mode {s}\n", .{name});
        }
        try w.print("mouse {t} {t} keys {}\n", .{ t.flags.mouse_event, t.flags.mouse_format, t.flags.modify_other_keys_2 });
        // The library passes these on without following them.
        if (view.titles) try w.print("title {s}\n", .{t.title.items});
        if (view.titles and view.effects) try w.print("shift {t}\n", .{t.flags.mouse_shift_capture});
        try w.writeAll("tabs");
        for (0..t.cols) |x| if (t.tabstops.get(x)) try w.print(" {d}", .{x});
        for ([_]@TypeOf(t.screens.active_key){ .primary, .alternate }) |k| {
            const s = t.screens.get(k) orelse continue;
            if (k == .alternate and key != .alternate) continue; // entering clears it
            if (k == .primary and !view.primary or k == .alternate and !view.alternate) continue;
            try w.print("\nscreen {t} keys {any}\n", .{ k, s.kitty_keyboard.flags[0 .. @as(usize, s.kitty_keyboard.idx) + 1] });
            if (view.effects and view.titles and k == .primary) try w.print("history {d}\n", .{s.pages.total_rows - s.pages.rows});
            if (view.saved) if (s.saved_cursor) |c|
                try w.print("saved {d},{d} {x} {} {} {any}\n", .{ c.x, c.y, @as(u128, @bitCast(c.style)), c.pending_wrap, c.origin, sets(c.charset) });
            if (k == key) {
                const c = &s.cursor;
                try w.print("cursor {d},{d} {t} {} pen {x} {any} link {s}\n", .{ c.x, c.y, c.cursor_style, c.pending_wrap, @as(u128, @bitCast(c.style)), sets(s.charset), if (c.hyperlink) |h| h.uri else "" });
            }
            for (0..t.rows) |y| {
                const pin = s.pages.pin(.{ .active = .{ .y = @intCast(y) } }).?;
                const page = pin.node.page();
                const row = page.getRow(pin.y);
                try w.print("{d}{s}:", .{ y, if (view.wrapped and k == .primary and row.wrap) "+" else "" });
                for (page.getCells(row)) |*cell| {
                    if (cell.wide == .spacer_tail) {
                        try w.writeAll("<");
                        continue;
                    }
                    if (!cell.hasText()) {
                        const color: u32 = switch (cell.content_tag) {
                            .bg_color_palette => @bitCast(vt.Style.Color.palette(cell.content.color_palette.data)),
                            .bg_color_rgb => @bitCast(vt.Style.Color.rgb(.{ .r = cell.content.color_rgb.r, .g = cell.content.color_rgb.g, .b = cell.content.color_rgb.b })),
                            else => @bitCast(pin.style(cell).bg_color),
                        };
                        if (color == 0) try w.writeAll("_") else try w.print("_{x}", .{color});
                        continue;
                    }
                    try w.print("{u}", .{cell.codepoint()});
                    if (cell.wide == .wide) try w.writeAll(">");
                    if (cell.hasGrapheme()) for (page.lookupGrapheme(cell).?) |cp| try w.print("+{x}", .{cp});
                    const style: u128 = @bitCast(pin.style(cell));
                    if (style != 0) try w.print("{{{x}}}", .{style});
                    if (cell.hyperlink) if (page.lookupHyperlink(cell)) |id| {
                        const link = page.hyperlink_set.get(page.memory, id);
                        try w.print("[{s}]", .{link.uri.slice(page.memory)});
                    };
                }
                try w.writeAll("\n");
            }
        }
    }
    fn sets(c: anytype) [5]u8 {
        var result: [5]u8 = undefined;
        inline for (.{ "g0", "g1", "g2", "g3" }, 0..) |slot, i| {
            const set = @field(c.charsets, slot);
            result[i] = if (set == .ascii) 0 else @intCast(@backingInt(set));
        }
        result[4] = @intCast(@backingInt(c.gl));
        return result;
    }
};

const Case = struct {
    gpa: mem.Allocator,
    random: std.Random,
    tally: *Tally,
    pair: *Pair,
    client: *Judge,
    reference: *Judge,
    alone: screen.Model, // repairs on the client, without the server
    solo: *Judge,
    ahead: *Judge, // reads what the newest terminal reads
    stream: []const u8,
    fed: usize = 0,
    at: usize = 0,
    view: Judge.View = .{},
    unsure: [2]u64 = @splat(0),
    patched: bool = false, // since the last resize
    // A copy that was painted anew has another scrollback, so a resize puts its
    // cursor elsewhere. The primary screen is not trusted then anyway.
    renewed: bool = false,
    reflowed: bool = false,
    elsewhere: bool = false, // his new terminal has another scrollback
    history: std.ArrayList(u8) = .empty,

    fn note(self: *Case, comptime format: []const u8, args: anytype) void {
        self.history.print(self.gpa, format, args) catch {};
    }
    // Broken UTF-8 before a new character: the reference will only see that it is
    // broken with the next byte, a patch shows it already.
    fn torn(self: *Case) bool {
        for (1..@min(self.at + 1, 4)) |back| {
            const byte = self.stream[self.at - back];
            if (byte >= 0xc0) return (std.unicode.utf8ByteSequenceLength(byte) catch 0) > back;
            if (byte < 0x80) return false;
        }
        return false;
    }
    fn compare(self: *Case, a: *Judge, what: []const u8) !void {
        if (self.torn()) return;
        try self.equal(&self.reference.terminal, &a.terminal, self.view, what);
        // The library also has to know what the user sees.
        if (!self.pair.stale and !self.pair.shown.damaged and !self.reflowed) {
            var view = self.view;
            view.titles = false;
            view.hold = false; // every patch begins and ends a hold itself
            try self.equal(&self.reference.terminal, &self.pair.shown.terminal, view, "copy on the server");
        }
        if (self.view.effects and (a.bells != self.reference.bells or a.asked != self.reference.asked)) {
            say("The {s} rang {d} and asked {d} times instead of {d} and {d}.\n", .{ what, a.bells, a.asked, self.reference.bells, self.reference.asked });
            return error.Different;
        }
    }
    fn equal(self: *Case, a: anytype, b: anytype, wanted: Judge.View, what: []const u8) !void {
        var x: std.Io.Writer.Allocating = .init(self.gpa);
        defer x.deinit();
        var y: std.Io.Writer.Allocating = .init(self.gpa);
        defer y.deinit();
        var view = wanted;
        inline for (.{ "primary", "alternate" }, &self.unsure, 0..) |name, *until, i| {
            // After a resize the client shows anything until it is cleared.
            const known = if (i == 0) !self.pair.newest.blind[0] else self.patched;
            if (known and until.* == std.math.maxInt(u64)) until.* = if (i == 0) self.pair.newest.lost_at else self.at;
            @field(view, name) = self.at >= until.*;
        }
        try Judge.dump(a, &x.writer, view);
        try Judge.dump(b, &y.writer, view);
        if (mem.eql(u8, x.written(), y.written())) return;
        say("\nThe {s} differs at byte {d}.\n", .{ what, self.at });
        var p = mem.splitScalar(u8, x.written(), '\n');
        var q = mem.splitScalar(u8, y.written(), '\n');
        while (true) {
            const l = p.next();
            const r = q.next();
            if (l == null and r == null) break;
            if (!mem.eql(u8, l orelse "", r orelse "")) say("  want {s}\n  got  {s}\n", .{ l orelse "", r orelse "" });
        }
        return error.Different;
    }
    // Exact bytes for everybody.
    fn serve(self: *Case, to: usize) void {
        const bytes = self.stream[self.at..to];
        self.pair.served(bytes);
        self.alone.feed(bytes);
        self.client.stream.nextSlice(bytes);
        self.solo.stream.nextSlice(bytes);
        self.reference.stream.nextSlice(bytes);
        self.at = to;
        self.note("s{d} ", .{to});
    }
    fn answer(self: *Case, bytes: []const u8, position: u64, exact: bool) void {
        self.note("a{d}:'{f}' ", .{ position, std.ascii.hexEscape(bytes, .lower) });
        const to: usize = @intCast(position);
        self.client.stream.nextSlice(bytes);
        self.solo.stream.nextSlice(bytes);
        self.alone.feed(bytes);
        self.reference.stream.nextSlice(self.stream[self.at..to]);
        self.at = to;
        // Repeating a character that was not the last output means nothing.
        const t = &self.reference.terminal;
        const c = &t.screens.active.cursor;
        const left = if (c.pending_wrap) 0 else @min(c.x, 1);
        var cell: [*]const vt.Cell = @ptrCast(c.page_cell);
        cell -= left;
        if (c.x > left and cell[0].wide == .spacer_tail) cell -= 1;
        const last = cell[0].hasText() and cell[0].codepoint() == t.previous_char;
        if (!exact and !last) for ([_]*Judge{ self.client, self.solo, self.reference }) |j| {
            j.terminal.previous_char = null;
        };
    }
    // A patch loses the marks of wrapped lines on the alternate screen. Ghostty
    // looks at them again when it erases there, so all terminals lose them.
    fn unwrap(t: anytype, really: bool) bool {
        var found = false;
        for (0..t.rows) |y| {
            const pin = t.screens.active.pages.pin(.{ .active = .{ .y = @intCast(y) } }).?;
            const row = pin.node.page().getRow(pin.y);
            const last = &pin.node.page().getCells(row)[t.cols - 1];
            found = found or last.wide == .spacer_head;
            if (!really) continue;
            row.wrap = false;
            row.wrap_continuation = false;
            if (last.wide == .spacer_head) last.wide = .narrow;
        }
        return found;
    }
    // What a program left behind on the alternate screen is not carried along
    // while nobody sees it. Its text goes anyway when the next program enters.
    fn forget(self: *Case) void {
        if (self.reference.terminal.screens.active_key == .alternate) return;
        inline for (self.all()) |t| if (t.screens.get(.alternate)) |s| {
            s.saved_cursor = null;
            s.kitty_keyboard = .{};
            s.cursor.style = .{};
            s.manualStyleUpdate() catch unreachable;
        };
    }
    fn all(self: *Case) struct { *vt.Terminal, *vt.Terminal, *vt.Terminal, *vt.Terminal, *Own, *Own, *Own } {
        return .{ &self.client.terminal, &self.solo.terminal, &self.reference.terminal, &self.ahead.terminal, &self.pair.newest.terminal, &self.pair.shown.terminal, &self.alone.terminal };
    }
    fn catchUp(self: *Case) !void {
        const next = self.random.uintAtMost(usize, @min(self.fed - self.at, 4000));
        const before = self.at;
        const got = self.pair.catchUp(self.stream[self.at..][0..next], self.random.boolean());
        self.answer(self.pair.shown.out.items, got.position, got.refused != null or got.position == before);
        if (got.refused) |reason| {
            self.tally.refused[@backingInt(reason)] += 1;
            self.renewed = self.renewed or self.pair.stale;
        } else {
            self.tally.patches += 1;
            self.patched = true;
            if (self.at != before) self.forget();
            if (self.reference.terminal.screens.active_key == .alternate and self.at != before) {
                inline for (self.all()) |t| _ = unwrap(t, true);
            }
            self.tally.patched += self.pair.shown.out.items.len;
            self.tally.skipped += self.at - before;
        }
        try self.compare(self.client, "client");
    }
    fn notice(self: *Case) !void {
        if (!self.alone.calm() or self.gone() or unwrap(&self.reference.terminal, false)) return;
        self.view.wrapped = false; // the notice breaks the mark of a wrapped line
        self.view.effects = false; // an interrupted sequence comes twice
        self.alone.notice("no connection"[0..@min(self.client.terminal.cols, 13)]);
        self.solo.stream.nextSlice(self.alone.out.items);
        self.alone.repair(1);
        self.solo.stream.nextSlice(self.alone.out.items);
        self.note("notice:'{f}' ", .{std.ascii.hexEscape(self.alone.out.items, .lower)});
        self.tally.repairs += 1;
        try self.compare(self.solo, "client that repaired itself");
    }

    // A full line about to wrap, but its last character is erased. No sequence
    // makes that. A skip is refused, a return ignores the wrap.
    fn gone(self: *Case) bool {
        const cursor = &self.reference.terminal.screens.active.cursor;
        const edge = @min(self.reference.terminal.scrolling_region.right, self.reference.terminal.cols - 1);
        return cursor.pending_wrap and ((!cursor.page_cell.hasText() and cursor.page_cell.wide != .spacer_tail) or
            (cursor.x != edge and cursor.x != self.reference.terminal.cols - 1));
    }

    // The user comes back with another terminal.
    fn restore(self: *Case) !void {
        const t = &self.client.terminal;
        if (!usual(&self.pair.newest.terminal)) return;
        const got = try self.pair.restore();
        if (got.refused != null) return;
        const cols, const rows = .{ t.cols, t.rows };
        for ([_]**Judge{ &self.client, &self.solo }) |judge| {
            judge.*.destroy(self.gpa);
            judge.* = try .create(self.gpa, cols, rows);
            judge.*.stream.nextSlice("$ zzh host\r\nReturn to it? [Y/n] y\r\n");
        }
        self.alone.stop();
        try self.alone.start(self.gpa, cols, rows);
        // The byte 9d begins a title only within another, broken sequence.
        const titles = mem.findScalar(u8, self.stream, 0x9d) == null;
        self.view = .{ .effects = false, .hold = false, .titles = titles };
        self.unsure = @splat(0);
        self.answer(self.pair.shown.out.items, got.position, false);
        self.tally.restores += 1;
        self.elsewhere = true;
        self.forget();
        // It says itself that this picture is not exact.
        if (self.pair.stale) {
            self.tally.inexact += 1;
            return error.Done;
        }
        try self.compare(self.client, "restored client");
    }

    fn resize(self: *Case) !void {
        self.serve(self.fed);
        const cols = self.random.intRangeAtMost(u16, 2, 60);
        const rows = self.random.intRangeAtMost(u16, 2, 16);
        self.note("resize {d}x{d} ", .{ cols, rows });
        try self.pair.resize(cols, rows);
        try self.alone.resize(cols, rows);
        self.unsure = @splat(std.math.maxInt(u64));
        self.patched = false;
        self.reflowed = self.renewed;
        for ([_]*Judge{ self.reference, self.ahead, self.client, self.solo }) |judge| {
            try judge.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
            // Keep the character that an accent may still join.
            if ((judge == self.client or judge == self.solo)) judge.terminal.screens.active.clearRows(.{ .active = .{} }, null, false);
        }
    }

    fn run(self: *Case, wild: bool) !void {
        const r = self.random;
        while (self.at < self.stream.len) {
            const piece = @min(self.stream.len - self.fed, if (r.boolean()) r.uintAtMost(usize, 40) else r.uintAtMost(usize, @max(1, self.stream.len / 6)));
            self.pair.feed(self.stream[self.fed..][0..piece]);
            self.ahead.stream.nextSlice(self.stream[self.fed..][0..piece]);
            if (wild) try self.equal(&self.ahead.terminal, &self.pair.newest.terminal, .{ .titles = false }, "newest terminal");
            self.fed += piece;
            self.note("f{d} ", .{self.fed});
            switch (r.uintLessThan(u8, 16)) {
                0...2 => self.serve(self.at + r.uintAtMost(usize, self.fed - self.at)),
                3...8 => try self.catchUp(),
                9 => try self.notice(),
                10 => if (r.uintLessThan(u8, 4) == 0) try self.restore(),
                // Without the same wrapped lines and scrollback a resize moves the cursor
                // elsewhere.
                11 => if (wild and self.view.wrapped and !self.elsewhere and self.unsure[0] <= self.at and r.uintLessThan(u8, 4) == 0) try self.resize(),
                else => {},
            }
            if (self.fed == self.stream.len and r.boolean()) {
                if (r.boolean()) try self.catchUp();
                self.serve(self.fed);
            }
        }
        try self.compare(self.client, "client at the end");
        try self.compare(self.solo, "other client at the end");
        // He gives up while offline.
        if (!usual(&self.reference.terminal)) return;
        try self.alone.quit();
        self.solo.stream.nextSlice(self.alone.out.items);
        const t = &self.solo.terminal;
        var left = t.modes.values;
        left.save_cursor = false;
        left.alt_screen_save_cursor_clear_enter = false; // the screen itself is compared
        if (!std.meta.eql(left, t.modes.default) or t.screens.active_key != .primary or t.screens.active.kitty_keyboard.current().int() != 0 or
            t.flags.mouse_event != .none or !t.screens.active.cursor.style.default() or t.scrolling_region.bottom != t.rows - 1)
        {
            say("quit '{f}'\nleft {any}\n{t} {} {t} {}\n", .{ std.ascii.hexEscape(self.alone.out.items, .lower), left, t.screens.active_key, t.screens.active.kitty_keyboard, t.flags.mouse_event, t.scrolling_region });
            return error.NotQuit;
        }
    }
};

fn case(gpa: mem.Allocator, seed: u64, stream: []u8, cols: u16, rows: u16, wild: bool, tally: *Tally) !void {
    // Here the library does not follow Ghostty: no repetition beyond the screen.
    var next: usize = 0;
    while (mem.findPos(u8, stream, next, "\x1b[")) |i| : (next = i + 2) {
        const digits = stream[i + 2 ..][0 .. mem.findNone(u8, stream[i + 2 ..], "0123456789") orelse break];
        if (stream[i + 2 + digits.len] == 'b' and (std.fmt.parseInt(u32, digits, 10) catch 0) > @as(u32, cols) * rows) @memset(digits, '0');
    }
    var prng: std.Random.DefaultPrng = .init(seed);
    const pair = try open(gpa, cols, rows);
    defer close(gpa, pair);
    var self: Case = .{ .gpa = gpa, .random = prng.random(), .tally = tally, .pair = pair, .client = try .create(gpa, cols, rows), .reference = try .create(gpa, cols, rows), .solo = try .create(gpa, cols, rows), .ahead = try .create(gpa, cols, rows), .alone = undefined, .stream = stream };
    try self.alone.start(gpa, cols, rows);
    defer {
        self.alone.stop();
        for ([_]*Judge{ self.client, self.reference, self.solo, self.ahead }) |judge| judge.destroy(gpa);
        self.history.deinit(gpa);
    }
    self.run(wild) catch |err| switch (err) {
        error.Done => {},
        else => {
            const from = self.at -| 400;
            say("seed {d}, {d}x{d}, position {d} of {d}: {t}\nhistory: {s}\nbytes from {d}: {f}\n", .{ seed, cols, rows, self.at, stream.len, err, self.history.items[self.history.items.len -| 3000..], from, std.ascii.hexEscape(stream[from..@min(stream.len, @max(self.at, self.fed) + 40)], .lower) });
            return err;
        },
    };
}

const Generator = struct {
    out: *std.ArrayList(u8),
    gpa: mem.Allocator,
    r: std.Random,
    printed: bool = false,

    fn print(self: *Generator, comptime format: []const u8, args: anytype) !void {
        try self.out.print(self.gpa, format, args);
    }
    fn n(self: *Generator) u16 {
        return switch (self.r.uintLessThan(u8, 8)) {
            0 => 0,
            1...4 => self.r.uintAtMost(u16, 5),
            5, 6 => self.r.uintAtMost(u16, 40),
            else => self.r.uintAtMost(u16, 200),
        };
    }
    fn text(self: *Generator) !void {
        const samples = [_][]const u8{ "é", "你", "好世界", "한글", "e\u{301}", "a\u{300}\u{323}", "👍🏽", "👨‍👩‍👧", "❤️", "☺︎", "🇩🇪", "─│┌", "▀▄█", "⣿", "\u{e0b0}", "ｱ", "🙂", "\u{ad}", "ก็", "\u{200d}", "→" };
        for (0..self.r.uintAtMost(usize, 12)) |_| {
            if (self.r.uintLessThan(u8, 4) == 0) {
                try self.print("{s}", .{samples[self.r.uintLessThan(usize, samples.len)]});
            } else for (0..self.r.uintAtMost(usize, 9)) |_| try self.out.append(self.gpa, self.r.intRangeAtMost(u8, 0x20, 0x7e));
        }
        try self.out.append(self.gpa, self.r.intRangeAtMost(u8, 0x20, 0x7e));
    }
    fn style(self: *Generator) !void {
        const r = self.r;
        const flags = [_][]const u8{ "", "0", "1", "2", "3", "4", "5", "7", "8", "9", "22", "23", "24", "25", "27", "28", "29", "53", "55", "4:3", "4:2", "4:5", "21", "39", "49", "59", "1;31;44", "97", "100" };
        switch (r.uintLessThan(u8, 6)) {
            0 => try self.print("\x1b[38;2;{d};{d};{d}m", .{ r.int(u8), r.int(u8), r.int(u8) }),
            1 => try self.print("\x1b[48;2;{d};{d};{d}m", .{ r.int(u8), r.int(u8), r.int(u8) }),
            2 => try self.print("\x1b[{d};5;{d}m", .{ @as(u8, if (r.boolean()) 38 else 48), r.int(u8) }),
            3 => try self.print("\x1b[58:2::{d}:{d}:{d}m", .{ r.int(u8), r.int(u8), r.int(u8) }),
            else => try self.print("\x1b[{s}m", .{flags[r.uintLessThan(usize, flags.len)]}),
        }
    }
    fn step(self: *Generator) !void {
        const r = self.r;
        const modes = [_][]const u8{ "?1", "?5", "?6", "?7", "?12", "?25", "?66", "?69", "?1000", "?1002", "?1003", "?1006", "?1015", "?1016", "?9", "?1004", "?1007", "?2004", "?2026", "?2027", "?2031", "?2048", "4", "20", "?1049", "?1049", "?1049", "?1048" };
        const single = "ABCDEFGHIZJKLMPSTX@`adef";
        const rare = [_][]const u8{ "\x1b#8", "\x1b[!p", "\x1bc", "\x1b[?1047h\x1b[2J", "\x1b[?47l", "\x1b[1\"q", "\x1b[?1000s", "\x1b[?1000r", "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\", "\x1bP$qm\x1b\\", "\x1b[6n", "\x1b[?2026$p", "\x1b[c", "\x1b[>q", "\x1b]1337;File=:AA\x07", "\x1b[2;2;3;3;65$x", "\x1b[?7777h", "\x1bN", "\x1b[3J", "\x1b[\x07 q", "\x1b[1\x18", "\x1bP1;1q#0~\x1b\\" };
        switch (r.uintLessThan(u8, 40)) {
            0...13 => {
                try self.text();
                if (r.uintLessThan(u8, 6) == 0) try self.print("\x1b[{d}b", .{self.n()});
            },
            14...18 => try self.style(),
            19, 20 => try self.print("\x1b[{d};{d}H", .{ r.uintAtMost(u8, 14), r.uintAtMost(u8, 45) }),
            21...24 => try self.print("\x1b[{d}{c}", .{ self.n(), single[r.uintLessThan(usize, single.len)] }),
            25 => try self.print("{s}", .{([_][]const u8{ "\r\n", "\n", "\r", "\x08", "\t", "\x1bM", "\x1bD", "\x1bE", "\x07" })[r.uintLessThan(usize, 9)]}),
            26 => try self.print("\x1b[{d};{d}r", .{ r.uintAtMost(u8, 8), r.uintAtMost(u8, 14) }),
            27 => try self.print("\x1b[{d};{d}s", .{ r.uintAtMost(u8, 12), r.uintAtMost(u8, 45) }),
            28...30 => try self.print("\x1b[{s}{c}", .{ modes[r.uintLessThan(usize, modes.len)], @as(u8, if (r.boolean()) 'h' else 'l') }),
            31 => try self.print("\x1b{s}", .{([_][]const u8{ "7", "8", "(0", "(B", ")0", "*A", "n", "o", "=", ">", "H" })[r.uintLessThan(usize, 11)]}),
            32 => try self.out.append(self.gpa, if (r.boolean()) 0x0e else 0x0f),
            33 => try self.print("\x1b[{d} q", .{r.uintAtMost(u8, 6)}),
            34 => try self.print("\x1b]8;{s};http://{d}.example\x1b\\", .{ if (r.boolean()) "" else "id=x", r.uintAtMost(u8, 3) }),
            35 => try self.print("\x1b]8;;\x07", .{}),
            36 => try self.print("\x1b]{d};title {d} ü\x1b\\", .{ r.uintAtMost(u8, 2), r.int(u8) }),
            37 => switch (r.uintLessThan(u8, 4)) {
                0 => try self.print("\x1b[>{d}u", .{r.uintAtMost(u8, 31)}),
                1 => try self.print("\x1b[<{d}u", .{r.uintAtMost(u8, 3)}),
                2 => try self.print("\x1b[={d};{d}u", .{ r.uintAtMost(u8, 31), r.intRangeAtMost(u8, 1, 3) }),
                else => try self.print("\x1b[>4;{d}m", .{r.uintAtMost(u8, 2)}),
            },
            38 => try self.print("\x1b[{d}g", .{([_]u8{ 0, 3 })[r.uintLessThan(usize, 2)]}),
            else => if (r.uintLessThan(u8, 5) == 0) try self.print("{s}", .{rare[r.uintLessThan(usize, rare.len)]}),
        }
    }
};

fn load(gpa: mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    var buf: [4096]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.bufPrint(&buf, "{s}/{s}.rec", .{ dir, name }), gpa, .unlimited);
}
// Without the times.
fn plain(gpa: mem.Allocator, recording: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = recording;
    while (rest.len != 0) {
        const n = mem.readInt(u32, rest[4..8], .big);
        try out.appendSlice(gpa, rest[8..][0..n]);
        rest = rest[8 + n ..];
    }
    return out.items;
}
const programs = [_][]const u8{ "nvim", "nvim-edit", "top", "htop", "less", "plasma", "doom" };

fn property(gpa: mem.Allocator, io: std.Io, dir: []const u8, first: u64, count: u64) !void {
    var tally: Tally = .{};
    var stream: std.ArrayList(u8) = .empty;
    for (first..first + count) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
        var g: Generator = .{ .out = &stream, .gpa = gpa, .r = prng.random() };
        stream.clearRetainingCapacity();
        if (g.r.boolean()) try g.print("\x1b[?1049h", .{});
        for (0..g.r.uintAtMost(usize, 120)) |_| try g.step();
        try case(gpa, seed, stream.items, g.r.intRangeAtMost(u16, 2, 45), g.r.intRangeAtMost(u16, 2, 14), true, &tally);
    }
    tally.show("random streams");
    tally = .{};
    for (first..first + count / 2) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        stream.clearRetainingCapacity();
        for (0..r.uintAtMost(usize, 1500)) |_| try stream.append(gpa, switch (r.uintLessThan(u8, 6)) {
            0 => 0x1b,
            1 => "[]P_^?>;:\\$\" "[r.uintLessThan(usize, 13)],
            2 => r.intRangeAtMost(u8, '0', '9'),
            3 => r.intRangeAtMost(u8, 0x40, 0x7e),
            else => r.int(u8),
        });
        try case(gpa, seed, stream.items, r.intRangeAtMost(u16, 1, 45), r.intRangeAtMost(u16, 1, 14), true, &tally);
    }
    tally.show("arbitrary bytes");
    for (programs) |name| {
        const whole = try plain(gpa, load(gpa, io, dir, name) catch continue);
        const recording = whole[0..@min(whole.len, 700_000)];
        tally = .{};
        for (first..first + @max(1, count / 400)) |seed| try case(gpa, seed, recording, 160, 50, false, &tally);
        tally.show(name);
        tally = .{};
        for (first..first + @max(1, count / 100)) |seed| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            stream.clearRetainingCapacity();
            for (0..4) |_| {
                const from = r.uintLessThan(usize, recording.len);
                try stream.appendSlice(gpa, recording[from..][0..@min(recording.len - from, r.uintAtMost(usize, 8000))]);
            }
            for (0..r.uintAtMost(usize, 30)) |_| stream.items[r.uintLessThan(usize, stream.items.len)] = r.int(u8);
            try case(gpa, seed, stream.items, 160, 50, true, &tally);
        }
        tally.show("  with damage");
    }
}

const Way = enum { exact, compressed, skipping };
const round_trip = 40_000; // microseconds
const header = 11; // of a record in src/wire.zig
const journal = 4 << 20;

const Frame = struct { time: u64, end: usize };
const Film = struct {
    pieces: std.ArrayList(Frame) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    bytes: std.ArrayList(u8) = .empty,

    fn load(gpa: mem.Allocator, recording: []const u8, whole: bool) !Film {
        var self: Film = .{};
        var rest = recording;
        var now: u64 = 0;
        while (rest.len != 0) {
            const wait = mem.readInt(u32, rest[0..4], .big);
            const n = mem.readInt(u32, rest[4..8], .big);
            now += wait;
            // Output without a pause of 5 ms belongs to one picture.
            if (self.pieces.items.len != 0 and wait > 5000) try self.frames.append(gpa, self.pieces.items[self.pieces.items.len - 1]);
            try self.bytes.appendSlice(gpa, rest[8..][0..n]);
            try self.pieces.append(gpa, .{ .time = now, .end = self.bytes.items.len });
            rest = rest[8 + n ..];
        }
        try self.frames.append(gpa, self.pieces.items[self.pieces.items.len - 1]);
        // Animations go on for 20 s, or a full journal would not show.
        const count = self.pieces.items.len;
        const size = self.bytes.items.len;
        const passes = if (whole) 1 else 20_000_000 / now;
        for (1..passes) |pass| {
            try self.bytes.appendSlice(gpa, recording_bytes: {
                try self.bytes.ensureUnusedCapacity(gpa, size);
                break :recording_bytes self.bytes.items[0..size];
            });
            for (0..count) |i| {
                const p = self.pieces.items[i];
                try self.pieces.append(gpa, .{ .time = p.time + pass * now, .end = p.end + pass * size });
                try self.frames.append(gpa, self.pieces.items[self.pieces.items.len - 1]);
            }
        }
        return self;
    }
};

// One direction of a line without loss. The sender keeps it full and queues at
// most one record more, which needs receipts, not a full socket buffer.
fn simulate(gpa: mem.Allocator, film: *const Film, rate: u64, way: Way, tally: *Tally) !struct { sent: u64, shown: f64, age: f64, oldest: f64 } {
    const flying = rate * round_trip / 8 / 1_000_000; // bytes within one round trip
    const pair = try open(gpa, 160, 50);
    defer close(gpa, pair);
    const End = struct { time: u64, position: usize, size: u64 };
    var air: std.ArrayList(End) = .empty;
    defer air.deinit(gpa);
    var arrived: usize = 0;
    var acknowledged: usize = 0;
    var unconfirmed: u64 = 0;
    var line_free: u64 = 0;
    var delay: u64 = 0; // the program waits while the journal is full
    var piece: usize = 0;
    var made: usize = 0;
    var at: usize = 0;
    var receipt: usize = 0;
    var again: usize = 0;
    var held: ?u64 = null; // since when an incomplete frame holds us up
    var patch: std.ArrayList(u8) = .empty;
    defer patch.deinit(gpa);
    var patch_at: usize = 0;
    var sent: u64 = 0;
    var shown: usize = 0; // frames
    var made_at = try gpa.alloc(u64, film.frames.items.len);
    defer gpa.free(made_at);
    var made_frames: usize = 0;
    var updates: usize = 0;
    var age: f64 = 0;
    var oldest: u64 = 0;
    const end = film.pieces.items[film.pieces.items.len - 1].time;
    var now: u64 = 0;
    const tick = 500;
    while (now <= end) : (now += tick) {
        while (piece < film.pieces.items.len and film.pieces.items[piece].time + delay <= now) {
            const next = film.pieces.items[piece];
            if (next.end - receipt > journal) {
                delay += tick;
                break;
            }
            if (way == .skipping) pair.feed(film.bytes.items[made..next.end]);
            made = next.end;
            piece += 1;
            while (made_frames < film.frames.items.len and film.frames.items[made_frames].end <= made) : (made_frames += 1) made_at[made_frames] = now;
        }
        while (arrived < air.items.len and air.items[arrived].time <= now) : (arrived += 1) {
            const before = shown;
            while (shown < made_frames and film.frames.items[shown].end <= air.items[arrived].position) shown += 1;
            if (shown != before) updates += 1;
        }
        while (acknowledged < arrived and air.items[acknowledged].time + round_trip / 2 <= now) : (acknowledged += 1) {
            unconfirmed -= air.items[acknowledged].size;
            receipt = air.items[acknowledged].position;
        }
        while (unconfirmed <= flying) {
            if (patch_at == patch.items.len and way == .skipping and made - at > flying and at >= again) {
                const got = pair.catchUp(film.bytes.items[at..@min(made, at + 65536)], if (held) |since| now - since > 100_000 else false);
                patch.clearRetainingCapacity();
                patch_at = 0;
                try patch.appendSlice(gpa, pair.shown.out.items);
                if (got.refused == null) tally.skipped += got.position - at;
                at = @intCast(got.position);
                if (got.refused) |reason| {
                    tally.refused[@backingInt(reason)] += 1;
                    if (reason == .soon) {
                        held = held orelse now;
                        if (patch.items.len == 0) break;
                    } else again = @intCast(got.again);
                } else {
                    tally.patches += 1;
                    tally.patched += patch.items.len;
                    held = null;
                }
            }
            const patching = patch_at < patch.items.len;
            const source = if (patching) patch.items[patch_at..] else film.bytes.items[at..made];
            const raw = source[0..@min(source.len, 16384)];
            if (raw.len == 0) break;
            var position = at;
            if (patching) {
                patch_at += raw.len;
                // Until all of it is there the user still sees the old picture.
                if (patch_at < patch.items.len) position = receipt;
            } else {
                at += raw.len;
                position = at;
                if (way == .skipping) pair.served(raw);
            }
            var packed_buf: [16384]u8 = undefined;
            const size = header + if (way == .exact) raw.len else @import("block").encode(&packed_buf, raw) orelse raw.len;
            sent += size;
            unconfirmed += size;
            line_free = @max(line_free, now) + size * 8_000_000 / rate;
            try air.append(gpa, .{ .time = line_free + round_trip / 2, .position = position, .size = size });
        }
        const late = if (shown < made_frames) now - made_at[shown] else 0;
        age += @floatFromInt(late);
        oldest = @max(oldest, late);
    }
    const seconds = @as(f64, @floatFromInt(end)) / 1e6;
    return .{ .sent = sent, .shown = @as(f64, @floatFromInt(updates)) / seconds, .age = age * tick / 1e3 / @as(f64, @floatFromInt(end)), .oldest = @as(f64, @floatFromInt(oldest)) / 1e3 };
}

fn clock() u64 {
    var ts: std.posix.system.timespec = undefined;
    _ = std.posix.system.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn measure(gpa: mem.Allocator, io: std.Io, dir: []const u8) !void {
    say("Sequences that stop a skip once, by program:\n", .{});
    for (programs) |name| {
        const all = try plain(gpa, load(gpa, io, dir, name) catch continue);
        const pair = try open(gpa, 160, 50);
        defer close(gpa, pair);
        var count: usize = 0;
        const some = all[0..@min(all.len, 3_000_000)];
        for (some) |*byte| {
            const before = pair.newest.lost_at;
            pair.feed(byte[0..1]);
            if (pair.newest.lost_at != before) count += 1;
        }
        say("{s}, {d} kB: {d}\n", .{ name, some.len / 1000, count });
    }
    say("Age: how long the oldest picture that the user has not seen yet has been waiting.\n", .{});
    say("| program | Mbit/s | way | kB sent | pictures/s | age ms, mean | age ms, max |\n|---|---:|---|---:|---:|---:|---:|\n", .{});
    for (programs) |name| {
        const film: Film = try .load(gpa, load(gpa, io, dir, name) catch continue, name[0] != 'p' and name[0] != 'd');
        var tally: Tally = .{};
        for ([_]u64{ 100_000, 500_000, 2_000_000, 10_000_000 }) |rate| for ([_]Way{ .exact, .compressed, .skipping }) |way| {
            const r = try simulate(gpa, &film, rate, way, &tally);
            say("| {s} | {d} | {t} | {d} | {d:.1} | {d:.0} | {d:.0} |\n", .{ name, @as(f64, @floatFromInt(rate)) / 1e6, way, r.sent / 1000, r.shown, r.age, r.oldest });
        };
        tally.show(name);
    }
    say("\n| program | ms per MB fed | ms per MB served | us per patch, mean | us, max | bytes per patch |\n|---|---:|---:|---:|---:|---:|\n", .{});
    for (programs) |name| {
        const film: Film = try .load(gpa, load(gpa, io, dir, name) catch continue, name[0] != 'p' and name[0] != 'd');
        const all = film.bytes.items;
        var spent: [2]u64 = undefined;
        inline for (&spent, .{ "feed", "served" }) |*time, method| {
            const pair = try open(gpa, 160, 50);
            defer close(gpa, pair);
            const before = clock();
            for (0..3) |_| {
                var rest: []const u8 = all;
                while (rest.len != 0) {
                    const n = @min(rest.len, 16384);
                    @field(Pair, method)(pair, rest[0..n]);
                    rest = rest[n..];
                }
            }
            time.* = clock() - before;
        }
        // One patch for each picture, as on a line that is a little too slow.
        const pair = try open(gpa, 160, 50);
        defer close(gpa, pair);
        var total: u64 = 0;
        var most: u64 = 0;
        var count: u64 = 0;
        var size: u64 = 0;
        var from: usize = 0;
        for (film.frames.items) |frame| {
            pair.feed(all[from..frame.end]);
            from = frame.end;
            const at: usize = @intCast(pair.shown.at);
            const before = clock();
            const got = pair.catchUp(all[at..@min(from, at + 65536)], true);
            const time = clock() - before;
            if (got.refused != null) {
                pair.served(all[@intCast(got.position)..from]);
                continue;
            }
            total += time;
            most = @max(most, time);
            count += 1;
            size += pair.shown.out.items.len;
        }
        const megabytes = @as(f64, @floatFromInt(all.len)) * 3 / 1e6;
        const n = @as(f64, @floatFromInt(@max(count, 1)));
        say("| {s} | {d:.1} | {d:.1} | {d:.0} | {d} | {d:.0} |\n", .{ name, @as(f64, @floatFromInt(spent[0])) / 1e6 / megabytes, @as(f64, @floatFromInt(spent[1])) / 1e6 / megabytes, @as(f64, @floatFromInt(total)) / 1e3 / n, most / 1000, @as(f64, @floatFromInt(size)) / n });
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const gpa = std.heap.smp_allocator;
    if (args.len < 3) return error.Usage;
    const first = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1;
    const count = if (args.len > 4) try std.fmt.parseInt(u64, args[4], 10) else 2000;
    if (mem.eql(u8, args[1], "property")) try property(gpa, init.io, args[2], first, count) else if (mem.eql(u8, args[1], "measure")) try measure(gpa, init.io, args[2]) else return error.Usage;
}
