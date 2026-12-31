//! Skips outdated output. One terminal reads all PTY output, another only what
//! the user's terminal was given. A patch paints the difference between two.
//!
//! The shown terminal executes every patch before it leaves, and both must then
//! be equal. That check replaces knowledge about rare cases: they are refused.
const std = @import("std");
const ghostty = @import("ghostty-vt");
const mem = std.mem;
const meta = std.meta;
const Action = ghostty.StreamAction;
const Terminal = ghostty.Terminal;
const Screen = ghostty.Screen;
const Style = ghostty.Style;
const Cell = ghostty.Cell;
const esc = 0x1b;
const longest = 65536; // of a sequence that we keep

/// Why there is no patch. The order is part of the companion's protocol.
pub const Reason = enum(u8) {
    /// The output stopped at an awkward point. Ask again after more of it.
    soon,
    /// Only exact bytes do what the program asked for, up to `again`.
    exact,
};

/// Every answer comes with bytes in `out`. The user's terminal must get them
/// next, whatever the answer says. Then exact output continues at `position`.
pub const Answer = struct {
    position: u64,
    refused: ?Reason = null,
    again: u64 = 0,
};

// Ghostty's own handler does the work. This one notes what a repaint would lose.
const Handler = struct {
    inner: ghostty.TerminalStream.Handler,
    saw: struct {
        anything: bool = false,
        verbatim: bool = false,
        lost: bool = false,
        image: bool = false,
        cleared: bool = false,
    } = .{},
    /// After so many more lines nothing unknown is left on the primary screen.
    lines: usize = 0,

    pub fn deinit(self: *Handler) void {
        self.inner.deinit();
    }
    pub fn vtPrintAscii(self: *Handler, bytes: []const u8) void {
        self.saw.anything = true;
        self.inner.vtPrintAscii(bytes);
    }
    pub fn vt(self: *Handler, comptime action: Action.Tag, value: Action.Value(action)) void {
        // A new Ghostty has to be looked through for actions like these.
        comptime std.debug.assert(@typeInfo(Action.Tag).@"enum".field_names.len == 109);
        const t = self.inner.terminal;
        const screens = &t.screens;
        const cursor = &screens.active.cursor;
        self.saw.anything = true;
        switch (action) {
            // OSC. Model.finish decides about them by number.
            .window_title, .report_pwd, .show_desktop_notification, .progress_report, .program_status => {},
            .clipboard_contents, .kitty_clipboard, .kitty_dnd, .mouse_shape, .mouse_shape_reset => {},
            .color_operation, .kitty_color_report, .semantic_prompt, .osc_unknown => {},

            // Independent of the screen: sent as they are.
            .bell, .title_push, .title_pop, .xtversion, .device_attributes, .size_report, .mouse_shift_capture => self.saw.verbatim = true,
            .modify_key_format => {
                self.inner.vt(action, value);
                self.saw.verbatim = true;
            },
            .device_status => switch (value.request) {
                .operating_status, .color_scheme => self.saw.verbatim = true,
                else => self.saw.lost = true,
            },
            .erase_display_scrollback => if (screens.active_key == .primary) {
                self.saw.verbatim = true;
            } else {
                self.saw.lost = true;
            },

            // The answer depends on the moment, or only the user's terminal understands.
            .enquiry, .request_mode, .request_mode_unknown, .request_xt_checksum => self.saw.lost = true,
            .kitty_keyboard_query, .modify_key_query, .resize_window, .xt_checksum_extension => self.saw.lost = true,
            .dcs_put, .dcs_unhook, .apc_start, .apc_put, .apc_put_slice, .apc_end => self.saw.lost = true,
            .dcs_hook => {
                self.saw.lost = true;
                self.saw.image = value.final == 'q' and value.intermediates.len == 0;
            },
            // Beyond a full screen it would take long, and terminals have limits
            // that we do not know. This much puts the cursor in its place.
            .print_repeat => {
                const cols: usize = t.cols;
                const long = value > cols * t.rows;
                self.saw.lost = long;
                self.saw.image = long;
                self.inner.vt(action, if (long) (t.rows - cursor.y + 1) * cols + value % cols else value);
            },
            .linefeed => {
                if (screens.active_key == .primary and cursor.y == t.rows - 1 and t.scrolling_region.top == 0 and t.scrolling_region.bottom == cursor.y) self.lines -|= 1;
                self.inner.vt(action, value);
            },
            // Nobody can stand there and be about to wrap.
            .save_cursor => {
                self.saw.lost = cursor.pending_wrap;
                self.inner.vt(action, value);
            },
            .save_mode, .soft_reset, .full_reset => {
                self.inner.vt(action, value);
                self.saw.lost = true;
                self.saw.cleared = action == .full_reset;
            },
            .erase_display_complete, .erase_display_scroll_complete => {
                // Several terminals first move the primary screen into the scrollback.
                const primary = screens.active_key == .primary;
                self.saw.lost = primary;
                self.saw.cleared = !primary or (cursor.x == 0 and cursor.y == 0);
                self.inner.vt(action, value);
            },
            .set_mode => {
                self.saw.cleared = value.mode == .alt_screen_save_cursor_clear_enter;
                self.saw.lost = self.saw.cleared and cursor.pending_wrap;
                self.inner.vt(action, value);
            },
            else => self.inner.vt(action, value),
        }
    }
};
const Stream = ghostty.Stream(Handler);

const Row = struct {
    page: *ghostty.Page,
    head: *ghostty.page.Row,
    cells: []Cell,

    fn of(screen: *const Screen, y: usize) Row {
        const pin = screen.pages.getTopLeft(.active).down(y).?;
        const page = pin.node.page();
        const head = page.getRow(pin.y);
        return .{ .page = page, .head = head, .cells = page.getCells(head) };
    }
    fn style(self: Row, cell: *const Cell) Style {
        return if (cell.style_id == 0) .{} else self.page.styles.get(self.page.memory, cell.style_id).*;
    }
    // An empty cell shows nothing but its background.
    fn background(self: Row, cell: *const Cell) Style {
        const rgb = cell.content.color_rgb;
        return .{ .bg_color = switch (cell.content_tag) {
            .bg_color_palette => .palette(cell.content.color_palette.data),
            .bg_color_rgb => .rgb(.{ .r = rgb.r, .g = rgb.g, .b = rgb.b }),
            else => self.style(cell).bg_color,
        } };
    }
    fn link(self: Row, cell: *const Cell) Link {
        const id = self.page.lookupHyperlink(cell) orelse return .{};
        const entry = self.page.hyperlink_set.get(self.page.memory, id);
        return .{ .uri = entry.uri.slice(self.page.memory), .id = switch (entry.id) {
            .explicit => |s| s.slice(self.page.memory),
            .implicit => "",
        } };
    }
    fn accents(self: Row, cell: *const Cell) []const u21 {
        return if (cell.hasGrapheme()) self.page.lookupGrapheme(cell) orelse &.{} else &.{};
    }

    fn sameCell(a: Row, b: Row, x: usize) bool {
        const p = &a.cells[x];
        const q = &b.cells[x];
        if (p.style_id == 0 and @as(u64, @bitCast(p.*)) == @as(u64, @bitCast(q.*)) and !p.hyperlink and !p.hasGrapheme()) return true;
        if ((p.wide == .spacer_tail) != (q.wide == .spacer_tail)) return false;
        if (p.wide == .spacer_tail) return true; // the wide half speaks for both
        if (!p.hasText()) return !q.hasText() and a.background(p).eql(b.background(q));
        return q.hasText() and p.codepoint() == q.codepoint() and (p.wide == .wide) == (q.wide == .wide) and
            a.style(p).eql(b.style(q)) and mem.eql(u21, a.accents(p), b.accents(q)) and a.link(p).eql(b.link(q));
    }
    fn same(a: Row, b: Row) bool {
        for (0..a.cells.len) |x| if (!a.sameCell(b, x)) return false;
        return true;
    }
};
const Link = struct {
    uri: []const u8 = "",
    id: []const u8 = "",

    fn eql(a: Link, b: Link) bool {
        return mem.eql(u8, a.uri, b.uri) and mem.eql(u8, a.id, b.id);
    }
};

