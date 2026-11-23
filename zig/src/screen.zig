const std = @import("std");
const vt = @import("ghostty-vt");

pub const State = enum { dialog, busy, prompt, unknown };

const DIALOG = [_][]const u8{ "Enter to confirm", "Esc to cancel", "Esc to reject", "Esc to go back" };
const BUSY = [_][]const u8{"esc to interrupt"};
const MARKER = "❯";
const RULE_CHAR = "─";

// Two views of the same rows. `plain` is every glyph on screen. `typed` drops
// faint cells: claude paints its tab-to-accept suggestion into the empty box in
// dim text, and only the style tells it apart from a draft.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    plain: []const []const u8,
    typed: []const []const u8,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    pub fn state(self: Snapshot) State {
        return classify(self.plain);
    }

    pub fn draft(self: Snapshot) ?[]const u8 {
        return readPromptBox(self.typed);
    }
};

pub fn snapshot(gpa: std.mem.Allocator, t: *vt.Terminal) !Snapshot {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const pages = &t.screens.active.pages;
    const plain = try alloc.alloc([]const u8, t.rows);
    const typed = try alloc.alloc([]const u8, t.rows);

    for (0..t.rows) |y| {
        var all: std.ArrayList(u8) = .empty;
        var undimmed: std.ArrayList(u8) = .empty;
        for (0..t.cols) |x| {
            const cell = pages.getCell(.{ .active = .{ .x = @intCast(x), .y = @intCast(y) } }) orelse continue;
            if (cell.cell.wide == .spacer_tail or cell.cell.wide == .spacer_head) continue;
            const cp: u21 = if (cell.cell.hasText() and !isBlank(cell.cell.codepoint())) cell.cell.codepoint() else ' ';
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch 1;
            try all.appendSlice(alloc, buf[0..len]);
            const faint = cell.cell.hasText() and cell.style().flags.faint;
            try undimmed.appendSlice(alloc, if (faint) " " else buf[0..len]);
        }
        plain[y] = std.mem.trimEnd(u8, all.items, " ");
        typed[y] = std.mem.trimEnd(u8, undimmed.items, " ");
    }

    var rows: usize = t.rows;
    while (rows > 0 and plain[rows - 1].len == 0) rows -= 1;

    return .{ .arena = arena, .plain = plain[0..rows], .typed = typed[0..rows] };
}

// JS trim() strips every Unicode space, and claude draws its cursor in the
// empty box as a no-break space.
fn isBlank(cp: u21) bool {
    return switch (cp) {
        0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

pub const Mirror = struct {
    data: []u8,
    x: u16,
    y: u16,
};

// The visible screen as rows of text and SGR, what capture-pane -e gave the
// browser to seed its mirror with; the cursor is sent beside it.
pub fn mirror(gpa: std.mem.Allocator, t: *vt.Terminal) !Mirror {
    const pages = &t.screens.active.pages;
    const top = pages.pin(.{ .active = .{ .x = 0, .y = 0 } }) orelse return error.NoScreen;
    const bottom = pages.pin(.{ .active = .{ .x = t.cols - 1, .y = t.rows - 1 } }) orelse return error.NoScreen;
    var formatter: vt.formatter.ScreenFormatter = .init(t.screens.active, .{ .emit = .vt, .trim = true });
    formatter.content = .{ .selection = vt.Selection.init(top, bottom, false) };
    formatter.extra = .none;
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try formatter.format(&out.writer);
    const cursor = t.screens.active.cursor;
    return .{ .data = try out.toOwnedSlice(), .x = cursor.x, .y = @intCast(cursor.y) };
}

// The pane plus what scrolled off it, the last `wanted` lines, as VT.
pub fn scrollback(gpa: std.mem.Allocator, t: *vt.Terminal, wanted: usize) ![]u8 {
    var formatter: vt.formatter.ScreenFormatter = .init(t.screens.active, .{ .emit = .vt, .trim = true });
    formatter.extra = .none;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try formatter.format(&out.writer);
    const all = std.mem.trimEnd(u8, out.writer.buffered(), "\r\n");
    var start = all.len;
    var lines: usize = 0;
    while (start > 0 and lines < wanted) {
        start -= 1;
        if (all[start] == '\n') {
            lines += 1;
            if (lines == wanted) {
                start += 1;
                break;
            }
        }
    }
    return gpa.dupe(u8, all[start..]);
}

// Rows scrolled off the top of the active screen, and whether that screen is
// the alternate one, where a full-screen program runs and nothing is kept.
pub const History = struct { size: usize, alternate: bool };

pub fn history(t: *vt.Terminal) History {
    const pages = &t.screens.active.pages;
    return .{
        .size = pages.total_rows -| pages.rows,
        .alternate = t.screens.active_key == .alternate,
    };
}

// Whether the box still holds the message just typed into it. The box wraps
// and breaks words anywhere, so whitespace is ignored, and only the head of the
// text is compared: claude reflows and decorates the rest.
pub fn boxHolds(box: ?[]const u8, text: []const u8) bool {
    const held = box orelse return false;
    var want: [40]u8 = undefined;
    var n: usize = 0;
    for (text) |ch| {
        if (n == want.len) break;
        if (!std.ascii.isWhitespace(ch)) {
            want[n] = ch;
            n += 1;
        }
    }
    if (n == 0) return false;
    var i: usize = 0;
    for (held) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        if (i == n) return true;
        if (ch != want[i]) return false;
        i += 1;
    }
    return i == n;
}

fn startsWithAfterSpace(line: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), prefix);
}

