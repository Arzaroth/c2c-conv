const std = @import("std");
const c = @import("c");

pub const MAX_LEDGER_ROWS = 200_000;
const PRUNE_EVERY = 500;

pub const Kind = enum { f2f, sent, held, approved, denied, delivered, failed, key, mode, trust, join, leave, whiteface, kick, rotate, start };

pub const Event = struct {
    kind: Kind,
    who: ?[]const u8 = null,
    bozo: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    text: ?[]const u8 = null,
};

const SCHEMA =
    \\CREATE TABLE IF NOT EXISTS events (
    \\  id INTEGER PRIMARY KEY,
    \\  at INTEGER NOT NULL,
    \\  kind TEXT NOT NULL,
    \\  who TEXT,
    \\  bozo TEXT,
    \\  ref TEXT,
    \\  text TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS events_kind ON events(kind, id);
;

// What happened in a session, kept after it ends. A record, never a path:
// nothing waits on it, record() never fails, and a full disk costs the
// record, not the session. It never holds the token.
pub const Ledger = struct {
    db: *c.sqlite3,
    insert: *c.sqlite3_stmt,
    prune: *c.sqlite3_stmt,
    since_prune: u32 = 0,
    cap: i64 = MAX_LEDGER_ROWS,

    pub fn open(path: [:0]const u8) ?Ledger {
        // Created 0600 before SQLite opens it, rather than under the umask:
        // it holds every line the clowns said to each other.
        const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd >= 0) _ = c.close(fd);
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) {
            if (db) |d| _ = c.sqlite3_close(d);
            std.debug.print("[ledger] off: cannot open {s}\n", .{path});
            return null;
        }
        const handle = db.?;
        _ = c.sqlite3_exec(handle, "PRAGMA journal_mode = WAL", null, null, null);
        if (c.sqlite3_exec(handle, SCHEMA, null, null, null) != c.SQLITE_OK) return fail(handle);
        const insert = prepare(handle, "INSERT INTO events (at, kind, who, bozo, ref, text) VALUES (?, ?, ?, ?, ?, ?)") orelse return fail(handle);
        const prune = prepare(handle, "DELETE FROM events WHERE id <= (SELECT max(id) FROM events) - ?") orelse {
            _ = c.sqlite3_finalize(insert);
            return fail(handle);
        };
        return .{ .db = handle, .insert = insert, .prune = prune };
    }

    fn fail(db: *c.sqlite3) ?Ledger {
        std.debug.print("[ledger] off: {s}\n", .{c.sqlite3_errmsg(db)});
        _ = c.sqlite3_close(db);
        return null;
    }

    pub fn record(self: *Ledger, event: Event, at: i64) void {
        const s = self.insert;
        _ = c.sqlite3_reset(s);
        _ = c.sqlite3_bind_int64(s, 1, at);
        bindText(s, 2, @tagName(event.kind));
        bindOptional(s, 3, event.who);
        bindOptional(s, 4, event.bozo);
        bindOptional(s, 5, event.ref);
        bindOptional(s, 6, event.text);
        if (c.sqlite3_step(s) != c.SQLITE_DONE) std.debug.print("[ledger] {s}\n", .{c.sqlite3_errmsg(self.db)});
        _ = c.sqlite3_clear_bindings(s);
        self.since_prune += 1;
        if (self.since_prune >= PRUNE_EVERY) {
            self.since_prune = 0;
            _ = c.sqlite3_reset(self.prune);
            _ = c.sqlite3_bind_int64(self.prune, 1, self.cap);
            _ = c.sqlite3_step(self.prune);
        }
    }

    pub fn close(self: *Ledger) void {
        _ = c.sqlite3_finalize(self.insert);
        _ = c.sqlite3_finalize(self.prune);
        _ = c.sqlite3_close(self.db);
    }
};

fn prepare(db: *c.sqlite3, sql: [:0]const u8) ?*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return null;
    return stmt;
}

fn bindText(s: *c.sqlite3_stmt, i: c_int, text: []const u8) void {
    _ = c.sqlite3_bind_text(s, i, text.ptr, @intCast(text.len), c.SQLITE_TRANSIENT);
}

fn bindOptional(s: *c.sqlite3_stmt, i: c_int, text: ?[]const u8) void {
    if (text) |t| bindText(s, i, t) else _ = c.sqlite3_bind_null(s, i);
}

pub const Row = struct {
    id: i64,
    at: i64,
    kind: []const u8,
    who: ?[]const u8,
    bozo: ?[]const u8,
    ref: ?[]const u8,
    text: ?[]const u8,
};

