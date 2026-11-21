const std = @import("std");

const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// A peer can declare a payload far larger than it will send; past this the
// connection ends instead of the buffer growing.
pub const MAX_MESSAGE = 1024 * 1024;

pub const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

pub fn acceptKey(key: []const u8, out: *[28]u8) []const u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(GUID);
    const digest = sha.finalResult();
    return std.base64.standard.Encoder.encode(out, &digest);
}

// Server frames are never masked.
pub fn header(buf: *[10]u8, opcode: Opcode, len: usize) []const u8 {
    buf[0] = 0x80 | @as(u8, @intFromEnum(opcode));
    if (len < 126) {
        buf[1] = @intCast(len);
        return buf[0..2];
    }
    if (len < 65536) {
        buf[1] = 126;
        std.mem.writeInt(u16, buf[2..4], @intCast(len), .big);
        return buf[0..4];
    }
    buf[1] = 127;
    std.mem.writeInt(u64, buf[2..10], len, .big);
    return buf[0..10];
}

// A client frame, masked as RFC 6455 requires of every client.
pub fn appendClientFrame(gpa: std.mem.Allocator, out: *std.ArrayList(u8), opcode: Opcode, payload: []const u8, mask: [4]u8) !void {
    var hb: [10]u8 = undefined;
    const h = header(&hb, opcode, payload.len);
    const start = out.items.len;
    try out.appendSlice(gpa, h);
    out.items[start + 1] |= 0x80;
    try out.appendSlice(gpa, &mask);
    try out.ensureUnusedCapacity(gpa, payload.len);
    for (payload, 0..) |byte, i| out.appendAssumeCapacity(byte ^ mask[i & 3]);
}

pub const Message = union(enum) {
    text: []const u8,
    binary: []const u8,
    ping: []const u8,
    pong,
    close,
};

pub const Error = error{ TooBig, Unmasked, OutOfMemory };

// Reassembles frames. A server reads masked client frames; a client (the
// bigtop uplink) reads unmasked server frames. A returned slice lives until
// the next call.
pub const Parser = struct {
    from_client: bool = true,
    buf: std.ArrayList(u8) = .empty,
    message: std.ArrayList(u8) = .empty,
    kind: ?Opcode = null,
    control: [125]u8 = undefined,

    pub fn deinit(self: *Parser, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
        self.message.deinit(gpa);
    }

    // Covers a peer dribbling bytes towards an oversized frame it declared.
    pub fn feed(self: *Parser, gpa: std.mem.Allocator, bytes: []const u8) Error!void {
        if (self.buf.items.len + bytes.len > MAX_MESSAGE + 1024) return error.TooBig;
        try self.buf.appendSlice(gpa, bytes);
    }

    pub fn next(self: *Parser, gpa: std.mem.Allocator) Error!?Message {
        while (true) {
            const b = self.buf.items;
            if (b.len < 2) return null;
            const fin = b[0] & 0x80 != 0;
            const opcode: Opcode = @enumFromInt(@as(u4, @truncate(b[0])));
            const masked = b[1] & 0x80 != 0;
            if (masked != self.from_client) return error.Unmasked;
            var len: u64 = b[1] & 0x7f;
            var off: usize = 2;
            if (len == 126) {
                if (b.len < 4) return null;
                len = std.mem.readInt(u16, b[2..4], .big);
                off = 4;
            } else if (len == 127) {
                if (b.len < 10) return null;
                len = std.mem.readInt(u64, b[2..10], .big);
                off = 10;
            }
            if (len > MAX_MESSAGE) return error.TooBig;
            const n: usize = @intCast(len);
            const mask_len: usize = if (masked) 4 else 0;
            if (b.len < off + mask_len + n) return null;
            const payload = b[off + mask_len .. off + mask_len + n];
            if (masked) {
                const mask = b[off..][0..4].*;
                for (payload, 0..) |*byte, i| byte.* ^= mask[i & 3];
            }
            off += mask_len;

            switch (opcode) {
                .close => return .close,
                .ping, .pong => {
                    const len_c = @min(n, self.control.len);
                    @memcpy(self.control[0..len_c], payload[0..len_c]);
                    self.consume(off + n);
                    return if (opcode == .ping) .{ .ping = self.control[0..len_c] } else .pong;
                },
                .continuation, .text, .binary => {
                    if (opcode != .continuation) {
                        self.message.clearRetainingCapacity();
                        self.kind = opcode;
                    }
                    if (self.message.items.len + n > MAX_MESSAGE) return error.TooBig;
                    try self.message.appendSlice(gpa, payload);
                    self.consume(off + n);
                    if (!fin) continue;
                    const kind = self.kind orelse continue;
                    self.kind = null;
                    return if (kind == .text) .{ .text = self.message.items } else .{ .binary = self.message.items };
                },
                _ => {
                    self.consume(off + n);
                },
            }
        }
    }

    fn consume(self: *Parser, n: usize) void {
        const rest = self.buf.items.len - n;
        std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[n..]);
        self.buf.shrinkRetainingCapacity(rest);
    }
};

