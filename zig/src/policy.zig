const std = @import("std");

pub const Mode = enum { gallery, yolo };

pub const MAX_TEXT = 8000;
pub const MAX_PENDING = 50;
pub const MAX_BOZOS = 30;

pub const ALLOWED_KEYS = [_][]const u8{
    "Up", "Down", "Left", "Right", "Enter", "Escape", "Tab", "BSpace",
    "1",  "2",    "3",    "4",     "5",     "6",      "7",   "8",      "9",
};

pub const Pending = struct {
    id: u32,
    text: []const u8,
    bozo: ?[]const u8,
    at: i64,
};

pub const Event = union(enum) {
    mode: Mode,
    trust: struct { bozo: []const u8, mode: ?Mode },
    sent: struct { text: []const u8, bozo: ?[]const u8 },
    key: struct { key: []const u8, bozo: ?[]const u8 },
    queued: Pending,
    approved: Pending,
    denied: Pending,
};

pub const Submit = union(enum) {
    ignored,
    rejected: []const u8,
    send: []const u8,
    queued: u32,
};

pub const Key = union(enum) {
    rejected: []const u8,
    refused: []const u8,
    send: []const u8,
};

pub const Listener = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque, Event) void,
};

// Every check on what a bozo may do. Text it accepts is owned by the policy
// until it is released by approve or deny, after which the caller frees it.
pub const Policy = struct {
    gpa: std.mem.Allocator,
    mode: Mode = .gallery,
    trust_map: std.StringHashMapUnmanaged(Mode) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    next_id: u32 = 1,
    listener: ?Listener = null,
    now: *const fn () i64 = defaultNow,

    pub fn init(gpa: std.mem.Allocator) Policy {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Policy) void {
        var it = self.trust_map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.trust_map.deinit(self.gpa);
        for (self.pending.items) |p| self.freePending(p);
        self.pending.deinit(self.gpa);
    }

    fn emit(self: *Policy, event: Event) void {
        if (self.listener) |l| l.call(l.ctx, event);
    }

    pub fn setMode(self: *Policy, name: []const u8) !Mode {
        const next = try asMode(name);
        const changed = self.mode != next;
        self.mode = next;
        if (changed) self.emit(.{ .mode = next });
        return next;
    }

    pub fn modeFor(self: *const Policy, bozo_id: ?[]const u8) Mode {
        if (bozo_id) |id| if (self.trust_map.get(id)) |m| return m;
        return self.mode;
    }

    pub fn trustedMode(self: *const Policy, bozo_id: []const u8) ?Mode {
        return self.trust_map.get(bozo_id);
    }

    pub fn trust(self: *Policy, bozo_id: []const u8, name: []const u8) !Mode {
        const next = try asMode(name);
        const gop = try self.trust_map.getOrPut(self.gpa, bozo_id);
        const changed = !gop.found_existing or gop.value_ptr.* != next;
        if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, bozo_id);
        gop.value_ptr.* = next;
        if (changed) self.emit(.{ .trust = .{ .bozo = bozo_id, .mode = next } });
        return next;
    }

    pub fn untrust(self: *Policy, bozo_id: []const u8) bool {
        const kv = self.trust_map.fetchRemove(bozo_id) orelse return false;
        self.emit(.{ .trust = .{ .bozo = bozo_id, .mode = null } });
        self.gpa.free(kv.key);
        return true;
    }

    pub fn forget(self: *Policy, bozo_id: []const u8) void {
        if (self.trust_map.fetchRemove(bozo_id)) |kv| self.gpa.free(kv.key);
    }

    // `text` is borrowed; what is queued or sent is a normalized copy.
    pub fn submit(self: *Policy, text: []const u8, bozo: ?[]const u8, bozo_id: ?[]const u8) !Submit {
        const clean = try normalize(self.gpa, text);
        if (clean.len == 0) {
            self.gpa.free(clean);
            return .ignored;
        }
        if (utf16Len(clean) > MAX_TEXT) {
            self.gpa.free(clean);
            return .{ .rejected = "too long" };
        }
        if (self.modeFor(bozo_id) == .yolo) {
            self.emit(.{ .sent = .{ .text = clean, .bozo = bozo } });
            return .{ .send = clean };
        }
        if (self.pending.items.len >= MAX_PENDING) {
            self.gpa.free(clean);
            return .{ .rejected = "queue full" };
        }
        const entry: Pending = .{
            .id = self.next_id,
            .text = clean,
            .bozo = if (bozo) |b| try self.gpa.dupe(u8, b) else null,
            .at = self.now(),
        };
        self.next_id += 1;
        try self.pending.append(self.gpa, entry);
        self.emit(.{ .queued = entry });
        return .{ .queued = entry.id };
    }

    // Keys are a yolo capability; the whiteface is the host and may always
    // answer the pane.
    pub fn submitKey(self: *Policy, key: []const u8, bozo: ?[]const u8, bozo_id: ?[]const u8, whiteface: bool) Key {
        // The name handed back is the table's own string, which outlives the
        // message it came in.
        const named = for (ALLOWED_KEYS) |allowed| {
            if (std.mem.eql(u8, allowed, key)) break allowed;
        } else return .{ .rejected = "unknown key" };
        if (self.modeFor(bozo_id) != .yolo and !whiteface) return .{ .refused = "gallery" };
        self.emit(.{ .key = .{ .key = named, .bozo = bozo } });
        return .{ .send = named };
    }

    pub fn restore(self: *Policy, entries: []const Pending) !void {
        for (entries) |entry| {
            if (self.pending.items.len >= MAX_PENDING) break;
            const text = try normalize(self.gpa, entry.text);
            if (text.len == 0 or utf16Len(text) > MAX_TEXT or entry.id == 0) {
                self.gpa.free(text);
                continue;
            }
            try self.pending.append(self.gpa, .{
                .id = entry.id,
                .text = text,
                .bozo = if (entry.bozo) |b| try self.gpa.dupe(u8, b) else null,
                .at = entry.at,
            });
            self.next_id = @max(self.next_id, entry.id + 1);
        }
    }

    pub fn list(self: *const Policy) []const Pending {
        return self.pending.items;
    }

    fn take(self: *Policy, id: u32) ?Pending {
        for (self.pending.items, 0..) |p, i| {
            if (p.id == id) return self.pending.orderedRemove(i);
        }
        return null;
    }

    // The returned entry is the caller's to free with `freePending`.
    pub fn approve(self: *Policy, id: u32) ?Pending {
        const entry = self.take(id) orelse return null;
        self.emit(.{ .approved = entry });
        return entry;
    }

    pub fn deny(self: *Policy, id: u32) ?Pending {
        const entry = self.take(id) orelse return null;
        self.emit(.{ .denied = entry });
        return entry;
    }

    // The caller frees the slice and each entry.
    pub fn approveAll(self: *Policy) ![]Pending {
        const all = try self.pending.toOwnedSlice(self.gpa);
        for (all) |e| self.emit(.{ .approved = e });
        return all;
    }

    pub fn denyAll(self: *Policy) ![]Pending {
        const all = try self.pending.toOwnedSlice(self.gpa);
        for (all) |e| self.emit(.{ .denied = e });
        return all;
    }

    pub fn freePending(self: *Policy, entry: Pending) void {
        self.gpa.free(entry.text);
        if (entry.bozo) |b| self.gpa.free(b);
    }
};