fn sameScreen(a: *const Screen, b: *const Screen, primary: bool) bool {
    if (a == b) return true;
    if (!sameSaved(a, b) or !meta.eql(a.kitty_keyboard, b.kitty_keyboard)) return false;
    for (0..a.pages.rows) |y| {
        const p: Row = .of(a, y);
        const q: Row = .of(b, y);
        if (!p.same(q) or (primary and p.head.wrap != q.head.wrap)) return false;
    }
    return true;
}
fn sameSaved(a: *const Screen, b: *const Screen) bool {
    const x = a.saved_cursor orelse return b.saved_cursor == null;
    const y = b.saved_cursor orelse return false;
    return x.x == y.x and x.y == y.y and x.style.eql(y.style) and x.pending_wrap == y.pending_wrap and
        x.origin == y.origin and plainSet(x.charset) == plainSet(y.charset) and meta.eql(sets(x.charset), sets(y.charset));
}
// What designates the character sets G1 to G3. G0 is plain when we paint.
fn sets(c: @FieldType(Screen, "charset")) [9]u8 {
    var result = "\x1b)B\x1b*B\x1b+B".*;
    for ([_]ghostty.Charset{ c.charsets.g1, c.charsets.g2, c.charsets.g3 }, 0..) |set, i| {
        if (set == .dec_special) result[i * 3 + 2] = '0';
        if (set == .british) result[i * 3 + 2] = 'A';
    }
    return result;
}
fn plainSet(c: @FieldType(Screen, "charset")) bool {
    return c.gl == .G0 and c.single_shift == null and (c.charsets.g0 == .utf8 or c.charsets.g0 == .ascii);
}

const Bits = @Int(.unsigned, @bitSizeOf(ghostty.ModePacked));
const mode_tags = blk: {
    const values = @typeInfo(ghostty.Mode).@"enum".field_values;
    var result: [values.len]ghostty.modes.ModeTag = undefined;
    for (values, &result) |value, *tag| tag.* = @bitCast(@as(u16, value));
    break :blk result;
};
fn modeBits(comptime names: []const []const u8) Bits {
    var set: ghostty.ModePacked = @bitCast(@as(Bits, 0));
    for (names) |name| @field(set, name) = true;
    return @bitCast(set);
}
const mouse = modeBits(&.{ "mouse_event_x10", "mouse_event_normal", "mouse_event_button", "mouse_event_any", "mouse_format_utf8", "mouse_format_sgr", "mouse_format_urxvt", "mouse_format_sgr_pixels" });
// Model.neutral ends the first three, the rest says how we got here.
const passing = modeBits(&.{ "insert", "origin", "enable_left_and_right_margin", "alt_screen_legacy", "alt_screen", "132_column", "enable_mode_3" });
// Programs leave these soon. A patch and a notice wait for that.
const awkward = passing | modeBits(&.{ "reverse_wrap", "reverse_wrap_extended" });
// Steps of their own.
const separate = passing | modeBits(&.{ "alt_screen_save_cursor_clear_enter", "save_cursor", "cursor_blinking", "synchronized_output", "keypad_keys", "wraparound" });

fn plain(t: *const Terminal) bool {
    const s = t.screens.active;
    return @as(Bits, @bitCast(t.modes.values)) & awkward == 0 and plainSet(s.charset) and
        s.cursor.hyperlink == null and s.protected_mode == .off and t.status_display == .main;
}

