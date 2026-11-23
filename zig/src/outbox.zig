const std = @import("std");
const MAX_TEXT = @import("policy.zig").MAX_TEXT;
const utf16Len = @import("policy.zig").utf16Len;

pub const MAX_OUTBOX = 50;
pub const RETRY_MS = 400;

pub const Mode = enum { drain, through };

// unsubmitted is the one that is not a wait: the text reached the box and the
// Enter after it did not send it.
pub const HoldReason = enum { dead, @"copy-mode", dialog, busy, prompt, unknown, draft, @"error", unsubmitted };

pub const Entry = struct {
    id: u32,
    text: []const u8,
    bozo: ?[]const u8,
    at: i64,
    state: enum { waiting, sending } = .waiting,
    reason: ?HoldReason = null,
};

pub const Outcome = union(enum) {
    ok,
    retry: HoldReason,
    fail: HoldReason,
};

pub const Event = union(enum) {
    changed,
    sent: *const Entry,
    failed: struct { entry: *const Entry, reason: HoldReason },
    waiting: struct { entry: *const Entry, reason: HoldReason },
};

pub const Listener = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque, Event) void,
};

// The queue of everything cleared to reach the pane, delivered one at a time.
// The server drives it from its loop: `next` hands out the head, and `finish`
// settles it. A retry leaves the head in place; only a failure drops it.
pub const Outbox = struct {
    gpa: std.mem.Allocator,
    mode: Mode = .drain,
    queue: std.ArrayList(Entry) = .empty,
    next_id: u32 = 1,
    listener: ?Listener = null,
    now: *const fn () i64 = defaultNow,

    pub fn init(gpa: std.mem.Allocator) Outbox {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Outbox) void {
        for (self.queue.items) |e| self.free(e);
        self.queue.deinit(self.gpa);
    }

    fn free(self: *Outbox, e: Entry) void {
        self.gpa.free(e.text);
        if (e.bozo) |b| self.gpa.free(b);
    }

    fn emit(self: *Outbox, event: Event) void {
        if (self.listener) |l| l.call(l.ctx, event);
    }

    pub fn idle(self: *const Outbox) bool {
        return self.queue.items.len == 0;
    }

    pub fn list(self: *const Outbox) []const Entry {
        return self.queue.items;
    }

    pub fn add(self: *Outbox, text: []const u8, bozo: ?[]const u8) !?*const Entry {
        if (self.queue.items.len >= MAX_OUTBOX) return null;
        const owned = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned);
        try self.queue.append(self.gpa, .{
            .id = self.next_id,
            .text = owned,
            .bozo = if (bozo) |b| try self.gpa.dupe(u8, b) else null,
            .at = self.now(),
        });
        self.next_id += 1;
        self.emit(.changed);
        return &self.queue.items[self.queue.items.len - 1];
    }

    pub fn restore(self: *Outbox, entries: []const Entry) !void {
        var added = false;
        for (entries) |e| {
            if (self.queue.items.len >= MAX_OUTBOX) break;
            if (e.text.len == 0 or utf16Len(e.text) > MAX_TEXT or e.id == 0) continue;
            try self.queue.append(self.gpa, .{
                .id = e.id,
                .text = try self.gpa.dupe(u8, e.text),
                .bozo = if (e.bozo) |b| try self.gpa.dupe(u8, b) else null,
                .at = e.at,
            });
            self.next_id = @max(self.next_id, e.id + 1);
            added = true;
        }
        if (added) self.emit(.changed);
    }

    fn find(self: *const Outbox, id: u32) ?usize {
        for (self.queue.items, 0..) |e, i| if (e.id == id) return i;
        return null;
    }

    pub const CancelError = error{ NotFound, Sending };

    // The removed entry is the caller's to release with `release`.
    pub fn cancel(self: *Outbox, id: u32) CancelError!Entry {
        const i = self.find(id) orelse return error.NotFound;
        if (self.queue.items[i].state == .sending) return error.Sending;
        const e = self.queue.orderedRemove(i);
        self.emit(.changed);
        return e;
    }

    pub fn cancelAll(self: *Outbox) usize {
        var dropped: usize = 0;
        var i: usize = 0;
        while (i < self.queue.items.len) {
            if (self.queue.items[i].state == .sending) {
                i += 1;
                continue;
            }
            self.free(self.queue.orderedRemove(i));
            dropped += 1;
        }
        if (dropped > 0) self.emit(.changed);
        return dropped;
    }

    pub fn bump(self: *Outbox, id: u32) CancelError!void {
        const i = self.find(id) orelse return error.NotFound;
        if (self.queue.items[i].state == .sending) return error.Sending;
        const front: usize = if (self.queue.items[0].state == .sending) 1 else 0;
        if (i == front) return;
        const e = self.queue.orderedRemove(i);
        self.queue.insert(self.gpa, front, e) catch unreachable;
        self.emit(.changed);
    }

    pub fn release(self: *Outbox, e: Entry) void {
        self.free(e);
    }

    // The head, to be tried. It is only marked as going in by `begin`, when
    // its text is actually typed: a held message stays waiting, so a retry
    // every 400ms does not flip it back and forth for every bozo, and it can
    // still be cancelled.
    pub fn next(self: *Outbox) ?*Entry {
        if (self.queue.items.len == 0) return null;
        return &self.queue.items[0];
    }

    pub fn begin(self: *Outbox) void {
        if (self.queue.items.len == 0) return;
        const head = &self.queue.items[0];
        if (head.state == .sending) return;
        head.state = .sending;
        self.emit(.changed);
    }

    // Settles the head handed out by `next`. The reason stays on a retried
    // entry, so a repeat block is told apart from a new one.
    pub fn finish(self: *Outbox, outcome: Outcome) void {
        if (self.queue.items.len == 0) return;
        const head = &self.queue.items[0];
        switch (outcome) {
            .ok => {
                const e = self.queue.orderedRemove(0);
                self.emit(.{ .sent = &e });
                self.free(e);
                self.emit(.changed);
            },
            .fail => |reason| {
                const e = self.queue.orderedRemove(0);
                self.emit(.{ .failed = .{ .entry = &e, .reason = reason } });
                self.free(e);
                self.emit(.changed);
            },
            .retry => |reason| {
                const new_reason = head.reason != reason;
                const was_sending = head.state == .sending;
                head.state = .waiting;
                head.reason = reason;
                if (new_reason) self.emit(.{ .waiting = .{ .entry = head, .reason = reason } });
                if (new_reason or was_sending) self.emit(.changed);
            },
        }
    }
};

