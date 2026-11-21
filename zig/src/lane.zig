const std = @import("std");
const policy = @import("policy.zig");

pub const MAX_F2F_TEXT = 2000;
pub const F2F_HISTORY = 200;

pub const Message = struct {
    id: u32,
    from: []const u8,
    text: []const u8,
    at: i64,
    host: bool = false,
};

// The f2f lane. It holds lines and nothing else: there is no path from here to
// the pane.
pub const Lane = struct {
    gpa: std.mem.Allocator,
    msgs: std.ArrayList(Message) = .empty,
    next_id: u32 = 1,

    pub fn init(gpa: std.mem.Allocator) Lane {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Lane) void {
        for (self.msgs.items) |m| self.free(m);
        self.msgs.deinit(self.gpa);
    }

    fn free(self: *Lane, m: Message) void {
        self.gpa.free(m.from);
        self.gpa.free(m.text);
    }

    pub fn say(self: *Lane, from: []const u8, text: []const u8, host: bool, now: i64) !?Message {
        const clean = try policy.normalize(self.gpa, text);
        if (clean.len == 0) {
            self.gpa.free(clean);
            return null;
        }
        const cut = truncateUtf16(clean, MAX_F2F_TEXT);
        const owned = if (cut.len == clean.len) clean else blk: {
            const short = try self.gpa.dupe(u8, cut);
            self.gpa.free(clean);
            break :blk short;
        };
        const msg: Message = .{ .id = self.next_id, .from = try self.gpa.dupe(u8, from), .text = owned, .at = now, .host = host };
        self.next_id += 1;
        try self.msgs.append(self.gpa, msg);
        if (self.msgs.items.len > F2F_HISTORY) self.free(self.msgs.orderedRemove(0));
        return msg;
    }

    // Lines an earlier server kept, cleaned again and cut to the history.
    pub fn restore(self: *Lane, msgs: []const Message) !void {
        const from = msgs.len -| F2F_HISTORY;
        for (msgs[from..]) |m| {
            const clean = try policy.normalize(self.gpa, m.text);
            const cut = truncateUtf16(clean, MAX_F2F_TEXT);
            const owned = try self.gpa.dupe(u8, cut);
            self.gpa.free(clean);
            try self.msgs.append(self.gpa, .{ .id = m.id, .from = try self.gpa.dupe(u8, m.from), .text = owned, .at = m.at, .host = m.host });
            self.next_id = @max(self.next_id, m.id + 1);
        }
    }

    pub fn history(self: *const Lane) []const Message {
        return self.msgs.items;
    }
};

// JS's slice(0, n) counted UTF-16 units; this never splits a codepoint.
fn truncateUtf16(text: []const u8, max: usize) []const u8 {
    var units: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch return text).iterator();
    var end: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch break;
        const w: usize = if (cp >= 0x10000) 2 else 1;
        if (units + w > max) break;
        units += w;
        end += slice.len;
    }
    return text[0..end];
}

test "restore keeps ids and continues after them" {
    var lane: Lane = .init(std.testing.allocator);
    defer lane.deinit();
    try lane.restore(&.{ .{ .id = 7, .from = "a", .text = "kept\nline", .at = 1 } });
    try std.testing.expectEqualStrings("kept line", lane.history()[0].text);
    try std.testing.expectEqual(@as(u32, 8), (try lane.say("b", "next", false, 2)).?.id);
}

test "lines are normalized, capped and kept to the history" {
    var lane: Lane = .init(std.testing.allocator);
    defer lane.deinit();
    try std.testing.expect((try lane.say("a", "  \n ", false, 1)) == null);
    const m = (try lane.say("a", "hi\nthere", false, 1)).?;
    try std.testing.expectEqualStrings("hi there", m.text);
    for (0..F2F_HISTORY + 5) |_| _ = try lane.say("b", "x", false, 2);
    try std.testing.expectEqual(@as(usize, F2F_HISTORY), lane.history().len);
    const long = try std.testing.allocator.alloc(u8, MAX_F2F_TEXT + 10);
    defer std.testing.allocator.free(long);
    @memset(long, 'y');
    try std.testing.expectEqual(@as(usize, MAX_F2F_TEXT), (try lane.say("c", long, false, 3)).?.text.len);
}