/// A terminal that reads output, and a pen to change it. Used alone it is the
/// client's copy of the user's terminal. The stream points into it: do not move.
pub const Model = struct {
    gpa: mem.Allocator,
    terminal: Terminal,
    stream: Stream,
    broken: bool = false,

    // All output so far. Everything before `base` is complete, `pending` is the
    // start of a sequence or of a character after it.
    at: u64 = 0,
    base: u64 = 0,
    open: bool = false,
    pending: std.ArrayList(u8) = .empty,
    /// The last thing that a repaint would lose ended here.
    lost_at: u64 = 0,
    /// By screen: it may show what Ghostty did not draw.
    blind: [2]bool = @splat(false),
    /// What a patch repeats, all of it between two positions.
    verbatim: std.ArrayList(u8) = .empty,
    verbatim_from: u64 = 0,
    verbatim_to: u64 = 0,
    /// The last title, directory, foreground, background and cursor color.
    settings: [5]std.ArrayList(u8) = @splat(.empty),

    /// The bytes of the last answer. The terminal has executed `done` of them.
    out: std.ArrayList(u8) = .empty,
    done: usize = 0,
    /// Nobody knows what the rows show.
    damaged: bool = false,
    pen: Style = .{},
    link: Link = .{},
    row: usize = none,
    col: usize = none,
    joins: bool = false, // mode 2027 is on
    near: bool = false, // only move relative to the cursor
    wraps: bool = false, // the next character begins the next row by itself
    const none = 1 << 20;

    pub fn start(self: *Model, gpa: mem.Allocator, cols: u16, rows: u16) !void {
        self.* = .{
            .gpa = gpa,
            .stream = undefined,
            // Zero would disable the scrollback and with it the check for scrolling.
            .terminal = try .init(std.Io.failing, gpa, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = 1 }),
        };
        self.stream = .init(.{ .handler = .{ .inner = .init(&self.terminal) } });
    }
    pub fn stop(self: *Model) void {
        self.stream.deinit();
        self.terminal.deinit(self.gpa);
        for ([_]*std.ArrayList(u8){ &self.pending, &self.verbatim, &self.out }) |list| list.deinit(self.gpa);
        for (&self.settings) |*list| list.deinit(self.gpa);
    }
    pub fn resize(self: *Model, cols: u16, rows: u16) !void {
        try self.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
    }

    /// Output in any pieces.
    pub fn feed(self: *Model, input: []const u8) void {
        const h = &self.stream.handler;
        var rest = input;
        while (rest.len != 0) {
            // One run of text or one sequence, which may have begun earlier.
            const text = !self.open and rest[0] != esc;
            if (!self.open) h.saw = .{};
            if (!self.open and !text) self.pending.clearRetainingCapacity();
            const top = self.terminal.screens.get(.primary).?.pages.getTopLeft(.active);
            const serial = top.node.serial;
            var n: usize = 0;
            if (text) {
                n = mem.findScalar(u8, rest, esc) orelse rest.len;
                self.run(rest[0..n]);
            } else while (n < rest.len) {
                self.stream.next(rest[n]);
                n += 1;
                if (self.stream.ground()) break;
            }
            const piece = rest[0..n];
            rest = rest[n..];
            self.at += n;
            // The first visible line moves when a line enters the scrollback.
            const now = self.terminal.screens.get(.primary).?.pages.getTopLeft(.active);
            if (top.node != now.node or serial != now.node.serial or top.y != now.y) h.saw.lost = true;
            self.open = !text and !self.stream.ground();
            if (text and h.saw.verbatim) for (piece) |byte| if (byte == 7) self.repeat("\x07", n);
            if (self.stream.ground()) {
                const whole = self.pending.items.len == 0;
                if (!whole) self.append(&self.pending, piece);
                if (!text) self.finish(if (whole) piece else self.pending.items);
                self.base = self.at;
                self.pending.clearRetainingCapacity();
            } else {
                // An incomplete character may be older than this piece.
                const lead = for (1..n + 1) |back| {
                    if (text and piece[n - back] >= 0xc0) break n - back;
                } else null;
                if (lead) |i| {
                    self.base = self.at - (n - i);
                    self.pending.clearRetainingCapacity();
                }
                self.append(&self.pending, piece[lead orelse 0 ..]);
            }
            if (h.lines == 0) self.blind[0] = false;
            if (h.saw.lost) self.lost_at = self.at;
        }
    }
    noinline fn run(self: *Model, bytes: []const u8) void {
        self.stream.nextSlice(bytes);
    }
    fn append(self: *Model, list: *std.ArrayList(u8), bytes: []const u8) void {
        const room = if (list == &self.out) bytes.len else longest - list.items.len;
        list.appendSlice(self.gpa, bytes[0..@min(room, bytes.len)]) catch {
            self.broken = true;
        };
    }
    fn repeat(self: *Model, raw: []const u8, length: usize) void {
        if (self.verbatim.items.len == 0) self.verbatim_from = self.at - length;
        self.verbatim_to = self.at;
        self.append(&self.verbatim, raw);
        if (self.verbatim.items.len == longest) self.stream.handler.saw.lost = true;
    }

    // One complete sequence has been handled.
    fn finish(self: *Model, raw: []const u8) void {
        const h = &self.stream.handler;
        // One sequence broke off another. Who knows what terminals make of that.
        const inner = mem.findScalarPos(u8, raw, 1, esc) orelse raw.len;
        h.saw.lost = h.saw.lost or !(inner == raw.len or mem.eql(u8, raw[inner..], "\x1b\\"));
        if (raw[1] == ']') {
            const digits = mem.findNone(u8, raw[2..], "0123456789") orelse raw.len - 2;
            const number = std.fmt.parseInt(u16, raw[2..][0..digits], 10) catch 0;
            switch (number) {
                8 => {},
                0...2, 4, 5, 7, 9...19, 22, 52, 99, 104...119, 777 => {
                    h.saw.verbatim = true;
                    const slot: ?usize = switch (number % 100) {
                        0, 2 => 0,
                        7 => 1,
                        10...12 => |i| i - 8,
                        else => null,
                    };
                    if (slot) |i| if (raw.len < 4096 and mem.findScalar(u8, raw, '?') == null) {
                        self.settings[i].clearRetainingCapacity();
                        self.append(&self.settings[i], raw);
                    };
                },
                else => {
                    h.saw.lost = true;
                    // At the start of a prompt some terminals begin a new line.
                    h.saw.image = number == 66 or (number == 1337 and mem.find(u8, raw, "File=") != null) or
                        (number == 133 and raw.len > 6 and mem.findScalar(u8, "ANL", raw[6]) != null and self.terminal.screens.active.cursor.x != 0);
                },
            }
        } else if (!h.saw.anything or mem.findAny(u8, raw, "\x90\x98\x9d\x9e\x9f") != null) {
            // Ghostty ignored it, or a string that began within. Others may not.
            h.saw.lost = true;
            h.saw.image = raw[1] == '[' and mem.findScalar(u8, raw, '$') != null;
        } else if (raw[1] == '_') h.saw.image = mem.find(u8, raw, "a=q") == null and mem.find(u8, raw, "a=d") == null;
        if (raw[1] == 'c') for (&self.settings) |*list| list.clearRetainingCapacity();
        const blind = &self.blind[@backingInt(self.terminal.screens.active_key)];
        if (h.saw.cleared and blind.*) {
            // The user's terminal has to get here before we may skip.
            blind.* = false;
            h.saw.lost = true;
        }
        blind.* = blind.* or h.saw.image;
        if (h.saw.image) self.unknown();
        if (h.saw.verbatim) self.repeat(raw, raw.len);
    }

    // The cursor may be up to a screen higher or lower than we think.
    fn unknown(self: *Model) void {
        self.stream.handler.lines = 2 * @as(usize, self.terminal.rows);
    }

    /// May a notice be drawn? Also within a sequence: it is cancelled and begun
    /// again. Not if a part of it has acted, or if tmux would not cancel it.
    pub fn calm(self: *const Model) bool {
        const raw = self.pending.items;
        const t = &self.terminal;
        for (raw) |byte| if (byte < 0x20 and byte != esc) return false;
        return plain(t) and !mem.startsWith(u8, raw, "\x1bP") and (raw.len == 0 or (self.open and raw.len < longest)) and
            t.rows > 1 and t.scrolling_region.top == 0 and t.scrolling_region.bottom == t.rows - 1;
    }
    // These four leave the model as it is: that is what the user will see.
    /// `out` writes a notice above the cursor, or below it in the first row. All
    /// moves are relative: we need not know where our text began on the screen.
    pub fn notice(self: *Model, text: []const u8) void {
        const hold = self.interrupt();
        self.reset();
        const y = self.terminal.screens.active.cursor.y;
        // In the last row of the screen this makes room.
        if (y == 0 and self.terminal.screens.active_key == .primary) self.put("\n\x1b[A");
        self.go(if (y == 0) 1 else y - 1, 0);
        self.put("\x1b[7m");
        self.put(text);
        self.put("\x1b[m\x1b[K");
        self.col = none;
        self.proceed(&self.terminal, hold);
    }
    /// `out` paints that row again, or several above the cursor.
    pub fn repair(self: *Model, count: usize) void {
        const hold = self.interrupt();
        self.reset();
        const s = self.terminal.screens.active;
        const y: usize = s.cursor.y;
        // Below the cursor if that is in the first row, above it otherwise.
        const from = if (y == 0) 1 else y -| count;
        const to = if (y == 0) @min(1 + count, self.terminal.rows) else y;
        for (from..to) |row| self.paintRow(row, .of(s, row), null);
        self.proceed(&self.terminal, hold);
    }
    /// `out` paints everything, after somebody else has used the screen. On the
    /// primary screen what is there moves into the scrollback.
    pub fn redraw(self: *Model) void {
        const hold = self.interrupt();
        if (self.terminal.screens.active_key == .primary) self.clear();
        self.near = false;
        self.reset();
        const s = self.terminal.screens.active;
        for (0..self.terminal.rows) |y| self.paintRow(y, .of(s, y), null);
        self.proceed(&self.terminal, hold);
    }
    /// `out` switches off what the program has switched on, for a user who quits
    /// while offline. Call this last.
    pub fn quit(self: *Model) !void {
        _ = self.interrupt();
        if (self.terminal.screens.active_key == .alternate) {
            self.put("\x1b[<8u\x1b[=0u\x1b[?1049l");
            self.execute();
        }
        var usual: Model = undefined;
        try usual.start(self.gpa, self.terminal.cols, self.terminal.rows);
        defer usual.stop();
        const c = &self.terminal.screens.active.cursor;
        // Margins send the cursor home. The program needs its slot no more.
        if (!self.calm()) self.put("\x1b7\x1b[?69l\x1b[r\x1b8");
        if (self.terminal.modes.get(.origin)) self.put("\x1b[?6l");
        self.reset();
        usual.terminal.setCursorPos(c.y + 1, c.x + 1);
        self.keys(usual.terminal.screens.active, self.terminal.screens.active);
        self.modes(&usual.terminal);
        for (self.settings[2..], 110..) |*color, number| {
            if (color.items.len > 4 and color.items[4] == ';') self.print("\x1b]{d}\x1b\\", .{number});
        }
        self.proceed(&usual.terminal, false);
    }
    fn interrupt(self: *Model) bool {
        self.begin();
        if (self.pending.items.len != 0) self.put("\x18\x1b\\");
        const hold = self.terminal.modes.get(.synchronized_output);
        if (hold) self.put("\x1b[?2026l");
        self.near = true;
        return hold;
    }
    fn proceed(self: *Model, want: *const Terminal, hold: bool) void {
        self.cursor(want);
        self.near = false;
        if (hold) self.put("\x1b[?2026h");
        if (want == &self.terminal) self.put(self.pending.items);
    }

    // Output.
    fn begin(self: *Model) void {
        self.out.clearRetainingCapacity();
        self.done = 0;
    }
    fn put(self: *Model, bytes: []const u8) void {
        self.append(&self.out, bytes);
    }
    fn print(self: *Model, comptime format: []const u8, args: anytype) void {
        var buf: [64]u8 = undefined;
        self.put(std.fmt.bufPrint(&buf, format, args) catch unreachable);
    }
    // Later steps look at what the earlier ones really did.
    fn execute(self: *Model) void {
        self.run(self.out.items[self.done..]);
        self.done = self.out.items.len;
    }
    fn go(self: *Model, y: usize, x: usize) void {
        const wrapped = self.wraps and y == self.row + 1 and x == 0;
        if (self.near and self.row != y) {
            self.print("\x1b[{d}{c}", .{ @max(y, self.row) - @min(y, self.row), @as(u8, if (y < self.row) 'A' else 'B') });
            self.row = y;
            self.col = none;
        }
        if (!wrapped and self.row == y and self.col != x) self.print("\x1b[{d}G", .{x + 1});
        if (!wrapped and self.row != y) self.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
        self.wraps = false;
        self.row = y;
        self.col = x;
    }
    // The second part sends the cursor home.
    const soft = "\x1b[m\x1b]8;;\x1b\\\x1b(B\x0f\x1b[4l\x1b[?7h";
    const neutral = soft ++ "\x1b[?6l\x1b[?69l\x1b[r";
    fn reset(self: *Model) void {
        self.put(if (self.near) soft else neutral);
        self.pen = .{};
        self.link = .{};
        self.row = if (self.near) self.terminal.screens.active.cursor.y else none;
        self.col = none;
        self.joins = self.terminal.modes.get(.grapheme_cluster);
    }

    // What is there moves into the scrollback.
    fn clear(self: *Model) void {
        self.put(neutral ++ "\x1b[999H");
        for (0..self.terminal.rows) |_| self.put("\n");
    }
    // Everything that differs from `want`, or from an empty terminal.
    fn paint(self: *Model, want: *Terminal, empty: bool) void {
        const have = &self.terminal;
        const primary = want.screens.get(.primary).?;
        const old = have.screens.get(.primary).?;
        self.reset();
        const designate = sets(want.screens.active.charset);
        if (!meta.eql(designate, sets(have.screens.active.charset))) self.put(&designate);
        if (want.screens.active == primary or !sameScreen(primary, old, true)) {
            if (have.screens.active_key == .alternate) {
                self.keys(want.screens.get(.alternate) orelse primary, have.screens.active);
                self.put("\x1b[?1049l");
                self.execute();
                self.reset();
            }
            self.cells(primary, old, empty);
            self.keys(primary, old);
            self.save(primary, old);
        }
        if (want.screens.active != primary) {
            if (have.screens.active_key == .primary) {
                // Entering saves the cursor again. Stand where it was saved.
                self.shape(want, primary);
                if (primary.saved_cursor) |c| self.stand(c.y, c.x, c.style);
                self.put("\x1b[?1049h");
                self.execute();
                self.reset();
            }
            if (!self.damaged) self.scroll(want.screens.active, have.screens.active);
            self.cells(want.screens.active, have.screens.active, false);
            self.keys(want.screens.active, have.screens.active);
            self.save(want.screens.active, have.screens.active);
        }
        self.modes(want);
        self.row = none;
        self.cursor(want);
        self.damaged = false;
        self.execute();
    }

    // Moving rows is much shorter than painting them. Not on the primary screen,
    // where they might reach the scrollback.
    fn scroll(self: *Model, new: *const Screen, old: *const Screen) void {
        var best: usize = 2;
        var move: struct { usize, usize, usize, u8 } = undefined;
        for (1..new.pages.rows) |by| for ("ST") |final| {
            var top: usize = 0;
            var count: usize = 0;
            for (0..new.pages.rows - by) |y| {
                const to, const from = if (final == 'S') .{ y, y + by } else .{ y + by, y };
                const row: Row = .of(new, to);
                if (!row.same(.of(old, from)) or row.same(.of(old, to))) continue;
                if (count == 0) top = y;
                count += 1;
                if (count <= best) continue;
                best = count;
                move = .{ top + 1, y + by + 1, by, final };
            }
        };
        if (best == 2) return;
        self.print("\x1b[{d};{d}r\x1b[{d}{c}\x1b[r", move);
        self.row = none;
        self.execute();
    }
    fn cells(self: *Model, new: *const Screen, old: *const Screen, wrapping: bool) void {
        for (0..new.pages.rows) |y| {
            const a: Row = .of(new, y);
            const b: ?Row = if (self.damaged) null else .of(old, y);
            if (b == null or !a.same(b.?)) self.paintRow(y, a, b);
            // Let the terminal wrap by itself, and the line stays one line.
            const last = a.cells.len - 1;
            self.wraps = wrapping and a.head.wrap and self.row == y and
                (self.col > last or (self.col == last and a.cells[last].wide == .spacer_head));
        }
    }
    fn paintRow(self: *Model, y: usize, a: Row, b: ?Row) void {
        var x: usize = 0;
        while (x < a.cells.len) {
            const cell = &a.cells[x];
            const next = x + @as(usize, if (cell.wide == .wide) 2 else 1);
            if (b != null and a.sameCell(b.?, x)) {
                // Repeating a few equal characters is shorter than moving.
                const near = for (x + 1..@min(x + 4, a.cells.len)) |i| {
                    if (!a.sameCell(b.?, i)) break true;
                } else false;
                if (near and self.row == y and self.col == x and cell.hasText() and safe(cell) and a.style(cell).eql(self.pen)) self.draw(a, x);
                x = next;
            } else if (cell.hasText()) {
                self.go(y, x);
                self.draw(a, x);
                x = next;
            } else if (cell.wide == .spacer_tail) x = next else {
                const style = a.background(cell);
                var end = x + 1;
                while (end < a.cells.len and !a.cells[end].hasText() and a.cells[end].wide != .spacer_tail and
                    a.background(&a.cells[end]).eql(style) and (b == null or !a.sameCell(b.?, end))) end += 1;
                self.wraps = false;
                self.go(y, x);
                self.hyper(.{});
                self.sgr(style);
                self.print("\x1b[{d}X", .{end - x});
                x = end;
            }
        }
    }
    fn draw(self: *Model, row: Row, x: usize) void {
        const cell = &row.cells[x];
        self.hyper(row.link(cell));
        self.sgr(row.style(cell));
        // Mode 2027 joins characters. Draw each cell as it was made.
        const accents = row.accents(cell);
        const width = ghostty.unicode.codepointWidth;
        var joined = accents.len != 0 and (cell.wide == .wide) != (width(cell.codepoint()) == 2);
        for (accents) |cp| joined = joined or width(cp) != 0;
        const other = !safe(cell) and joined != self.joins;
        if (other) self.put(if (joined) "\x1b[?2027h" else "\x1b[?2027l");
        self.character(cell.codepoint());
        for (accents) |cp| self.character(cp);
        if (other) self.put(if (joined) "\x1b[?2027l" else "\x1b[?2027h");
        self.col = x + 1 + @intFromBool(cell.wide == .wide);
        if (!safe(cell)) self.col = none;
    }
    fn character(self: *Model, cp: u21) void {
        var buf: [4]u8 = undefined;
        self.put(buf[0 .. std.unicode.utf8Encode(cp, &buf) catch return]);
    }
    // Terminals disagree about the width of the others.
    fn safe(cell: *const Cell) bool {
        const cp = cell.codepoint();
        return !cell.hasGrapheme() and (cp < 0x7f or (cp >= 0x2500 and cp < 0x25a0) or (cell.wide == .wide and cp >= 0x3041 and cp < 0xd7a4));
    }

    fn hyper(self: *Model, link: Link) void {
        if (self.link.eql(link)) return;
        self.link = link;
        for ([_][]const u8{ "\x1b]8;", if (link.id.len != 0) "id=" else "", link.id, ";", link.uri, "\x1b\\" }) |part| self.put(part);
    }
    fn sgr(self: *Model, to: Style) void {
        if (self.pen.eql(to)) return;
        self.pen = to;
        self.put("\x1b[0");
        inline for (.{ "bold", "faint", "italic", "blink", "inverse", "invisible", "strikethrough", "overline" }, .{ ";1", ";2", ";3", ";5", ";7", ";8", ";9", ";53" }) |name, code| {
            if (@field(to.flags, name)) self.put(code);
        }
        if (to.flags.underline == .single) self.put(";4") else if (to.flags.underline != .none) self.print(";4:{d}", .{@backingInt(to.flags.underline)});
        for ([_]Style.Color{ to.fg_color, to.bg_color }, [_]u8{ 30, 40 }) |color, first| switch (color.value()) {
            .none => {},
            .palette => |i| if (i < 8) self.print(";{d}", .{first + i}) else self.print(";{d};5;{d}", .{ first + 8, i }),
            .rgb => |c| self.print(";{d};2;{d};{d};{d}", .{ first + 8, c.r, c.g, c.b }),
        };
        // Its own sequence: together they are too many parameters for some terminals.
        switch (to.underline_color.value()) {
            .none => self.put("m"),
            .palette => |i| self.print("m\x1b[58:5:{d}m", .{i}),
            .rgb => |c| self.print("m\x1b[58:2::{d}:{d}:{d}m", .{ c.r, c.g, c.b }),
        }
    }

    fn keys(self: *Model, new: *const Screen, old: *const Screen) void {
        const stack = &new.kitty_keyboard;
        if (meta.eql(stack.*, old.kitty_keyboard)) return;
        self.print("\x1b[<8u\x1b[={d}u", .{stack.flags[0].int()});
        for (stack.flags[1 .. @as(usize, stack.idx) + 1]) |flags| self.print("\x1b[>{d}u", .{flags.int()});
    }
    // The slot is the program's, and so is this value.
    fn save(self: *Model, new: *const Screen, old: *const Screen) void {
        const c = new.saved_cursor orelse return;
        if (sameSaved(new, old)) return;
        self.stand(c.y, c.x, c.style);
        self.put("\x1b7");
    }
    fn stand(self: *Model, y: usize, x: usize, style: Style) void {
        self.go(y, x);
        self.sgr(style);
    }
    fn shape(self: *Model, want: *const Terminal, screen: *const Screen) void {
        const blink = want.modes.get(.cursor_blinking);
        const old = self.terminal.screens.active.cursor.cursor_style;
        const new = screen.cursor.cursor_style;
        if (new == old and blink == self.terminal.modes.get(.cursor_blinking)) return;
        const steady: u8 = switch (new) {
            .block, .block_hollow => 2,
            .underline => 4,
            .bar => 6,
        };
        // Zero is what the user prefers.
        self.print("\x1b[{d} q", .{if (new == want.cursor.default_style and !blink) 0 else steady - @intFromBool(blink)});
    }

    fn modes(self: *Model, want: *const Terminal) void {
        const have = &self.terminal;
        const new: Bits = @bitCast(want.modes.values);
        const old: Bits = @bitCast(have.modes.values);
        const changed = (new ^ old) & ~separate;
        for ([_]bool{ false, true }) |on| for (mode_tags, 0..) |tag, i| {
            const bit = @as(Bits, 1) << @intCast(i);
            if (changed & bit != 0 and (new & bit != 0) == on) self.print("\x1b[{s}{d}{c}", .{ if (tag.ansi) "" else "?", tag.value, @as(u8, if (on) 'h' else 'l') });
        };
        // Of the mouse modes the last one counts. If that was switched off while
        // another is on, terminals disagree, and the check refuses the patch.
        inline for (.{ "event", "format" }) |kind| {
            const flag = @field(want.flags, "mouse_" ++ kind);
            if (changed & mouse != 0 or flag != @field(have.flags, "mouse_" ++ kind)) switch (flag) {
                inline else => |f| {
                    const name = "mouse_" ++ kind ++ "_" ++ @tagName(f);
                    if (@hasField(ghostty.Mode, name)) self.print("\x1b[?{d}h", .{@backingInt(@field(ghostty.Mode, name))});
                },
            };
        }
        if (want.modes.get(.keypad_keys) != have.modes.get(.keypad_keys)) self.put(if (want.modes.get(.keypad_keys)) "\x1b=" else "\x1b>");
        if (want.flags.modify_other_keys_2 != have.flags.modify_other_keys_2) self.put(if (want.flags.modify_other_keys_2) "\x1b[>4;2m" else "\x1b[>4m");
        self.shape(want, want.screens.active);
        const tabs = for (0..want.cols) |x| {
            if (want.tabstops.get(x) != have.tabstops.get(x)) break true;
        } else false;
        if (tabs) self.put("\x1b[3g");
        if (tabs) for (0..want.cols) |x| if (want.tabstops.get(x)) self.print("\x1b[{d}G\x1bH", .{x + 1});
        const region = want.scrolling_region;
        if (region.top != 0 or region.bottom != want.rows - 1) self.print("\x1b[{d};{d}r", .{ region.top + 1, region.bottom + 1 });
    }
    fn cursor(self: *Model, want: *const Terminal) void {
        // Write the last character again. Then a full line is about to wrap, and
        // a repetition or an accent that follows finds its character.
        const s = want.screens.active;
        self.joins = want.modes.get(.grapheme_cluster);
        const c = &s.cursor;
        const row: Row = .of(s, c.y);
        var x: usize = if (c.pending_wrap) c.x else c.x -| 1;
        if (x > 0 and row.cells[x].wide == .spacer_tail) x -= 1;
        const cell = &row.cells[x];
        const beside = x + 1 + @intFromBool(cell.wide == .wide) == c.x and want.previous_char == cell.codepoint();
        if (cell.hasText() and (c.pending_wrap or beside)) {
            self.go(c.y, x);
            self.draw(row, x);
        }
        if (!c.pending_wrap) self.go(c.y, c.x);
        self.sgr(c.style);
        self.hyper(.{});
        if (!want.modes.get(.wraparound)) self.put("\x1b[?7l");
    }
};

