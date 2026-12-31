//! Skips outdated output. Two terminals run here: the newest has seen all PTY
//! output, the shown one is what the user's terminal has been given. A patch is
//! a VT sequence that turns the shown screen into the newest one.
//!
//! Every patch is also fed to our own shown terminal, step by step. Later steps
//! look at what earlier steps really did, and nothing leaves before both
//! terminals are equal. What a repaint would lose is refused or sent verbatim.
const std = @import("std");
const ghostty = @import("ghostty-vt");
const mem = std.mem;
const meta = std.meta;
const Action = ghostty.StreamAction;
const Style = ghostty.Style;
const Cell = ghostty.Cell;
const Screen = ghostty.Screen;
const Key = ghostty.ScreenSet.Key;
const esc = 0x1b;

/// Why there is no patch. The order is part of the companion's protocol.
pub const Reason = enum(u8) {
    /// The newest or the shown output ends inside a sequence that has begun to act.
    sequence,
    /// The program is drawing a synchronized frame. Ask again when it is complete.
    frame,
    /// Lines went into the user's scrollback, or may have.
    scroll,
    /// Only the user's terminal can answer, and the answer depends on the moment.
    query,
    /// An image or another string that only the user's terminal understands.
    string,
    /// A sequence or a mode that Ghostty does not know.
    unknown,
    /// A reset, saved modes, a status line, shell prompt marks and other rarities.
    rare,
    /// The screen may hold something we cannot see. Until it is cleared.
    blind,
    /// The user's terminal has reflowed the primary screen in its own way.
    resized,
    /// Painting would break a line that the terminal wrapped itself.
    wrapped,
    /// A cursor state that no portable sequence reproduces.
    cursor,
    /// Too much to repeat verbatim.
    big,
    /// The patch did not work here. This companion is of no more use.
    failed,
};

/// Every answer comes with bytes in `out`, possibly none. The user's terminal
/// must get them next, whatever the answer says.
pub const Answer = struct {
    /// Exact output continues here after those bytes.
    position: u64,
    refused: ?Reason = null,
    /// After a refusal: asking before the terminal got this far is useless.
    again: u64 = 0,
};

const Handler = struct {
    terminal: *ghostty.Terminal,
    newest: bool,
    // About the current sequence or run of text.
    acted: bool = false,
    verbatim: bool = false,
    lost: ?Reason = null,
    blind: bool = false,
    cleared: bool = false,
    // About the whole session.
    printed: ?[2]u16 = null, // where the last character left the cursor
    homed: bool = true, // absolute position since the last resize
    frames: bool = false, // the program uses synchronized output
    odd: bool = false, // state that no patch can carry

    pub fn deinit(_: *Handler) void {}

    pub fn vtPrintAscii(self: *Handler, bytes: []const u8) void {
        const top = self.edge();
        self.acted = true;
        self.terminal.printSliceAscii(bytes) catch {};
        self.remember();
        self.compare(top);
    }
    pub fn vt(self: *Handler, comptime action: Action.Tag, value: Action.Value(action)) void {
        const top = self.edge();
        self.acted = true;
        self.act(action, value) catch {};
        if (action == .print or action == .print_slice or action == .print_repeat) self.remember();
        self.compare(top);
    }

    fn remember(self: *Handler) void {
        const c = &self.terminal.screens.active.cursor;
        self.printed = .{ c.x, c.y };
    }
    /// A repetition or an accent may follow: the cursor has not moved since.
    pub fn typing(self: *const Handler) bool {
        const c = &self.terminal.screens.active.cursor;
        const at = self.printed orelse return false;
        return at[0] == c.x and at[1] == c.y;
    }

    // The first visible line moves exactly when a line enters the scrollback.
    // One action scrolls less than a page, so an equal pin means no scrolling.
    fn edge(self: *Handler) ?ghostty.Pin {
        if (!self.newest or self.terminal.screens.active_key != .primary) return null;
        return self.terminal.screens.active.pages.getTopLeft(.active);
    }
    fn compare(self: *Handler, before: ?ghostty.Pin) void {
        const old = before orelse return;
        const now = self.terminal.screens.get(.primary).?.pages.getTopLeft(.active);
        if (old.node != now.node or old.y != now.y) self.lose(.scroll);
    }
    fn lose(self: *Handler, reason: Reason) void {
        self.lost = self.lost orelse reason;
    }

    fn color(self: *Handler, target: ghostty.osc.color.Target, value: ?ghostty.color.RGB) void {
        const colors = &self.terminal.colors;
        switch (target) {
            .palette => |i| if (value) |v| colors.palette.set(i, v) else colors.palette.reset(i),
            .dynamic => |which| switch (which) {
                .foreground => colors.foreground.override = value,
                .background => colors.background.override = value,
                .cursor => colors.cursor.override = value,
                else => {},
            },
            .special => {},
        }
    }

    fn mode(self: *Handler, m: ghostty.Mode, on: bool) !void {
        const t = self.terminal;
        const flags = &t.flags;
        t.modes.set(m, on);
        switch (m) {
            .origin => t.setCursorPos(1, 1),
            .enable_left_and_right_margin => if (!on) {
                t.scrolling_region.left = 0;
                t.scrolling_region.right = t.cols - 1;
            },
            .alt_screen_save_cursor_clear_enter => {
                // Ghostty clears with a color that it left there, others with this one.
                const old = t.screens.get(.alternate);
                if (on and (t.screens.active.cursor.style.bg_color != Style.Color.none or
                    (old != null and old.?.cursor.style.bg_color != Style.Color.none))) self.blind = true;
                try t.switchScreenMode(.@"1049", on);
                if (on) self.cleared = true;
            },
            // These two leave old text on a screen that nobody sees.
            .alt_screen_legacy, .alt_screen => {
                try t.switchScreenMode(if (m == .alt_screen) .@"1047" else .@"47", on);
                self.odd = true;
            },
            .save_cursor => if (on) t.saveCursor() else t.restoreCursor(),
            .@"132_column", .enable_mode_3 => {
                self.odd = true;
                self.lose(.rare);
            },
            .mouse_event_x10 => flags.mouse_event = if (on) .x10 else .none,
            .mouse_event_normal => flags.mouse_event = if (on) .normal else .none,
            .mouse_event_button => flags.mouse_event = if (on) .button else .none,
            .mouse_event_any => flags.mouse_event = if (on) .any else .none,
            .mouse_format_utf8 => flags.mouse_format = if (on) .utf8 else .x10,
            .mouse_format_sgr => flags.mouse_format = if (on) .sgr else .x10,
            .mouse_format_urxvt => flags.mouse_format = if (on) .urxvt else .x10,
            .mouse_format_sgr_pixels => flags.mouse_format = if (on) .sgr_pixels else .x10,
            .synchronized_output => self.frames = true,
            else => {},
        }
    }

    // No else: a new Ghostty action must get a decision here.
    inline fn act(self: *Handler, comptime action: Action.Tag, value: Action.Value(action)) !void {
        const t = self.terminal;
        switch (action) {
            .print => try t.print(value.cp),
            .print_slice => try t.printSlice(value.cps),
            .print_repeat => {
                if (value > 4096) self.lose(.scroll); // might scroll whole pages
                try t.printRepeat(value);
            },
            .backspace => t.backspace(),
            .carriage_return => t.carriageReturn(),
            .linefeed => try t.linefeed(),
            .index => try t.index(),
            .next_line => {
                try t.index();
                t.carriageReturn();
            },
            .reverse_index => t.reverseIndex(),
            .back_index => t.backIndex(),
            .forward_index => t.forwardIndex(),
            .cursor_up => t.cursorUp(value.value),
            .cursor_down => t.cursorDown(value.value),
            .cursor_left => t.cursorLeft(value.value),
            .cursor_right => t.cursorRight(value.value),
            .cursor_pos => {
                t.setCursorPos(value.row, value.col);
                self.homed = true;
            },
            .cursor_col => t.setCursorCol(value.value),
            .cursor_row => t.setCursorRow(value.value),
            .cursor_col_relative => t.cursorColRelative(value.value),
            .cursor_row_relative => t.cursorRowRelative(value.value),
            .cursor_style => t.setCursorStyle(value),
            .erase_display_below => t.eraseDisplay(.below, value),
            .erase_display_above => t.eraseDisplay(.above, value),
            .erase_display_complete => {
                // Several terminals first move the primary screen into the scrollback.
                if (t.screens.active_key == .primary) self.lose(.scroll);
                if (self.homed or t.screens.active_key == .alternate) self.cleared = true;
                t.eraseDisplay(.complete, value);
            },
            .erase_display_scroll_complete => {
                self.lose(.scroll);
                t.eraseDisplay(.scroll_complete, value);
            },
            .erase_display_scrollback => {
                // On the alternate screen some terminals keep the scrollback, and
                // a patch might repeat this before it gets there.
                if (t.screens.active_key == .primary) self.verbatim = true else self.lose(.scroll);
                t.eraseDisplay(.scrollback, value);
            },
            .erase_line_right => t.eraseLine(.right, value),
            .erase_line_left => t.eraseLine(.left, value),
            .erase_line_complete => t.eraseLine(.complete, value),
            .erase_line_right_unless_pending_wrap => t.eraseLine(.right_unless_pending_wrap, value),
            .delete_chars => t.deleteChars(value),
            .erase_chars => t.eraseChars(value),
            .insert_lines => t.insertLines(value),
            .insert_blanks => t.insertBlanks(value),
            .insert_columns => t.insertColumns(value),
            .delete_columns => t.deleteColumns(value),
            .delete_lines => t.deleteLines(value),
            .scroll_up => try t.scrollUp(value),
            .scroll_down => t.scrollDown(value),
            .horizontal_tab => for (0..@min(value, t.cols)) |_| t.horizontalTab(),
            .horizontal_tab_back => for (0..@min(value, t.cols)) |_| t.horizontalTabBack(),
            .tab_clear_current => t.tabClear(.current),
            .tab_clear_all => t.tabClear(.all),
            .tab_set => t.tabSet(),
            .tab_reset => t.tabReset(),
            .set_mode => try self.mode(value.mode, true),
            .reset_mode => try self.mode(value.mode, false),
            .restore_mode => try self.mode(value.mode, t.modes.restore(value.mode)),
            .save_mode => {
                t.modes.save(value.mode);
                self.lose(.rare);
            },
            .top_and_bottom_margin => t.setTopAndBottomMargin(value.top_left, value.bottom_right),
            .left_and_right_margin => t.setLeftAndRightMargin(value.top_left, value.bottom_right),
            .left_and_right_margin_ambiguous => if (t.modes.get(.enable_left_and_right_margin))
                t.setLeftAndRightMargin(0, 0)
            else
                t.saveCursor(),
            .save_cursor => t.saveCursor(),
            .restore_cursor => t.restoreCursor(),
            .invoke_charset => t.invokeCharset(value.bank, value.charset, value.locking),
            .configure_charset => t.configureCharset(value.slot, value.charset),
            .set_attributes => try t.setAttributes(value.parser()),
            .kitty_keyboard_push => t.screens.active.kitty_keyboard.push(value.flags),
            .kitty_keyboard_pop => t.screens.active.kitty_keyboard.pop(value),
            .kitty_keyboard_set => t.screens.active.kitty_keyboard.set(.set, value.flags),
            .kitty_keyboard_set_or => t.screens.active.kitty_keyboard.set(.@"or", value.flags),
            .kitty_keyboard_set_not => t.screens.active.kitty_keyboard.set(.not, value.flags),
            .decaln => try t.decaln(),
            .start_hyperlink => try t.screens.active.startHyperlink(value.uri, value.id),
            .end_hyperlink => t.screens.active.endHyperlink(),

            // Independent of the screen. Send them as they are, in their order.
            .window_title => {
                try t.setTitle(value.title);
                self.verbatim = true;
            },
            .report_pwd => {
                try t.setPwd(value.url);
                self.verbatim = true;
            },
            .mouse_shape, .mouse_shape_reset => {
                t.mouse_shape = if (action == .mouse_shape) value else .text;
                self.verbatim = true;
            },
            .color_operation => {
                self.verbatim = true;
                var it = value.requests.constIterator(0);
                while (it.next()) |request| switch (request.*) {
                    .set => |set| self.color(set.target, set.color),
                    .reset => |target| self.color(target, null),
                    .reset_palette => t.colors.palette.resetAll(),
                    .query, .reset_special => {},
                };
            },
            .kitty_color_report => {
                self.verbatim = true;
                for (value.list.items) |request| switch (request) {
                    .query => {},
                    inline .set, .reset => |v, tag| {
                        const which = if (tag == .set) v.key else v;
                        const rgb = if (tag == .set) v.color else null;
                        switch (which) {
                            .palette => |i| self.color(.{ .palette = i }, rgb),
                            .special => |special| switch (special) {
                                .foreground => self.color(.{ .dynamic = .foreground }, rgb),
                                .background => self.color(.{ .dynamic = .background }, rgb),
                                .cursor => self.color(.{ .dynamic = .cursor }, rgb),
                                else => {},
                            },
                        }
                    },
                };
            },
            .modify_key_format => {
                t.flags.modify_other_keys_2 = value == .other_keys_numeric;
                self.verbatim = true;
            },
            .mouse_shift_capture => {
                t.flags.mouse_shift_capture = if (value) .true else .false;
                self.verbatim = true;
            },
            .bell,
            .title_push,
            .title_pop,
            .show_desktop_notification,
            .progress_report,
            .program_status,
            .clipboard_contents,
            .kitty_clipboard,
            .xtversion,
            .device_attributes,
            .size_report,
            => self.verbatim = true,
            .device_status => switch (value.request) {
                .operating_status, .color_scheme => self.verbatim = true,
                else => self.lose(.query),
            },

            .enquiry,
            .request_mode,
            .request_mode_unknown,
            .request_xt_checksum,
            .kitty_keyboard_query,
            .modify_key_query,
            => self.lose(.query),
            // Ghostty may drop an image here, but the user's terminal draws it.
            .dcs_hook => {
                if (value.final == 'q' and value.intermediates.len == 0) self.blind = true;
                self.lose(.string);
            },
            .dcs_put, .dcs_unhook, .apc_start, .apc_put, .apc_put_slice, .apc_end => self.lose(.string),
            .kitty_dnd, .osc_unknown => self.lose(.string),
            .semantic_prompt => {
                // Some terminals begin a new line here, others do not.
                if (t.screens.active.cursor.x != 0) self.blind = true;
                self.lose(.rare);
            },
            .resize_window, .xt_checksum_extension => self.lose(.rare),
            .protected_mode_off => t.setProtectedMode(.off), // odd before, odd after
            .protected_mode_iso, .protected_mode_dec => {
                t.setProtectedMode(if (action == .protected_mode_iso) .iso else .dec);
                self.odd = true;
            },
            .active_status_display => {
                t.status_display = value;
                self.odd = true;
            },
            .soft_reset => {
                t.softReset();
                self.lose(.rare);
            },
            .full_reset => {
                t.fullReset();
                self.homed = true;
                self.cleared = true;
                self.lose(.rare);
            },
        }
    }
};
const Stream = ghostty.Stream(Handler);

