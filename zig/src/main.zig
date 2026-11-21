const std = @import("std");
const vt = @import("ghostty-vt");
const c = @import("c");
const Pty = @import("pty.zig").Pty;
const screen = @import("screen.zig");
const keys = @import("keys.zig");

test {
    _ = screen;
    _ = keys;
    _ = @import("policy.zig");
    _ = @import("outbox.zig");
    _ = @import("ws.zig");
}

var pane: Pty = undefined;

fn writePty(_: *vt.TerminalStream.Handler, bytes: []const u8) void {
    pane.write(bytes) catch {};
}

fn deviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
    return .{};
}

fn xtversion(_: *vt.TerminalStream.Handler) []const u8 {
    return "c2c";
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

fn sleepMs(ms: u32) void {
    _ = c.usleep(ms * 1000);
}

const Session = struct {
    gpa: std.mem.Allocator,
    term: *vt.Terminal,
    stream: *vt.TerminalStream,
    buf: [64 * 1024]u8 = undefined,

    fn pump(self: *Session, timeout_ms: c_int) !bool {
        var fds = [_]c.struct_pollfd{.{ .fd = pane.master, .events = c.POLLIN, .revents = 0 }};
        if (c.poll(&fds, 1, timeout_ms) <= 0) return true;
        const n = pane.read(&self.buf) catch return false;
        if (n == 0) return false;
        self.stream.nextSlice(self.buf[0..n]);
        return true;
    }

    fn settle(self: *Session, ms: i64) void {
        const until = nowMs() + ms;
        while (nowMs() < until) _ = self.pump(20) catch return;
    }

    // Until the pane has printed nothing for `ms`: claude draws a screen before
    // it reads input, and a key sent into that window is dropped.
    fn quiet(self: *Session, ms: i64, max_ms: i64) void {
        const give_up = nowMs() + max_ms;
        var last = nowMs();
        while (nowMs() < give_up and nowMs() - last < ms) {
            var fds = [_]c.struct_pollfd{.{ .fd = pane.master, .events = c.POLLIN, .revents = 0 }};
            if (c.poll(&fds, 1, 20) <= 0) continue;
            const n = pane.read(&self.buf) catch return;
            if (n == 0) return;
            self.stream.nextSlice(self.buf[0..n]);
            last = nowMs();
        }
    }

    fn read(self: *Session) !screen.Snapshot {
        return screen.snapshot(self.gpa, self.term);
    }

    fn waitFor(self: *Session, want: screen.State, timeout_ms: i64) !bool {
        const until = nowMs() + timeout_ms;
        while (nowMs() < until) {
            if (!try self.pump(50)) return false;
            var snap = try self.read();
            defer snap.deinit();
            if (snap.state() == want) return true;
        }
        return false;
    }

    // What the outbox does: wait for a prompt, refuse a draft, type, settle, Enter.
    fn deliver(self: *Session, text: []const u8) !void {
        if (!try self.waitFor(.prompt, 30_000)) return report("held: no prompt", .{});
        self.quiet(400, 5_000);
        var snap = try self.read();
        defer snap.deinit();
        const draft = snap.draft();
        if (draft == null or draft.?.len > 0) {
            report("held: draft in the box: {?s}", .{draft});
            for (snap.typed[snap.typed.len -| 8 ..]) |line| std.debug.print("  typed|{s}\n", .{line});
            return;
        }
        try pane.write(text);
        self.settle(150);
        try self.key("Enter");
        self.settle(500);
        report("delivered: {s}", .{text});
    }

    fn key(self: *Session, name: []const u8) !void {
        var buf: [64]u8 = undefined;
        try pane.write(try keys.encode(self.term, name, &buf));
    }

    fn dump(self: *Session) !void {
        const opts: vt.input.KeyEncodeOptions = .fromTerminal(self.term);
        std.debug.print("---- modes: cursor_app={} kitty={d}\n", .{ opts.cursor_key_application, opts.kitty_flags.int() });
        var snap = try self.read();
        defer snap.deinit();
        std.debug.print("---- {s} draft={?s}\n", .{ @tagName(snap.state()), snap.draft() });
        for (snap.plain) |line| std.debug.print("|{s}\n", .{line});
        std.debug.print("----\n", .{});
    }
};

fn report(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[c2c-pane] " ++ fmt ++ "\n", args);
}


pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var cols: u16 = 200;
    var rows: u16 = 50;
    var script: ?[:0]const u8 = null;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--cols")) {
            i += 1;
            cols = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--rows")) {
            i += 1;
            rows = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--script")) {
            i += 1;
            script = args[i];
        } else if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |rest| try argv.append(gpa, rest.ptr);
            break;
        }
    }
    defer argv.deinit(gpa);
    if (argv.items.len == 0) try argv.append(gpa, "claude");
    try argv.append(gpa, null);

    var term: vt.Terminal = try .init(init.io, gpa, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = 10 * 1024 * 1024 });
    defer term.deinit(gpa);

    var handler = term.vtHandler();
    handler.effects.write_pty = &writePty;
    handler.effects.device_attributes = &deviceAttributes;
    handler.effects.xtversion = &xtversion;
    var stream: vt.TerminalStream = .init(.{ .allocator = gpa, .handler = handler });
    defer stream.deinit();

    pane = try Pty.spawn(@ptrCast(argv.items[0 .. argv.items.len - 1]), cols, rows);
    defer pane.deinit();
    report("spawned pid {d} at {d}x{d}", .{ pane.pid, cols, rows });

    var session: Session = .{ .gpa = gpa, .term = &term, .stream = &stream };

    const path = script orelse return error.MissingScript;
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(1 << 20));
    defer gpa.free(file);

    var lines = std.mem.splitScalar(u8, file, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, ":wait ")) {
            const want = std.meta.stringToEnum(screen.State, line[6..]) orelse return error.BadState;
            const ok = try session.waitFor(want, 60_000);
            report("wait {s}: {s}", .{ line[6..], if (ok) "ok" else "timed out" });
        } else if (std.mem.startsWith(u8, line, ":sleep ")) {
            session.settle(try std.fmt.parseInt(i64, line[7..], 10));
        } else if (std.mem.startsWith(u8, line, ":key ")) {
            session.quiet(400, 5_000);
            try session.key(line[5..]);
            session.settle(300);
        } else if (std.mem.startsWith(u8, line, ":type ")) {
            try pane.write(line[6..]);
            session.settle(300);
        } else if (std.mem.eql(u8, line, ":screen")) {
            try session.dump();
        } else {
            try session.deliver(line);
        }
    }
}