/// The newest output and what the user was given of it.
pub const Pair = struct {
    newest: Model,
    shown: Model,
    /// We no longer know what is shown.
    stale: bool = false,

    /// Do not move it afterwards.
    pub fn start(self: *Pair, gpa: mem.Allocator, cols: u16, rows: u16) !void {
        self.stale = false;
        try self.newest.start(gpa, cols, rows);
        errdefer self.newest.stop();
        try self.shown.start(gpa, cols, rows);
    }
    pub fn stop(self: *Pair) void {
        self.newest.stop();
        self.shown.stop();
    }
    /// PTY output.
    pub fn feed(self: *Pair, bytes: []const u8) void {
        if (self.shown.at >= self.newest.verbatim_to) self.newest.verbatim.clearRetainingCapacity();
        self.newest.feed(bytes);
    }
    /// The user's terminal gets these exact bytes, in the order of the output.
    pub fn served(self: *Pair, bytes: []const u8) void {
        if (!self.stale) return self.shown.feed(bytes);
        self.shown.at += bytes.len;
        if (self.shown.at == self.newest.base and self.newest.stream.ground()) self.renew() catch {};
    }
    /// The user's terminal has a new size. What it did to its text is unknown.
    pub fn resize(self: *Pair, cols: u16, rows: u16) !void {
        try self.newest.resize(cols, rows);
        try self.shown.resize(cols, rows);
        self.newest.blind[0] = true;
        self.newest.unknown();
        self.shown.damaged = self.shown.terminal.screens.active_key == .alternate;
    }

    /// `next` is output that follows the served bytes. We need it when those end
    /// inside a sequence. `anyway` accepts an incomplete synchronized frame.
    /// The answer is binding: nothing of it is reported as served.
    pub fn catchUp(self: *Pair, next: []const u8, anyway: bool) Answer {
        const n = &self.newest;
        const c = &self.shown;
        c.begin();
        if (self.stale or n.broken or c.broken) return .{ .position = c.at, .refused = .exact, .again = n.at };
        var i: usize = 0;
        while (!c.stream.ground() and i < next.len) : (i += 1) c.feed(next[i..][0..1]);
        c.put(next[0..i]);
        c.done = i;
        const now = c.stream.ground() and c.at >= n.base;
        if (now and !c.damaged) return .{ .position = c.at };
        if (n.lost_at > c.at) return .{ .position = c.at, .refused = .exact, .again = n.lost_at };
        const repeats = n.verbatim.items.len != 0 and c.at < n.verbatim_to;
        if (repeats and c.at > n.verbatim_from) return .{ .position = c.at, .refused = .exact, .again = n.verbatim_to };
        const hold = n.terminal.modes.get(.synchronized_output);
        if (!c.stream.ground() or (n.open and n.stream.handler.saw.anything) or !plain(&n.terminal) or (hold and !anyway))
            return .{ .position = c.at, .refused = .soon, .again = c.at };
        const screens = &n.terminal.screens;
        if (n.blind[@backingInt(screens.active_key)] or (n.blind[0] and !sameScreen(screens.get(.primary).?, c.terminal.screens.get(.primary).?, true)))
            return .{ .position = c.at, .refused = .exact, .again = n.at };
        c.put("\x1b[?2026h");
        if (repeats) c.put(n.verbatim.items);
        c.execute();
        c.paint(&n.terminal, false);
        // Overwriting half of a wide character may have erased a neighbor.
        if (!self.same()) c.paint(&n.terminal, false);
        if (!hold) c.put("\x1b[?2026l");
        c.execute();
        self.stale = c.broken or !self.same();
        if (self.stale) {
            c.out.items.len = i;
            return .{ .position = c.at, .refused = .exact, .again = n.at };
        }
        self.arrive();
        return .{ .position = c.at };
    }
    fn arrive(self: *Pair) void {
        self.shown.at = self.newest.base;
        self.shown.base = self.newest.base;
        self.newest.verbatim.clearRetainingCapacity();
    }

    // Start over with an empty terminal and paint everything.
    fn renew(self: *Pair) !void {
        const n = &self.newest;
        const c = &self.shown;
        const damaged = c.damaged; // by a resize
        self.stale = true;
        c.stop();
        try c.start(n.gpa, n.terminal.cols, n.terminal.rows);
        c.clear();
        for (&n.settings) |*raw| c.put(raw.items);
        c.execute();
        c.paint(&n.terminal, true);
        if (!self.same()) c.paint(&n.terminal, false);
        self.arrive();
        self.stale = n.broken or c.broken or !self.same();
        c.damaged = damaged;
    }
    /// `out` paints everything for a user who comes back with another terminal.
    pub fn restore(self: *Pair) !Answer {
        const n = &self.newest;
        if (n.open and n.stream.handler.saw.anything) return .{ .position = self.shown.at, .refused = .soon };
        try self.renew();
        n.blind = @splat(false);
        self.shown.damaged = false;
        // Exact output continues at the end, so repeat what is incomplete.
        const from = self.shown.out.items.len;
        self.shown.put(n.pending.items);
        self.shown.feed(self.shown.out.items[from..]);
        return .{ .position = self.shown.at };
    }

    fn same(self: *Pair) bool {
        const n = &self.newest.terminal;
        const c = &self.shown.terminal;
        const a = n.screens.active;
        const b = c.screens.active;
        const primary = n.screens.get(.primary).?;
        const known = ~(comptime modeBits(&.{ "alt_screen_save_cursor_clear_enter", "save_cursor", "synchronized_output" }));
        for (0..n.cols) |x| if (n.tabstops.get(x) != c.tabstops.get(x)) return false;
        return n.screens.active_key == c.screens.active_key and
            (@as(Bits, @bitCast(n.modes.values)) ^ @as(Bits, @bitCast(c.modes.values))) & known == 0 and
            n.flags.mouse_event == c.flags.mouse_event and n.flags.mouse_format == c.flags.mouse_format and
            n.flags.modify_other_keys_2 == c.flags.modify_other_keys_2 and
            meta.eql(n.scrolling_region, c.scrolling_region) and meta.eql(sets(a.charset), sets(b.charset)) and plain(n) and plain(c) and
            a.cursor.x == b.cursor.x and a.cursor.y == b.cursor.y and a.cursor.pending_wrap == b.cursor.pending_wrap and
            a.cursor.style.eql(b.cursor.style) and a.cursor.cursor_style == b.cursor.cursor_style and (a == primary or sameScreen(a, b, false)) and
            sameScreen(primary, c.screens.get(.primary).?, true);
    }
};