const Side = struct {
    terminal: ghostty.Terminal,
    stream: Stream,
    /// All output so far. Everything before `base` is complete, and `pending`
    /// is the rest: the start of a sequence or of a character.
    at: u64 = 0,
    base: u64 = 0,
    open: bool = false,
    pending: std.ArrayList(u8) = .empty,
    broken: bool = false,

    fn start(self: *Side, gpa: mem.Allocator, cols: u16, rows: u16, newest: bool) !void {
        self.at = 0;
        self.base = 0;
        self.open = false;
        self.pending = .empty;
        self.broken = false;
        // Zero would disable the scrollback and with it the check for scrolling.
        self.terminal = try .init(std.Io.failing, gpa, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = 1 });
        self.stream = .init(.{ .allocator = gpa, .handler = .{ .terminal = &self.terminal, .newest = newest } });
        self.stream.parser.osc_parser.max_allocating_bytes = longest;
    }
    fn stop(self: *Side, gpa: mem.Allocator) void {
        self.stream.deinit();
        self.terminal.deinit(gpa);
        self.pending.deinit(gpa);
    }
    fn advance(side: *Side, watch: ?*Mirror, input: []const u8) void {
        const stream = &side.stream;
        const h = &stream.handler;
        var rest = input;
        while (rest.len != 0) {
            if (side.open) {
                var n: usize = 0;
                while (n < rest.len) {
                    stream.next(rest[n]);
                    n += 1;
                    if (stream.ground()) break;
                }
                side.at += n;
                const whole = side.pending.items.len == 0 and stream.ground();
                if (!whole) side.collect(rest[0..n]);
                if (!stream.ground()) return;
                if (watch) |mirror| mirror.finish(if (whole) rest[0..n] else side.pending.items);
                side.pending.clearRetainingCapacity();
                side.open = false;
                side.base = side.at;
                rest = rest[n..];
                continue;
            }
            const n = mem.findScalar(u8, rest, esc) orelse rest.len;
            begin(h);
            if (n != 0) {
                side.run(rest[0..n]);
                if (watch) |mirror| if (h.verbatim) {
                    for (rest[0..n], 1..) |byte, end| if (byte == 7) mirror.repeat(side.at + end, "\x07");
                };
                const before = side.at;
                side.at += n;
                if (watch) |mirror| if (h.lost) |reason| mirror.lose(reason);
                if (stream.ground()) {
                    side.base = side.at;
                    side.pending.clearRetainingCapacity();
                } else {
                    // The last character is incomplete and may be older than this piece.
                    const lead = mem.findLastAny(u8, rest[0..n], &leads);
                    if (lead) |i| {
                        side.base = before + i;
                        side.pending.clearRetainingCapacity();
                    }
                    side.collect(rest[lead orelse 0 .. n]);
                }
                rest = rest[n..];
                begin(h);
            }
            if (rest.len == 0) return;
            side.open = true;
            side.pending.clearRetainingCapacity();
        }
    }
    const leads = blk: {
        var result: [64]u8 = undefined;
        for (&result, 0xc0..) |*c, i| c.* = i;
        break :blk result;
    };
    fn begin(h: *Handler) void {
        h.acted = false;
        h.verbatim = false;
        h.lost = null;
        h.blind = false;
        h.cleared = false;
    }
    fn collect(side: *Side, piece: []const u8) void {
        const room = longest - side.pending.items.len;
        side.pending.appendSlice(side.terminal.gpa(), piece[0..@min(room, piece.len)]) catch {
            side.broken = true;
        };
    }
    noinline fn run(self: *Side, bytes: []const u8) void {
        self.stream.nextSlice(bytes);
    }
};

/// Exact bytes that a patch repeats. `end` is their position in the output.
const Verbatim = struct { end: u64, len: usize };
const longest = 65536;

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
    fn background(self: Row, cell: *const Cell) Style.Color {
        return switch (cell.content_tag) {
            .bg_color_palette => .palette(cell.content.color_palette.data),
            .bg_color_rgb => .rgb(.{ .r = cell.content.color_rgb.r, .g = cell.content.color_rgb.g, .b = cell.content.color_rgb.b }),
            else => self.style(cell).bg_color,
        };
    }
    fn link(self: Row, cell: *const Cell) ?Link {
        if (!cell.hyperlink) return null;
        const id = self.page.lookupHyperlink(cell) orelse return null;
        const entry = self.page.hyperlink_set.get(self.page.memory, id);
        return .{ .uri = entry.uri.slice(self.page.memory), .id = switch (entry.id) {
            .explicit => |s| s.slice(self.page.memory),
            .implicit => "",
        } };
    }
    fn combining(self: Row, cell: *const Cell) []const u21 {
        return if (cell.hasGrapheme()) self.page.lookupGrapheme(cell) orelse &.{} else &.{};
    }
};
const Link = struct {
    uri: []const u8,
    id: []const u8,

    fn eql(a: ?Link, b: ?Link) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return mem.eql(u8, x.uri, y.uri) and mem.eql(u8, x.id, y.id);
    }
    fn ofCursor(screen: *const Screen) ?Link {
        const h = screen.cursor.hyperlink orelse return null;
        return .{ .uri = h.uri, .id = switch (h.id) {
            .explicit => |s| s,
            .implicit => "",
        } };
    }
};

