const std = @import("std");
const c = @import("c");

const sys = @import("sys.zig");
const ws = @import("ws.zig");
const web = @import("web.zig");
const clock = @import("clock.zig");
const MAX_BOZOS = @import("policy.zig").MAX_BOZOS;

// A bigtop sits on a public host, where anything unbounded is somebody else's
// memory to grow: rooms, names and tokens are all capped.
pub const MAX_ROOMS = 64;
const MAX_ROOM_NAME = 64;
const MIN_TOKEN = 8;
const MAX_TOKEN = 256;
const HEARTBEAT_MS = 15_000;
const MAX_REQUEST = 8192;
const MAX_BACKLOG = 16 * 1024 * 1024;

const Role = enum { http, host, bozo };

const Conn = struct {
    fd: c_int,
    role: Role = .http,
    request: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    parser: ws.Parser = .{},
    room: ?*Room = null,
    id: [8]u8 = undefined,
    alive: bool = true,
    closing: bool = false,
    dead: bool = false,
};

// A reserved room comes from the rooms file: only a host holding its key may
// claim it, it outlives its host, and bozos may wait in it. Its token is
// whatever its host last brought, and null until a host has come.
const Room = struct {
    name: []u8,
    token: ?[]u8,
    key: ?[]u8 = null,
    reserved: bool = false,
    host: ?*Conn = null,
    bozos: std.ArrayList(*Conn) = .empty,
};

pub const Reserved = struct { name: []const u8, key: []const u8 };

// {"room": "room key", ...}. An error never quotes the file's text: it is keys.
pub fn loadRooms(arena: std.mem.Allocator, path: [:0]const u8) ![]Reserved {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) failRooms("{s}: cannot read it", .{path});
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) == 0 and st.st_mode & 0o077 != 0) std.debug.print("c2c bigtop: {s} is readable by others, and it holds every room's key\n", .{path});
    var raw: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) failRooms("{s}: cannot read it", .{path});
        if (n == 0) break;
        if (raw.items.len > 1 << 20) failRooms("{s}: too large for a rooms file", .{path});
        try raw.appendSlice(arena, chunk[0..@intCast(n)]);
    }
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw.items, .{}) catch failRooms("{s}: not valid JSON", .{path});
    if (value != .object) failRooms("{s}: expected an object of room name to room key", .{path});
    var rooms: std.ArrayList(Reserved) = .empty;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        // Not quoted either: a file with names and keys swapped would print a key.
        if (!validRoom(name)) failRooms("{s}: a room name that is not letters, digits, '.', '_' or '-' (64 at most)", .{path});
        const key = entry.value_ptr.*;
        if (key != .string or !validToken(key.string)) failRooms("{s}: the key for {s} must be 8 to 256 characters", .{ path, name });
        try rooms.append(arena, .{ .name = name, .key = key.string });
    }
    if (rooms.items.len == 0) failRooms("{s}: no rooms", .{path});
    if (rooms.items.len > MAX_ROOMS) failRooms("{s}: more than {d} rooms", .{ path, MAX_ROOMS });
    return rooms.items;
}

