const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");
const policy = @import("policy.zig");
const outbox = @import("outbox.zig");
const lane = @import("lane.zig");

pub const Entry = struct {
    id: u32,
    text: []const u8,
    bozo: ?[]const u8 = null,
    at: i64 = 0,
};

pub const Tunnel = struct {
    wanted: bool = false,
    pid: ?i64 = null,
    url: ?[]const u8 = null,
};

pub const Bigtop = struct {
    url: []const u8,
    room: []const u8,
    key: ?[]const u8 = null,
};

// What a new server needs to bring claude back: the conversation to resume,
// where it ran, and how it was started.
pub const Claude = struct {
    sessionId: ?[]const u8 = null,
    cwd: []const u8 = "/",
    args: []const []const u8 = &.{},
};

// snapshot.json: everything a restart or a crash recovery puts back. Per-bozo
// trust never goes in (0009), and neither does a message typed into the pane
// and not yet confirmed, or the next server types it twice.
pub const Snapshot = struct {
    version: u32 = 1,
    session: []const u8,
    port: u16,
    bind: []const u8,
    token: []const u8,
    whiteface: ?[]const u8 = null,
    bigtop: ?Bigtop = null,
    tunnel: Tunnel = .{},
    mode: policy.Mode = .gallery,
    outboxMode: outbox.Mode = .drain,
    pending: []const Entry = &.{},
    outbox: []const Entry = &.{},
    f2f: []const lane.Message = &.{},
    claude: Claude = .{},
};

pub fn write(gpa: std.mem.Allocator, path: []const u8, snap: Snapshot) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, snap, .{});
    defer gpa.free(json);
    const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.tmp", .{path}, 0);
    defer gpa.free(tmp);
    const final = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(final);
    try sys.writeFile(tmp, json, 0o600);
    if (c.rename(tmp.ptr, final.ptr) != 0) return error.RenameFailed;
}

pub fn read(arena: std.mem.Allocator, path: [:0]const u8) !Snapshot {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.NoSnapshot;
    defer _ = c.close(fd);
    var raw: std.ArrayList(u8) = .empty;
    var buf: [16 * 1024]u8 = undefined;
    while (raw.items.len < 64 << 20) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try raw.appendSlice(arena, buf[0..@intCast(n)]);
    }
    return std.json.parseFromSliceLeaky(Snapshot, arena, raw.items, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

test "a snapshot round-trips, and an old one without claude still reads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var name: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&name, "/tmp/c2c-snapshot-test-{d}.json", .{c.getpid()}, 0);
    defer _ = c.unlink(path.ptr);

    try write(std.testing.allocator, path, .{
        .session = "s",
        .port = 7331,
        .bind = "127.0.0.1",
        .token = "t",
        .whiteface = "w",
        .mode = .yolo,
        .pending = &.{.{ .id = 3, .text = "held", .bozo = "bob", .at = 9 }},
        .f2f = &.{.{ .id = 1, .from = "a", .text = "hi", .at = 2 }},
        .claude = .{ .sessionId = "abc", .cwd = "/w", .args = &.{"--model"} },
    });
    const back = try read(a, path);
    try std.testing.expectEqual(policy.Mode.yolo, back.mode);
    try std.testing.expectEqualStrings("held", back.pending[0].text);
    try std.testing.expectEqualStrings("abc", back.claude.sessionId.?);

    try sys.writeFile(path,
        \\{"version":1,"session":"s","port":1,"bind":"b","token":"t","whiteface":null,"bigtop":null,
        \\"tunnel":{"wanted":false,"pid":null,"url":null},"mode":"gallery","outboxMode":"drain",
        \\"pending":[{"id":1,"text":"x","at":1}],"outbox":[],"f2f":[]}
    , 0o600);
    const old = try read(a, path);
    try std.testing.expect(old.claude.sessionId == null);
    try std.testing.expect(old.pending[0].bozo == null);
}