fn sameCell(a: Row, b: Row, x: usize) bool {
    const p = &a.cells[x];
    const q = &b.cells[x];
    if ((p.wide == .spacer_tail) != (q.wide == .spacer_tail)) return false;
    if (p.wide == .spacer_tail) return true; // the wide half speaks for both
    if (!p.hasText()) return !q.hasText() and a.background(p) == b.background(q);
    return q.hasText() and p.codepoint() == q.codepoint() and (p.wide == .wide) == (q.wide == .wide) and
        a.style(p).eql(b.style(q)) and mem.eql(u21, a.combining(p), b.combining(q)) and Link.eql(a.link(p), b.link(q));
}
fn sameRow(a: Row, b: Row) bool {
    const plain = !(a.head.managedMemory() or b.head.managedMemory());
    // A small build of mem.eql would compare byte by byte.
    if (plain) for (a.cells, b.cells) |p, q| {
        if (@as(u64, @bitCast(p)) != @as(u64, @bitCast(q))) break;
    } else return true;
    // Both terminals number their styles alone, and neighbors often share one.
    var known: [2]u16 = .{ 0, 0 };
    for (a.cells, b.cells, 0..) |*p, *q, x| {
        const simple = look(p) == look(q) and !p.hyperlink and !q.hyperlink and !p.hasGrapheme();
        if (simple and p.style_id == known[0] and q.style_id == known[1]) continue;
        if (!sameCell(a, b, x)) return false;
        if (simple and p.hasText()) known = .{ p.style_id, q.style_id };
    }
    return true;
}
// A cell without what only its own terminal understands.
fn look(cell: *const Cell) u64 {
    var copy = cell.*;
    copy.style_id = 0;
    copy.protected = false;
    copy.semantic_content = .output;
    if (copy.wide == .spacer_head) copy.wide = .narrow;
    return @bitCast(copy);
}