fn isRule(line: []const u8) bool {
    var rest = std.mem.trimStart(u8, line, " ");
    var n: usize = 0;
    while (std.mem.startsWith(u8, rest, RULE_CHAR)) : (n += 1) rest = rest[RULE_CHAR.len..];
    return n >= 20;
}

// The input box is a marker directly under the box's top rule. Markers further
// up are echoes of earlier turns, so the lowest one in the window is taken.
fn promptBoxLine(lines: []const []const u8) ?usize {
    const from = lines.len -| 7;
    var i = lines.len;
    const index = while (i > from) {
        i -= 1;
        if (startsWithAfterSpace(lines[i], MARKER)) break i;
    } else return null;
    if (index <= from or !isRule(lines[index - 1])) return null;
    return index;
}

pub fn readPromptBox(lines: []const []const u8) ?[]const u8 {
    const index = promptBoxLine(lines) orelse return null;
    const line = std.mem.trimStart(u8, lines[index], " ");
    return std.mem.trim(u8, line[MARKER.len..], " ");
}

fn anyIn(lines: []const []const u8, needles: []const []const u8) bool {
    for (lines) |line| for (needles) |needle| {
        if (std.ascii.findIgnoreCase(line, needle) != null) return true;
    };
    return false;
}

// A dialog hint counts from the input box down; above it, it is transcript.
pub fn classify(lines: []const []const u8) State {
    const box = promptBoxLine(lines);
    const modal = if (box) |b| lines[b - 1 ..] else lines;
    if (anyIn(modal, &DIALOG)) return .dialog;
    if (anyIn(lines, &BUSY)) return .busy;
    if (box != null) return .prompt;
    return .unknown;
}

test "the mirror reproduces the visible screen, colours included" {
    var t: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 40, .rows = 6 });
    defer t.deinit(testing.allocator);
    var stream = t.vtStream();
    defer stream.deinit();
    for (0..10) |i| {
        var line: [32]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&line, "scrolled {d}\r\n", .{i}));
    }
    stream.nextSlice("\x1b[1;31mred\x1b[0m and \x1b[2mdim\x1b[0m");

    const m = try mirror(testing.allocator, &t);
    defer testing.allocator.free(m.data);
    try testing.expect(std.mem.indexOf(u8, m.data, "scrolled 4") == null);
    try testing.expect(std.mem.indexOf(u8, m.data, "\x1b[") != null);

    var copy: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 40, .rows = 6 });
    defer copy.deinit(testing.allocator);
    var replay = copy.vtStream();
    defer replay.deinit();
    const crlf = try std.mem.replaceOwned(u8, testing.allocator, m.data, "\n", "\r\n");
    defer testing.allocator.free(crlf);
    replay.nextSlice(crlf);
    var snap_a = try snapshot(testing.allocator, &t);
    defer snap_a.deinit();
    var snap_b = try snapshot(testing.allocator, &copy);
    defer snap_b.deinit();
    try testing.expectEqual(snap_a.plain.len, snap_b.plain.len);
    for (snap_a.plain, snap_b.plain) |a, b| try testing.expectEqualStrings(a, b);
    for (snap_a.typed, snap_b.typed) |a, b| try testing.expectEqualStrings(a, b);
    try testing.expectEqual(@as(u16, 11), m.x);
    try testing.expectEqual(@as(u16, 5), m.y);
}

test "scrollback reaches what scrolled off, and no further than asked" {
    var t: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 40, .rows = 5 });
    defer t.deinit(testing.allocator);
    var stream = t.vtStream();
    defer stream.deinit();
    for (1..51) |i| {
        var line: [32]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&line, "line {d}\r\n", .{i}));
    }
    const all = try scrollback(testing.allocator, &t, 1000);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.indexOf(u8, all, "line 1\n") != null or std.mem.startsWith(u8, all, "line 1"));
    const some = try scrollback(testing.allocator, &t, 3);
    defer testing.allocator.free(some);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, some, "\n"));
    try testing.expect(std.mem.indexOf(u8, some, "line 1\n") == null);
}

test "history counts what scrolled off, and the alternate screen keeps none" {
    var t: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 40, .rows = 5 });
    defer t.deinit(testing.allocator);
    var stream = t.vtStream();
    defer stream.deinit();
    try testing.expectEqual(History{ .size = 0, .alternate = false }, history(&t));
    for (1..21) |_| stream.nextSlice("line\r\n");
    try testing.expect(history(&t).size > 0);
    stream.nextSlice("\x1b[?1049h");
    for (1..21) |_| stream.nextSlice("full\r\n");
    try testing.expectEqual(History{ .size = 0, .alternate = true }, history(&t));
}

