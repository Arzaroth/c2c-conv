const std = @import("std");
const c = @import("c");
const clock = @import("clock.zig");

pub const MAX_HISTORY = 500;
const RETRY_MS = 500;
// How often the descriptor is re-read to see whether claude has moved on: only
// faster than somebody noticing the history has gone quiet.
const FOLLOW_MS = 3000;
const MAX_LINE = 4 * 1024 * 1024;

pub const Entry = struct {
    role: []const u8,
    text: []const u8,
    tools: ?[]const []const u8 = null,
    at: ?[]const u8 = null,
};

// One readable turn out of a Claude Code transcript record, or null for the
// records that are not something a person said or claude answered: meta,
// sidechains, tool results. Strings are allocated in `arena`.
pub fn toEntry(arena: std.mem.Allocator, record: std.json.Value) !?Entry {
    if (record != .object) return null;
    const obj = record.object;
    if (flag(obj, "isMeta") or flag(obj, "isSidechain")) return null;
    const kind = str(obj, "type") orelse return null;
    const at = if (str(obj, "timestamp")) |t| try arena.dupe(u8, t) else null;
    const message = obj.get("message") orelse return null;
    if (message != .object) return null;
    const content = message.object.get("content") orelse return null;

    if (std.mem.eql(u8, kind, "user")) {
        const text = try plainText(arena, content);
        if (text.len == 0) return null;
        return .{ .role = "user", .text = text, .at = at };
    }
    if (std.mem.eql(u8, kind, "assistant")) {
        if (content != .array) return null;
        var texts: std.ArrayList([]const u8) = .empty;
        var tools: std.ArrayList([]const u8) = .empty;
        for (content.array.items) |block| {
            if (block != .object) continue;
            const t = str(block.object, "type") orelse continue;
            if (std.mem.eql(u8, t, "text")) {
                const body = std.mem.trim(u8, str(block.object, "text") orelse "", " \t\r\n");
                if (body.len > 0) try texts.append(arena, try arena.dupe(u8, body));
            } else if (std.mem.eql(u8, t, "tool_use")) {
                if (str(block.object, "name")) |name| try tools.append(arena, try arena.dupe(u8, name));
            }
        }
        if (texts.items.len == 0 and tools.items.len == 0) return null;
        return .{ .role = "assistant", .text = try std.mem.join(arena, "\n\n", texts.items), .tools = tools.items, .at = at };
    }
    return null;
}