fn plainSet(set: ghostty.Charset) bool {
    return set == .utf8 or set == .ascii;
}
fn sameCharset(a: *const @FieldType(Screen, "charset"), b: *const @FieldType(Screen, "charset")) bool {
    inline for (.{ "g0", "g1", "g2", "g3" }) |slot| {
        const x = @field(a.charsets, slot);
        const y = @field(b.charsets, slot);
        if (x != y and !(plainSet(x) and plainSet(y))) return false;
    }
    return a.gl == b.gl;
}
fn sameSaved(a: *const Screen, b: *const Screen) bool {
    const x = a.saved_cursor orelse return b.saved_cursor == null;
    const y = b.saved_cursor orelse return false;
    return x.x == y.x and x.y == y.y and x.style.eql(y.style) and x.pending_wrap == y.pending_wrap and
        x.origin == y.origin and sameCharset(&x.charset, &y.charset);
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
const mouse_modes = modeBits(&.{ "mouse_event_x10", "mouse_event_normal", "mouse_event_button", "mouse_event_any", "mouse_format_utf8", "mouse_format_sgr", "mouse_format_urxvt", "mouse_format_sgr_pixels" });
// Everything here has its own step. The screen modes only say how we got here.
const special_modes = mouse_modes | screen_modes | modeBits(&.{ "origin", "insert", "wraparound", "enable_left_and_right_margin", "cursor_blinking", "synchronized_output", "keypad_keys" });
const alternate_modes = modeBits(&.{ "alt_screen_legacy", "alt_screen", "alt_screen_save_cursor_clear_enter" });
const screen_modes = alternate_modes | modeBits(&.{ "save_cursor", "132_column", "enable_mode_3" });

/// A position to restore: the real cursor or the one that DECSC saved.
const Target = struct {
    x: u16,
    y: u16,
    pending: bool,
    origin: bool,
    style: Style,
    charset: *const @FieldType(Screen, "charset"),
};

/// One terminal: what the user's terminal should show now. It repairs what
/// somebody else has written there. Do not move: the stream points into it.
pub const Copy = struct {
    gpa: mem.Allocator,
    side: Side = undefined,
    /// The bytes of the last answer.
    out: std.ArrayList(u8) = .empty,
    /// The first and the last disturbed row.
    damage: ?[2]u16 = null,
    broken: bool = false,

    // While something is painted.
    wanted: *Side = undefined, // the picture we want, usually our own
    fed: usize = 0,
    pen: Style = .{},
    link: ?Link = null,
    row: usize = none,
    col: usize = none,
    careful: bool = false,
    /// Let wrapped lines wrap again. Only on an empty primary screen.
    flow: bool = false,
    clusters: bool = false,
    const none = std.math.maxInt(usize);

    pub fn start(self: *Copy, gpa: mem.Allocator, cols: u16, rows: u16) !void {
        self.* = .{ .gpa = gpa };
        self.wanted = &self.side;
        try self.side.start(gpa, cols, rows, false);
    }
    pub fn stop(self: *Copy) void {
        self.side.stop(self.gpa);
        self.out.deinit(self.gpa);
    }
    /// What the user's terminal gets, except the bytes of answers.
    pub fn feed(self: *Copy, input: []const u8) void {
        self.side.advance(null, input);
    }
    pub fn resize(self: *Copy, cols: u16, rows: u16) !void {
        try self.side.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
    }

    /// May a notice be drawn now? Not within a sequence, a character or a
    /// synchronized frame. A repair works anywhere, but there the user might
    /// not see the notice, or see it only together with a torn sequence.
    pub fn calm(self: *const Copy) bool {
        return self.side.stream.ground() and !self.side.terminal.modes.get(.synchronized_output) and
            self.side.terminal.screens.active.charset.single_shift == null;
    }
    /// Somebody wrote to this row of the user's terminal and left the cursor
    /// and the colors anywhere. To hit the right row a notice has to begin like
    /// `notice`; the repair undoes that too.
    pub fn disturb(self: *Copy, row: u16) void {
        const old = self.damage orelse .{ row, row };
        self.damage = .{ @min(old[0], row), @max(old[1], row) };
    }
    pub const notice = "\x18\x1b[?69l\x1b[r\x1b[?6l\x1b[4l\x1b[?7l\x1b(B\x0f\x1b[m";
    /// The bytes in `out` undo every disturbance. Exact output goes on after them.
    pub fn repair(self: *Copy) ?Reason {
        self.out.clearRetainingCapacity();
        return self.mend();
    }

    fn switches(self: *Copy, which: Bits, values: Bits) void {
        for (mode_tags, 0..) |tag, i| {
            const bit = @as(Bits, 1) << @intCast(i);
            if (which & bit == 0) continue;
            self.print("\x1b[{s}{d}{s}", .{ if (tag.ansi) "" else "?", tag.value, if (values & bit != 0) "h" else "l" });
        }
    }

    /// The bytes in `out` switch off what the remote program has switched on, for
    /// a user who quits while offline. The rest of the terminal stays as it is.
    /// The copy executes them too, so call this last.
    pub fn quit(self: *Copy) void {
        self.out.clearRetainingCapacity();
        self.fed = 0;
        const t = &self.side.terminal;
        if (!self.side.stream.ground()) self.put("\x18");
        if (t.modes.get(.synchronized_output)) self.put("\x1b[?2026l");
        for (0..2) |_| {
            const s = t.screens.active;
            const x = s.cursor.x;
            const y = s.cursor.y;
            const r = t.scrolling_region;
            const homes = t.modes.get(.origin) or r.top != 0 or r.bottom != t.rows - 1 or t.modes.get(.enable_left_and_right_margin);
            self.neutral(.known);
            if (homes) self.go(y, x);
            if (s.kitty_keyboard.idx != 0) self.print("\x1b[<{d}u", .{s.kitty_keyboard.idx});
            if (s.kitty_keyboard.flags[0].int() != 0) self.put("\x1b[=0u");
            const have: Bits = @bitCast(t.modes.values);
            const usual: Bits = @bitCast(t.modes.default);
            const alternate = s != t.screens.get(.primary).?;
            self.switches((have ^ usual) & ~special_modes, usual);
            self.switches(have & mouse_modes, 0);
            if (t.modes.get(.keypad_keys)) self.put("\x1b>");
            if (!t.cursor.is_default) self.put("\x1b[0 q") else if (t.modes.get(.cursor_blinking) != t.modes.default.cursor_blinking) self.put("\x1b[?12l");
            if (alternate) self.switches(have & alternate_modes, 0);
            self.sync();
            if (!alternate) break;
        }
        if (t.flags.modify_other_keys_2) self.put("\x1b[>4m");
        if (t.flags.mouse_shift_capture == .true) self.put("\x1b[>0s");
        if (t.mouse_shape != .text) self.put("\x1b]22;\x1b\\");
        if (t.colors.palette.mask.count() != 0) self.put("\x1b]104\x1b\\");
        inline for (.{ "foreground", "background", "cursor" }, 110..) |name, number| {
            if (@field(t.colors, name).override != null) self.print("\x1b]{d}\x1b\\", .{number});
        }
        self.sync();
    }

    // Paints the disturbed rows as our copy still has them. Our copy executes it
    // only at the end, so every step here reads the state from before.
    fn mend(self: *Copy) ?Reason {
        if (self.broken or self.side.broken) return .failed;
        const range = self.damage orelse return null;
        const c = &self.side;
        const s = c.terminal.screens.active;
        var first: usize = range[0];
        var last: usize = range[1];
        if (c.pending.items.len == longest) return .big;
        if (s.protected_mode != .off) return .rare; // erasing would skip cells
        if (!c.stream.ground() and !c.open) {
            // The start of a character came out as a replacement character.
            if (s.cursor.pending_wrap) return .cursor;
            first = @min(first, s.cursor.y);
            last = @max(last, s.cursor.y);
        }
        self.careful = true;
        if (!c.stream.ground()) self.put("\x18"); // some terminals act on half a title
        self.neutral(.unknown);
        for (first..@min(last + 1, c.terminal.rows)) |y| {
            const row: Row = .of(s, y);
            self.paintRow(y, row, null);
        }
        self.margins();
        self.place(s, cursor(c), true);
        self.finally(.ofCursor(s));
        self.begun(c);
        self.damage = null;
        self.fed = 0;
        self.sync();
        return null;
    }
    // Repeat the start of an incomplete sequence or character.
    fn begun(self: *Copy, side: *const Side) void {
        const raw = side.pending.items;
        // Controls outside of a string have been executed already.
        var string = !side.open;
        for (raw, 1..) |*byte, next| {
            if (byte.* == esc) string = next < raw.len and mem.findScalar(u8, "]P_^X", raw[next]) != null;
            if (string or byte.* >= 0x20 or byte.* == esc) self.put(byte[0..1]);
        }
    }

    fn half(row: Row, x: usize) usize {
        return if (x > 0 and row.cells[x].wide == .spacer_tail) x - 1 else x;
    }

    fn cursor(side: *const Side) Target {
        const s = side.terminal.screens.active;
        return .{ .x = s.cursor.x, .y = s.cursor.y, .pending = s.cursor.pending_wrap, .origin = side.terminal.modes.get(.origin), .style = s.cursor.style, .charset = &s.charset };
    }
    // Output.
    fn put(self: *Copy, bytes: []const u8) void {
        self.out.appendSlice(self.gpa, bytes) catch {
            self.broken = true;
        };
    }

    fn print(self: *Copy, comptime format: []const u8, args: anytype) void {
        // Titles and links are the only long parts, and Ghostty limits both.
        var buf: [96]u8 = undefined;
        self.put(std.fmt.bufPrint(&buf, format, args) catch {
            const text = std.fmt.allocPrint(self.gpa, format, args) catch {
                self.broken = true;
                return;
            };
            defer self.gpa.free(text);
            return self.put(text);
        });
    }

    fn rgb(self: *Copy, comptime what: []const u8, args: anytype, c: ghostty.color.RGB) void {
        self.print("\x1b]" ++ what ++ "rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", args ++ .{ c.r, c.g, c.b });
    }

    // Our copy of the user's terminal executes what we have written.
    fn sync(self: *Copy) void {
        self.side.run(self.out.items[self.fed..]);
        self.fed = self.out.items.len;
    }

    fn go(self: *Copy, y: usize, x: usize) void {
        if (self.row == y and self.col == x) return;
        if (self.row == y) self.print("\x1b[{d}G", .{x + 1}) else if (x == 0) self.print("\x1b[{d}H", .{y + 1}) else self.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
        self.row = y;
        self.col = x;
    }
    // Painting needs plain characters, absolute positions and no margins.
    fn neutral(self: *Copy, what: enum { known, resized, unknown }) void {
        const c = &self.side.terminal;
        const s = c.screens.active;
        const r = c.scrolling_region;
        const all = what == .unknown;
        if (all or s.cursor.hyperlink != null) self.put("\x1b]8;;\x1b\\");
        if (all or !s.cursor.style.default()) self.put("\x1b[m");
        if (all or s.charset.gl != .G0) self.put("\x0f");
        if (all or !plainSet(s.charset.charsets.g0)) self.put("\x1b(B");
        if (all or c.modes.get(.insert)) self.put("\x1b[4l");
        if (all or !c.modes.get(.wraparound)) self.put("\x1b[?7h");
        if (all or c.modes.get(.origin)) self.put("\x1b[?6l");
        if (what != .known or c.modes.get(.enable_left_and_right_margin)) self.put("\x1b[?69l");
        if (what != .known or r.top != 0 or r.bottom != c.rows - 1) self.put("\x1b[r");
        if (what != .unknown) self.sync();
        self.clusters = c.modes.get(.grapheme_cluster);
        self.pen = .{};
        self.link = null;
        self.row = none;
    }

    fn cluster(self: *Copy, on: bool) void {
        if (self.clusters == on) return;
        self.put(if (on) "\x1b[?2027h" else "\x1b[?2027l");
        self.clusters = on;
    }

    // Without an old row every cell is drawn.
    fn paintRow(self: *Copy, y: usize, a: Row, old: ?Row) void {
        const cols = a.cells.len;
        var drawn: usize = 0;
        var x: usize = 0;
        while (x < cols) {
            const cell = &a.cells[x];
            const width: usize = if (cell.wide == .wide) 2 else 1;
            if (old) |b| if (sameCell(a, b, x) and (width == 1 or sameCell(a, b, x + 1))) {
                x += width;
                continue;
            };
            // Half of a wide character without the other: nothing to draw.
            if (cell.wide == .spacer_tail) {
                x += 1;
                continue;
            }
            if (!cell.hasText()) {
                x = self.erase(y, a, old, x);
                continue;
            }
            // Repeating a few equal characters is shorter than moving.
            if (self.row == y and self.col < x and x - self.col <= 3) {
                for (a.cells[self.col..x]) |*skipped| {
                    if (!skipped.hasText() or skipped.hyperlink or !safe(skipped) or skipped.wide != .narrow or !a.style(skipped).eql(self.pen)) break;
                } else if (self.link == null) {
                    for (a.cells[self.col..x]) |*skipped| self.character(skipped.codepoint());
                    self.col = x;
                }
            }
            self.go(y, x);
            self.draw(a, x);
            x += width;
            // Only a known width tells where the line really is.
            drawn = if (safe(cell)) x else 0;
        }
        // The next character wraps by itself, and the line stays one line.
        if (self.flow and a.head.wrap and y + 1 < self.side.terminal.rows) {
            const next: Row = .of(self.wanted.terminal.screens.get(.primary).?, y + 1);
            const full = drawn == cols or (drawn != 0 and drawn == cols - 1 and a.cells[drawn].wide == .spacer_head and next.cells[0].wide == .wide);
            if (full and next.cells[0].hasText()) {
                self.row = y + 1;
                self.col = 0;
            }
        }
    }

    fn erase(self: *Copy, y: usize, a: Row, old: ?Row, from: usize) usize {
        const color = a.background(&a.cells[from]);
        var end = from;
        var changed = from;
        while (end < a.cells.len and !a.cells[end].hasText() and a.cells[end].wide != .spacer_tail and a.background(&a.cells[end]) == color) : (end += 1) {
            if (old == null or !sameCell(a, old.?, end)) changed = end + 1;
        }
        self.go(y, from);
        var style = self.pen;
        style.bg_color = color;
        self.sgr(style);
        self.hyper(null);
        if (end == a.cells.len) self.put("\x1b[K") else if (changed - from == 1) self.put("\x1b[X") else self.print("\x1b[{d}X", .{changed - from});
        return changed;
    }

    fn character(self: *Copy, cp: u21) void {
        var buf: [4]u8 = undefined;
        self.put(buf[0 .. std.unicode.utf8Encode(cp, &buf) catch return]);
    }

    fn draw(self: *Copy, row: Row, x: usize) void {
        const cell = &row.cells[x];
        const more = row.combining(cell);
        if (self.careful) {
            // Without clusters Ghostty attaches exactly the characters of no width.
            var on = more.len != 0 and (cell.wide == .wide) != (ghostty.unicode.codepointWidth(cell.codepoint()) == 2);
            for (more) |cp| on = on or ghostty.unicode.codepointWidth(cp) != 0;
            self.cluster(on);
        }
        self.hyper(row.link(cell));
        self.sgr(row.style(cell));
        self.character(cell.codepoint());
        for (more) |cp| self.character(cp);
        self.col = x + 1 + @intFromBool(cell.wide == .wide);
        // Terminals disagree about the width of some characters.
        if (more.len != 0 or !safe(cell) or self.col >= row.cells.len) self.row = none;
    }

    // Every terminal gives these the same width.
    fn safe(cell: *const Cell) bool {
        if (cell.hasGrapheme()) return false;
        const cp = cell.codepoint();
        if (cell.wide == .wide) return (cp >= 0x3041 and cp <= 0x9fff) or (cp >= 0xac00 and cp <= 0xd7a3) or (cp >= 0xff01 and cp <= 0xff60);
        return (cp >= 0x20 and cp < 0x7f) or (cp >= 0xa0 and cp < 0x300 and cp != 0xad) or (cp >= 0x370 and cp < 0x483) or
            (cp >= 0x2010 and cp < 0x2028) or (cp >= 0x2190 and cp < 0x2300) or (cp >= 0x2500 and cp < 0x25a0) or (cp >= 0x2800 and cp < 0x2900);
    }

    fn hyper(self: *Copy, link: ?Link) void {
        if (Link.eql(self.link, link)) return;
        self.link = link;
        const l = link orelse return self.put("\x1b]8;;\x1b\\");
        self.put("\x1b]8;");
        if (l.id.len != 0) {
            self.put("id=");
            self.put(l.id);
        }
        self.put(";");
        self.put(l.uri);
        self.put("\x1b\\");
    }

    fn sgr(self: *Copy, to: Style) void {
        if (self.pen.eql(to)) return;
        var change: [96]u8 = undefined;
        var fresh: [96]u8 = undefined;
        const a = codes(&change, self.pen, to);
        // The underline color has its own sequence. Together they are too many
        // parameters for some terminals, and unknown to others.
        if (a.len != 0) {
            fresh[0..2].* = "0;".*;
            const b = fresh[0 .. 2 + codes(fresh[2..], .{}, to).len];
            const reset = a.len > b.len or to.default();
            self.print("\x1b[{s}m", .{if (to.default()) "" else mem.trimEnd(u8, if (reset) b else a, ";")});
            if (reset) self.pen.underline_color = .none;
        }
        if (to.underline_color != self.pen.underline_color) switch (to.underline_color.value()) {
            .none => self.put("\x1b[59m"),
            .palette => |i| self.print("\x1b[58:5:{d}m", .{i}),
            .rgb => |c| self.print("\x1b[58:2::{d}:{d}:{d}m", .{ c.r, c.g, c.b }),
        };
        self.pen = to;
    }

    fn codes(buf: []u8, from: Style, to: Style) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        var f = from.flags;
        const g = to.flags;
        if ((f.bold and !g.bold) or (f.faint and !g.faint)) {
            w.writeAll("22;") catch {};
            f.bold = false;
            f.faint = false;
        }
        inline for (.{ "bold", "faint", "italic", "blink", "inverse", "invisible", "strikethrough", "overline" }, .{ 1, 2, 3, 5, 7, 8, 9, 53 }, .{ 0, 0, 23, 25, 27, 28, 29, 55 }) |name, on, off| {
            if (@field(f, name) != @field(g, name)) w.print("{d};", .{@as(u8, if (@field(g, name)) on else off)}) catch {};
        }
        if (f.underline != g.underline) switch (g.underline) {
            .none => w.writeAll("24;") catch {},
            .single => w.writeAll("4;") catch {},
            else => |u| w.print("4:{d};", .{@backingInt(u)}) catch {},
        };
        if (from.fg_color != to.fg_color) colorCode(&w, to.fg_color, 30);
        if (from.bg_color != to.bg_color) colorCode(&w, to.bg_color, 40);
        return w.buffered();
    }

    fn colorCode(w: *std.Io.Writer, color: Style.Color, first: u8) void {
        (switch (color.value()) {
            .none => w.print("{d};", .{first + 9}),
            .palette => |i| if (i < 8) w.print("{d};", .{first + i}) else if (i < 16) w.print("{d};", .{first + 52 + i}) else w.print("{d};5;{d};", .{ first + 8, i }),
            .rgb => |c| w.print("{d};2;{d};{d};{d};", .{ first + 8, c.r, c.g, c.b }),
        }) catch {};
    }

    fn margins(self: *Copy) void {
        const t = &self.wanted.terminal;
        const r = t.scrolling_region;
        if (r.top != 0 or r.bottom != t.rows - 1) self.print("\x1b[{d};{d}r", .{ r.top + 1, r.bottom + 1 });
        if (t.modes.get(.enable_left_and_right_margin)) {
            self.put("\x1b[?69h");
            if (r.left != 0 or r.right != t.cols - 1) self.print("\x1b[{d};{d}s", .{ r.left + 1, r.right + 1 });
        }
        self.row = none;
    }

    fn place(self: *Copy, screen: *const Screen, t: Target, live: bool) void {
        const region = self.wanted.terminal.scrolling_region;
        const row: Row = .of(screen, t.y);
        if (t.origin) self.put("\x1b[?6h");
        const dy = if (t.origin) region.top else 0;
        const dx = if (t.origin) region.left else 0;
        self.row = none;
        var x: usize = t.x;
        // Write the last character again. Then a full line is about to wrap, and
        // a repetition or an accent that follows finds its character.
        const again = t.pending or (live and self.wanted.stream.handler.typing() and x > 0 and row.cells[x - 1].wide != .spacer_head);
        if (again) x = half(row, if (t.pending) x else x - 1);
        const wide = row.cells[x].wide == .wide;
        const fits = t.pending or (x + 1 + @intFromBool(wide) == t.x and t.x != region.right + 1);
        const inside = fits and (!t.origin or (t.y >= dy and x >= dx));
        const redraw = again and inside and row.cells[x].hasText();
        if (!redraw) x = t.x;
        self.go(t.y -| dy, x -| dx);
        if (redraw) {
            self.draw(row, x);
            if (!t.pending and self.row == none) self.print("\x1b[{d}G", .{t.x - dx + 1});
        }
        self.sgr(t.style);
        const sets = t.charset;
        inline for (.{ "g0", "g1", "g2", "g3" }, "()*+") |slot, designate| {
            const want = @field(sets.charsets, slot);
            // neutral() has made the first set plain.
            const have = if (designate == '(') .ascii else @field(self.side.terminal.screens.active.charset.charsets, slot);
            if (want != have and !(plainSet(want) and plainSet(have))) self.put(&.{ esc, designate, switch (want) {
                .dec_special => '0',
                .british => 'A',
                else => 'B',
            } });
        }
        switch (sets.gl) {
            .G0 => {},
            .G1 => self.put("\x0e"),
            .G2 => self.put("\x1bn"),
            .G3 => self.put("\x1bo"),
        }
    }

    // What would have disturbed the painting.
    fn finally(self: *Copy, link: ?Link) void {
        const modes = &self.wanted.terminal.modes;
        self.hyper(link);
        self.cluster(modes.get(.grapheme_cluster));
        if (modes.get(.insert)) self.put("\x1b[4h");
        if (!modes.get(.wraparound)) self.put("\x1b[?7l");
    }
};

