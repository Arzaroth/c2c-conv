const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");

pub const Target = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    prefix: []const u8,
};

// ws://host[:port][/prefix] or wss://..., the bigtop URL a host is given.
pub fn parseUrl(url: []const u8) !Target {
    const tls = std.mem.startsWith(u8, url, "wss://") or std.mem.startsWith(u8, url, "https://");
    const plain = std.mem.startsWith(u8, url, "ws://") or std.mem.startsWith(u8, url, "http://");
    if (!tls and !plain) return error.BadScheme;
    const rest = url[(std.mem.indexOf(u8, url, "://") orelse unreachable) + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const prefix = std.mem.trimEnd(u8, rest[slash..], "/");
    if (authority.len == 0) return error.NoHost;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority, ']') == null or colon > std.mem.indexOfScalar(u8, authority, ']').?) {
            return .{ .tls = tls, .host = authority[0..colon], .port = try std.fmt.parseInt(u16, authority[colon + 1 ..], 10), .prefix = prefix };
        }
    }
    return .{ .tls = tls, .host = authority, .port = if (tls) 443 else 80, .prefix = prefix };
}

fn appendEncoded(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.!~*'()", ch) != null) {
            try out.append(gpa, ch);
        } else try out.print(gpa, "%{X:0>2}", .{ch});
    }
}

// The link a bozo opens: the bigtop's http(s) origin, /r/<room>, the token.
pub fn bozoUrl(gpa: std.mem.Allocator, url: []const u8, room: []const u8, token: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const base = std.mem.trimEnd(u8, url, "/");
    if (std.mem.startsWith(u8, base, "ws")) {
        try out.appendSlice(gpa, "http");
        try out.appendSlice(gpa, base[2..]);
    } else try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "/r/");
    try appendEncoded(gpa, &out, room);
    try out.appendSlice(gpa, "?t=");
    try appendEncoded(gpa, &out, token);
    return out.toOwnedSlice(gpa);
}

pub fn uplinkPath(gpa: std.mem.Allocator, prefix: []const u8, room: []const u8, token: []const u8, key: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, prefix);
    try out.appendSlice(gpa, "/uplink?room=");
    try appendEncoded(gpa, &out, room);
    try out.appendSlice(gpa, "&t=");
    try appendEncoded(gpa, &out, token);
    if (key) |k| {
        try out.appendSlice(gpa, "&k=");
        try appendEncoded(gpa, &out, k);
    }
    return out.toOwnedSlice(gpa);
}

// The uplink's connection lives in a thread of its own: name resolution, TCP
// and TLS are blocking in std, and the server's loop must never wait on a
// remote host. The thread relays plain bytes between the bigtop and one end of
// a socketpair; the loop speaks websocket over the other end as if it were a
// plain socket. Either side closing ends the relay.
const Pump = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tls: bool,
    host: []u8,
    port: u16,
    fd: c_int,
};

pub fn spawn(gpa: std.mem.Allocator, io: std.Io, target: Target) !c_int {
    var pair: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) != 0) return error.SocketPairFailed;
    errdefer {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
    }
    sys.closeOnExec(pair[0]);
    sys.closeOnExec(pair[1]);
    const pump = try gpa.create(Pump);
    errdefer gpa.destroy(pump);
    const host = try gpa.dupe(u8, target.host);
    errdefer gpa.free(host);
    pump.* = .{ .gpa = gpa, .io = io, .tls = target.tls, .host = host, .port = target.port, .fd = pair[1] };
    const thread = try std.Thread.spawn(.{}, run, .{pump});
    thread.detach();
    sys.setNonBlocking(pair[0]);
    return pair[0];
}

fn run(pump: *Pump) void {
    defer {
        _ = c.close(pump.fd);
        pump.gpa.free(pump.host);
        pump.gpa.destroy(pump);
    }
    relay(pump) catch |err| std.debug.print("[bigtop] cannot reach {s}:{d}: {s}\n", .{ pump.host, pump.port, @errorName(err) });
}