fn defaultNow() i64 {
    return @import("clock.zig").wallMs();
}

const testing = std.testing;

const Recorder = struct {
    events: std.ArrayList(std.meta.Tag(Event)) = .empty,

    fn call(ctx: *anyopaque, event: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(testing.allocator, event) catch {};
    }
};

test "delivers in order, one at a time" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    _ = try o.add("one", "a");
    _ = try o.add("two", null);
    try testing.expectEqualStrings("one", o.next().?.text);
    o.finish(.ok);
    try testing.expectEqualStrings("two", o.next().?.text);
    o.finish(.ok);
    try testing.expect(o.next() == null);
}

test "a retry keeps the head and says why once per change" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    var rec: Recorder = .{};
    defer rec.events.deinit(testing.allocator);
    o.listener = .{ .ctx = &rec, .call = Recorder.call };
    _ = try o.add("one", null);
    _ = o.next();
    o.finish(.{ .retry = .busy });
    _ = o.next();
    o.finish(.{ .retry = .busy });
    _ = o.next();
    o.finish(.{ .retry = .dialog });
    try testing.expectEqual(HoldReason.dialog, o.list()[0].reason.?);
    var waiting: usize = 0;
    for (rec.events.items) |e| waiting += @intFromBool(e == .waiting);
    try testing.expectEqual(@as(usize, 2), waiting);
}

test "a held head stays waiting and quiet until something changes" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    var rec: Recorder = .{};
    defer rec.events.deinit(testing.allocator);
    _ = try o.add("one", null);
    o.listener = .{ .ctx = &rec, .call = Recorder.call };
    for (0..5) |_| {
        _ = o.next();
        o.finish(.{ .retry = .dialog });
    }
    try testing.expectEqual(@as(usize, 2), rec.events.items.len);
    try testing.expectEqual(@TypeOf(o.list()[0].state).waiting, o.list()[0].state);
    o.release(try o.cancel(1));
}

test "a failure drops the head loudly" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    var rec: Recorder = .{};
    defer rec.events.deinit(testing.allocator);
    o.listener = .{ .ctx = &rec, .call = Recorder.call };
    _ = try o.add("one", null);
    _ = o.next();
    o.finish(.{ .fail = .dead });
    try testing.expect(o.idle());
    try testing.expect(std.mem.indexOfScalar(std.meta.Tag(Event), rec.events.items, .failed) != null);
}

test "the one going in cannot be cancelled or bumped past" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    _ = try o.add("one", null);
    _ = try o.add("two", null);
    _ = try o.add("three", null);
    _ = o.next();
    o.begin();
    try testing.expectError(error.Sending, o.cancel(1));
    try o.bump(3);
    try testing.expectEqualStrings("three", o.list()[1].text);
    o.release(try o.cancel(2));
    try testing.expectError(error.NotFound, o.cancel(2));
    try testing.expectEqual(@as(usize, 1), o.cancelAll());
    try testing.expectEqual(@as(usize, 1), o.list().len);
}

test "the outbox is capped" {
    var o: Outbox = .init(testing.allocator);
    defer o.deinit();
    for (0..MAX_OUTBOX) |_| _ = try o.add("x", null);
    try testing.expect((try o.add("x", null)) == null);
}