/// Do not move: the streams point into it.
pub const Mirror = struct {
    gpa: mem.Allocator,
    newest: Side = undefined,
    /// The shown terminal and the pen.
    user: Copy = undefined,

    /// The last thing that a repaint would lose ended here.
    lost_at: u64 = 0,
    lost: Reason = .sequence,
    /// By screen: what the user sees may differ from what Ghostty drew.
    blind: [2]bool = @splat(false),
    resized: [2]bool = @splat(false),
    bytes: std.ArrayList(u8) = .empty,
    verbatim: std.ArrayList(Verbatim) = .empty,

    pub fn create(gpa: mem.Allocator, cols: u16, rows: u16) !*Mirror {
        const self = try gpa.create(Mirror);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa };
        try self.newest.start(gpa, cols, rows, true);
        errdefer self.newest.stop(gpa);
        try self.user.start(gpa, cols, rows);
        return self;
    }
    pub fn destroy(self: *Mirror) void {
        self.newest.stop(self.gpa);
        self.user.stop();
        self.bytes.deinit(self.gpa);
        self.verbatim.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// PTY output, in any pieces.
    pub fn feed(self: *Mirror, input: []const u8) void {
        self.newest.advance(self, input);
    }
    /// The user's terminal gets these exact bytes, in the order of the output.
    pub fn served(self: *Mirror, input: []const u8) void {
        self.user.feed(input);
        self.forget();
    }

    fn lose(self: *Mirror, reason: Reason) void {
        self.lost = reason;
        self.lost_at = self.newest.at;
    }
    fn repeat(self: *Mirror, end: u64, raw: []const u8) void {
        if (raw.len == longest or self.bytes.items.len + raw.len > longest) {
            self.bytes.clearRetainingCapacity();
            self.verbatim.clearRetainingCapacity();
            return self.lose(.big);
        }
        self.bytes.appendSlice(self.gpa, raw) catch return self.lose(.big);
        self.verbatim.append(self.gpa, .{ .end = end, .len = raw.len }) catch return self.lose(.big);
    }

    // One complete sequence has been handled.
    fn finish(self: *Mirror, raw: []const u8) void {
        const h = &self.newest.stream.handler;
        const screen: usize = @backingInt(self.newest.terminal.screens.active_key);
        if (h.verbatim) self.repeat(self.newest.at, raw);
        if (!h.acted) {
            // Ghostty ignored it. The user's terminal may not.
            h.lose(.unknown);
            h.blind = mem.startsWith(u8, raw, "\x1b]1337;File") or mem.startsWith(u8, raw, "\x1b]1337;Multi") or
                mem.startsWith(u8, raw, "\x1b]66;") or (raw[1] == '[' and mem.findScalar(u8, raw, '$') != null);
        }
        if (raw[1] == '_' and mem.find(u8, raw, "a=q") == null) h.blind = true;
        if (h.lost) |reason| self.lose(reason);
        if (h.cleared and (self.blind[screen] or self.resized[screen])) {
            self.blind[screen] = false;
            self.resized[screen] = false;
            // The user's terminal has to be cleared as well before we may skip.
            self.lose(.blind);
        }
        if (h.blind) self.blind[screen] = true;
    }

    fn forget(self: *Mirror) void {
        var n: usize = 0;
        var len: usize = 0;
        while (n < self.verbatim.items.len and self.verbatim.items[n].end <= self.user.side.at) : (n += 1) len += self.verbatim.items[n].len;
        if (n == 0) return;
        self.verbatim.replaceRangeAssumeCapacity(0, n, &.{});
        self.bytes.replaceRangeAssumeCapacity(0, len, &.{});
    }

    /// The user's terminal has a new size. What it did to its text is unknown.
    pub fn resize(self: *Mirror, cols: u16, rows: u16) !void {
        for ([_]*Side{ &self.newest, &self.user.side }) |side| {
            try side.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
        }
        self.newest.stream.handler.homed = false;
        self.resized = @splat(true);
    }

    /// `next` is output that follows the served bytes. We need it when those end
    /// inside a sequence. `anyway` accepts an incomplete synchronized frame.
    /// The answer is binding: from here on `shown` includes it.
    pub fn catchUp(self: *Mirror, next: []const u8, anyway: bool) Answer {
        self.user.out.clearRetainingCapacity();
        const c = &self.user.side;
        const damaged = self.user.mend();
        var n: usize = 0;
        while (!c.stream.ground() and n < next.len) : (n += 1) self.user.feed(next[n..][0..1]);
        self.user.put(next[0..n]);
        self.user.fed = self.user.out.items.len;
        self.forget();
        const key = self.newest.terminal.screens.active_key;
        const full = key == .alternate and self.resized[@backingInt(key)];
        if (c.stream.ground() and self.newest.base <= c.at and !full and damaged == null) return .{ .position = c.at };
        if (damaged orelse self.refusal(anyway)) |reason|
            return .{ .position = c.at, .refused = reason, .again = if (c.at < self.lost_at) self.lost_at else self.newest.at };
        if (!self.patch(if (full) .resized else .shown)) {
            self.user.broken = true;
            self.user.out.items.len = self.user.fed;
            return .{ .position = c.at, .refused = .failed };
        }
        self.arrive();
        return .{ .position = c.at };
    }
    // The shown terminal is now where the last complete output ended.
    fn arrive(self: *Mirror) void {
        self.user.side.at = self.newest.base;
        self.user.side.base = self.newest.base;
        self.forget();
    }

    /// Paints everything for a user who comes back with another terminal.
    /// What was in it moves into its own scrollback.
    pub fn restore(self: *Mirror) !Answer {
        self.user.out.clearRetainingCapacity();
        const t = &self.newest.terminal;
        const refused: ?Reason = if (self.newest.broken) .failed else if (self.newest.pending.items.len == longest) .big else null;
        if (refused) |reason| return .{ .position = self.user.side.at, .refused = reason, .again = self.newest.at };
        self.user.side.stop(self.gpa);
        self.user.broken = false;
        errdefer self.user.broken = true;
        try self.user.side.start(self.gpa, t.cols, t.rows, false);
        self.bytes.clearRetainingCapacity();
        self.verbatim.clearRetainingCapacity();
        self.user.damage = null;
        self.user.fed = 0;
        self.user.put(Copy.notice);
        self.user.put("\x1b[?7h\x1b[999;1H");
        for (0..t.rows) |_| self.user.put("\n");
        self.user.put("\x1b[H");
        // Ghostty ends both with a zero.
        if (t.title.items.len != 0) self.user.print("\x1b]2;{s}\x1b\\", .{mem.trimEnd(u8, t.title.items, "\x00")});
        if (t.pwd.items.len != 0) self.user.print("\x1b]7;{s}\x1b\\", .{mem.trimEnd(u8, t.pwd.items, "\x00")});
        var changed = t.colors.palette.mask.iterator(.{});
        while (changed.next()) |i| self.user.rgb("4;{d};", .{i}, t.colors.palette.current[i]);
        inline for (.{ "foreground", "background", "cursor" }, 10..) |name, number| {
            if (@field(t.colors, name).override) |value| self.user.rgb("{d};", .{number}, value);
        }
        if (t.mouse_shape != .text) self.user.print("\x1b]22;{s}\x1b\\", .{@tagName(t.mouse_shape)});
        if (t.flags.modify_other_keys_2) self.user.put("\x1b[>4;2m");
        if (t.flags.mouse_shift_capture == .true) self.user.put("\x1b[>1s");
        self.user.sync();
        // An imperfect picture beats none, and we know what is imperfect.
        _ = self.patch(.empty);
        self.blind = @splat(false);
        self.resized = @splat(false);
        self.user.begun(&self.newest);
        self.user.feed(self.user.out.items[self.user.fed..]);
        self.user.side.at = self.newest.at;
        self.forget();
        return .{ .position = self.user.side.at, .refused = if (self.user.broken) .failed else null };
    }

    fn refusal(self: *Mirror, anyway: bool) ?Reason {
        const n = &self.newest;
        const c = &self.user.side;
        const h = &n.stream.handler;
        const key = n.terminal.screens.active_key;
        const now = n.terminal.screens.active;
        if (n.broken) return .failed;
        if (!c.stream.ground() or (!n.stream.ground() and h.acted)) return .sequence;
        if (self.lost_at > self.user.side.at) return self.lost;
        // Reverse wrap looks at the marks of wrapped lines, and a patch loses those.
        if (h.odd or n.terminal.modes.get(.reverse_wrap) or n.terminal.modes.get(.reverse_wrap_extended)) return .rare;
        if (self.blind[@backingInt(key)]) return .blind;
        if (n.terminal.modes.get(.synchronized_output) and !anyway) return .frame;
        if (now.charset.single_shift != null or c.terminal.screens.active.charset.single_shift != null) return .cursor;
        if (!self.possible(now, Copy.cursor(n), true)) return .cursor;
        // DECSC would tell the user's terminal, but its slot is the program's.
        // Only entering the alternate screen saves the cursor by itself.
        if (key == .primary and !sameSaved(now, c.terminal.screens.get(.primary).?)) return .cursor;
        if (n.terminal.screens.get(.alternate)) |alternate| {
            const old = c.terminal.screens.get(.alternate);
            if (if (old) |o| !sameSaved(alternate, o) else alternate.saved_cursor != null) return .cursor;
            // Out of sight, but the next program there would inherit it.
            const keyboard = if (old) |o| o.kitty_keyboard else @FieldType(Screen, "kitty_keyboard"){};
            if (key == .primary and c.terminal.screens.active_key == .primary and (!meta.eql(alternate.kitty_keyboard, keyboard) or alternate.cursor.style.bg_color != if (old) |o| o.cursor.style.bg_color else Style.Color.none)) return .rare;
        }
        const primary = n.terminal.screens.get(.primary).?;
        const old = c.terminal.screens.get(.primary).?;
        if (key == .primary or !samePrimary(primary, old)) {
            if (self.blind[0]) return .blind;
            if (self.resized[0]) return .resized;
            if (primary.saved_cursor) |*saved| if (!self.possible(primary, savedTarget(saved), false)) return .cursor;
            if (!unwrapped(primary, old)) return .wrapped;
        }
        return null;
    }
    fn unwrapped(new: *const Screen, old: *const Screen) bool {
        for (0..new.pages.rows) |y| {
            const a: Row = .of(new, y);
            const b: Row = .of(old, y);
            if (a.head.wrap != b.head.wrap or (a.head.wrap and !sameRow(a, b))) return false;
        }
        return true;
    }
    fn samePrimary(a: *const Screen, b: *const Screen) bool {
        if (!sameSaved(a, b) or !meta.eql(a.kitty_keyboard, b.kitty_keyboard) or a.cursor.cursor_style != b.cursor.cursor_style) return false;
        for (0..a.pages.rows) |y| {
            const p: Row = .of(a, y);
            const q: Row = .of(b, y);
            if (p.head.wrap != q.head.wrap or !sameRow(p, q)) return false;
        }
        return true;
    }
    // A pending wrap needs its character at the edge, origin mode a cursor inside the margins.
    fn possible(self: *Mirror, screen: *const Screen, t: Target, live: bool) bool {
        const region = self.newest.terminal.scrolling_region;
        if (t.origin and (t.y < region.top or t.y > region.bottom or t.x < region.left or t.x > region.right)) return false;
        const row: Row = .of(screen, t.y);
        const edge = if (t.x <= region.right) region.right else self.newest.terminal.cols - 1;
        if (t.pending and (t.x != edge or !row.cells[Copy.half(row, t.x)].hasText())) return false;
        const stack = &screen.kitty_keyboard;
        if (live) for (stack.flags[@as(usize, stack.idx) + 1 ..]) |f| if (f.int() != 0) return false;
        return true;
    }
    fn savedTarget(s: *const Screen.SavedCursor) Target {
        return .{ .x = s.x, .y = s.y, .pending = s.pending_wrap, .origin = s.origin, .style = s.style, .charset = &s.charset };
    }

    fn patch(self: *Mirror, start: enum { shown, resized, empty }) bool {
        const restoring = start == .empty;
        self.user.wanted = &self.newest;
        defer self.user.wanted = &self.user.side;
        const n = &self.newest.terminal;
        const c = &self.user.side.terminal;
        const frames = !restoring and self.newest.stream.handler.frames;
        if (frames and !c.modes.get(.synchronized_output)) self.user.put("\x1b[?2026h");
        self.user.put(self.bytes.items);
        self.verbatim.clearRetainingCapacity();
        self.bytes.clearRetainingCapacity();
        self.user.sync();
        if (start == .resized) {
            self.user.neutral(.resized);
            self.user.put("\x1b[2J");
            self.resized[1] = false;
        }
        for (0..3) |round| {
            // Later rounds only see cells that the first could not settle.
            self.user.careful = round != 0;
            self.user.neutral(.known);
            self.user.cluster(n.modes.get(.grapheme_cluster));
            const primary = n.screens.get(.primary).?;
            const old = c.screens.get(.primary).?;
            if (n.screens.active_key == .primary or !samePrimary(primary, old)) {
                if (c.screens.active_key == .alternate) {
                    const alternate = n.screens.get(.alternate).?;
                    self.keys(alternate, c.screens.active);
                    self.user.sgr(alternate.cursor.style); // see Handler.mode
                    self.user.put("\x1b[?1049l");
                    self.user.sync();
                    self.user.neutral(.known);
                }
                self.user.flow = restoring and round == 0;
                self.paint(primary, old);
                self.user.flow = false;
                self.keys(primary, old);
            }
            if (n.screens.active_key == .alternate) {
                if (c.screens.active_key == .primary) {
                    // Entering saves the cursor again. Stand where it was saved.
                    if (primary.saved_cursor) |*saved| {
                        self.user.margins();
                        self.user.place(primary, savedTarget(saved), false);
                    }
                    self.shape(primary, old);
                    self.user.put("\x1b[?1049h");
                    self.user.sync();
                    self.user.neutral(.known);
                }
                const now = n.screens.active;
                self.paint(now, c.screens.active);
                self.keys(now, c.screens.active);
            }
            self.state(restoring);
            if (self.user.broken) return false;
            if (self.same(restoring)) return true;
        }
        return false;
    }

    fn same(self: *Mirror, restoring: bool) bool {
        const n = &self.newest.terminal;
        const c = &self.user.side.terminal;
        const a = n.screens.active;
        const b = c.screens.active;
        if (n.screens.active_key != c.screens.active_key) return false;
        const x: Bits = @bitCast(n.modes.values);
        const y: Bits = @bitCast(c.modes.values);
        const ignored = screen_modes | if (restoring) comptime modeBits(&.{"synchronized_output"}) else 0;
        if ((x ^ y) & ~ignored != 0) return false;
        if (n.flags.mouse_event != c.flags.mouse_event or n.flags.mouse_format != c.flags.mouse_format) return false;
        if (!meta.eql(n.scrolling_region, c.scrolling_region)) return false;
        if (a.cursor.x != b.cursor.x or a.cursor.y != b.cursor.y or a.cursor.pending_wrap != b.cursor.pending_wrap) return false;
        if (!a.cursor.style.eql(b.cursor.style) or a.cursor.cursor_style != b.cursor.cursor_style) return false;
        if (!sameCharset(&a.charset, &b.charset) or !Link.eql(.ofCursor(a), .ofCursor(b))) return false;
        for (0..n.cols) |i| if (n.tabstops.get(i) != c.tabstops.get(i)) return false;
        const primary = n.screens.get(.primary).?;
        const old = c.screens.get(.primary).?;
        for (0..n.rows) |i| {
            if (!sameRow(.of(primary, i), .of(old, i))) return false;
            if (!restoring and Row.of(primary, i).head.wrap != Row.of(old, i).head.wrap) return false;
            if (a != primary and !sameRow(.of(a, i), .of(b, i))) return false;
        }
        if (!restoring and !(sameSaved(primary, old) and sameSaved(a, b))) return false;
        return meta.eql(a.kitty_keyboard, b.kitty_keyboard) and meta.eql(primary.kitty_keyboard, old.kitty_keyboard);
    }

    fn paint(self: *Mirror, new: *const Screen, old: *const Screen) void {
        // Never on the primary screen, where it could reach the scrollback.
        if (!self.user.careful and new != self.newest.terminal.screens.get(.primary).?) self.scroll(new, old);
        for (0..3) |_| {
            for (0..new.pages.rows) |y| {
                const a: Row = .of(new, y);
                const b: Row = .of(old, y);
                if (!sameRow(a, b)) self.user.paintRow(y, a, b);
            }
            if (self.user.fed == self.user.out.items.len) break;
            // Overwriting half of a wide character erases the other half.
            self.user.sync();
        }
    }

    // If most changed rows are old rows at another height, move them first.
    fn scroll(self: *Mirror, new: *const Screen, old: *const Screen) void {
        const rows = new.pages.rows;
        if (rows > 256) return;
        var changed: usize = 0;
        for (0..rows) |y| changed += @intFromBool(!sameRow(.of(new, y), .of(old, y)));
        if (changed < 3) return;
        var before: [256]u64 = undefined;
        var after: [256]u64 = undefined;
        for (0..rows) |y| {
            before[y] = hash(.of(old, y));
            after[y] = hash(.of(new, y));
        }
        var best: usize = 2; // two rows pay for the sequence
        var shift: usize = 0;
        var up = true;
        var top: usize = 0;
        var bottom: usize = 0;
        for (1..rows) |d| for ([_]bool{ true, false }) |direction| {
            // The longest stretch that gains, gaps included.
            var gain: isize = 0;
            var start: usize = 0;
            for (0..rows - d) |i| {
                const to = if (direction) i else i + d;
                const from = if (direction) i + d else i;
                if (gain <= 0) {
                    gain = 0;
                    start = i;
                }
                if (after[to] == before[to]) gain -= 1;
                if (after[to] == before[from] and after[to] != 0) gain += 1;
                if (gain > best) {
                    best = @intCast(gain);
                    shift = d;
                    up = direction;
                    top = start;
                    bottom = i + d;
                }
            }
        };
        if (shift == 0) return;
        self.user.print("\x1b[{d};{d}r\x1b[{d}{s}\x1b[r", .{ top + 1, bottom + 1, shift, if (up) "S" else "T" });
        self.user.row = Copy.none;
        self.user.sync();
    }
    // Zero for an empty row. Equal rows of both terminals have equal hashes.
    fn hash(row: Row) u64 {
        var sum: u64 = 0;
        var used: u64 = 0;
        var id: u16 = 0;
        var style: u64 = 0;
        for (row.cells) |*cell| {
            const bits = look(cell);
            used |= bits;
            if (cell.style_id != id) {
                const all = row.style(cell).bits();
                id = cell.style_id;
                style = @truncate(all ^ (all >> 64) *% 0x9e3779b97f4a7c15);
            }
            sum = ((sum ^ bits) *% 0xd6e8feb86659fd93) ^ style;
            sum ^= sum >> 32;
        }
        return if (used == 0) 0 else sum | 1;
    }

    fn keys(self: *Mirror, new: *const Screen, old: *const Screen) void {
        const a = &new.kitty_keyboard;
        if (meta.eql(a.*, old.kitty_keyboard)) return;
        self.user.put("\x1b[<8u");
        if (a.flags[0].int() != 0) self.user.print("\x1b[={d}u", .{a.flags[0].int()});
        for (a.flags[1 .. @as(usize, a.idx) + 1]) |f| self.user.print("\x1b[>{d}u", .{f.int()});
    }

    // Ghostty keeps a shape for each screen, others only one.
    fn shape(self: *Mirror, new: *const Screen, old: *const Screen) void {
        const n = &self.newest.terminal;
        const c = &self.user.side.terminal;
        const a = &new.cursor;
        const b = &old.cursor;
        const blink = n.modes.get(.cursor_blinking);
        if (a.cursor_style != b.cursor_style or n.cursor.is_default != c.cursor.is_default) {
            const steady: u8 = switch (a.cursor_style) {
                .block, .block_hollow => 2,
                .underline => 4,
                .bar => 6,
            };
            const plain = n.cursor.is_default and a.cursor_style == n.cursor.default_style;
            self.user.print("\x1b[{d} q", .{if (plain) 0 else steady - @intFromBool(blink)});
            if (plain and blink) self.user.put("\x1b[?12h");
        } else if (blink != c.modes.get(.cursor_blinking)) self.user.put(if (blink) "\x1b[?12h" else "\x1b[?12l");
    }

    fn state(self: *Mirror, restoring: bool) void {
        self.user.sync();
        const n = &self.newest.terminal;
        const c = &self.user.side.terminal;
        const now = n.screens.active;
        const want: Bits = @bitCast(n.modes.values);
        const have: Bits = @bitCast(c.modes.values);
        self.user.switches((want ^ have) & ~special_modes, want);
        if (n.modes.get(.keypad_keys) != c.modes.get(.keypad_keys)) self.user.put(if (n.modes.get(.keypad_keys)) "\x1b=" else "\x1b>");
        if ((want ^ have) & mouse_modes != 0 or n.flags.mouse_event != c.flags.mouse_event or n.flags.mouse_format != c.flags.mouse_format) {
            // The last one set is the one that counts, and any reset stops it.
            self.user.switches(have & mouse_modes, 0);
            const event: Bits = switch (n.flags.mouse_event) {
                .none => 0,
                .x10 => comptime modeBits(&.{"mouse_event_x10"}),
                .normal => comptime modeBits(&.{"mouse_event_normal"}),
                .button => comptime modeBits(&.{"mouse_event_button"}),
                .any => comptime modeBits(&.{"mouse_event_any"}),
            };
            const format: Bits = switch (n.flags.mouse_format) {
                .x10 => 0,
                .utf8 => comptime modeBits(&.{"mouse_format_utf8"}),
                .sgr => comptime modeBits(&.{"mouse_format_sgr"}),
                .urxvt => comptime modeBits(&.{"mouse_format_urxvt"}),
                .sgr_pixels => comptime modeBits(&.{"mouse_format_sgr_pixels"}),
            };
            self.user.switches(want & mouse_modes & ~(event | format), want);
            const events = comptime modeBits(&.{ "mouse_event_x10", "mouse_event_normal", "mouse_event_button", "mouse_event_any" });
            for ([_]Bits{ events, mouse_modes & ~events }, [_]Bits{ event, format }) |all, active| {
                const off = all & ~want;
                if (active == 0 and want & all != 0) self.user.switches(off & (~off +% 1), 0);
                self.user.switches(active, active);
            }
        }
        self.shape(now, c.screens.active);
        const tabs = for (0..n.cols) |x| {
            if (n.tabstops.get(x) != c.tabstops.get(x)) break true;
        } else false;
        if (tabs) {
            self.user.put("\x1b[3g");
            for (0..n.cols) |x| if (n.tabstops.get(x)) self.user.print("\x1b[{d}G\x1bH", .{x + 1});
        }
        self.user.clusters = n.modes.get(.grapheme_cluster);
        self.user.margins();
        self.user.place(now, Copy.cursor(&self.newest), true);
        self.user.finally(.ofCursor(now));
        self.user.sync();
        const hold = !restoring and n.modes.get(.synchronized_output);
        if (hold != c.modes.get(.synchronized_output)) self.user.put(if (hold) "\x1b[?2026h" else "\x1b[?2026l");
        self.user.sync();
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
    const mirror = try Mirror.create(testing.allocator, 20, 4);
    defer mirror.destroy();
    var user: [2]User = undefined;
    for (&user) |*u| try u.start(20, 4);
    defer for (&user) |*u| u.stop();
    mirror.feed(all[0 .. shown.len + skipped.len]);
    mirror.served(shown);
    const got = mirror.catchUp(skipped, false);
    try testing.expectEqual(expected, got.refused);
    user[0].write(shown);
    user[0].write(mirror.user.out.items);
    user[0].write(all[@intCast(got.position)..]);
    user[1].write(all);
    if (got.refused) |_| try testing.expect(got.again > got.position or got.refused.? == .frame or got.again == shown.len + skipped.len);
    try expectSame(&user[1], &user[0]);
}

test "what a patch carries and what it refuses" {
    const alternate = "\x1b[?1049h\x1b[2Jold";
    const cases = [_]struct { []const u8, []const u8, []const u8, ?Reason }{
        // The end of the output may lie inside a sequence or a character.
        .{ alternate, "\x1b[Hnew\x1b[3", "1mred", null },
        .{ alternate, "\x1b[Hnew\xe4\xbd", "\xa0", null },
        .{ alternate, "\x1b[Hnew\x1b[\x07", "1mx", .sequence },
        .{ alternate ++ "\x1b[4", ";1mbold\x1b[H", "x", null },
        .{ alternate ++ "\x1b[4:", "3;58:2::1:2:3mcurly\x1b[H", "x", null },
        .{ alternate, "x", "\u{301}y", null },
        .{ alternate, "x", "\x1b[3b", null },
        .{ alternate, "\x1b[2;20Hx", "y", null },
        .{ alternate, "\x1b[?2026h\x1b[Hhalf", "\x1b[?2026l", .frame },
        .{ alternate, "\x1b[?2026h\x1b[Hwhole\x1b[?2026l", "", null },
        // The primary screen: only what does not reach the scrollback.
        .{ "10%", "\r20%\r30%", "\r40%", null },
        .{ "a\r\nb\r\nc\r\nd", "\r\ne", "", .scroll },
        .{ "a", "\x1b[H\x1b[2J", "", .scroll },
        .{ "a", "\x1b[4;20Hxy", "", .scroll },
        .{ "a line that wraps once more", "\x1b[Hy", "", .wrapped },
        .{ "a\x1b[?1049h", "b\x1b[?1049l", "c", null },
        .{ "a", "bc\x1b[?1049hd", "e\x1b[?1049lf", null },
        // Verbatim.
        .{ alternate, "\x1b]2;title\x07\x07\x1b]52;c;aGk=\x07\x1b[c\x1b]9;note\x07", "", null },
        .{ alternate, "\x1b]4;1;rgb:12/34/56\x07\x1b]11;#102030\x07\x1b]10;?\x07\x1b]104;2\x07\x1b]12;red\x07", "", null },
        // Only the user's terminal knows.
        .{ "a", "\x1b[3J", "b", null },
        .{ "a", "\x1b[?1049h\x1b[3J", "b", .scroll },
        .{ alternate, "\x1b[6n", "", .query },
        .{ alternate, "\x1b[?2026$p", "", .query },
        .{ alternate, "\x1bP+q544e\x1b\\", "", .string },
        .{ alternate, "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\", "", .string },
        .{ alternate ++ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\", "text", "", .blind },
        .{ alternate ++ "\x1bPq#0~\x1b\\", "text", "", .blind },
        .{ alternate ++ "\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\\x1b[2J", "text", "", null },
        .{ alternate ++ "\x1b_Gi=1,a=q,f=24,s=1,v=1;AAAA\x1b\\", "text", "", null },
        .{ alternate, "\x1b]1337;File=inline=1:AA\x07", "", .unknown },
        .{ alternate, "\x1b[?7777h", "", .unknown },
        .{ alternate ++ "\x1b[65;1;1;2;2$x", "text", "", .blind },
        .{ alternate, "\x1b[?1000s", "", .rare },
        .{ alternate, "\x1bc", "", .rare },
        .{ alternate, "\x1b[!p", "", .rare },
        .{ "", "\x1b]133;A\x07$ ", "", .rare },
        .{ alternate, "\x1b[2;2H\x1b7\x1b[H", "\x1b8x", .cursor },
        .{ alternate ++ "\x1b7", "\x1b[Habc", "\x1b8x", null },
        // Modes and other state.
        .{ alternate, "\x1b[?1000h\x1b[?1006h\x1b[?2004h\x1b[?1h\x1b=\x1b[>5u\x1b[>4;2m\x1b[?1004h", "", null },
        .{ alternate ++ "\x1b[?1003h\x1b[?1006h\x1b[>5u", "\x1b[?1003l\x1b[?1002h\x1b[<u\x1b[=3u", "", null },
        .{ alternate, "\x1b[5 q\x1b[?25l", "", null },
        .{ alternate ++ "\x1b[4 q", "\x1b[0 q\x1b[?12h", "", null },
        .{ alternate, "\x1b[2;3r\x1b[?6h\x1b[2;4H", "\nx", null },
        .{ alternate, "\x1b[?69h\x1b[5;9s\x1b[2;3r\x1b[2;7H", "ab\ncd\n\nx", null },
        .{ alternate, "\x1b(0\x1b)A\x0elqk", "#\x0fq", null },
        .{ alternate, "\x1b[4h\x1b[?7l\x1b[H", "ins", null },
        .{ alternate, "\x1b[3g\x1b[1;5H\x1bH\r", "\tx", null },
        .{ alternate, "\x1b]8;id=a;http://x\x07link", "more\x1b]8;;\x07", null },
        .{ alternate, "\x1b[44m\x1b[2J\x1b[2;3H\x1b[4X\x1b[m\x1b[3H\x1b[41m\x1b[K", "x", null },
        .{ alternate ++ "\x1b[H你好你好", "\x1b[1;2Hx\x1b[1;6H世", "y", null },
        .{ alternate, "\x1b[?2027h👨‍👩‍👧 ❤️ 🇩🇪", "x", null },
        .{ alternate, "\x1b[?1047h", "", .rare },
        .{ alternate, "\x1b[1\"q", "x", .rare },
    };
    for (cases) |c| try skip(c[0], c[1], c[2], c[3]);
}

test "a scrolled screen needs few bytes" {
    const mirror = try Mirror.create(testing.allocator, 80, 24);
    defer mirror.destroy();
    mirror.feed("\x1b[?1049h");
    for (0..24) |i| {
        var buf: [96]u8 = undefined;
        mirror.feed(try std.fmt.bufPrint(&buf, "\x1b[{d}HLine {d} with some text about nothing at all", .{ i + 1, i * 7919 }));
    }
    _ = mirror.catchUp("\x1b[?1049h", false);
    mirror.feed("\x1b[24H\nthe only new line");
    try testing.expectEqual(null, mirror.catchUp("\x1b[24H\n", false).refused);
    try testing.expect(mirror.user.out.items.len < 60);
}

test "after a resize the alternate screen is painted anew" {
    const mirror = try Mirror.create(testing.allocator, 20, 4);
    defer mirror.destroy();
    const before = "\x1b[?1049hsome text\x1b[3;2Hmore";
    mirror.feed(before);
    mirror.served(before);
    try mirror.resize(12, 5);
    try testing.expectEqual(null, mirror.catchUp("", false).refused);
    var user: [2]User = undefined;
    for (&user) |*u| try u.start(12, 5);
    defer for (&user) |*u| u.stop();
    user[0].write("\x1b[?1049h\x1b[2;4rgarbage\x1b[5Hgarbage\x1b[31m");
    user[0].write("\x1b[m"); // the pen is known
    user[0].write(mirror.user.out.items);
    user[1].write(before);
    try expectSame(&user[1], &user[0]);
}

test "a notice and its repair, without a server" {
    // Mouse, margins, colors, half a sequence: the program is in the middle of it.
    for ([_][]const u8{ "", "\x1b[?1049h\x1b[2;3r\x1b[?6h\x1b[4h", "a\r\nb\x1b[31;1m", "\x1b(0", "\x1b]8;id=a;http://x\x07" }) |start| {
        for ([_][]const u8{ "", "\x1b[3", "\xe4\xbd", "\x1b]2;tit" }, [_][]const u8{ "", "2mx", "\xa0", "le\x07" }) |half, rest| {
            var copy: Copy = undefined;
            try copy.start(testing.allocator, 20, 4);
            defer copy.stop();
            var user: [2]User = undefined;
            for (&user) |*u| try u.start(20, 4);
            defer for (&user) |*u| u.stop();
            for ([_][]const u8{ start, "text", half }) |piece| {
                copy.feed(piece);
                for (&user) |*u| u.write(piece);
            }
            try testing.expectEqual(half.len == 0, copy.calm());
            user[0].write(Copy.notice ++ "\x1b[1H\x1b[7mno connection\x1b[K");
            copy.disturb(0);
            try testing.expectEqual(null, copy.repair());
            user[0].write(copy.out.items);
            for (&user) |*u| u.write(rest);
            try expectSame(&user[1], &user[0]);
        }
    }
    var copy: Copy = undefined;
    try copy.start(testing.allocator, 20, 4);
    defer copy.stop();
    copy.feed("\x1b[?2026h");
    try testing.expect(!copy.calm());
}

fn restored(output: []const u8, user: *User) !void {
    const mirror = try Mirror.create(testing.allocator, user.terminal.cols, user.terminal.rows);
    defer mirror.destroy();
    mirror.feed(output);
    const got = try mirror.restore();
    try testing.expectEqual(null, got.refused);
    try testing.expectEqual(output.len, got.position);
    try testing.expect(mem.find(u8, mirror.user.out.items, "2026h") == null);
    user.write(mirror.user.out.items);
}

test "return with another terminal" {
    const outputs = [_][]const u8{
        "\x1b]2;title\x07\x1b]7;file://host/dir\x07\x1b]11;#102030\x07\x1b]4;3;#010203\x07text",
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
        "\x1b[?1003h\x1b[?2004h\x1b]4;1;#123456\x07\x1b]10;#123456\x07\x1b]11;#123456\x07\x1b]12;#123456\x07\x1b]22;pointer\x07",
        "\x1b[2;3r\x1b[3;5H\x1b]8;;http://x\x07",
        "\x1b[?47h\x1b[?1000htext",
        "nothing",
    };
    for (programs) |program| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(program, .lower)});
        var copy: Copy = undefined;
        try copy.start(testing.allocator, 20, 4);
        defer copy.stop();
        var user: [2]User = undefined;
        for (&user) |*u| try u.start(20, 4);
        defer for (&user) |*u| u.stop();
        const before = "$ program\r\n";
        copy.feed(before ++ "\x1b[>1u"); // the program that started it had this
        copy.feed(program);
        user[0].write(before ++ "\x1b[>1u");
        user[0].write(program);
        copy.quit();
        user[0].write(copy.out.items);
        user[1].write(before);
        const a = &user[0].terminal;
        const b = &user[1].terminal;
        try testing.expectEqual(b.screens.active_key, a.screens.active_key);
        try testing.expectEqual(b.modes.values, a.modes.values);
        try testing.expectEqual(b.scrolling_region, a.scrolling_region);
        try testing.expectEqual(b.flags.mouse_event, a.flags.mouse_event);
        try testing.expectEqual(b.flags.modify_other_keys_2, a.flags.modify_other_keys_2);
        try testing.expectEqual(b.mouse_shape, a.mouse_shape);
        try testing.expectEqual(@as(usize, 0), a.colors.palette.mask.count());
        try testing.expect(a.colors.background.override == null and a.colors.foreground.override == null and a.colors.cursor.override == null);
        const s = a.screens.active;
        try testing.expectEqual(@as(u3, 0), s.kitty_keyboard.idx);
        try testing.expect(s.cursor.style.default() and s.cursor.hyperlink == null and s.cursor.cursor_style == .block);
        try testing.expect(sameCharset(&s.charset, &b.screens.active.charset));
        // The text of the primary screen stays, and so does the place in it.
        if (mem.startsWith(u8, program, "\x1b[?1049h")) try expectSame(&user[1], &user[0]);
        if (mem.startsWith(u8, program, "\x1b[2;3r")) try testing.expect(s.cursor.x == 4 and s.cursor.y == 2);
        if (mem.eql(u8, program, "nothing")) try testing.expectEqualStrings("\x1b[<1u", copy.out.items);
    }
}