const testing = std.testing;

/// A terminal with Ghostty's own handler, as the user might have it.
const User = struct {
    terminal: ghostty.Terminal,
    stream: ghostty.TerminalStream,

    fn start(self: *User, cols: u16, rows: u16) !void {
        self.terminal = try .init(testing.io, testing.allocator, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = 1_000_000 });
        self.stream = self.terminal.vtStream();
    }
    fn stop(self: *User) void {
        self.stream.deinit();
        self.terminal.deinit(testing.allocator);
    }
    fn write(self: *User, bytes: []const u8) void {
        self.stream.nextSlice(bytes);
    }
    // Ghostty's formatter is the judge: everything about the visible screen.
    fn state(self: *User) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        const s = self.terminal.screens.active;
        // These two are the same character set.
        inline for (.{ "g0", "g1", "g2", "g3" }) |slot| {
            const set = &@field(s.charset.charsets, slot);
            if (set.* == .ascii) set.* = .utf8;
        }
        var f: ghostty.formatter.TerminalFormatter = .init(&self.terminal, .{ .emit = .vt, .trim = false });
        f.extra = .all;
        f.content = .{ .selection = .init(s.pages.getTopLeft(.active), s.pages.getBottomRight(.active).?, false) };
        try f.format(&out.writer);
        return out.toOwnedSlice();
    }
    fn text(self: *User, point: ghostty.point.Tag) ![]const u8 {
        return switch (point) {
            .active => self.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} }),
            else => self.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .screen = .{} }),
        };
    }
    fn expectText(self: *User, point: ghostty.point.Tag, expected: []const u8) !void {
        const got = try self.text(point);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(expected, got);
    }
};
fn expectSame(a: *User, b: *User) !void {
    const x = try a.state();
    defer testing.allocator.free(x);
    const y = try b.state();
    defer testing.allocator.free(y);
    if (mem.eql(u8, x, y)) return;
    const start = mem.findDiff(u8, x, y).?;
    std.debug.print("want ...{f}\ngot  ...{f}\n", .{ std.ascii.hexEscape(x[start -| 60..], .lower), std.ascii.hexEscape(y[start -| 60..], .lower) });
    return error.Different;
}