fn defaultNow() i64 {
    return @import("clock.zig").wallMs();
}

pub fn asMode(name: []const u8) !Mode {
    if (std.mem.eql(u8, name, "gallery") or std.mem.eql(u8, name, "spectator")) return .gallery;
    if (std.mem.eql(u8, name, "yolo") or std.mem.eql(u8, name, "ring")) return .yolo;
    return error.UnknownMode;
}

// What JS's \s matches, so whitespace collapses exactly as the TS gate did.
fn isSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0B, 0x0C, '\r', ' ', 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

// C0 and C1 controls and DEL. Text goes to the PTY as bytes, so an ESC in it
// would be read by claude as the start of a key: under the kitty protocol
// ESC[13u is Enter, and a message the host approved could carry keystrokes it
// never showed.
fn isControl(cp: u21) bool {
    return cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F);
}

// A newline inside bozo text would split one message into several turns, and
// a control character would act as a key.
pub fn normalize(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const view = std.unicode.Utf8View.init(text) catch return out.toOwnedSlice(gpa);
    var it = view.iterator();
    var space = false;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch continue;
        if (isSpace(cp)) {
            space = true;
            continue;
        }
        if (isControl(cp)) continue;
        if (space and out.items.len > 0) try out.append(gpa, ' ');
        space = false;
        try out.appendSlice(gpa, slice);
    }
    return out.toOwnedSlice(gpa);
}

// The cap was measured in JS string length, which counts UTF-16 units.
pub fn utf16Len(text: []const u8) usize {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch return text.len).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