fn plainText(arena: std.mem.Allocator, content: std.json.Value) ![]const u8 {
    if (content == .string) return arena.dupe(u8, std.mem.trim(u8, content.string, " \t\r\n"));
    if (content != .array) return "";
    var parts: std.ArrayList([]const u8) = .empty;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const t = str(block.object, "type") orelse continue;
        if (!std.mem.eql(u8, t, "text")) continue;
        const body = std.mem.trim(u8, str(block.object, "text") orelse "", " \t\r\n");
        if (body.len > 0) try parts.append(arena, body);
    }
    return std.mem.join(arena, "\n\n", parts.items);
}

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn flag(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

// Tails the transcript of claude's own session, found through the descriptor
// Claude Code writes per live pid, never by guessing the newest file in the
// project directory. Every failure is quiet: the mirror is the product.
pub const Tail = struct {
    gpa: std.mem.Allocator,
    home: []const u8,
    pid: c.pid_t,
    fd: c_int = -1,
    session_id: ?[]u8 = null,
    cwd: ?[]u8 = null,
    next_try: i64 = 0,
    next_follow: i64 = 0,
    partial: std.ArrayList(u8) = .empty,
    history: std.ArrayList(Stored) = .empty,

    pub const Stored = struct { arena: std.heap.ArenaAllocator, entry: Entry };

    pub fn init(gpa: std.mem.Allocator, home: []const u8, pid: c.pid_t) Tail {
        return .{ .gpa = gpa, .home = home, .pid = pid };
    }

    pub fn deinit(self: *Tail) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        if (self.session_id) |s| self.gpa.free(s);
        if (self.cwd) |s| self.gpa.free(s);
        self.partial.deinit(self.gpa);
        for (self.history.items) |*h| h.arena.deinit();
        self.history.deinit(self.gpa);
    }

    pub fn entries(self: *const Tail, out: []Entry) []Entry {
        const n = @min(out.len, self.history.items.len);
        for (self.history.items[self.history.items.len - n ..], 0..) |h, i| out[i] = h.entry;
        return out[0..n];
    }

    // New entries since the last poll go to `sink`, which must not keep them.
    // Returns true when claude moved to a new session and the history went.
    pub fn poll(self: *Tail, ctx: anytype, comptime sink: fn (@TypeOf(ctx), Entry) void) bool {
        const reset = self.follow();
        self.read(ctx, sink);
        return reset;
    }

    // /clear leaves the pane, the pid and the descriptor where they are and
    // writes a new session id into it. A tail pinned to the file it found at
    // start goes quiet for good, with nothing anywhere saying why. What came
    // before is not in the session's context any more, so it is dropped.
    fn follow(self: *Tail) bool {
        const known = self.session_id orelse return false;
        const now = clock.monoMs();
        if (now < self.next_follow) return false;
        self.next_follow = now + FOLLOW_MS;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const desc = self.descriptor(arena.allocator()) catch return false;
        if (std.mem.eql(u8, desc.session_id, known)) return false;
        const id = self.gpa.dupe(u8, desc.session_id) catch return false;
        const cwd = self.gpa.dupe(u8, desc.cwd) catch {
            self.gpa.free(id);
            return false;
        };
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        self.next_try = 0;
        self.gpa.free(known);
        if (self.cwd) |old| self.gpa.free(old);
        self.session_id = id;
        self.cwd = cwd;
        self.partial.clearRetainingCapacity();
        for (self.history.items) |*h| h.arena.deinit();
        self.history.clearRetainingCapacity();
        return true;
    }

    const Descriptor = struct { session_id: []const u8, cwd: []const u8 };

    fn descriptor(self: *Tail, a: std.mem.Allocator) !Descriptor {
        const desc_path = try std.fmt.allocPrintSentinel(a, "{s}/.claude/sessions/{d}.json", .{ self.home, self.pid }, 0);
        const raw = try readSmall(a, desc_path);
        const desc = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        if (desc != .object) return error.BadDescriptor;
        return .{
            .session_id = str(desc.object, "sessionId") orelse return error.BadDescriptor,
            .cwd = str(desc.object, "cwd") orelse return error.BadDescriptor,
        };
    }

    fn read(self: *Tail, ctx: anytype, comptime sink: fn (@TypeOf(ctx), Entry) void) void {
        if (self.fd < 0) {
            const now = clock.monoMs();
            if (now < self.next_try) return;
            self.next_try = now + RETRY_MS;
            self.locate() catch return;
        }
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = c.read(self.fd, &buf, buf.len);
            if (n <= 0) return;
            if (self.partial.items.len + @as(usize, @intCast(n)) > MAX_LINE) self.partial.clearRetainingCapacity();
            self.partial.appendSlice(self.gpa, buf[0..@intCast(n)]) catch return;
            while (std.mem.indexOfScalar(u8, self.partial.items, '\n')) |nl| {
                self.line(self.partial.items[0..nl], ctx, sink);
                const rest = self.partial.items.len - nl - 1;
                std.mem.copyForwards(u8, self.partial.items[0..rest], self.partial.items[nl + 1 ..]);
                self.partial.shrinkRetainingCapacity(rest);
            }
        }
    }

    fn line(self: *Tail, text: []const u8, ctx: anytype, comptime sink: fn (@TypeOf(ctx), Entry) void) void {
        if (std.mem.trim(u8, text, " \t\r").len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch {
            arena.deinit();
            return;
        };
        const entry = (toEntry(arena.allocator(), parsed) catch null) orelse {
            arena.deinit();
            return;
        };
        self.history.append(self.gpa, .{ .arena = arena, .entry = entry }) catch {
            arena.deinit();
            return;
        };
        // The arena moved into the list; the entry's strings live in it.
        sink(ctx, self.history.items[self.history.items.len - 1].entry);
        if (self.history.items.len > MAX_HISTORY) {
            var old = self.history.orderedRemove(0);
            old.arena.deinit();
        }
    }

    // The session id comes from the descriptor, which claude writes at start;
    // the JSONL only appears with the first message. The id is kept as soon as
    // it is known, because a restart needs it to resume the conversation.
    pub fn locate(self: *Tail) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (self.session_id == null) {
            const desc = try self.descriptor(a);
            self.session_id = try self.gpa.dupe(u8, desc.session_id);
            self.cwd = self.gpa.dupe(u8, desc.cwd) catch |err| {
                self.gpa.free(self.session_id.?);
                self.session_id = null;
                return err;
            };
            self.next_follow = clock.monoMs() + FOLLOW_MS;
        }
        const slug = try projectSlug(a, self.cwd.?);
        const path = try std.fmt.allocPrintSentinel(a, "{s}/.claude/projects/{s}/{s}.jsonl", .{ self.home, slug, self.session_id.? }, 0);
        const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return error.NoTranscript;
        self.fd = fd;
        std.debug.print("[transcript] {s}\n", .{path});
    }
};

// Claude Code names a project's directory after its cwd with everything but
// letters, digits and dashes turned into dashes: a worktree under
// repo.worktrees/ is repo-worktrees-..., and replacing only the slashes never
// found its transcript.
pub fn projectSlug(a: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const slug = try a.dupe(u8, cwd);
    for (slug) |*ch| {
        if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '-') ch.* = '-';
    }
    return slug;
}

fn readSmall(a: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 1 << 20) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try out.appendSlice(a, buf[0..@intCast(n)]);
    }
    return out.items;
}

const testing = std.testing;

fn entryOf(arena: std.mem.Allocator, json: []const u8) !?Entry {
    return toEntry(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}));
}

test "user and assistant turns are kept, tool calls reduced to names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user = (try entryOf(a, "{\"type\":\"user\",\"timestamp\":\"t\",\"message\":{\"content\":\" hi \"}}")).?;
    try testing.expectEqualStrings("hi", user.text);
    try testing.expectEqualStrings("t", user.at.?);
    const asst = (try entryOf(a,
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"one"},{"type":"tool_use","name":"Bash"},{"type":"text","text":"two"}]}}
    )).?;
    try testing.expectEqualStrings("one\n\ntwo", asst.text);
    try testing.expectEqualStrings("Bash", asst.tools.?[0]);
}

test "the project directory is named as Claude Code names it" {
    const slug = try projectSlug(testing.allocator, "/home/u/repo.worktrees/feat/x_y");
    defer testing.allocator.free(slug);
    try testing.expectEqualStrings("-home-u-repo-worktrees-feat-x-y", slug);
}

test "meta, sidechains and tool results are not turns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try entryOf(a, "{\"type\":\"user\",\"isMeta\":true,\"message\":{\"content\":\"x\"}}")) == null);
    try testing.expect((try entryOf(a, "{\"type\":\"user\",\"isSidechain\":true,\"message\":{\"content\":\"x\"}}")) == null);
    try testing.expect((try entryOf(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"file\"}]}}")) == null);
    try testing.expect((try entryOf(a, "{\"type\":\"summary\"}")) == null);
}
