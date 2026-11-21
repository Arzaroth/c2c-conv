const std = @import("std");
const vt = @import("ghostty-vt");

const Key = vt.input.Key;

const Named = struct { key: Key, utf8: []const u8 = "", codepoint: u21 = 0, ctrl: bool = false, shift: bool = false };

const NAMES = std.StaticStringMap(Named).initComptime(.{
    .{ "Enter", Named{ .key = .enter } },
    .{ "Esc", Named{ .key = .escape } },
    .{ "Up", Named{ .key = .arrow_up } },
    .{ "Down", Named{ .key = .arrow_down } },
    .{ "Tab", Named{ .key = .tab } },
    .{ "BTab", Named{ .key = .tab, .shift = true } },
    .{ "BSpace", Named{ .key = .backspace } },
    .{ "C-c", Named{ .key = .key_c, .codepoint = 'c', .ctrl = true } },
    .{ "C-u", Named{ .key = .key_u, .codepoint = 'u', .ctrl = true } },
    .{ "1", Named{ .key = .digit_1, .utf8 = "1", .codepoint = '1' } },
    .{ "2", Named{ .key = .digit_2, .utf8 = "2", .codepoint = '2' } },
    .{ "3", Named{ .key = .digit_3, .utf8 = "3", .codepoint = '3' } },
});

// tmux encoded named keys against the pane's modes; claude turns on cursor-key
// application mode and the kitty keyboard protocol, so a fixed table is wrong.
pub fn encode(t: *const vt.Terminal, name: []const u8, buf: []u8) ![]const u8 {
    const named = NAMES.get(name) orelse return error.UnknownKey;
    var w: std.Io.Writer = .fixed(buf);
    try vt.input.encodeKey(&w, .{
        .key = named.key,
        .utf8 = named.utf8,
        .unshifted_codepoint = named.codepoint,
        .mods = .{ .ctrl = named.ctrl, .shift = named.shift },
    }, .fromTerminal(t));
    return w.buffered();
}

test "down follows cursor-key application mode" {
    var t: vt.Terminal = try .init(std.testing.io, std.testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(std.testing.allocator);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[B", try encode(&t, "Down", &buf));
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?1h");
    try std.testing.expectEqualStrings("\x1bOB", try encode(&t, "Down", &buf));
}

test "ctrl keys under the kitty protocol claude pushes" {
    var t: vt.Terminal = try .init(std.testing.io, std.testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(std.testing.allocator);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x15", try encode(&t, "C-u", &buf));
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[>5u");
    try std.testing.expectEqualStrings("\x1b[117;5u", try encode(&t, "C-u", &buf));
    try std.testing.expectEqualStrings("1", try encode(&t, "1", &buf));
    try std.testing.expectEqualStrings("\r", try encode(&t, "Enter", &buf));
}