fn relay(pump: *Pump) !void {
    const io = pump.io;
    const name = try std.Io.net.HostName.init(pump.host);
    var stream = try name.connect(io, pump.port, .{ .mode = .stream });
    defer stream.close(io);
    if (!pump.tls) return relayPlain(pump.fd, stream.socket.handle);

    var stream_rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var stream_wbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var tls_rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var tls_wbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var sr = stream.reader(io, &stream_rbuf);
    var sw = stream.writer(io, &stream_wbuf);

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(pump.gpa);
    var lock: std.Io.RwLock = .init;
    const now = std.Io.Clock.real.now(io);
    try bundle.rescan(pump.gpa, io, now);
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    _ = c.getrandom(&entropy, entropy.len, 0);

    var client = try std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
        .host = .{ .explicit = pump.host },
        .ca = .{ .bundle = .{ .gpa = pump.gpa, .io = io, .lock = &lock, .bundle = &bundle } },
        .read_buffer = &tls_rbuf,
        .write_buffer = &tls_wbuf,
        .entropy = &entropy,
        .realtime_now = now,
    });

    // One thread for both directions, so the reading half of the TLS client
    // never runs beside the writing half: a KeyUpdate the bigtop asks for
    // rekeys the writing half from inside a read. (std never sends its own
    // KeyUpdate back, so such a request still ends the connection; it is not
    // a race any more.)
    var buf: [16 * 1024]u8 = undefined;
    const socket = stream.socket.handle;
    while (true) {
        const ready = client.reader.buffered();
        if (ready.len > 0) {
            sys.writeAll(pump.fd, ready) catch break;
            client.reader.toss(ready.len);
        }
        var fds = [_]c.struct_pollfd{
            .{ .fd = pump.fd, .events = c.POLLIN, .revents = 0 },
            .{ .fd = socket, .events = c.POLLIN, .revents = 0 },
        };
        const pending = wholeRecord(sr.interface.buffered());
        if (c.poll(&fds, 2, if (pending) 0 else -1) < 0) break;
        if (pending or fds[1].revents != 0) client.reader.fillMore() catch break;
        if (fds[0].revents != 0) {
            const n = c.read(pump.fd, &buf, buf.len);
            if (n <= 0) break;
            client.writer.writeAll(buf[0..@intCast(n)]) catch break;
            client.writer.flush() catch break;
            client.output.flush() catch break;
        }
    }
    _ = c.shutdown(pump.fd, c.SHUT_RDWR);
}

fn wholeRecord(ciphertext: []const u8) bool {
    if (ciphertext.len < 5) return false;
    return ciphertext.len >= 5 + std.mem.readInt(u16, ciphertext[3..5], .big);
}

fn relayPlain(fd: c_int, socket: c_int) !void {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var fds = [_]c.struct_pollfd{
            .{ .fd = fd, .events = c.POLLIN, .revents = 0 },
            .{ .fd = socket, .events = c.POLLIN, .revents = 0 },
        };
        if (c.poll(&fds, 2, -1) < 0) return;
        for (fds, 0..) |pfd, i| {
            if (pfd.revents == 0) continue;
            const from = if (i == 0) fd else socket;
            const to = if (i == 0) socket else fd;
            const n = c.read(from, &buf, buf.len);
            if (n <= 0) return;
            try sys.writeAll(to, buf[0..@intCast(n)]);
        }
    }
}

test "bigtop URLs parse, and the bozo link mirrors the TS one" {
    const t = try parseUrl("wss://big.example.org/c2c/");
    try std.testing.expect(t.tls);
    try std.testing.expectEqual(@as(u16, 443), t.port);
    try std.testing.expectEqualStrings("/c2c", t.prefix);
    const p = try parseUrl("ws://127.0.0.1:8080");
    try std.testing.expectEqual(@as(u16, 8080), p.port);
    try std.testing.expectEqualStrings("127.0.0.1", p.host);
    try std.testing.expectError(error.BadScheme, parseUrl("ftp://x"));

    const link = try bozoUrl(std.testing.allocator, "wss://big.example.org/", "my room", "t/k");
    defer std.testing.allocator.free(link);
    try std.testing.expectEqualStrings("https://big.example.org/r/my%20room?t=t%2Fk", link);
}

test "the uplink path carries the room key only when there is one" {
    const gpa = std.testing.allocator;
    const plain = try uplinkPath(gpa, "/c2c", "standup", "tok/en", null);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("/c2c/uplink?room=standup&t=tok%2Fen", plain);
    const keyed = try uplinkPath(gpa, "", "standup", "token", "k&y");
    defer gpa.free(keyed);
    try std.testing.expectEqualStrings("/uplink?room=standup&t=token&k=k%26y", keyed);
}