test "images of any length in bounded memory" {
    const mirror = try Mirror.create(testing.allocator, 20, 4);
    defer mirror.destroy();
    const piece: [16384]u8 = @splat('A');
    for ([_][]const u8{ "\x1b_Ga=T,f=24,s=1,v=1;", "\x1bPq", "\x1b]1337;File=:", "\x1b]52;c;" }) |start| {
        mirror.feed(start);
        mirror.served(start);
        for (0..64) |_| {
            mirror.feed(&piece);
            mirror.served(&piece);
        }
        try testing.expect(mirror.newest.pending.capacity <= 2 * longest and mirror.user.side.pending.capacity <= 2 * longest);
        try testing.expectEqual(.sequence, mirror.catchUp("", false).refused.?);
        mirror.feed("\x1b\\");
        mirror.served("\x1b\\");
    }
    // Too long to repeat, so it blocks once and no longer.
    try testing.expectEqual(@as(usize, 0), mirror.bytes.items.len);
}

test "resize with thousands of wrapped links and with prompts" {
    const mirror = try Mirror.create(testing.allocator, 80, 24);
    defer mirror.destroy();
    var buf: [128]u8 = undefined;
    for (0..4000) |i| {
        const bytes = try std.fmt.bufPrint(&buf, "\x1b]8;;http://example.com/{d}\x1b\\link {d}\x1b]8;;\x1b\\\r\x1b]133;A\x07$ ", .{ i, i });
        mirror.feed(bytes);
        mirror.served(bytes);
    }
    for ([_][2]u16{ .{ 7, 24 }, .{ 200, 3 }, .{ 1, 1 }, .{ 80, 24 } }) |size| {
        try mirror.resize(size[0], size[1]);
        _ = mirror.catchUp("", false);
        try testing.expectEqual(null, (try mirror.restore()).refused);
    }
}