// The user has `shown`, then `skipped` arrives. Null expects a patch, which
// must also be right for `later`.
fn skip(shown: []const u8, skipped: []const u8, later: []const u8, expected: ?Reason) !void {
    errdefer std.debug.print("shown '{f}' skipped '{f}'\n", .{ std.ascii.hexEscape(shown, .lower), std.ascii.hexEscape(skipped, .lower) });
    const all = try std.mem.concat(testing.allocator, u8, &.{ shown, skipped, later });
    defer testing.allocator.free(all);
    var pair: Pair = undefined;
    try pair.start(testing.allocator, 20, 4);
    defer pair.stop();
    var user: [2]User = undefined;
    for (&user) |*u| try u.start(20, 4);
    defer for (&user) |*u| u.stop();
    pair.feed(all[0 .. shown.len + skipped.len]);
    pair.served(shown);
    const got = pair.catchUp(skipped, false);
    try testing.expectEqual(expected, got.refused);
    user[0].write(shown);
    user[0].write(pair.shown.out.items);
    user[0].write(all[@intCast(got.position)..]);
    user[1].write(all);
    if (got.refused == .exact) try testing.expect(got.again > got.position);
    try expectSame(&user[1], &user[0]);
}

test "what a patch carries and what it refuses" {
    const alternate = "\x1b[?1049h\x1b[2Jold";
    const cases = [_]struct { []const u8, []const u8, []const u8, ?Reason }{
        // The end of the output may lie inside a sequence or a character.
        .{ alternate, "\x1b[Hnew\x1b[3", "1mred", null },
        .{ alternate, "\x1b[Hnew\xe4\xbd", "\xa0", null },
        .{ alternate, "\x1b[Hnew\x1b[\x07", "1mx", .soon },
        .{ alternate ++ "\x1b[4", ";1mbold\x1b[H", "x", null },
        .{ alternate ++ "\x1b[4:", "3;58:2::1:2:3mcurly\x1b[H", "x", null },
        .{ alternate, "x", "\u{301}y", null },
        .{ alternate, "x", "\x1b[3b", null },
        .{ alternate, "\x1b[2;20Hx", "y", null },
        .{ alternate, "\x1b[?2026h\x1b[Hhalf", "\x1b[?2026l", .soon },
        .{ alternate, "\x1b[?2026h\x1b[Hwhole\x1b[?2026l", "", null },
        // The primary screen: only what does not reach the scrollback.
        .{ "10%", "\r20%\r30%", "\r40%", null },
        .{ "a\r\nb\r\nc\r\nd", "\r\ne", "", .exact },
        .{ "a", "\x1b[H\x1b[2J", "", .exact },
        .{ "a", "\x1b[4;20Hxy", "", .exact },
        .{ "a line that wraps once more", "\x1b[Hy", "", null },
        .{ "a line that wraps once more", "\x1b[2Hy\x1b[1;20HZ", "", null },
        .{ "a\x1b[?1049h", "b\x1b[?1049l", "c", null },
        .{ "a", "bc\x1b[?1049hd", "e\x1b[?1049lf", null },
        // Verbatim.
        .{ alternate, "\x1b]2;title\x07\x07\x1b]52;c;aGk=\x07\x1b[c\x1b]9;note\x07", "", null },
        .{ alternate, "\x1b]4;1;rgb:12/34/56\x07\x1b]11;#102030\x07\x1b]10;?\x07\x1b]104;2\x07\x1b]12;red\x07", "", null },
        // Only the user's terminal knows.
        .{ "a", "\x1b[3J", "b", null },
        .{ "a", "\x1b[?1049h\x1b[3J", "b", .exact },
        .{ alternate, "\x1b[6n", "", .exact },
        .{ alternate, "\x1b[?2026$p", "", .exact },
        .{ alternate, "\x1bP+q544e\x1b\\", "", .exact },
        .{ alternate, "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\", "", .exact },
        .{ alternate ++ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\", "text", "", .exact },
        .{ alternate ++ "\x1bPq#0~\x1b\\", "text", "", .exact },
        .{ alternate ++ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\\x1b[2J", "text", "", null },
        .{ alternate ++ "\x1b_Gi=1,a=q,f=24,s=1,v=1;AAAA\x1b\\", "text", "", null },
        .{ alternate, "\x1b_Ga=d\x1b\\", "", .exact },
        .{ alternate ++ "\x1b_Ga=d\x1b\\", "text", "", null }, // draws nothing
        .{ alternate ++ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\text\x1b_Ga=d\x1b\\", "text", "", .exact }, // it had moved the text
        .{ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\" ++ "\n\n\n\n\n\n\n\n\n\n\x1b[m", "text", "", .exact },
        .{ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\" ++ "\n\n\n\n\n\n\n\n\n\n\n\x1b[m", "text", "", null }, // twice the height has passed
        .{ alternate, "x\x1b[65535b", "", .exact },
        .{ alternate ++ "x\x1b[65535b", "text", "", .exact }, // terminals have limits of their own
        .{ alternate ++ "x\x1b[65535b\x1b[2J", "text", "", null },
        .{ alternate, "\x1b]1337;File=inline=1:AA\x07", "", .exact },
        .{ alternate, "\x1b[?7777h", "", .exact },
        .{ alternate ++ "\x1b[65;1;1;2;2$x", "text", "", .exact },
        .{ alternate, "\x1b[?1000s", "", .exact },
        .{ alternate, "\x1bc", "", .exact },
        .{ alternate, "\x1b[!p", "", .exact },
        .{ "", "\x1b]133;A\x07$ ", "", .exact },
        .{ "text\x1b]133;A\x07$ ", "ls", "", .exact }, // some begin a new line
        .{ alternate, "\x1b]7;file://host/dir\x07", "", null },
        .{ alternate, "\x1b[2;2H\x1b7\x1b[H", "\x1b8x", null },
        .{ alternate ++ "\x1b7", "\x1b[Habc", "\x1b8x", null },
        .{ alternate, "\x1b[2;20Hx\x1b7\x1b[H", "\x1b8y", .exact }, // about to wrap
        // Modes and other state.
        .{ alternate, "\x1b[?1000h\x1b[?1006h\x1b[?2004h\x1b[?1h\x1b=\x1b[>5u\x1b[>4;2m\x1b[?1004h", "", null },
        .{ alternate ++ "\x1b[?1003h\x1b[?1006h\x1b[>5u", "\x1b[?1003l\x1b[?1002h\x1b[<u\x1b[=3u", "", null },
        // The last one counts, unless it is off while another is on.
        .{ alternate, "\x1b[?1015h\x1b[?1006h\x1b[?1003h\x1b[?1000h", "", null },
        .{ alternate ++ "\x1b[?1006h\x1b[?1015h", "\x1b[?1006h", "", null },
        .{ alternate, "\x1b[?1000h\x1b[?1003h\x1b[?1002l", "", .exact },
        .{ alternate ++ "\x1b[?1000h\x1b[?1002h", "\x1b[?1002l\x1b[?1000l", "", null },
        .{ alternate, "\x1b[5 q\x1b[?25l", "", null },
        .{ alternate ++ "\x1b[4 q", "\x1b[0 q\x1b[?12h", "", null },
        .{ alternate, "\x1b[2;3r\x1b[3;4H", "\nx", null },
        .{ alternate ++ "\x1b[2;3r\x1b[?6h\x1b(0\x1b[4h", "\x1b[?6l\x1b(B\x1b[4labc", "\nx", null },
        .{ alternate, "\x1b[2;3r\x1b[?6h\x1b[2;4H", "\nx", .soon },
        .{ alternate, "\x1b[?69h\x1b[5;9s\x1b[2;3r\x1b[2;7H", "ab\ncd\n\nx", .soon },
        .{ alternate, "\x1b(0lqk", "q", .soon },
        .{ alternate, "\x1b(B\x1b)0\x0elqk\x0f", "\x0eq", null },
        .{ alternate, "\x1b[?7l\x1b[H", "text", null },
        .{ alternate, "\x1b[3g\x1b[1;5H\x1bH\r", "\tx", null },
        .{ alternate, "\x1b]8;id=a;http://x\x07link\x1b]8;;\x07", "x", null },
        .{ alternate, "\x1b]8;id=a;http://x\x07link", "more\x1b]8;;\x07", .soon },
        .{ alternate, "\x1b[44m\x1b[2J\x1b[2;3H\x1b[4X\x1b[m\x1b[3H\x1b[41m\x1b[K", "x", null },
        .{ alternate ++ "\x1b[H你好你好", "\x1b[1;2Hx\x1b[1;6H世", "y", null },
        .{ alternate, "\x1b[?2027h👨‍👩‍👧 ❤️ 🇩🇪", "x", null },
        .{ alternate, "\x1b[?1047h", "", .soon },
        .{ alternate, "\x1b[1\"q", "x", .soon },
    };
    for (cases) |c| try skip(c[0], c[1], c[2], c[3]);
}

test "after a resize the alternate screen is painted anew" {
    var pair: Pair = undefined;
    try pair.start(testing.allocator, 20, 4);
    defer pair.stop();
    const before = "\x1b[?1049hsome text\x1b[3;2Hmore";
    pair.feed(before);
    pair.served(before);
    try pair.resize(12, 5);
    try testing.expectEqual(null, pair.catchUp("", false).refused);
    var user: [2]User = undefined;
    for (&user) |*u| try u.start(12, 5);
    defer for (&user) |*u| u.stop();
    user[0].write("\x1b[?1049h\x1b[2;4rgarbage\x1b[5Hgarbage\x1b[31m");
    user[0].write("\x1b[m"); // the pen is known
    user[0].write(pair.shown.out.items);
    user[1].write(before);
    try expectSame(&user[1], &user[0]);
}

test "a notice and its repair, without a server" {
    for ([_][]const u8{ "", "\x1b[?1049h\x1b[?1000h", "a\r\nb\x1b[31;1m", "\x1b[3;4H\x1b7", "\x1b]8;id=a;http://x\x07link\x1b]8;;\x07" }) |before| {
        var model: Model = undefined;
        try model.start(testing.allocator, 20, 4);
        defer model.stop();
        var user: [2]User = undefined;
        for (&user) |*u| try u.start(20, 4);
        defer for (&user) |*u| u.stop();
        for ([_][]const u8{ before, "text" }) |piece| {
            model.feed(piece);
            for (&user) |*u| u.write(piece);
        }
        for ([_][]const u8{ "", "\x1b[3", "\x1b]2;tit", "\x1b[?2026h\x1b[4", "\x1b_Gi=1;AA" }, [_][]const u8{ "\u{301}\x1b8x", "2mred", "le\x07", "1mblue\x1b[?2026l", "AA\x1b\\" }) |half, rest| {
            model.feed(half);
            for (&user) |*u| u.write(half);
            try testing.expect(model.calm());
            model.notice("no connection");
            user[0].write(model.out.items);
            const shown = try user[0].text(.active);
            defer testing.allocator.free(shown);
            try testing.expect(mem.find(u8, shown, "no connection") != null);
            model.repair(1);
            user[0].write(model.out.items);
            model.feed(rest);
            for (&user) |*u| u.write(rest);
            try expectSame(&user[1], &user[0]);
        }
    }
    for ([_][]const u8{ "\xe4\xbd", "\x1bPq#0~", "\x1bPq#0~\n", "\x1b[\x07", "\x1b(0", "\x1b]8;;http://x\x07", "\x1b[?6h", "\x1b[2;3r" }) |awkwardly| {
        var model: Model = undefined;
        try model.start(testing.allocator, 20, 4);
        defer model.stop();
        model.feed(awkwardly);
        try testing.expect(!model.calm());
    }
}

fn restored(output: []const u8, user: *User) !void {
    var pair: Pair = undefined;
    try pair.start(testing.allocator, user.terminal.cols, user.terminal.rows);
    defer pair.stop();
    pair.feed(output);
    const got = try pair.restore();
    try testing.expectEqual(null, got.refused);
    try testing.expectEqual(output.len, got.position);
    try testing.expect(mem.find(u8, pair.shown.out.items, "2026h") == null);
    user.write(pair.shown.out.items);
}

test "return with another terminal" {
    const outputs = [_][]const u8{
        "\x1b]2;title\x07\x1b]7;file://host/dir\x07\x1b]11;#102030\x07text",
        "\x1b[5 qx",
        "\x1b[3 q\x1b[?25l",
        "\x1b[?12hx",
        "\x1b[41m\x1b[2J\x1b[2;3Hx\x1b[m\x1b[3H\x1b[42m\x1b[K",
        "\x1b[3g\x1b[1;7H\x1bH\x1b[3;4Hx",
        "one\r\ntwo\x1b[?1049h\x1b[?1000h\x1b[2;4Hfull screen",
        "\x1b[?1049h\x1b[?2026h\x1b[Hhalf a frame",
    };
    for (outputs) |output| {
        var user: [2]User = undefined;
        for (&user) |*u| try u.start(20, 4);
        defer for (&user) |*u| u.stop();
        // A used terminal in the middle of something colorful.
        user[0].write("local 1\r\nlocal 2\r\n\x1b[44mlocal 3");
        try restored(output, &user[0]);
        user[1].write(output);
        user[1].write("\x1b[?2026l");
        try expectSame(&user[1], &user[0]);
        // The program ends. What it covered comes back, with the cursor.
        for (&user) |*u| u.write("\x1b[?1049l");
        if (mem.find(u8, output, "1049h") != null) try expectSame(&user[1], &user[0]);
    }
}

test "return without losing local lines, and wrapped lines stay whole" {
    var user: User = undefined;
    try user.start(40, 6);
    defer user.stop();
    user.write("local 1\r\nlocal 2\r\nlocal 3");
    const tens = "0123456789" ++ "0123456789";
    const line = tens ++ tens ++ tens ++ tens ++ tens;
    const edge = @as([39]u8, @splat('x')) ++ "你";
    try restored(line ++ "\r\nnext 你好\r\n" ++ edge, &user);
    const all = try user.text(.screen);
    defer testing.allocator.free(all);
    try testing.expect(mem.startsWith(u8, all, "local 1\nlocal 2\nlocal 3\n"));
    try user.terminal.resize(testing.allocator, .{ .cols = 120, .rows = 6 });
    const wide = try user.text(.screen);
    defer testing.allocator.free(wide);
    try testing.expect(mem.endsWith(u8, wide, line ++ "\nnext 你好\n" ++ edge));
}

test "quit switches off what the program has switched on" {
    const programs = [_][]const u8{
        "\x1b[?1049h\x1b[?1h\x1b=\x1b[?1002h\x1b[?1006h\x1b[?1004h\x1b[?2004h\x1b[>5u\x1b[>4;2m\x1b[?25l\x1b[5 q\x1b[2;3r\x1b[31m\x1b(0text",
        "\x1b[?1049h\x1b[=5u\x1b[>1u\x1b[?69h\x1b[3;9s\x1b[?6h\x1b[4h\x1b[?7l\x1b[?2026hx\x1b[3",
        "\x1b[?1003h\x1b[?2004h\x1b]10;#123456\x07\x1b]11;#123456\x07\x1b]12;#123456\x07",
        "\x1b[2;3r\x1b[3;5H\x1b]8;;http://x\x07",

        "nothing",
    };
    for (programs) |program| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(program, .lower)});
        var model: Model = undefined;
        try model.start(testing.allocator, 20, 4);
        defer model.stop();
        var user: [2]User = undefined;
        for (&user) |*u| try u.start(20, 4);
        defer for (&user) |*u| u.stop();
        const before = "$ program\r\n";
        model.feed(before ++ "\x1b[>1u"); // the program that started it had this
        model.feed(program);
        user[0].write(before ++ "\x1b[>1u");
        user[0].write(program);
        try model.quit();
        user[0].write(model.out.items);
        user[1].write(before);
        const a = &user[0].terminal;
        const b = &user[1].terminal;
        try testing.expectEqual(b.screens.active_key, a.screens.active_key);
        try testing.expectEqual(b.modes.values, a.modes.values);
        try testing.expectEqual(b.scrolling_region, a.scrolling_region);
        try testing.expectEqual(b.flags.mouse_event, a.flags.mouse_event);
        try testing.expectEqual(b.flags.modify_other_keys_2, a.flags.modify_other_keys_2);
        try testing.expect(a.colors.background.override == null and a.colors.foreground.override == null and a.colors.cursor.override == null);
        const s = a.screens.active;
        try testing.expectEqual(@as(u3, 0), s.kitty_keyboard.idx);
        try testing.expect(s.cursor.style.default() and s.cursor.hyperlink == null and s.cursor.cursor_style == .block);
        try testing.expect(plainSet(s.charset));
        // The text of the primary screen stays, and so does the place in it.
        if (mem.startsWith(u8, program, "\x1b[?1049h")) try expectSame(&user[1], &user[0]);
        if (mem.startsWith(u8, program, "\x1b[2;3r")) try testing.expect(s.cursor.x == 4 and s.cursor.y == 2);
        if (mem.eql(u8, program, "nothing")) try testing.expectEqualStrings(Model.soft ++ "\x1b[<8u\x1b[=0u\x1b[8G", model.out.items);
    }
}

test "images of any length in bounded memory" {
    var pair: Pair = undefined;
    try pair.start(testing.allocator, 20, 4);
    defer pair.stop();
    const piece: [16384]u8 = @splat('A');
    for ([_][]const u8{ "\x1b_Ga=T,f=24,s=1,v=1;", "\x1bPq", "\x1b]1337;File=:", "\x1b]52;c;" }) |start| {
        pair.feed(start);
        pair.served(start);
        for (0..64) |_| {
            pair.feed(&piece);
            pair.served(&piece);
        }
        try testing.expect(pair.newest.pending.capacity <= 2 * longest and pair.shown.pending.capacity <= 2 * longest);
        try testing.expect(pair.catchUp("", false).refused != null);
        pair.feed("\x1b\\");
        pair.served("\x1b\\");
    }
    // Too long to repeat, so it blocks once and no longer.
    pair.feed("x");
    try testing.expectEqual(@as(usize, 0), pair.newest.verbatim.items.len);
}

test "resize with thousands of wrapped links and with prompts" {
    var pair: Pair = undefined;
    try pair.start(testing.allocator, 80, 24);
    defer pair.stop();
    var buf: [128]u8 = undefined;
    for (0..4000) |i| {
        const bytes = try std.fmt.bufPrint(&buf, "\x1b]8;;http://example.com/{d}\x1b\\link {d}\x1b]8;;\x1b\\\r\x1b]133;A\x07$ ", .{ i, i });
        pair.feed(bytes);
        pair.served(bytes);
    }
    for ([_][2]u16{ .{ 7, 24 }, .{ 200, 3 }, .{ 1, 1 }, .{ 80, 24 } }) |size| {
        try pair.resize(size[0], size[1]);
        _ = pair.catchUp("", false);
        try testing.expectEqual(null, (try pair.restore()).refused);
    }
}

test "text that began anywhere on the screen" {
    for ([_][]const u8{ "", "one", "one\r\ntwo\r\nthree", "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7", "\x1b[31mred\r\n\x1b[3", "a\r\nb\x1b[?1049hc\r\nd" }) |output| for ([_][]const u8{ "", "local 1\r\nlocal 2\r\n", "\n\n\n\n\n\n\n\n" }) |before| {
        var model: Model = undefined;
        try model.start(testing.allocator, 20, 6);
        defer model.stop();
        var user: [2]User = undefined;
        for (&user) |*u| try u.start(20, 6);
        defer for (&user) |*u| u.stop();
        for (&user) |*u| u.write(before);
        model.feed(output);
        for (&user) |*u| u.write(output);
        model.notice("no connection");
        user[0].write(model.out.items);
        model.repair(1);
        user[0].write(model.out.items);
        // In the last row it has scrolled to make room.
        if (before.len == 8 and output.len < 4) user[1].write("\n\x1b[A");
        try expectSame(&user[1], &user[0]);
        try model.quit();
        user[0].write(model.out.items);
        user[1].write("\x1b[?1049l\x1b[m");
        if (mem.find(u8, output, "1049h") != null) try expectSame(&user[1], &user[0]);
        model.redraw();
        user[0].write("garbage");
        user[0].write(model.out.items);
    };
}

test "a notice that wrapped below the first row goes away" {
    const text = "zzh: no connection for 12 s · typing is kept · Ctrl-] quits";
    var model: Model = undefined;
    try model.start(testing.allocator, 60, 6);
    defer model.stop();
    var user: [2]User = undefined;
    for (&user) |*u| try u.start(60, 6);
    defer for (&user) |*u| u.stop();
    model.feed("\x1b[H"); // a program that keeps the cursor in the first row
    for (&user) |*u| u.write("\x1b[H");
    model.notice(text);
    user[0].write(model.out.items);
    // The window becomes narrower while the notice stands.
    try model.resize(40, 6);
    for (&user) |*u| try u.terminal.resize(testing.allocator, .{ .cols = 40, .rows = 6 });
    // What src/view.zig hide() does: rows = said.len / cols + 1.
    model.repair(text.len / 40 + 1);
    user[0].write(model.out.items);
    user[1].write("\x1b[H"); // the screen without the notice, at 40 columns
    const want = try user[1].text(.active);
    defer testing.allocator.free(want);
    const got = try user[0].text(.active);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}
