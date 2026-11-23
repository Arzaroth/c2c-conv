const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");
const ws = @import("ws.zig");
const uplink = @import("uplink.zig");

const MAX_RESPONSE = 8192;
pub const MAX_BACKLOG = 16 * 1024 * 1024;

// The outbound websocket the server's uplink and zavatta both speak: the
// connection runs through uplink.spawn, so it is a non-blocking fd for a poll
// loop whether the far end is ws:// or wss://.
pub const WsClient = struct {
    target: uplink.Target,
    fd: c_int = -1,
    state: enum { idle, handshake, open } = .idle,
    response: std.ArrayList(u8) = .empty,
    parser: ws.Parser = .{ .from_client = false },
    out: std.ArrayList(u8) = .empty,

    pub const Error = error{Closed};

    pub fn deinit(self: *WsClient, gpa: std.mem.Allocator) void {
        self.close();
        self.response.deinit(gpa);
        self.parser.deinit(gpa);
        self.out.deinit(gpa);
    }

    pub fn connect(self: *WsClient, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
        const fd = try uplink.spawn(gpa, io, self.target);
        var nonce: [16]u8 = undefined;
        _ = c.getrandom(&nonce, nonce.len, 0);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        self.fd = fd;
        self.state = .handshake;
        self.response.clearRetainingCapacity();
        self.out.clearRetainingCapacity();
        self.parser.deinit(gpa);
        self.parser = .{ .from_client = false };
        self.out.print(gpa, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ path, self.target.host, &key }) catch {
            self.close();
            return error.Closed;
        };
        try self.flush();
    }

    pub fn close(self: *WsClient) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        self.state = .idle;
    }

    pub fn wantsWrite(self: *const WsClient) bool {
        return self.out.items.len > 0;
    }

    // The status line of a handshake the far end refused, until the next connect.
    pub fn refusal(self: *const WsClient) []const u8 {
        const items = self.response.items;
        return items[0 .. std.mem.indexOf(u8, items, "\r\n") orelse items.len];
    }

    pub fn frame(self: *WsClient, gpa: std.mem.Allocator, opcode: ws.Opcode, payload: []const u8) Error!void {
        if (self.state != .open) return;
        if (self.out.items.len + payload.len > MAX_BACKLOG) return error.Closed;
        var mask: [4]u8 = undefined;
        _ = c.getrandom(&mask, mask.len, 0);
        ws.appendClientFrame(gpa, &self.out, opcode, payload, mask) catch return error.Closed;
        try self.flush();
    }

    pub fn flush(self: *WsClient) Error!void {
        while (self.fd >= 0 and self.out.items.len > 0) {
            const n = sys.send(self.fd, self.out.items) catch return error.Closed;
            if (n == 0) return;
            const rest = self.out.items.len - n;
            std.mem.copyForwards(u8, self.out.items[0..rest], self.out.items[n..]);
            self.out.shrinkRetainingCapacity(rest);
        }
    }

    // Reads what the socket holds. `handler.onOpen()` runs once the handshake
    // is answered, `handler.onText(text)` per text message; either may close
    // the client, which ends the read. error.Refused leaves refusal() set.
    pub fn read(self: *WsClient, gpa: std.mem.Allocator, buf: []u8, handler: anytype) error{ Closed, Refused }!void {
        while (self.fd >= 0) {
            const n = c.read(self.fd, buf.ptr, buf.len);
            if (n == 0) return error.Closed;
            if (n < 0) {
                if (!sys.wouldBlock()) return error.Closed;
                return;
            }
            var bytes: []const u8 = buf[0..@intCast(n)];
            if (self.state == .handshake) {
                self.response.appendSlice(gpa, bytes) catch return error.Closed;
                if (self.response.items.len > MAX_RESPONSE) return error.Closed;
                const end = std.mem.indexOf(u8, self.response.items, "\r\n\r\n") orelse continue;
                if (std.mem.indexOf(u8, self.refusal(), " 101") == null) return error.Refused;
                self.state = .open;
                const rest = self.response.items[end + 4 ..];
                std.mem.copyForwards(u8, buf[0..rest.len], rest);
                bytes = buf[0..rest.len];
                self.response.clearRetainingCapacity();
                handler.onOpen();
                if (self.fd < 0) return;
            }
            self.parser.feed(gpa, bytes) catch return error.Closed;
            while (self.fd >= 0) {
                const msg = self.parser.next(gpa) catch return error.Closed;
                switch (msg orelse break) {
                    .text => |text| handler.onText(text),
                    .ping => |payload| try self.frame(gpa, .pong, payload),
                    .close => return error.Closed,
                    .binary, .pong => {},
                }
            }
        }
    }
};