pub const Query = struct {
    kinds: []const []const u8 = &.{},
    grep: ?[]const u8 = null,
    limit: i64 = 100,
};

// The newest `limit` rows that match, oldest first. Strings live in `arena`.
pub fn read(arena: std.mem.Allocator, path: [:0]const u8, q: Query) ![]Row {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READONLY, null) != c.SQLITE_OK) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.NoLedger;
    }
    defer _ = c.sqlite3_close(db.?);

    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(arena, "SELECT id, at, kind, who, bozo, ref, text FROM (SELECT * FROM events");
    var where = false;
    if (q.kinds.len > 0) {
        try sql.appendSlice(arena, " WHERE kind IN (");
        for (q.kinds, 0..) |_, i| try sql.appendSlice(arena, if (i == 0) "?" else ", ?");
        try sql.appendSlice(arena, ")");
        where = true;
    }
    if (q.grep != null) try sql.appendSlice(arena, if (where) " AND (text LIKE ? ESCAPE '\\' OR who LIKE ? ESCAPE '\\')" else " WHERE (text LIKE ? ESCAPE '\\' OR who LIKE ? ESCAPE '\\')");
    try sql.appendSlice(arena, " ORDER BY id DESC LIMIT ?) ORDER BY id");
    try sql.append(arena, 0);

    const stmt = prepare(db.?, sql.items[0 .. sql.items.len - 1 :0]) orelse return error.NoLedger;
    defer _ = c.sqlite3_finalize(stmt);
    var i: c_int = 1;
    for (q.kinds) |k| {
        bindText(stmt, i, k);
        i += 1;
    }
    if (q.grep) |g| {
        const like = try likePattern(arena, g);
        bindText(stmt, i, like);
        bindText(stmt, i + 1, like);
        i += 2;
    }
    _ = c.sqlite3_bind_int64(stmt, i, q.limit);
    return collect(arena, stmt);
}

fn collect(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        try rows.append(arena, .{
            .id = c.sqlite3_column_int64(stmt, 0),
            .at = c.sqlite3_column_int64(stmt, 1),
            .kind = (try column(arena, stmt, 2)) orelse "",
            .who = try column(arena, stmt, 3),
            .bozo = try column(arena, stmt, 4),
            .ref = try column(arena, stmt, 5),
            .text = try column(arena, stmt, 6),
        });
    }
    return rows.items;
}

fn column(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt, i: c_int) !?[]const u8 {
    if (c.sqlite3_column_type(stmt, i) == c.SQLITE_NULL) return null;
    const ptr = c.sqlite3_column_text(stmt, i) orelse return null;
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, i));
    return try arena.dupe(u8, ptr[0..len]);
}

fn likePattern(arena: std.mem.Allocator, needle: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '%');
    for (needle) |ch| {
        if (ch == '\\' or ch == '%' or ch == '_') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    try out.append(arena, '%');
    return out.items;
}

test "recorded rows read back, filtered and capped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var name_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&name_buf, "/tmp/c2c-ledger-test-{d}.sqlite", .{c.getpid()}, 0);
    defer {
        _ = c.unlink(path.ptr);
        var b: [80]u8 = undefined;
        _ = c.unlink((std.fmt.bufPrintSentinel(&b, "{s}-wal", .{path}, 0) catch unreachable).ptr);
        _ = c.unlink((std.fmt.bufPrintSentinel(&b, "{s}-shm", .{path}, 0) catch unreachable).ptr);
    }
    var ledger = Ledger.open(path).?;
    ledger.record(.{ .kind = .f2f, .who = "alice", .text = "100% sure" }, 1);
    ledger.record(.{ .kind = .held, .who = "bob", .ref = "#1", .text = "deploy" }, 2);
    ledger.record(.{ .kind = .f2f, .who = "bob", .text = "nope" }, 3);
    ledger.close();

    const all = try read(a, path, .{});
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("#1", all[1].ref.?);
    try std.testing.expect(all[0].bozo == null);

    const lane = try read(a, path, .{ .kinds = &.{"f2f"} });
    try std.testing.expectEqual(@as(usize, 2), lane.len);
    const pct = try read(a, path, .{ .grep = "0%" });
    try std.testing.expectEqual(@as(usize, 1), pct.len);
    const last = try read(a, path, .{ .limit = 1 });
    try std.testing.expectEqualStrings("nope", last[0].text.?);
}