const testing = std.testing;

const Recorder = struct {
    events: std.ArrayList(std.meta.Tag(Event)) = .empty,

    fn call(ctx: *anyopaque, event: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(testing.allocator, event) catch {};
    }

    fn listener(self: *Recorder) Listener {
        return .{ .ctx = self, .call = call };
    }
};

fn fixedNow() i64 {
    return 1234;
}

test "the gallery queues and approval releases" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    p.now = fixedNow;
    const r = try p.submit("  hello\n  world ", "alice", "a1");
    try testing.expectEqual(@as(u32, 1), r.queued);
    try testing.expectEqualStrings("hello world", p.list()[0].text);
    const e = p.approve(1).?;
    defer p.freePending(e);
    try testing.expectEqualStrings("hello world", e.text);
    try testing.expectEqualStrings("alice", e.bozo.?);
    try testing.expectEqual(@as(usize, 0), p.list().len);
    try testing.expectEqual(@as(?Pending, null), p.approve(1));
}

test "yolo sends at once, empty text is ignored, long text rejected" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    _ = try p.setMode("ring");
    const r = try p.submit("go", null, null);
    defer testing.allocator.free(r.send);
    try testing.expectEqualStrings("go", r.send);
    try testing.expect((try p.submit(" \n\u{a0} ", null, null)) == .ignored);
    const long = try testing.allocator.alloc(u8, MAX_TEXT + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try testing.expectEqualStrings("too long", (try p.submit(long, null, null)).rejected);
}

test "the pending queue is capped" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    for (0..MAX_PENDING) |_| _ = try p.submit("x", null, null);
    try testing.expectEqualStrings("queue full", (try p.submit("x", null, null)).rejected);
}

test "trust is per connection and pins hold against the room" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    var rec: Recorder = .{};
    defer rec.events.deinit(testing.allocator);
    p.listener = rec.listener();

    _ = try p.trust("a1", "yolo");
    try testing.expectEqual(Mode.yolo, p.modeFor("a1"));
    try testing.expectEqual(Mode.gallery, p.modeFor("b2"));
    _ = try p.trust("b2", "gallery");
    _ = try p.setMode("yolo");
    try testing.expectEqual(Mode.gallery, p.modeFor("b2"));
    try testing.expect(p.untrust("a1"));
    try testing.expect(!p.untrust("a1"));
    p.forget("b2");
    try testing.expectEqual(Mode.yolo, p.modeFor("b2"));
    try testing.expectEqualSlices(std.meta.Tag(Event), &.{ .trust, .trust, .mode, .trust }, rec.events.items);
    try testing.expectError(error.UnknownMode, p.setMode("root"));
}

test "keys are refused in the gallery except for the whiteface" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    try testing.expectEqualStrings("unknown key", p.submitKey("C-c", null, null, true).rejected);
    try testing.expectEqualStrings("gallery", p.submitKey("Enter", null, "a1", false).refused);
    try testing.expectEqualStrings("Enter", p.submitKey("Enter", null, "a1", true).send);
    _ = try p.trust("a1", "yolo");
    try testing.expectEqualStrings("Down", p.submitKey("Down", null, "a1", false).send);
}

test "restore keeps ids and skips the invalid" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    try p.restore(&.{
        .{ .id = 4, .text = "four", .bozo = "bob", .at = 1 },
        .{ .id = 0, .text = "zero", .bozo = null, .at = 1 },
        .{ .id = 7, .text = "  ", .bozo = null, .at = 1 },
    });
    try testing.expectEqual(@as(usize, 1), p.list().len);
    try testing.expectEqual(@as(u32, 5), (try p.submit("next", null, null)).queued);
}

test "approve-all and deny-all empty the queue" {
    var p: Policy = .init(testing.allocator);
    defer p.deinit();
    _ = try p.submit("a", null, null);
    _ = try p.submit("b", null, null);
    const all = try p.approveAll();
    defer {
        for (all) |e| p.freePending(e);
        testing.allocator.free(all);
    }
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqual(@as(usize, 0), p.list().len);
}

test "control characters never reach the pane" {
    const clean = try normalize(testing.allocator, "run\x1b[13u it\x03 now\x7f\u{9b}");
    defer testing.allocator.free(clean);
    try testing.expectEqualStrings("run[13u it now", clean);
}

test "the length cap counts UTF-16 units" {
    try testing.expectEqual(@as(usize, 2), utf16Len("😀"));
    try testing.expectEqual(@as(usize, 1), utf16Len("é"));
}