fn failRooms(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("c2c bigtop: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

var stop_requested = std.atomic.Value(bool).init(false);

fn onSignal(_: c_int) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub fn validRoom(room: []const u8) bool {
    if (room.len == 0 or room.len > MAX_ROOM_NAME) return false;
    for (room) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-')) return false;
    return true;
}

pub fn validToken(token: []const u8) bool {
    return token.len >= MIN_TOKEN and token.len <= MAX_TOKEN;
}

// The rendezvous both sides dial out to. A room is claimed by the first host,
// which fixes its token; bozo traffic passes through it unchanged.
pub const Bigtop = struct {
    gpa: std.mem.Allocator,
    listen_fd: c_int,
    conns: std.ArrayList(*Conn) = .empty,
    rooms: std.ArrayList(*Room) = .empty,
    // Serving only the rooms file: no room is created by a host dialling in.
    closed: bool = false,
    last_beat: i64 = 0,
    buf: [64 * 1024]u8 = undefined,

    pub fn run(gpa: std.mem.Allocator, bind: []const u8, port: u16, reserved: ?[]const Reserved) !void {
        _ = c.signal(c.SIGPIPE, c.SIG_IGN);
        _ = c.signal(c.SIGTERM, onSignal);
        _ = c.signal(c.SIGINT, onSignal);
        var self: Bigtop = .{ .gpa = gpa, .listen_fd = try sys.listenTcp(bind, port), .closed = reserved != null };
        defer self.deinit();
        var serving: std.ArrayList(u8) = .empty;
        defer serving.deinit(gpa);
        for (reserved orelse &.{}, 0..) |r, i| {
            const room = try gpa.create(Room);
            room.* = .{ .name = try gpa.dupe(u8, r.name), .token = null, .key = try gpa.dupe(u8, r.key), .reserved = true };
            try self.rooms.append(gpa, room);
            try serving.appendSlice(gpa, if (i == 0) ", serving only " else ", ");
            try serving.appendSlice(gpa, r.name);
        }
        self.last_beat = clock.monoMs();
        std.debug.print("c2c bigtop listening on {s}:{d}{s}\n", .{ bind, port, serving.items });
        while (!stop_requested.load(.acquire)) try self.tick();
    }

    fn deinit(self: *Bigtop) void {
        for (self.conns.items) |conn| self.freeConn(conn);
        self.conns.deinit(self.gpa);
        for (self.rooms.items) |room| self.freeRoom(room);
        self.rooms.deinit(self.gpa);
        _ = c.close(self.listen_fd);
    }

    fn tick(self: *Bigtop) !void {
        var fds: std.ArrayList(c.struct_pollfd) = .empty;
        defer fds.deinit(self.gpa);
        try fds.append(self.gpa, .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 });
        for (self.conns.items) |conn| {
            const ev: c_short = if (conn.out.items.len > 0) c.POLLIN | c.POLLOUT else c.POLLIN;
            try fds.append(self.gpa, .{ .fd = conn.fd, .events = ev, .revents = 0 });
        }
        _ = c.poll(fds.items.ptr, @intCast(fds.items.len), 250);
        const n = self.conns.items.len;
        for (self.conns.items[0..n], fds.items[1 .. 1 + n]) |conn, pfd| {
            if (pfd.revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.readConn(conn);
            if (pfd.revents & c.POLLOUT != 0) self.flush(conn);
        }
        if (fds.items[0].revents & c.POLLIN != 0) self.accept();
        self.heartbeat();
        self.reap();
    }

    // Without it a half-open host connection keeps its room claimed forever,
    // with the dead host's token, and every later host gets refused.
    fn heartbeat(self: *Bigtop) void {
        const now = clock.monoMs();
        if (now - self.last_beat < HEARTBEAT_MS) return;
        self.last_beat = now;
        for (self.conns.items) |conn| {
            if (conn.role == .http or conn.dead) continue;
            if (!conn.alive) {
                self.drop(conn);
                continue;
            }
            conn.alive = false;
            self.frame(conn, .ping, "");
        }
    }

    fn accept(self: *Bigtop) void {
        while (sys.accept(self.listen_fd)) |fd| {
            const conn = self.gpa.create(Conn) catch {
                _ = c.close(fd);
                return;
            };
            conn.* = .{ .fd = fd };
            self.conns.append(self.gpa, conn) catch {
                _ = c.close(fd);
                self.gpa.destroy(conn);
            };
        }
    }

    fn readConn(self: *Bigtop, conn: *Conn) void {
        while (!conn.dead) {
            const n = c.read(conn.fd, &self.buf, self.buf.len);
            if (n == 0) return self.drop(conn);
            if (n < 0) {
                if (!sys.wouldBlock()) self.drop(conn);
                return;
            }
            const bytes = self.buf[0..@intCast(n)];
            if (conn.role == .http) self.feedRequest(conn, bytes) else self.feedFrames(conn, bytes);
        }
    }

    fn feedRequest(self: *Bigtop, conn: *Conn, bytes: []const u8) void {
        if (conn.request.items.len + bytes.len > MAX_REQUEST) return self.reject(conn, "431 Request Header Fields Too Large");
        conn.request.appendSlice(self.gpa, bytes) catch return self.drop(conn);
        const end = std.mem.indexOf(u8, conn.request.items, "\r\n\r\n") orelse return;
        const head = conn.request.items[0..end];
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const request_line = lines.next() orelse return self.reject(conn, "400 Bad Request");
        var parts = std.mem.splitScalar(u8, request_line, ' ');
        _ = parts.next();
        const target = parts.next() orelse return self.reject(conn, "400 Bad Request");
        var upgrade = false;
        var key: ?[]const u8 = null;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " ");
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "upgrade") and std.ascii.eqlIgnoreCase(value, "websocket")) upgrade = true;
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) key = value;
        }
        const path_end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
        const path = target[0..path_end];
        if (!upgrade) return self.serve(conn, path);

        var room_buf: [MAX_ROOM_NAME * 3]u8 = undefined;
        var token_buf: [MAX_TOKEN * 3]u8 = undefined;
        var room_key_buf: [MAX_TOKEN * 3]u8 = undefined;
        const room = queryParam(target, "room", &room_buf) orelse return self.reject(conn, "400 room and token required");
        const token = queryParam(target, "t", &token_buf) orelse return self.reject(conn, "400 room and token required");
        if (!validRoom(room)) return self.reject(conn, "400 bad room name");
        if (!validToken(token)) return self.reject(conn, "400 token too short");
        const k = key orelse return self.reject(conn, "400 Bad Request");
        if (std.mem.eql(u8, path, "/uplink")) return self.acceptHost(conn, room, token, queryParam(target, "k", &room_key_buf), k);
        if (std.mem.eql(u8, path, "/bozo")) return self.acceptBozo(conn, room, token, k);
        self.reject(conn, "404 unknown endpoint");
    }

    fn serve(self: *Bigtop, conn: *Conn, path: []const u8) void {
        if (std.mem.eql(u8, path, "/healthz")) {
            var body: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&body, "{{\"ok\":true,\"rooms\":{d}}}", .{self.rooms.items.len}) catch unreachable;
            return self.respond(conn, "200 OK", "application/json", text);
        }
        const name = if (std.mem.startsWith(u8, path, "/r/")) "index.html" else std.mem.trimStart(u8, path, "/");
        const body = web.find(name) orelse return self.respond(conn, "404 Not Found", "text/plain", "not found\n");
        self.respond(conn, "200 OK", web.contentType(name), body);
    }

    fn respond(self: *Bigtop, conn: *Conn, status: []const u8, content_type: []const u8, body: []const u8) void {
        const head = std.fmt.allocPrint(self.gpa, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-cache, no-store, must-revalidate\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return self.drop(conn);
        defer self.gpa.free(head);
        conn.out.appendSlice(self.gpa, head) catch return self.drop(conn);
        conn.out.appendSlice(self.gpa, body) catch return self.drop(conn);
        conn.closing = true;
        self.flush(conn);
    }

    fn reject(self: *Bigtop, conn: *Conn, status: []const u8) void {
        var resp: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&resp, "HTTP/1.1 {s}\r\n\r\n", .{status}) catch return self.drop(conn);
        _ = sys.send(conn.fd, text) catch {};
        self.drop(conn);
    }

    fn upgradeTo(self: *Bigtop, conn: *Conn, key: []const u8, role: Role) void {
        var accept_buf: [28]u8 = undefined;
        var resp: [160]u8 = undefined;
        const head = std.fmt.bufPrint(&resp, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{ws.acceptKey(key, &accept_buf)}) catch unreachable;
        conn.request.clearAndFree(self.gpa);
        conn.role = role;
        self.queue(conn, head);
        const one: c_int = 1;
        _ = c.setsockopt(conn.fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
    }

    fn findRoom(self: *Bigtop, name: []const u8) ?*Room {
        for (self.rooms.items) |room| if (std.mem.eql(u8, room.name, name)) return room;
        return null;
    }

    // The first host fixes the token, so a second cannot take the room over or
    // probe for its secret. In a reserved room every bozo holds the token, so
    // the room key is what proves who the host is.
    fn acceptHost(self: *Bigtop, conn: *Conn, name: []const u8, token: []const u8, room_key: ?[]const u8, key: []const u8) void {
        const existing = self.findRoom(name);
        if (existing) |room| {
            if (room.reserved) {
                const given = room_key orelse return self.reject(conn, "401 bad room key");
                if (!sys.timingSafeEql(given, room.key.?)) return self.reject(conn, "401 bad room key");
            }
            if (room.host != null) return self.reject(conn, "409 room already has a host");
            if (!room.reserved) if (room.token) |t| if (!sys.timingSafeEql(token, t)) return self.reject(conn, "401 bad token");
        } else if (self.closed) {
            return self.reject(conn, "404 no such room");
        } else if (self.rooms.items.len >= MAX_ROOMS) return self.reject(conn, "503 too many rooms");

        const fresh = self.gpa.dupe(u8, token) catch return self.drop(conn);
        const room = existing orelse blk: {
            const r = self.gpa.create(Room) catch {
                self.gpa.free(fresh);
                return self.drop(conn);
            };
            r.* = .{ .name = self.gpa.dupe(u8, name) catch {
                self.gpa.free(fresh);
                self.gpa.destroy(r);
                return self.drop(conn);
            }, .token = null };
            self.rooms.append(self.gpa, r) catch {
                self.gpa.free(fresh);
                self.freeRoom(r);
                return self.drop(conn);
            };
            break :blk r;
        };
        if (room.token) |old| self.gpa.free(old);
        room.token = fresh;
        room.host = conn;
        conn.room = room;
        self.upgradeTo(conn, key, .host);
        // A failed send drops the host, and with it an ad-hoc room.
        if (conn.dead) return;
        // A waiting bozo's hoink went nowhere, and only a hoink gets an answer
        // from the server: dropping it makes the client reconnect and hoink to
        // the host that is now here.
        for (room.bozos.items) |bozo| {
            self.frame(bozo, .text, "{\"type\":\"notice\",\"text\":\"the host is here, joining\"}");
            bozo.room = null;
            self.close(bozo);
        }
        room.bozos.clearRetainingCapacity();
    }

    fn acceptBozo(self: *Bigtop, conn: *Conn, name: []const u8, token: []const u8, key: []const u8) void {
        const room = self.findRoom(name) orelse return self.reject(conn, if (self.closed) "404 no such room" else "404 no host in this room");
        const hosted = room.host != null;
        const room_token = room.token orelse return self.reject(conn, "404 no host in this room");
        if (!hosted and !room.reserved) return self.reject(conn, "404 no host in this room");
        if (!sys.timingSafeEql(token, room_token)) return self.reject(conn, "401 bad token");
        if (room.bozos.items.len >= MAX_BOZOS) return self.reject(conn, "429 the clown car is full");
        conn.id = sys.randomHex(4);
        conn.room = room;
        room.bozos.append(self.gpa, conn) catch return self.drop(conn);
        self.upgradeTo(conn, key, .bozo);
        if (conn.dead) return;
        if (hosted) {
            self.toHost(room, &conn.id, "join", null);
        } else {
            self.frame(conn, .text, "{\"type\":\"notice\",\"text\":\"waiting for the host to dial in\",\"waiting\":true}");
        }
    }

    fn toHost(self: *Bigtop, room: *Room, from: []const u8, event: []const u8, payload: ?[]const u8) void {
        const host = room.host orelse return;
        const text = if (payload) |p|
            std.fmt.allocPrint(self.gpa, "{{\"from\":\"{s}\",\"event\":\"{s}\",\"payload\":{s}}}", .{ from, event, p }) catch return
        else
            std.fmt.allocPrint(self.gpa, "{{\"from\":\"{s}\",\"event\":\"{s}\"}}", .{ from, event }) catch return;
        defer self.gpa.free(text);
        self.frame(host, .text, text);
    }

    fn feedFrames(self: *Bigtop, conn: *Conn, bytes: []const u8) void {
        conn.parser.feed(self.gpa, bytes) catch return self.close(conn);
        while (!conn.dead and !conn.closing) {
            const msg = conn.parser.next(self.gpa) catch return self.close(conn);
            switch (msg orelse return) {
                .text => |text| if (conn.role == .host) self.fromHost(conn, text) else self.fromBozo(conn, text),
                .binary => |bin| if (conn.role == .host) {
                    if (conn.room) |room| for (room.bozos.items) |bozo| self.frame(bozo, .binary, bin);
                },
                .ping => |p| self.frame(conn, .pong, p),
                .pong => conn.alive = true,
                .close => return self.close(conn),
            }
        }
    }

    // Bozo text reaches the host as JSON it can trust to be JSON, and nothing
    // more: the ringmaster checks every field.
    fn fromBozo(self: *Bigtop, conn: *Conn, text: []const u8) void {
        const room = conn.room orelse return;
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        const clean = std.json.Stringify.valueAlloc(self.gpa, parsed.value, .{}) catch return;
        defer self.gpa.free(clean);
        self.toHost(room, &conn.id, "message", clean);
    }

    fn fromHost(self: *Bigtop, conn: *Conn, text: []const u8) void {
        const room = conn.room orelse return;
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const to = if (obj.get("to")) |v| (if (v == .string) v.string else return) else return;
        const evict = if (obj.get("evict")) |v| v == .bool and v.bool else false;
        const bin = if (obj.get("bin")) |v| (if (v == .string) v.string else null) else null;
        const payload = if (obj.get("payload")) |v| std.json.Stringify.valueAlloc(self.gpa, v, .{}) catch return else null;
        defer if (payload) |p| self.gpa.free(p);
        var decoded: ?[]u8 = null;
        defer if (decoded) |d| self.gpa.free(d);
        if (bin) |b| {
            const size = std.base64.standard.Decoder.calcSizeForSlice(b) catch return;
            const d = self.gpa.alloc(u8, size) catch return;
            std.base64.standard.Decoder.decode(d, b) catch {
                self.gpa.free(d);
                return;
            };
            decoded = d;
        }
        for (room.bozos.items) |bozo| {
            if (bozo.dead or bozo.closing) continue;
            if (!std.mem.eql(u8, to, "*") and !std.mem.eql(u8, to, &bozo.id)) continue;
            if (evict) self.close(bozo) else if (decoded) |d| self.frame(bozo, .binary, d) else if (payload) |p| self.frame(bozo, .text, p);
        }
    }

    fn frame(self: *Bigtop, conn: *Conn, opcode: ws.Opcode, payload: []const u8) void {
        if (conn.dead or conn.role == .http) return;
        var hb: [10]u8 = undefined;
        self.queue(conn, ws.header(&hb, opcode, payload.len));
        self.queue(conn, payload);
    }

    fn queue(self: *Bigtop, conn: *Conn, bytes: []const u8) void {
        if (conn.dead) return;
        if (conn.out.items.len + bytes.len > MAX_BACKLOG) return self.drop(conn);
        conn.out.appendSlice(self.gpa, bytes) catch return self.drop(conn);
        self.flush(conn);
    }

    fn flush(self: *Bigtop, conn: *Conn) void {
        if (conn.dead) return;
        while (conn.out.items.len > 0) {
            const n = sys.send(conn.fd, conn.out.items) catch return self.drop(conn);
            if (n == 0) return;
            const rest = conn.out.items.len - n;
            std.mem.copyForwards(u8, conn.out.items[0..rest], conn.out.items[n..]);
            conn.out.shrinkRetainingCapacity(rest);
        }
        if (conn.closing) self.drop(conn);
    }

    fn close(self: *Bigtop, conn: *Conn) void {
        if (conn.closing or conn.dead) return;
        self.frame(conn, .close, "");
        conn.closing = true;
        self.flush(conn);
    }

    fn drop(self: *Bigtop, conn: *Conn) void {
        if (conn.dead) return;
        conn.dead = true;
        _ = c.close(conn.fd);
        const room = conn.room orelse return;
        conn.room = null;
        switch (conn.role) {
            .host => {
                room.host = null;
                for (room.bozos.items) |bozo| {
                    self.frame(bozo, .text, "{\"type\":\"notice\",\"text\":\"host disconnected\"}");
                    bozo.room = null;
                    self.close(bozo);
                }
                room.bozos.clearRetainingCapacity();
                if (room.reserved) return;
                for (self.rooms.items, 0..) |r, i| if (r == room) {
                    _ = self.rooms.swapRemove(i);
                    break;
                };
                self.freeRoom(room);
            },
            .bozo => {
                for (room.bozos.items, 0..) |b, i| if (b == conn) {
                    _ = room.bozos.swapRemove(i);
                    break;
                };
                self.toHost(room, &conn.id, "leave", null);
            },
            .http => {},
        }
    }

    fn freeRoom(self: *Bigtop, room: *Room) void {
        self.gpa.free(room.name);
        if (room.token) |t| self.gpa.free(t);
        if (room.key) |k| self.gpa.free(k);
        room.bozos.deinit(self.gpa);
        self.gpa.destroy(room);
    }

    fn freeConn(self: *Bigtop, conn: *Conn) void {
        if (!conn.dead) _ = c.close(conn.fd);
        conn.request.deinit(self.gpa);
        conn.out.deinit(self.gpa);
        conn.parser.deinit(self.gpa);
        self.gpa.destroy(conn);
    }

    fn reap(self: *Bigtop) void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            if (self.conns.items[i].dead) self.freeConn(self.conns.swapRemove(i)) else i += 1;
        }
    }
};

fn queryParam(target: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        var n: usize = 0;
        var i: usize = eq + 1;
        while (i < pair.len) : (n += 1) {
            if (n >= out.len) return null;
            if (pair[i] == '%' and i + 2 < pair.len + 1 and i + 2 <= pair.len - 1) {
                out[n] = std.fmt.parseInt(u8, pair[i + 1 .. i + 3], 16) catch return null;
                i += 3;
            } else {
                out[n] = if (pair[i] == '+') ' ' else pair[i];
                i += 1;
            }
        }
        return out[0..n];
    }
    return null;
}

test "room names and tokens are checked as the TS bigtop did" {
    try std.testing.expect(validRoom("team-room_1.x"));
    try std.testing.expect(!validRoom("../etc"));
    try std.testing.expect(!validRoom(""));
    const long: [65]u8 = @splat('a');
    try std.testing.expect(!validRoom(&long));
    try std.testing.expect(!validToken("short"));
    try std.testing.expect(validToken("longenough"));
}