const testing = std.testing;

fn clientFrame(gpa: std.mem.Allocator, fin: bool, opcode: Opcode, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var hb: [10]u8 = undefined;
    const h = header(&hb, opcode, payload.len);
    try out.appendSlice(gpa, h);
    if (!fin) out.items[0] &= 0x7f;
    out.items[1] |= 0x80;
    const mask = [4]u8{ 1, 2, 3, 4 };
    try out.appendSlice(gpa, &mask);
    for (payload, 0..) |byte, i| try out.append(gpa, byte ^ mask[i & 3]);
    return out.toOwnedSlice(gpa);
}

test "the accept key matches RFC 6455's example" {
    var out: [28]u8 = undefined;
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acceptKey("dGhlIHNhbXBsZSBub25jZQ==", &out));
}

test "a masked text frame, delivered in pieces" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    const f = try clientFrame(testing.allocator, true, .text, "hello");
    defer testing.allocator.free(f);
    try p.feed(testing.allocator, f[0..3]);
    try testing.expect((try p.next(testing.allocator)) == null);
    try p.feed(testing.allocator, f[3..]);
    try testing.expectEqualStrings("hello", (try p.next(testing.allocator)).?.text);
}

test "fragments reassemble, and a ping between them is answered" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    const a = try clientFrame(testing.allocator, false, .text, "hel");
    defer testing.allocator.free(a);
    const ping = try clientFrame(testing.allocator, true, .ping, "pp");
    defer testing.allocator.free(ping);
    const b = try clientFrame(testing.allocator, true, .continuation, "lo");
    defer testing.allocator.free(b);
    try p.feed(testing.allocator, a);
    try p.feed(testing.allocator, ping);
    try p.feed(testing.allocator, b);
    try testing.expectEqualStrings("pp", (try p.next(testing.allocator)).?.ping);
    try testing.expectEqualStrings("hello", (try p.next(testing.allocator)).?.text);
}

test "an unmasked frame or an oversized one ends the connection" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    try p.feed(testing.allocator, &.{ 0x81, 0x01, 'x' });
    try testing.expectError(error.Unmasked, p.next(testing.allocator));

    var q: Parser = .{};
    defer q.deinit(testing.allocator);
    var big: [14]u8 = .{ 0x81, 0xff, 0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4 };
    _ = &big;
    try q.feed(testing.allocator, &big);
    try testing.expectError(error.TooBig, q.next(testing.allocator));
}

test "a client reads unmasked server frames, and its own frames are masked" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendClientFrame(testing.allocator, &out, .text, "up", .{ 9, 8, 7, 6 });
    try testing.expect(out.items[1] & 0x80 != 0);
    var server: Parser = .{};
    defer server.deinit(testing.allocator);
    try server.feed(testing.allocator, out.items);
    try testing.expectEqualStrings("up", (try server.next(testing.allocator)).?.text);

    var hb: [10]u8 = undefined;
    var client: Parser = .{ .from_client = false };
    defer client.deinit(testing.allocator);
    try client.feed(testing.allocator, header(&hb, .text, 4));
    try client.feed(testing.allocator, "down");
    try testing.expectEqualStrings("down", (try client.next(testing.allocator)).?.text);
    try client.feed(testing.allocator, out.items);
    try testing.expectError(error.Unmasked, client.next(testing.allocator));
}

test "server headers pick the right length encoding" {
    var b: [10]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), header(&b, .text, 125).len);
    try testing.expectEqual(@as(usize, 4), header(&b, .text, 126).len);
    try testing.expectEqual(@as(usize, 10), header(&b, .binary, 70000).len);
}