test "the box holding our message is told from an empty one and from somebody else's" {
    try testing.expect(boxHolds("deploy the thing", "deploy the thing"));
    try testing.expect(boxHolds("deploy the  thi ng and more", "deploy the thing"));
    try testing.expect(!boxHolds("", "deploy"));
    try testing.expect(!boxHolds(null, "deploy"));
    try testing.expect(!boxHolds("something else", "deploy"));
    try testing.expect(!boxHolds("please deploy", "deploy"));
    try testing.expect(!boxHolds("deploy", "   "));
    const long = "a message far longer than the forty characters that are compared, which claude reflows";
    try testing.expect(boxHolds("a message far longer than the forty characters that are", long));
    try testing.expect(!boxHolds("a message far longer", long));
}

const testing = std.testing;
const RULE = rule: {
    var s: [200 * RULE_CHAR.len]u8 = undefined;
    for (0..200) |k| @memcpy(s[k * RULE_CHAR.len ..][0..RULE_CHAR.len], RULE_CHAR);
    const done = s;
    break :rule &done;
};

const Fixture = struct {
    t: vt.Terminal,
    snap: Snapshot,

    fn init(rows: []const []const u8) !Fixture {
        var t: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 200, .rows = 50 });
        errdefer t.deinit(testing.allocator);
        var stream = t.vtStream();
        defer stream.deinit();
        for (rows, 0..) |row, i| {
            if (i > 0) stream.nextSlice("\r\n");
            stream.nextSlice(row);
        }
        return .{ .t = t, .snap = try snapshot(testing.allocator, &t) };
    }

    fn deinit(self: *Fixture) void {
        self.snap.deinit();
        self.t.deinit(testing.allocator);
    }
};

fn expectRead(rows: []const []const u8, state: State, draft: ?[]const u8) !void {
    var f: Fixture = try .init(rows);
    defer f.deinit();
    try testing.expectEqual(state, f.snap.state());
    if (draft) |d| try testing.expectEqualStrings(d, f.snap.draft() orelse return error.NoBox) else try testing.expectEqual(@as(?[]const u8, null), f.snap.draft());
}

test "an empty input box reads as an empty draft" {
    try expectRead(&.{ "❯ Reply with exactly the word ALPHA and nothing else.", "", "● ALPHA", "", RULE, "❯ ", RULE, "  ⏸ manual mode on · ? for shortcuts" }, .prompt, "");
}

test "the cursor drawn as a no-break space is not a draft" {
    try expectRead(&.{ "● ALPHA", "", RULE, "❯ \u{a0}", RULE, "  ⏵⏵ auto mode on" }, .prompt, "");
}

test "a typed draft is read out of the input box" {
    try expectRead(&.{ "● ALPHA", "", RULE, "❯ deploy to prod", RULE, "  ⏸ manual mode on" }, .prompt, "deploy to prod");
}

test "a dim suggestion is not a draft" {
    try expectRead(&.{ "● ALPHA", "", RULE, "\x1b[39m❯ \x1b[2mnettoie les chemins obsolètes\x1b[0m", RULE, "  ⏵⏵ auto mode on" }, .prompt, "");
}

test "what was typed survives the suggestion offered after it" {
    try expectRead(&.{ RULE, "❯ deploy \x1b[2mto prod\x1b[0m", RULE, "  ⏸ manual mode on" }, .prompt, "deploy");
}

test "a coloured draft is still a draft" {
    try expectRead(&.{ RULE, "\x1b[39m❯ deploy to prod\x1b[0m", RULE, "  ⏸ manual mode on" }, .prompt, "deploy to prod");
}

test "the echo of a previous turn is not mistaken for a draft" {
    try expectRead(&.{ "❯ Reply with exactly the word ALPHA and nothing else.", "", "● ALPHA" }, .unknown, null);
}

test "a marker without a rule above it is not an input box" {
    try expectRead(&.{ "some text", "❯ not a box", "trailing" }, .unknown, null);
}

test "a running turn classifies as busy" {
    try expectRead(&.{ "❯ do a thing", "", "✻ Working...", RULE, "❯ ", RULE, "  esc to interrupt" }, .busy, "");
}

test "a dialog outranks everything else" {
    try expectRead(&.{ "  Select model", "", "    1. Default", "  ❯ 2. Opus", "", "  Enter to confirm · Esc to cancel" }, .dialog, null);
}

test "a dialog hint above the input box is transcript" {
    try expectRead(&.{ "● Usage limit reached · esc to cancel", "", "● Automatic continue cancelled", RULE, "❯ ", RULE, "  ⏵⏵ auto mode on" }, .prompt, "");
}

test "a short turn echoed just above the box does not hide it" {
    try expectRead(&.{ "❯ /model", "  ⎿  Set model to Haiku", "", RULE, "❯ ", RULE, "  ⏵⏵ auto mode on (shift+tab to cycle)" }, .prompt, "");
}
